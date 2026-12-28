# AGENTS.md — aifapim

Infrastructure-as-Code (Bicep) repo deploying Azure AI Foundry (AIServices)
behind Azure API Management. Originally developed for NSLS-II at Brookhaven
National Laboratory; forks welcome. No application code, no automated test
suite, no build pipeline — post-deploy verification is the smoke-test workflow
documented under "Verification via examples" below.

## What this repo is

Pure Bicep IaC. There is no `npm install`, no Python package and no
automated test suite. CI only validates the repo: a lint gate
(`.github/workflows/lint.yml`, the committed pre-commit hooks) and an advisory
PSRule for Azure analysis (`.github/workflows/psrule.yml`). Nothing is
deployed by CI: changes are applied by running `az deployment group create`
manually, and post-deploy checks are the smoke test described under
"Verification via examples/test-apim.py".

### Lint and static analysis

Run these before committing; CI repeats the lint on changed files.

```bash
pixi run --frozen -e dev lint-files <file1> <file2> ...   # changed files
pixi run --frozen -e dev lint                             # everything
pixi run -e dev lint-psrule                               # PSRule, manual
```

`lint-psrule` needs `pwsh`, the `PSRule.Rules.Azure` module and the Bicep
CLI, and fails when a rule fails. It expands the stack through
`aifapim.example.bicepparam`; rules that do not apply are excluded in
`ps-rule.yaml` with the reason.

## Deployment commands

**The Classic stacks (`aifapim.bicep`: `aifapim.bicepparam`,
`aifapim-dev.bicepparam`) are not deployed again** (`ba048dd`, 2026-12-04):
Classic is being removed, and only `aifapimv2.bicep` is kept current. The
policy files are shared and have moved on: the three LLM policies read
`quotaDay` and `quotaMonth`, which only the quota tier fragment sets, and only
`aifapimv2.bicep` inserts it. A Classic deployment would install policies whose
token quota reads a variable that is never set. Deploy the v2 stacks only.

**The AI Foundry accounts and their model deployments are deployed with
`foundry.bicep`** (`foundry.bicepparam`, `foundry-dev.bicepparam` in
aifapim-config), over the resource groups of the retired Classic stacks. It
names the accounts with the same `uniqueString` as `aifapim.bicep`, so it keeps
the existing accounts; it makes no network and no private endpoint (the v2
gateway makes its own), and `modules/aif.bicep` keeps public network access
Disabled unless told otherwise.

### Full stack (AI Foundry + APIM)

Real `*.bicepparam` files are gitignored; copy `aifapim.example.bicepparam` to
`aifapim-<env>.bicepparam` and customize per environment before deploying.

```bash
az deployment group create \
  --resource-group <rg> \
  --template-file aifapim.bicep \
  --parameters aifapim-prod.bicepparam   # or whichever env file you copied
```

Do **not** prefix `.bicepparam` files with `@` on the `--parameters` flag —
that syntax is for raw JSON parameter files and causes the CLI to fail with
`unrecognized template parameter 'using 'aifapim.bicep'...'`. For
`.bicepparam`, pass the path directly.

The template file is **`aifapim.bicep`** (note: no hyphen).

### Capture the output in a file

The agent cannot run these commands, so when the operator runs a what-if, a
deployment or a test, send the output to `~/Projects/Scratch/` as well as to
the screen. The agent can then read the file instead of having it pasted.

- The operator's shell is zsh. Its pipe-status array is `pipestatus` and
  starts at 1. In bash it is `PIPESTATUS`, starting at 0. A plain `$?` after
  a pipe is the exit code of `tee`, which is always 0.
- `az` has no `--no-color` flag. Set `AZURE_CORE_NO_COLOR=true` so colour
  codes stay out of the file.
- Errors go to a separate `.err` file, copied to the screen, so they do not
  mix into JSON output.

```zsh
AZURE_CORE_NO_COLOR=true az deployment group what-if -g <rg> \
  --parameters <file>.bicepparam \
  2> >(tee ~/Projects/Scratch/whatif-<env>.err >&2) \
  | tee ~/Projects/Scratch/whatif-<env>.txt
echo "exit=${pipestatus[1]}"

AZURE_CORE_NO_COLOR=true az deployment group create -g <rg> \
  --parameters <file>.bicepparam --query properties.outputs -o json \
  2> >(tee ~/Projects/Scratch/deploy-<env>.err >&2) \
  | tee ~/Projects/Scratch/deploy-<env>.json
echo "exit=${pipestatus[1]}"
```

For a test or a script that writes to both streams, use
`<command> 2>&1 | tee ~/Projects/Scratch/<name>.txt`. Never tee anything that
prints a secret (a subscription key, or a command that echoes one).

Two zsh traps when handing the operator a command to paste:

- **Quote `'If-Match=*'`** (for example
  `az rest --method delete --headers 'If-Match=*' ...`). Unquoted, zsh treats
  the `*` as a filename pattern and stops with `no matches found`, so nothing
  runs. A script that passes it to `az` as an argument needs no quotes.
- **No `<placeholder>` text in a pasted line.** zsh reads `<` and `>` as
  redirections and the whole block fails to parse, usually running none of it.
  Give a command that reads the value itself instead, for example
  `KEY=$(az rest ... --query primaryKey -o tsv)`, or `read -rs "KEY?paste: "`.

### Workbook

**The canonical workbook now lives in the `aifapim-config` repo.** Deploy it
from there; see `aifapim-config/AGENTS.md` §"Workbook deployment" for the full
recipe and `aifapim-config/llm-token-usage-workbook.bicep` for the maintained
source.

The canonical workbook includes cost-analytics tiles and optional non-owner
group read access (Monitoring Reader) in addition to the token-usage views. It
is a separate `az deployment group create` from the main APIM stack, as it
always was.

This repo retains `llm-token-usage-workbook.example.bicep` — a
**point-in-time snapshot** of the workbook as it stood before the move. It is
an illustrative reference only; do **not** deploy it. The canonical version
will diverge from this snapshot as cost tiles and other features are added. The
2026-06 drift gotcha (commit `b0c4b86`, documented below) is the exact failure
mode of running a stale copy — avoid it by always deploying from
`aifapim-config`.

### Provision a user subscription key

Subscription-key provisioning tooling is maintained out-of-tree. For ad-hoc
use, call APIM directly:

```bash
az apim subscription create \
  --resource-group <rg> \
  --service-name <apim-name> \
  --name <sub-name> \
  --display-name "<Display Name>" \
  --scope "/products/<apimProductName>"
```

Fetch the keys with
`az rest --method POST .../subscriptions/<name>/listSecrets?api-version=2023-03-01-preview`.

## Key architecture facts

- **Two regions**: `eastus` (label `eus`, primary index 0) and `eastus2`
  (label `eus2`, primary index 1). **`regions[1]` (eastus2) is the primary
  backend**; eastus is the failover.
