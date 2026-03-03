#!/usr/bin/env bash
############################################################################
# diagnose.sh - Diagnostic tool for VNRA test environment
#
# Performs diagnostics on the deployed VNRA hub-and-spoke environment.
# Use the -c flag to limit which checks are run.
#
# Categories:
#   all      Run all diagnostics (default)
#   routing  Route tables, effective routes, gateway route propagation
#   nva      NVA VM status, IP forwarding (NIC + OS), iptables, kernel routes
#   nsg      NSG rules on subnets and NICs
#   vpn      VPN gateway and connection status
#   peering  VNet peering state and settings
#   vnra     VNRA resource status
#   ips      VNet/subnet prefixes, VNRA IPs, NVA IPs, public IPs
#
############################################################################

set -e

# Defaults
rg=vnra-test
category=all
debug=no

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -c=*|--category=*)
            category="${1#*=}"
            ;;
        -g=*|--resource-group=*)
            rg="${1#*=}"
            ;;
        --debug|--debug=yes)
            debug=yes
            ;;
        -h|--help)
            help=yes
            ;;
    esac
    shift
done

# Logging helpers (timestamp + severity prefix)
function log_info()  { echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") INFO:    $*"; }
function log_debug() { if [[ "$debug" == "yes" ]]; then echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") DEBUG:   $*"; fi; }
function log_warn()  { echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") WARNING: $*"; }
function log_error() { echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") ERROR:   $*"; }

# Output formatting
BOLD='\033[1m'
CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
RED='\033[0;31m'
NC='\033[0m'

function section()    { echo -e "\n${BOLD}${CYAN}=== $* ===${NC}"; }
function subsection() { echo -e "\n${BOLD}${YELLOW}--- $* ---${NC}"; }

# Extract "vnetName/subnetName" from a full subnet resource ID
function subnet_short() {
    echo "$1" | sed 's|.*/virtualNetworks/||' | sed 's|/subnets/|/|'
}

# Extract resource name from a full resource ID (last segment)
function id_name() {
    echo "$1" | awk -F'/' '{print $NF}'
}

##############################################
# Help
##############################################

if [[ "$help" == "yes" ]]; then
    echo "Usage: ./diagnose.sh [-c=<category>] [-g=resource_group] [--debug]"
    echo ""
    echo "Categories:"
    echo "  all      Run all diagnostics (default)"
    echo "  routing  Route tables, effective routes, gateway route propagation"
    echo "  nva      NVA VM status, IP forwarding (NIC + OS), iptables, kernel routes"
    echo "  nsg      NSG rules on subnets and NICs"
    echo "  vpn      VPN gateway and connection status"
    echo "  peering  VNet peering state and settings"
    echo "  vnra     VNRA resource status"
    echo "  ips      VNet/subnet prefixes, VNRA IPs, NVA IPs, public IPs"
    echo ""
    echo "Examples:"
    echo "  ./diagnose.sh -c=routing -g=vnra"
    echo "  ./diagnose.sh -c=all --debug"
    echo "  ./diagnose.sh -c=nva"
    exit
fi

##############################################
# Validation
##############################################

valid_categories="all routing nva nsg vpn peering vnra ips"
if [[ ! " $valid_categories " =~ " $category " ]]; then
    log_error "Invalid category '$category'. Valid: $valid_categories"
    exit 1
fi

if ! az group show -n "$rg" --only-show-errors &>/dev/null; then
    log_error "Resource group $rg not found."
    exit 1
fi

##############################################
# Variables (must match infra_main.sh)
##############################################

hub1_name=hub
hub2_name=hub2
hub1_nva_name=hubvm1
hub2_nva_name=hub2vm1

# Detect which resources exist
hub2_exists=false
az network vnet show -g "$rg" -n "$hub2_name" &>/dev/null && hub2_exists=true

vpn_exists=false
az network vnet-gateway show -g "$rg" -n hub-vpngw &>/dev/null && vpn_exists=true

##############################################
# Diagnostic: ROUTING
##############################################

