// New VNet owned by the DQ resource group.
// The address range is split automatically:
//   1st /26 -> Container Apps environment (delegated to Microsoft.App/environments)
//   5th /28 -> private endpoints (Key Vault, PostgreSQL)

param location string
param vnetName string
@description('VNet address range, /25 or larger (e.g. 10.50.0.0/25)')
param addressPrefix string
param appsSubnetName string
param peSubnetName string
param tags object = {}

var appsSubnetPrefix = cidrSubnet(addressPrefix, 26, 0)
var peSubnetPrefix = cidrSubnet(addressPrefix, 28, 4)

resource vnet 'Microsoft.Network/virtualNetworks@2023-11-01' = {
  name: vnetName
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [addressPrefix]
    }
    // Subnets are declared inline so re-deploying never deletes them.
    subnets: [
      {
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
      {
        name: peSubnetName
        properties: {
          addressPrefix: peSubnetPrefix
          privateEndpointNetworkPolicies: 'Disabled'
        }
      }
    ]
  }
}

output vnetId string = vnet.id
output appsSubnetPrefix string = appsSubnetPrefix
output peSubnetPrefix string = peSubnetPrefix
