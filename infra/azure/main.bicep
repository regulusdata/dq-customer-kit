// ============================================================================
//  DQ App — Azure infrastructure (private, internal-only)
//
//  Everything is created in ONE resource group so the install can be removed
//  by deleting that group. In "existing" VNet mode only two subnets are added
//  to the client's VNet.
//
//  Normally deployed through ./dq-infra.sh, which asks the questions, writes
//  the parameters and shows a what-if preview first.
// ============================================================================
targetScope = 'resourceGroup'

// ── General ─────────────────────────────────────────────────────────────────
@description('Short client name: lowercase letters/digits, 2-10 chars. Used in resource names.')
@minLength(2)
@maxLength(10)
param clientName string

@description('Environment name, one of the shared install\'s environment list (e.g. dev, test, uat, prod). Used in every resource name so the environments stay apart.')
@minLength(2)
@maxLength(10)
param environment string

param location string = resourceGroup().location
param tags object = {}

// ── Network ─────────────────────────────────────────────────────────────────
@allowed(['new', 'existing'])
param vnetMode string

@description('new mode: VNet address range, /25 or larger')
param vnetAddressPrefix string = ''

@description('existing mode: subscription of the client VNet')
param existingVnetSubscriptionId string = subscription().subscriptionId
@description('existing mode: resource group of the client VNet')
param existingVnetResourceGroup string = ''
@description('existing mode: name of the client VNet')
param existingVnetName string = ''
@description('existing mode: Container Apps subnet range (/27 or larger, /26 recommended)')
param appsSubnetPrefix string = ''
@description('existing mode: private endpoint subnet range (/28 or larger)')
param peSubnetPrefix string = ''

@description('Create private DNS zones (false = client registers DNS records in their own DNS)')
param createPrivateDnsZones bool = true
@description('Extra VNets (e.g. the client hub) to link the private DNS zones to')
param extraDnsLinkVnetIds array = []

// ── Logging ─────────────────────────────────────────────────────────────────
@description('Existing Log Analytics workspace resource ID. Empty = create one.')
param existingLogAnalyticsId string = ''

// ── PostgreSQL ──────────────────────────────────────────────────────────────
param pgAdminLogin string = 'dqpgadmin'
@secure()
param pgAdminPassword string
@description('Object ID of the Entra user/group that administers PostgreSQL')
param pgEntraAdminObjectId string
@description('UPN (user) or display name (group) of that admin')
param pgEntraAdminName string
@allowed(['User', 'Group'])
param pgEntraAdminType string = 'User'
param pgSkuName string = 'Standard_B1ms'
param pgSkuTier string = 'Burstable'
param pgVersion string = '16'
param pgStorageSizeGB int = 32

// ── Application ─────────────────────────────────────────────────────────────
@description('Image to run. Re-deploys pass the current image so it is not reset.')
param appImage string = 'mcr.microsoft.com/k8se/quickstart:latest'
@description('Client ID of the Entra app registration used for sign-in')
param appRegistrationClientId string
@description('Non-secret app settings (environment variables)')
param appSettings object = {}
@description('Write appSecrets to Key Vault (first deploy, or when updating them)')
param writeAppSecrets bool = true
@secure()
@description('{ azureClientSecret, servicenowPassword, dqAppCertificate }')
param appSecrets object = {}
param appCpu string = '0.5'
param appMemory string = '1Gi'
param minReplicas int = 0
param maxReplicas int = 20
@description('Seconds with no traffic or queued jobs before the app scales to zero (idle sign-out is 15 minutes)')
param cooldownPeriod int = 1800
@description('Schedule (UTC cron) of the user/group sync job')
param userSyncCron string = '0 2 * * *'
@description('Optional: object ID of a separate DevOps pipeline identity that deploys images')
param pipelinePrincipalId string = ''
@description('The app identity also runs the image pipeline: AcrPush, update the app and migration job (default true)')
param appIdentityDeploys bool = true

// ── Shared resources (made once per client by shared.bicep) ─────────────────
@description('Resource ID of the shared Container Registry')
param sharedAcrId string

