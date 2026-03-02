#!/usr/bin/env zsh
############################################################################
# Created by Jose Moreno
# February 2026
#
# Script to test Virtual Network Routing Appliance (VNRA) in a hub-and-spoke
# topology. Functional tests include connectivity, effective routes and other.
#
############################################################################


set -e

# Set defaults
rg=vnra
debug=false  # Set to true to enable debug output
test_config_file="functionl_tests_config.json"  # Default test config file. Can be overridden with --tests-file argument.

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -g=*|--resource-group=*)
            rg="${1#*=}"
            ;;
        --test-file=*|-f=*)
            test_config_file="${1#*=}"
            ;;
        --delete-vms|-d)
            delete_vms=true
            ;;
        --debug|--debug=yes|-d)
            debug=true
            ;;
        -h|--help)
            help=yes
            ;;
    esac
    shift
done

# Logging helpers (timestamp + severity prefix)
function log_info()  { echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") INFO:    $*"; }
function log_debug() { if $debug; then echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") DEBUG:   $*"; fi; }
function log_warn()  { echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") WARNING: $*"; }
function log_error() { echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") ERROR:   $*"; }

##############################################
# Help
##############################################

if [[ "$help" == "yes" ]]; then
    echo "Usage examples:"
    echo " ./run_tests.sh -g=vnra-test -f=functional_tests.json --delete-vms --debug"
    echo " ./run_tests.sh --help"
    exit
fi

##############################################
# Verify RG exists and file exists
##############################################

# Verify that the resource group exists
if ! az group show -n $rg &>/dev/null; then
    log_error "Resource group $rg not found. Please specify an existing resource group with the -g or --resource-group argument."
    exit 1
fi

# Verify that the test config file exists
if [ ! -f "$test_config_file" ]; then
    log_error "Test config file $test_config_file not found. Please specify a valid file with the -f or --tests-file argument."
    exit 1
fi

##############################################
# Variables
##############################################

# Output color formatting
RED='\033[0;31m'
BLUE='\033[0;34m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
COLOR=$YELLOW # Set to desired color for test output
NC='\033[0m' # No Color
test_title_prefix=""

# Read parameters from file
test_config_json=$(cat $test_config_file)
vm_size=$(echo $test_config_json | jq -r '.parameters.vm_size')
vm_image=$(echo $test_config_json | jq -r '.parameters.vm_image')
vm_cloudinit_file=$(echo $test_config_json | jq -r '.parameters.cloudinit_file')
subnet_name=$(echo $test_config_json | jq -r '.parameters.subnet_name')
vm_name_suffix=$(echo $test_config_json | jq -r '.parameters.vm_name_suffix')
vm_vnets=$(echo $test_config_json | jq -r '.parameters.vnets')
vm_vnet_list=$(echo $test_config_json | jq -c '.parameters.vnet_list')
tests_list=$(echo $test_config_json | jq -c '.tests[]')

# Only take the delete_vms variable from the config file if it was not set with an argument, to allow overriding the config file value with an argument if needed.
if [[ -z "$delete_vms" ]]; then
    delete_vms=$(echo $test_config_json | jq -r '.parameters.delete_vms_after_test')
fi  

# If delete_vms is still not set, default to false
if [[ -z "$delete_vms" ]]; then
    delete_vms=false
fi

# Check if a VNet is included by a filter.
# $1: vnet name, $2: filter type ("all", "select", etc.), $3: JSON array string (when type is not "all")
function is_vnet_in_filter() {
    local vnet=$1
    local filter_type=$2
    local filter_list=${3:-"[]"}
    [[ "$filter_type" == "all" ]] && return 0
    [[ "$filter_list" =~ "\"$vnet\"" ]] && return 0
    return 1
}

##############################################
# Create test VMs
##############################################