- **Four APIs** exposed via APIM, all using `x-api-key` header
  (not `Authorization: Bearer`). **Do not pass the key to the Anthropic Python
  SDK as `api_key=`.** From `anthropic` 2.0 (2026-10-21) that is sent as
  `Authorization: Bearer`, and the gateway answers `401
  SubscriptionKeyNotFound` ("missing subscription key"); the SDK's 0.x and
  1.x send it as `x-api-key`. With `default_headers={"x-api-key": key}` as
  well, 0.x joins both into `x-api-key: KEY, KEY` (and a placeholder
  `api_key` into `placeholder, KEY`). The form that is right on every version
  is `Anthropic(auth_token="placeholder", default_headers={"x-api-key": key})`
  (checked offline against 0.111.0, 0.116.0, 2.0.0 and 2.9.0, also with
  `ANTHROPIC_API_KEY` and `ANTHROPIC_AUTH_TOKEN` exported: the key header is
  still `KEY` alone, and the explicit `auth_token` replaces
  `ANTHROPIC_AUTH_TOKEN`). First seen
  2026-11-16, from a user who installed the SDK with `pip` instead of using
  the locked pixi environment:
  - `azure-openai-service-api` — path `""` (root), OpenAI Chat/Completions,
    plus `GET /models?api-version=...` and
    `GET /models/{model_id}?api-version=...` (classic AOAI listing).
    Grouped under `apimProductName` product (default `aifapim`).
  - `azure-openai-v1-messages-api` — path `openai`, OpenAI v1 Responses API
    (requires `openai>=1.66.0`), plus `GET /v1/models` and
    `GET /v1/models/{model}`.
    Grouped under `apimProductName` product.
  - `anthropic-service-api` — path `anthropic`, only `POST /v1/messages` and
    `POST /v1/messages/count_tokens`. Foundry returns 404 `api_not_supported`
    for `/anthropic/v1/models`; that route is intentionally not exposed.
    Grouped under `apimProductName` product.
  - `black-forest-labs-api` — path `providers/blackforestlabs/v1`, only
    `POST /flux-2-pro`. Azure serves `FLUX.2-pro` only on Black Forest Labs'
    provider route (the OpenAI-style routes return 404 for it), so it has its
    own backends (`bfl-primary-backend`, `bfl-secondary-backend`), policy and
    spec. The path is Azure's own, so a client changes only the host and the
    key header. Backend host is `<account>.<bflEndpointDomain>`, default
    `cognitiveservices.azure.com`; Microsoft's documented
    `<account>.api.cognitive.microsoft.com` does not exist in DNS for these
    accounts. The response is synchronous (`data[0].b64_json`). The policy
    has no token limit and emits `Image Count`. `requestModel` (the `Model`
    dimension, the usage record and the failover check) is the body's `model`,
    kept only when it is a plain deployment name. `model` is required: without
    it Azure answers 400 `no_model_name` (dev, 2026-11-14). Add another BFL
    model path by adding an operation to `BlackForestLabs_OpenAPI.json`.
    Grouped under `apimProductName` product and the service products.
  - `mai-image-api` — path `mai/v1`, `POST /images/generations` (JSON) and
    `POST /images/edits` (multipart, up to five reference images). Microsoft's
    MAI image models use these routes on the account's `services.ai.azure.com`
    host; the path is Azure's own. The models (`MAI-Image-2.6`,
    `MAI-Image-2.6-Flash`) are deployed in the **secondary** (`eus`) account
    only, so there is one backend (`mai-backend`) and no failover; 429 and 5xx
    are retried on it. The policy refuses `web_grounding: true` with HTTP 400,
    because that option sends the prompt to Bing, outside Foundry, and keeps
    only a plain deployment name as the `Model` dimension of `Image Count`.
    For a multipart edit it reads the form once into `formFields`, splitting on
    the delimiter lines of the declared boundary and naming each field only from
    its `Content-Disposition` header, so text inside a prompt or file cannot pose
    as, or hide, a field. It refuses a `web_grounding` that is not `false` or
    `0`, a repeated one, and any form it cannot read with certainty (no or
    repeated `boundary`, no closing delimiter, an RFC 2231 `name*`). Check a
    change to it with `pwsh -NoProfile -File tests/policy/mai-policy-test.ps1`:
    it compiles the real expressions from the XML and runs 46 multipart and JSON
    cases (needs PowerShell 7; it does not run APIM). It also fails when any
    policy file uses a `Regex` member that APIM does not allow in an expression
    (only `IsMatch`, `Match`, `Matches`, `Replace`, `Unescape` and `Split` are):
    `Regex.Escape` passed every compiled case and still failed the first dev
    deployment with a `ValidationError`, because only APIM checks that list.
    Output is always one PNG; width and height are at least 768 with a total of
    at most 2,359,296 pixels. Grouped under `apimProductName` product and the
    service products.
  - `catalog-api` — path `catalog`, `GET /catalog/chat`, `GET /catalog/images`,
    `GET /catalog/embeddings`, `GET /catalog/transcriptions` and
    `GET /catalog/routers`. `GET /catalog` is the old name of
    `/catalog/chat`: it returns the same body, is marked deprecated in the spec
    (operation id `getCatalog`, the chat one is `getChatCatalog`) and is removed
    once the gateway log shows no caller of `getCatalog` (query
    `ApiManagementGatewayLogs` for the two operation ids and
    `summarize count() by OperationId, bin(TimeGenerated, 1d)`).
    `/catalog/chat` returns a static
    JSON array of chat-LLM models with `id`, `name`, `provider`, `context`,
    and `output` fields baked in at deploy time from `model-catalog.json`
    (in the `aifapim-config` repo, passed as the `catalogJson` param).
    `/catalog/images` returns the image models, baked in from
    `image-catalog.json` (the `imageCatalogJson` param): `id`, `name`,
    `provider`, `create`, `edit`, `routes` (the gateway route for each
    operation, because the families differ), `residency` and `retires`. It is
    separate on purpose: ansible builds each workstation's OpenCode model
    list from every `OpenAI` entry of `/catalog/chat`, so an image model there would
    be offered as a chat model and fail. The policy picks the body by
    operation id (`getImageCatalog`).
    `/catalog/embeddings` returns the embedding models, baked in from
    `embedding-catalog.json` (the `embeddingCatalogJson` param): `id`, `name`,
    `provider`, `dimensions` (the default vector length),
    `dimensions_adjustable`, `max_input_tokens`, `route`, `residency`,
    `retires` and `notes`. It is separate for the same reason as the image
    catalog: an embedding model has provider `OpenAI`, so in `/catalog` it would
    be offered as a chat model. Operation id `getEmbeddingCatalog`.
    `/catalog/transcriptions` returns the speech-to-text models, baked in from
    `transcription-catalog.json` (the `transcriptionCatalogJson` param): `id`,
    `name`, `provider`, `route` (method, the full path with the deployment
    name, `query` with the `api-version`, and body type `multipart`),
    `max_file_mb`,
    `timestamps`, `speaker_labels`, `residency`, `retires` and `notes`. It is
    separate for the same reason: these models have provider `OpenAI`, so in
    `/catalog/chat` they would be offered as chat models and fail. Operation id
    `getTranscriptionCatalog`; empty (`[]`) where none is deployed.
    `/catalog/routers` returns the model routers, baked in from
    `router-catalog.json` (the `routerCatalogJson` param): `id`, `name`,
    `provider`, `context` and `output` (the smallest of the models it can
    pick), `mode`, `models`, `routes` (the gateway route for Chat Completions
    and `null` for Responses, which the router does not serve), `residency`,
    `retires` and `notes`. It is separate because a router serves Chat
    Completions only and every `OpenAI` entry of `/catalog` is offered to
    OpenCode through the Responses API. Operation id `getRouterCatalog`; empty
    (`[]`) where no router is deployed. The Llama models are served but are in
    no catalog, on purpose.
    Grouped under its own **`aifapim-catalog` product** (shown as "NSLS-II AIF
    APIM Services (catalog poller)") — keys scoped to this product cannot call
    any inference endpoint — and also in the user and service products. No
    backend is contacted; the policy uses `<return-response>` in `<inbound>`
    after `<base />`, so a product-level policy applies to it too. Used by the
    ansible catalog poller to discover models and token windows at play-time.
    **Route composition note:** APIM constructs the gateway route as
    `<API path> + <operation urlTemplate>`. The catalog API uses
    `path = 'catalog'` and `urlTemplate = '/'`, giving the effective route
    `/catalog`; the `/chat`, `/images` and `/embeddings` operations give
    `/catalog/chat`, `/catalog/images`, `/catalog/embeddings`,
    `/catalog/transcriptions` and `/catalog/routers`. Do **not**
    put `/catalog` in the OpenAPI operation path — that doubles the segment to
    `/catalog/catalog` and produces a 404.
  - `usage-api` (v2 only) — path `usage`, `GET /usage/me` (operation id
    `getMyUsage`): the caller's own quota tier, daily and monthly token limits,
    tokens used today and this month (in total, by type and per model), their
    approximate cost in USD, the reset times and `as_of`. In the user, service
    and open products, not in the catalog product. No backend is contacted. The
    policy (`apim_policies/Usage_Policy.xml`) names the caller as the inference
    policies do (`usageId`), runs the quota tier fragment (a blocked caller gets
    its 403), limits calls to 10 a minute per caller (`usage:` + usageId), and
    refuses an id that is not `[A-Za-z0-9._-]{1,128}` with 400, because the id
    goes into the query. Used is read from `AppMetrics` with `send-request` to
    the Log Analytics query API (`https://api.loganalytics.io`, the gateway
    workspace's customer id filled in at `__USAGE_WORKSPACE_ID__`; that id is
    known only during the deployment, so the policy resource is written in
    `aifapimv2.bicep` after the `api` module, not inside it: a runtime value
    passed into the module hides all of its resources from a what-if) with the
    gateway's managed identity, which holds a conditioned Log Analytics Data
    Reader on `AppMetrics` only (`usageTableReader`, the
    `workspace-table-reader` module). The query returns the four
    token metrics (`Prompt Tokens`, `Prompt Cached Tokens`, `Cache Creation
    Tokens`, `Completion Tokens`) per model and `API ID` since 00:00 UTC of the
    day and of the month, matched on `Subscription ID`. The policy puts the two
    vendors on the same footing as the Grafana dashboard does: for the
    Anthropic API `Prompt Tokens` is the uncached input and the cache reads and
    writes are separate; for the OpenAI APIs it includes the cached tokens, so
    input is the prompt less `Prompt Cached Tokens`. `used` is input, cache
    read, cache write and output added (**from this change it includes Claude's
    cache tokens; before it was prompt plus completion**, which for GPT is the
    same number), and `tokens` splits each period and each model row by type.
    `quota_used` (`day` and `month`) is the raw `Prompt Tokens` plus
    `Completion Tokens`, which is what the quota counts (see the limitation
    below): compare `limit` with it, never with `used`. It
    is a few minutes behind and is not the counter that enforces the quota, so
    the answer calls it an estimate. **The quota does not count Claude cache
    tokens (verified on prod v2, 2026-12-28).** Microsoft's `llm-token-limit`
    reference says the policy "currently counts prompt and completion tokens
    only", and nothing in the policy can change that. OpenAI's prompt count
    contains its cached tokens (about 77% of GPT input in December 2026), so
    those count in full; Anthropic's does not, so Claude cache reads and writes
    (about 98% of what Claude callers process) count for nothing. Evidence: the
    first quota 403 of four caller-days in December 2026 came when prompt plus
    completion reached the daily limit (50.5 M against 50 M, 100.0 M against
    100 M, 50.5 M against 50 M, 250.6 M against 250 M) for callers with no
    Claude cache use on those days, and a `default` tier caller (50 M a day)
    with 7.9 M prompt plus completion and 1,724 M cache tokens on one day was
    never refused. The limit
    is therefore a limit of Microsoft's policy, accepted as it is; a limit that
    counts the cache would need a job outside the request path (dollar budgets,
    `aifapim-config` `docs/quota-tiers-plan.md` phase 3).
    **Cost.** `cost` has `day` and `month`
    (USD, to the cent, `estimated: true`) and `unpriced_models`, and each model
    row has `cost_day` and `cost_month`. Each token type is multiplied by its
    price per 1M tokens from the `usagePricesJson` parameter (`price-table.json`
    in `aifapim-config`: OpenAI models from the Azure Retail Prices API, Claude
    models by hand from Anthropic's price page, Data Zone deployments at 1.1
    times), baked into the policy as `__USAGE_PRICES__`, base64 encoded in the
    bicep and decoded in the policy, so any JSON text survives the XML
    attribute). A model that is not in the table has `null` costs, stays out of
    the totals, and is counted in `unpriced_models` when it was used this month.
    Not in the cost: long-context surcharges, 1-hour cache writes (priced as
    5-minute writes), the Haiku 5.5 price above 100,000 prompt tokens,
    discounts. The `Model` dimension of a request sent to a `modelAliases` name
    is the requested name, so such usage (today `claude-haiku-4-5`) is unpriced
    unless the table has an entry under that name. Input is never negative
    (cached above prompt is cut to zero), and a price entry with a missing price
    counts as unpriced. The prices are applied when the result is read from Log
    Analytics, so a price change shows within a minute of a deployment and is
    applied to the whole month, not to the day it took effect. Azure Monitor
    documents limits on custom metric dimensions (100 values, 1,000 series) past
    which values are dropped; the same `AppMetrics` rows were reconciled with
    the gateway log on prod v2 (`aifapim-config` `AGENTS.md`, 2026-12-13:
    169,888 calls against 169,886 successful POSTs in 30 days), so no loss has
    been seen. Repeat that check if the number of callers grows a lot. `models`
    lists every model, so its rows add up to the totals. The result is cached
    for 60 seconds (`cache-store-value`), keyed by the caller and the UTC day
    (`usagePeriod`, fixed once per request and also used for the query bounds
    (start of the month to the end of that day) and the reset times, so a result
    from before midnight is never shown as the new day's); a failed, refused,
    partial (HTTP 200 with an `error`, such as `PartialError`) or slow query (10
    s timeout) is not cached, and the answer
    is still 200, with the tier and limits and `used`, `tokens`, `cost`,
    `models` and `as_of` null. The tier and limits are read on every call, so
    a tier change shows at once. `usage` is in Front Door's `edgeKnownPaths`.
    The query goes over the Azure Monitor private link scope of the request body
    log (main workspace in the scope, query access mode Open). **Verified on v2
    dev, 2026-12-27** (person token, no key, through Front Door): APIM accepted
    the policy; the query reached Log Analytics through the private link with
    the conditioned role; the cache works (`as_of` unchanged within 60 s);
    tokens of a model call showed in `day.used` about 2 minutes later, so the
    figures are up to about 3 minutes behind. The new path in the Front Door
    known-paths rule took about 8 minutes to apply; until then Front Door
    answered `/usage` with its own 403 ("The request is blocked."). **Cost not
    verified until the dev run:** that APIM accepts the new expression (it uses
    `List`, `Math.Round` and `Sum`, and no lambda type is named), that the base64
    price table decodes there, a Claude and a GPT figure
    compared by hand with the metrics and the price table, and that
    `quota_used` matches a refusal on dev. Checked by
    `tests/policy/caller-policy-test.ps1`.
- **Products** (the same on dev and prod). A key's product decides which
  product-level policy applies to it, and a subscription's scope can be changed
  in place (`PATCH` `properties.scope`), keeping its name and key values.

  | Product ID | Display name | APIs | Keys | Product policy |
  | --- | --- | --- | --- | --- |
  | `apimProductName` (`nsls2aifapim`) | NSLS-II AIF APIM | 5 inference + `catalog-api` + `usage-api` (v2) | people only: one key each, named by the Entra object id | none |
  | `nsls2aifapim-services-external` | NSLS-II AIF APIM Services (external) | 5 inference + `catalog-api` + `usage-api` (v2) | services (`svc-...`) | none |
  | `nsls2aifapim-services-internal` | NSLS-II AIF APIM Services (internal) | 5 inference + `catalog-api` + `usage-api` (v2) | on-site services | `ip-filter`: the NSLS-II NAT pool `130.199.137.0/28` |
  | `aifapim-catalog` | NSLS-II AIF APIM Services (catalog poller) | `catalog-api` | `svc-catalog-poller` | none |
  | the `open: true` entry of `serviceProducts` (at most one) | set in the parameter file | 5 inference + `catalog-api` + `usage-api` (v2) | none: callers send an Entra token, no key | `Product_EntraOpen_Policy.xml`: the only access check |

  The service products come from the `serviceProducts` parameter (each
  `{ name, displayName, description, allowedClientIps?, entraAuth? }`), written
  one at a time after the user product's links. Things to know:
  - **`entraAuth` adds a Microsoft Entra ID token check to a product.** A
    product with `entraAuth: { tenantId, audience, role }` gets its policy from
    `apim_policies/Product_EntraAuth_Policy.xml` (with the same `ip-filter` when
    it has `allowedClientIps`) instead of the IP-only template. The policy runs
    `<validate-azure-ad-token>` on the `Authorization` header: tenant, audience
    (the client ID of the gateway's Entra app, as a v2 token carries it), the
    app role, `idtyp` = `app` and `azpacr` = `2` (certificate; a client secret
    or a person's token is refused). The subscription key is still required, so
    token limit, metrics and request log keep naming the caller by its
    subscription, and a token is not tied to a particular key. The gateway keeps
    no client list: who may get a token is decided by the role assignments in
    Entra ID. **This repository is public**: the tenant, audience and role go in
    the environment's own parameter file, never here (the example file has
    placeholders). Products without `entraAuth` render exactly as before.
  - **The open product (`open: true`) needs no key.** It is the one product that
    keyless callers reach, per the APIM subscription documentation: a request
    with no key, or a key that is not valid, is handled in the (single) open
    product that holds the API; a request with a valid key is handled in the
    key's own product. The APIs still have `subscriptionRequired: true`. The
    product has `subscriptionRequired: false` and sends no
    `approvalRequired` at all: APIM refuses any value for it, even `false`, when
    no subscription is required (found on the first dev deploy).
    - **Its policy is the only access check.** `Product_EntraOpen_Policy.xml`
      is rendered only when `entraAuth` has `tenantId`, `audience`, `scope`
      and `userRole` (`role` and `appAllowedClientIps` are only for services);
      otherwise the product gets a policy that
      answers 503, never the inheritance-only one (that would be anonymous
      access). An API can be in
      only one open product, so there is at most one; APIM's own refusal of a
      second one is not verified.
    - **People, and services from the service addresses.** The policy reads
      `idtyp` from the token before it is validated and picks a branch; each
      branch validates the token with its own required claims, so the choice
      cannot be abused (a delegated token cannot carry `idtyp` `app`, and an
      app token has no `scp`).
      - A person must pass the person checks: signature, tenant, audience,
        `scp` holds `scope`, `roles` holds `userRole`, and
        `client-application-ids` when `clientApplicationIds` is set.
      - A service (an app-only token, `idtyp` `app`) is accepted only when
        `entraAuth` has `role` and `appAllowedClientIps` (the NSLS-II NAT pool
        in the NSLS-II files). The caller's address is checked first, then the
        token: signature, tenant, audience, `roles` holds `role`, `idtyp` `app`
        and `azpacr` `2` (a certificate). Which apps hold the role is decided in
        Entra ID; the gateway keeps no list of apps. Without `role` and
        `appAllowedClientIps` an app token gets 403 `KeyRequired`, as it did
        from 2026-11-14.
      - Why the address list: on v2 prod `allowedClientIps` is empty, so the
        open product has no address check of its own, and services must stay on
        site.
      - **History.** Until 2026-11-14 the open product accepted app tokens with
        no address check, so a beamline agent could leave its key out or use a
        suspended one; it was then made people only, and services sent key and
        token through the agents product (`Product_EntraAuth_Policy.xml`). From
        the `add_agent_oauth_only` change the agents call with the token alone.
        Switching a key off no longer stops a service: put its object id on the
        blocked quota tier list (`quota-tier.py`, no deployment), or remove its
        role in Entra ID (the last token still works for up to about 90
        minutes). A service that still has a subscription key can call with it,
        named by the subscription: delete the key or block its name as well.
      - **Counted per service principal.** A keyless service is counted by the
        object id of its service principal in the `agent` tier, not by a key:
        hosts that share one app share one budget, and a tier list entry for it
        is that object id.
    - **The caller is the token's `oid`** (a person's object id, or the object
      id of a service's service principal), which must look like a GUID or the
      request is refused with 401. The policy sets `callerId`, `callerName`
      (the `name` claim; a service has none and is named by its object id),
      `callerType` (`user`, or `app` for a service) and `callerClient` (`azp`,
      for a service its own app), and
      deletes `Authorization`. The five inference policies turn these into
      `usageId` and `usageName` after their first `<base />`:
      `context.Subscription == null ? caller : subscription`. **Nothing may read
      `context.Subscription.Id` or `.Name` outside those two variables**: it is
      null for a keyless request and the expression would throw. The test
      `tests/policy/caller-policy-test.ps1` fails when one does.
      `Subscription Name` is the subscription's display name, `Subscription ID`
      its id (the object id for a person); the keyless values are the token's
      `name` and `oid`, so a person is one series either way.
    - **Usage trace.** With `usageTrace = true` the five inference policies write
      an Application Insights trace (source `aifapim-usage`) through the
      `<!-- __REQUEST_LOG__ -->` marker, which `aifapim.bicep` replaces with the
      usage trace block, then the request body log block. `Properties` hold
      `RequestId` (= `CorrelationId`), `CallerType` (`key`, `user` or `app`),
      `CallerId`, `CallerName`, `Client`, `Api`, `Product`, `Model` and the
      caller's `QuotaTier`, `QuotaDay` and `QuotaMonth` (tokens, or a dash before
      the tier fragment has run), which the users' dashboard reads. The
      gateway log has no caller for a keyless request, so this is the record. The
      custom metrics cap each dimension at 100 unique values and each namespace
      at 1,000 time series (extra values are dropped silently), so they are not
      a record of who used what.
    - **The web assistant is told by its token, not a header.** The five
      inference policies set `agentClient` (the `Agent Client` metric dimension
      and the trace's `AgentClient`) to `assistant` when `callerClient` equals
      the `assistantClientId` parameter (the appId of the assistant's sign-in
      app), before the `X-Agent-Client` and `User-Agent` matching. Empty
      parameter: nothing is `assistant`. Keyed requests have no `callerClient`.
    - **Entra side (not in this repository: the `bicep` repository,
      `entra/n2c.bicep`, module `aifapim`).** The gateway API app (N2SN AI
      Gateway, shared by dev and prod) has a delegated scope
      (`entraAuth.scope`, `access_as_user`) and a user app role
      (`entraAuth.userRole`, `Inference.User`) besides the `Inference.Invoke`
      role for services, and `requestedAccessTokenVersion` 2 (the audience is
      the client ID). The NSLS2 N2C client is pre-authorized for the scope, the
      role is assigned to groups, and "Assignment required" is on. Keep the
      real IDs in the environment's parameter file: this repository is public.
    - **Verified on dev, 2026-11-14** (person token through the N2C client,
      from the NAT pool, `aifapim-dev.nsls2.bnl.gov`): a keyless request works
      (`context.Subscription` is null, no error) for `/catalog`, Anthropic
      (`claude-auto`) and OpenAI v1; a placeholder `x-api-key` is ignored and
      falls through to the open product; no token, a garbage token and a valid
      token for another API all get 401 from `validate-azure-ad-token`
      (`TokenNotPresent`, `Invalid JWT.`, `Validation Failed`); the usage trace
      lands in `AppTraces` and its `RequestId` equals the gateway's
      `CorrelationId`; the token and metric rows name the caller (`Subscription
      ID` is the `oid`, `Subscription Name` the `name` claim); the backend
      accepts the call, so the caller's token is replaced and not forwarded.
      The gateway log has no subscription for a keyless call, so the usage
      trace is the only per-caller record. `ApiManagementGatewayLlmLog` has
      several rows per request, with only one holding the tokens: count
      requests with `dcount(RequestId)`.
    - **A trace metadata value must never be empty.** APIM answers 500
      (`ExpressionValueValidationFailure`, "The value field is required",
      `LastErrorSource` `trace`) when one is. A keyed request has no client, so
      the first dev run with `usageTrace` on returned 500 for every keyed
      inference call until each value fell back to a dash. The keyless test
      alone did not show it: run a keyed inference call too. A keyed call is
      recorded with `CallerType` `key`, the subscription's id and display name,
      and its own product; because subscriptions are named by the Entra object
      id, a person's key and token give the same `CallerId`.
    - **Write order: product, policy, then API links.** The token check is in
      place before the product holds any API, and a failed policy write leaves
      a product with no APIs. This only holds for a new product: setting
      `open: true` on an existing keyed product flips it to keyless while its
      old policy and links are still there. Add an open product under a new
      name instead.
    - **Switched off with `openProductEnabled = false`.** The open product is
      still created (or kept), but its policy refuses every request with 401
      `OpenProductDisabled`, so keyless callers get nothing; keyed callers are
      unaffected because a valid key puts the request in its own product.
      Switching off never removes the product: an incremental deployment does
      not delete it, so the refusing policy is how it is closed.
    - **Side effect:** creating the open product also created an active key for
      APIM's built-in Administrator (owner `/users/1`). It does not skip the
      token check (a valid key puts the request in its own product, so this
      product's policy still runs), but delete it, as for any new product.
    - **Not verified yet:** that a service token is accepted from
      `appAllowedClientIps` and refused (403) from anywhere else, and that two
      `validate-azure-ad-token` elements in separate branches deploy (the
      expressions are tested, the deploy is not); that APIM refuses a second
      open product.
    - Check expressions with `pwsh -NoProfile -File
      tests/policy/caller-policy-test.ps1` (fake context, unsigned tokens; it
      does not run `validate-azure-ad-token`).
  - **The internal lock sees the caller the gateway sees.** Clients that reach
    `hermes.nsls2.bnl.gov` pass through a Signal Sciences WAF and arrive from
    its AWS addresses, so an internal key only works when the caller is on
    N2SN or NSLS2ACC and calls `aifapim.nsls2.bnl.gov` directly, from the NAT
    pool. Through Hermes it gets a 403. The gateway never trusts
    `X-Forwarded-For` for the lock.
    - **What the WAF sends.** On 2026-10-31 (dev) it added only
      `X-Amzn-Trace-Id`, `X-Sigsci-Requestid` and `X-Sigsci-Agentresponse`.
      Since 2026-11-04 17:28 UTC (prod) it also adds `X-Forwarded-For`.
    - **`X-Forwarded-For` is appended to, not replaced.** A test on
      2026-11-04 sent `X-Forwarded-For: 192.0.2.99` through Hermes and the
      gateway received `192.0.2.99,130.199.137.2`. Only the last entry is the
      address the WAF saw; everything before it is client-controlled. Read the
      last entry, never the first. Behind the BNL NAT that address is the NAT
      pool, so it does not identify a host. If the lock were ever based on it,
      it would have to take the last entry and apply only to requests whose
      connecting address is one of the WAF's addresses.
    - **Probable cause, not confirmed:** the Cloud WAF route setting "Trust
      proxy headers" keeps a client's `X-Forwarded-For` when on and drops it
      when off (Fastly Next-Gen WAF docs). The WAF's own client address is
      read from the left-most entry by default, so a client could also fake
      its address to the WAF. This is for the WAF team to check.
    - **Logged request headers** (Application Insights `AppRequests`, as
      `Request-<name>`): `X-Forwarded-For`, `X-Sigsci-Requestid`,
      `X-Sigsci-Agentresponse`, `X-Sigsci-Tags`, `Fastly-Client-IP`,
      `Fastly-Client`, `Fastly-FF` and `Fastly-SSL`. The request id finds the
      request in the WAF console. Fastly documents the `Fastly-*` headers for
      its CDN, not for Cloud WAF, so they may never appear; they are logged
      to find out. A client can send its own `Fastly-Client-IP`, which Fastly
      keeps unless the service overwrites it. Do not add `Fastly-Key` (an API
      token) or any header that can carry a credential.
    - **Outage, 2026-11-04.** From 14:08:48 to 17:08:55 UTC the WAF answered
      every request itself with an empty `404` (`content-length: 0`, no
      `request-context` header) and forwarded nothing. The gateway logged no
      requests from the WAF's addresses and its policies were unchanged. Tell
      a WAF answer from a gateway answer by the `request-context` header
      (only the gateway adds it) and by `ApiManagementGatewayLogs` showing no
      request from the WAF's addresses.
  - **A product's `<ip-filter>` is in addition to the global allow-list** on
    each API: both must pass. A CIDR in `allowedClientIps` covers its whole
    range, network to broadcast (the global list uses usable addresses), so all
    16 NAT pool addresses are accepted.
  - **Every service product has a policy resource.** A product with no
    `allowedClientIps` and no `entraAuth` gets an inheritance-only policy
    (`<base />` in each section). An incremental deployment never deletes a
    policy, so when the resource was skipped for an empty restriction, removing
    `allowedClientIps` from the parameters left the old allow-list on the
    product. Keys on such a product are now unrestricted again as soon as the
    parameter is removed and deployed.
  - **The product policy only runs where an API policy calls `<base />`.** All
    four API policies do. The catalog policy used not to, and would have
    skipped the lock.
  - **`catalog-api` is in the user product on purpose.** Prod had it by hand;
    the template now states it. The template creates links but never removes
    them.
  - **Creating a product also creates an active key for APIM's built-in
    Administrator** (owner `/users/1`) on it. Nobody uses it, but it is a
    working credential. After a deploy that adds a product, list the keys of
    that product whose `ownerId` ends in `/users/1` and delete them (the
    template cannot, because their names are generated). This happened on dev
    and prod on 2026-10-30. The older ones on `aifapim-catalog` (dev
    `6a567c97...`, prod `6a567f70...`) and the one left on prod's open product
    (`6b04b348...`) were deleted on 2026-11-24 after the APIM Classic security
    advisory (MZK9-GH0): no gateway call had used them in 90 days.
  - **A what-if always shows every product-to-API link as "Create".** That
    resource type answers GET with 405, so what-if cannot see the links that
    exist. Applying a link again is harmless. Check the real state with
    `GET .../products/<id>/apis`.
  - **The internal lock was tested on dev on 2026-10-30** with a throwaway key
    on the internal product. From `130.199.137.2` (the NAT pool) `/catalog` and
    inference both returned 200. From `130.199.218.21` (BNL, outside the pool)
    `/catalog` returned 403, with `LastErrorReason` `CallerIpNotAllowed`,
    `LastErrorScope` `product` and `LastErrorSource` `ip-filter`. No lock test
    was run on prod.
  - Product IDs cannot be renamed, so `aifapim-catalog` and `nsls2aifapim`
    keep their IDs and only their display names and descriptions change.
- **Anthropic models are available on AI Foundry in select regions only.**
  As of 2026-07: `eastus2` has the full catalog; `eastus` carries a partial
  subset (`claude-haiku-4-5`, `claude-opus-4-8`, `claude-sonnet-5`). Populate
  Anthropic-format entries only in the `modelDeployments[i]` whose paired
  `regions[i].name` actually hosts them — verify with
  <!-- markdownlint-disable-next-line MD013 -->
  `az cognitiveservices model list -l <region> --query "[?contains(model.name,'claude')].model.name" -o tsv`
  before adding entries.
- **Inference retry policies do NOT retry on 404.** A 404 from primary
  (eastus2) means the deployment does not exist there — failing over to
  secondary (eastus) is counterproductive because eastus carries fewer
  models, and once a retry switches to the secondary the policy never
  returns to the primary, so the secondary's 404 hides the real error
  (for example a 429 from eastus2). The retry condition in all five of
  `apim_policies/{AOAI,OpenAIv1Messages,Anthropic,BlackForestLabs,MAI_Image}_Policy-Managed_Identity_with_Retry[_MultiRegion].xml`
  only retries on 429 (rate limit) and 5xx (server errors). Do not add 404
  back. Do not add `<base />` to the `<backend>` section either: APIM
  allows one backend policy, and `<base />` plus `<retry>` fails deploy
  validation (see `7b299f5`, which also reverted this fix by accident).
- **Inference retry policies fail over only for models the secondary has.**
  Each policy sets `canFailover` in `<inbound>` from the request's model
  (body `model` for Anthropic and OpenAI v1, the path segment after
  `deployments` for AOAI) and checks it against `__SECONDARY_MODELS__`,
  which `aifapim.bicep` fills with `'|name|name|'` from `modelDeployments[0]`
  (the secondary region). Models not in that list (all Claude models today)
  retry against the primary with the normal backoff. Why: on 2026-10-23 a
  prod `eastus2` connection reset (`BackendConnectionFailure`, socket error
  10054, about 19 s in) on 14 Claude requests triggered failover to `eastus`,
  which has no Claude deployments, and clients saw a 404 "deployment does
  not exist" instead of a retry. Azure metrics showed no 429s or 5xx from
  `eastus2` in that window. If Claude is later deployed in `eastus`, add it
  to `modelDeployments[0]` and it will fail over automatically.
- **A model that only the first region offers starts on that region.** The
  primary backend (`eastus2`) answers 404 for it, which is not retried, so the
  AOAI and the OpenAI v1 policy check the request's model against
  `__SECONDARY_ONLY_MODELS__` and start such a request on the secondary
  backend. `aifapim.bicep` fills it with `'|name|name|'`: the names in
  `modelDeployments[0]` that are not in `modelDeployments[1]`. Today that is
  the MAI image models, which have their own API, and the GPT models Foundry
  offers in `eastus` only (`gpt-6.2-sol`, `gpt-6.2-astra`, `gpt-6.1-terra`,
  2026-11). A model listing carries no model, so `GET /openai/v1/models` still
  comes from `eastus2` and does not list them; `GET /catalog` does. To use one,
  add it to `modelDeployments[0]` only. `caller-policy-test.ps1` compiles the
  condition.
- **Model router** (`model-router`, Microsoft's trained router, format
  `OpenAI`) is a deployment like any other, reached through
  `/deployments/model-router/chat/completions` (the v1 API has no
  `chat/completions` route and answers 404; checked 2026-11-26);
  clients name it as the `model`. **It is Chat Completions only:** on dev,
  2026-11-11, `/openai/v1/responses` answered HTTP 400 "The requested
  operation is unsupported" (the same is reported for OpenCode,
  opencode#52113). Clients that speak only Responses, which includes the
  OpenCode provider that ansible builds from `/catalog` (`@ai-sdk/openai`),
  cannot use it, so it is not in `/catalog`; it is listed at
  `GET /catalog/routers` instead (see `aifapim-config`).
  It picks one of the models in the entry's `routing.models` per request (mode
  `balanced`, `cost` or `quality`) and names it in the answer's `model` field,
  so a catalog entry's context window would be the smallest of those models.
  Things to know:
  - `modules/aif-deployments.bicep` passes `routing` through and applies
    `raiPolicyName` to it (the content filter is otherwise `gpt-` only).
    Azure accepted `routing` in API version `2025-10-01-preview` on dev.
  - Use `DataZoneStandard`. Its quota is `OpenAI.DataZoneStandard.ModelRouter`
    (4000 in all: **one pool for the whole subscription, counted across both
    regions and both environments**, not per region. `az cognitiveservices
    usage list` shows the same total in each region. A first prod deploy asked
    for 2000 in each region and failed with `InsufficientQuota` because dev
    already held 1000. Check the free total before sizing a router; the split
    is in the capacity comments of the parameter files). Version `2025-11-18`
    is updated in place by Microsoft and retires
    2027-05-20. The router needs no separate deployment of the models it picks,
    except Claude, which it cannot route for us: it speaks the OpenAI format
    only, so Claude is routed by `claude-auto` below instead.
  - The gateway's `Model` dimension says `model-router`, not the model that
    answered (that is in the response body). The cost mapping needs a router
    entry once its meters show in Cost Management; do not guess them.
- **`claude-auto`** is a model name of the Anthropic API, not a deployment.
  With the `claudeAuto` parameter set (`classifierModel`, `simpleModel`,
  `mediumModel`, `complexModel`, all deployments in the primary region) the
  Anthropic policy loads `apim_policies/ClaudeAuto_Fragment.xml` at the
  `<!-- __CLAUDE_AUTO__ -->` marker. When the request's `model` is
  `claude-auto` it:
  1. takes the last user message that has text (tool results are skipped, so
     the turns of one agent run are rated alike), cut to 2000 characters;
  2. sends it to the classifier model on the primary account with
     `send-request` (5 s timeout, direct to Foundry, so it does not pass
     through the gateway again and is not counted by the caller's token
     limit) and reads `simple`, `medium` or `complex`. The request sends no
     `temperature`: the 5.x Claude models refuse it (Microsoft Learn), and a
     refused classifier call would rate every request complex;
  3. rewrites `model` in the body, and sets `requestModel`, so the failover
     check, token metrics and the `Model` dimension see the real model.
  A classifier error, timeout or odd answer gives `complexModel` (the safe
  choice); `count_tokens` is not rated and uses `complexModel`. The response
  has `x-aifapim-routed-model` and `x-aifapim-route-tier`. The classifier's
  tokens are the `Claude Auto Classifier Tokens` metric (`Model` = the
  classifier). It is listed in `/catalog` as an Anthropic model (windows: the
  smallest of its three models), so OpenCode offers it through the Anthropic
  provider; every environment that deploys that catalog must set
  `claudeAuto`. The request body log keeps the body the client sent. It is a
  cost aid, not an access control: a request can word itself to be rated
  simple, and anyone can name a model directly. Switching models between
  turns loses the prompt cache. Not verified until the first dev run: that
  the expressions compile on the gateway (there is no local APIM), that
  Claude Code accepts the model name, and the classifier's latency.
- **`modelAliases`** (v2 only) sends requests of the Anthropic API for one
  model name to another deployment, `{ requested: deployment }`, so a model
  can be retired before every client has stopped naming it. The block
  replaces `<!-- __MODEL_ALIASES__ -->` after the request body log and before
  `claude-auto`. Only the request body changes: its `model`, and
  `temperature`, `top_p` and `top_k` are removed, because the 5.x Claude
  models answer them with HTTP 400. Failover is decided by the target
  (`aliasModel`): `requestModel`
  keeps the requested name, so the log, the usage trace and the token metrics
  show who still asks for the old one. Remove an entry when nobody does.
- **Image models** (Black Forest Labs FLUX, format `'Black Forest Labs'`)
  are deployed as `DataZoneStandard` so processing stays in the US data zone.
  `FLUX.2-pro` and `FLUX.1-Kontext-pro` create and edit images; `FLUX-1.1-pro`
  creates only. They live in `modelDeployments` like any other model, with
  these differences:
  - `capacity` is required (`modules/aif-deployments.bicep` has no default for
    formats other than OpenAI and Anthropic) and is counted in requests per
    minute, not tokens.
  - The `DataZoneStandard` quota is **one pool per subscription**, shared by
    both regions and by every Foundry account in it (prod, dev and others),
    like the `gpt-6-astra` pool. Check it with
    `az cognitiveservices usage list -l <region>`
    (`AIServices.DataZoneStandard.FLUX.2-pro` and so on) before choosing
    capacities, and keep the sum over all deployments at or below the limit.
  - They are served under `api-version=preview` and return base64 images.
    `FLUX-1.1-pro` and `FLUX.1-Kontext-pro` create through
    `POST /openai/v1/images/generations` (v1 API) only, and `FLUX.1-Kontext-pro`
    edits through `POST /deployments/{name}/images/edits` (root API, with
    `api-version=2025-04-01-preview`) only. `FLUX.2-pro` uses neither: it
    creates and edits on the provider route (see `black-forest-labs-api`
    above). The gateway also routes
    `POST /deployments/{name}/images/generations`, but Foundry answers 404 for
    FLUX there: every such call on prod in October and November 2026 got 404
    from the backend (`BackendResponseCode` 404 in `ApiManagementGatewayLogs`),
    and `examples/test-apim.py` used that path until 2026-11-16. The
    `images/edits` operations are local additions to the specs (upstream
    2024-10-21 has no edits).
  - Both inference policies skip the token limit and token metric policies
    when the path contains `/images/`, and emit an `Image Count` metric
    (value = images in the response `data`) in `<outbound>` instead. The v1
    policy reads `model` from a multipart body (edits) with the same
    `formFields` reader as the MAI policy, so a prompt that imitates a
    `model` part is not taken for it (verified on dev, 2026-11-14: such an
    edit was recorded as `gpt-image-2.5-flare`).
  - **Token quotas per caller, by tier** (`tokenQuotaTiers`, in millions of
    tokens so a bicep `int` stays inside 32 bits): the AOAI, v1 and Anthropic
    policies each hold the same two token-limit elements, with the counter key
    `day:` or `month:` followed by `usageId`, so one budget per caller covers
    all the LLM APIs. `apim_policies/QuotaTiers_Fragment.xml`, inserted at the
    `<!-- __QUOTA_TIER__ -->` marker of **all five** inference policies after
    `usageId` and before the request body log, sets `quotaTier` from `usageId`
    (the first match wins) and `quotaDay` and `quotaMonth`, which the two
    elements read in `token-quota` (policy expressions are allowed there). The
    tiers, in order: `blocked` (named value `aifapim-tier-blocked-manual`: 403
    from the fragment on every route, images and audio included), `restricted`,
    `heavy` and `premium` (named values `aifapim-tier-restricted`, `-heavy`,
    `-premium`), `agent` (`callerType` `app`: an app-only token through the
    open product), `beamline` (an id starting `svc-beamline-`), `service` (any
    other `svc-`) and `default`. A list is lower-case ids separated by commas,
    or `-` when empty (APIM keeps no empty named value); a match needs the
    commas on both sides, and the match ignores case. The lists are named
    values read when the request runs, so a change needs no deployment, and
    they are **not** made by Bicep (a deployment would reset them):
    `quota-tier.py init` in `aifapim-config` creates them with `-`, and
    its other commands edit them. A policy that names a missing named value
    fails to deploy, which fails safe. The limits come from `tokenQuotaTiers`
    (defaults: restricted 10 M/100 M, heavy 250 M/3,000 M, premium
    100 M/1,000 M, beamline 100 M/1,000 M, agent 100 M/1,000 M, service
    50 M/500 M, default
    50 M/500 M, lowered from 250 M/3,000 M); Bicep builds one
    `if (tier == ...)` line per tier into the fragment, with `return 1L`
    after them (a tier without a line would get one token, never no limit).
    Quota elements sit after the fragment and before the
    request body log (a refused request is not stored) and are skipped for
    images and audio. A used-up quota is a 403 (a 429 is the per-minute limit);
    `Global_Policy.xml` (v2 only) turns it into a readable JSON body that names
    the tier and its limits, after the security event is logged. A blocked key
    is answered by `return-response` in the fragment, which skips the outbound
    section, so it sends no security event (the gateway log shows the 403), but
    the fragment writes the usage trace first (`usageTrace`), because a keyless
    caller has no identity in the gateway log. A
    caller moving tier keeps the day's and the month's usage only if the counter
    key is the same, which it is (`day:`/`month:` + `usageId`); to be confirmed
    on dev. `modules/token-usage-alert.bicep` is the early warning (350 million
    weighted tokens in 24 hours). The usage the numbers come from is in
    `docs/quota-tiers-plan.md` in `aifapim-config`. Test the expressions with
    `tests/policy/caller-policy-test.ps1`. **Not verified until the dev run:**
    that `token-quota` accepts the `long` the expression returns, that
    `llm-token-limit` accepts an expression with a limit above 2,147,483,647,
    that a named value change applies without a deployment and how long it
    takes, and the text a blocked key and a refused quota show in Claude Code,
    opencode and Codex.
  - **Quota headers.** On the three LLM APIs, every response the quota was
    counted for carries `x-aifapim-quota-tier`, `x-aifapim-quota-day-limit`
    and `x-aifapim-quota-month-limit` (tokens; set in `<outbound>` when the
    inbound variable `quotaCounted` exists, so not on image or audio routes).
    Verified on v2 dev, 2026-12-27, on all three APIs, a streamed Anthropic
    response included, through Front Door. No token limit element sends a
    header of its own: the per-minute limit (10 million, never reached) no
    longer sends `consumed-tokens` and `remaining-tokens`, and
    `remaining-quota-tokens-header-name` on the quota elements sent nothing on
    dev, with `estimate-prompt-tokens` false (`APIM_V2_MIGRATION.md`) or true
    (2026-12-27, all three APIs; Microsoft says the estimate may be missing
    until usage nears the quota), so it is not used. A 403 for a used-up quota
    comes from `<on-error>` and has none of these headers; its body names the
    tier and limits. `GET /usage/me` (above) gives the used tokens.
  - **The tier lists are kept by a timer function** (`quotaSync`,
    `modules/quota-sync.bicep`; the code is `quota-sync-function/` in
    `aifapim-config`). It runs every 10 minutes as the user-assigned identity
    `id-quota-sync-<unique>`, which the module adopts by name (it was made first
    so that a tenant admin could grant it the Graph role
    `GroupMember.ReadBasic.All`, which Bicep cannot do), and makes the heavy and
    premium lists equal to the Entra groups. The module adds two custom roles
    with no `listValue`, so neither reads a secret value: a reader on the
    gateway (the sync reads all four lists) and a writer assigned only on the
    named values of `syncedTiers` (heavy and premium), so the function cannot
    write the blocked or restricted list. Add a tier to `syncedTiers` and to
    `quota-tiers.json` together. It also adds the function's host storage,
    reached over the public endpoint with shared keys off because the function
    has no virtual network integration (the request-log subnet has no route to
    Graph or ARM, and BNL policy denies public IP addresses), and an alert to
    the gateway's action group when no run has succeeded in an hour. One
    instance at most, so two syncs never overlap. A redeployment never writes
    the lists themselves. `quotaSync = false` only stops the template creating
    the function: a deployment never deletes it, so stop a running sync with
    `AzureWebJobs.quota_sync.Disabled=true` on the function app, or delete the
    app. Publish the code after the deployment, and pause the timer before a
    sync by hand: `aifapim-config` `AGENTS.md`, "Quota tiers".
  - **Image requests are limited per caller** (`imageRequestsPerMinute`,
    default 10 per minute), because the token limit does not cover them. The
    AOAI (paths with `/images/`), v1 (same), Black Forest Labs and MAI policies
    each run `rate-limit-by-key` with the counter key `images:` + `usageId`,
    so one counter per caller (subscription, or the token's object id for a
    keyless caller) is shared by every image route. Over the limit APIM
    answers 429 with `Retry-After`. It runs after `usageId` is set and before
    the request body log, so a refused request is neither sent nor stored.
    `tests/policy/caller-policy-test.ps1` checks the key and the position.
    Added after a security review of the open product (2026-11-14): without
    it one token holder could use all image capacity and run up charges.
  - They are not added to `model-catalog.json`: `/catalog` lists chat models
    with token windows only. Image models are in `/catalog/images`.
  - The other image models (`gpt-image-*`, `MAI-Image-*`, `FLUX.2-flex`) offer
    only `GlobalStandard`, which can process outside the US. The operator
    accepted that for image models on 2026-11-01, so `gpt-image-2.5-flare`,
    `gpt-image-2.5-sunburst`, `MAI-Image-2.6` and `MAI-Image-2.6-Flash` are
    deployed as `GlobalStandard`; the `/catalog/images` entry says `Global`.
    The `gpt-image-*` models use the OpenAI v1 image routes (they are in
    eastus2 only), the MAI models the `mai-image-api` (eastus only).
- **Speech-to-text models** (`gpt-transcribe`, `gpt-4o-transcribe`) are
  deployed in the eastus2 account only, so there is no failover. They take an
  audio file of up to 25 MB (Microsoft's quotas page says 20 MB; keep uploads
  under that) on the deployment route of the root API:
  `POST /deployments/{name}/audio/transcriptions?api-version=2025-04-01-preview`
  (no `/openai` prefix: that API has an empty path; `2024-10-21` works too).
  **The v1 route does not work**: `POST /openai/v1/audio/transcriptions`
  answers `DeploymentNotFound` for any model name, real or not, with
  `api-version=preview` or without, and `API version not supported` for
  `2025-04-01-preview` (dev, 2026-11-23). It is not in the v1 spec.
  `gpt-transcribe` offers only `GlobalStandard` (may process outside the US);
  `gpt-4o-transcribe` is `DataZoneStandard`. A capacity of c is c requests and
  c thousand tokens per minute (`properties.rateLimits` of the deployment; the
  quota in `az cognitiveservices usage list` is in the same units). Neither
  model returns timestamps or speaker labels: `gpt-4o-transcribe` answers
  `{"text", "usage": {"type": "tokens", ...}}` and `gpt-transcribe`
  `{"text", "languages", "usage": {"type": "duration", "seconds": N}}`. In the
  AOAI policy:
  - paths containing `/audio/` skip the token limit and token metric and emit
    an `Audio Count` metric (1 per 200 response, `Model` dimension = the
    deployment name) in `<outbound>`;
  - **audio is limited per caller** (`audioRequestsPerMinute`, default 10),
    with the counter key `audio:` + `usageId`, set before the request body log
    like the image limit;
  - **the request body log never stores audio**: for an audio path
    `RequestBodyLog_Fragment.xml` writes one text line,
    `audio upload not stored, content-length=N`, with content type
    `text/plain`; the caller, API and model are still in the blob metadata.
    The log is write-once, so audio of a meeting must not enter it.
  `tests/policy/caller-policy-test.ps1` checks the limit, its position and
  the request log expressions; `pixi run test-audio-dev` in `aifapim-config`
  checks the live route and the limit.
- **APIM authenticates to AI Foundry via system-assigned managed identity**
  (no API keys to backends). End-users authenticate to APIM via APIM
  subscription keys.
- **Private networking**: AI Foundry public access is disabled when a
  `subnetId` is provided. Three private DNS zones are required:
  `privatelink.openai.azure.com`,
  `privatelink.cognitiveservices.azure.com`,
  `privatelink.services.ai.azure.com`.
- **NSG lateral-traversal rule + private endpoint carve-out**: Both NSGs
  (`modules/network.bicep` for the APIM subnet, `modules/vnet.bicep` for all
  other subnets) include `Deny_Lateral_Outbound_VirtualNetwork` (priority 4096,
  `VirtualNetwork → VirtualNetwork Deny *`) to satisfy PSRule
  `Azure.NSG.LateralTraversal`. This rule also blocks APIM's outbound HTTPS to
  the AI Foundry private endpoint IPs (which fall under the `VirtualNetwork`
  service tag). The companion rule `Allow_Outbound_To_Private_Endpoints`
  (priority 300, `VirtualNetwork → VirtualNetwork Allow TCP 443`) carves out
  the specific path APIM needs. **Do not remove either rule without
  understanding the dependency** — removing the allow rule causes all backend
  requests to hang silently; removing the deny rule breaks PSRule compliance.
  The same pattern covers the rest of APIM's lateral traffic, each rule at a
  lower priority number than the deny: node-to-node cache (TCP 6381-6383, 310)
  and rate-limit counter sync (UDP 4290, 320), which matter once the service
  has more than one unit (Premium), and AMQP (TCP 5671-5672, 330) to the Event
  Hub private endpoint.
- **Event Hub**: `modules/event-hub.bicep` creates a namespace with local auth
  and public network access disabled (unless `allowedIps` is set, v2 only),
  reached only through a private endpoint
  (group `namespace`) in the `openai` subnet of `regions[0]` and registered in
  `privatelink.servicebus.windows.net`, linked to that VNet. Private endpoints
  need the Standard or Premium SKU. The namespace and the APIM Data Sender role
  are provisioned, but on Classic no APIM logger sends to it (only the
  Application Insights logger exists). On v2, `modules/security-events.bicep`
  adds an `azureEventHub` logger on the gateway identity and a service-level
  policy that writes one JSON event per request (no prompt text) after every
  response and in on-error.
- **Request body log** (`requestBodyLogging`, off by default): the built-in
  LLM log (`ApiManagementGatewayLlmLog`) drops the prompt of Anthropic requests
  whose `system` field is a list of blocks (measured 2026-10: a plain-string
  `system` is logged, a list is not, with or without `cache_control`; replies
  are still logged), which is what Claude Code and OpenCode send. When the
  switch is true, `apim_policies/RequestBodyLog_Fragment.xml` replaces the
  `<!-- __REQUEST_LOG__ -->` marker in `<inbound>` of the five inference
  policies. It writes the raw body of every POST to a write-once blob with
  `<send-one-way-request>` (managed identity, `If-None-Match: *`, fire and
  forget, name = request id = `CorrelationId`). `modules/request-log.bicep`
  builds the rest: the data storage account (private endpoint, shared-key
  access off, container-level time-based immutability, Hot to Cold at 7 days
  to Archive at 90, no delete; a zone redundant account (ZRS) has no Archive
  tier, so there the blobs stay in Cold), Event Grid `BlobCreated` to a queue on
  a host storage account, a Flex Consumption function app in a delegated subnet
  of `regions[0]`'s VNet (private subnet with no internet route, private
  endpoints for the host storage), an Azure Monitor private link scope with a
  private endpoint (`request-log-ampls.bicep`), and a separate
  `law-prompts-<unique>` workspace with the custom table `LlmRequestBody_CL`
  behind a data collection rule. The
  function code is in `aifapim-config` (`request-log/`), with its operator
  runbook. Things to know:
  - The immutability policy is created **unlocked**. Locking is irreversible
    and is a separate operator script. After locking, set
    `requestLogManageImmutabilityPolicy = false` so a redeploy does not try to
    rewrite the locked policy.
  - **The data account's network bypass must be `AzureServices`.** Creating
    the Event Grid subscription makes Event Grid configure storage
    notifications on the account, and with `bypass: None` the deployment
    fails with `NetworkAclsBypassAzureServicesNotPermitted` (the message
    shows up as a `listAccountSas` 400 inside "Storage Notification"). The
    default action stays `Deny`, so only the trusted-service path is opened,
    and shared-key access is off, so a trusted service still needs an Entra
    role. If a later run fails with a `keyToSign` error instead, shared-key
    access being off is the next suspect.
  - **No public IP addresses.** A BNL management-group policy ("Deny public
    IPs", `Not allowed resource types`) blocks
    `Microsoft.Network/publicIPAddresses`, so a NAT gateway cannot be used
    (the first dev deployment failed on it). The AIFAPIM VNets are not
    connected to the BNL hub, whose spoke route table sends `0.0.0.0/0` to a
    firewall in another subscription. The function therefore reaches the Logs
    Ingestion endpoint through an Azure Monitor private link scope (AMPLS).
  - The AMPLS private endpoint writes private records for the Azure Monitor
    names into four private DNS zones for every client of the `regions[0]`
    VNet, including the gateway's Application Insights logger. Both access
    modes are `Open`, so Azure Monitor resources outside the scope stay
    reachable publicly. The scope holds the collection endpoint, the prompts
    workspace, Application Insights and the main workspace. Use one scope per
    DNS: do not add a second AMPLS endpoint to this VNet.
  - The workspace copy is not isolated from subscription-level `Reader` (it
    includes `*/read`), Owner or Contributor. Only the blobs are protected by
    data-plane roles.
  - The gateway identity holds Storage Blob Data Contributor with an ABAC
    condition (`conditionVersion` 2.0) that removes the read, delete and move
    data actions. The control-plane `generateUserDelegationKey` action in that
    role cannot be restricted by a condition.
  - Flex Consumption rejects some site properties (`ftpsState`, `alwaysOn`).
    Keep `siteConfig` to `appSettings`, and do not set
    `FUNCTIONS_WORKER_RUNTIME` or the other deprecated settings.
  - The Flex Consumption subnet cannot also be used for service endpoints, so
    storage is reached through private endpoints, like AI Foundry.
  - The blob endpoint in the policy is substituted from
    `environment().suffixes.storage`; do not hard-code it. The marker and the
    `__REQUEST_LOG_*__` placeholders are replaced everywhere they appear, so
    keep them out of other comments.
  - A write failure never reaches the client (fire and forget). Watch
    `StorageBlobLogs` and the `verify.sh` reconciliation instead.
- **Custom TLS**: Certificates must be stored as **secrets** (not
  certificates) in Key Vault. The gateway reads them with its system-assigned
  identity (see "Hardening settings"), so a new instance is deployed without
  `apimGatewayHostName` first.
- **IP filtering**: All five inference policies share an inbound
  `<ip-filter action="allow">` block populated at deploy time from the
  `allowedClientIps` parameter in the bicepparam files. Entries may be bare
  IPv4 addresses or CIDR ranges (CIDR is expanded via
  `parseCidr().firstUsable`/`lastUsable`, so the network and broadcast
  addresses are excluded). Typical contents are your client network range plus
  any provider-side egress IPs you need to allow (for example, the Anthropic
  egress IPs needed for `/anthropic/*` traffic on Foundry). The policy XML
  files contain a sentinel `__ALLOWED_CLIENT_IPS__` token, not a live IP list
  — `aifapim.bicep` substitutes it during compilation.

## Module layout

```text
aifapim.bicep                           # Classic orchestrator (retired, not deployed again)
foundry.bicep                           # AI Foundry accounts and model deployments, no gateway and no network
aifapim.example.bicepparam              # Parameter template — copy to aifapim-<env>.bicepparam and customize
aifapimv2-network.bicep                 # v2 gateway stacks: virtual network (plan: APIM_V2_MIGRATION.md)
aifapimv2.bicep                         # v2 gateway stacks: Standard v2 gateway in front of the existing Foundry accounts
aifapim-managed.bicep                   # Managed compute models: ML workspace with a managed network (internet outbound, private inbound), one online endpoint per registry model, score role for the v2 gateway
model-catalog.example.json              # Example GET /catalog body loaded by the example parameter file
llm-token-usage-workbook.example.bicep  # Reference snapshot only — NOT deployed (canonical in aifapim-config)
modules/
  aif.bicep                     # AI Foundry account, optional private endpoint, model deployments, diagnostics
  aif-deployments.bicep         # Model deployments (sub-module; avoids race on account provisioning)
  api-management-private.bicep  # APIM instance, custom domains, CA certs
  api-management-v2.bicep       # APIM Standard v2 instance (aifapimv2.bicep): outbound integration subnet, custom domain
  foundry-private-endpoint.bicep # Private endpoint and DNS zone group for an existing Foundry account in another resource group
  front-door.bicep              # Front Door Premium over Private Link in front of the v2 gateway: endpoint, WAF allow-list, custom domain and certificate (aifapimv2.bicep)
  api.bicep                     # All five inference APIs, the catalog API, backends, product, diagnostics
  app-insights.bicep            # Application Insights
  cognitive-services-role.bicep # Cognitive Services / AI User RBAC for APIM system identity
  event-hub.bicep               # Event Hub namespace: private endpoint; public access only for an IP list; optional consumer group
  security-events.bicep         # v2: Event Hub logger and the service-level policy that writes one event per request
  keyvault-role.bicep           # Key Vault RBAC for the APIM system-assigned identity
  llm-latency-alerts.bicep      # Scheduled-query latency alerts on ApiManagementGatewayLogs
  log-analytics-workspace.bicep # Log Analytics workspace
  managed-endpoint.bicep        # Managed online endpoint and deployment of one registry model (aifapim-managed.bicep)
  ml-workspace-private-endpoint.bicep # Private endpoint and DNS zone group for the managed models workspace (aifapimv2.bicep managedWorkspace)
  network.bicep                 # APIM subnet (added to regions[0] vnet)
  private-dns-zone.bicep        # Private DNS zone (AI Foundry endpoints, Event Hub, request log storage)
  quota-sync.bicep              # v2: timer function that syncs the quota tier lists with the Entra groups (quotaSync): adopted identity, tier-list role, host storage, alert
  request-log.bicep             # Request body log wrapper (optional; requestBodyLogging)
  request-log-storage.bicep     #   WORM data storage account, lifecycle, blob private endpoint
  request-log-function.bicep    #   Loader function app, private subnet, host storage, Event Grid, roles
  request-log-ampls.bicep       #   Azure Monitor private link scope, private endpoint and DNS zones
  request-log-workspace.bicep   #   law-prompts workspace, LlmRequestBody_CL table, DCE and DCR
  storage-private-endpoint.bicep # Private endpoint + DNS zone group for a storage account
  vnet.bicep                    # Virtual network
apim_policies/                  # APIM policy XML (loaded inline via loadTextContent)
                                #   RequestBodyLog_Fragment.xml  (inserted into the five inference policies)
                                #   QuotaTiers_Fragment.xml  (the caller's quota tier and limits; inserted into the five inference policies)
                                #   BlackForestLabs_Policy-...MultiRegion.xml  (FLUX.2-pro provider route)
                                #   MAI_Image_Policy-...Retry.xml  (MAI image routes; one backend)
                                #   Catalog_Policy.xml  (return-response; no backend)
                                #   Usage_Policy.xml  (GET /usage/me: tier, limits, usage and cost from Log Analytics; v2 only)
api_definitions/                # OpenAPI specs (loaded inline via loadTextContent):
                                #   AzureOpenAI_inference_2024-10-21.yaml  (root API; vendored from azure-rest-api-specs)
                                #   AzureOpenAI_v1_Messages_OpenAPI.json   (v1 Messages API)
                                #   AzureAnthropic_OpenAPI.json            (Anthropic Messages API)
                                #   BlackForestLabs_OpenAPI.json           (POST /flux-2-pro; Black Forest Labs route)
                                #   MAI_Image_OpenAPI.json                 (POST /images/generations and /images/edits)
                                #   Catalog_OpenAPI.json                   (GET /catalog, /catalog/images, /catalog/embeddings and /catalog/transcriptions; static model lists)
                                #   Usage_OpenAPI.json                     (GET /usage/me; the caller's quota, usage and cost)
```

## Policies and API specs are loaded inline

`aifapim.bicep` uses `loadTextContent(...)` to embed policy XML and OpenAPI
specs at compile time. Editing a file in `apim_policies/` or `api_definitions/`
requires a new `az deployment group create` to take effect — there is no live
reload.

The same applies to `llm-token-usage-workbook.bicep`: the workbook JSON is
built inline from `var workbookContent` and embedded as `serializedData`.
Workbook deploys are **in-place upserts** keyed by
`guid(resourceGroup().id, workbookDisplayName)`, so the workbook resource GUID
and Azure Portal URL/bookmarks are preserved across redeploys. Any change to
the embedded queries, parameters, or display elements requires a fresh
`az deployment group create -f llm-token-usage-workbook.bicep …` per
environment — there is no auto-propagation from a `git pull` until you
redeploy.

Historical gotcha (2026-06): commit `b0c4b86` fixed the workbook to scope
queries at the Log Analytics workspace
(`microsoft.operationalinsights/workspaces` + `crossComponentResources`)
instead of the App Insights component, but the fix was deployed to dev only.
Prod's portal-rendered workbook stayed stuck on the pre-fix
`microsoft.insights/components` scope which cannot resolve `AppMetrics`,
producing
`'where' operator: Failed to resolve table or column expression named 'AppMetrics'`
on every tile. Diagnose by REST-GETting
`https://management.azure.com/.../workbooks/{guid}?api-version=2023-06-01&canFetchContent=true`
and inspecting
`properties.serializedData.items[*].content.{resourceType,crossComponentResources}`.
Fix: redeploy via the command in the "Workbook only" section above.

All the OpenAPI specs are embedded from local files in `api_definitions/`.
The Azure OpenAI data-plane inference spec is a vendored copy of the upstream
stable `2024-10-21/inference.yaml` from the Azure REST API specs repo, pinned
locally for deterministic deploys (deploys no longer depend on github.com being
reachable). The local copy is augmented with `/models` and `/models/{model_id}`
listing operations, which are not part of the upstream data-plane spec.

### Refreshing the vendored AOAI spec

To pull a newer upstream `inference.yaml`:

```bash
curl -sS -o api_definitions/AzureOpenAI_inference_2024-10-21.yaml \
  https://raw.githubusercontent.com/Azure/azure-rest-api-specs/refs/heads/main/specification/cognitiveservices/data-plane/AzureOpenAI/inference/stable/2024-10-21/inference.yaml
```

Then re-apply the local changes (none of them is in upstream) and redeploy:
the `/models`, `/models/{model_id}` and `images/edits` path additions, and
the security schemes. Upstream declares Azure's `api-key` header and an OAuth
flow; every spec in `api_definitions/` must declare the gateway's instead,
`apiKeyHeader` (the `x-api-key` header) and `entraToken` (HTTP bearer), at the
top level. `tests/policy/caller-policy-test.ps1` fails when a spec declares any
other scheme. Diff against the previous version before committing to confirm
no unexpected upstream operation changes.

## Developer SKU ServiceLocked race

On Developer SKU APIM (`apiManagementSku = 'Developer'`, single unit, no
redundancy) every `az deployment group create` triggers a service-level
mutation, and the single-instance service transitions while child writes
land. With unserialized fan-out across the ~19 child resources in
`modules/api.bicep` (backends, five APIs, five policies, five per-API
diagnostics, service diagnostic, product, five product/api links), ARM
deterministically fails the `api-management` nested deployment with
`ServiceLocked: The API Service apim-<unique> is transitioning at this
time`. The service itself is healthy (`provisioningState: Succeeded`)
between attempts, so retrying without a fix loops forever.

Two interventions in this repo prevent the race:

1. **Service-level property pinning** in
   `modules/api-management-private.bicep`. `publicNetworkAccess: 'Enabled'`
   and `legacyPortalStatus: 'Disabled'` are set explicitly so ARM does not
   force-mutate them on every deploy. They match the platform-default live
   state on External-VNet Developer SKU. `natGatewayState` is intentionally
   left omitted: its live value is the read-only `Unsupported` state on
   Developer SKU and supplying it as input risks rejection. The residual
   one-property service diff (if any) is absorbed by intervention #2.
2. **Linear `dependsOn` serialization** in `modules/api.bicep`. Every child
   resource is chained so backends → APIs → policies → diagnostics →
   product → product/api links land sequentially, not in parallel. The
   chain is documented inline at each resource. The edges that serialize
   the writes are the ones between sibling resources; a `parent:` already
   adds an implicit dependency on the parent, so listing the parent again
   in `dependsOn` (which the bicep linter flags) adds no ordering and is
   left out. Do NOT remove the sibling edges without a replacement
   serialization strategy.

Tradeoff: deploys are slower (sequential child writes against a single
APIM unit) in exchange for determinism. On Standard/Premium tiers with
multi-unit redundancy this race does not occur and the chaining is a
no-op cost-wise; the pinning is also harmless on those tiers.

## Hardening settings (after Azure advisory MZK9-GH0, 2026-11)

- **Direct management access is pinned off**
  (`modules/api-management-private.bicep`): `tenant/access` and
  `tenant/gitAccess` with `enabled: false`. They were off live; the template
  now keeps them off. They are written after the service diagnostic, one after
  the other, for the ServiceLocked reason above. **Not verified before the
  first dev deploy:** that the PUT is accepted for both names and does not
  regenerate their keys.
- **The logger's identity is one plain named value** (`ai-logger-identity` =
  `systemAssigned`). APIM used to write a new secret `Logger-Credentials--<id>`
  on every deployment that wrote the logger (51 on prod, 88 on dev, each only
  the word `systemAssigned`). After the deploy,
  `aifapim-config/cleanup-logger-named-values.py` deletes the old ones. **Not
  verified before the first dev deploy:** that APIM keeps
  `{{ai-logger-identity}}` as it is and writes no new `Logger-Credentials--*`;
  deploy twice and count.
- **The hostnames read their certificates from Key Vault with the
  system-assigned identity only** (a Key Vault firewall needs it, and the
  certificate fetch arrives from an Azure platform address, so the firewall
  admits it as a trusted service). The role is scoped to the one secret
  (`gatewayKeyVaultSecretName`, role name GUID includes it), so a gateway cannot
  read another gateway's certificate; verified 2026-11-26 on dev and prod (a
  `SecretGet` 200 more than 15 minutes after the vault-wide role was deleted;
  Key Vault caches role changes for up to about 10 minutes). Changing a role's
  scope makes a new assignment and leaves the old one: delete it by hand. The
  role is written after APIM exists
  (`kvAccessSystem`), so a **new** instance cannot start with custom hostnames:
  deploy it without `apimGatewayHostName` first, then add the hostname. The
  user-assigned identity (`id-<apim>`) was removed in 2026-11 (its vault role
  went on 2026-11-26, after the audit log showed no read by it since the
  switch; the identity was detached with a service update and deleted).
