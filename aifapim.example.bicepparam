using 'aifapim.bicep'

// =============================================================================
// AIF APIM example parameter file.
//
// Copy this file to e.g. aifapim-prod.bicepparam or aifapim-dev.bicepparam,
// replace the placeholder values below with your environment-specific
// settings, then deploy with:
//
//     az deployment group create \
//       --resource-group <your-rg> \
//       --template-file aifapim.bicep \
//       --parameters <your-env>.bicepparam
//
// Real (non-example) *.bicepparam files are gitignored; see .gitignore.
// =============================================================================

// ---- APIM SKU ----
// One of: 'Developer', 'BasicV2', 'StandardV2', 'Premium'.
// 'Developer' is the classic tier used for non-production; v2 tiers and
// 'Premium' support different feature sets (see README "Platform behaviors").
param apiManagementSku = 'Developer'

// ---- Networking ----
// APIM subnet CIDR. Must lie inside regions[0].vnetAddressPrefix below
// (the APIM subnet is added to regions[0]'s VNet).
param apiManagementSubnetIPPrefix = '10.10.2.0/24'

// ---- Publisher metadata (shown in APIM portal + emails) ----
param apiManagementPublisherName  = '<Your Organization>'
param apiManagementPublisherEmail = 'apim-admin@example.com'

// ---- Alert action group recipient ----
param alertEmailName    = '<Your Org> AIF APIM Alerts'
param alertEmailAddress = 'alerts@example.com'

// ---- Custom domain (TLS via Key Vault) ----
// Leave apimGatewayHostName empty to skip custom-domain wiring entirely.
param apimGatewayHostName       = 'api.example.com'
param gatewayKeyVaultSecretName = '<kv-secret-name-for-gateway-cert>'

// ---- Key Vault holding the TLS certificate secrets ----
// The Key Vault must be RBAC-enabled and contain the gateway cert stored as
// a *secret* (not a certificate). The deployment grants the APIM user-
// assigned managed identity 'Key Vault Secrets User' on this vault before
// APIM is created (solves the chicken-and-egg problem at deploy time).
param keyVaultName          = '<your-kv-name>'
param keyVaultResourceGroup = '<your-kv-resource-group>'

// ---- Anthropic provider attestation ----
// Required by Anthropic for Anthropic-format model deployments on Azure AI
// Foundry. These values are sent to Anthropic with the deployment metadata.
param anthropicIndustry         = 'Technology'
param anthropicCountryCode      = 'US'   // ISO 3166-1 alpha-2
param anthropicOrganizationName = '<Your Organization>'

// ---- Default model capacities (TPM) ----
// Overridable per-entry in modelDeployments via the optional `capacity` key.
param openaiCapacity    = 100
param anthropicCapacity = 100

// ---- Per-request backend timeout (seconds) ----
// Capped at 240 on classic-tier APIM.
param backendTimeoutSeconds = 240

// ---- Image requests per caller (per minute) ----
// One counter per caller (subscription, or token object id for a keyless
// caller) shared by every image route. Images carry no tokens, so the token
// limit does not cover them. Default 10.
param imageRequestsPerMinute = 10

// ---- Audio transcription requests per caller (per minute) ----
// One counter per caller, shared by the audio routes. Default 10.
param audioRequestsPerMinute = 10

// ---- Token quotas per caller (millions of tokens) ----
// Prompt plus completion tokens per key (or Entra object id), shared by every LLM
// API, counted per gateway. Over the quota the gateway answers 403. The day resets
// at 00:00 UTC, the month on the 1st. A caller is in the first tier that matches: the
// named values aifapim-tier-blocked-manual (refused), aifapim-tier-restricted,
// aifapim-tier-heavy and aifapim-tier-premium (lower-case ids separated by commas,
// made once by quota-tier.py init in aifapim-config), then beamline (keys named
// svc-beamline-), service (other svc- keys) and default (everyone else). These are
// the defaults of the template.
param tokenQuotaTiers = {
  restricted: { dayMillions: 10, monthMillions: 100 }
  heavy: { dayMillions: 250, monthMillions: 3000 }
  premium: { dayMillions: 100, monthMillions: 1000 }
  beamline: { dayMillions: 100, monthMillions: 1000 }
  service: { dayMillions: 50, monthMillions: 500 }
  default: { dayMillions: 250, monthMillions: 3000 }
}

