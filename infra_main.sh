#!/usr/bin/env bash
############################################################################
# VNRA Test Environment - Infrastructure Deployment Script
#
# Deploys a full VNRA test environment:
#   1. Hub1 + Spoke1 + Spoke2 (with VNRA and NVA VM)
#   2. Hub2 + Spoke3 + Spoke4 (with VNRA and NVA VM) [optional]
#   3. Cross-hub VNet peering and VNRA routing
#   4. On-premises VPN simulation [optional]
#
# Usage: ./infra_main.sh [resource_group_name] [location1] [location2]
#
# Environment variables:
#   CREATE_HUB2=yes|no  (default: yes)  Deploy second hub environment
#   CREATE_VPN=yes|no   (default: yes)  Deploy VPN / on-premises simulation
#
############################################################################

set -e

# Set defaults
rg=vnra
location=westeurope
location2=northeurope
create_hub2=yes
create_vpn=yes
debug=no

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -g=*|--resource-group=*)
            rg="${1#*=}"
            ;;
        -l1=*|--location1=*)
            location="${1#*=}"
            ;;
        -l2=*|--location2=*)
            location2="${1#*=}"
            ;;
        -h2=*|--create-hub2=*)
            create_hub2="${1#*=}"
            ;;
        --onprem=*|--create-onprem=*)
            create_vpn="${1#*=}"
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
set -- "${POSITIONAL[@]}" # restore positional parameters

##############################################
# Help
##############################################

if [[ "$help" == "yes" ]]; then
    echo "Usage examples:"
    echo " ./infra_main.sh -g=vnra-test -l1=westeurope -l2=northeurope --create-hub2=yes --create-onprem=yes --debug"
    echo " ./infra_main.sh --help"
    exit
fi

##############################################
# Variables
##############################################

vm_size=Standard_D2ads_v6    # For NVA VM
admin_username=$(whoami | sed 's/.*[+\\]//')
vnra_bandwidth=50

# Hub1
hub1_name=hub
hub1_prefix="10.1.0.0/24"
hub1_vnra_subnet_prefix="10.1.0.0/26"
hub1_vm_subnet_prefix="10.1.0.64/26"
hub1_gw_subnet_prefix="10.1.0.128/26"
hub1_vnra_name=hubvnra
hub1_nva_name=hubvm1
hub1_nsg_name=vnra-yourvm-nsg

# Spoke1 / Spoke2
spoke1_name=spoke1
spoke1_prefix="10.1.1.0/24"
spoke1_subnet_prefix="10.1.1.0/24"
spoke2_name=spoke2
spoke2_prefix="10.1.2.0/24"
spoke2_subnet_prefix="10.1.2.0/24"

# Hub2
hub2_name=hub2
hub2_prefix="10.2.0.0/24"
hub2_vnra_subnet_prefix="10.2.0.0/26"
hub2_vm_subnet_prefix="10.2.0.64/26"
hub2_vnra_name=hub2vnra
hub2_nva_name=hub2vm1
hub2_nsg_name=vnra-hub2vm-nsg

# Spoke3 / Spoke4
spoke3_name=spoke3
spoke3_prefix="10.2.1.0/24"
spoke3_subnet_prefix="10.2.1.0/24"
spoke4_name=spoke4
spoke4_prefix="10.2.2.0/24"
spoke4_subnet_prefix="10.2.2.0/24"

# On-premises (simulated)
onprem_vnet_name=onprem
onprem_vnet_prefix="192.168.0.0/24"
onprem_vm_subnet_prefix="192.168.0.0/26"
onprem_gw_subnet_prefix="192.168.0.64/26"

# VNRA IPs (first usable IP in each VNRA subnet: base + 4)
vnra1_ip="10.1.0.4"
vnra2_ip="10.2.0.4"

# Current public IP (for SSH access preservation in route tables)
myip=$(curl -s4 ifconfig.co)

# SSH public key
ssh_pubkey_file="$HOME/.ssh/id_rsa.pub"
if [[ ! -f "$ssh_pubkey_file" ]]; then
    log_info "Generating SSH key pair..."
    ssh-keygen -t rsa -b 4096 -f "$HOME/.ssh/id_rsa" -N ""
fi
ssh_pubkey=$(cat "$ssh_pubkey_file")

