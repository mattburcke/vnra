#!/usr/bin/env bash
############################################################################
# set_scenario.sh - Switch between VNRA test routing scenarios
#
# Modifies route tables in the VNRA test environment to implement one of:
#   Scenario 1: Forwarding via NVA + VNet peerings (VNRA bypassed)
#   Scenario 2: Forwarding via VNRA (default infrastructure setup)
#   Scenario 3: Forwarding via VNRA + NVA chain (spoke → VNRA → NVA → dest)
#   Scenario 4: Like scenario 3, but onprem traffic also via VNRA + NVA
#
############################################################################

set -e

# Defaults
rg=vnra
scenario=""
debug=no

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -s=*|--scenario=*)
            scenario="${1#*=}"
            ;;
        -g=*|--resource-group=*)
            rg="${1#*=}"
            ;;
        --debug|--debug=yes)
            debug=yes
            ;;
        --describe|-D)
            describe=yes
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

##############################################
# Help
##############################################

if [[ "$help" == "yes" ]]; then
    echo "Usage: ./set_scenario.sh -s=<1|2|3|4> [-g=resource_group] [--debug]"
    echo ""
    echo "Scenarios:"
    echo "  1  Forwarding via NVA + VNet peerings (VNRA not in the data path)"
    echo "  2  Forwarding via VNRA (default infrastructure setup)"
    echo "  3  Forwarding via VNRA + NVA chain (spoke -> VNRA -> NVA -> destination)"
    echo "  4  Like scenario 3, but onprem traffic also via VNRA + NVA -> VPN gateway"
    echo ""
    echo "Examples:"
    echo "  ./set_scenario.sh -s=1 -g=vnra --debug"
    echo "  ./set_scenario.sh --scenario=2"
    echo "  ./set_scenario.sh -s=3 --describe"
    exit
fi

##############################################
# Scenario descriptions
##############################################

function describe_scenario() {
    case $1 in
        1)
            echo "Scenario 1: Forwarding via VNet peerings (no VNRA)"
            echo ""
            echo "  The VNRA is NOT in the data path. Routes to directly peered VNets"
            echo "  (local spokes and the hub) are deleted so that system peering routes"
            echo "  are used. Only cross-hub routes remain, pointing to the remote NVA."
            echo ""
            echo "  Data path (intra-hub):  spoke -> destination spoke (via VNet peering)"
            echo "  Data path (cross-hub):  spoke -> NVA1 -> NVA2 -> destination spoke"
            echo "  Data path (onprem):     spoke -> NVA -> VPN gateway"
            echo ""
            echo "  Route table changes:"
            echo "    Spoke RTs:    local peered routes deleted (peering used);"
            echo "                  cross-hub routes -> local NVA"
            echo "    Hub VM RTs:   local spoke routes deleted;"
            echo "                  cross-hub routes -> remote hub NVA"
            echo "    VNRA RTs:     cleared (not used)"
            echo "    GW Subnet RT: spoke routes -> NVA"
            ;;
        2)
            echo "Scenario 2: Forwarding via VNRA (default)"
            echo ""
            echo "  The VNRA handles all spoke-to-spoke routing. Spoke route tables"
            echo "  point to the VNRA as next-hop. Cross-hub traffic is forwarded"
            echo "  between VNRAs. The NVA is only used for onprem traffic."
            echo ""
            echo "  Data path (intra-hub):  spoke -> VNRA -> destination spoke"
            echo "  Data path (cross-hub):  spoke -> VNRA1 -> VNRA2 -> destination spoke"
            echo "  Data path (onprem):     spoke -> NVA -> VPN gateway"
            echo ""
            echo "  Route table changes:"
            echo "    Spoke RTs:    all routes -> local VNRA (onprem stays -> NVA)"
            echo "    Hub VM RTs:   local spoke routes -> local VNRA"
            echo "    VNRA RTs:     cross-hub routes -> remote VNRA"
            echo "    GW Subnet RT: spoke routes -> VNRA"
            ;;
        3)
            echo "Scenario 3: Onprem via VNRA (no NVA)"
            echo ""
            echo "  Spoke-to-spoke routing is the same as scenario 2 (via VNRA)."
            echo "  On-premises traffic from spokes goes through the VNRA directly"
            echo "  to the VPN gateway, bypassing the NVA entirely."
            echo ""
            echo "  Data path (intra-hub):  spoke -> VNRA -> destination spoke"
            echo "  Data path (cross-hub):  spoke -> VNRA1 -> VNRA2 -> destination spoke"
            echo "  Data path (onprem):     spoke -> VNRA -> VPN gateway"
            echo ""
            echo "  Route table changes:"
            echo "    Spoke RTs:    all routes (incl. onprem) -> local VNRA"
            echo "    Hub VM RTs:   local spoke routes -> local VNRA"
            echo "    VNRA RTs:     cross-hub routes -> remote VNRA (no onprem route)"
            echo "    GW Subnet RT: spoke routes -> VNRA"
            ;;
        4)
            echo "Scenario 4: Onprem via VNRA + NVA chain"
            echo ""
            echo "  Spoke-to-spoke routing is the same as scenario 2 (via VNRA)."
            echo "  On-premises traffic from spokes goes through the VNRA, then"
            echo "  to the NVA for inspection, and finally to the VPN gateway."
            echo ""
            echo "  Data path (intra-hub):  spoke -> VNRA -> destination spoke"
            echo "  Data path (cross-hub):  spoke -> VNRA1 -> VNRA2 -> destination spoke"
            echo "  Data path (onprem):     spoke -> VNRA -> NVA -> VPN gateway"
            echo ""
            echo "  Route table changes:"
            echo "    Spoke RTs:    ALL routes (incl. onprem) -> local VNRA"
            echo "    Hub VM RTs:   local spoke routes -> local VNRA"
            echo "    VNRA RTs:     cross-hub routes -> remote VNRA;"
            echo "                  onprem -> local NVA"
            echo "    GW Subnet RT: spoke routes -> NVA"
            ;;
    esac
}

