#!/usr/bin/env bash
############################################################################
# flowlogs.sh - Query VNet Flow Logs from Log Analytics workspace
#
# Runs example KQL queries against the Log Analytics workspace where
# VNet Flow Logs are being sent. Useful for inspecting traffic patterns,
# verifying routing scenarios, and troubleshooting connectivity.
#
# Queries:
#   all        Run all queries (default)
#   summary    Traffic summary by source/destination
#   denied     Denied flows (NSG drops)
#   top        Top talkers by bytes
#   protocols  Traffic breakdown by protocol
#   vnra       Flows through VNRA IPs
#   nva        Flows through NVA IPs
#   cross      Cross-hub traffic (hub1 <-> hub2)
#   onprem     On-premises VPN traffic
#
############################################################################

# Defaults
rg=vnra-test
query=all
debug=no
timespan=PT1H
row_limit=20

# Logging helpers
function log_info()  { echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") INFO:    $*"; }
function log_debug() { if [[ "$debug" == "yes" ]]; then echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") DEBUG:   $*"; fi; }
function log_warn()  { echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") WARNING: $*"; }

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -q=*|--query=*)
            query="${1#*=}"; shift ;;
        -g=*|--resource-group=*)
            rg="${1#*=}"; shift ;;
        -t=*|--timespan=*)
            timespan="${1#*=}"; shift ;;
        -r=*|--row-limit=*)
            row_limit="${1#*=}"; shift ;;
        --debug)
            debug=yes; shift ;;
        -h|--help)
            echo "Usage: ./flowlogs.sh [-q=<query>] [-g=resource_group] [-t=timespan] [--debug]"
            echo ""
            echo "Options:"
            echo "  -q, --query         Query to run: all|summary|denied|top|protocols|vnra|nva|cross|onprem"
            echo "  -g, --resource-group  Resource group (default: vnra-test)"
            echo "  -t, --timespan      Time range in ISO 8601 duration (default: PT1H)"
            echo "                      Examples: PT15M (15 min), PT1H (1 hour), PT24H (24 hours), P7D (7 days)"
            echo "  --debug             Enable debug output"
            echo ""
            echo "Usage examples:"
            echo "  ./flowlogs.sh                              # Run all queries, last 1 hour"
            echo "  ./flowlogs.sh -q=denied -t=PT24H           # Denied flows in last 24 hours"
            echo "  ./flowlogs.sh -q=vnra -g=vnra-test         # VNRA traffic flows"
            echo "  ./flowlogs.sh -q=top -t=PT15M --debug      # Top talkers, last 15 minutes"
            exit 0
            ;;
        *)
            log_warn "Unknown parameter: $1"; shift ;;
    esac
done

# Derive workspace name (must match infra_main.sh convention)
workspace="${rg}-law"

# Verify workspace exists, fall back to first workspace in the resource group
if ! az monitor log-analytics workspace show -n "$workspace" -g "$rg" &>/dev/null; then
    log_debug "Workspace '$workspace' not found, searching resource group..."
    workspace=$(az monitor log-analytics workspace list -g "$rg" \
        --query "[0].name" -o tsv 2>/dev/null)
    if [[ -z "$workspace" ]]; then
        log_warn "No Log Analytics workspace found in resource group '$rg'."
        exit 1
    fi
    log_info "Using workspace: $workspace"
fi

workspace_id=$(az monitor log-analytics workspace show -n "$workspace" -g "$rg" \
    --query customerId -o tsv)
log_debug "Workspace: $workspace (ID: $workspace_id)"
log_info "Querying flow logs (timespan: $timespan)..."

# Known IPs (must match infra_main.sh / set_scenario.sh)
vnra1_ip="10.1.0.4"
vnra2_ip="10.2.0.4"

##############################################
# Color helpers
##############################################

CYAN='\033[0;36m'
NC='\033[0m'

function section() {
    echo ""
    echo -e "${CYAN}=== $1 ===${NC}"
    echo ""
}

##############################################
# Query runner
##############################################

function run_query() {
    local name=$1
    local kql=$2

    section "$name"
    log_debug "KQL: $kql"

    result=$(az monitor log-analytics query -w "$workspace_id" \
        --analytics-query "$kql" --timespan "$timespan" -o table 2>&1) || true

    if [[ -z "$result" ]] || echo "$result" | grep -q "No results"; then
        echo "  (no results)"
    else
        echo "$result"
    fi
}

##############################################
# Queries
##############################################

