// The AI Foundry accounts and their model deployments, without the gateway: one account per
// region, with no public network access. The gateway reaches them through its own private
// endpoints (aifapimv2.bicep). Deployed over the resource groups of the retired Classic stacks,
// it keeps their accounts: the names come from the same uniqueString as in aifapim.bicep.

@description('Tags to apply to all resources.')
param tags object = {}

@description('Regions to deploy an AI Foundry account into, each { name, label }. The label is part of the account name.')
param regions array

@description('Model deployments per account, in the order of regions.')
param modelDeployments array

@description('Default TPM capacity for OpenAI (DataZoneStandard) deployments. Overridable per-entry with `capacity`.')
param openaiCapacity int

@description('Default TPM capacity for Anthropic (GlobalStandard) deployments. Overridable per-entry with `capacity`.')
param anthropicCapacity int

@description('Industry for Anthropic model provider data.')
param anthropicIndustry string

@description('Country code for Anthropic model provider data (ISO 3166-1 alpha-2).')
param anthropicCountryCode string

@description('Organization name for Anthropic model provider data.')
param anthropicOrganizationName string

@description('Resource ID of the Log Analytics workspace for the accounts\' diagnostic logs. Leave empty to send none.')
param logAnalyticsWorkspaceId string = ''

@description('Enable the verbose RequestResponse diagnostic category (full request/response bodies). Off by default; bodies can contain PII and add ingest cost.')
param aifDiagnosticsEnableRequestResponse bool = false

@description('Enable the Trace diagnostic category. Off by default.')
param aifDiagnosticsEnableTrace bool = false

@description('Put a CanNotDelete lock on this resource group. Deleting anything in it (a model deployment included) needs the lock removed first.')
param lockResourceGroup bool = false

var unique = uniqueString(resourceGroup().id, subscription().id)

module aif 'modules/aif.bicep' = [for (region, i) in regions: {
  name: 'openai-${region.label}'
  params: {
    location: region.name
    regionLabel: region.label
    uniqueSuffix: unique
    tags: tags
    modelDeployments: modelDeployments[i]
    openaiCapacity: openaiCapacity
    anthropicCapacity: anthropicCapacity
    anthropicIndustry: anthropicIndustry
    anthropicCountryCode: anthropicCountryCode
    anthropicOrganizationName: anthropicOrganizationName
    logAnalyticsWorkspaceId: logAnalyticsWorkspaceId
    diagnosticsEnableRequestResponse: aifDiagnosticsEnableRequestResponse
    diagnosticsEnableTrace: aifDiagnosticsEnableTrace
  }
}]

resource protect 'Microsoft.Authorization/locks@2020-05-01' = if (lockResourceGroup) {
  name: 'protect-${resourceGroup().name}'
  properties: {
    level: 'CanNotDelete'
    notes: 'Remove the lock to delete anything in this group, then add it again (deploy foundry.bicep with lockResourceGroup true).'
  }
}

output accountNames array = [for (region, i) in regions: aif[i].outputs.openAiName]
output accountEndpoints array = [for (region, i) in regions: aif[i].outputs.openAiEndpoint]
