// One managed online endpoint with one deployment of a registry model, in an existing Azure
// Machine Learning workspace (aifapim-managed.bicep). Public access is disabled: callers come
// through a private endpoint of the workspace and authenticate with an Entra token.

param location string

param tags object = {}

@description('Name of the existing workspace.')
param workspaceName string

@description('Endpoint name, unique in the region: 3 to 32 letters, digits and hyphens, starting with a letter.')
param endpointName string

@description('Registry asset id of the model.')
param model string

param instanceType string

param instanceCount int

@description('The model is gated on Hugging Face: the endpoint may read the token from the workspace connection HuggingFaceTokenConnection.')
param gated bool

var deploymentName = 'default'

resource workspace 'Microsoft.MachineLearningServices/workspaces@2026-09-01' existing = {
  name: workspaceName
}

// No traffic split: the gateway names the deployment in the azureml-model-deployment header.
resource endpoint 'Microsoft.MachineLearningServices/workspaces/onlineEndpoints@2026-09-01' = {
  parent: workspace
  name: endpointName
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    authMode: 'AADToken'
    publicNetworkAccess: 'Disabled'
    properties: gated ? {
      enforce_access_to_default_secret_stores: 'enabled'
    } : {}
  }
}

// No egressPublicNetworkAccess: the workspace's managed network decides the outbound traffic.
resource deployment 'Microsoft.MachineLearningServices/workspaces/onlineEndpoints/deployments@2026-09-01' = {
  parent: endpoint
  name: deploymentName
  location: location
  tags: tags
  sku: {
    name: 'Default'
    capacity: instanceCount
  }
  properties: {
    endpointComputeType: 'Managed'
    model: model
    instanceType: instanceType
  }
}

output scoringUri string = endpoint.properties.scoringUri
output deploymentName string = deployment.name