- **`lockResourceGroup`** puts a CanNotDelete lock on the resource group (prod
  only). Updates, key regeneration and deployments work; deleting anything in
  the group (a subscription, a named value, a model deployment, a blob
  container) needs the lock removed first and added again. ARM stops pruning
  the deployment history in a locked group, so check it now and then (`az
  deployment group list -g <rg> --query 'length(@)'`; the limit is 800).
- **The APIM workspace keeps 365 days**
  (`modules/log-analytics-workspace.bicep`, default `retentionInDays`; it was
  90). It holds the gateway, LLM and App Insights tables. The request-log
  prompts workspace is separate and keeps its own, much longer table retention.
- **`gatewayInboundSources`** (default empty = the whole Internet) lets only
  those sources reach the gateway at the network level: the two client rules of
  the APIM subnet's network security group (80 and 443). The ip-filter policy
  still refuses the rest, but the traffic no longer reaches the gateway or
  `ApiManagementGatewayLogs`; use NSG flow logs to see it. It is its own list
  and not derived from `allowedClientIps`, because a security rule refuses
  overlapping entries (`OverlappingSubnetsNotPermittedInSecurityRule`): dev's
  `allowedClientIps` has `130.199.137.0/28` and the single addresses `.0` and
  `.15` that the policy needs, and Bicep cannot test whether an address is
  inside a range. Keep it equal to the callers in `allowedClientIps`. Dev
  first. For prod, confirm the list holds every Hermes address first: a missing
  one is an outage for that caller. Undo: set it to `[]` and redeploy.
