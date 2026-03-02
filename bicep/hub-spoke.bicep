// ============================================================================
// hub-spoke.bicep - Reusable hub-and-spoke environment for VNRA testing
//
// Deploys: Hub VNet + 2 Spoke VNets + Peerings + VNRA + NVA VM + Route Tables + NSG
// Usage:   Deploy twice with different parameters for hub1 and hub2 environments.
// ============================================================================

targetScope = 'resourceGroup'

// =============================================
// Parameters
// =============================================

@description('Azure region for all resources')
param location string

// --- Hub VNet ---
@description('Hub VNet name')
param hubName string

@description('Hub VNet address prefix (e.g., 10.1.0.0/24)')
param hubAddressPrefix string

@description('Hub VNRA subnet prefix (e.g., 10.1.0.0/26)')
param hubVnraSubnetPrefix string

@description('Hub VM subnet prefix (e.g., 10.1.0.64/26)')
param hubVmSubnetPrefix string

// --- Spoke VNets ---
@description('First spoke VNet name')
param spoke1Name string

@description('First spoke VNet address prefix')
param spoke1AddressPrefix string

@description('First spoke VM subnet prefix')
param spoke1SubnetPrefix string

@description('Second spoke VNet name')
param spoke2Name string

@description('Second spoke VNet address prefix')
param spoke2AddressPrefix string

@description('Second spoke VM subnet prefix')
param spoke2SubnetPrefix string

// --- VNRA ---
@description('Virtual Network Routing Appliance name')
param vnraName string

@description('VNRA bandwidth in Gbps')
param vnraBandwidthGbps int = 10

// --- NVA VM ---
@description('NVA VM name')
param nvaVmName string

@description('VM size for the NVA')
param vmSize string = 'Standard_D4s_v5'

@description('Admin username for the NVA VM')
param adminUsername string

@description('SSH public key for the NVA VM')
param adminSshPublicKey string

// --- NSG ---
@description('Network Security Group name')
param nsgName string

// --- Optional GatewaySubnet ---
@description('Deploy a GatewaySubnet in the hub VNet (for VPN)')
param deployGatewaySubnet bool = false

@description('GatewaySubnet address prefix (required when deployGatewaySubnet is true)')
param hubGwSubnetPrefix string = ''

// --- SSH access ---
@description('Your public IP for SSH access preservation in route tables (optional)')
param myPublicIp string = ''

// =============================================
// Variables
// =============================================

// First usable IP in the VNRA subnet (Azure reserves .0-.3)
var vnraSubnetOctets = split(split(hubVnraSubnetPrefix, '/')[0], '.')
var vnraIp = '${vnraSubnetOctets[0]}.${vnraSubnetOctets[1]}.${vnraSubnetOctets[2]}.${int(vnraSubnetOctets[3]) + 4}'

var spoke1RtName = '${spoke1Name}-rt'
var spoke2RtName = '${spoke2Name}-rt'
var hubVmRtName = '${hubName}vm-rt'
var hubVnraRtName = '${hubName}vnra-rt'

// Conditional SSH-access route
var myPcRoute = !empty(myPublicIp)
  ? [
      {
        name: 'mypc'
        properties: {
          addressPrefix: '${myPublicIp}/32'
          nextHopType: 'Internet'
        }
      }
    ]
  : []

// NVA cloud-init: installs test tools, enables IP forwarding, configures SNAT
var cloudInit = base64('''#cloud-config
packages:
  - iperf3
  - qperf
  - traceroute
  - mtr
  - nmap
  - curl
  - net-tools
  - netperf
write_files:
  - path: /etc/sysctl.d/99-nva.conf
    content: |
      net.ipv4.ip_forward=1
      net.ipv4.conf.all.accept_redirects=0
      net.ipv4.conf.all.send_redirects=0
runcmd:
  - sysctl -p /etc/sysctl.d/99-nva.conf
  - iptables -t nat -A POSTROUTING ! -d 10.0.0.0/8 ! -d 172.16.0.0/12 ! -d 192.168.0.0/16 -j MASQUERADE
  - iptables -A FORWARD -j ACCEPT
  - echo "NVA cloud-init configuration complete"
''')

