// The quota tier sync as a timer function: every 10 minutes it makes the heavy and premium lists of the
// gateway (named values aifapim-tier-*) equal to the Entra groups of quota-tiers.json. The code is
// quota-sync-function/ in aifapim-config and is published with its publish.sh after this deployment.
//
// It runs as the user-assigned identity id-quota-sync-<suffix>, made on its own first so that a tenant
// admin could grant it the Graph application role GroupMember.ReadBasic.All (not a Bicep resource).
// Declaring it here adopts it by name: same name, region and tags, no change.
//
// The function app has no virtual network integration: the request-log subnet has no route to Graph or
// ARM, and BNL policy denies public IP addresses, so there is no NAT gateway to give it one. Its host
// storage is therefore reached over the public endpoint, with shared keys off and Entra roles only.

@description('Unique suffix used in resource names (same suffix as the rest of the stack).')
param uniqueSuffix string

param location string

param tags object = {}

@description('Name of the existing API Management gateway in this resource group, whose named values the function writes.')
param apimName string

@description('Name of the existing Application Insights component, and its connection string, used for the function logs.')
param applicationInsightsName string
param applicationInsightsConnectionString string

@description('Resource ID of the Log Analytics workspace that holds AppRequests, for the alert on failed runs.')
param workspaceResourceId string

@description('Resource ID of the action group that receives the alert.')
param actionGroupId string

@description('Python version of the function app.')
param pythonVersion string = '3.13'

@description('The tiers whose lists the sync writes (named values aifapim-tier-<tier>), the same as in quota-tiers.json. The lists must exist: quota-tier.py init creates them. The blocked and restricted lists are not here on purpose.')
param syncedTiers array = [
  'heavy'
  'premium'
]

var azureRoles = loadJsonContent('../azure_roles.json')
var identityName = 'id-quota-sync-${uniqueSuffix}'
var functionAppName = 'func-quotasync-${uniqueSuffix}'
var hostStorageName = 'stqsync${uniqueSuffix}'
var deployContainerName = 'app-package'

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: identityName
  location: location
  tags: tags
}

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimName
}

resource applicationInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: applicationInsightsName
}

// Role names are unique in the tenant and group names only in a subscription, so the names carry
// the suffix of the group and subscription as well. Neither role has listValue/action, so neither
// reads a secret value. The reader is on the whole gateway because the sync reads all four lists
// (blocked and restricted too, to know who is on them); it writes only the lists of syncedTiers, so a
// compromised function cannot unblock a caller or lift a restriction.
resource tierListsReader 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(resourceGroup().id, 'AIFAPIM Quota Tier Lists')
  properties: {
    roleName: 'AIFAPIM Quota Tier Lists Reader (${resourceGroup().name}, ${uniqueSuffix})'
    description: 'Read the named values of an API Management gateway (the quota tier lists), and nothing else.'
    type: 'CustomRole'
    permissions: [
      {
        actions: [
          'Microsoft.ApiManagement/service/namedValues/read'
        ]
      }
    ]
    assignableScopes: [
      resourceGroup().id
    ]
  }
}

resource tierListsWriter 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(resourceGroup().id, 'AIFAPIM Quota Tier Lists Writer')
  properties: {
    roleName: 'AIFAPIM Quota Tier Lists Writer (${resourceGroup().name}, ${uniqueSuffix})'
    description: 'Write a named value of an API Management gateway (a quota tier list), and nothing else. Assign it on the named values, not on the gateway.'
    type: 'CustomRole'
    permissions: [
      {
        actions: [
          'Microsoft.ApiManagement/service/namedValues/write'
        ]
      }
    ]
    assignableScopes: [
      resourceGroup().id
    ]
  }
}

resource namedValuesRead 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: apim
  name: guid(apim.id, identity.id, tierListsReader.id)
  properties: {
    roleDefinitionId: tierListsReader.id
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
    description: 'Read the quota tier lists'
  }
}

resource tierLists 'Microsoft.ApiManagement/service/namedValues@2024-05-01' existing = [for tier in syncedTiers: {
  parent: apim
  name: 'aifapim-tier-${tier}'
}]

resource tierListsWrite 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for (tier, i) in syncedTiers: {
  scope: tierLists[i]
  name: guid(tierLists[i].id, identity.id, tierListsWriter.id)
  properties: {
    roleDefinitionId: tierListsWriter.id
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
    description: 'Write the ${tier} quota tier list'
  }
}]