// Rule migration between environments (shared storage account + queues).
// Rules move one step at a time along the shared install's environment list,
// e.g. dev -> test -> prod. The installer sets the role from the position:
// send   = first environment: sends to dq-migration-<next>
// relay  = a middle environment: listens on dq-migration-<own name>, sends to dq-migration-<next>
// listen = last environment: listens on dq-migration-<own name>
// none   = no migration between environments
@allowed(['send', 'relay', 'listen', 'none'])
param migrationRole string = 'none'
@description('send/relay/listen: resource ID of the shared storage account')
param migrationStorageAccountId string = ''
@description('send/relay: the next environment in the list; this one sends to dq-migration-<nextEnvironment>')
param nextEnvironment string = ''

@description('Stage the app runs as (its ENVIRONMENT setting): dev = rules are made here, qa = a middle environment, prod = the last one. Empty = the environment name.')
@allowed(['', 'dev', 'qa', 'prod'])
param appEnvironment string = ''

// AI Foundry (the LLM that writes DQ rules): DEV only.
@description('Resource ID of the shared AI Foundry account; empty = this environment does not use it')
param foundryAccountId string = ''
@description('Name of the Claude deployment made by hand in the Foundry account')
param foundryDeploymentName string = 'claude-sonnet-4-6'

// Which LLM the app calls (app setting LLM_PROVIDER): azure = AI Foundry above,
// databricks = Databricks Unity Gateway, signed in as each domain's Databricks identity.
@description('LLM the app calls: azure (AI Foundry) or databricks (Unity Gateway)')
@allowed(['azure', 'databricks'])
param llmProvider string = 'azure'
@description('Databricks Unity Gateway model (Unity Catalog name), used when llmProvider is databricks')
param databricksModel string = 'system.ai.claude-sonnet-5-6'
@description('OAuth scopes for Databricks service principal tokens (app setting DATABRICKS_OAUTH_SCOPES), space-separated, exactly as assigned to the service principal in Databricks; empty = default for the LLM provider')
param databricksOauthScopes string = ''

// ── Names ───────────────────────────────────────────────────────────────────
// <client>-<environment> in every name, e.g. psql-dq-acme-dev-x1y2z.
var suffix = take(uniqueString(resourceGroup().id), 5)
var ce = '${clientName}-${environment}'
var names = {
  vnet: 'vnet-dq-${ce}'
  appsSubnet: 'snet-dq-${ce}-apps'
  peSubnet: 'snet-dq-${ce}-pe'
  // The environment is in the name so dev/qa/prod are easy to tell apart on the
  // shared registry, queues and Foundry. The PostgreSQL role is pgRole below.
  identity: 'dataquality_uami_role_${environment}'
  logs: 'law-dq-${ce}'
  env: 'cae-dq-${ce}'
  app: 'dqapp-${environment}'
  job: 'user-idp-sync-${environment}'
  migrationJob: 'db-migration-${environment}'
  kv: 'kv-${ce}-${suffix}' // max 24 characters
  pg: 'psql-dq-${ce}-${suffix}'
}

// PostgreSQL role the app signs in as (PG_USER): the same in every environment.
// The client admin maps it to this environment's identity by object ID
// (SECURITY LABEL ... 'aadauth,oid=<principal id>,type=service'), so it does
// not need to match the identity's name.
var pgRole = 'dataquality_uami_role'

var roles = {
  kvSecretsOfficer: 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7' // read and write secrets
  contributor: 'b24988ac-6180-42a0-ab88-20f7382dd24c'
  reader: 'acdd72a7-3385-48ef-bd42-f606fba81ae7'
}

// ── Network ─────────────────────────────────────────────────────────────────
module netNew 'modules/network-new.bicep' = if (vnetMode == 'new') {
  name: 'dq-network'
  params: {
    location: location
    vnetName: names.vnet
    addressPrefix: vnetAddressPrefix
    appsSubnetName: names.appsSubnet
    peSubnetName: names.peSubnet
    tags: tags
  }
}

