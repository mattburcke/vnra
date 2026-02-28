############################################################################
# Created by Jose Moreno
# February 2026
#
# Script to create a basic hub and spoke network topology in Azure with
# a Virtual Network Routing Appliance (VNRA) deployed in the hub.
#
# Since VNRA native CLI support is not available during preview, `az rest` is
# used to create the VNRA resource via the ARM REST API.
#
############################################################################

# Control flags
create_vnra=yes
create_spokes=yes
run_functional_tests=yes
run_performance_tests=yes
create_hub2=yes
create_vpn=yes
configure_nva=yes

# General
rg=vnra
location=westeurope
location2=uksouth  # Hub2 region (must be VNRA-supported, D4s_v5 available)
subscription_id=$(az account show --query id -o tsv)

# Hub VNet
hub_vnet_name=hub
hub_vnet_prefix=10.1.0.0/24
hub_vnra_subnet_name=VirtualNetworkApplianceSubnet
hub_vnra_subnet_prefix=10.1.0.0/26
hub_vm_subnet_name=vm
hub_vm_subnet_prefix=10.1.0.64/26

# Spoke1 VNet
spoke1_vnet_name=spoke1
spoke1_vnet_prefix=10.1.1.0/24
spoke1_vm_subnet_name=vm
spoke1_vm_subnet_prefix=10.1.1.0/24

# Spoke2 VNet
spoke2_vnet_name=spoke2
spoke2_vnet_prefix=10.1.2.0/24
spoke2_vm_subnet_name=vm
spoke2_vm_subnet_prefix=10.1.2.0/24

# VNRA
vnra_name=hubvnra
vnra_bandwidth=50
vnra_api_version=2025-05-01