function query_summary() {
    run_query "Traffic Summary (source -> destination)" \
        "let IpDetailsSubset = NTAIpDetails
        | project Ip, Location, PublicIpDetails;
        NTANetAnalytics
        | where SubType == 'FlowLog'
        // Classify Src/Dest in private/public and optionally filter
        | extend DestType=iff(isnotempty(DestSubnet), 'Private', 'Public')
        | extend SrcType=iff(isnotempty(SrcSubnet), 'Private', 'Public')
        // Standard format for DestPublicIp
        | extend DestPublicIpsList = split(DestPublicIps, ' ')
        | mv-expand DestPublicIpsList
        | extend DestIp = iff(isempty(DestIp), tostring(split(DestPublicIpsList, '|')[0]), DestIp)
        | project-away DestPublicIpsList, DestPublicIps
        // Standard format for SrcPublicIp
        | extend SrcPublicIpsList = split(SrcPublicIps, ' ')
        | mv-expand SrcPublicIpsList
        | extend SrcIp = iff(isempty(SrcIp), tostring(split(SrcPublicIpsList, '|')[0]), SrcIp)
        | project-away SrcPublicIpsList, SrcPublicIps
        // Create 'Direction' field
        | extend Direction = iff(isempty(SrcIp), 'Inbound', 'Outbound')
        // Enrich with NTAIpDetails, both for src and dest
        | lookup kind=leftouter IpDetailsSubset on \$left.DestIp==\$right.Ip
        | lookup kind=leftouter IpDetailsSubset on \$left.SrcIp==\$right.Ip
        // Consolidate Location and IPinfo
        | extend Location = coalesce(Location, Location1) | project-away Location1
        | extend PublicIpDetails = coalesce(PublicIpDetails, PublicIpDetails1) | project-away PublicIpDetails1
        // Summarize
        | summarize FlowCount=count(), TotalBytes=sum(BytesSrcToDest + BytesDestToSrc) by SrcIp, DestIp, DestPort, L4Protocol, PublicIpDetails, Location
        | top $row_limit by FlowCount desc"
}

function query_denied() {
    run_query "Denied Flows (NSG drops)" \
        "NTANetAnalytics
        | where SubType == 'FlowLog'
        | where DeniedInFlows > 0 or DeniedOutFlows > 0
        | summarize DeniedIn=sum(DeniedInFlows), DeniedOut=sum(DeniedOutFlows) by SrcIp, DestIp, DestPort, L4Protocol, AclRule
        | extend TotalDenied=DeniedIn + DeniedOut
        | top $row_limit by TotalDenied desc"
}

function query_private() {
    run_query "Talkers with private IP addresses by bytes" \
        "NTANetAnalytics
        | where SubType == 'FlowLog'
        | where isnotempty(SrcIp) and isnotempty(DestIp)
        | where ipv4_is_private(SrcIp) and ipv4_is_private(DestIp)
        | summarize TotalBytes=sum(BytesSrcToDest+BytesDestToSrc) by SrcIp, DestIp
        | top $row_limit by TotalBytes desc"
}

function query_top() {
    run_query "Traffic Summary (source -> destination)" \
        "let IpDetailsSubset = NTAIpDetails
        | project Ip, Location, PublicIpDetails;
        NTANetAnalytics
        | where SubType == 'FlowLog'
        // Classify Src/Dest in private/public and optionally filter
        | extend DestType=iff(isnotempty(DestSubnet), 'Private', 'Public')
        | extend SrcType=iff(isnotempty(SrcSubnet), 'Private', 'Public')
        // Standard format for DestPublicIp
        | extend DestPublicIpsList = split(DestPublicIps, ' ')
        | mv-expand DestPublicIpsList
        | extend DestIp = iff(isempty(DestIp), tostring(split(DestPublicIpsList, '|')[0]), DestIp)
        | project-away DestPublicIpsList, DestPublicIps
        // Standard format for SrcPublicIp
        | extend SrcPublicIpsList = split(SrcPublicIps, ' ')
        | mv-expand SrcPublicIpsList
        | extend SrcIp = iff(isempty(SrcIp), tostring(split(SrcPublicIpsList, '|')[0]), SrcIp)
        | project-away SrcPublicIpsList, SrcPublicIps
        // Create 'Direction' field
        | extend Direction = iff(isempty(SrcIp), 'Inbound', 'Outbound')
        // Enrich with NTAIpDetails, both for src and dest
        | lookup kind=leftouter IpDetailsSubset on \$left.DestIp==\$right.Ip
        | lookup kind=leftouter IpDetailsSubset on \$left.SrcIp==\$right.Ip
        // Consolidate Location and IPinfo
        | extend Location = coalesce(Location, Location1) | project-away Location1
        | extend PublicIpDetails = coalesce(PublicIpDetails, PublicIpDetails1) | project-away PublicIpDetails1
        // Summarize
        | summarize FlowCount=count(), TotalBytes=sum(BytesSrcToDest + BytesDestToSrc) by SrcIp, DestIp, DestPort, L4Protocol
        | top $row_limit by TotalBytes desc"
}

