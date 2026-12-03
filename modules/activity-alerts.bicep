// Alerts on changes to who can read the gateway logs and to the logging itself, from the Azure
// Activity log that the subscription exports to a Log Analytics workspace (AzureActivity).
//
//   1. One scheduled query rule (modules/activity-alerts.kql, every 5 minutes) with four triggers:
//      the Privileged Monitoring Data Reader role granted over a gateway workspace, any change by
//      hand to role assignments, tables, workspaces, diagnostic settings, alert rules and action
//      groups in the watched resource groups, a role assignment or diagnostic setting written by
//      a deployment that no deployment of the last two days wrote, and any change to the
//      subscription's Activity log export. It mails the action group of the gateway.
//   2. Two Activity log alerts that read the Activity log directly (no export, no ingestion delay)
//      and mail a second action group: they report the deletion of the rule, of the action groups,
//      of the resource group locks and of the export, which would blind or silence the rule. The
//      rule reports changes to the two Activity log alerts and to the second action group.
//
// See APIM_V2_MIGRATION.md for what the rule can and cannot see.

@description('Resource ID of the Log Analytics workspace that holds AzureActivity.')
param activityLogWorkspaceId string

@description('Resource ID of the action group that receives the rule (the gateway action group).')
param actionGroupId string

@description('Display name for the second action group receiver.')
param alertEmailName string

@description('Email address of the second action group, which receives the Activity log alerts.')
param alertEmailAddress string

@description('Names of the resource groups of the gateways whose changes are watched (their Activity log events, and the deletion of their locks and alerts).')
param watchedResourceGroups array

@description('Name of the subscription diagnostic setting that exports the Activity log to the workspace.')
param exportSettingName string

@description('Azure region of the scheduled query rule. Must match the region of the workspace.')
param location string

@description('Unique resource-name suffix used elsewhere in the template.')
param uniqueSuffix string

param tags object = {}

var deleteAlertOperations = [
  'Microsoft.Insights/scheduledQueryRules/delete'
  'Microsoft.Insights/actionGroups/delete'
  'Microsoft.Insights/activityLogAlerts/delete'
  'Microsoft.Authorization/locks/delete'
]

resource activityActionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: 'eag-activity-${uniqueSuffix}'
  location: 'global'
  tags: tags
  properties: {
    groupShortName: 'ActivityAlrt'
    enabled: true
    emailReceivers: [
      {
        name: alertEmailName
        emailAddress: alertEmailAddress
        useCommonAlertSchema: true
      }
    ]
  }
}

// Stateless (autoMitigate false): an alert is one mail, with nothing to resolve. Each evaluation
// reads rows ingested in the last 6 minutes, one minute more than the interval, so a row cannot
// fall between two evaluations; the mute keeps the same alert from mailing twice.
resource rule 'Microsoft.Insights/scheduledQueryRules@2023-12-01' = {
  name: 'Activity-Changes-${uniqueSuffix}'
  location: location
  tags: tags
  kind: 'LogAlert'
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    description: 'A change to who can read the gateway logs or to the logging itself: see the Trigger dimension, and open the results to read the events of the CorrelationId.'
    enabled: true
    severity: 1
    evaluationFrequency: 'PT5M'
    windowSize: 'P2D'
    scopes: [
      activityLogWorkspaceId
    ]
    criteria: {
      allOf: [
        {
          query: replace(replace(loadTextContent('activity-alerts.kql'), '__GROUPS__', toLower(string(watchedResourceGroups))), '__EXPORT_SETTING__', toLower(exportSettingName))
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          dimensions: [
            {
              name: 'Trigger'
              operator: 'Include'
              values: [ '*' ]
            }
            {
              name: 'Caller'
              operator: 'Include'
              values: [ '*' ]
            }
            {
              name: 'CorrelationId'
              operator: 'Include'
              values: [ '*' ]
            }
          ]
          failingPeriods: {
            numberOfEvaluationPeriods: 1
            minFailingPeriodsToAlert: 1
          }
        }
      ]
    }
    autoMitigate: false
    muteActionsDuration: 'PT15M'
    actions: {
      actionGroups: [
        actionGroupId
      ]
    }
  }
}

resource resourceGroupDeletes 'Microsoft.Insights/activityLogAlerts@2020-10-01' = {
  name: 'Activity-Deletes-${uniqueSuffix}'
  location: 'global'
  tags: tags
  properties: {
    description: 'The scheduled query rule, an action group, an Activity log alert or a resource group lock of a gateway was deleted.'
    enabled: true
    scopes: [for name in watchedResourceGroups: subscriptionResourceId('Microsoft.Resources/resourceGroups', name)]
    condition: {
      allOf: [
        {
          field: 'category'
          equals: 'Administrative'
        }
        {
          field: 'status'
          equals: 'Succeeded'
        }
        {
          anyOf: [for operation in deleteAlertOperations: {
            field: 'operationName'
            equals: operation
          }]
        }
      ]
    }
    actions: {
      actionGroups: [
        {
          actionGroupId: activityActionGroup.id
        }
      ]
    }
  }
}

resource subscriptionDeletes 'Microsoft.Insights/activityLogAlerts@2020-10-01' = {
  name: 'Activity-Deletes-Subscription-${uniqueSuffix}'
  location: 'global'
  tags: tags
  properties: {
    description: 'A diagnostic setting of the subscription, which exports the Activity log, or an Activity log alert was deleted.'
    enabled: true
    scopes: [
      subscription().id
    ]
    condition: {
      allOf: [
        {
          field: 'category'
          equals: 'Administrative'
        }
        {
          field: 'status'
          equals: 'Succeeded'
        }
        {
          anyOf: [
            {
              field: 'operationName'
              equals: 'Microsoft.Insights/diagnosticSettings/delete'
            }
            {
              field: 'operationName'
              equals: 'Microsoft.Insights/activityLogAlerts/delete'
            }
          ]
        }
      ]
    }
    actions: {
      actionGroups: [
        {
          actionGroupId: activityActionGroup.id
        }
      ]
    }
  }
}

output rulePrincipalId string = rule.identity.principalId
