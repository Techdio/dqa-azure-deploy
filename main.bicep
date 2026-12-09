targetScope = 'resourceGroup'

@description('Your Dataverse environment URL, e.g. https://yourorg.crm4.dynamics.com')
param orgUrl string

@description('Naming prefix for Azure resources (lowercase letters, digits, hyphens).')
@minLength(3)
@maxLength(20)
param namePrefix string = 'dqa-${uniqueString(resourceGroup().id)}'

@description('Azure region (recommended: match your Dataverse environment region).')
param location string = resourceGroup().location

@description('Compute size per background lane (billed only while jobs execute; $0 when idle).')
@allowed(['Small', 'Standard', 'Large'])
param computeSize string = 'Standard'

@description('Authentication mode to Dataverse. ManagedIdentity is secretless for same-tenant deployments.')
@allowed(['ManagedIdentity', 'ClientSecret'])
param authMode string = 'ManagedIdentity'

@description('Entra ID Application (client) ID (used only when authMode is ClientSecret).')
param clientId string = ''

@description('Entra ID Client Secret (used only when authMode is ClientSecret).')
@secure()
param clientSecret string = ''

@description('Maximum single execution duration in seconds (default 4 hours; longer jobs checkpoint to Blob and auto-resume).')
@minValue(1800)
@maxValue(43200)
param replicaTimeoutSeconds int = 14400

@description('Concurrent server-side detection workers per lane.')
@minValue(1)
@maxValue(32)
param detectionParallelism int = 8

@description('Maximum concurrent jobs ceiling for Duplicates and Merge lane ($0 when unused; active cap is controlled inside Dynamics 365).')
@minValue(1)
@maxValue(3)
param duplicatesMergeConcurrency int = 3

@description('Maximum concurrent jobs ceiling for Data Health lane ($0 when unused; active cap is controlled inside Dynamics 365).')
@minValue(1)
@maxValue(3)
param dataHealthConcurrency int = 3

@description('Maximum concurrent jobs ceiling for System Maintenance lane ($0 when unused; active cap is controlled inside Dynamics 365).')
@minValue(1)
@maxValue(2)
param systemMaintenanceConcurrency int = 2

@description('Container image for the .NET 10 background engine. Override to mirror into your private ACR.')
param containerImage string = 'ghcr.io/techdio/dqa-engine:latest'

@description('Optional private Azure Container Registry login server (e.g. mycorp.azurecr.io).')
param acrServer string = ''

var cleanPrefix = toLower(replace(namePrefix, '_', '-'))
var sbNamespaceName = take('${cleanPrefix}-sb-${uniqueString(resourceGroup().id)}', 50)
var storageAccountName = take(toLower(replace('dqast${uniqueString(resourceGroup().id)}', '-', '')), 24)
var logAnalyticsName = '${cleanPrefix}-logs'
var acaEnvName = '${cleanPrefix}-env'
var identityName = '${cleanPrefix}-identity'

var cpuVal = computeSize == 'Small' ? json('0.5') : (computeSize == 'Large' ? json('2.0') : json('1.0'))
var memVal = computeSize == 'Small' ? '1Gi' : (computeSize == 'Large' ? '4Gi' : '2Gi')

var lanes = [
  {
    name: 'DuplicatesAndMerge'
    jobName: '${cleanPrefix}-dupes-merge'
    queueName: 'dqa-duplicates-merge'
    maxExecutions: duplicatesMergeConcurrency
  }
  {
    name: 'DataHealth'
    jobName: '${cleanPrefix}-data-health'
    queueName: 'dqa-data-health'
    maxExecutions: dataHealthConcurrency
  }
  {
    name: 'SystemMaintenance'
    jobName: '${cleanPrefix}-sys-maint'
    queueName: 'dqa-system-maintenance'
    maxExecutions: systemMaintenanceConcurrency
  }
]

// Built-in Azure RBAC role definition IDs
var roleSbDataOwner = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '090c5cfd-751d-490a-894a-3ce6f1109419')
var roleStorageBlobDataContributor = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')

resource uami 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: identityName
  location: location
}

resource serviceBus 'Microsoft.ServiceBus/namespaces@2022-10-01-preview' = {
  name: sbNamespaceName
  location: location
  sku: {
    name: 'Basic'
    tier: 'Basic'
  }
  properties: {
    minimumTlsVersion: '1.2'
  }
}

resource sbSendRule 'Microsoft.ServiceBus/namespaces/authorizationRules@2022-10-01-preview' = {
  parent: serviceBus
  name: 'dqa-dataverse-wake'
  properties: {
    rights: ['Send']
  }
}

resource sbQueues 'Microsoft.ServiceBus/namespaces/queues@2022-10-01-preview' = [for lane in lanes: {
  parent: serviceBus
  name: lane.queueName
  properties: {
    lockDuration: 'PT5M'
    maxDeliveryCount: 5
    defaultMessageTimeToLive: 'P14D'
    deadLetteringOnMessageExpiration: false
  }
}]

resource sbOwnerRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(serviceBus.id, uami.id, roleSbDataOwner)
  scope: serviceBus
  properties: {
    roleDefinitionId: roleSbDataOwner
    principalId: uami.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: storageAccountName
  location: location
  sku: {
    name: 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  parent: storage
  name: 'default'
}

resource savedStateContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: blobService
  name: 'saved-state'
  properties: {
    publicAccess: 'None'
  }
}

resource blobRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, uami.id, roleStorageBlobDataContributor)
  scope: storage
  properties: {
    roleDefinitionId: roleStorageBlobDataContributor
    principalId: uami.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: logAnalyticsName
  location: location
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
  }
}

