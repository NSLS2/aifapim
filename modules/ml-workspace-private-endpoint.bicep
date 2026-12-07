// A private endpoint into the virtual network for an existing Azure Machine Learning workspace,
// which can be in another resource group and region, and its registration in the private DNS
// zones. The workspace's online endpoints (<endpoint>.<region>.inference.ml.azure.com) resolve
// through the same endpoint.

@description('Region of the private endpoint: the region of the virtual network, not of the workspace.')
param location string

@description('Name of the existing workspace.')
param workspaceName string

@description('Resource group of the workspace.')
param workspaceResourceGroup string

@description('Resource ID of the subnet for the private endpoint.')
param subnetId string

@description('Private DNS zones to register the endpoint in: privatelink.api.azureml.ms and privatelink.notebooks.azure.net.')
param privateDnsZoneIds array

param tags object = {}

resource workspace 'Microsoft.MachineLearningServices/workspaces@2026-09-01' existing = {
  name: workspaceName
  scope: resourceGroup(workspaceResourceGroup)
}

resource privateEndpoint 'Microsoft.Network/privateEndpoints@2023-11-01' = {
  name: 'pe-${workspaceName}'
  location: location
  tags: tags
  properties: {
    subnet: {
      id: subnetId
    }
    privateLinkServiceConnections: [
      {
        name: 'plsc-${workspaceName}'
        properties: {
          privateLinkServiceId: workspace.id
          groupIds: [
            'amlworkspace'
          ]
        }
      }
    ]
  }
}

resource privateDnsZoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2023-11-01' = {
  parent: privateEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      for (zoneId, i) in privateDnsZoneIds: {
        name: 'config-${i}'
        properties: {
          privateDnsZoneId: zoneId
        }
      }
    ]
  }
}
