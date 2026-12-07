// Managed compute models: Azure Machine Learning registry models (Hugging Face and others) on
// managed online endpoints, in their own resource group, for the v2 gateway (aifapimv2.bicep).
//
// The workspace has a managed network that allows only approved outbound traffic: the required
// rules to its own storage, key vault and registry are added by Azure, and the hosts in
// outboundHosts get FQDN rules (the managed firewall is created with the first one). The
// workspace and every endpoint have public access disabled; the gateway reaches them through a
// private endpoint in its own network (managedWorkspace in aifapimv2.bicep) and calls them with
// its managed identity, which gets only the score action on this workspace.
//
// A gated model (gated: true) reads the Hugging Face token from the workspace connection
// HuggingFaceTokenConnection (key HF_TOKEN). The connection is made by hand after the workspace
// exists, not here, so a redeployment never overwrites the token. Deploy with an empty
// managedModels first, provision the managed network (provisionManagedNetwork), make the
// connection, then deploy again with the models.

@description('Region of the workspace and the endpoints: where the Azure Machine Learning quota for the instance types is.')
param location string = resourceGroup().location

@description('Tags to apply to all resources.')
param tags object = {
  'managed-by': 'bicep'
  project: 'aifapim'
  repository: 'NSLS2/aifapim'
}

type managedModel = {
  @description('Short name, used in the endpoint name and the gateway route. Lower-case letters, digits and hyphens, starting with a letter, at most 18 characters.')
  @maxLength(18)
  name: string
  @description('Registry asset id of the model, such as azureml://registries/HuggingFace/models/facebook-sam3/versions/8.')
  model: string
  @description('VM size of the instances, such as Standard_NC4as_T4_v3. It must be in the model\'s allowed list (if it has one) and in the quota of location.')
  instanceType: string
  @minValue(1)
  instanceCount: int
  @description('The model is gated on Hugging Face: the endpoint reads the token from the workspace connection HuggingFaceTokenConnection.')
  gated: bool
}

@description('The models to serve, one managed online endpoint with one deployment each. Removing a model from the list does not delete its endpoint (incremental deployment): delete it by hand.')
param managedModels managedModel[] = []

@description('Hosts the models may download from, each an FQDN outbound rule on the managed network (ports 80 and 443). Default: Microsoft\'s list for Hugging Face models (Learn, how-to-managed-network, "Scenario: Use HuggingFace models"), the regional Hugging Face hosts it does not cover (https://huggingface.co/.well-known/meta.json), and the storage that anonymous Docker Hub pulls of the serving image are redirected to.')
param outboundHosts array = [
  'huggingface.co'
  '*.huggingface.co'
  'xethub.hf.co'
  '*.xethub.hf.co'
  'cas-server.xethub-eu.hf.co'
  'transfer.xethub-eu.hf.co'
  'us.aws.cdn.hf.co'
  'us.gcp.cdn.hf.co'
  'cdn-lfs-us-1.hf.co'
  'cdn-lfs-eu-1.hf.co'
  'docker.io'
  '*.docker.io'
  '*.docker.com'
  'production.cloudflare.docker.com'
  'docker-images-prod.6aa30f8b08e16409b46e0173d6de2f56.r2.cloudflarestorage.com'
  'cdn.auth0.com'
]

@description('SKU of the managed firewall that enforces the FQDN rules.')
@allowed([
  'Basic'
  'Standard'
])
param firewallSku string = 'Basic'

@description('Name of the v2 gateway (API Management) that calls the endpoints.')
param gatewayName string

@description('Resource group of the v2 gateway.')
param gatewayResourceGroup string

var unique = uniqueString(resourceGroup().id, subscription().id)
var workspaceName = 'mlw-${unique}'

resource gateway 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: gatewayName
  scope: resourceGroup(gatewayResourceGroup)
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: 'stml${unique}'
  location: location
  tags: tags
  sku: {
    name: 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    allowBlobPublicAccess: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
  }
}

// No purge protection: a deleted dev group must be able to come back under the same names.
resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: 'kv-ml-${unique}'
  location: location
  tags: tags
  properties: {
    tenantId: tenant().tenantId
    sku: {
      family: 'A'
      name: 'standard'
    }
    enableRbacAuthorization: true
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
  }
}

