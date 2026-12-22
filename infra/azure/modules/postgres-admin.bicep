// Entra ID administrator on a PostgreSQL Flexible Server.
// (A module, because the object ID of a new managed identity is only known at deploy time.)

param serverName string
param objectId string
param principalName string
@allowed(['User', 'Group', 'ServicePrincipal'])
param principalType string

resource pg 'Microsoft.DBforPostgreSQL/flexibleServers@2024-08-01' existing = {
  name: serverName
}

resource admin 'Microsoft.DBforPostgreSQL/flexibleServers/administrators@2024-08-01' = {
  parent: pg
  name: objectId
  properties: {
    principalType: principalType
    principalName: principalName
    tenantId: tenant().tenantId
  }
}