##############################################
# Validation
##############################################

if [[ "$describe" == "yes" ]]; then
    if [[ -z "$scenario" ]]; then
        for s in 1 2 3 4; do
            describe_scenario "$s"
            echo ""
        done
    else
        describe_scenario "$scenario"
    fi
    exit
fi

if [[ -z "$scenario" ]] || [[ ! "$scenario" =~ ^[1234]$ ]]; then
    log_error "Scenario must be 1, 2, 3, or 4. Use -s=<1|2|3|4> or --scenario=<1|2|3|4>"
    exit 1
fi

if ! az group show -n "$rg" &>/dev/null; then
    log_error "Resource group $rg not found."
    exit 1
fi

##############################################
# Variables (must match infra_main.sh)
##############################################

# Network prefixes
hub1_prefix="10.1.0.0/24"
hub2_prefix="10.2.0.0/24"
spoke1_prefix="10.1.1.0/24"
spoke2_prefix="10.1.2.0/24"
spoke3_prefix="10.2.1.0/24"
spoke4_prefix="10.2.2.0/24"
onprem_vnet_prefix="192.168.0.0/24"

# VNRA IPs (first usable IP in each VNRA subnet)
vnra1_ip="10.1.0.4"
vnra2_ip="10.2.0.4"

# NVA VM names
hub1_nva_name=hubvm1
hub2_nva_name=hub2vm1

# Route table names (must match Bicep naming: ${hubName}vm-rt, ${hubName}vnra-rt, ${spokeName}-rt)
spoke1_rt="spoke1-rt"
spoke2_rt="spoke2-rt"
spoke3_rt="spoke3-rt"
spoke4_rt="spoke4-rt"
hub1vm_rt="hubvm-rt"
hub2vm_rt="hub2vm-rt"
hub1vnra_rt="hubvnra-rt"
hub2vnra_rt="hub2vnra-rt"
hub1gw_rt="hubgw-rt"

##############################################
# Discover NVA private IPs
##############################################

log_debug "Discovering NVA private IPs..."
hub1_nva_ip=$(az vm list-ip-addresses -g "$rg" -n "$hub1_nva_name" \
    --query "[0].virtualMachine.network.privateIpAddresses[0]" -o tsv 2>/dev/null) || hub1_nva_ip=""
if [[ -z "$hub1_nva_ip" ]]; then
    log_error "Could not discover hub1 NVA IP. Is $hub1_nva_name deployed in $rg?"
    exit 1
fi
log_debug "Hub1 NVA IP: $hub1_nva_ip"