module netExisting 'modules/network-existing.bicep' = if (vnetMode == 'existing') {
  name: 'dq-network-subnets'
  scope: resourceGroup(existingVnetSubscriptionId, vnetMode == 'existing' ? existingVnetResourceGroup : resourceGroup().name)
  params: {
    vnetName: existingVnetName
    appsSubnetName: names.appsSubnet
    appsSubnetPrefix: appsSubnetPrefix
    peSubnetName: names.peSubnet
    peSubnetPrefix: peSubnetPrefix
  }
}

var vnetId = vnetMode == 'new'
  ? resourceId('Microsoft.Network/virtualNetworks', names.vnet)
  : resourceId(existingVnetSubscriptionId, existingVnetResourceGroup, 'Microsoft.Network/virtualNetworks', existingVnetName)
var appsSubnetId = '${vnetId}/subnets/${names.appsSubnet}'
var peSubnetId = '${vnetId}/subnets/${names.peSubnet}'
var dnsLinkVnetIds = union([vnetId], extraDnsLinkVnetIds)

// ── Identity ────────────────────────────────────────────────────────────────
resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: names.identity
  location: location
  tags: tags
}

// ── Logs ────────────────────────────────────────────────────────────────────
resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = if (empty(existingLogAnalyticsId)) {
  name: names.logs
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}
var logsId = empty(existingLogAnalyticsId) ? logs.id : existingLogAnalyticsId

// ── Shared resources: registry and migration queues ────────────────────────
// They live in the client's shared resource group (shared.bicep). This install
// only grants its own identity access there.
var acrIdParts = split(sharedAcrId, '/')

resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = {
  scope: resourceGroup(acrIdParts[2], acrIdParts[4])
  name: last(acrIdParts)
}

var useQueue = migrationRole != 'none'
var listensOnQueue = migrationRole == 'listen' || migrationRole == 'relay'
var sendsToQueue = migrationRole == 'send' || migrationRole == 'relay'
var queueAccountName = useQueue ? last(split(migrationStorageAccountId, '/')) : ''
var listenQueueName = 'dq-migration-${environment}'
// Each environment sends to the next one in the list only. Answer files from
// before the environment list pass no nextEnvironment: dev -> qa -> prod.
var legacyNextEnvironment = { dev: 'qa', qa: 'prod' }
var sendTarget = empty(nextEnvironment) ? (legacyNextEnvironment[?environment] ?? '') : nextEnvironment
var sendQueueName = sendsToQueue ? 'dq-migration-${sendTarget}' : ''

var useFoundry = llmProvider == 'azure' && !empty(foundryAccountId)
var foundryName = useFoundry ? last(split(foundryAccountId, '/')) : ''

// The registry, storage account and Foundry are in the same shared resource group.
module sharedAccess 'modules/shared-access.bicep' = {
  name: 'dq-shared-access-${environment}'
  scope: resourceGroup(acrIdParts[2], acrIdParts[4])
  params: {
    acrName: acr.name
    principalId: identity.properties.principalId
    canPushImages: appIdentityDeploys
    migrationRole: migrationRole
    storageAccountName: queueAccountName
    listenQueueName: listenQueueName
    sendQueueName: sendQueueName
    foundryName: foundryName
  }
}

// ── Key Vault (private) ─────────────────────────────────────────────────────
resource kv 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: names.kv
  location: location
  tags: tags
  properties: {
    tenantId: tenant().tenantId
    sku: { family: 'A', name: 'standard' }
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 7
    publicNetworkAccess: 'Disabled'
    networkAcls: { defaultAction: 'Deny', bypass: 'AzureServices' }
  }
}

resource kvSecretsOfficerForApp 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: kv
  name: guid(kv.id, identity.id, roles.kvSecretsOfficer)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.kvSecretsOfficer)
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// Secrets are written through Azure Resource Manager, so this works even
// though the vault has no public network access.
resource pgPasswordSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: kv
  name: 'pg-admin-password'
  properties: { value: pgAdminPassword }
}