// =============================================
// NSG
// =============================================

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: nsgName
  location: location
  properties: {
    securityRules: [
      {
        name: 'AllowSSH'
        properties: {
          priority: 1000
          access: 'Allow'
          protocol: 'Tcp'
          direction: 'Inbound'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '22'
        }
      }
      {
        name: 'AllowICMP'
        properties: {
          priority: 1010
          access: 'Allow'
          protocol: 'Icmp'
          direction: 'Inbound'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
      {
        name: 'AllowRFC1918'
        properties: {
          priority: 1020
          access: 'Allow'
          protocol: '*'
          direction: 'Inbound'
          sourceAddressPrefixes: [
            '10.0.0.0/8'
            '172.16.0.0/12'
            '192.168.0.0/16'
          ]
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
      {
        name: 'AllowIperf'
        properties: {
          priority: 1030
          access: 'Allow'
          protocol: 'Tcp'
          direction: 'Inbound'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '5201'
        }
      }
      {
        name: 'AllowQperf'
        properties: {
          priority: 1040
          access: 'Allow'
          protocol: 'Tcp'
          direction: 'Inbound'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '19765'
        }
      }
    ]
  }
}

// =============================================
// Route Tables
// =============================================

resource spoke1Rt 'Microsoft.Network/routeTables@2024-05-01' = {
  name: spoke1RtName
  location: location
  properties: {
    routes: concat(myPcRoute, [
      {
        name: 'to-${spoke2Name}'
        properties: {
          addressPrefix: spoke2AddressPrefix
          nextHopType: 'VirtualAppliance'
          nextHopIpAddress: vnraIp
        }
      }
      {
        name: 'to-${hubName}'
        properties: {
          addressPrefix: hubAddressPrefix
          nextHopType: 'VirtualAppliance'
          nextHopIpAddress: vnraIp
        }
      }
    ])
  }
}

resource spoke2Rt 'Microsoft.Network/routeTables@2024-05-01' = {
  name: spoke2RtName
  location: location
  properties: {
    routes: concat(myPcRoute, [
      {
        name: 'to-${spoke1Name}'
        properties: {
          addressPrefix: spoke1AddressPrefix
          nextHopType: 'VirtualAppliance'
          nextHopIpAddress: vnraIp
        }
      }
      {
        name: 'to-${hubName}'
        properties: {
          addressPrefix: hubAddressPrefix
          nextHopType: 'VirtualAppliance'
          nextHopIpAddress: vnraIp
        }
      }
    ])
  }
}

resource hubVmRt 'Microsoft.Network/routeTables@2024-05-01' = {
  name: hubVmRtName
  location: location
  properties: {
    routes: concat(myPcRoute, [
      {
        name: 'to-${spoke1Name}'
        properties: {
          addressPrefix: spoke1AddressPrefix
          nextHopType: 'VirtualAppliance'
          nextHopIpAddress: vnraIp
        }
      }
      {
        name: 'to-${spoke2Name}'
        properties: {
          addressPrefix: spoke2AddressPrefix
          nextHopType: 'VirtualAppliance'
          nextHopIpAddress: vnraIp
        }
      }
    ])
  }
}

// Empty route table for VNRA subnet (cross-hub routes added by infra_main.sh)
resource hubVnraRt 'Microsoft.Network/routeTables@2024-05-01' = {
  name: hubVnraRtName
  location: location
  properties: {
    routes: []
  }
}

// =============================================
// VNets
// =============================================

var hubBaseSubnets = [
  {
    name: 'VirtualNetworkApplianceSubnet'
    properties: {
      addressPrefix: hubVnraSubnetPrefix
      routeTable: {
        id: hubVnraRt.id
      }
    }
  }
  {
    name: 'vm'
    properties: {
      addressPrefix: hubVmSubnetPrefix
      routeTable: {
        id: hubVmRt.id
      }
    }
  }
]

var hubGwSubnets = deployGatewaySubnet && !empty(hubGwSubnetPrefix)
  ? [
      {
        name: 'GatewaySubnet'
        properties: {
          addressPrefix: hubGwSubnetPrefix
        }
      }
    ]
  : []

resource hubVnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: hubName
  location: location
  properties: {
    addressSpace: {
      addressPrefixes: [hubAddressPrefix]
    }
    subnets: concat(hubBaseSubnets, hubGwSubnets)
  }
}

resource spoke1Vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: spoke1Name
  location: location
  properties: {
    addressSpace: {
      addressPrefixes: [spoke1AddressPrefix]
    }
    subnets: [
      {
        name: 'vm'
        properties: {
          addressPrefix: spoke1SubnetPrefix
          routeTable: {
            id: spoke1Rt.id
          }
        }
      }
    ]
  }
}

resource spoke2Vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: spoke2Name
  location: location
  properties: {
    addressSpace: {
      addressPrefixes: [spoke2AddressPrefix]
    }
    subnets: [
      {
        name: 'vm'
        properties: {
          addressPrefix: spoke2SubnetPrefix
          routeTable: {
            id: spoke2Rt.id
          }
        }
      }
    ]
  }
}

// =============================================
// VNet Peerings (full mesh: hub↔spoke1, hub↔spoke2, spoke1↔spoke2)
// =============================================

resource hubToSpoke1 'Microsoft.Network/virtualNetworks/virtualNetworkPeerings@2024-05-01' = {
  parent: hubVnet
  name: '${hubName}2${spoke1Name}'
  properties: {
    allowVirtualNetworkAccess: true
    allowForwardedTraffic: true
    remoteVirtualNetwork: {
      id: spoke1Vnet.id
    }
  }
}