# Check if hub2 exists
hub2_exists=false
hub2_nva_ip=""
if az network vnet show -g "$rg" -n hub2 &>/dev/null; then
    hub2_exists=true
    hub2_nva_ip=$(az vm list-ip-addresses -g "$rg" -n "$hub2_nva_name" \
        --query "[0].virtualMachine.network.privateIpAddresses[0]" -o tsv 2>/dev/null) || hub2_nva_ip=""
    if [[ -z "$hub2_nva_ip" ]]; then
        log_warn "Hub2 VNet exists but could not discover hub2 NVA IP."
    else
        log_debug "Hub2 NVA IP: $hub2_nva_ip"
    fi
fi

# Check if GatewaySubnet route table exists (only when VPN/onprem is deployed)
gw_rt_exists=false
if az network route-table show -g "$rg" -n "$hub1gw_rt" &>/dev/null; then
    gw_rt_exists=true
    log_debug "GatewaySubnet route table found: $hub1gw_rt"
fi

##############################################
# Helper functions
##############################################

# Update all VirtualAppliance routes in a route table to a new next-hop IP.
# Skips routes whose name contains the optional skip pattern (e.g., "onprem").
function update_routes() {
    local rt_name=$1
    local nexthop=$2
    local skip_pattern=${3:-""}

    local routes
    routes=$(az network route-table route list -g "$rg" --route-table-name "$rt_name" \
        --query "[?nextHopType=='VirtualAppliance'].name" -o tsv 2>/dev/null) || return 0

    while IFS= read -r route_name; do
        [[ -z "$route_name" ]] && continue
        if [[ -n "$skip_pattern" && "$route_name" == *"$skip_pattern"* ]]; then
            log_debug "  Skipping $rt_name/$route_name (matches '$skip_pattern')"
            continue
        fi
        log_debug "  Updating $rt_name/$route_name -> $nexthop"
        az network route-table route update -g "$rg" --route-table-name "$rt_name" -n "$route_name" \
            --next-hop-ip-address "$nexthop" -o none
    done <<< "$routes"
}

# Create or update a VirtualAppliance route (idempotent).
function ensure_route() {
    local rt_name=$1
    local route_name=$2
    local prefix=$3
    local nexthop=$4

    if az network route-table route show -g "$rg" --route-table-name "$rt_name" -n "$route_name" &>/dev/null; then
        log_debug "  Updating $rt_name/$route_name -> $prefix via $nexthop"
        az network route-table route update -g "$rg" --route-table-name "$rt_name" -n "$route_name" \
            --next-hop-ip-address "$nexthop" -o none
    else
        log_debug "  Creating $rt_name/$route_name -> $prefix via $nexthop"
        az network route-table route create -g "$rg" --route-table-name "$rt_name" -n "$route_name" \
            --address-prefix "$prefix" --next-hop-type VirtualAppliance --next-hop-ip-address "$nexthop" -o none
    fi
}

# Delete a route if it exists (no error if missing).
function delete_route() {
    local rt_name=$1
    local route_name=$2

    if az network route-table route show -g "$rg" --route-table-name "$rt_name" -n "$route_name" &>/dev/null; then
        log_debug "  Deleting $rt_name/$route_name"
        az network route-table route delete -g "$rg" --route-table-name "$rt_name" -n "$route_name" -o none
    fi
}

# Delete all VirtualAppliance routes from a route table.
function clear_va_routes() {
    local rt_name=$1

    local routes
    routes=$(az network route-table route list -g "$rg" --route-table-name "$rt_name" \
        --query "[?nextHopType=='VirtualAppliance'].name" -o tsv 2>/dev/null) || return 0

    while IFS= read -r route_name; do
        [[ -z "$route_name" ]] && continue
        log_debug "  Deleting $rt_name/$route_name"
        az network route-table route delete -g "$rg" --route-table-name "$rt_name" -n "$route_name" -o none
    done <<< "$routes"
}

# Update an existing route's next-hop (no-op if route doesn't exist).
function update_route_if_exists() {
    local rt_name=$1
    local route_name=$2
    local nexthop=$3

    if az network route-table route show -g "$rg" --route-table-name "$rt_name" -n "$route_name" &>/dev/null; then
        log_debug "  Updating $rt_name/$route_name -> $nexthop"
        az network route-table route update -g "$rg" --route-table-name "$rt_name" -n "$route_name" \
            --next-hop-ip-address "$nexthop" -o none
    fi
}

