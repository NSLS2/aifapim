# AIF APIM — Azure AI Foundry with API Management

Infrastructure-as-Code (Bicep) for deploying Azure AI Foundry (AIServices)
instances behind an Azure API Management gateway. Originally developed for
the National Synchrotron Light Source II (NSLS-II) at Brookhaven National
Laboratory; forks welcome.

This repository was originally derived from Microsoft's
[AzureOpenAI-with-APIM](https://github.com/microsoft/AzureOpenAI-with-APIM)
sample and has since been substantially restructured and extended
(multi-region failover, Anthropic API surface, private networking, custom
TLS, token-usage analytics, IP allow-listing). See [`LICENSE`](LICENSE) for
the MIT terms inherited from that project, with an added BNL copyright
notice.

## Usage

You can call models deployed behind APIM using standard OpenAI and
Anthropic Python SDKs.

### Prerequisites

- Python 3.8+
- `pip install "openai>=1.66.0" anthropic rich` — `openai>=1.66.0` is
  required for the v1 Responses API example; earlier versions suffice for
  Chat Completions only
- Set your APIM subscription key: `export AIFAPIM_API_KEY=...`
- The gateway supports HTTP/2; clients using `httpx` need
  `pip install httpx[h2]` and `http2=True` to negotiate it.

### Example: Query OpenAI-compatible model (GPT, Llama, etc.)

```python
from openai import AzureOpenAI
import os

endpoint = f"https://{os.environ['AIFAPIM_HOST']}"
deployment_name = "gpt-4.1-mini"  # or any deployed model name
api_version = "2024-10-21"
api_key = os.environ["AIFAPIM_API_KEY"]

client = AzureOpenAI(
    base_url=f"{endpoint}/deployments/{deployment_name}",
    api_key="placeholder",
    default_headers={"x-api-key": api_key},
    api_version=api_version,
)

response = client.chat.completions.create(
    model=deployment_name,
    messages=[
        {"role": "system", "content": "You are an AI assistant."},
        {"role": "user", "content": "What is the National Synchrotron Light Source II?"},
    ],
)
print(response.choices[0].message.content)
```

### Example: Query Anthropic-compatible model (Claude)

> **Path note:** The official Anthropic SDK appends `/v1/messages` to
> `base_url` internally, so set `base_url=https://{AIFAPIM_HOST}/anthropic`.
> Raw HTTP clients and OpenCode (which do not append `/v1`) should use
> `https://{AIFAPIM_HOST}/anthropic/v1` instead.
>
> **Key note:** Send the key in the `x-api-key` header as shown; do not pass
> it as `api_key=`. From `anthropic` 2.0 `api_key=` is sent as
> `Authorization: Bearer`, which the gateway does not read, so the call fails
> with `401 Access denied due to missing subscription key`. Older SDKs send
> `api_key=` as `x-api-key`, and combined with `default_headers` they join
> both into `KEY, KEY`; `auth_token` works on all versions. With `auth_token`
> set, `ANTHROPIC_API_KEY` is ignored, and `ANTHROPIC_AUTH_TOKEN` is replaced
> by the placeholder.

```python
from anthropic import Anthropic
import os

endpoint = f"https://{os.environ['AIFAPIM_HOST']}"
deployment_name = "claude-sonnet-5-5"  # or any deployed Claude model
api_key = os.environ["AIFAPIM_API_KEY"]

client = Anthropic(
    base_url=f"{endpoint}/anthropic",
    auth_token="placeholder",  # required by the SDK, ignored by the gateway
    default_headers={"x-api-key": api_key},
)

response = client.messages.create(
    model=deployment_name,
    max_tokens=800,
    system="You are an AI assistant.",
    messages=[{"role": "user", "content": "What is the National Synchrotron Light Source II?"}],
)
print(response)
```

### Example: Query model via OpenAI v1 Responses API

The `azure-openai-v1-messages-api` exposes the OpenAI Responses API
(`POST /openai/v1/responses`). This uses a different schema to Chat
Completions — input is an array of messages and output is returned in
`response.output`. Requires `openai>=1.66.0`.

```python
from openai import OpenAI
import os

endpoint = f"https://{os.environ['AIFAPIM_HOST']}"
deployment_name = "gpt-4.1-mini"  # or any deployed model name
api_key = os.environ["AIFAPIM_API_KEY"]

client = OpenAI(
    base_url=f"{endpoint}/openai",
    api_key="placeholder",
    default_headers={"x-api-key": api_key},
)

response = client.responses.create(
    model=deployment_name,
    input=[
        {"role": "system", "content": "You are an AI assistant."},
        {"role": "user", "content": "What is the National Synchrotron Light Source II?"},
    ],
)
print(response.output[0].content[0].text)
```

### Example: Create or edit an image (FLUX)

The Black Forest Labs FLUX models are deployed as `DataZoneStandard`, so
prompts and images are processed within the US data zone. Images come back
base64-encoded in `data[].b64_json`, as PNG or JPEG (`FLUX-1.1-pro` returns
JPEG), so check the first bytes rather than assuming a format. What works
through the gateway, tested on prod:

| Model | Create | Edit |
| --- | --- | --- |
| `FLUX-1.1-pro` | yes | no |
| `FLUX.1-Kontext-pro` | yes | yes |
| `FLUX.2-pro` | yes, provider route | yes, provider route |

- **Create:** `POST /openai/v1/images/generations?api-version=preview` with a
  JSON body (`model`, `prompt`, `size`, `n`). `FLUX-1.1-pro` accepts a width
  and height of up to 1440.
- **Edit:** `POST /deployments/FLUX.1-Kontext-pro/images/edits` with
  `api-version=2025-04-01-preview` (no other version works) and a multipart
  form of `image` and `prompt`. Do not send `n`: it is rejected. The v1 route
  `/openai/v1/images/edits` fails with "Model not supported with Responses
  API", so the OpenAI SDK's `images.edit` does not work against it.
- **`FLUX.2-pro`** is served by Azure only on Black Forest Labs' provider
  route, so the gateway has a separate API for it:
  `POST /providers/blackforestlabs/v1/flux-2-pro` (the path Azure uses, on the
  gateway host). Send JSON with `model` (`FLUX.2-pro`), `prompt`, `width`,
  `height` and `output_format`; for editing add `input_image` (and
  `input_image_2` and so on, up to eight) as base64, not URLs. The response is
  synchronous, with the image in `data[0].b64_json`. `api-version` defaults to
  `preview`. A width and height up to 4 MP are accepted by the model; see
  [Black Forest Labs](https://docs.bfl.ai/flux_2/flux2_text_to_image) for the
  other parameters.

```python
import base64
import os

import requests
from openai import OpenAI

endpoint = f"https://{os.environ['AIFAPIM_HOST']}"
headers = {"x-api-key": os.environ["AIFAPIM_API_KEY"]}

client = OpenAI(
    base_url=f"{endpoint}/openai/v1/",
    api_key="placeholder",
    default_headers=headers,
    default_query={"api-version": "preview"},
)

result = client.images.generate(
    model="FLUX.1-Kontext-pro",
    prompt="A calm abstract illustration of teal light beams, no text",
    size="1024x1024",
)
image = base64.b64decode(result.data[0].b64_json)

response = requests.post(
    f"{endpoint}/deployments/FLUX.1-Kontext-pro/images/edits",
    params={"api-version": "2025-04-01-preview"},
    headers=headers,
    files={"image": ("in.png", image, "image/png")},
    data={"prompt": "Change the beams to amber, keep everything else the same"},
    timeout=180,
)
response.raise_for_status()
edited = base64.b64decode(response.json()["data"][0]["b64_json"])

response = requests.post(
    f"{endpoint}/providers/blackforestlabs/v1/flux-2-pro",
    headers=headers,
    json={
        "model": "FLUX.2-pro",
        "prompt": "A calm abstract illustration of teal light beams, no text",
        "width": 1024,
        "height": 1024,
        "output_format": "png",
    },
    timeout=180,
)
response.raise_for_status()
flux2 = base64.b64decode(response.json()["data"][0]["b64_json"])
```

Image models are billed and limited per image, not per token: the token
limit and token metric policies are skipped for `/images/` requests, and the
policies emit an `Image Count` metric instead (same namespace and dimensions
as the token metrics). They are not listed in `GET /catalog/chat`, which holds
chat models only (`GET /catalog` returns the same list but is deprecated).
`GET /catalog/images` lists them, and
`GET /catalog/embeddings` lists the embedding models, and
`GET /catalog/transcriptions` lists the speech-to-text models. Each image entry
gives the gateway route to use, because the routes differ between model
families.

### Example: MAI and GPT image models

`MAI-Image-2.6` and `MAI-Image-2.6-Flash` use Microsoft's MAI routes, on the
gateway at the path Azure uses: `POST /mai/v1/images/generations` (JSON with
`model`, `prompt`, `width`, `height`) and `POST /mai/v1/images/edits` (multipart
with `model`, `prompt` and up to five `image` files). Both return one PNG in
`data[0].b64_json`. Width and height are at least 768, with a total of at most
2,359,296 pixels. `web_grounding: true` is refused with HTTP 400, because it
sends the prompt to Bing. These are `GlobalStandard` deployments, so prompts
may be processed outside the US.

`gpt-image-2.5-flare` (fast) and `gpt-image-2.5-sunburst` (best for precise
edits) use the OpenAI v1 routes, `/openai/v1/images/generations` and
`/openai/v1/images/edits` with `api-version=preview`, like the FLUX models, and
are also `GlobalStandard`. The `gpt-image` models are billed by token, so the
quality setting affects the cost.

```python
import base64
import os

import requests

endpoint = f"https://{os.environ['AIFAPIM_HOST']}"
headers = {"x-api-key": os.environ["AIFAPIM_API_KEY"]}

response = requests.post(
    f"{endpoint}/mai/v1/images/generations",
    headers=headers,
    json={
        "model": "MAI-Image-2.6",
        "prompt": "A calm abstract illustration of teal light beams, no text",
        "width": 1024,
        "height": 1024,
    },
    timeout=180,
)
response.raise_for_status()
png = base64.b64decode(response.json()["data"][0]["b64_json"])
```

### Example: Transcribe audio

`gpt-transcribe` and `gpt-4o-transcribe` turn an audio file into text. Send the
file as multipart form data to
`POST /deployments/{name}/audio/transcriptions?api-version=2025-04-01-preview`
(the deployment name is in the path). A file may be at most 25 MB (Microsoft's
quotas page says 20 MB, so keep to that); cut a long recording into pieces
first. The v1 route `/openai/v1/audio/transcriptions` does not work for these
models. `gpt-transcribe` offers only `GlobalStandard`, so audio may be
processed outside the US; `gpt-4o-transcribe` is `DataZoneStandard`. Neither
model returns timestamps or speaker labels.

```python
import os
import requests

host = os.environ["AIFAPIM_HOST"]
headers = {"x-api-key": os.environ["AIFAPIM_API_KEY"]}

with open("talk-part1.mp3", "rb") as f:
    response = requests.post(
        f"https://{host}/deployments/gpt-4o-transcribe/audio/transcriptions",
        params={"api-version": "2025-04-01-preview"},
        headers=headers,
        data={"language": "en"},
        files={"file": ("talk-part1.mp3", f, "audio/mpeg")},
        timeout=300,
    )
response.raise_for_status()
print(response.json()["text"])
```

Audio is limited per caller (`audioRequestsPerMinute`, default 10), the token
limit and token metric policies are skipped for `/audio/` requests, and the
policy emits an `Audio Count` metric instead. The request body log never
stores the audio (see "Request body log").

### Example: OpenCode configuration

The `examples/opencode.json` file contains a ready-to-use
[OpenCode](https://opencode.ai) configuration that connects to both the
Azure OpenAI and Anthropic APIs through this APIM gateway. Copy it to your
OpenCode config location:

```bash
# Per-project (in your project root):
cp examples/opencode.json opencode.json

# Global (user-wide):
cp examples/opencode.json ~/.config/opencode/opencode.json
```

Set the required environment variables before starting OpenCode:

```bash
export AIFAPIM_HOST=<gateway-hostname>
export AIFAPIM_API_KEY=<your-subscription-key>
opencode
```

The config registers two providers; the `models` arrays below reflect
`examples/opencode.json` as shipped (the model list from the original
deployment, kept as a realistic example). **Edit the `models` arrays to match
the deployments you provisioned in your `aifapim-<env>.bicepparam`** — only
deployment names that actually exist behind the gateway will resolve.

| Provider key        | npm package         | Models (as shipped in `examples/opencode.json`) |
|---------------------|---------------------|-------------------------------------------------|
| `aifapim-openapi`   | `@ai-sdk/openai`    | GPT-4.1, GPT-4.1 Mini                           |
| `aifapim-anthropic` | `@ai-sdk/anthropic` | Claude Sonnet 4.5, Claude Haiku 4.5             |

Both providers authenticate using `{env:AIFAPIM_API_KEY}` passed as the
`x-api-key` header — no provider API key is required. The gateway hostname is
read from `{env:AIFAPIM_HOST}`, making it easy to switch between dev and prod
by changing a single environment variable.

For the full OpenCode configuration reference, see the
[OpenCode config docs](https://opencode.ai/docs/config/).

See `examples/test-apim.py` for a full script with Markdown rendering and
more advanced usage.

## Architecture

![Architecture Diagram](diagrams/arch.svg)

- **Multi-region**: Two AI Foundry accounts with private endpoints in
  separate VNets, peered together.
- **Private networking**: AI Foundry endpoints are disabled for public
  access; APIM reaches them via private endpoints and shared private DNS
  zones.
- **Managed Identity auth**: APIM authenticates to AI Foundry using its
  system-assigned managed identity (Azure AI User / Cognitive Services
  OpenAI User roles).
- **Custom domains**: APIM gateway uses TLS certificates from Azure Key
  Vault (RBAC-based).
- **Retry & failover**: Automatic retry and failover from primary to
  secondary region.

## Deployment Prerequisites

- Azure CLI (`az`) with Bicep support
- A subscription with permissions to create Cognitive Services, APIM,
  VNets, and role assignments
- For custom domains: a Key Vault (RBAC-enabled) with PFX certificates
  stored as secrets

## Deployment

### Setting up a parameter file

`aifapim.example.bicepparam` is the canonical, in-repo parameter template.
Real `*.bicepparam` files are gitignored and must be created locally per
environment:

```bash
cp aifapim.example.bicepparam aifapim-prod.bicepparam
$EDITOR aifapim-prod.bicepparam   # fill in your values
```

The example file is fully commented; each parameter explains its purpose,
valid values, and any gotchas. Pay particular attention to `allowedClientIps`
(the inbound IP allow-list — RFC 5737 documentation IPs in the example will
not allow real traffic), the `regions` / `modelDeployments` arrays, and
`catalogJson` (the example loads `model-catalog.example.json`; point it at a
catalog that matches your deployments).

### Deploy everything (AI Foundry + APIM)

```bash
az deployment group create \
  --resource-group <your-rg> \
  --template-file aifapim.bicep \
  --parameters aifapim-prod.bicepparam
```

> **Note:** Do **not** prefix `.bicepparam` files with `@` on the
> `--parameters` flag. That syntax is for raw JSON parameter files only and
> causes the CLI to fail with `unrecognized template parameter 'using
> 'aifapim.bicep'...'`. For `.bicepparam`, pass the path directly.

## Parameters

All parameters are documented inline in
[`aifapim.example.bicepparam`](aifapim.example.bicepparam). Copy that file to
`aifapim-<env>.bicepparam` and customize. The canonical source of truth for
parameter types, defaults, validators, and descriptions is the `@description`
blocks in [`aifapim.bicep`](aifapim.bicep).

Pay particular attention to:

- `allowedClientIps` — required (`@minLength(1)`); the inbound IP allow-list
  applied to all the inference APIs. The example file ships RFC 5737
  documentation IPs that cannot route real traffic; replace them.
- `regions` and `modelDeployments` — nested arrays; outer indices of
  `modelDeployments` must align with `regions[*]`.
- `apimProductName` — the APIM product the five inference APIs (and the
  catalog API) are grouped under, and the App Insights custom-metric namespace.
- `serviceProducts` — optional extra products for service keys, each
  `{ name, displayName, description, allowedClientIps?, entraAuth? }` with the
  same four APIs. `allowedClientIps` locks a product to those callers (a CIDR
  covers its whole range) on top of the global list. `entraAuth`
  (`{ tenantId, audience, role }`) makes the product need a Microsoft Entra ID
  app-only token as well as the key (see "Authentication model"). `open: true`
  makes it the open product: no key, a Microsoft Entra ID token alone, from a
  person, or from a service when `entraAuth` also has `role` and
  `appAllowedClientIps` (see "Open product: Entra token, no key"). See
  `AGENTS.md` "Products".
- `usageTrace` — optional; writes one Application Insights trace per request to
  the five inference APIs that names the caller. Needed for the open product.

## Repository Structure

```text
aifapim.bicep                   # Main deployment orchestrator
aifapim.example.bicepparam      # Parameter file template — copy and customize per environment
model-catalog.example.json      # Example GET /catalog/chat body, loaded by the example parameter file
llm-token-usage-workbook.bicep  # Azure Monitor workbook for LLM token usage analytics
modules/
  aif.bicep                     # AI Foundry (AIServices) account + private endpoint
  aif-deployments.bicep         # Model deployments on AI Foundry
  api-management-private.bicep  # APIM instance with custom domains & CA certs
  api.bicep                     # API definitions, backends, product, diagnostics
  app-insights.bicep            # Application Insights
  cognitive-services-role.bicep # Cognitive Services / AI User RBAC for APIM system identity
  event-hub.bicep               # Event Hub namespace: private endpoint; public access only for an IP list; optional consumer group
  security-events.bicep         # v2: Event Hub logger and the service-level policy that writes one event per request
  keyvault-role.bicep           # Key Vault RBAC for the APIM system-assigned identity
  llm-latency-alerts.bicep      # Scheduled-query latency alerts on ApiManagementGatewayLogs
  log-analytics-workspace.bicep # Log Analytics workspace
  network.bicep                 # APIM subnet
  private-dns-zone.bicep        # Private DNS zone (AI Foundry endpoints, Event Hub, request log storage)
  request-log.bicep             # Request body log wrapper (optional)
  request-log-storage.bicep     # WORM storage account for request bodies
  request-log-function.bicep    # Loader function app, private subnet, Event Grid, roles
  request-log-ampls.bicep       # Azure Monitor private link scope and private endpoint
  request-log-workspace.bicep   # Prompts workspace, custom table, DCE and DCR
  role.bicep                    # Generic role-assignment helper
  storage-private-endpoint.bicep # Private endpoint for a storage account
  vnet.bicep                    # Virtual network
apim_policies/
  AOAI_Policy-Managed_Identity_with_Retry_MultiRegion.xml       # AOAI multi-region with failover
  OpenAIv1Messages_Policy-Managed_Identity_with_Retry_MultiRegion.xml  # AOAI v1 Messages multi-region with failover
  Anthropic_Policy-Managed_Identity_with_Retry_MultiRegion.xml  # Anthropic multi-region with failover
  BlackForestLabs_Policy-Managed_Identity_with_Retry_MultiRegion.xml  # FLUX.2-pro provider route with failover
  MAI_Image_Policy-Managed_Identity_with_Retry.xml  # MAI image routes, one backend
  Catalog_Policy.xml                                             # Static return-response; no backend
  Usage_Policy.xml                                               # GET /usage/me: the caller's quota and usage (v2)
api_definitions/
  AzureOpenAI_inference_2024-10-21.yaml  # AOAI data-plane inference spec; vendored from azure-rest-api-specs
  AzureOpenAI_v1_Messages_OpenAPI.json   # AOAI v1 Messages OpenAPI spec imported into APIM
  AzureAnthropic_OpenAPI.json            # Anthropic OpenAPI spec imported into APIM
  BlackForestLabs_OpenAPI.json           # FLUX.2-pro (Black Forest Labs route) OpenAPI spec
  MAI_Image_OpenAPI.json                 # MAI image OpenAPI spec
  Catalog_OpenAPI.json                   # GET /catalog/chat (and deprecated /catalog), /catalog/images, /catalog/embeddings and /catalog/transcriptions static model lists
  Usage_OpenAPI.json                     # GET /usage/me
examples/
  test-apim.py                  # Smoke-test against APIM using a subscription key
  opencode.json                 # Ready-to-use OpenCode configuration
```

## APIM Policies

All policies include:

- **IP filtering**: Inbound traffic is restricted to entries in the
  `allowedClientIps` parameter (see your `*.bicepparam` file; the canonical
  template is `aifapim.example.bicepparam`). Entries are either bare IPv4
  addresses or CIDR ranges; CIDR entries are expanded at deploy time via
  `parseCidr().firstUsable`/`lastUsable` (network and broadcast addresses are
  excluded). Typical contents are your client network range plus any
  provider-side egress IPs you need to allow (for example, the Anthropic
  egress IPs needed for `/anthropic/*` traffic on Foundry).

The five **inference** policies (`AOAI`, `OpenAIv1Messages`, `Anthropic`,
`BlackForestLabs`, `MAI_Image`) additionally include:

- **Managed Identity auth**: APIM authenticates to AI Foundry backends
  using its system-assigned identity
- **Retry & failover**: Retry on `429` and `5xx` responses and on backend
  connection failures (the gateway logs show a reset connection being
  retried). Failover from the primary backend to the secondary backend in
  the other region happens only for models deployed in the secondary region
  (the `__SECONDARY_MODELS__` sentinel, built from `modelDeployments[0]`);
  other models, such as the Claude models that exist only in `eastus2`,
  retry against the primary. Model listing and retrieval requests never fail
  over: they carry no model name, and each region lists only its own
  models. A `404` means the deployment does not exist and is returned to the
  client unchanged.
- **Token metrics**: Each LLM API policy emits per-request token metrics to
  Application Insights via `<llm-emit-token-metric>` (or the AOAI-specific
  `<azure-openai-emit-token-metric>` variant) with dimensions for API ID,
  Subscription ID, User ID, Product ID, and Model. The metric namespace is
  the configured `apimProductName`, substituted into the policy XML at deploy
  time via the `__METRIC_NAMESPACE__` sentinel. See **Token Usage Analytics**
  below. Requests whose path contains `/images/` skip the token limit and
  token metric policies (they carry no tokens) and emit an `Image Count`
  metric on success instead.

The **catalog** policy (`Catalog_Policy.xml`) uses `<return-response>` in
`<inbound>` — no backend is contacted, so managed identity auth, retry, and
token metrics do not apply. The catalog JSON body is baked in at deploy time
via the `__CATALOG_JSON__` sentinel (XML-escaped by `aifapim.bicep`; the
sentinel must appear only in `<set-body>`, never in a comment).

**Quota and usage for the caller (v2).** Responses of the three LLM APIs carry
the caller's quota tier and token limits (`x-aifapim-quota-tier`,
`x-aifapim-quota-day-limit`, `x-aifapim-quota-month-limit`).
`GET /usage/me` (`Usage_Policy.xml`) returns the tier,
the limits, the tokens used today and this month (input, cache reads, cache
writes and output, in total and per model) and their approximate cost in USD,
read from the token metrics in Log Analytics with the gateway's managed
identity (which may read the `AppMetrics` table only) and cached for 60
seconds. Cost is at the list prices of the `usagePricesJson` parameter. The
figures are up to about 3 minutes behind; the gateway's own counter enforces
the limits. `quota_used` is the part of `used` that goes against the limit:
the quota counts prompt and completion tokens only, so Claude cache reads and
writes are in `used` but not in `quota_used` (GPT cached tokens are in both).

### Authentication model

Authentication is two-hop and intentionally asymmetric:

- **APIM → AI Foundry**: APIM authenticates to each AI Foundry account using
  its **system-assigned managed identity**, granted `Cognitive Services OpenAI
  User` and `Azure AI User` roles on each account. No keys are stored.
- **Client → APIM**: End-users authenticate with an **APIM subscription key**
  passed via the `x-api-key` header, gated by the `allowedClientIps` IP allow-
  list described above.

**Key and Entra token (optional, per product).** The inference API policies
do not check an Entra ID token, so a plain key works as before. A service
product can ask for one on top of the key: give its entry in `serviceProducts`
an `entraAuth` setting (`{ tenantId, audience, role }`). The gateway then builds
that product's policy from `apim_policies/Product_EntraAuth_Policy.xml`, which
runs `<validate-azure-ad-token>` and requires:

- **both credentials.** The key still comes first: a call with no valid key is
  refused by the API, and a call with a key but no valid token gets HTTP 401.
  The token is sent as `Authorization: Bearer <token>`, the key as `x-api-key`.
- **a token for this gateway**: signed by the tenant, not expired, issued for
  `audience` (for a v2 token, the client ID of the Entra app that represents
  the gateway) and holding the app role `role`.
- **an app-only token obtained with a certificate** (`idtyp` is `app`, `azpacr`
  is `2`), so a person's token or one got with a client secret is refused.

No list of client apps is kept in the gateway: which apps hold the role is set
in Entra ID, so adding a caller is not a gateway deployment. The token is not
tied to the key it is sent with. The key still identifies the caller for the
token limit, the metrics and the request log. On the way to the models APIM
replaces the `Authorization` header with its managed-identity token, so the
caller's token never reaches them.

A client library that sends its API key as `Authorization: Bearer` (the OpenAI
SDK does) must replace that header with the Entra token. The tenant, audience
and role are not secrets, but keep the real values out of this public
repository: set them in the environment's own parameter file, and use the
placeholders in `aifapim.example.bicepparam`.

Without `entraAuth` nothing changes. Entra ID token validation is not applied
to the user product or to the other service products.

### Open product: Entra token, no key

One entry of `serviceProducts` can set `open: true`. Callers of that product
send no subscription key, only `Authorization: Bearer <token>`. The product's
policy, `apim_policies/Product_EntraOpen_Policy.xml`, is then the only access
check. It accepts people, and services when they are configured:

- **A person**: a delegated token for this gateway whose `scp` claim holds
  `entraAuth.scope` and whose `roles` claim holds `entraAuth.userRole` (an app
  role assigned to the person, or to a group they are in, in Entra ID).
  `entraAuth.clientApplicationIds` (optional) limits which client apps may ask
  for a person's token.
- **A service** (an app-only token, `idtyp` `app`), only when `entraAuth` has
  `role` and `appAllowedClientIps`: the caller's address must be in
  `appAllowedClientIps` (checked first, HTTP 403 otherwise), and the token must
  hold `role` in its `roles` claim and have been obtained with a certificate
  (`azpacr` `2`). Which apps hold the role is decided in Entra ID; the gateway
  keeps no list of apps. Without both settings an app-only token is refused with
  HTTP 403 (`KeyRequired`).
- **Stopping one service.** There is no key to switch off. Put the object id of
  its service principal on the blocked tier list (see "Token quotas"), or remove
  its role in Entra ID (a token already issued stays valid for up to about 90
  minutes). If the service also still has a subscription key, delete the key or
  block its name too: a keyed request is named by its subscription.

Things to know:

- **It needs all of `tenantId`, `audience`, `scope` and `userRole`**
  (`role` and `appAllowedClientIps` are only for services). With less, or with
  no `entraAuth`, the product renders a
  policy that answers every request with HTTP 503, never an
  inheritance-only policy, which would leave the product open to anyone.
- **An API can be in only one open product.** The API policies still say a
  subscription is required; per the APIM documentation a request with no key
  (or a key that is not valid) is handled in the open product, and a request
  with a valid key is handled in the key's own product as before.
- **The caller is the token's `oid`** (the object id of the person or service
  principal), which is also how personal subscriptions are named. The API
  policies read the caller from two variables, `usageId` and `usageName`, which
  are the subscription's id and name for a keyed request and the token's `oid`
  and display name for a keyless one. The token limit counter, the
  `Subscription ID` and `Subscription Name` metric dimensions and the request
  body log use them, so a person has one limit and one metric series however
  they authenticate.
- **The caller's token is dropped** (`Authorization` is deleted) once it has
  been validated, so it never reaches the models.
- **Usage per caller** comes from the usage trace (`usageTrace = true`): one
  `AppTraces` row per request with the caller, request id, API, product and
  model. Join it to `ApiManagementGatewayLlmLog` on `CorrelationId` for tokens
  (Anthropic completion tokens are not measured for streamed requests, as for
  keys). A keyless request has no subscription, so the gateway log alone cannot
  name the caller.
  The log holds several rows per request (extra rows with zero tokens), so count
  requests with `dcount(RequestId)`, not `count()`.

  ```kusto
  AppTraces
  | where TimeGenerated > ago(1d) and isnotempty(tostring(Properties.CallerType))
  | extend RequestId = tostring(Properties.RequestId), Caller = tostring(Properties.CallerId)
  | join kind=inner (ApiManagementGatewayLlmLog | where TimeGenerated > ago(1d)) on $left.RequestId == $right.CorrelationId
  | summarize Requests = dcount(RequestId), PromptTokens = sum(PromptTokens), CompletionTokens = sum(CompletionTokens) by Caller, CallerName = tostring(Properties.CallerName), CallerType = tostring(Properties.CallerType)
  ```

- **Who may get a token** is decided in Entra ID: expose the delegated scope on
  the gateway API app and a user app role, pre-authorize the client apps, assign
  the role to the intended groups, and set "Assignment required" on the
  enterprise application so only they receive a token. The gateway checks the
  role as well, so widening access later is a role assignment, not a gateway
  deployment. Nothing here lists users.

## Token quotas

Each key (and each Entra caller without a key) has a token quota per UTC day
and per calendar month, counted in prompt plus completion tokens and shared by
every LLM API. The limits depend on the caller's **tier** (`tokenQuotaTiers`,
in millions of tokens). A caller is in the first tier that matches:

| Tier | Who | Per day / per month (default) |
| --- | --- | --- |
| blocked | ids on the named value `aifapim-tier-blocked-manual` | refused on every route |
| restricted | ids on `aifapim-tier-restricted` | 10 M / 100 M |
| heavy | ids on `aifapim-tier-heavy` | 250 M / 3,000 M |
| premium | ids on `aifapim-tier-premium` | 100 M / 1,000 M |
| agent | services with an app-only token and no key, not on a list | 100 M / 1,000 M |
| beamline | keys named `svc-beamline-*` not on a list | 100 M / 1,000 M |
| service | other `svc-*` keys not on a list | 50 M / 500 M |
| default | everyone else | 50 M / 500 M |

The lists hold lower-case ids (a person's Entra object id, which names their key
and is in their token, a service principal's object id, or a service key's name)
separated by commas, and a dash when empty. They are named values read when a
request runs, so changing one needs no deployment. Bicep does not create them
(a deployment would reset them): `quota-tier.py` in `aifapim-config` does
(`init` first, then `add`, `remove`, `block` and `unblock`).
With `quotaSync` on (`modules/quota-sync.bicep`), a timer function makes the
heavy and premium lists equal to Entra groups every 10 minutes, so `add` and
`remove` on those two lists are overwritten: change the groups instead.

When a quota is used up the gateway answers **403** with a message that names
the tier and its limits and when they reset (00:00 UTC, which is 19:00 EST, and
the 1st of the month); a blocked key gets a 403 that says so. A 429 is the
separate per-minute limit and is worth retrying. Cache reads and cache writes
are not counted.

The counters are per gateway. Image and audio requests carry no tokens and are
not counted, but a blocked key is refused on them too. An alert
(`modules/token-usage-alert.bicep`) mails the gateway's action group when one
key uses more than 350 million weighted tokens in 24 hours, so a runaway job is
seen before it reaches the quota. The reasoning and the usage the tiers are
based on are in `docs/quota-tiers-plan.md` in `aifapim-config`.

## Token Usage Analytics

Token usage for the LLM APIs published through this gateway is captured in
two complementary sinks in the Log Analytics workspace / Application Insights
component connected to the APIM service:

1. **`ApiManagementGatewayLlmLog` table** — populated by APIM's LLM
   diagnostic setting (`apim-genai-gateway-logs`, defined in
   `modules/api-management-private.bicep`). Reliable for AOAI / OpenAI v1
   Messages prompt and completion tokens. **Has gaps for the Anthropic API**
   (see _Platform behaviors_ below).
2. **`AppMetrics` table** — populated by APIM's auto-emitted metrics, by
   the explicit `<llm-emit-token-metric>` / `<azure-openai-emit-token-metric>`
   policies on each API, and by the Anthropic policy's `<outbound>`
   `<emit-metric>` block. **Use this as the primary source for Anthropic token
   accounting.** All custom-policy metrics emitted by this repo land under the
   namespace given by `apimProductName` (the policy XML uses a
   `__METRIC_NAMESPACE__` sentinel substituted at deploy time).

### Source comparison

| Field | AOAI in `LlmLog` | Anthropic in `LlmLog` | Anthropic in `AppMetrics` |
| --- | --- | --- | --- |
| Prompt tokens | populated | populated | populated (`Prompt Tokens` via `<llm-emit-token-metric>`) |
| Completion tokens | populated only when client sets `stream_options.include_usage=true` | **always 0** (streaming and non-streaming) | non-streaming: populated (`Anthropic Completion Tokens` from `<outbound>` policy). streaming: **unmeasurable** (SSE body cannot be parsed in `<outbound>`) |
| `ModelName` / `Model` | populated on most streaming rows (~12/15 sample) | **always empty** (0/194) | populated under `Properties.Model` |
| `DeploymentName` | populated | populated | (in `Properties.Model`) |

**Changed 2026-09-18:** APIM fills the native `Completion Tokens` for
Anthropic too, streaming included (checked on Classic prod and v2 prod, 2
December 2026). The cost panels and the token usage alert use it and ignore
`Anthropic Completion Tokens`, so the output is not counted twice. The table
and the notes below describe the time before.

### Per-subscription Anthropic token usage (last 7 days)

Read from `AppMetrics`, not from `ApiManagementGatewayLlmLog`. Prompt tokens
land under the unprefixed `Prompt Tokens` family (emitted via
`<llm-emit-token-metric>`); completion tokens land under
`Anthropic Completion Tokens` (emitted via the `<outbound>` `<emit-metric>`
block, non-streaming only):

```kusto
AppMetrics
| where TimeGenerated > ago(7d)
| extend
    SubscriptionId = tostring(parse_json(Properties)["Subscription ID"]),
    Model          = tostring(parse_json(Properties)["Model"]),
    ApiId          = tostring(parse_json(Properties)["API ID"])
| where ApiId == "anthropic-service-api"
| where Name in ("Prompt Tokens", "Anthropic Completion Tokens")
| summarize Tokens = sum(Sum) by SubscriptionId, Model, Name
| evaluate pivot(Name, sum(Tokens))
```

### Per-subscription AOAI token usage (last 7 days)

```kusto
AppMetrics
| where TimeGenerated > ago(7d)
| where Name in ("Prompt Tokens", "Completion Tokens", "Total Tokens")
| extend
    SubscriptionId = tostring(parse_json(Properties)["Subscription ID"]),
    Model          = tostring(parse_json(Properties)["Model"]),
    ApiId          = tostring(parse_json(Properties)["API ID"])
| where ApiId in ("azure-openai-service-api", "azure-openai-v1-messages-api")
| summarize Tokens = sum(Sum) by SubscriptionId, Model, Name
| evaluate pivot(Name, sum(Tokens))
```

### Unified token usage across all APIs (last 7 days)

```kusto
AppMetrics
| where TimeGenerated > ago(7d)
| extend
    SubscriptionId = tostring(parse_json(Properties)["Subscription ID"]),
    Model          = tostring(parse_json(Properties)["Model"]),
    ApiId          = tostring(parse_json(Properties)["API ID"])
| extend Kind = case(
      Name == "Prompt Tokens", "Prompt",
      Name == "Completion Tokens" and ApiId != "anthropic-service-api", "Completion",
      Name == "Anthropic Completion Tokens", "Completion",
      "Skip")
| where Kind in ("Prompt", "Completion")
| summarize Tokens = sum(Sum) by SubscriptionId, ApiId, Model, Kind
| evaluate pivot(Kind, sum(Tokens))
```

The `case` clause picks the correct completion-token source per API:
unprefixed `Completion Tokens` for OpenAI/Llama (where APIM's auto-emit
populates it), and `Anthropic Completion Tokens` for Anthropic (emitted
explicitly by the Anthropic policy's `<outbound>` `<emit-metric>` block).
The unprefixed `Completion Tokens` value for Anthropic is excluded because
it is always 0.

### Azure Monitor Workbook

The maintained workbook lives in the **`aifapim-config` repo**
(`llm-token-usage-workbook.bicep`). Deploy it from there — see
`aifapim-config/AGENTS.md` §"Workbook deployment" for the full recipe.

The canonical workbook includes:

- Summary tiles (total prompt/completion/total tokens)
- Token usage by API, Model, and APIM Subscription
- Token usage over time (per subscription)
- Cost analytics tiles (per-model and per-subscription cost from Cost Management)
- Optional non-owner read access via an Azure AD group (Monitoring Reader)

This repo retains `llm-token-usage-workbook.example.bicep` as a **reference
snapshot** of the workbook as it stood before the move to `aifapim-config`. It is
not deployed as part of this repo and will diverge from the canonical version as
new features are added. Do not run `az deployment group create` against the example
file — use the canonical in `aifapim-config` instead.

> **Drift warning**: the 2026-06 incident (commit `b0c4b86`) was caused by
> deploying a stale workbook copy to prod while a newer version was in dev.
> Always deploy from the single canonical source in `aifapim-config`.

The workbook reads from `AppMetrics` rather than `ApiManagementGatewayLlmLog`
because the latter has empty `ModelName` for Anthropic streaming on classic-tier
APIM, and `CompletionTokens=0` for all Anthropic rows (streaming and non-streaming).

### Platform behaviors observed on classic-tier APIM (Developer SKU)

The following limitations have been verified on this deployment. They appear
to be APIM platform behavior on classic tiers; some may be addressed in v2
tiers per Microsoft's [AI gateway capabilities][aigw] documentation, which
notes that the Anthropic Messages API is "currently supported in API
Management v2 tiers":

1. **Anthropic `CompletionTokens` is always 0** in
   `ApiManagementGatewayLlmLog` for both streaming and non-streaming
   responses. APIM's classic-tier diagnostic does not parse Anthropic
   Messages API response payloads. The Anthropic policy XML compensates by
   reading `usage.output_tokens` from the response body in `<outbound>` and
   emitting an `Anthropic Completion Tokens` custom metric.
2. **Anthropic streaming completion tokens remain unmeasurable.** The
   `<outbound>` workaround above is gated on a `requestIsStream` flag because
   SSE-streamed responses cannot be parsed as a single JSON object via
   `context.Response.Body.As<JObject>()`. Streaming Anthropic rows show
   `Completion = 0` in the workbook.
3. **Anthropic streaming `ModelName` is always empty** in
   `ApiManagementGatewayLlmLog`. Use `DeploymentName` from the same row, or
   `Properties.Model` from `AppMetrics` (the `<llm-emit-token-metric>`
   policy on the Anthropic API extracts the model from the request body and
   emits it as a dimension).
4. **AOAI streaming `ModelName` is empty on a subset of rows**, correlating
   with whether the client requested `stream_options.include_usage=true`.
5. **Anthropic prompts are mostly missing.** When the request's `system`
   field is a list of content blocks (as Claude Code and OpenCode send), the
   `LlmLog` row has the response but no prompt. A plain-string `system` is
   logged. See "Request body log" below.

If accurate per-model token accounting in the unified `LlmLog` table is
critical for downstream tooling, options are:

- File an Azure support case referencing these symptoms and the official
  Anthropic Messages support note in the AI gateway docs.
- Migrate to a v2 tier (Standard v2 or Premium v2). No in-place migration
  exists; this requires a parallel deployment with manual config replication.
- Continue using the `AppMetrics` queries above, which already capture the
  data needed for billing and usage reporting (with the streaming-Anthropic
  completion-token caveat noted in item 2).

[aigw]: https://learn.microsoft.com/en-us/azure/api-management/genai-gateway-capabilities

### Request body log

Because of item 5 above, the stack can optionally keep the raw body of every
POST to the five inference APIs. Set `requestBodyLogging = true` (and
`requestLogSubnetIPPrefix`) in the parameter
file. The gateway writes each body to a write-once (WORM) blob named by the
request id (`CorrelationId` in `ApiManagementGatewayLogs`), and a Flex
Consumption function loads a searchable copy into a separate Log Analytics
workspace (`LlmRequestBody_CL`).

- It is off by default. It adds a subnet, two storage accounts with private
  endpoints, a function app, a workspace, a data collection rule and an Azure
  Monitor private link scope, and the stored bodies contain whatever users
  send. There is no NAT gateway: BNL policy denies public IP addresses.
- The private link scope changes Azure Monitor DNS for the whole `regions[0]`
  VNet, including the gateway's Application Insights logger (see the
  `AGENTS.md` note on AMPLS).
- The immutability policy is created unlocked and locking is a separate,
  irreversible step. Blobs move Hot to Cold after 7 days and to Archive after
  90, and are never deleted.
- The workspace copy (`LlmRequestBody_CL`) is a Protected table: only the data
  role Privileged Monitoring Data Reader reads it, and the template assigns no
  reader (the blobs have no reader either). Grant it per person, with an end
  time. A deployment does not remove role assignments the template no longer
  declares: on a stack that was deployed with the old
  `requestLogReaderGroupObjectId`, delete that group's Log Analytics Reader on
  the prompts workspace and Storage Blob Data Reader on the `stllmreq*`
  account by hand (`az role assignment delete --assignee <group object id>
  --role <role> --scope <scope>`). The loader's own Storage Blob Data Reader
  stays.
- Audio uploads (paths containing `/audio/`) are not stored: the blob holds
  one line with the declared size, and the metadata still names the caller,
  API and model.
- The function code and operator runbook are in the private `aifapim-config`
  repository (`request-log/`).

### Foundry-side diagnostics

In addition to the APIM-managed `ApiManagementGatewayLogs` /
`ApiManagementGatewayLlmLog` / `AppMetrics` tables, each AI Foundry account
also writes its own diagnostic logs to the same Log Analytics workspace by
default. This captures traffic that bypasses the gateway
(Entra-ID-authenticated direct callers, internal Foundry portal usage) and
management-plane events (account/deployment configuration changes).

Default-on categories: `Audit`, `AzureOpenAIRequestUsage`, and `AllMetrics`.
The verbose `RequestResponse` (full request/response bodies) and `Trace`
(internal traces) categories are off by default; flip them on per-deployment
via `aifDiagnosticsEnableRequestResponse=true` and
`aifDiagnosticsEnableTrace=true` when troubleshooting.

Foundry logs land in `AzureDiagnostics`, distinct from the APIM tables:

```kusto
AzureDiagnostics
| where TimeGenerated > ago(1h)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES"
| summarize count() by Category, Resource, OperationName
```

## Custom Domains & TLS

APIM supports custom domain names with TLS certificates from Azure Key Vault.
The gateway reads them with its system-assigned identity, which is granted the
**Key Vault Secrets User** role after APIM exists, so a new instance is
deployed without `apimGatewayHostName` first and the hostname added afterwards.

Certificates must be stored as **secrets** in Key Vault (APIM reads the PFX from
the secret URL, not the certificate URL).

## Examples

### Smoke test via APIM with subscription key

With pixi (reproducible conda env; manifest in `examples/`):

```bash
export AIFAPIM_HOST=<gateway-hostname>
export AIFAPIM_API_KEY="<your-key>"
cd examples && pixi run example
# or, from the repo root:
#   pixi run --manifest-path examples/pixi.toml example
```

Or with a manually-managed Python:

```bash
export AIFAPIM_HOST=<gateway-hostname>
export AIFAPIM_API_KEY="<your-key>"
python examples/test-apim.py
```

### OpenCode configuration

See `examples/opencode.json` and the [OpenCode configuration](#example-opencode-configuration)
section above for the full setup.

## AI Disclosure

This repository's contents are largely AI-generated with human
review. See [`AI_DISCLOSURE.md`](AI_DISCLOSURE.md) for details.