var appSecretNames = {
  azureClientSecret: 'azure-client-secret'
  servicenowPassword: 'servicenow-password'
  dqAppCertificate: 'dq-app-certificate'
}

resource appSecretValues 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = [for s in items(appSecretNames): if (writeAppSecrets) {
  parent: kv
  name: s.value
  properties: { value: appSecrets[?s.key] ?? 'not-set' }
}]

module kvDns 'modules/private-dns-zone.bicep' = if (createPrivateDnsZones) {
  name: 'dq-dns-keyvault'
  params: {
    zoneName: 'privatelink.vaultcore.azure.net'
    vnetIds: dnsLinkVnetIds
    tags: tags
  }
  dependsOn: [netNew, netExisting]
}

module kvPe 'modules/private-endpoint.bicep' = {
  name: 'dq-pe-keyvault'
  params: {
    name: 'pe-${names.kv}'
    location: location
    subnetId: peSubnetId
    targetResourceId: kv.id
    groupId: 'vault'
    privateDnsZoneId: createPrivateDnsZones ? kvDns!.outputs.zoneId : ''
    tags: tags
  }
  dependsOn: [netNew, netExisting]
}

// ── PostgreSQL Flexible Server (private) ────────────────────────────────────
resource pg 'Microsoft.DBforPostgreSQL/flexibleServers@2024-08-01' = {
  name: names.pg
  location: location
  tags: tags
  sku: { name: pgSkuName, tier: pgSkuTier }
  properties: {
    version: pgVersion
    administratorLogin: pgAdminLogin
    administratorLoginPassword: pgAdminPassword
    storage: { storageSizeGB: pgStorageSizeGB, autoGrow: 'Disabled' }
    network: { publicNetworkAccess: 'Disabled' }
    authConfig: {
      activeDirectoryAuth: 'Enabled'
      passwordAuth: 'Enabled'
      tenantId: tenant().tenantId
    }
    highAvailability: { mode: 'Disabled' }
    backup: { backupRetentionDays: 7, geoRedundantBackup: 'Disabled' }
  }
}

// pg_cron is required by migration V13. Server settings must be applied one at a time.
resource pgExtensions 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2024-08-01' = {
  parent: pg
  name: 'azure.extensions'
  properties: { value: 'PG_CRON', source: 'user-override' }
}

resource pgPreload 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2024-08-01' = {
  parent: pg
  name: 'shared_preload_libraries'
  properties: { value: 'pg_cron,pg_stat_statements', source: 'user-override' }
  dependsOn: [pgExtensions]
}

// Entra admin: the client's admin only. The app identity is NOT an admin: after
// the install, that admin creates the app's role "dataquality_uami_role" and its
// grants by hand (see README, "After the install").
module pgEntraAdmin 'modules/postgres-admin.bicep' = {
  name: 'dq-pg-admin-client'
  params: {
    serverName: pg.name
    objectId: pgEntraAdminObjectId
    principalName: pgEntraAdminName
    principalType: pgEntraAdminType
  }
  dependsOn: [pgPreload]
}

module pgDns 'modules/private-dns-zone.bicep' = if (createPrivateDnsZones) {
  name: 'dq-dns-postgres'
  params: {
    zoneName: 'privatelink.postgres.database.azure.com'
    vnetIds: dnsLinkVnetIds
    tags: tags
  }
  dependsOn: [netNew, netExisting]
}

module pgPe 'modules/private-endpoint.bicep' = {
  name: 'dq-pe-postgres'
  params: {
    name: 'pe-${names.pg}'
    location: location
    subnetId: peSubnetId
    targetResourceId: pg.id
    groupId: 'postgresqlServer'
    privateDnsZoneId: createPrivateDnsZones ? pgDns!.outputs.zoneId : ''
    tags: tags
  }
  dependsOn: [netNew, netExisting, pgEntraAdmin]
}

// ── Rule migration queue: private endpoint to the shared storage account ────
// DEV publishes rules to dq-migration-<target>. The target app's listener
// turns each message into a Queued job that worker_loop runs locally.