// Host storage: function host files, the deployment package and the timer's lock.
resource hostStorage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: hostStorageName
  location: location
  tags: tags
  kind: 'StorageV2'
  sku: {
    name: 'Standard_LRS'
  }
  properties: {
    accessTier: 'Hot'
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    defaultToOAuthAuthentication: true
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    publicNetworkAccess: 'Enabled'
    networkAcls: {
      defaultAction: 'Allow'
      bypass: 'AzureServices'
    }
  }
}

resource hostBlobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  parent: hostStorage
  name: 'default'
}

resource deployContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: hostBlobService
  name: deployContainerName
  properties: {
    publicAccess: 'None'
  }
}

var hostStorageRoles = [
  azureRoles.StorageBlobDataOwner
  azureRoles.StorageQueueDataContributor
  azureRoles.StorageTableDataContributor
]

resource hostStorageAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for role in hostStorageRoles: {
  scope: hostStorage
  name: guid(hostStorage.id, identity.id, role)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', role)
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}]

resource aiPublisher 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: applicationInsights
  name: guid(applicationInsights.id, identity.id, azureRoles.MonitoringMetricsPublisher)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', azureRoles.MonitoringMetricsPublisher)
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
    description: 'Function logs to Application Insights (Entra auth only)'
  }
}

resource plan 'Microsoft.Web/serverfarms@2024-04-01' = {
  name: 'asp-quotasync-${uniqueSuffix}'
  location: location
  tags: tags
  kind: 'functionapp'
  sku: {
    name: 'FC1'
    tier: 'FlexConsumption'
  }
  properties: {
    reserved: true
  }
}

resource functionApp 'Microsoft.Web/sites@2024-04-01' = {
  name: functionAppName
  location: location
  tags: tags
  kind: 'functionapp,linux'
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${identity.id}': {}
    }
  }
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    functionAppConfig: {
      deployment: {
        storage: {
          type: 'blobContainer'
          value: '${hostStorage.properties.primaryEndpoints.blob}${deployContainerName}'
          authentication: {
            type: 'UserAssignedIdentity'
            userAssignedIdentityResourceId: identity.id
          }
        }
      }
      scaleAndConcurrency: {
        // One instance, so never two syncs at once: the sync is one writer (see quota-sync.py).
        maximumInstanceCount: 1
        instanceMemoryMB: 512
      }
      runtime: {
        name: 'python'
        version: pythonVersion
      }
    }
    siteConfig: {
      appSettings: [
        { name: 'AzureWebJobsStorage__credential', value: 'managedidentity' }
        { name: 'AzureWebJobsStorage__clientId', value: identity.properties.clientId }
        { name: 'AzureWebJobsStorage__blobServiceUri', value: hostStorage.properties.primaryEndpoints.blob }
        { name: 'AzureWebJobsStorage__queueServiceUri', value: hostStorage.properties.primaryEndpoints.queue }
        { name: 'AzureWebJobsStorage__tableServiceUri', value: hostStorage.properties.primaryEndpoints.table }
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: applicationInsightsConnectionString }
        { name: 'APPLICATIONINSIGHTS_AUTHENTICATION_STRING', value: 'ClientId=${identity.properties.clientId};Authorization=AAD' }
        { name: 'QUOTA_SYNC_CLIENT_ID', value: identity.properties.clientId }
        { name: 'GATEWAY_RESOURCE_ID', value: apim.id }
      ]
    }
  }
  dependsOn: [
    deployContainer
    hostStorageAccess
  ]
}

// The timer's invocations are AppRequests rows, successful or not, so one rule covers a sync that
// fails (a group with no members, a list changed by someone else) and a timer that has stopped.
resource noSuccessfulRun 'Microsoft.Insights/scheduledQueryRules@2023-12-01' = {
  name: 'Quota-Sync-No-Successful-Run-${uniqueSuffix}'
  location: location
  tags: tags
  kind: 'LogAlert'
  properties: {
    description: 'The quota tier sync (function ${functionAppName}) has not succeeded in the last hour. It runs every 10 minutes: look at its failed requests in Application Insights for the reason, then at the tier lists (quota-tier.py list).'
    enabled: true
    severity: 2
    evaluationFrequency: 'PT15M'
    windowSize: 'PT1H'
    skipQueryValidation: true
    scopes: [
      workspaceResourceId
    ]
    criteria: {
      allOf: [
        {
          query: 'AppRequests | where AppRoleName =~ "${functionAppName}" and Success == true'
          timeAggregation: 'Count'
          operator: 'LessThan'
          threshold: 1
          failingPeriods: {
            numberOfEvaluationPeriods: 1
            minFailingPeriodsToAlert: 1
          }
        }
      ]
    }
    actions: {
      actionGroups: [
        actionGroupId
      ]
    }
    autoMitigate: true
  }
}

output functionAppName string = functionApp.name
output identityName string = identity.name