- **Gateway certificates** (re-issued 2026-11-26) come from the
  `ansible-aifapim-gateway-certs` playbook, not from this repo: four vault
  certificates (`aifapim`, `aifapim-dev`, `aifapimv2`, `aifapimv2-dev`, the
  first label of the host), RSA 4096 on the SSL.com RSA chain, with the
  intermediate in the PFX (Front Door accepts only RSA, and needs the
  intermediate). The Classic
  gateways read the secret without a version, so a new version needs no deploy,
  but APIM picks it up on its own schedule (no SLA on Developer); **Sync
  certificates** in the portal does it at once as a service update of up to 45
  minutes. Old certificates were not revoked. Details in
  `~/Projects/docs/apim-advisory-response.md`.

## Token usage analytics quirks (verified on Developer SKU)

- **Anthropic completion tokens are always 0 in BOTH
  `AppMetrics.Completion Tokens` AND
  `ApiManagementGatewayLlmLog.CompletionTokens`** — streaming and
  non-streaming alike. APIM's classic-tier LLM diagnostic does not parse
  `usage.output_tokens` from Anthropic Messages API responses. The Anthropic
  policy XML
  (`apim_policies/Anthropic_Policy-Managed_Identity_with_Retry_MultiRegion.xml`)
  compensates with an `<outbound>` `<emit-metric>` block that reads
  `usage.output_tokens` from the response body and emits an
  `Anthropic Completion Tokens` custom metric (namespace = the configured
  `apimProductName`).