function diag_routing() {
    section "ROUTING DIAGNOSTICS"

    # Browse all VNets and their subnets, showing the route table and routes for each
    local vnets
    vnets=$(az network vnet list -g "$rg" --query "[].name" -o tsv 2>/dev/null)

    while IFS= read -r vnet_name; do
        [[ -z "$vnet_name" ]] && continue
        subsection "VNet: $vnet_name"

        local subnets_json
        subnets_json=$(az network vnet subnet list -g "$rg" --vnet-name "$vnet_name" \
            --query "[].{name:name, prefix:addressPrefix, rtId:routeTable.id}" -o json 2>/dev/null)
        local subnet_count
        subnet_count=$(echo "$subnets_json" | jq 'length')

        for (( idx=0; idx < subnet_count; idx++ )); do
            local sn_name sn_prefix rt_id
            sn_name=$(echo "$subnets_json" | jq -r ".[$idx].name")
            sn_prefix=$(echo "$subnets_json" | jq -r ".[$idx].prefix")
            rt_id=$(echo "$subnets_json" | jq -r ".[$idx].rtId // empty")

            echo "  Subnet: $sn_name ($sn_prefix)"
            if [[ -z "$rt_id" ]]; then
                echo -e "    Route table: ${YELLOW}none${NC}"
            else
                local rt_name
                rt_name=$(id_name "$rt_id")
                echo "    Route table: $rt_name"

                # Gateway route propagation
                local disable_bgp
                disable_bgp=$(az network route-table show -g "$rg" -n "$rt_name" \
                    --query "disableBgpRoutePropagation" -o tsv 2>/dev/null)
                if [[ "$disable_bgp" == "true" ]]; then
                    echo -e "    Gateway route propagation: ${RED}DISABLED${NC}"
                else
                    echo -e "    Gateway route propagation: ${GREEN}ENABLED${NC}"
                fi

                # Routes
                echo "    Routes:"
                az network route-table route list -g "$rg" --route-table-name "$rt_name" \
                    --query "[].{Name:name, Prefix:addressPrefix, NextHopType:nextHopType, NextHopIP:nextHopIpAddress}" \
                    -o table 2>/dev/null | sed 's/^/      /'
            fi
            echo ""
        done
    done <<< "$vnets"

    # Effective routes on NVA NICs
    for nva_name in $hub1_nva_name $hub2_nva_name; do
        if [[ "$nva_name" == "$hub2_nva_name" ]] && ! $hub2_exists; then continue; fi

        subsection "Effective routes: $nva_name NIC"
        local nic_id
        nic_id=$(az vm show -g "$rg" -n "$nva_name" \
            --query "networkProfile.networkInterfaces[0].id" -o tsv 2>/dev/null) || true
        if [[ -n "$nic_id" ]]; then
            az network nic show-effective-route-table --ids "$nic_id" \
                -o table 2>/dev/null | sed 's/^/    /' || echo "    (could not retrieve effective routes)"
        else
            echo "    (NVA $nva_name not found)"
        fi
    done
}

##############################################
# Diagnostic: NVA
##############################################

