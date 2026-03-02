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

    # Iterate all route tables in the resource group
    local route_tables
    route_tables=$(az network route-table list -g "$rg" --query "[].name" -o tsv 2>/dev/null)

    while IFS= read -r rt_name; do
        [[ -z "$rt_name" ]] && continue
        subsection "Route table: $rt_name"

        # Which subnets is this RT attached to?
        local subnets
        subnets=$(az network route-table show -g "$rg" -n "$rt_name" \
            --query "subnets[].id" -o tsv 2>/dev/null)
        if [[ -n "$subnets" ]]; then
            echo "  Attached to subnets:"
            while IFS= read -r sid; do
                [[ -z "$sid" ]] && continue
                echo "    - $(subnet_short "$sid")"
            done <<< "$subnets"
        else
            echo -e "  ${RED}Not attached to any subnet${NC}"
        fi

        # Gateway route propagation
        local disable_bgp
        disable_bgp=$(az network route-table show -g "$rg" -n "$rt_name" \
            --query "disableBgpRoutePropagation" -o tsv 2>/dev/null)
        if [[ "$disable_bgp" == "true" ]]; then
            echo -e "  Gateway route propagation: ${RED}DISABLED${NC}"
        else
            echo -e "  Gateway route propagation: ${GREEN}ENABLED${NC}"
        fi

        # Routes
        echo "  Routes:"
        az network route-table route list -g "$rg" --route-table-name "$rt_name" \
            --query "[].{Name:name, Prefix:addressPrefix, NextHopType:nextHopType, NextHopIP:nextHopIpAddress}" \
            -o table 2>/dev/null | sed 's/^/    /'
    done <<< "$route_tables"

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

        # OS-level checks via SSH
        if [[ "$vm_status" == "PowerState/running" && "$public_ip" != "none" ]]; then
            echo "  OS diagnostics (via SSH):"

            # sysctl ip_forward
            local ip_fwd
            ip_fwd=$(ssh -n -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10 \
                "$public_ip" "sysctl -n net.ipv4.ip_forward" 2>/dev/null) || ip_fwd="SSH failed"
            if [[ "$ip_fwd" == "1" ]]; then
                echo -e "    net.ipv4.ip_forward: ${GREEN}$ip_fwd${NC}"
            else
                echo -e "    net.ipv4.ip_forward: ${RED}$ip_fwd${NC}"
            fi

            # iptables NAT POSTROUTING
            echo "    iptables NAT POSTROUTING rules:"
            ssh -n -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10 \
                "$public_ip" "sudo iptables -t nat -L POSTROUTING -n --line-numbers" 2>/dev/null \
                | sed 's/^/      /' || echo "      (SSH failed)"

            # Kernel routing table
            echo "    Kernel routing table:"
            ssh -n -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10 \
                "$public_ip" "ip route" 2>/dev/null \
                | sed 's/^/      /' || echo "      (SSH failed)"
        else
            echo -e "  OS diagnostics: ${YELLOW}skipped (VM not running or no public IP)${NC}"
        fi
    done
}

##############################################
# Diagnostic: NSG
##############################################

function diag_nsg() {
    section "NSG DIAGNOSTICS"

    # Iterate all NSGs
    local nsgs
    nsgs=$(az network nsg list -g "$rg" --query "[].name" -o tsv 2>/dev/null)

    while IFS= read -r nsg_name; do
        [[ -z "$nsg_name" ]] && continue
        subsection "NSG: $nsg_name"

        # Attached subnets
        local nsg_subnets
        nsg_subnets=$(az network nsg show -g "$rg" -n "$nsg_name" \
            --query "subnets[].id" -o tsv 2>/dev/null)
        if [[ -n "$nsg_subnets" ]]; then
            echo "  Attached to subnets:"
            while IFS= read -r sid; do
                [[ -z "$sid" ]] && continue
                echo "    - $(subnet_short "$sid")"
            done <<< "$nsg_subnets"
        else
            echo "  Not attached to any subnet"
        fi

        # Attached NICs
        local nsg_nics
        nsg_nics=$(az network nsg show -g "$rg" -n "$nsg_name" \
            --query "networkInterfaces[].id" -o tsv 2>/dev/null)
        if [[ -n "$nsg_nics" ]]; then
            echo "  Attached to NICs:"
            while IFS= read -r nic_id; do
                [[ -z "$nic_id" ]] && continue
                echo "    - $(id_name "$nic_id")"
            done <<< "$nsg_nics"
        else
            echo "  Not attached to any NIC"
        fi

        # Security rules
        echo "  Security rules:"
        az network nsg rule list -g "$rg" --nsg-name "$nsg_name" \
            --query "sort_by([],&priority)[].{Priority:priority, Name:name, Dir:direction, Access:access, Proto:protocol, SrcPrefix:sourceAddressPrefix, DstPort:destinationPortRange}" \
            -o table 2>/dev/null | sed 's/^/    /'
    done <<< "$nsgs"

    # Check for NICs without an NSG
    subsection "NICs without NSG"
    local nics_no_nsg
    nics_no_nsg=$(az network nic list -g "$rg" \
        --query "[?networkSecurityGroup==null].name" -o tsv 2>/dev/null)
    if [[ -n "$nics_no_nsg" ]]; then
        while IFS= read -r nic_name; do
            [[ -z "$nic_name" ]] && continue
            echo -e "  ${YELLOW}WARNING: $nic_name has no NSG${NC}"
        done <<< "$nics_no_nsg"
    else
        echo -e "  ${GREEN}All NICs have an NSG attached${NC}"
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