- **Changed 2026-09-18:** APIM fills the native `Completion Tokens` for
  Anthropic as well, streaming included; the dashboard and the token usage
  alert use it and leave `Anthropic Completion Tokens` out, so output is not
  counted twice. The two notes here describe the time before.
- **Anthropic streaming completion tokens remain unmeasurable**. The
  `<outbound>` `<emit-metric>` block is gated on a `requestIsStream` flag
  captured in `<inbound>`; SSE-streamed responses cannot be parsed as a single
  JSON object via `context.Response.Body.As<JObject>()`. Streaming Anthropic
  rows in the workbook show `Completion = 0`. No workaround on classic-tier
  APIM.
- **Anthropic streaming `ModelName` is always empty in `LlmLog`**. Use
  `DeploymentName` from the same row or `Properties.Model` from `AppMetrics`
  (the `<llm-emit-token-metric>` policy on the Anthropic API extracts the
  model from the request body and emits it as a dimension).
- **Anthropic prompts are mostly missing from `ApiManagementGatewayLlmLog`**:
  when `system` is a list of content blocks (Claude Code, OpenCode) the row has
  a response but an empty `RequestMessages`. Replies are fine. Use the request
  body log (above) when prompts are needed.
- Custom policy metrics (`<llm-emit-token-metric>` dimensions and the explicit
  `Anthropic Completion Tokens` emit) all land in `AppMetrics` under the
  namespace given by `apimProductName` (substituted into the policy XML at
  deploy time via the `__METRIC_NAMESPACE__` sentinel).