// ---- APIM product ----
// All three APIs (azure-openai-service-api, azure-openai-v1-messages-api,
// anthropic-service-api) are grouped under this product. The same value is
// also used as the App Insights custom-metric namespace by the
// <llm-emit-token-metric> and <emit-metric> policies, so queries against
// AppMetrics filter by this namespace. Must be a valid APIM resource name
// (lowercase alphanumerics + hyphens).
param apimProductName        = 'aifapim'
param apimProductDisplayName = 'AIFAPIM'
param apimProductDescription = 'AI Foundry APIM product. Groups the Azure OpenAI, Azure OpenAI v1 Messages, and Anthropic APIs.'

// ---- Inbound IP allow-list ----
// Applied to all three APIM APIs. Entries are either a single IPv4 address
// or a CIDR range. CIDR entries are expanded via parseCidr().firstUsable/
// lastUsable, so the network and broadcast addresses are excluded.
// An empty list is rejected at deploy time (@minLength(1)).
//
// The values below are RFC 5737 documentation IPs — they cannot route real
// traffic. Replace with your actual client IPs/ranges before deploying.
param allowedClientIps = [
  '192.0.2.10'         // example single IPv4 (TEST-NET-1)
  '198.51.100.0/24'    // example /24 (TEST-NET-2)
  '203.0.113.0/24'     // example /24 (TEST-NET-3)
]

// ---- Model catalog ----
// JSON array served by GET /catalog/chat (id/name/provider/context/output per
// chat-LLM model), baked into the catalog policy at deploy time. Replace the
// example with a catalog that matches modelDeployments below; context and
// output windows must come from the vendor model cards.
param catalogJson = loadTextContent('./model-catalog.example.json')

// ---- claude-auto (optional) ----
// A model name of the Anthropic API. The gateway has the classifier model rate the
// request (simple, medium or complex) and rewrites the model to the matching one;
// the complex model is also used when the classifier fails or is slow. All four
// must be deployments in the primary region (regions[1]) below. Leave it empty to
// turn it off. Add the entries below to modelDeployments before you set it.
// param claudeAuto = {
//   classifierModel: 'claude-haiku-5-5'
//   simpleModel: 'claude-haiku-5-5'
//   mediumModel: 'claude-sonnet-5-5'
//   complexModel: 'claude-opus-5-5'
// }