# Script directory (for relative Bicep path)
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Logging helpers (timestamp + severity prefix)
function log_info()  { echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") INFO:    $*"; }
function log_debug() { if [[ "$debug" == "yes" ]]; then echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") DEBUG:   $*"; fi; }
function log_warn()  { echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") WARNING: $*"; }

# Create or update a route (idempotent)
function ensure_route() {
    local rt=$1 name=$2 prefix=$3 nexthop=$4
    if az network route-table route show -n "$name" -g "$rg" --route-table-name "$rt" &>/dev/null; then
        az network route-table route update -n "$name" -g "$rg" --route-table-name "$rt" \
            --next-hop-ip-address "$nexthop" -o none
    else
        az network route-table route create -n "$name" -g "$rg" --route-table-name "$rt" \
            --address-prefix "$prefix" --next-hop-type VirtualAppliance \
            --next-hop-ip-address "$nexthop" -o none
    fi
}

##############################################
# Feature Registration
##############################################

log_debug "Checking VNRA feature registration..."
feature_state=$(az feature show --namespace Microsoft.Network --name AllowVirtualNetworkAppliance \
    --query 'properties.state' -o tsv 2>/dev/null || echo "NotRegistered")
if [[ "$feature_state" != "Registered" ]]; then
    log_warn "Feature Microsoft.Network/AllowVirtualNetworkAppliance is '$feature_state'."
    log_info "Registering feature flag (this may take several minutes)..."
    az feature register --namespace Microsoft.Network --name AllowVirtualNetworkAppliance -o none
    while [[ "$(az feature show --namespace Microsoft.Network --name AllowVirtualNetworkAppliance \
        --query 'properties.state' -o tsv)" != "Registered" ]]; do
        log_debug "Still registering... waiting 30s"
        sleep 30
    done
    log_debug "Propagating to resource provider..."
    az provider register --namespace Microsoft.Network -o none
fi
log_debug "Feature registration OK."

##############################################
# Resource Group
##############################################

log_debug "Creating resource group $rg in $location..."
az group create -n $rg -l $location -o none

##############################################
# Deploy Hub1 + Spoke1 + Spoke2
##############################################

log_info "Deploying Hub1 environment ($location)..."

# Only create GW route table when VPN is requested
deploy_gw="false"
if [[ "$create_vpn" == "yes" ]]; then
    deploy_gw="true"
fi

hub1_outputs=$(az deployment group create \
    -g $rg \
    -f "${script_dir}/bicep/hub-spoke.bicep" \
    -n hub1-deployment \
    --parameters \
        location="$location" \
        hubName="$hub1_name" \
        hubAddressPrefix="$hub1_prefix" \
        hubVnraSubnetPrefix="$hub1_vnra_subnet_prefix" \
        hubVmSubnetPrefix="$hub1_vm_subnet_prefix" \
        spoke1Name="$spoke1_name" \
        spoke1AddressPrefix="$spoke1_prefix" \
        spoke1SubnetPrefix="$spoke1_subnet_prefix" \
        spoke2Name="$spoke2_name" \
        spoke2AddressPrefix="$spoke2_prefix" \
        spoke2SubnetPrefix="$spoke2_subnet_prefix" \
        vnraName="$hub1_vnra_name" \
        vnraBandwidthGbps=$vnra_bandwidth \
        nvaVmName="$hub1_nva_name" \
        vmSize="$vm_size" \
        adminUsername="$admin_username" \
        adminSshPublicKey="$ssh_pubkey" \
        nsgName="$hub1_nsg_name" \
        deployGatewaySubnet=$deploy_gw \
        myPublicIp="$myip" \
    --query 'properties.outputs' -o json)

log_debug "Hub1 deployment complete."
hub1_nva_pip=$(echo "$hub1_outputs" | jq -r '.nvaPublicIp.value')
hub1_nva_private_ip=$(echo "$hub1_outputs" | jq -r '.nvaPrivateIp.value')
log_debug "NVA: PIP=$hub1_nva_pip  Private=$hub1_nva_private_ip"
log_debug "VNRA IP: $vnra1_ip"

##############################################
# Deploy Hub2 + Spoke3 + Spoke4
##############################################