- These are Developer SKU (classic tier) limitations; v2 tiers may differ.

## Foundry diagnostics

Each `Microsoft.CognitiveServices/accounts` (AI Foundry) account sends
`Audit`, `AzureOpenAIRequestUsage`, and `AllMetrics` to the in-stack Log
Analytics workspace (`law-${unique}`) by default. This provides Foundry-side
observability that is independent of APIM — useful for traffic that bypasses
the gateway (e.g., Entra-ID-authenticated direct callers, internal Foundry
portal usage) and for management-plane audit. The verbose `RequestResponse`
(full request/response bodies) and `Trace` (internal traces) categories are
off by default; flip them on per-deployment via the bicep params
`aifDiagnosticsEnableRequestResponse=true` and
`aifDiagnosticsEnableTrace=true` when troubleshooting.

Foundry logs land in the `AzureDiagnostics` table — distinct from the
APIM-managed `ApiManagementGatewayLogs` / `ApiManagementGatewayLlmLog` /
`AppMetrics` tables — and can be queried with:

```kusto
AzureDiagnostics
| where TimeGenerated > ago(1h)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES"
| summarize count() by Category, Resource, OperationName
```

## OpenCode configuration

`examples/opencode.json` is a ready-to-use OpenCode config. The two providers
(`aifapim-openapi`, `aifapim-anthropic`) read `AIFAPIM_HOST` and
`AIFAPIM_API_KEY` from the environment. The `apiKey` field in the config is
intentionally set to `"dummy"` — authentication is via the `x-api-key` header.

