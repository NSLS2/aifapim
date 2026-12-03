// Alert when one key (or Entra caller) uses an unusually large amount of tokens in 24 hours: the
// early warning next to the hard quota in the API policies. The tokens are weighted by price
// (input 1, cache read 0.1, cache write 1.25, output 5, as in the cost panels of the dashboard), so
// a key that reads a lot from the cache does not alert but one that writes a lot of output does.
// Evaluated every hour over the last 24 hours, one alert per key, mailed to the action group of
// the gateway. The weights follow the cost panels: an OpenAI API's Prompt Tokens already include
// the cached ones, so for those APIs the cached tokens are weighted -0.9 (1 - 0.9 = 0.1 in all).
// Output is the native Completion Tokens metric, which APIM fills for Anthropic as well (Classic
// since 2026-09-18, v2 from the start); the policy's own Anthropic Completion Tokens would count the
// same output twice.

@description('Azure region of the scheduled query rule. Must match the Log Analytics workspace region.')
param location string

@description('Resource ID of the Log Analytics workspace that holds AppMetrics.')
param workspaceResourceId string

@description('Resource ID of the action group that receives the alert.')
param actionGroupId string

@description('Unique resource-name suffix used elsewhere in the template.')
param uniqueSuffix string

@description('Weighted tokens, in millions, that one caller may use in 24 hours before the alert fires. The busiest normal caller of the 30 days to 1 December 2026 reached 281 million.')
@minValue(1)
param weightedTokenThresholdMillions int = 350

@description('Skip the validation of the alert query when the rule is created (a new workspace has no AppMetrics table until the gateway has sent its first metrics).')
param skipQueryValidation bool = false

@description('Tags to apply to the alert.')
param tags object = {}

resource rule 'Microsoft.Insights/scheduledQueryRules@2023-12-01' = {
  name: 'Token-Usage-Per-Key-${uniqueSuffix}'
  location: location
  tags: tags
  kind: 'LogAlert'
  properties: {
    description: 'One key used more than ${weightedTokenThresholdMillions} million weighted tokens in the last 24 hours (input 1, cache read 0.1, cache write 1.25, output 5). The Key dimension is the subscription id or the Entra object id; the Token usage dashboard shows who it is.'
    enabled: true
    severity: 2
    evaluationFrequency: 'PT1H'
    windowSize: 'P1D'
    skipQueryValidation: skipQueryValidation
    scopes: [
      workspaceResourceId
    ]
    criteria: {
      allOf: [
        {
          query: '''
AppMetrics
| where Name in ("Prompt Tokens", "Prompt Cached Tokens", "Cache Creation Tokens", "Completion Tokens")
| extend Key = tostring(Properties["Subscription ID"]), Api = tostring(Properties["API ID"])
| where isnotempty(Key)
| extend Weight = case(Name == "Prompt Tokens", 1.0, Name == "Prompt Cached Tokens", iff(Api == "anthropic-service-api", 0.1, -0.9), Name == "Cache Creation Tokens", 1.25, 5.0)
| summarize WeightedTokensMillions = sum(Sum * Weight) / 1e6 by Key
'''
          timeAggregation: 'Maximum'
          metricMeasureColumn: 'WeightedTokensMillions'
          operator: 'GreaterThan'
          threshold: weightedTokenThresholdMillions
          dimensions: [
            {
              name: 'Key'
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
    actions: {
      actionGroups: [
        actionGroupId
      ]
    }
    autoMitigate: true
  }
}
