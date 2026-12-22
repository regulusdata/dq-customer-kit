// Adds the two DQ subnets to the client's existing VNet.
// Deployed at the scope of the VNet's resource group (can be another subscription).

param vnetName string
param appsSubnetName string
@description('Container Apps subnet range, /27 or larger (/26 recommended)')
param appsSubnetPrefix string
param peSubnetName string
@description('Private endpoint subnet range, /28 or larger')
param peSubnetPrefix string

resource vnet 'Microsoft.Network/virtualNetworks@2023-11-01' existing = {
  name: vnetName
}

resource appsSubnet 'Microsoft.Network/virtualNetworks/subnets@2023-11-01' = {
  parent: vnet
  name: appsSubnetName
  properties: {
    addressPrefix: appsSubnetPrefix
    delegations: [
      {
        name: 'Microsoft.App.environments'
        properties: { serviceName: 'Microsoft.App/environments' }
      }
    ]
  }
}

// Subnets of one VNet must be created one after the other.
resource peSubnet 'Microsoft.Network/virtualNetworks/subnets@2023-11-01' = {
  parent: vnet
  name: peSubnetName
  properties: {
    addressPrefix: peSubnetPrefix
    privateEndpointNetworkPolicies: 'Disabled'
  }
  dependsOn: [appsSubnet]
}

output vnetId string = vnet.id