```bash
export AIFAPIM_HOST=<gateway-hostname>
export AIFAPIM_API_KEY=<subscription-key>
cp examples/opencode.json opencode.json
opencode
```

Note: the `aifapim-openapi` provider's `baseURL` points at
`https://{AIFAPIM_HOST}/openai/v1`, which only exposes the OpenAI **Responses
API** (`POST /v1/responses`) — Chat Completions is not proxied at that path.
Verified empirically against opencode 1.14.41 + bundled `@ai-sdk/openai`:
requests route to `POST /openai/v1/responses` (HTTP 200), not
`/v1/chat/completions` (which would 404), for both AI-SDK-known model ids
(e.g. `gpt-4.1-mini`) and custom deployment names
(e.g. `my-custom-deployment-name`). If a future opencode/AI-SDK upgrade ever
falls back to `/v1/chat/completions`, switch the `aifapim-openapi` provider to
`"npm": "@ai-sdk/openai-compatible"` or pin a known-good `@ai-sdk/openai`
version.

## Resource naming

All shared resources use a deterministic suffix:
`uniqueString(resourceGroup().id, subscription().id)`. The APIM service name
is `apim-<unique>`. Any out-of-tree subscription provisioning must target the
same resource group so it can resolve the APIM service by this naming pattern.