function diag_nva() {
    section "NVA DIAGNOSTICS"

    for nva_name in $hub1_nva_name $hub2_nva_name; do
        if [[ "$nva_name" == "$hub2_nva_name" ]] && ! $hub2_exists; then continue; fi

        subsection "NVA: $nva_name"

        # VM power state
        local vm_status
        vm_status=$(az vm get-instance-view -g "$rg" -n "$nva_name" \
            --query "instanceView.statuses[?starts_with(code, 'PowerState/')].code" \
            -o tsv 2>/dev/null) || vm_status="not found"
        if [[ "$vm_status" == "PowerState/running" ]]; then
            echo -e "  VM status: ${GREEN}$vm_status${NC}"
        else
            echo -e "  VM status: ${RED}$vm_status${NC}"
        fi

        # NIC-level IP forwarding
        local nic_name="${nva_name}-nic"
        local nic_ip_fwd
        nic_ip_fwd=$(az network nic show -g "$rg" -n "$nic_name" \
            --query "enableIPForwarding" -o tsv 2>/dev/null) || nic_ip_fwd="unknown"
        if [[ "$nic_ip_fwd" == "true" ]]; then
            echo -e "  NIC IP forwarding ($nic_name): ${GREEN}ENABLED${NC}"
        else
            echo -e "  NIC IP forwarding ($nic_name): ${RED}$nic_ip_fwd${NC}"
        fi

        # Private and public IP
        local private_ip
        private_ip=$(az network nic show -g "$rg" -n "$nic_name" \
            --query "ipConfigurations[0].privateIPAddress" -o tsv 2>/dev/null) || private_ip="unknown"
        echo "  Private IP: $private_ip"

        local pip_name="${nva_name}-pip"
        local public_ip
        public_ip=$(az network public-ip show -g "$rg" -n "$pip_name" \
            --query "ipAddress" -o tsv 2>/dev/null) || public_ip="none"
        echo "  Public IP: $public_ip"

        # OS-level checks via az vm run-command
        if [[ "$vm_status" == "PowerState/running" ]]; then
            echo "  OS diagnostics (via az vm run-command):"

            local os_result
            os_result=$(az vm run-command invoke -g "$rg" -n "$nva_name" \
                --command-id RunShellScript \
                --scripts "echo '== ip_forward =='; sysctl -n net.ipv4.ip_forward; echo '== iptables =='; sudo iptables -t nat -L POSTROUTING -n --line-numbers; echo '== routes =='; ip route" \
                --query 'value[0].message' -o tsv --only-show-errors 2>/dev/null) || os_result=""

            if [[ -n "$os_result" ]]; then
                local stdout="${os_result#*\[stdout\]}"
                stdout="${stdout%%\[stderr\]*}"

                # Parse ip_forward value
                local ip_fwd
                ip_fwd=$(echo "$stdout" | sed -n '/== ip_forward ==/,/== iptables ==/{/==/d;p;}' | tr -d '[:space:]')
                if [[ "$ip_fwd" == "1" ]]; then
                    echo -e "    net.ipv4.ip_forward: ${GREEN}$ip_fwd${NC}"
                else
                    echo -e "    net.ipv4.ip_forward: ${RED}${ip_fwd:-unknown}${NC}"
                fi

                # Parse iptables output
                echo "    iptables NAT POSTROUTING rules:"
                echo "$stdout" | sed -n '/== iptables ==/,/== routes ==/{/==/d;p;}' | sed 's/^/      /'

                # Parse kernel routes
                echo "    Kernel routing table:"
                echo "$stdout" | sed -n '/== routes ==/,$ {/== routes ==/d;p;}' | sed 's/^/      /'
            else
                echo -e "    ${YELLOW}(run-command returned no output)${NC}"
            fi
        else
            echo -e "  OS diagnostics: ${YELLOW}skipped (VM not running)${NC}"
        fi
    done
}

##############################################
# Diagnostic: NSG
##############################################