##############################################
# Apply scenario
##############################################

log_info "Applying scenario $scenario to resource group $rg..."

case $scenario in
    1)
        ##########################################################
        # Scenario 1: VNet peerings (no VNRA)
        #
        # Data path (intra-hub):  spoke -> destination (peering)
        # Data path (cross-hub):  spoke -> NVA1 -> NVA2 -> dest
        #
        # Spoke RTs:    delete local peered routes (system peering
        #               routes used); cross-hub routes -> local NVA
        # Hub VM RTs:   delete local spoke routes;
        #               cross-hub routes -> remote hub NVA
        # VNRA RTs:     clear (VNRA is not in the data path)
        ##########################################################

        log_info "Scenario 1: Forwarding via VNet peerings"

        # --- Hub1 spoke RTs: delete local peered routes, set cross-hub -> NVA ---
        log_debug "Updating hub1 spoke route tables..."
        delete_route "$spoke1_rt" "to-spoke2"
        delete_route "$spoke1_rt" "to-hub"
        delete_route "$spoke2_rt" "to-spoke1"
        delete_route "$spoke2_rt" "to-hub"

        # Restore onprem routes to NVA (may have been changed by scenario 4)
        update_route_if_exists "$spoke1_rt" "to-onprem" "$hub1_nva_ip"
        update_route_if_exists "$spoke2_rt" "to-onprem" "$hub1_nva_ip"

        # Hub1 VM RT: delete local spoke routes
        log_debug "Updating hub1 VM route table..."
        delete_route "$hub1vm_rt" "to-spoke1"
        delete_route "$hub1vm_rt" "to-spoke2"

        # Hub1 VNRA RT: clear
        log_debug "Clearing hub1 VNRA route table..."
        clear_va_routes "$hub1vnra_rt"

        # GatewaySubnet RT: spoke routes -> NVA (return path symmetry)
        if $gw_rt_exists; then
            log_debug "Updating GatewaySubnet route table -> NVA..."
            ensure_route "$hub1gw_rt" "to-spoke1" "$spoke1_prefix" "$hub1_nva_ip"
            ensure_route "$hub1gw_rt" "to-spoke2" "$spoke2_prefix" "$hub1_nva_ip"
        fi

        if $hub2_exists && [[ -n "$hub2_nva_ip" ]]; then
            # Hub1 spoke RTs: cross-hub routes -> hub1 NVA
            ensure_route "$spoke1_rt" "to-spoke3" "$spoke3_prefix" "$hub1_nva_ip"
            ensure_route "$spoke1_rt" "to-spoke4" "$spoke4_prefix" "$hub1_nva_ip"
            ensure_route "$spoke1_rt" "to-hub2"   "$hub2_prefix"   "$hub1_nva_ip"
            ensure_route "$spoke2_rt" "to-spoke3" "$spoke3_prefix" "$hub1_nva_ip"
            ensure_route "$spoke2_rt" "to-spoke4" "$spoke4_prefix" "$hub1_nva_ip"
            ensure_route "$spoke2_rt" "to-hub2"   "$hub2_prefix"   "$hub1_nva_ip"

            # Hub1 VM RT: cross-hub routes -> hub2 NVA
            ensure_route "$hub1vm_rt" "to-spoke3" "$spoke3_prefix" "$hub2_nva_ip"
            ensure_route "$hub1vm_rt" "to-spoke4" "$spoke4_prefix" "$hub2_nva_ip"
            ensure_route "$hub1vm_rt" "to-hub2"   "$hub2_prefix"   "$hub2_nva_ip"

            # --- Hub2 spoke RTs: delete local peered routes, set cross-hub -> NVA ---
            log_debug "Updating hub2 spoke route tables..."
            delete_route "$spoke3_rt" "to-spoke4"
            delete_route "$spoke3_rt" "to-hub2"
            delete_route "$spoke4_rt" "to-spoke3"
            delete_route "$spoke4_rt" "to-hub2"
            ensure_route "$spoke3_rt" "to-spoke1" "$spoke1_prefix" "$hub2_nva_ip"
            ensure_route "$spoke3_rt" "to-spoke2" "$spoke2_prefix" "$hub2_nva_ip"
            ensure_route "$spoke3_rt" "to-hub"    "$hub1_prefix"   "$hub2_nva_ip"
            ensure_route "$spoke4_rt" "to-spoke1" "$spoke1_prefix" "$hub2_nva_ip"
            ensure_route "$spoke4_rt" "to-spoke2" "$spoke2_prefix" "$hub2_nva_ip"
            ensure_route "$spoke4_rt" "to-hub"    "$hub1_prefix"   "$hub2_nva_ip"

            # Hub2 VM RT: delete local spoke routes, add cross-hub routes
            log_debug "Updating hub2 VM route table..."
            delete_route "$hub2vm_rt" "to-spoke3"
            delete_route "$hub2vm_rt" "to-spoke4"
            ensure_route "$hub2vm_rt" "to-spoke1" "$spoke1_prefix" "$hub1_nva_ip"
            ensure_route "$hub2vm_rt" "to-spoke2" "$spoke2_prefix" "$hub1_nva_ip"
            ensure_route "$hub2vm_rt" "to-hub"    "$hub1_prefix"   "$hub1_nva_ip"

            # Hub2 VNRA RT: clear
            log_debug "Clearing hub2 VNRA route table..."
            clear_va_routes "$hub2vnra_rt"
        fi
        ;;

    2)
        ##########################################################
        # Scenario 2: VNRA forwarding (default infrastructure)
        #
        # Data path:  spoke -> VNRA -> destination
        #
        # Spoke RTs:    all routes -> local VNRA
        # Hub VM RTs:   local spoke routes -> local VNRA;
        #               delete cross-hub routes (left from scenario 1)
        # VNRA RTs:     cross-hub routes -> remote VNRA;
        #               delete local spoke routes (left from scenario 3)
        ##########################################################

        log_info "Scenario 2: Forwarding via VNRA"

        # --- Hub1 ---
        log_debug "Updating hub1 spoke route tables -> VNRA..."
        update_routes "$spoke1_rt" "$vnra1_ip" "onprem"
        update_routes "$spoke2_rt" "$vnra1_ip" "onprem"
        # Recreate local peered routes (may have been deleted by scenario 1)
        ensure_route "$spoke1_rt" "to-spoke2" "$spoke2_prefix" "$vnra1_ip"
        ensure_route "$spoke1_rt" "to-hub"    "$hub1_prefix"   "$vnra1_ip"
        ensure_route "$spoke2_rt" "to-spoke1" "$spoke1_prefix" "$vnra1_ip"
        ensure_route "$spoke2_rt" "to-hub"    "$hub1_prefix"   "$vnra1_ip"

        # Restore onprem routes to NVA (may have been changed by scenario 4)
        update_route_if_exists "$spoke1_rt" "to-onprem" "$hub1_nva_ip"
        update_route_if_exists "$spoke2_rt" "to-onprem" "$hub1_nva_ip"

        # Hub1 VM RT: restore local spoke routes, clean up cross-hub routes
        log_debug "Updating hub1 VM route table..."
        ensure_route "$hub1vm_rt" "to-spoke1" "$spoke1_prefix" "$vnra1_ip"
        ensure_route "$hub1vm_rt" "to-spoke2" "$spoke2_prefix" "$vnra1_ip"
        delete_route "$hub1vm_rt" "to-spoke3"
        delete_route "$hub1vm_rt" "to-spoke4"
        delete_route "$hub1vm_rt" "to-hub2"

        # Hub1 VNRA RT: cross-hub routes -> VNRA2, clean up local spoke routes
        log_debug "Updating hub1 VNRA route table..."
        delete_route "$hub1vnra_rt" "to-spoke1"
        delete_route "$hub1vnra_rt" "to-spoke2"
        delete_route "$hub1vnra_rt" "to-hub2"
        delete_route "$hub1vnra_rt" "to-onprem"
        if $hub2_exists; then
            ensure_route "$hub1vnra_rt" "to-spoke3" "$spoke3_prefix" "$vnra2_ip"
            ensure_route "$hub1vnra_rt" "to-spoke4" "$spoke4_prefix" "$vnra2_ip"
        fi

        # GatewaySubnet RT: spoke routes -> VNRA (return path symmetry)
        if $gw_rt_exists; then
            log_debug "Updating GatewaySubnet route table -> VNRA..."
            ensure_route "$hub1gw_rt" "to-spoke1" "$spoke1_prefix" "$vnra1_ip"
            ensure_route "$hub1gw_rt" "to-spoke2" "$spoke2_prefix" "$vnra1_ip"
        fi

        if $hub2_exists && [[ -n "$hub2_nva_ip" ]]; then
            # --- Hub2 ---
            log_debug "Updating hub2 spoke route tables -> VNRA..."
            update_routes "$spoke3_rt" "$vnra2_ip" "onprem"
            update_routes "$spoke4_rt" "$vnra2_ip" "onprem"
            # Recreate local peered routes (may have been deleted by scenario 1)
            ensure_route "$spoke3_rt" "to-spoke4" "$spoke4_prefix" "$vnra2_ip"
            ensure_route "$spoke3_rt" "to-hub2"   "$hub2_prefix"   "$vnra2_ip"
            ensure_route "$spoke4_rt" "to-spoke3" "$spoke3_prefix" "$vnra2_ip"
            ensure_route "$spoke4_rt" "to-hub2"   "$hub2_prefix"   "$vnra2_ip"

            # Hub2 VM RT: restore local spoke routes, clean up cross-hub routes
            log_debug "Updating hub2 VM route table..."
            ensure_route "$hub2vm_rt" "to-spoke3" "$spoke3_prefix" "$vnra2_ip"
            ensure_route "$hub2vm_rt" "to-spoke4" "$spoke4_prefix" "$vnra2_ip"
            delete_route "$hub2vm_rt" "to-spoke1"
            delete_route "$hub2vm_rt" "to-spoke2"
            delete_route "$hub2vm_rt" "to-hub"

            # Hub2 VNRA RT: cross-hub routes -> VNRA1, clean up local spoke routes
            log_debug "Updating hub2 VNRA route table..."
            delete_route "$hub2vnra_rt" "to-spoke3"
            delete_route "$hub2vnra_rt" "to-spoke4"
            delete_route "$hub2vnra_rt" "to-hub"
            ensure_route "$hub2vnra_rt" "to-spoke1" "$spoke1_prefix" "$vnra1_ip"
            ensure_route "$hub2vnra_rt" "to-spoke2" "$spoke2_prefix" "$vnra1_ip"
        fi
        ;;

    3)
        ##########################################################
        # Scenario 3: Onprem via VNRA (no NVA)
        #
        # Spoke-to-spoke is the same as scenario 2.
        # Onprem data path:  spoke -> VNRA -> VPN gateway
        #
        # Spoke RTs:    all routes (incl. onprem) -> local VNRA
        # Hub VM RTs:   local spoke routes -> local VNRA
        # VNRA RTs:     cross-hub -> remote VNRA; no onprem route
        #               (gateway propagation provides VPN routes)
        ##########################################################

        log_info "Scenario 3: Onprem via VNRA (no NVA)"

        # --- Hub1 ---
        # No skip pattern: onprem route also points to VNRA
        log_debug "Updating hub1 spoke route tables -> VNRA (including onprem)..."
        update_routes "$spoke1_rt" "$vnra1_ip"
        update_routes "$spoke2_rt" "$vnra1_ip"
        # Recreate local peered routes (may have been deleted by scenario 1)
        ensure_route "$spoke1_rt" "to-spoke2" "$spoke2_prefix" "$vnra1_ip"
        ensure_route "$spoke1_rt" "to-hub"    "$hub1_prefix"   "$vnra1_ip"
        ensure_route "$spoke2_rt" "to-spoke1" "$spoke1_prefix" "$vnra1_ip"
        ensure_route "$spoke2_rt" "to-hub"    "$hub1_prefix"   "$vnra1_ip"

        # Hub1 VM RT: restore local spoke routes, clean up cross-hub routes
        log_debug "Updating hub1 VM route table..."
        ensure_route "$hub1vm_rt" "to-spoke1" "$spoke1_prefix" "$vnra1_ip"
        ensure_route "$hub1vm_rt" "to-spoke2" "$spoke2_prefix" "$vnra1_ip"
        delete_route "$hub1vm_rt" "to-spoke3"
        delete_route "$hub1vm_rt" "to-spoke4"
        delete_route "$hub1vm_rt" "to-hub2"

        # Hub1 VNRA RT: cross-hub -> VNRA2, clean up NVA routes from scenario 4
        log_debug "Updating hub1 VNRA route table..."
        delete_route "$hub1vnra_rt" "to-spoke1"
        delete_route "$hub1vnra_rt" "to-spoke2"
        delete_route "$hub1vnra_rt" "to-hub2"
        delete_route "$hub1vnra_rt" "to-onprem"
        if $hub2_exists; then
            ensure_route "$hub1vnra_rt" "to-spoke3" "$spoke3_prefix" "$vnra2_ip"
            ensure_route "$hub1vnra_rt" "to-spoke4" "$spoke4_prefix" "$vnra2_ip"
        fi

        # GatewaySubnet RT: spoke routes -> VNRA (return path symmetry)
        if $gw_rt_exists; then
            log_debug "Updating GatewaySubnet route table -> VNRA..."
            ensure_route "$hub1gw_rt" "to-spoke1" "$spoke1_prefix" "$vnra1_ip"
            ensure_route "$hub1gw_rt" "to-spoke2" "$spoke2_prefix" "$vnra1_ip"
        fi

        if $hub2_exists && [[ -n "$hub2_nva_ip" ]]; then
            # --- Hub2 ---
            log_debug "Updating hub2 spoke route tables -> VNRA..."
            update_routes "$spoke3_rt" "$vnra2_ip" "onprem"
            update_routes "$spoke4_rt" "$vnra2_ip" "onprem"
            # Recreate local peered routes (may have been deleted by scenario 1)
            ensure_route "$spoke3_rt" "to-spoke4" "$spoke4_prefix" "$vnra2_ip"
            ensure_route "$spoke3_rt" "to-hub2"   "$hub2_prefix"   "$vnra2_ip"
            ensure_route "$spoke4_rt" "to-spoke3" "$spoke3_prefix" "$vnra2_ip"
            ensure_route "$spoke4_rt" "to-hub2"   "$hub2_prefix"   "$vnra2_ip"

            # Hub2 VM RT: restore local spoke routes, clean up cross-hub routes
            log_debug "Updating hub2 VM route table..."
            ensure_route "$hub2vm_rt" "to-spoke3" "$spoke3_prefix" "$vnra2_ip"
            ensure_route "$hub2vm_rt" "to-spoke4" "$spoke4_prefix" "$vnra2_ip"
            delete_route "$hub2vm_rt" "to-spoke1"
            delete_route "$hub2vm_rt" "to-spoke2"
            delete_route "$hub2vm_rt" "to-hub"

            # Hub2 VNRA RT: cross-hub -> VNRA1, clean up NVA routes
            log_debug "Updating hub2 VNRA route table..."
            delete_route "$hub2vnra_rt" "to-spoke3"
            delete_route "$hub2vnra_rt" "to-spoke4"
            delete_route "$hub2vnra_rt" "to-hub"
            ensure_route "$hub2vnra_rt" "to-spoke1" "$spoke1_prefix" "$vnra1_ip"
            ensure_route "$hub2vnra_rt" "to-spoke2" "$spoke2_prefix" "$vnra1_ip"
        fi
        ;;

    4)
        ##########################################################
        # Scenario 4: Onprem via VNRA + NVA chain
        #
        # Spoke-to-spoke is the same as scenario 2.
        # Onprem data path:  spoke -> VNRA -> NVA -> VPN gateway
        #
        # Spoke RTs:    all routes (incl. onprem) -> local VNRA
        # Hub VM RTs:   local spoke routes -> local VNRA
        # VNRA RTs:     cross-hub -> remote VNRA; onprem -> local NVA
        ##########################################################

        log_info "Scenario 4: Onprem via VNRA + NVA chain"

        # --- Hub1 ---
        # No skip pattern: onprem route also points to VNRA
        log_debug "Updating hub1 spoke route tables -> VNRA (including onprem)..."
        update_routes "$spoke1_rt" "$vnra1_ip"
        update_routes "$spoke2_rt" "$vnra1_ip"
        # Recreate local peered routes (may have been deleted by scenario 1)
        ensure_route "$spoke1_rt" "to-spoke2" "$spoke2_prefix" "$vnra1_ip"
        ensure_route "$spoke1_rt" "to-hub"    "$hub1_prefix"   "$vnra1_ip"
        ensure_route "$spoke2_rt" "to-spoke1" "$spoke1_prefix" "$vnra1_ip"
        ensure_route "$spoke2_rt" "to-hub"    "$hub1_prefix"   "$vnra1_ip"

        # Hub1 VM RT: local spoke routes -> VNRA, clean up cross-hub routes
        log_debug "Updating hub1 VM route table..."
        ensure_route "$hub1vm_rt" "to-spoke1" "$spoke1_prefix" "$vnra1_ip"
        ensure_route "$hub1vm_rt" "to-spoke2" "$spoke2_prefix" "$vnra1_ip"
        delete_route "$hub1vm_rt" "to-spoke3"
        delete_route "$hub1vm_rt" "to-spoke4"
        delete_route "$hub1vm_rt" "to-hub2"

        # Hub1 VNRA RT: cross-hub -> VNRA2, onprem -> NVA
        log_debug "Updating hub1 VNRA route table..."
        delete_route "$hub1vnra_rt" "to-spoke1"
        delete_route "$hub1vnra_rt" "to-spoke2"
        delete_route "$hub1vnra_rt" "to-hub2"
        ensure_route "$hub1vnra_rt" "to-onprem" "$onprem_vnet_prefix" "$hub1_nva_ip"
        if $hub2_exists; then
            ensure_route "$hub1vnra_rt" "to-spoke3" "$spoke3_prefix" "$vnra2_ip"
            ensure_route "$hub1vnra_rt" "to-spoke4" "$spoke4_prefix" "$vnra2_ip"
        fi

        # GatewaySubnet RT: spoke routes -> NVA (return path symmetry)
        if $gw_rt_exists; then
            log_debug "Updating GatewaySubnet route table -> NVA..."
            ensure_route "$hub1gw_rt" "to-spoke1" "$spoke1_prefix" "$hub1_nva_ip"
            ensure_route "$hub1gw_rt" "to-spoke2" "$spoke2_prefix" "$hub1_nva_ip"
        fi

        if $hub2_exists && [[ -n "$hub2_nva_ip" ]]; then
            # --- Hub2 (no VPN here, same as scenario 2/3 for hub2) ---
            log_debug "Updating hub2 spoke route tables -> VNRA..."
            update_routes "$spoke3_rt" "$vnra2_ip" "onprem"
            update_routes "$spoke4_rt" "$vnra2_ip" "onprem"
            # Recreate local peered routes (may have been deleted by scenario 1)
            ensure_route "$spoke3_rt" "to-spoke4" "$spoke4_prefix" "$vnra2_ip"
            ensure_route "$spoke3_rt" "to-hub2"   "$hub2_prefix"   "$vnra2_ip"
            ensure_route "$spoke4_rt" "to-spoke3" "$spoke3_prefix" "$vnra2_ip"
            ensure_route "$spoke4_rt" "to-hub2"   "$hub2_prefix"   "$vnra2_ip"

            # Hub2 VM RT: restore local spoke routes, clean up cross-hub routes
            log_debug "Updating hub2 VM route table..."
            ensure_route "$hub2vm_rt" "to-spoke3" "$spoke3_prefix" "$vnra2_ip"
            ensure_route "$hub2vm_rt" "to-spoke4" "$spoke4_prefix" "$vnra2_ip"
            delete_route "$hub2vm_rt" "to-spoke1"
            delete_route "$hub2vm_rt" "to-spoke2"
            delete_route "$hub2vm_rt" "to-hub"

            # Hub2 VNRA RT: cross-hub -> VNRA1, clean up NVA routes
            log_debug "Updating hub2 VNRA route table..."
            delete_route "$hub2vnra_rt" "to-spoke3"
            delete_route "$hub2vnra_rt" "to-spoke4"
            delete_route "$hub2vnra_rt" "to-hub"
            ensure_route "$hub2vnra_rt" "to-spoke1" "$spoke1_prefix" "$vnra1_ip"
            ensure_route "$hub2vnra_rt" "to-spoke2" "$spoke2_prefix" "$vnra1_ip"
        fi
        ;;
esac

log_info "Scenario $scenario applied successfully."