resource spoke1ToHub 'Microsoft.Network/virtualNetworks/virtualNetworkPeerings@2024-05-01' = {
  parent: spoke1Vnet
  name: '${spoke1Name}2${hubName}'
  properties: {
    allowVirtualNetworkAccess: true
    allowForwardedTraffic: true
    remoteVirtualNetwork: {
      id: hubVnet.id
    }
  }
}

resource hubToSpoke2 'Microsoft.Network/virtualNetworks/virtualNetworkPeerings@2024-05-01' = {
  parent: hubVnet
  name: '${hubName}2${spoke2Name}'
  properties: {
    allowVirtualNetworkAccess: true
    allowForwardedTraffic: true
    remoteVirtualNetwork: {
      id: spoke2Vnet.id
    }
  }
}

resource spoke2ToHub 'Microsoft.Network/virtualNetworks/virtualNetworkPeerings@2024-05-01' = {
  parent: spoke2Vnet
  name: '${spoke2Name}2${hubName}'
  properties: {
    allowVirtualNetworkAccess: true
    allowForwardedTraffic: true
    remoteVirtualNetwork: {
      id: hubVnet.id
    }
  }
}

resource spoke1ToSpoke2 'Microsoft.Network/virtualNetworks/virtualNetworkPeerings@2024-05-01' = {
  parent: spoke1Vnet
  name: '${spoke1Name}2${spoke2Name}'
  properties: {
    allowVirtualNetworkAccess: true
    allowForwardedTraffic: true
    remoteVirtualNetwork: {
      id: spoke2Vnet.id
    }
  }
}

resource spoke2ToSpoke1 'Microsoft.Network/virtualNetworks/virtualNetworkPeerings@2024-05-01' = {
  parent: spoke2Vnet
  name: '${spoke2Name}2${spoke1Name}'
  properties: {
    allowVirtualNetworkAccess: true
    allowForwardedTraffic: true
    remoteVirtualNetwork: {
      id: spoke1Vnet.id
    }
  }
}

// =============================================
// VNRA (Virtual Network Routing Appliance)
// =============================================

// Note: This is a preview resource type. The API version may need adjustment
// based on your subscription's feature registration.
#disable-next-line BCP081
resource vnra 'Microsoft.Network/virtualNetworkAppliances@2025-07-01' = {
  name: vnraName
  location: location
  properties: {
    bandwidthInGbps: vnraBandwidthGbps
    subnet: {
      id: '${hubVnet.id}/subnets/VirtualNetworkApplianceSubnet'
    }
  }
}

// =============================================
// NVA VM (Ubuntu 22.04 with IP forwarding + SNAT)
// =============================================

resource nvaPip 'Microsoft.Network/publicIPAddresses@2024-05-01' = {
  name: '${nvaVmName}-pip'
  location: location
  sku: {
    name: 'Standard'
  }
  properties: {
    publicIPAllocationMethod: 'Static'
  }
}

resource nvaNic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: '${nvaVmName}-nic'
  location: location
  properties: {
    enableIPForwarding: true
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          subnet: {
            id: '${hubVnet.id}/subnets/vm'
          }
          privateIPAllocationMethod: 'Dynamic'
          publicIPAddress: {
            id: nvaPip.id
          }
        }
      }
    ]
    networkSecurityGroup: {
      id: nsg.id
    }
  }
}

resource nvaVm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: nvaVmName
  location: location
  properties: {
    hardwareProfile: {
      vmSize: vmSize
    }
    osProfile: {
      computerName: nvaVmName
      adminUsername: adminUsername
      customData: cloudInit
      linuxConfiguration: {
        disablePasswordAuthentication: true
        ssh: {
          publicKeys: [
            {
              path: '/home/${adminUsername}/.ssh/authorized_keys'
              keyData: adminSshPublicKey
            }
          ]
        }
      }
    }
    storageProfile: {
      imageReference: {
        publisher: 'Canonical'
        offer: '0001-com-ubuntu-server-jammy'
        sku: '22_04-lts-gen2'
        version: 'latest'
      }
      osDisk: {
        createOption: 'FromImage'
        managedDisk: {
          storageAccountType: 'Premium_LRS'
        }
      }
    }
    networkProfile: {
      networkInterfaces: [
        {
          id: nvaNic.id
        }
      ]
    }
  }
}

// =============================================
// Outputs
// =============================================

output hubVnetName string = hubVnet.name
output hubVnetId string = hubVnet.id
output spoke1VnetName string = spoke1Vnet.name
output spoke1VnetId string = spoke1Vnet.id
output spoke2VnetName string = spoke2Vnet.name
output spoke2VnetId string = spoke2Vnet.id
output vnraIpAddress string = vnraIp
output nvaPublicIp string = nvaPip.properties.ipAddress
output nvaPrivateIp string = nvaNic.properties.ipConfigurations[0].properties.privateIPAddress
output spoke1RtName string = spoke1Rt.name
output spoke2RtName string = spoke2Rt.name
output hubVmRtName string = hubVmRt.name
output hubVnraRtName string = hubVnraRt.name
output nsgName string = nsg.name