module queueDns 'modules/private-dns-zone.bicep' = if (useQueue && createPrivateDnsZones) {
  name: 'dq-dns-queue'
  params: {
    zoneName: 'privatelink.queue.${az.environment().suffixes.storage}'
    vnetIds: dnsLinkVnetIds
    tags: tags
  }
  dependsOn: [netNew, netExisting]
}

// Each install reaches the account through a private endpoint in its own VNet.
module queuePe 'modules/private-endpoint.bicep' = if (useQueue) {
  name: 'dq-pe-queue'
  params: {
    name: 'pe-stdq-${ce}-queue'
    location: location
    subnetId: peSubnetId
    targetResourceId: migrationStorageAccountId
    groupId: 'queue'
    privateDnsZoneId: createPrivateDnsZones ? queueDns!.outputs.zoneId : ''
    tags: tags
  }
  dependsOn: [netNew, netExisting]
}

// ── AI Foundry: private endpoint to the shared account (DEV) ────────────────
// The account answers on three names; each needs its private DNS zone.
var foundryZoneNames = [
  'privatelink.cognitiveservices.azure.com'
  'privatelink.openai.azure.com'
  'privatelink.services.ai.azure.com'
]

module foundryDns 'modules/private-dns-zone.bicep' = [for (zone, i) in foundryZoneNames: if (useFoundry && createPrivateDnsZones) {
  name: 'dq-dns-foundry-${i}'
  params: {
    zoneName: zone
    vnetIds: dnsLinkVnetIds
    tags: tags
  }
  dependsOn: [netNew, netExisting]
}]

module foundryPe 'modules/private-endpoint.bicep' = if (useFoundry) {
  name: 'dq-pe-foundry'
  params: {
    name: 'pe-aif-dq-${ce}'
    location: location
    subnetId: peSubnetId
    targetResourceId: foundryAccountId
    groupId: 'account'
    privateDnsZoneId: createPrivateDnsZones ? foundryDns[0]!.outputs.zoneId : ''
    extraPrivateDnsZoneIds: createPrivateDnsZones ? [foundryDns[1]!.outputs.zoneId, foundryDns[2]!.outputs.zoneId] : []
    tags: tags
  }
  dependsOn: [netNew, netExisting]
}

// ── Container Apps environment (internal: private IP only) ──────────────────
resource env 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: names.env
  location: location
  tags: tags
  properties: {
    vnetConfiguration: {
      internal: true
      infrastructureSubnetId: appsSubnetId
    }
    workloadProfiles: [
      { name: 'Consumption', workloadProfileType: 'Consumption' }
    ]
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: reference(logsId, '2023-09-01').customerId
        sharedKey: listKeys(logsId, '2023-09-01').primarySharedKey
      }
    }
  }
  dependsOn: [netNew, netExisting]
}

// Lets machines on the network resolve <app>.<env domain> to the private IP.
module envDns 'modules/private-dns-zone.bicep' = if (createPrivateDnsZones) {
  name: 'dq-dns-containerapps'
  params: {
    zoneName: env.properties.defaultDomain
    vnetIds: dnsLinkVnetIds
    aRecords: [
      { name: '*', ip: env.properties.staticIp }
    ]
    tags: tags
  }
}

// ── Container App ───────────────────────────────────────────────────────────
var appFqdn = '${names.app}.${env.properties.defaultDomain}'
var appUrl = 'https://${appFqdn}'
var kvSecretUrl = '${kv.properties.vaultUri}secrets/'

var queueSettings = union(
  useQueue ? { AZURE_STORAGE_ACCOUNT_NAME: queueAccountName } : {},
  sendsToQueue ? { MIGRATION_TARGET_QUEUE: sendQueueName } : {},
  listensOnQueue
    ? {
        ENABLE_MIGRATION_LISTENER: 'true'
        MIGRATION_QUEUE_NAME: listenQueueName
      }
    : {}
)