resource acaEnv 'Microsoft.App/managedEnvironments@2025-01-01' = {
  name: acaEnvName
  location: location
  properties: {
    workloadProfiles: [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
    ]
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logAnalytics.properties.customerId
        sharedKey: logAnalytics.listKeys().primarySharedKey
      }
    }
  }
}

var registriesConfig = empty(acrServer) ? [] : [
  {
    server: acrServer
    identity: uami.id
  }
]

var commonSecrets = authMode == 'ClientSecret' ? [
  {
    name: 'crm-client-secret'
    value: clientSecret
  }
] : []

var commonEnv = concat([
  { name: 'OrgUrl', value: trim(orgUrl) }
  { name: 'AuthMode', value: authMode }
  { name: 'ManagedIdentityClientId', value: uami.properties.clientId }
  { name: 'AZURE_CLIENT_ID', value: uami.properties.clientId }
  { name: 'ServiceBusNamespace', value: sbNamespaceName }
  { name: 'ServiceBusSuffix', value: 'servicebus.windows.net' }
  { name: 'AzureRegion', value: location }
  { name: 'SavedStateBlobUrl', value: storage.properties.primaryEndpoints.blob }
  { name: 'SavedStateContainer', value: 'saved-state' }
  { name: 'BulkDetectionDegreeOfParallelism', value: string(detectionParallelism) }
  { name: 'QueueDuplicatesAndMerge', value: 'dqa-duplicates-merge' }
  { name: 'QueueDataHealth', value: 'dqa-data-health' }
  { name: 'QueueSystemMaintenance', value: 'dqa-system-maintenance' }
  { name: 'EngineTemplateVersion', value: '2' }
], authMode == 'ClientSecret' ? [
  { name: 'ClientId', value: clientId }
  { name: 'ClientSecret', secretRef: 'crm-client-secret' }
] : [])

resource laneJobs 'Microsoft.App/jobs@2025-01-01' = [for (lane, idx) in lanes: {
  name: lane.jobName
  location: location
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${uami.id}': {}
    }
  }
  dependsOn: [
    sbQueues[idx]
    sbOwnerRole
    blobRole
    savedStateContainer
  ]
  properties: {
    environmentId: acaEnv.id
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: 'Event'
      replicaTimeout: replicaTimeoutSeconds
      replicaRetryLimit: 1
      registries: registriesConfig
      secrets: commonSecrets
      eventTriggerConfig: {
        parallelism: 1
        replicaCompletionCount: 1
        scale: {
          minExecutions: 0
          maxExecutions: lane.maxExecutions
          pollingInterval: 10
          rules: [
            {
              name: 'servicebus-wake'
              type: 'azure-servicebus'
              identity: uami.id
              metadata: {
                namespace: sbNamespaceName
                queueName: lane.queueName
                messageCount: '1'
              }
            }
          ]
        }
      }
    }
    template: {
      containers: [
        {
          name: 'dqa-engine'
          image: containerImage
          resources: {
            cpu: cpuVal
            memory: memVal
          }
          env: concat(commonEnv, [
            { name: 'EngineRunMode', value: 'DrainOnce' }
            { name: 'EngineLane', value: lane.name }
            { name: 'EngineLaneMaxConcurrency', value: string(lane.maxExecutions) }
          ])
        }
      ]
    }
  }
}]

resource bootstrapJob 'Microsoft.App/jobs@2025-01-01' = {
  name: '${cleanPrefix}-bootstrap'
  location: location
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${uami.id}': {}
    }
  }
  dependsOn: [
    sbQueues
    sbOwnerRole
    blobRole
    savedStateContainer
  ]
  properties: {
    environmentId: acaEnv.id
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: 'Manual'
      replicaTimeout: 600
      replicaRetryLimit: 1
      registries: registriesConfig
      secrets: concat(commonSecrets, [
        {
          name: 'wake-sas-key'
          value: sbSendRule.listKeys().primaryKey
        }
      ])
      manualTriggerConfig: {
        parallelism: 1
        replicaCompletionCount: 1
      }
    }
    template: {
      containers: [
        {
          name: 'dqa-engine-bootstrap'
          image: containerImage
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: concat(commonEnv, [
            { name: 'EngineRunMode', value: 'Bootstrap' }
            { name: 'WakeSasKeyName', value: 'dqa-dataverse-wake' }
            { name: 'WAKE_SAS_KEY', secretRef: 'wake-sas-key' }
          ])
        }
      ]
    }
  }
}

resource sweepJob 'Microsoft.App/jobs@2025-01-01' = {
  name: '${cleanPrefix}-sweep'
  location: location
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${uami.id}': {}
    }
  }
  dependsOn: [
    sbQueues
    sbOwnerRole
    blobRole
  ]
  properties: {
    environmentId: acaEnv.id
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: 'Schedule'
      replicaTimeout: 600
      replicaRetryLimit: 1
      registries: registriesConfig
      secrets: commonSecrets
      scheduleTriggerConfig: {
        cronExpression: '0 * * * *'
        parallelism: 1
        replicaCompletionCount: 1
      }
    }
    template: {
      containers: [
        {
          name: 'dqa-engine-sweep'
          image: containerImage
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          env: concat(commonEnv, [
            { name: 'EngineRunMode', value: 'Sweep' }
          ])
        }
      ]
    }
  }
}

output managedIdentityClientId string = uami.properties.clientId
output managedIdentityName string = uami.name
output bootstrapJobName string = bootstrapJob.name
output serviceBusNamespace string = sbNamespaceName
output resourceGroupName string = resourceGroup().name