function diag_nsg() {
    section "NSG DIAGNOSTICS"

    # Helper: print security rules for an NSG
    function show_nsg_rules() {
        local nsg_name=$1
        local indent=$2
        az network nsg rule list -g "$rg" --nsg-name "$nsg_name" \
            --query "sort_by([],&priority)[].{Priority:priority, Name:name, Dir:direction, Access:access, Proto:protocol, SrcPrefix:sourceAddressPrefix, DstPort:destinationPortRange}" \
            -o table 2>/dev/null | sed "s/^/${indent}/"
    }

    # Browse all VMs in the resource group
    local vms
    vms=$(az vm list -g "$rg" --query "[].name" -o tsv 2>/dev/null)

    while IFS= read -r vm_name; do
        [[ -z "$vm_name" ]] && continue
        subsection "VM: $vm_name"

        # Get NICs attached to this VM
        local nic_ids
        nic_ids=$(az vm show -g "$rg" -n "$vm_name" \
            --query "networkProfile.networkInterfaces[].id" -o tsv 2>/dev/null)

        while IFS= read -r nic_id; do
            [[ -z "$nic_id" ]] && continue
            local nic_name
            nic_name=$(id_name "$nic_id")
            echo "  NIC: $nic_name"

            # NIC-level NSG
            local nic_nsg
            nic_nsg=$(az network nic show -g "$rg" -n "$nic_name" \
                --query "networkSecurityGroup.id" -o tsv 2>/dev/null)
            if [[ -n "$nic_nsg" && "$nic_nsg" != "None" ]]; then
                local nic_nsg_name
                nic_nsg_name=$(id_name "$nic_nsg")
                echo -e "    NIC-level NSG: ${GREEN}$nic_nsg_name${NC}"
                show_nsg_rules "$nic_nsg_name" "      "
            else
                echo -e "    NIC-level NSG: ${YELLOW}none${NC}"
            fi

            # Subnet-level NSG (from the subnet of the NIC's first IP config)
            local subnet_id
            subnet_id=$(az network nic show -g "$rg" -n "$nic_name" \
                --query "ipConfigurations[0].subnet.id" -o tsv 2>/dev/null)
            if [[ -n "$subnet_id" ]]; then
                local subnet_display
                subnet_display=$(subnet_short "$subnet_id")
                local subnet_nsg
                subnet_nsg=$(az network vnet subnet show --ids "$subnet_id" \
                    --query "networkSecurityGroup.id" -o tsv 2>/dev/null)
                if [[ -n "$subnet_nsg" && "$subnet_nsg" != "None" ]]; then
                    local subnet_nsg_name
                    subnet_nsg_name=$(id_name "$subnet_nsg")
                    echo -e "    Subnet-level NSG ($subnet_display): ${GREEN}$subnet_nsg_name${NC}"
                    show_nsg_rules "$subnet_nsg_name" "      "
                else
                    echo -e "    Subnet-level NSG ($subnet_display): ${YELLOW}none${NC}"
                fi
            fi
            echo ""
        done <<< "$nic_ids"
    done <<< "$vms"

    # Browse VNRA resources
    local vnras
    vnras=$(az resource list -g "$rg" \
        --resource-type "Microsoft.Network/virtualNetworkAppliances" \
        --query "[].name" -o tsv 2>/dev/null) || true

    if [[ -n "$vnras" ]]; then
        while IFS= read -r vnra_name; do
            [[ -z "$vnra_name" ]] && continue
            subsection "VNRA: $vnra_name"

            local vnra_subnet_id
            vnra_subnet_id=$(az resource show -g "$rg" \
                --resource-type "Microsoft.Network/virtualNetworkAppliances" \
                -n "$vnra_name" --query "properties.subnet.id" -o tsv 2>/dev/null) || true
            if [[ -n "$vnra_subnet_id" ]]; then
                local vnra_subnet_display
                vnra_subnet_display=$(subnet_short "$vnra_subnet_id")
                local vnra_subnet_nsg
                vnra_subnet_nsg=$(az network vnet subnet show --ids "$vnra_subnet_id" \
                    --query "networkSecurityGroup.id" -o tsv 2>/dev/null)
                if [[ -n "$vnra_subnet_nsg" && "$vnra_subnet_nsg" != "None" ]]; then
                    local vnra_nsg_name
                    vnra_nsg_name=$(id_name "$vnra_subnet_nsg")
                    echo -e "  Subnet-level NSG ($vnra_subnet_display): ${GREEN}$vnra_nsg_name${NC}"
                    show_nsg_rules "$vnra_nsg_name" "    "
                else
                    echo -e "  Subnet-level NSG ($vnra_subnet_display): ${YELLOW}none${NC}"
                fi
            else
                echo -e "  ${YELLOW}Could not determine VNRA subnet${NC}"
            fi
        done <<< "$vnras"
    fi
}

##############################################
# Diagnostic: VPN
##############################################

function diag_vpn() {
    section "VPN DIAGNOSTICS"

    if ! $vpn_exists; then
        echo -e "  ${YELLOW}No VPN gateway found in $rg. Skipping VPN diagnostics.${NC}"
        return
    fi

    # VPN Gateways
    subsection "VPN Gateways"
    az network vnet-gateway list -g "$rg" \
        --query "[].{Name:name, State:provisioningState, VpnType:vpnType, Sku:sku.name}" \
        -o table 2>/dev/null | sed 's/^/    /'

    # VPN Connections
    subsection "VPN Connections"
    local connections
    connections=$(az network vpn-connection list -g "$rg" --query "[].name" -o tsv 2>/dev/null)
    if [[ -z "$connections" ]]; then
        echo "  No VPN connections found."
    else
        while IFS= read -r conn_name; do
            [[ -z "$conn_name" ]] && continue
            local conn_status
            conn_status=$(az network vpn-connection show -g "$rg" -n "$conn_name" \
                --query "connectionStatus" -o tsv 2>/dev/null) || conn_status="unknown"
            local prov_state
            prov_state=$(az network vpn-connection show -g "$rg" -n "$conn_name" \
                --query "provisioningState" -o tsv 2>/dev/null) || prov_state="unknown"
            if [[ "$conn_status" == "Connected" ]]; then
                echo -e "  $conn_name: ${GREEN}$conn_status${NC} (provisioning: $prov_state)"
            else
                echo -e "  $conn_name: ${RED}$conn_status${NC} (provisioning: $prov_state)"
            fi
        done <<< "$connections"
    fi

    # Local Network Gateways
    subsection "Local Network Gateways"
    az network local-gateway list -g "$rg" \
        --query "[].{Name:name, GatewayIP:gatewayIpAddress, Prefixes:localNetworkAddressSpace.addressPrefixes}" \
        -o table 2>/dev/null | sed 's/^/    /'
}

