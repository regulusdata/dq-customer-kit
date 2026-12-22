// Private endpoint for one resource, optionally registered in a private DNS zone.

param name string
param location string
param subnetId string
param targetResourceId string
@description('Sub-resource, e.g. vault or postgresqlServer')
param groupId string
@description('Private DNS zone ID to register in. Empty = client manages DNS.')
param privateDnsZoneId string = ''
@description('More zones for services that use several (e.g. AI Foundry)')
param extraPrivateDnsZoneIds array = []
param tags object = {}

resource pe 'Microsoft.Network/privateEndpoints@2023-11-01' = {
  name: name
  location: location
  tags: tags
  properties: {
    subnet: { id: subnetId }
    privateLinkServiceConnections: [
      {
        name: '${name}-conn'
        properties: {
          privateLinkServiceId: targetResourceId
          groupIds: [groupId]
        }
      }
    ]
  }
}

resource zoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2023-11-01' = if (!empty(privateDnsZoneId)) {
  parent: pe
  name: 'default'
  properties: {
    privateDnsZoneConfigs: concat(
      [
        {
          name: groupId
          properties: { privateDnsZoneId: privateDnsZoneId }
        }
      ],
      map(extraPrivateDnsZoneIds, z => {
        name: replace(last(split(z, '/')), '.', '-')
        properties: { privateDnsZoneId: z }
      })
    )
  }
}

output id string = pe.id
