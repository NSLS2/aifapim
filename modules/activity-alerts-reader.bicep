// Lets the identity of the Activity log alert rule query the workspace that holds AzureActivity.
// Log Analytics Reader here, on the workspace and nothing else; the workspace is in another resource group.

@description('Name of the existing Log Analytics workspace that holds AzureActivity, in this resource group.')
param workspaceName string

@description('Object id of the identity of the scheduled query rule.')
param principalId string

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = {
  name: workspaceName
}

resource reader 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(workspace.id, principalId, 'activity-alerts-reader')
  scope: workspace
  properties: {
    principalId: principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '73c42c96-874c-492b-b04d-ab87d138a893') // Log Analytics Reader
  }
}