##############################################
# Diagnostic: PEERING
##############################################

function diag_peering() {
    section "VNET PEERING DIAGNOSTICS"

    local vnets
    vnets=$(az network vnet list -g "$rg" --query "[].name" -o tsv 2>/dev/null)

    while IFS= read -r vnet_name; do
        [[ -z "$vnet_name" ]] && continue
        local peerings
        peerings=$(az network vnet peering list -g "$rg" --vnet-name "$vnet_name" \
            --query "[].name" -o tsv 2>/dev/null)
        [[ -z "$peerings" ]] && continue

        subsection "VNet: $vnet_name"
        az network vnet peering list -g "$rg" --vnet-name "$vnet_name" \
            --query "[].{Name:name, State:peeringState, AllowForwarded:allowForwardedTraffic, AllowGwTransit:allowGatewayTransit, UseRemoteGw:useRemoteGateways, PeerSyncLevel:peeringSyncLevel}" \
            -o table 2>/dev/null | sed 's/^/    /'
    done <<< "$vnets"
}

##############################################
# Diagnostic: VNRA
##############################################

function diag_vnra() {
    section "VNRA DIAGNOSTICS"

    local vnras
    vnras=$(az resource list -g "$rg" \
        --resource-type "Microsoft.Network/virtualNetworkAppliances" \
        --query "[].name" -o tsv 2>/dev/null) || true

    if [[ -z "$vnras" ]]; then
        echo -e "  ${YELLOW}No VNRA resources found in $rg.${NC}"
        return
    fi

    while IFS= read -r vnra_name; do
        [[ -z "$vnra_name" ]] && continue
        subsection "VNRA: $vnra_name"

        local vnra_json
        vnra_json=$(az resource show -g "$rg" \
            --resource-type "Microsoft.Network/virtualNetworkAppliances" \
            -n "$vnra_name" -o json 2>/dev/null) || true

        if [[ -n "$vnra_json" ]]; then
            local prov_state=$(echo "$vnra_json" | jq -r '.properties.provisioningState // "N/A"')
            local bandwidth=$(echo "$vnra_json" | jq -r '.properties.bandwidthInGbps // "N/A"')
            local subnet_id=$(echo "$vnra_json" | jq -r '.properties.subnet.id // "N/A"')

            if [[ "$prov_state" == "Succeeded" ]]; then
                echo -e "  Provisioning state: ${GREEN}$prov_state${NC}"
            else
                echo -e "  Provisioning state: ${RED}$prov_state${NC}"
            fi
            echo "  Bandwidth (Gbps): $bandwidth"
            if [[ "$subnet_id" != "N/A" ]]; then
                echo "  Subnet: $(subnet_short "$subnet_id")"
            else
                echo "  Subnet: N/A"
            fi
        else
            echo -e "  ${RED}Could not retrieve VNRA details${NC}"
        fi
    done <<< "$vnras"
}

##############################################
# Diagnostic: IPs
##############################################