function query_top_subnets() {
    run_query "Top Talker subnets by Bytes" \
        "NTANetAnalytics
        | where SubType == 'FlowLog'
        | where isnotempty(SrcSubnet) and isnotempty(DestSubnet)
        | summarize TotalBytes=sum(BytesSrcToDest + BytesDestToSrc) by SrcSubnet, DestSubnet
        | top 20 by TotalBytes desc"
}

function query_protocols() {
    run_query "Traffic by Protocol" \
        "NTANetAnalytics
        | where SubType == 'FlowLog'
        | summarize FlowCount=count(), TotalBytes=sum(BytesSrcToDest + BytesDestToSrc) by L4Protocol, DestPort
        | order by TotalBytes desc
        | take $row_limit"
}

function query_vnra() {
    run_query "Flows Through VNRA ($vnra1_ip / $vnra2_ip)" \
        "NTANetAnalytics
        | where SubType == 'FlowLog'
        | where SrcIp in ('$vnra1_ip', '$vnra2_ip') or DestIp in ('$vnra1_ip', '$vnra2_ip')
        | summarize FlowCount=count(), TotalBytes=sum(BytesSrcToDest) by SrcIp, DestIp, DestPort, L4Protocol
        | top $row_limit by FlowCount desc"
}

function query_nva() {
    run_query "Flows Through NVA (hub VM subnet 10.1.0.64/26, 10.2.0.64/26)" \
        "NTANetAnalytics
        | where SubType == 'FlowLog'
        | where (SrcIp startswith '10.1.0.' and toint(split(SrcIp, '.')[3]) >= 64 and toint(split(SrcIp, '.')[3]) < 128)
             or (DestIp startswith '10.1.0.' and toint(split(DestIp, '.')[3]) >= 64 and toint(split(DestIp, '.')[3]) < 128)
             or (SrcIp startswith '10.2.0.' and toint(split(SrcIp, '.')[3]) >= 64 and toint(split(SrcIp, '.')[3]) < 128)
             or (DestIp startswith '10.2.0.' and toint(split(DestIp, '.')[3]) >= 64 and toint(split(DestIp, '.')[3]) < 128)
        | summarize FlowCount=count(), TotalBytes=sum(BytesSrcToDest) by SrcIp, DestIp, DestPort
        | top $row_limit by FlowCount desc"
}

function query_cross() {
    run_query "Cross-Hub Traffic (10.1.x.x <-> 10.2.x.x)" \
        "NTANetAnalytics
        | where SubType == 'FlowLog'
        | where (SrcIp startswith '10.1.' and DestIp startswith '10.2.')
             or (SrcIp startswith '10.2.' and DestIp startswith '10.1.')
        | summarize FlowCount=count(), TotalBytesSent=sum(BytesSrcToDest), TotalBytesRecv=sum(BytesDestToSrc) by SrcIp, DestIp, DestPort, L4Protocol
        | top $row_limit by FlowCount desc"
}

function query_onprem() {
    run_query "On-Premises VPN Traffic (192.168.0.0/24)" \
        "NTANetAnalytics
        | where SubType == 'FlowLog'
        | where FlowType == 'S2S'
             or SrcIp startswith '192.168.0.' or DestIp startswith '192.168.0.'
        | summarize FlowCount=count(), TotalBytes=sum(BytesSrcToDest + BytesDestToSrc) by SrcIp, DestIp, DestPort, L4Protocol
        | top $row_limit by FlowCount desc"
}

##############################################
# Execute queries
##############################################

case $query in
    all)
        query_summary
        query_private
        query_denied
        query_top
        query_top_subnets
        query_protocols
        query_vnra
        query_nva
        query_cross
        query_onprem
        ;;
    summary)   query_summary ;;
    private)   query_private ;;
    denied)    query_denied ;;
    top)       query_top ;;
    top_subnets) query_top_subnets ;;
    protocols) query_protocols ;;
    vnra)      query_vnra ;;
    nva)       query_nva ;;
    cross)     query_cross ;;
    onprem)    query_onprem ;;
    *)
        log_warn "Unknown query: $query"
        echo "Valid queries: all, summary, private, denied, top, top_subnets, protocols, vnra, nva, cross, onprem"
        exit 1
        ;;
esac

log_info "Done."