if [[ "$create_hub2" == "yes" ]]; then
    log_info "Deploying Hub2 environment ($location2)..."

    hub2_outputs=$(az deployment group create \
        -g $rg \
        -f "${script_dir}/bicep/hub-spoke.bicep" \
        -n hub2-deployment \
        --parameters \
            location="$location2" \
            hubName="$hub2_name" \
            hubAddressPrefix="$hub2_prefix" \
            hubVnraSubnetPrefix="$hub2_vnra_subnet_prefix" \
            hubVmSubnetPrefix="$hub2_vm_subnet_prefix" \
            spoke1Name="$spoke3_name" \
            spoke1AddressPrefix="$spoke3_prefix" \
            spoke1SubnetPrefix="$spoke3_subnet_prefix" \
            spoke2Name="$spoke4_name" \
            spoke2AddressPrefix="$spoke4_prefix" \
            spoke2SubnetPrefix="$spoke4_subnet_prefix" \
            vnraName="$hub2_vnra_name" \
            vnraBandwidthGbps=$vnra_bandwidth \
            nvaVmName="$hub2_nva_name" \
            vmSize="$vm_size" \
            adminUsername="$admin_username" \
            adminSshPublicKey="$ssh_pubkey" \
            nsgName="$hub2_nsg_name" \
            myPublicIp="$myip" \
        --query 'properties.outputs' -o json)

    log_debug "Hub2 deployment complete."
    hub2_nva_pip=$(echo "$hub2_outputs" | jq -r '.nvaPublicIp.value')
    hub2_nva_private_ip=$(echo "$hub2_outputs" | jq -r '.nvaPrivateIp.value')
    log_debug "NVA: PIP=$hub2_nva_pip  Private=$hub2_nva_private_ip"
    log_debug "VNRA IP: $vnra2_ip"
fi

##############################################
# Hub1 <-> Hub2 VNet Peering
##############################################

if [[ "$create_hub2" == "yes" ]]; then
    log_info "Configuring cross-hub peering and routes..."
    log_debug "Creating hub1 <-> hub2 VNet peering..."
    az network vnet peering create -n hub2hub2 -g $rg --vnet-name $hub1_name \
        --remote-vnet $hub2_name --allow-vnet-access --allow-forwarded-traffic -o none
    az network vnet peering create -n hub22hub -g $rg --vnet-name $hub2_name \
        --remote-vnet $hub1_name --allow-vnet-access --allow-forwarded-traffic -o none
    log_debug "Hub1 <-> Hub2 peering created."
fi

##############################################
# Cross-hub VNRA Routes
##############################################

if [[ "$create_hub2" == "yes" ]]; then
    log_debug "Adding cross-hub VNRA routes..."

    # Hub1 spoke routes -> hub2 destinations (via hub1 VNRA)
    for rt in ${spoke1_name}-rt ${spoke2_name}-rt; do
        ensure_route "$rt" "to-${spoke3_name}" "$spoke3_prefix" "$vnra1_ip"
        ensure_route "$rt" "to-${spoke4_name}" "$spoke4_prefix" "$vnra1_ip"
        ensure_route "$rt" "to-${hub2_name}"   "$hub2_prefix"   "$vnra1_ip"
    done

    # Hub2 spoke routes -> hub1 destinations (via hub2 VNRA)
    for rt in ${spoke3_name}-rt ${spoke4_name}-rt; do
        ensure_route "$rt" "to-${spoke1_name}" "$spoke1_prefix" "$vnra2_ip"
        ensure_route "$rt" "to-${spoke2_name}" "$spoke2_prefix" "$vnra2_ip"
        ensure_route "$rt" "to-${hub1_name}"   "$hub1_prefix"   "$vnra2_ip"
    done

    # VNRA subnet cross-hub forwarding routes
    # Hub1 VNRA -> hub2 VNRA for hub2 spoke traffic
    ensure_route "${hub1_name}vnra-rt" "to-${spoke3_name}" "$spoke3_prefix" "$vnra2_ip"
    ensure_route "${hub1_name}vnra-rt" "to-${spoke4_name}" "$spoke4_prefix" "$vnra2_ip"
    # Hub2 VNRA -> hub1 VNRA for hub1 spoke traffic
    ensure_route "${hub2_name}vnra-rt" "to-${spoke1_name}" "$spoke1_prefix" "$vnra1_ip"
    ensure_route "${hub2_name}vnra-rt" "to-${spoke2_name}" "$spoke2_prefix" "$vnra1_ip"

    log_debug "Cross-hub routes configured."
