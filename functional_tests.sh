############################################################################
# Created by Jose Moreno
# February 2026
#
# Script to test Virtual Network Routing Appliance (VNRA) in a hub-and-spoke
# topology. Functional tests include connectivity, effective routes and other.
#
############################################################################


# VMs
rg=vnra
vm_size=Standard_B1s
vm_image=Ubuntu2204
subnet_name=vm
vm_name_suffix="-functional-vm"
vm_cloudinit_file=/tmp/vnra_cloudinit.txt  # Actually not required for functional tests, but here to use this script as a base for performance tests as well, which do require some custom configuration in the VM (e.g. increase TCP buffer sizes)
net_core_mem_max=134217728 # 128 MB, to allow large TCP windows for high-throughput tests
test_list="[
    {
        \"name\": \"Connectivity Test\", 
        \"description\": \"Test basic connectivity between VMs in different spokes via the VNRA.\",
        \"commands\": [
            \"ping -c 4 __target__'\"
        ]
    }
]"
test_vnet_list="all"  # List of VNets to run the tests against. "all" means all VNets in the resource group.

# Create a VM in every VNet. It assumes that the subnet where the VM will be created already exists.
vnet_list=$(az network vnet list -g $rg --query "[].name" -o tsv)
while IFS= read -r vnet_name; do
    # Verify that the VNet is included in the list of VNets to test (if test_vnet_list is not "all")
    if [ "$test_vnet_list" != "all" ] && [[ ! " $test_vnet_list " =~ " $vnet_name " ]]; then
        echo "VNet $vnet_name is not in the list of VNets to test. Skipping this VNet."
        continue
    fi
    vm_name="${vnet_name}${vm_name_suffix}"
    location=$(az network vnet show -g $rg -n $vnet_name --query location -o tsv 2>/dev/null)
    # Verify that the subnet exists
    subnet_id=$(az network vnet subnet show -g $rg --vnet-name $vnet_name -n $subnet_name --query id -o tsv)
    if [ -z "$subnet_id" ]; then
        echo "Subnet $subnet_name not found in VNet $vnet_name. Skipping VM creation for this VNet."
        continue
    fi
    echo "Creating VM $vm_name in VNet $vnet_name..."
    az vm create -g $rg -n $vm_name --image $vm_image --size $vm_size --generate-ssh-keys --admin-username $(whoami) \
        -l $location --subnet $subnet_id -o none --only-show-errors --no-wait
done <<< "$vnet_list"

# Wait for all VMs to be running before proceeding with tests
echo "Waiting for all VMs to be running..."
while IFS= read -r vnet_name; do
    vm_name="${vnet_name}${vm_name_suffix}"
    # Check if the VM exists with Azure Resource Graph (to avoid errors for VNets where VM creation was skipped)
    query="Resources | where type =~ 'Microsoft.Compute/virtualMachines' and name == '$vm_name' and resourceGroup == '$rg'"
    vm_exists=$(az graph query -q "$query" --query "total_records" -o tsv)
    if [ "$vm_exists" -eq 0 ]; then
        echo "VM $vm_name not found. Skipping wait for this VM."
        continue
    fi
    echo "Waiting for VM $vm_name to be running..."
    az vm wait -g $rg -n $vm_name --created --interval 10 --timeout 600
done <<< "$vnet_list"

# Run functional tests as defined in the variable $test_list
# Three loops: first loop through all tests. Then loop through all VMs for the source VMs. Then loop again through all VMs for the target VMs. This allows to run each test between all possible VM pairs, which is important to validate the hub-and-spoke connectivity via the VNRA.
# The list of VMs should only retrieve VMs whose name ends with the value of $vm_name_suffix, to avoid including any other VMs that might be in the same resource group but are not part of this test setup.
vm_list=$(az vm list -g $rg --query "[?ends_with(name, '$vm_name_suffix')].{name:name, vnet:virtualMachine.network.interface[0].ipConfigurations[0].subnet.id}" -o json)
for test in $(echo $test_list | jq -c '.[]'); do
    test_name=$(echo $test | jq -r '.name')
    test_description=$(echo $test | jq -r '.description')
    test_commands=$(echo $test | jq -r '.commands[]')
    echo "Running test: $test_name - $test_description"
    for source_vm in $(echo $vm_list | jq -c '.[]'); do
        source_vm_name=$(echo $source_vm | jq -r '.name')
        # Retrieve the public IP address of the source VM
        source_vm_pip=$(az network nic list -g $rg --query "[?virtualMachine.id.ends_with(@, '$source_vm_name')].ipConfigurations[0].publicIpAddress.id" -o tsv)
        if [ -n "$source_vm_pip" ]; then
            source_vm_pip=$(az network public-ip show -g $rg --ids $source_vm_pip --query ipAddress -o tsv)
            echo "Source VM $source_vm_name has public IP $source_vm_pip"
        fi
        # Basic SSH connectivity test to the source VM before running the actual test commands, to ensure the VM is reachable and avoid running test commands that will fail due to connectivity issues unrelated to the VNRA configuration.
        echo "Testing SSH connectivity to source VM $source_vm_name at $source_vm_pip..."
        source_vm_date=$(ssh -n -o ConnectTimeout=10 -o StrictHostKeyChecking=no $source_vm_pip "date")
        if [ -z "$source_vm_date" ]; then
            echo "Unable to SSH into source VM $source_vm_name at $source_vm_pip. Skipping this VM for the test."
            continue
        fi
        for target_vm in $(echo $vm_list | jq -c '.[]'); do
            target_vm_name=$(echo $target_vm | jq -r '.name')
            # Retrieve the VM's private IP from the $vm_list query result
            source_vm_name=$(echo $source_vm | jq -r '.name')
            if [ "$source_vm_name" == "$target_vm_name" ]; then
                continue  # Skip testing connectivity from a VM to itself
            fi
            echo "Testing connectivity from $source_vm_name (VNet: $source_vm_vnet) to $target_vm_name (VNet: $target_vm_vnet)..."
            for cmd in $test_commands; do
                # Replace __target__ placeholder with the private IP address of the target VM. The private IP can be retrieved from the subnet ID by replacing "subnets" with "networkInterfaces" and removing the last part after the last slash, then querying the IP configuration of the network interface.
                target_ip=$(az network nic list -g $rg --query "[?virtualMachine.id.ends_with(@, '$target_vm_name')].ipConfigurations[0].privateIpAddress" -o tsv)
                cmd_to_run=${cmd//__target__/$target_ip}
                az vm run-command invoke -g $rg -n $source_vm_name --command-id RunShellScript --scripts "$cmd_to_run" --output none --only-show-errors
            done
        done
    done
done