# Create a VM in every VNet. It assumes that the subnet where the VM will be created already exists.
log_info "Making sure that test VMs are created and running in the VNets to be tested..."
vnet_list=$(az network vnet list -g $rg --query "[].name" -o tsv)
any_vm_created=false
while IFS= read -r vnet_name; do
    # Verify that the VNet is included in the list of VNets to test (if test_vnet_list is not "all")
    if ! is_vnet_in_filter "$vnet_name" "$vm_vnets" "$vm_vnet_list"; then
        log_debug "VNet $vnet_name is not in the list of VNets to test ($vm_vnet_list). Skipping this VNet."
        continue
    fi
    vm_name="${vnet_name}${vm_name_suffix}"
    # Verify with Azure Resource Graph that the VM does not already exist to avoid errors during creation.
    query="Resources | where type =~ 'Microsoft.Compute/virtualMachines' and name =~ '$vm_name' and resourceGroup == '$rg'"
    vm_exists=$(az graph query -q "$query" --query "total_records" -o tsv)
    if [ "$vm_exists" -ne 0 ]; then
        log_debug "VM $vm_name already exists. Making sure that it is running..."
        vm_status=$(az vm get-instance-view -g $rg -n $vm_name --query "instanceView.statuses[?starts_with(code, 'PowerState/')].code" -o tsv)
        if [[ "$vm_status" == "PowerState/running" ]]; then
            log_debug "VM $vm_name is already running, nothing to do."
            continue
        else
            log_debug "Starting VM $vm_name..."
            az vm start -g $rg -n $vm_name --no-wait --only-show-errors
            continue
        fi
    fi
    location=$(az network vnet show -g $rg -n $vnet_name --query location -o tsv 2>/dev/null)
    # Verify that the subnet exists
    subnet_id=$(az network vnet subnet show -g $rg --vnet-name $vnet_name -n $subnet_name --query id -o tsv)
    if [ -z "$subnet_id" ]; then
        log_warn "Subnet $subnet_name not found in VNet $vnet_name. Skipping VM creation for this VNet."
        continue
    fi
    log_debug "Creating VM $vm_name in VNet $vnet_name..."
    any_vm_created=true
    az vm create -g $rg -n $vm_name --image $vm_image --size $vm_size --generate-ssh-keys --admin-username $(whoami) \
        --custom-data $vm_cloudinit_file -l $location --subnet $subnet_id -o none --only-show-errors --no-wait
done <<< "$vnet_list"

# Wait for all VMs to be running before proceeding with tests
if [[ "$any_vm_created" == true ]]; then
    log_info "Waiting for all VMs to be running..."
    sleep 30 # Initial sleep to allow VMs to start provisioning and avoid hitting "VM not found" errors in the loop below for VMs that are still being created.
    while IFS= read -r vnet_name; do
        if ! is_vnet_in_filter "$vnet_name" "$vm_vnets" "$vm_vnet_list"; then
            continue
        fi
        vm_name="${vnet_name}${vm_name_suffix}"
        query="Resources | where type =~ 'Microsoft.Compute/virtualMachines' and name == '$vm_name' and resourceGroup == '$rg'"
        vm_exists=$(az graph query -q "$query" --query "total_records" -o tsv)
        if [ "$vm_exists" -eq 0 ]; then
            log_debug "VM $vm_name not found. Skipping wait for this VM."
            continue
        fi
        log_debug "Waiting for VM $vm_name to be running..."
        az vm wait -g $rg -n $vm_name --custom "instanceView.statuses[?code=='PowerState/running']" --interval 10 --timeout 600
    done <<< "$vnet_list"
else
    log_debug "No new VMs needed to be created. Proceeding with tests."
fi

##############################################
# Run tests
##############################################

# Run functional tests as defined in the variable $test_list
# Three loops: first loop through all tests. Then loop through all VMs for the source VMs. Then loop again through all VMs for the target VMs. This allows to run each test between all possible VM pairs, which is important to validate the hub-and-spoke connectivity via the VNRA.
# The list of VMs should only retrieve VMs whose name ends with the value of $vm_name_suffix, to avoid including any other VMs that might be in the same resource group but are not part of this test setup.
# Column 1: name, Column 2: private IP, Column 3: public IP (if any)
vm_list=$(az vm list-ip-addresses -g $rg -o jsonc --query "[?ends_with(virtualMachine.name, '$vm_name_suffix')].{name:virtualMachine.name,privateIp:virtualMachine.network.privateIpAddresses[0],publicIp:virtualMachine.network.publicIpAddresses[0].ipAddress}" -o tsv)
# Filter vm_list based on global VNet config
if [ "$vm_vnets" != "all" ]; then
    filtered_vm_list=""
    while IFS= read -r vm_line; do
        [[ -z "$vm_line" ]] && continue
        vm_name_check=$(echo "$vm_line" | awk '{print $1}')
        vnet_name_check="${vm_name_check%$vm_name_suffix}"
        if is_vnet_in_filter "$vnet_name_check" "$vm_vnets" "$vm_vnet_list"; then
            filtered_vm_list="${filtered_vm_list:+${filtered_vm_list}
}${vm_line}"
        else
            log_debug "VM $vm_name_check (VNet: $vnet_name_check) excluded by global VNet filter."
        fi
    done <<< "$vm_list"
    vm_list="$filtered_vm_list"