fi

##############################################
# VNet Flow Logs
##############################################

log_info "Configuring VNet Flow Logs..."

# Storage account names must be globally unique, 3-24 lowercase alphanumeric.
# Each flow log needs a storage account in the same region, so create one per location.
flowlog_storage1="${rg}flowlogs1"
flowlog_storage1=$(echo "$flowlog_storage1" | tr -cd 'a-z0-9' | head -c 24)
flowlog_workspace="${rg}-law"

# Create storage account for hub1 location (idempotent)
if ! az storage account show -n "$flowlog_storage1" -g "$rg" &>/dev/null; then
    log_debug "Creating storage account $flowlog_storage1 in $location..."
    az storage account create -n "$flowlog_storage1" -g "$rg" -l "$location" \
        --sku Standard_LRS --kind StorageV2 -o none
else
    log_debug "Storage account $flowlog_storage1 already exists."
fi

# Create shared Log Analytics workspace (idempotent)
if ! az monitor log-analytics workspace show -n "$flowlog_workspace" -g "$rg" &>/dev/null; then
    log_debug "Creating Log Analytics workspace $flowlog_workspace..."
    az monitor log-analytics workspace create -n "$flowlog_workspace" -g "$rg" -l "$location" -o none
else
    log_debug "Log Analytics workspace $flowlog_workspace already exists."
fi

# Hub1 VNet Flow Log
log_debug "Configuring flow log for $hub1_name..."
if az network watcher flow-log show --name "${hub1_name}-flowlog" -l "$location" &>/dev/null; then
    log_debug "Flow log ${hub1_name}-flowlog already exists."
else
    az network watcher flow-log create -l "$location" -n "${hub1_name}-flowlog" \
        --vnet "$hub1_name" --resource-group "$rg" \
        --storage-account "$flowlog_storage1" \
        --workspace "$flowlog_workspace" \
        --interval 10 --traffic-analytics true -o none
fi

# Hub2 VNet Flow Log (may need a separate storage account if in a different region)
if [[ "$create_hub2" == "yes" ]]; then
    if [[ "$location2" == "$location" ]]; then
        flowlog_storage2="$flowlog_storage1"
    else
        flowlog_storage2="${rg}flowlogs2"
        flowlog_storage2=$(echo "$flowlog_storage2" | tr -cd 'a-z0-9' | head -c 24)
        if ! az storage account show -n "$flowlog_storage2" -g "$rg" &>/dev/null; then
            log_debug "Creating storage account $flowlog_storage2 in $location2..."
            az storage account create -n "$flowlog_storage2" -g "$rg" -l "$location2" \
                --sku Standard_LRS --kind StorageV2 -o none
        else
            log_debug "Storage account $flowlog_storage2 already exists."
        fi
    fi

    log_debug "Configuring flow log for $hub2_name..."
    if az network watcher flow-log show --name "${hub2_name}-flowlog" -l "$location2" &>/dev/null; then
        log_debug "Flow log ${hub2_name}-flowlog already exists."
    else
        az network watcher flow-log create -l "$location2" -n "${hub2_name}-flowlog" \
            --vnet "$hub2_name" --resource-group "$rg" \
            --storage-account "$flowlog_storage2" \
            --workspace "$flowlog_workspace" \
            --interval 10 --traffic-analytics true -o none
    fi
fi

log_debug "VNet Flow Logs configured."

##############################################
# On-premises VPN Simulation
##############################################

