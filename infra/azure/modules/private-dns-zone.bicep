// Private DNS zone linked to one or more VNets, with optional A records.

param zoneName string
@description('VNet resource IDs to link the zone to')
param vnetIds array
@description('Optional A records: [{ name: \'*\', ip: \'10.0.0.4\' }]')
param aRecords array = []
param tags object = {}

resource zone 'Microsoft.Network/privateDnsZones@2020-06-01' = {
  name: zoneName
  location: 'global'
  tags: tags
}

resource links 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = [for vnetId in vnetIds: {
  parent: zone
  name: 'link-${last(split(vnetId, '/'))}'
  location: 'global'
  tags: tags
  properties: {
    registrationEnabled: false
    virtualNetwork: { id: vnetId }
  }
}]

resource records 'Microsoft.Network/privateDnsZones/A@2020-06-01' = [for r in aRecords: {
  parent: zone
  name: r.name
  properties: {
    ttl: 300
    aRecords: [{ ipv4Address: r.ip }]
  }
}]

output zoneId string = zone.id