// LLM: LLM_PROVIDER=azure → AI Foundry, signed in with the app identity.
//      LLM_PROVIDER=databricks → Databricks Unity Gateway model MODEL, signed in as
//      each domain's Databricks identity (it needs EXECUTE on the model).
var foundrySettings = useFoundry
  ? {
      AZURE_FOUNDRY_ENDPOINT: 'https://${foundryName}.services.ai.azure.com/anthropic'
      AZURE_OPENAI_DEPLOYMENT_NAME: foundryDeploymentName
    }
  : {}
var llmSettings = union(
  { LLM_PROVIDER: llmProvider },
  llmProvider == 'databricks' ? { MODEL: databricksModel } : {},
  {
    DATABRICKS_OAUTH_SCOPES: !empty(databricksOauthScopes)
      ? databricksOauthScopes
      : (llmProvider == 'databricks' ? 'ai-gateway sql:restricted-query' : 'sql:restricted-query')
  }
)

var infraSettings = union(queueSettings, foundrySettings, llmSettings, {
  ENVIRONMENT: empty(appEnvironment) ? environment : appEnvironment
  SOURCE_SCHEMA_NAME: 'dataquality'
  PG_SERVER: pg.properties.fullyQualifiedDomainName
  PG_DB: 'postgres'
  PG_USER: pgRole
  PG_PORT: '5432'
  #disable-next-line no-hardcoded-env-urls
  PG_AAD_SCOPE: 'https://ossrdbms-aad.database.windows.net/.default'
  USER_ASSIGNED_IDENTITY_CLIENT_ID: identity.properties.clientId
  AZURE_TENANT_ID: tenant().tenantId
  CLOUD_PROVIDER: 'azure' // hosting cloud (VM scaling); the LLM is LLM_PROVIDER
  AZURE_CLIENT_ID: appRegistrationClientId
  // The app derives REST_API_AUDIENCE (api://<client id>), VITE_AZURE_CLIENT_ID,
  // VITE_AZURE_TENANT_ID, VITE_ENV and VITE_REDIRECT_URL from the values here.
  VITE_BACKEND_BASE: appUrl
})

var secretEnv = [
  { name: 'AZURE_CLIENT_SECRET', secretRef: 'azure-client-secret' }
  { name: 'SERVICENOW_PASSWORD', secretRef: 'servicenow-password' }
  { name: 'DQ_APP_CERTIFICATE', secretRef: 'dq-app-certificate' }
]

// Key Vault references shared by the app and the migration job.
var appSecretRefs = [
  { name: 'pg-admin-password', keyVaultUrl: '${kvSecretUrl}pg-admin-password', identity: identity.id }
  { name: 'azure-client-secret', keyVaultUrl: '${kvSecretUrl}azure-client-secret', identity: identity.id }
  { name: 'servicenow-password', keyVaultUrl: '${kvSecretUrl}servicenow-password', identity: identity.id }
  { name: 'dq-app-certificate', keyVaultUrl: '${kvSecretUrl}dq-app-certificate', identity: identity.id }
]

// Infra-derived values win over anything with the same name in appSettings.
// Empty values are left out (the app then uses its own default).
var appEnv = concat(
  map(items(infraSettings), s => { name: s.key, value: s.value }),
  map(
    filter(items(appSettings), s => !contains(infraSettings, s.key) && !empty(string(s.value))),
    s => { name: s.key, value: string(s.value) }
  ),
  secretEnv
)