## Verification via examples/test-apim.py

There is no automated test suite, and CI does not deploy or call the gateway
(it only lints and runs PSRule). Post-deploy verification is driven by a
single smoke-test script: `examples/test-apim.py`.

`examples/test-apim.py` exercises every public API surface using a
subscription key from `AIFAPIM_API_KEY`:

- root API: `client.chat.completions.create` against
  `{endpoint}/deployments/{deployment}` (classic AOAI)
- v1 Messages API: `client.responses.create` against
  `{endpoint}/openai/v1/`
- Anthropic API: `client.messages.create` against `{endpoint}/anthropic`

Reads `AIFAPIM_HOST` and `AIFAPIM_API_KEY` from the environment; raises
`KeyError` if either is unset. Set them to your dev or prod gateway hostname
and a valid subscription key before running. No assertions — visual inspection
of output is the success criterion.

### Running it

The preferred invocation uses the bundled pixi environment
(`examples/pixi.toml`), which pins `openai`, `anthropic`, and `rich` from
conda-forge and exposes a single `example` task:

```bash
export AIFAPIM_HOST=<gateway-hostname>
export AIFAPIM_API_KEY=<subscription-key>
cd examples && pixi run example
# or, from the repo root:
#   pixi run --manifest-path examples/pixi.toml example
```

Or with any Python that has `openai` and `anthropic` installed:

```bash
export AIFAPIM_HOST=<gateway-hostname>
export AIFAPIM_API_KEY=<subscription-key>
python examples/test-apim.py
```

### Standard post-deploy verification workflow

1. Confirm `az deployment group create … --parameters aifapim-<env>.bicepparam`
   returned `Succeeded`.
2. Pick deployment names that actually exist in your environment's parameter
   file — the model list changes over time:

   ```bash
   grep -E "^\s+name:" aifapim-<env>.bicepparam
   ```

3. Update the `__main__` block in `examples/test-apim.py` if the hard-coded
   model names are stale, then:

   ```bash
   export AIFAPIM_HOST=<your-dev-gateway>
   export AIFAPIM_API_KEY=<dev-subscription-key>
   cd examples && pixi run example
   # alternative without pixi:
   #   python examples/test-apim.py
   ```

   Every `run_chat`, `run_chat_v1`, `run_anthropic`, and `run_embedding_v1`
   call should print a coherent answer (or, for embeddings, a vector dimension
   and prompt-token count). The `run_flux2` and `run_image_v1` calls write the
   generated and edited images to a temporary directory and print each path
   and size.
4. Smoke-test the `/models` listing routes added to the inference APIs and
   the new `/catalog` endpoint:

   ```bash
   curl -sS "https://$AIFAPIM_HOST/openai/v1/models" \
     -H "x-api-key: $AIFAPIM_API_KEY" | jq '.data[].id'
   curl -sS "https://$AIFAPIM_HOST/models?api-version=2024-10-21" \
     -H "x-api-key: $AIFAPIM_API_KEY" | jq '.data[].id'

   # Catalog endpoint — use a key scoped to the aifapim-catalog product.
   # Issue the key first: see aifapim-config/catalog-key.sh.
   export CATALOG_KEY=<catalog-product-key>
   curl -sS "https://$AIFAPIM_HOST/catalog/chat" \
     -H "x-api-key: $CATALOG_KEY" | jq '.[].id'

   # Verify the catalog key cannot call inference (must return 401):
   curl -sS "https://$AIFAPIM_HOST/openai/v1/models" \
     -H "x-api-key: $CATALOG_KEY"

   # v2: the caller's own quota and usage, and the quota headers of a model call
   curl -sS "https://$AIFAPIM_HOST/usage/me" -H "x-api-key: $AIFAPIM_API_KEY" | jq
   curl -sS -D - -o /dev/null "https://$AIFAPIM_HOST/openai/v1/responses" \
     -H "x-api-key: $AIFAPIM_API_KEY" -H 'Content-Type: application/json' \
     -d '{"model":"gpt-4.1-mini","input":"hi"}' | grep -i '^x-aifapim-quota'
   ```

   `/usage/me` must return 200 with the key's tier and limits and a number
   (not null) in `day.used`; null means the Log Analytics query failed.
   The inference listing routes must return 200 with a non-empty `data` array.
   `/catalog/chat` (and the deprecated `/catalog`) must return 200 with a
   non-empty JSON array of model objects.
   The catalog key against any inference route must return 401 (not 403 —
   the key is valid but not in the inference product's subscription list).
   Foundry intentionally does not proxy `/anthropic/v1/models` (returns 404
   `api_not_supported`) — do not test that route.
5. Tail `ApiManagementGatewayLogs` in Log Analytics (workspace `law-<unique>`)
   for the last 15 minutes and confirm no unexpected 4xx/5xx:

   ```kusto
   ApiManagementGatewayLogs
   | where TimeGenerated > ago(15m)
   | where ResponseCode >= 400
   | project TimeGenerated, ApiId, OperationId, Method, Url, ResponseCode, BackendResponseCode
   | order by TimeGenerated desc
   ```

Failure of any of the above is a no-go for promotion to prod. Re-running
`examples/test-apim.py` with `AIFAPIM_HOST=<your-prod-gateway>` and a prod
subscription key constitutes the prod smoke test.