// Premium: the managed network reaches a registry with public access disabled through a private
// endpoint, which needs Premium.
resource registry 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: 'acrml${unique}'
  location: location
  tags: tags
  sku: {
    name: 'Premium'
  }
  properties: {
    adminUserEnabled: false
    publicNetworkAccess: 'Disabled'
    networkRuleBypassOptions: 'AzureServices'
  }
}

// The workspace refuses to be created without Application Insights ("Missing dependent resources
// in workspace json"), although the schema lists it as optional.
resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'law-ml-${unique}'
  location: location
  tags: tags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-ml-${unique}'
  location: location
  tags: tags
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logs.id
  }
}

resource workspace 'Microsoft.MachineLearningServices/workspaces@2026-09-01' = {
  name: workspaceName
  location: location
  tags: tags
  kind: 'Default'
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    friendlyName: 'AIFAPIM managed models'
    storageAccount: storage.id
    keyVault: keyVault.id
    containerRegistry: registry.id
    applicationInsights: appInsights.id
    publicNetworkAccess: 'Disabled'
    allowPublicAccessWhenBehindVnet: false
    managedNetwork: {
      isolationMode: 'AllowOnlyApprovedOutbound'
      firewallSku: firewallSku
      managedNetworkKind: 'V1'
      outboundRules: toObject(outboundHosts, h => 'fqdn-${replace(replace(h, '*', 'any'), '.', '-')}', h => {
        type: 'FQDN'
        destination: h
      })
    }
    // No provisionNetworkNow: the network's private endpoints need networkApprover, which can only
    // be assigned once the workspace identity exists. The network is provisioned by hand after
    // this deployment, or by the first endpoint, which depends on the role.
  }
}

// What the managed firewall allowed and denied: table AMLManagedNetworkEvent in law-ml-<unique>.
resource networkEvents 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'managed-network-events'
  scope: workspace
  properties: {
    workspaceId: logs.id
    logs: [
      {
        category: 'ManagedNetworkEvent'
        enabled: true
      }
    ]
  }
}

// The workspace identity approves the private endpoints of its managed network to the storage,
// key vault and registry (required since 2025-04-30).
resource networkApprover 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(resourceGroup().id, workspaceName, 'NetworkConnectionApprover')
  properties: {
    principalId: workspace.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: resourceId('Microsoft.Authorization/roleDefinitions', 'b556d68e-0be0-4f35-a333-ad7ee1ce17ea') // Azure AI Enterprise Network Connection Approver
  }
}

// Role names are unique in the tenant and group names only in a subscription, so the name carries
// the suffix of the group and subscription as well.
resource scorerRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(resourceGroup().id, 'AIFAPIM Online Endpoint Scorer')
  properties: {
    roleName: 'AIFAPIM Online Endpoint Scorer (${resourceGroup().name}, ${unique})'
    description: 'Call (score) the online endpoints of the managed models workspace, and nothing else.'
    type: 'CustomRole'
    permissions: [
      {
        actions: [
          'Microsoft.MachineLearningServices/workspaces/onlineEndpoints/score/action'
        ]
      }
    ]
    assignableScopes: [
      resourceGroup().id
    ]
  }
}

resource gatewayScorer 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(workspace.id, gateway.id, 'OnlineEndpointScorer')
  scope: workspace
  properties: {
    principalId: gateway.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: scorerRole.id
  }
}

module endpoints 'modules/managed-endpoint.bicep' = [for m in managedModels: {
  name: 'managed-endpoint-${m.name}'
  params: {
    location: location
    tags: tags
    workspaceName: workspace.name
    endpointName: '${m.name}-${unique}'
    model: m.model
    instanceType: m.instanceType
    instanceCount: m.instanceCount
    gated: m.gated
  }
  dependsOn: [
    networkApprover
  ]
}]

output workspaceName string = workspace.name
output workspaceId string = workspace.id
output managedModels array = [for (m, i) in managedModels: {
  name: m.name
  scoringUri: endpoints[i].outputs.scoringUri
  deployment: endpoints[i].outputs.deploymentName
}]
