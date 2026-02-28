############################################################################
# Created by Jose Moreno
# February 2026
#
# Script to create a secondary hub and spoke network topology in Azure with
# a Virtual Network Routing Appliance (VNRA) deployed in the hub.
# It requires the main hub and spoke topology to be already deployed (via hns_main.sh) and will
# create a secondary hub and spoke topology in a different region, connected to the first hub via VNet peering.
#
# Since VNRA native CLI support is not available during preview, `az rest` is
# used to create the VNRA resource via the ARM REST API.
#
############################################################################