// ---- Service products (optional) ----
// Extra products for service (machine) keys, each with the three inference APIs
// and the catalog API. allowedClientIps restricts a product to those callers
// (a CIDR covers its whole range, network to broadcast), on top of the global
// allowedClientIps. Leave the list empty to have none.
// entraAuth makes a product need a Microsoft Entra ID app-only access token as
// well as the subscription key: tenantId is your tenant, audience is the client ID
// of the Entra app that represents this gateway, and role is an app role of that app
// that can be assigned to applications. The token must be signed by the tenant,
// issued for the audience, hold the role and have been obtained with a certificate.
// Do not commit real IDs to a public repository: keep them in the environment's own
// parameter file.
param serviceProducts = [
  {
    name: 'services-external'
    displayName: 'Services (external)'
    description: 'Keys for services, from anywhere the gateway allow-list accepts.'
  }
  {
    name: 'services-internal'
    displayName: 'Services (internal)'
    description: 'Keys for services on site only.'
    allowedClientIps: [
      '192.0.2.0/28'  // example (TEST-NET-1)
    ]
  }
  {
    name: 'services-token'
    displayName: 'Services (key and Entra token)'
    description: 'Keys for services on site that also present a Microsoft Entra ID access token.'
    allowedClientIps: [
      '192.0.2.0/28'  // example (TEST-NET-1)
    ]
    entraAuth: {
      tenantId: '00000000-0000-0000-0000-000000000000'    // example, replace
      audience: '00000000-0000-0000-0000-000000000000'    // example, replace: client ID of the gateway API app
      role: 'Inference.Invoke'                            // example, replace: an app role of that app
    }
  }
  // The OPEN product: no subscription key, the Entra ID access token alone decides.
  // People only: a delegated token that holds `scope` and the `userRole` app role.
  // An app-only (service) token is refused with 403: a service must send its key AND
  // its token, through a key-and-token product such as services-token above. An API can be in only one
  // open product, so there is at most one entry with open: true. With an incomplete
  // entraAuth (tenantId, audience, scope and userRole are all needed) the product
  // refuses every request instead of being open to anyone.
  // clientApplicationIds (optional) limits which client apps may ask for a person's
  // token. Keep the real IDs in the environment's own parameter file.
  // The template writes the product, then its policy, then its API links, so a new
  // open product never holds an API without the token check. Add it under a new
  // name: never set open: true on an existing keyed product, whose APIs are linked
  // already and would be keyless under its old policy until the new one is written.
  {
    name: 'open'
    displayName: 'Open (Entra token)'
    description: 'No key: people call with a Microsoft Entra ID access token.'
    open: true
    entraAuth: {
      tenantId: '00000000-0000-0000-0000-000000000000'    // example, replace
      audience: '00000000-0000-0000-0000-000000000000'    // example, replace: client ID of the gateway API app
      scope: 'access_as_user'                             // example, replace: a delegated scope for people
      userRole: 'Inference.User'                          // example, replace: an app role a person must hold
      // clientApplicationIds: [
      //   '00000000-0000-0000-0000-000000000000'
      // ]
    }
  }
]

// Switch for the open product above. false keeps the product but gives it a policy
// that refuses every request (401 OpenProductDisabled), so nothing gets in without a
// key; use it to keep an environment keyed-only while its parameter file still lists
// the open product. Default true.
param openProductEnabled = true

// ---- Usage record (optional) ----
// When true, every request to the five inference APIs writes one Application
// Insights trace (AppTraces) naming the caller: the subscription id of a key, or
// the object id of a token caller of the open product. Join it to
// ApiManagementGatewayLlmLog on CorrelationId for tokens per caller. Turn it on
// when you use an open product, which has no subscription to name the caller.
param usageTrace = false

// ---- Request body log (optional) ----
// Off by default. When true, the gateway writes the raw body of every POST to
// a write-once blob and a function loads a searchable copy into a separate
// Log Analytics workspace. See README "Request body log". The subnet must lie
// inside regions[0].vnetAddressPrefix, be at least a /27 and not overlap the
// apim or openai subnets.
param requestBodyLogging = false
// param requestLogSubnetIPPrefix = '10.10.4.0/27'

// ---- Regions ----
// Two-region multi-region deployment. regions[1] is the *primary* backend;
// regions[0] is the failover. vnetAddressPrefix and openAiSubnetPrefix must
// not overlap between regions (the two VNets are peered).
param regions = [
  {
    name: 'eastus'
    label: 'eus'
    vnetAddressPrefix:  '10.10.0.0/16'
    openAiSubnetPrefix: '10.10.0.0/24'
  }
  {
    name: 'eastus2'
    label: 'eus2'
    vnetAddressPrefix:  '10.11.0.0/16'
    openAiSubnetPrefix: '10.11.0.0/24'
  }
]

