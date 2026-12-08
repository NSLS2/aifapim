// The managed models API (aifapimv2.bicep): POST /managed/v1/{name}/{route}, for the models of
// aifapim-managed.bicep. It is a separate module from api.bicep, which Classic shares: Classic
// has no managed models. Written after api.bicep, because the products it joins must exist.

param apimName string

param apiName string

param apiPath string

param apiDisplayName string

@description('Inline OpenAPI (JSON) spec of the API.')
param openApiSpec string

@description('Inline policy XML of the API.')
param policyXml string

param aiLoggerId string

@description('Request headers copied into Application Insights, as in api.bicep.')
param loggedRequestHeaders array

@description('Products that get the API: the user product and the service products.')
param productNames array

resource parentAPIM 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimName
}

resource api 'Microsoft.ApiManagement/service/apis@2024-05-01' = {
  parent: parentAPIM
  name: apiName
  properties: {
    displayName: apiDisplayName
    description: 'Models on managed compute (Hugging Face and others): POST /managed/v1/{name}/{route}. GET /catalog/managed lists them.'
    path: apiPath
    protocols: [
      'https'
    ]
    subscriptionRequired: true
    subscriptionKeyParameterNames: {
      header: 'x-api-key'
      query: 'subscription-key'
    }
    format: 'openapi+json'
    value: openApiSpec
  }
}

resource apiPolicy 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = {
  parent: api
  name: 'policy'
  properties: {
    format: 'xml'
    value: policyXml
  }
}

resource diagnostic 'Microsoft.ApiManagement/service/apis/diagnostics@2024-06-01-preview' = {
  parent: api
  dependsOn: [apiPolicy]
  name: 'applicationinsights'
  properties: {
    alwaysLog: 'allErrors'
    httpCorrelationProtocol: 'Legacy'
    verbosity: 'information'
    logClientIp: true
    loggerId: aiLoggerId
    metrics: true
    sampling: {
      samplingType: 'fixed'
      percentage: 100
    }
    frontend: {
      request: {
        headers: loggedRequestHeaders
        body: { bytes: 0 }
      }
      response: {
        headers: []
        body: { bytes: 0 }
      }
    }
  }
}

resource products 'Microsoft.ApiManagement/service/products@2024-05-01' existing = [for p in productNames: {
  parent: parentAPIM
  name: p
}]

// After the policy, so an open product never holds the API without it.
@batchSize(1)
resource productApis 'Microsoft.ApiManagement/service/products/apis@2024-05-01' = [for (p, i) in productNames: {
  parent: products[i]
  name: api.name
  dependsOn: [diagnostic]
}]