// 2025-01-01: needed for managed identity on the queue scale rule
resource app 'Microsoft.App/containerApps@2025-01-01' = {
  name: names.app
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${identity.id}': {} }
  }
  properties: {
    environmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single' // required for sticky sessions; a new image replaces the old revision
      ingress: {
        external: true // "external" inside an internal environment = reachable on the VNet only
        targetPort: 8000
        transport: 'auto'
        allowInsecure: false
        stickySessions: { affinity: 'sticky' } // a user stays on one replica
      }
      registries: [
        { server: acr.properties.loginServer, identity: identity.id }
      ]
      secrets: appSecretRefs
    }
    template: {
      containers: [
        {
          name: 'dqapp'
          image: appImage
          resources: { cpu: json(appCpu), memory: appMemory }
          env: appEnv
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: maxReplicas
        cooldownPeriod: cooldownPeriod
        rules: concat([
          {
            // Wake the app for user requests
            name: 'http'
            http: { metadata: { concurrentRequests: '20' } }
          }
          {
            // Start replicas when DQ jobs are queued
            name: 'postgres-queue'
            custom: {
              type: 'postgresql'
              metadata: {
                host: pg.properties.fullyQualifiedDomainName
                port: '5432'
                dbName: 'postgres'
                userName: pgAdminLogin
                sslmode: 'require'
                query: 'SELECT count(*) FROM dataquality.monitor WHERE status=\'Queued\''
                targetQueryValue: '1'
                activationTargetQueryValue: '1'
              }
              auth: [
                { secretRef: 'pg-admin-password', triggerParameter: 'password' }
              ]
            }
          }
        ], listensOnQueue ? [
          {
            // Wake the app when a migration arrives, so the listener can pick it up
            name: 'migration-queue'
            custom: {
              type: 'azure-queue'
              identity: identity.id
              metadata: {
                accountName: queueAccountName
                queueName: listenQueueName
                queueLength: '1'
                activationQueueLength: '0'
              }
            }
          }
        ] : [])
      }
    }
  }
  dependsOn: [
    sharedAccess
    kvSecretsOfficerForApp
    pgPasswordSecret
    appSecretValues
    kvPe
    pgPe
    queuePe
    foundryPe
  ]
}

resource appContributorForApp 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: app
  name: guid(app.id, identity.id, roles.contributor)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.contributor)
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// ── Scheduled user/group sync ───────────────────────────────────────────────
resource userSyncJob 'Microsoft.App/jobs@2024-03-01' = {
  name: names.job
  location: location
  tags: tags
  properties: {
    environmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: 'Schedule'
      replicaTimeout: 300
      replicaRetryLimit: 2
      scheduleTriggerConfig: {
        cronExpression: userSyncCron
        parallelism: 1
        replicaCompletionCount: 1
      }
    }
    template: {
      containers: [
        {
          name: 'user-sync'
          image: 'curlimages/curl:latest'
          command: ['curl']
          args: ['--fail', '-sS', '-X', 'POST', '${appUrl}/useraccess']
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
        }
      ]
    }
  }
}

// ── Database migration (manual trigger) ────────────────────────────────────
// Runs migration.py with the app's image, settings and identity. Not scheduled:
// start it after each new image (dq-infra.sh migrate, or "Run now" in the portal).
//
// First, an init container signs in as the password admin and prepares the
// roles and pg_cron (safe to repeat). The app role dataquality_uami_role itself
// must already exist: the client's PostgreSQL admin creates it after the install.
var dbSetupSql = '''
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'app_rls_user') THEN
    CREATE ROLE app_rls_user NOLOGIN;
  END IF;
END $$;
ALTER ROLE dataquality_uami_role BYPASSRLS;
GRANT app_rls_user TO dataquality_uami_role;
GRANT CREATE, CONNECT ON DATABASE postgres TO dataquality_uami_role;
CREATE EXTENSION IF NOT EXISTS pg_cron;
GRANT USAGE ON SCHEMA cron TO dataquality_uami_role, app_rls_user;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA cron TO dataquality_uami_role;
GRANT SELECT ON ALL TABLES IN SCHEMA cron TO app_rls_user;
'''