function diag_ips() {
    section "IP ADDRESS DIAGNOSTICS"

    # VNets and their subnets
    local vnets
    vnets=$(az network vnet list -g "$rg" --query "[].name" -o tsv 2>/dev/null)

    while IFS= read -r vnet_name; do
        [[ -z "$vnet_name" ]] && continue
        subsection "VNet: $vnet_name"

        local vnet_prefixes
        vnet_prefixes=$(az network vnet show -g "$rg" -n "$vnet_name" \
            --query "addressSpace.addressPrefixes" -o tsv 2>/dev/null)
        echo "  Address space: $vnet_prefixes"

        echo "  Subnets:"
        az network vnet subnet list -g "$rg" --vnet-name "$vnet_name" \
            --query "[].{Name:name, Prefix:addressPrefix, RouteTable:routeTable.id, NSG:networkSecurityGroup.id}" \
            -o json 2>/dev/null | jq -r '.[] | "    \(.Name)  \(.Prefix)  RT=\(if .RouteTable then (.RouteTable | split("/") | last) else "none" end)  NSG=\(if .NSG then (.NSG | split("/") | last) else "none" end)"'
    done <<< "$vnets"

    # VNRA IPs (retrieved via REST API from the primary IP configuration)
    subsection "VNRA IP addresses"
    local vnras
    vnras=$(az resource list -g "$rg" \
        --resource-type "Microsoft.Network/virtualNetworkAppliances" \
        --query "[].name" -o tsv 2>/dev/null) || true
    if [[ -n "$vnras" ]]; then
        while IFS= read -r vnra_name; do
            [[ -z "$vnra_name" ]] && continue
            local vnra_id
            vnra_id=$(az resource show -g "$rg" \
                --resource-type "Microsoft.Network/virtualNetworkAppliances" \
                -n "$vnra_name" --query "id" -o tsv 2>/dev/null) || true
            if [[ -n "$vnra_id" ]]; then
                local vnra_json
                vnra_json=$(az rest --method get \
                    --url "${vnra_id}?api-version=2025-07-01" 2>/dev/null) || true
                if [[ -n "$vnra_json" ]]; then
                    local vnra_ip
                    vnra_ip=$(echo "$vnra_json" | jq -r \
                        '[.properties.ipConfigurations[] | select(.properties.primary == true)] | first | .properties.privateIPAddress // empty') || vnra_ip=""
                    local vnra_subnet
                    vnra_subnet=$(echo "$vnra_json" | jq -r '.properties.subnet.id // empty') || vnra_subnet=""
                    if [[ -n "$vnra_ip" ]]; then
                        echo "  $vnra_name: privateIP=$vnra_ip  subnet=$(subnet_short "$vnra_subnet")"
                    else
                        # No primary found — show all IP configurations
                        echo "  $vnra_name: subnet=$(subnet_short "$vnra_subnet")"
                        echo "    IP configurations:"
                        echo "$vnra_json" | jq -r \
                            '.properties.ipConfigurations[]? | "      \(.name // "unnamed"): \(.properties.privateIPAddress // "N/A") primary=\(.properties.primary // false)"'
                    fi
                else
                    echo "  $vnra_name: (could not retrieve via REST API)"
                fi
            else
                echo "  $vnra_name: (could not determine resource ID)"
            fi
        done <<< "$vnras"
    else
        echo -e "  ${YELLOW}No VNRA resources found${NC}"
    fi

    # NVA VM IPs (private + public)
    subsection "NVA VM IP addresses"
    for nva_name in $hub1_nva_name $hub2_nva_name; do
        if [[ "$nva_name" == "$hub2_nva_name" ]] && ! $hub2_exists; then continue; fi

        local nic_name="${nva_name}-nic"
        local private_ip
        private_ip=$(az network nic show -g "$rg" -n "$nic_name" \
            --query "ipConfigurations[0].privateIpAddress" -o tsv 2>/dev/null) || private_ip="unknown"
        local pip_name="${nva_name}-pip"
        local public_ip
        public_ip=$(az network public-ip show -g "$rg" -n "$pip_name" \
            --query "ipAddress" -o tsv 2>/dev/null) || public_ip="none"
        echo "  $nva_name: private=$private_ip  public=$public_ip"
    done

    # VPN Gateway IPs (if VPN exists)
    if $vpn_exists; then
        subsection "VPN Gateway IP addresses"
        local gw_pips
        gw_pips=$(az network public-ip list -g "$rg" \
            --query "[?contains(name, 'vpngw')].{Name:name, IP:ipAddress}" -o tsv 2>/dev/null)
        if [[ -n "$gw_pips" ]]; then
            while IFS=$'\t' read -r pip_name pip_ip; do
                echo "  $pip_name: $pip_ip"
            done <<< "$gw_pips"
        else
            echo "  (no VPN gateway public IPs found)"
        fi
    fi

    # All other public IPs in the RG
    subsection "All public IP addresses"
    az network public-ip list -g "$rg" \
        --query "[].{Name:name, IP:ipAddress, Method:publicIpAllocationMethod, Sku:sku.name}" \
        -o table 2>/dev/null | sed 's/^/    /'
}

##############################################
# Run diagnostics
##############################################

log_info "Running diagnostics for resource group: $rg (category: $category)"

case $category in
    all)
        diag_ips
        diag_routing
        diag_nva
        diag_nsg
        diag_vpn
        diag_peering
        diag_vnra
        ;;
    routing)  diag_routing  ;;
    nva)      diag_nva      ;;
    nsg)      diag_nsg      ;;
    vpn)      diag_vpn      ;;
    peering)  diag_peering  ;;
    vnra)     diag_vnra     ;;
    ips)      diag_ips      ;;
esac

log_info "Diagnostics complete."
