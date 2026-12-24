// Grants one environment's app identity access to the shared resources.
// Deployed at the shared resource group's scope.
//   - AcrPull on the shared registry
//   - AcrPush too when the app identity also runs the image pipeline (DEV)
//   - send:   Storage Queue Data Message Sender on the next environment's queue only
//             (DEV → dq-migration-qa; it cannot write to dq-migration-prod)
//   - listen: Storage Queue Data Contributor on this environment's queue only
//             (read/delete messages; also used by the queue scale rule)
//   - relay:  both (QA: listens on dq-migration-qa, sends to dq-migration-prod)
//   - Cognitive Services User on the AI Foundry account (DEV only)

param acrName string
param principalId string
@description('Also grant AcrPush (the app identity is used by the image pipeline)')
param canPushImages bool = false
@allowed(['none', 'send', 'relay', 'listen'])
param migrationRole string = 'none'
param storageAccountName string = ''
param listenQueueName string = ''
@description('send/relay: the queue this environment sends to (the next environment\'s), e.g. dq-migration-qa')
param sendQueueName string = ''
@description('AI Foundry account to grant access to; empty = none')
param foundryName string = ''

var roles = {
  acrPull: '7f951dda-4ed3-4680-a7ca-43fe172d538d'
  acrPush: '8311e382-0749-4cb8-b61a-304f252e45ec'
  queueSender: 'c6a89b2d-59bc-44d0-9896-0f6e12d7b80a'
  queueContributor: '974c5e8b-45b9-4653-ba55-5f855dd0fb88'
  cognitiveServicesUser: 'a97b65f3-24c7-4388-baec-2e87135dc908'
}

resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = {
  name: acrName
}

resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: acr
  name: guid(acr.id, principalId, roles.acrPull)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.acrPull)
    principalId: principalId
    principalType: 'ServicePrincipal'
  }
}

resource acrPush 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (canPushImages) {
  scope: acr
  name: guid(acr.id, principalId, roles.acrPush)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.acrPush)
    principalId: principalId
    principalType: 'ServicePrincipal'
  }
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' existing = if (migrationRole != 'none') {
  name: storageAccountName
}

resource queueService 'Microsoft.Storage/storageAccounts/queueServices@2023-05-01' existing = if (migrationRole != 'none') {
  parent: storage
  name: 'default'
}

var sends = migrationRole == 'send' || migrationRole == 'relay'
var listens = migrationRole == 'listen' || migrationRole == 'relay'

// The queue this environment sends to (the next environment's), and the one it listens on.
resource sendQueue 'Microsoft.Storage/storageAccounts/queueServices/queues@2023-05-01' existing = if (sends) {
  parent: queueService
  name: sendQueueName
}

resource listenQueue 'Microsoft.Storage/storageAccounts/queueServices/queues@2023-05-01' existing = if (listens) {
  parent: queueService
  name: listenQueueName
}

resource sendAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (sends) {
  scope: sendQueue
  name: guid(sendQueue.id, principalId, roles.queueSender)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.queueSender)
    principalId: principalId
    principalType: 'ServicePrincipal'
  }
}

resource listenAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (listens) {
  scope: listenQueue
  name: guid(listenQueue.id, principalId, roles.queueContributor)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.queueContributor)
    principalId: principalId
    principalType: 'ServicePrincipal'
  }
}

resource foundry 'Microsoft.CognitiveServices/accounts@2025-06-01' existing = if (!empty(foundryName)) {
  name: foundryName
}

resource foundryAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(foundryName)) {
  scope: foundry
  name: guid(foundry.id, principalId, roles.cognitiveServicesUser)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.cognitiveServicesUser)
    principalId: principalId
    principalType: 'ServicePrincipal'
  }
}