if [[ "$create_vpn" == "yes" ]]; then
    log_info "Deploying on-premises VPN simulation..."

    vpn_shared_key=$(openssl rand -base64 24)

    # Get the GW route table name from Bicep outputs
    hub1_gw_rt_name=$(echo "$hub1_outputs" | jq -r '.hubGwRtName.value')

    # Create GatewaySubnet in hub1 (idempotent - won't fail if it exists)
    log_debug "Creating GatewaySubnet in $hub1_name..."
    if ! az network vnet subnet show -g $rg --vnet-name $hub1_name -n GatewaySubnet &>/dev/null; then
        az network vnet subnet create -g $rg --vnet-name $hub1_name \
            -n GatewaySubnet --address-prefix $hub1_gw_subnet_prefix \
            --route-table "$hub1_gw_rt_name" -o none
    else
        log_debug "GatewaySubnet already exists, updating route table association..."
        az network vnet subnet update -g $rg --vnet-name $hub1_name \
            -n GatewaySubnet --route-table "$hub1_gw_rt_name" -o none
    fi

    log_debug "Creating on-premises VNet..."
    if ! az network vnet show -g $rg -n $onprem_vnet_name &>/dev/null; then
        az network vnet create -g $rg -n $onprem_vnet_name --address-prefix $onprem_vnet_prefix \
            --subnet-name vm --subnet-prefix $onprem_vm_subnet_prefix \
            -l $location -o none
        az network vnet subnet create -g $rg --vnet-name $onprem_vnet_name \
            -n GatewaySubnet --address-prefix $onprem_gw_subnet_prefix -o none
    else
        log_debug "On-premises VNet already exists, skipping creation."
    fi

    log_debug "Creating VPN Gateway public IPs..."
    az network public-ip create -n hub-vpngw-pip -g $rg -l $location \
        --sku Standard --allocation-method Static -o none
    az network public-ip create -n onprem-vpngw-pip -g $rg -l $location \
        --sku Standard --allocation-method Static -o none

    # VPN gateways: only create if they don't exist (takes 20-40 min, skip on redeployment)
    hub_vpngw_exists=false
    onprem_vpngw_exists=false
    az network vnet-gateway show -n hub-vpngw -g $rg &>/dev/null && hub_vpngw_exists=true
    az network vnet-gateway show -n onprem-vpngw -g $rg &>/dev/null && onprem_vpngw_exists=true

    if ! $hub_vpngw_exists || ! $onprem_vpngw_exists; then
        log_info "Creating VPN Gateways (this takes 20-40 minutes)..."
        if ! $hub_vpngw_exists; then
            az network vnet-gateway create -n hub-vpngw -g $rg --vnet $hub1_name \
                --public-ip-address hub-vpngw-pip --gateway-type Vpn --vpn-type RouteBased \
                --sku VpnGw1 --no-wait -o none
        fi
        if ! $onprem_vpngw_exists; then
            az network vnet-gateway create -n onprem-vpngw -g $rg --vnet $onprem_vnet_name \
                --public-ip-address onprem-vpngw-pip --gateway-type Vpn --vpn-type RouteBased \
                --sku VpnGw1 --no-wait -o none
        fi

        log_debug "Waiting for VPN Gateways to be provisioned..."
        az network vnet-gateway wait -n hub-vpngw -g $rg --created 2>/dev/null
        az network vnet-gateway wait -n onprem-vpngw -g $rg --created 2>/dev/null
        log_debug "VPN Gateways provisioned."
    else
        log_debug "VPN Gateways already exist, skipping creation."
    fi

    hub_vpngw_pip=$(az network public-ip show -n hub-vpngw-pip -g $rg --query ipAddress -o tsv)
    onprem_vpngw_pip=$(az network public-ip show -n onprem-vpngw-pip -g $rg --query ipAddress -o tsv)
    log_debug "Hub VPN GW PIP: $hub_vpngw_pip"
    log_debug "On-prem VPN GW PIP: $onprem_vpngw_pip"

    log_debug "Configuring local network gateways..."
    if az network local-gateway show -n onprem-lgw -g $rg &>/dev/null; then
        log_debug "Local gateway onprem-lgw already exists, skipping."
    else
        az network local-gateway create -n onprem-lgw -g $rg -l $location \
            --gateway-ip-address $onprem_vpngw_pip \
            --local-address-prefixes $onprem_vnet_prefix -o none
    fi
    if az network local-gateway show -n hub-lgw -g $rg &>/dev/null; then
        log_debug "Local gateway hub-lgw already exists, skipping."
    else
        az network local-gateway create -n hub-lgw -g $rg -l $location \
            --gateway-ip-address $hub_vpngw_pip \
            --local-address-prefixes $hub1_prefix $spoke1_prefix $spoke2_prefix -o none
    fi

    log_debug "Creating VPN connections..."
    if az network vpn-connection show -n hub2onprem -g $rg &>/dev/null; then
        log_debug "VPN connection hub2onprem already exists, skipping."
    else
        az network vpn-connection create -n hub2onprem -g $rg -l $location \
            --vnet-gateway1 hub-vpngw --local-gateway2 onprem-lgw \
            --shared-key "$vpn_shared_key" -o none
    fi
    if az network vpn-connection show -n onprem2hub -g $rg &>/dev/null; then
        log_debug "VPN connection onprem2hub already exists, skipping."
    else
        az network vpn-connection create -n onprem2hub -g $rg -l $location \
            --vnet-gateway1 onprem-vpngw --local-gateway2 hub-lgw \
            --shared-key "$vpn_shared_key" -o none
    fi
    log_debug "VPN connections configured."

    # Add NVA routes: spoke traffic to on-premises goes via NVA in the hub
    log_debug "Adding NVA routes for spoke-to-onprem traffic..."
    for rt in ${spoke1_name}-rt ${spoke2_name}-rt; do
        ensure_route "$rt" "to-onprem" "$onprem_vnet_prefix" "$hub1_nva_private_ip"
    done
