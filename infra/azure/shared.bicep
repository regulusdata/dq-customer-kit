// ============================================================================
//  DQ App — shared resources (one per client, used by all its environments)
//
//  - Container Registry: the image pipeline pushes here; every environment
//    pulls the same image, so QA/PROD run exactly what was tested.
//  - Storage account + queues dq-migration-<env>: "Migrate Table Rules" sends
//    rules to the next environment in the list (e.g. dev -> test -> prod)
//    through these queues, one per environment after the first.
//  - AI Foundry account (only when the LLM provider is azure): the LLM that
//    writes DQ rules. The Claude model is deployed in it by hand (see README).
//    With the databricks LLM provider no Foundry account is created.
//
//  Deploy this first (./dq-infra.sh deploy, environment "shared"). Each
//  environment install then grants its own identity access here and reaches
//  the storage account (and Foundry) through private endpoints in its own VNet.
// ============================================================================
targetScope = 'resourceGroup'

@description('Short client name: lowercase letters/digits, 2-10 chars. Used in resource names.')
@minLength(2)
@maxLength(10)
param clientName string

@description('Always "shared"; lets the installer tell this install apart from an environment.')
@allowed(['shared'])
param environment string = 'shared'

param location string = resourceGroup().location
param tags object = {}

@description('Registry tier. Basic (~$5/month, 10 GB) is enough for one app image used by a few environments.')
@allowed(['Basic', 'Standard', 'Premium'])
param acrSku string = 'Basic'

@description('The client\'s environments in promotion order, e.g. [dev, test, prod]. Every environment after the first receives migrations through its own queue.')
@minLength(1)
param environments array = ['dev', 'qa', 'prod']

@description('Optional: object ID of the DevOps service connection principal that pushes images')
param pipelinePrincipalId string = ''

@description('Create the AI Foundry account (the LLM used by DEV)')
param deployFoundry bool = true
@description('Region of the AI Foundry account: one where the Claude models are offered')
param aiLocation string = 'eastus2'

var suffix = take(uniqueString(resourceGroup().id), 5)
var names = {
  acr: 'crdq${clientName}${suffix}' // letters/digits only
  storage: 'stdq${clientName}${suffix}' // letters/digits only, max 24
  foundry: 'aif-dq-${clientName}-${suffix}' // also its subdomain: <name>.services.ai.azure.com
}

var roles = {
  acrPush: '8311e382-0749-4cb8-b61a-304f252e45ec'
}

var migrationTargetEnvironments = skip(environments, 1)

// ── Container Registry ──────────────────────────────────────────────────────
// Basic/Standard have no private endpoints; pulls use the public endpoint with
// managed identity sign-in (no admin user, no passwords). The tier can be
// raised later in place (no downtime) by re-deploying with a new acrSku.
resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: names.acr
  location: location
  tags: tags
  sku: { name: acrSku }
  properties: { adminUserEnabled: false }
}

resource acrPushForPipeline 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(pipelinePrincipalId)) {
  scope: acr
  name: guid(acr.id, pipelinePrincipalId, roles.acrPush)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.acrPush)
    principalId: pipelinePrincipalId
    principalType: 'ServicePrincipal'
  }
}

// ── Migration queues (private) ──────────────────────────────────────────────
// The environment list is kept as a tag so each environment install can read it,
// also from another machine than the one that ran the shared install.
resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: names.storage
  location: location
  tags: union(tags, { 'dq-environments': join(environments, ',') })
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: {
    minimumTlsVersion: 'TLS1_2'
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false // identities only, no account keys
    publicNetworkAccess: 'Disabled'
    networkAcls: { defaultAction: 'Deny', bypass: 'AzureServices' }
  }
}

resource queueService 'Microsoft.Storage/storageAccounts/queueServices@2023-05-01' = {
  parent: storage
  name: 'default'
}

resource migrationQueues 'Microsoft.Storage/storageAccounts/queueServices/queues@2023-05-01' = [for target in migrationTargetEnvironments: {
  parent: queueService
  name: 'dq-migration-${target}'
}]

// ── AI Foundry (private, identities only) ───────────────────────────────────
// Only the account is created here. Deploy the Claude model in it by hand
// (Marketplace terms and quota differ per subscription), see README.
resource foundry 'Microsoft.CognitiveServices/accounts@2025-06-01' = if (deployFoundry) {
  name: names.foundry
  location: aiLocation
  tags: tags
  kind: 'AIServices'
  sku: { name: 'S0' }
  identity: { type: 'SystemAssigned' }
  properties: {
    customSubDomainName: names.foundry
    allowProjectManagement: true // lets you create a Foundry project to deploy models
    disableLocalAuth: true // no API keys: Entra ID (managed identity) only
    publicNetworkAccess: 'Disabled'
    networkAcls: { defaultAction: 'Deny' }
  }
}

// ── Outputs (saved by dq-infra.sh, read by the environment installs) ────────
output environment string = environment
output acrId string = acr.id
output acrName string = acr.name
output acrLoginServer string = acr.properties.loginServer
output storageAccountId string = storage.id
output storageAccountName string = storage.name
output migrationQueues array = [for target in migrationTargetEnvironments: 'dq-migration-${target}']
output environments array = environments
output foundryId string = deployFoundry ? foundry.id : ''
output foundryName string = deployFoundry ? foundry.name : ''
output foundryEndpoint string = deployFoundry ? 'https://${names.foundry}.services.ai.azure.com/anthropic' : ''