fi
while IFS= read -r test; do
    test_name=$(echo $test | jq -r '.name')
    test_description=$(echo $test | jq -r '.description')
    test_commands=$(echo $test | jq -r '.commands[]')
    test_src_vnets=$(echo $test | jq -r '.source_vnets')
    test_src_vnet_list=$(echo $test | jq -c '.source_vnet_list')
    test_dst_vnets=$(echo $test | jq -r '.target_vnets')
    test_dst_vnet_list=$(echo $test | jq -c '.target_vnet_list')
    test_type=$(echo $test | jq -r '.type') # shell, ssh, run-command
    if $debug; then
        log_debug "${test_title_prefix}Running test: $test_name - $test_description"
    else
        log_info "${test_title_prefix}$test_name: $test_description"
    fi
    while IFS= read -r src_vm; do
        src_vm_name=$(echo $src_vm | awk '{print $1}')
        src_vm_private_ip=$(echo $src_vm | awk '{print $2}')
        src_vm_public_ip=$(echo $src_vm | awk '{print $3}')
        # Filter by per-test source VNet list
        src_vnet_name="${src_vm_name%$vm_name_suffix}"
        if ! is_vnet_in_filter "$src_vnet_name" "$test_src_vnets" "$test_src_vnet_list"; then
            log_debug "Skipping source VM $src_vm_name (VNet $src_vnet_name not in source filter)."
            continue
        fi
        log_debug "${test_title_prefix}Running test $test_name from source VM $src_vm_name with private IP $src_vm_private_ip and public IP $src_vm_public_ip..."
        # Basic SSH connectivity test to the source VM before running the actual test commands on SSH, to ensure the VM is reachable and avoid running test commands that will fail due to connectivity issues unrelated to the VNRA configuration.
        if [[ "$test_type" == "ssh" ]]; then
            log_debug "${test_title_prefix}Testing SSH connectivity to source VM $src_vm_name at $src_vm_public_ip..."
            src_vm_date=$(ssh -n -o ConnectTimeout=10 -o StrictHostKeyChecking=no $src_vm_public_ip "date")
            if [[ -z "$src_vm_date" ]]; then
                log_warn "${test_title_prefix}Unable to SSH into source VM $src_vm_name at $src_vm_public_ip. Skipping this VM for the test."
                continue
            else
                log_debug "${test_title_prefix}Running test commands on source VM $src_vm_name: $src_vm_date:"
            fi
        fi
        # If the test's destination VNets is "none", we do not need to loop through target VMs and can just run the test commands once against the source VM itself (for example, to check effective routes or other VM-specific configurations). Otherwise, we loop through target VMs as well to test connectivity between source and target VMs.
        if [[ "$test_dst_vnets" == "none" ]]; then
            while IFS= read -r command; do
                # Replace placeholders
                command=${${command}/__srcvm_name__/${src_vm_name}}
                command=${${command}/__srcvm_private_ip__/${src_vm_private_ip}}
                command=${${command}/__srcvm_public_ip__/${src_vm_public_ip}}
                #az vm run-command invoke -g $rg -n $src_vm_name --command-id RunShellScript --scripts "$cmd" --output none --only-show-errors
                if [[ "$test_type" == "shell" ]]; then
                    if $debug; then
                        log_debug "${test_title_prefix}Running command locally: $command"
                    else
                        log_info "${test_title_prefix}$src_vm_name:"
                    fi
                    output=$(eval "$command")
                    echo -e "${COLOR}$output${NC}"
                elif [[ "$test_type" == "ssh" ]]; then
                    if $debug; then
                        log_debug "${test_title_prefix}Running command on source VM $src_vm_name: $command via SSH to $src_vm_public_ip: $command"
                    else
                        log_info "${test_title_prefix}$src_vm_name:"
                    fi
                    output=$(ssh -n -o ConnectTimeout=10 -o StrictHostKeyChecking=no $src_vm_public_ip "$command")
                    echo -e "${COLOR}$output${NC}"
                elif [[ "$test_type" == "run-command" ]]; then
                    if $debug; then
                        log_debug "${test_title_prefix}Running command on source VM $src_vm_name: $command via az vm run-command: $command"
                    else
                        log_info "${test_title_prefix}$src_vm_name:"
                    fi
                    cmd_output=$(az vm run-command invoke -g $rg -n $src_vm_name --command-id RunShellScript --scripts "$command" --output tsv --query 'value[0].message' --only-show-errors)
                    cmd_output="${cmd_output#*\[stdout\]}"    ## trim everything before '[stdout]'
                    cmd_output="${cmd_output%\[stderr\]*}"    ## trim everything after '[stderr]'
                    echo -e "${COLOR}$cmd_output${NC}"
                else
                    log_warn "${test_title_prefix}Unknown test type $test_type. Skipping command execution."
                fi
            done <<< "$test_commands"
        else
            while IFS= read -r dst_vm; do
                dst_vm_name=$(echo $dst_vm | awk '{print $1}')
                dst_vm_private_ip=$(echo $dst_vm | awk '{print $2}')
                dst_vm_public_ip=$(echo $dst_vm | awk '{print $3}')
                # Filter by per-test destination VNet list
                dst_vnet_name="${dst_vm_name%$vm_name_suffix}"
                if ! is_vnet_in_filter "$dst_vnet_name" "$test_dst_vnets" "$test_dst_vnet_list"; then
                    continue
                fi
                if [[ "$src_vm_name" == "$dst_vm_name" ]]; then
                    continue  # Skip testing connectivity from a VM to itself
                fi
                while IFS= read -r command; do
                    # Replace placeholders
                    command=${${command}/__srcvm_name__/${src_vm_name}}
                    command=${${command}/__srcvm_private_ip__/${src_vm_private_ip}}
                    command=${${command}/__srcvm_public_ip__/${src_vm_public_ip}}
                    command=${${command}/__dstvm_name__/${dst_vm_name}}
                    command=${${command}/__dstvm_private_ip__/${dst_vm_private_ip}}
                    command=${${command}/__dstvm_public_ip__/${dst_vm_public_ip}}
                    # Run command (using SSH, but 'az vm run-command' could als be an alternative)
                    # az vm run-command invoke -g $rg -n $source_vm_name --command-id RunShellScript --scripts "$cmd_to_run" --output none --only-show-errors
                    if [[ "$test_type" == "shell" ]]; then
                        if $debug; then
                            log_debug " -- Running command locally: $command"
                        else
                            log_info " -- $src_vm_name -> $dst_vm_name:"
                        fi
                        output=$(eval "$command")
                        echo -e "${COLOR}$output${NC}"
                    elif [[ "$test_type" == "ssh" ]]; then
                        if $debug; then
                            log_debug " -- Running command on source VM $src_vm_name targeting destination VM $dst_vm_name via SSH to $src_vm_public_ip: $command"
                        else
                            log_info " -- $src_vm_name -> $dst_vm_name:"
                        fi
                        output=$(ssh -n -o ConnectTimeout=10 -o StrictHostKeyChecking=no $src_vm_public_ip "$command")
                        echo -e "${COLOR}$output${NC}"
                    elif [[ "$test_type" == "run-command" ]]; then
                        if $debug; then
                            log_debug " -- Running command on source VM $src_vm_name targeting destination VM $dst_vm_name via 'az vm run-command': $command"
                        else
                            log_info " -- $src_vm_name -> $dst_vm_name:"
                        fi
                        cmd_output=$(az vm run-command invoke -g $rg -n $src_vm_name --command-id RunShellScript --scripts "$command" --output tsv --query 'value[0].message' --only-show-errors)
                        cmd_output="${cmd_output#*\[stdout\]}"    ## trim everything before '[stdout]'
                        cmd_output="${cmd_output%\[stderr\]*}"    ## trim everything after '[stderr]'
                        echo -e "${COLOR}$cmd_output${NC}"
                    else
                        log_warn "${test_title_prefix}Unknown test type $test_type. Skipping command execution."
                    fi
                done <<< "$test_commands"
            done <<< "$vm_list"
        fi
    done <<< "$vm_list"
done <<< "$tests_list"

##############################################
# Delete VMs
##############################################

# Delete VMs after tests if specified in the config
if [[ "$delete_vms" == "true" ]]; then
    log_info "Deleting test VMs..."
    while IFS= read -r vm_name; do
        log_debug "Deleting VM $vm_name..."
        az vm delete -g $rg -n $vm_name --yes --no-wait --only-show-errors
    done <<< "$(echo $vm_list | awk '{print $1}')"
fi