fi

##############################################
# Verify NVA Configuration (via az vm run-command)
##############################################

if [[ "$debug" == "yes" ]]; then
    log_debug "Verifying NVA configuration via 'az vm run-command'..."

    # Helper to extract stdout from run-command output
    extract_stdout() {
        local output="$1"
        output="${output#*\[stdout\]}"
        output="${output%%\[stderr\]*}"
        echo "$output"
    }

    hub1_result=$(az vm run-command invoke -g "$rg" -n "$hub1_nva_name" \
        --command-id RunShellScript \
        --scripts "sysctl -n net.ipv4.ip_forward; echo '---'; sudo iptables -t nat -L POSTROUTING -n" \
        --query 'value[0].message' -o tsv --only-show-errors 2>/dev/null) || hub1_result=""
    hub1_stdout=$(extract_stdout "$hub1_result")
    log_debug "Hub1 NVA ($hub1_nva_name) IP forwarding + iptables:"
    echo "$hub1_stdout"

    if [[ "$create_hub2" == "yes" ]]; then
        hub2_result=$(az vm run-command invoke -g "$rg" -n "$hub2_nva_name" \
            --command-id RunShellScript \
            --scripts "sysctl -n net.ipv4.ip_forward; echo '---'; sudo iptables -t nat -L POSTROUTING -n" \
            --query 'value[0].message' -o tsv --only-show-errors 2>/dev/null) || hub2_result=""
        hub2_stdout=$(extract_stdout "$hub2_result")
        log_debug "Hub2 NVA ($hub2_nva_name) IP forwarding + iptables:"
        echo "$hub2_stdout"
    fi
fi

##############################################
# Summary
##############################################

log_info "Deployment complete. Summary:"
log_info "Hub1 ($location):"
log_info "  Hub VNet:  $hub1_name ($hub1_prefix)"
log_info "  Spoke1:    $spoke1_name ($spoke1_prefix)"
log_info "  Spoke2:    $spoke2_name ($spoke2_prefix)"
log_info "  VNRA:      $hub1_vnra_name (IP: $vnra1_ip)"
log_info "  NVA VM:    $hub1_nva_name (PIP: $hub1_nva_pip, Private: $hub1_nva_private_ip)"

if [[ "$create_hub2" == "yes" ]]; then
    log_info "Hub2 ($location2):"
    log_info "  Hub VNet:  $hub2_name ($hub2_prefix)"
    log_info "  Spoke3:    $spoke3_name ($spoke3_prefix)"
    log_info "  Spoke4:    $spoke4_name ($spoke4_prefix)"
    log_info "  VNRA:      $hub2_vnra_name (IP: $vnra2_ip)"
    log_info "  NVA VM:    $hub2_nva_name (PIP: $hub2_nva_pip, Private: $hub2_nva_private_ip)"
fi

if [[ "$create_vpn" == "yes" ]]; then
    log_info "VPN / On-premises:"
    log_info "  On-prem VNet: $onprem_vnet_name ($onprem_vnet_prefix)"
    log_info "  Hub VPN GW:   hub-vpngw"
    log_info "  On-prem VPN GW: onprem-vpngw"
fi

log_info "To run tests use the run_tests.sh script"