resource migrationJob 'Microsoft.App/jobs@2024-03-01' = {
  name: names.migrationJob
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${identity.id}': {} }
  }
  properties: {
    environmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: 'Manual'
      replicaTimeout: 1800
      replicaRetryLimit: 0 // a failed migration should be looked at, not retried
      manualTriggerConfig: {
        parallelism: 1
        replicaCompletionCount: 1
      }
      registries: [
        { server: acr.properties.loginServer, identity: identity.id }
      ]
      secrets: appSecretRefs
    }
    template: {
      initContainers: [
        {
          name: 'db-setup'
          image: 'postgres:16-alpine'
          command: ['psql']
          args: ['-v', 'ON_ERROR_STOP=1', '-c', dbSetupSql]
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: [
            { name: 'PGHOST', value: pg.properties.fullyQualifiedDomainName }
            { name: 'PGPORT', value: '5432' }
            { name: 'PGDATABASE', value: 'postgres' }
            { name: 'PGUSER', value: pgAdminLogin }
            { name: 'PGPASSWORD', secretRef: 'pg-admin-password' }
            { name: 'PGSSLMODE', value: 'require' }
          ]
        }
      ]
      containers: [
        {
          name: 'db-migration'
          image: appImage
          command: ['python3']
          args: ['/app/migration.py', '--migrations-dir', '/app/migration']
          resources: { cpu: json(appCpu), memory: appMemory }
          env: appEnv
        }
      ]
    }
  }
  dependsOn: [
    sharedAccess
    kvSecretsOfficerForApp
    pgPasswordSecret
    appSecretValues
    kvPe
    pgPe
  ]
}

// ── The app identity also runs the image pipeline (default; off with APP_IDENTITY_DEPLOYS=no) ─
// The DevOps service connection federates to this identity. AcrPush on the
// shared registry comes from shared-access; Contributor on the app is above.
resource readerForAppDeploy 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (appIdentityDeploys) {
  name: guid(resourceGroup().id, identity.id, roles.reader)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.reader)
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource migrationJobContributorForAppDeploy 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (appIdentityDeploys) {
  scope: migrationJob
  name: guid(migrationJob.id, identity.id, roles.contributor)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.contributor)
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// ── Optional: a separate DevOps pipeline identity that deploys images ──────
// (It pushes images to the shared registry: AcrPush is granted by shared.bicep.)
resource readerForPipeline 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(pipelinePrincipalId)) {
  name: guid(resourceGroup().id, pipelinePrincipalId, roles.reader)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.reader)
    principalId: pipelinePrincipalId
    principalType: 'ServicePrincipal'
  }
}

resource appContributorForPipeline 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(pipelinePrincipalId)) {
  scope: app
  name: guid(app.id, pipelinePrincipalId, roles.contributor)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.contributor)
    principalId: pipelinePrincipalId
    principalType: 'ServicePrincipal'
  }
}

// The image pipeline also moves the migration job to the new image.
resource migrationJobContributorForPipeline 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(pipelinePrincipalId)) {
  scope: migrationJob
  name: guid(migrationJob.id, pipelinePrincipalId, roles.contributor)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.contributor)
    principalId: pipelinePrincipalId
    principalType: 'ServicePrincipal'
  }
}

// ── Outputs (saved by dq-infra.sh) ──────────────────────────────────────────
output appUrl string = appUrl
output appFqdn string = appFqdn
output environmentStaticIp string = env.properties.staticIp
output environmentDomain string = env.properties.defaultDomain
output containerAppName string = app.name
output migrationJobName string = migrationJob.name
output acrName string = acr.name
output acrLoginServer string = acr.properties.loginServer
output keyVaultName string = kv.name
output postgresServerName string = pg.name
output postgresFqdn string = pg.properties.fullyQualifiedDomainName
output identityName string = identity.name
output identityClientId string = identity.properties.clientId
output identityPrincipalId string = identity.properties.principalId
output pgRole string = pgRole
output appIdentityDeploys bool = appIdentityDeploys
output foundryName string = foundryName
output foundryDeploymentName string = useFoundry ? foundryDeploymentName : ''
output llmProvider string = llmProvider
output databricksModel string = llmProvider == 'databricks' ? databricksModel : ''
output vnetId string = vnetId
output appsSubnetName string = names.appsSubnet
output peSubnetName string = names.peSubnet
output migrationRole string = migrationRole
output migrationStorageAccountName string = queueAccountName