// ---- Model deployments (per region) ----
// Outer array index aligns with `regions[*]` (so modelDeployments[0]
// targets regions[0], modelDeployments[1] targets regions[1]).
//
// Each entry's keys:
//   name      - APIM-facing deployment name (what clients pass as `model`)
//   model     - Azure AI Foundry model id
//   version   - model version
//   skuName   - 'DataZoneStandard' (OpenAI/Foundry) | 'GlobalStandard' (most others)
//   capacity  - (optional) per-deployment TPM, overrides openai/anthropicCapacity.
//               REQUIRED for formats other than OpenAI and Anthropic.
//   format    - (optional) 'Anthropic' | 'Meta' | 'Black Forest Labs' — required for non-OpenAI families
//   versionUpgradeOption - (optional) default 'OnceNewDefaultVersionAvailable'
//
// Image models (format 'Black Forest Labs', for example FLUX.2-pro) are quota
// limited in requests per minute, not tokens. Their DataZoneStandard quota is
// one pool per subscription shared by every region and account in it, so the
// capacities of all deployments of a model must add up to that pool or less.
// The routes differ by model family (see README "Image models"):
//   FLUX-1.1-pro        create: POST /openai/v1/images/generations?api-version=preview; no edit
//   FLUX.1-Kontext-pro  create: as above; edit: POST /deployments/{name}/images/edits
//                       with api-version=2025-04-01-preview (multipart)
//   FLUX.2-pro          create and edit: POST /providers/blackforestlabs/v1/flux-2-pro
//                       (JSON; an edit adds input_image as base64)
// No FLUX model edits through /openai/v1/images/edits.
//
// Anthropic models are only offered by Foundry in select regions (currently
// eastus2); leave them out of regions[0] if that region cannot host them.
param modelDeployments = [
  // ---- regions[0] (failover) ----
  [
    {
      name:    'gpt-4.1-mini'
      model:   'gpt-4.1-mini'
      version: '2025-04-14'
      skuName: 'DataZoneStandard'
    }
    // Model router: picks one of the listed models for each request (GPT models only
    // here; Claude is routed by claude-auto). DataZoneStandard keeps processing in the
    // US data zone. `routing` is optional: leave it out for Microsoft's full list.
    // The context window of the router is that of its smallest model.
    {
      name:    'model-router'
      model:   'model-router'
      version: '2025-11-18'
      skuName: 'DataZoneStandard'
      capacity: 100
      versionUpgradeOption: 'NoAutoUpgrade'
      routing: {
        mode: 'balanced'
        models: [
          { format: 'OpenAI', name: 'gpt-4.1', version: '2025-04-14' }
          { format: 'OpenAI', name: 'gpt-4.1-mini', version: '2025-04-14' }
        ]
      }
    }
    {
      name:    'FLUX.2-pro'
      model:   'FLUX.2-pro'
      version: '1'
      skuName: 'DataZoneStandard'
      capacity: 10
      format:  'Black Forest Labs'
      versionUpgradeOption: 'NoAutoUpgrade'
    }
    {
      name:    'Llama-3.3-70B-Instruct'
      model:   'Llama-3.3-70B-Instruct'
      version: '1'
      skuName: 'GlobalStandard'
      capacity: 1
      format:  'Meta'
    }
  ]
  // ---- regions[1] (primary) ----
  [
    {
      name:    'gpt-4.1-mini'
      model:   'gpt-4.1-mini'
      version: '2025-04-14'
      skuName: 'DataZoneStandard'
    }
    // Model router: picks one of the listed models for each request (GPT models only
    // here; Claude is routed by claude-auto). DataZoneStandard keeps processing in the
    // US data zone. `routing` is optional: leave it out for Microsoft's full list.
    // The context window of the router is that of its smallest model.
    {
      name:    'model-router'
      model:   'model-router'
      version: '2025-11-18'
      skuName: 'DataZoneStandard'
      capacity: 100
      versionUpgradeOption: 'NoAutoUpgrade'
      routing: {
        mode: 'balanced'
        models: [
          { format: 'OpenAI', name: 'gpt-4.1', version: '2025-04-14' }
          { format: 'OpenAI', name: 'gpt-4.1-mini', version: '2025-04-14' }
        ]
      }
    }
    {
      name:    'FLUX.2-pro'
      model:   'FLUX.2-pro'
      version: '1'
      skuName: 'DataZoneStandard'
      capacity: 10
      format:  'Black Forest Labs'
      versionUpgradeOption: 'NoAutoUpgrade'
    }
    {
      name:    'claude-sonnet-4-5'
      model:   'claude-sonnet-4-5'
      version: '20250929'
      skuName: 'GlobalStandard'
      format:  'Anthropic'
    }
    {
      name:    'Llama-3.3-70B-Instruct'
      model:   'Llama-3.3-70B-Instruct'
      version: '1'
      skuName: 'GlobalStandard'
      capacity: 1
      format:  'Meta'
    }
  ]
]
