# Compiles the real expressions of the open product policy (Product_EntraOpen_Policy.xml), the
# usageId / usageName variables of the inference policies and the usage trace fragment against a
# fake APIM context, and checks them with hand-made (unsigned) tokens: which tokens are treated
# as service principals, which object id, name and client the caller gets, and how a keyed or a
# keyless request is named, and the GET /usage/me policy. It also checks the policy files statically: that no inference policy
# reads context.Subscription outside the two usageId / usageName variables, and that no policy
# uses a Regex member APIM does not allow, and that every API spec in api_definitions declares the
# gateway's credentials (the x-api-key header or an Entra bearer token) and nothing else.
# It needs PowerShell 7 (pwsh), which has the C# compiler and Newtonsoft.Json. It does not run
# APIM, so APIM's own limits on allowed types, and validate-azure-ad-token itself, are not
# checked here: the tokens are not signed and are never validated.
#
#   pwsh -NoProfile -File tests/policy/caller-policy-test.ps1
#
# Exit status 1 when a check fails.
param(
    [string]$PolicyDir = (Join-Path $PSScriptRoot '../../apim_policies')
)
$WarningPreference = 'SilentlyContinue'
$ErrorActionPreference = 'Stop'
$bad = 0
function Check($ok, $what) {
    if (-not $ok) { $script:bad++ }
    '{0,-6} {1}' -f $(if ($ok) { 'OK' } else { 'WRONG' }), $what
}

# ---- static checks -------------------------------------------------------------------------
$allowedRegex = @('IsMatch', 'Match', 'Matches', 'Replace', 'Unescape', 'Split')
foreach ($file in Get-ChildItem -Path $PolicyDir -Filter '*.xml') {
    $text = Get-Content -Raw $file.FullName
    foreach ($m in [regex]::Matches($text, 'RegularExpressions\.Regex\.(\w+)')) {
        Check ($allowedRegex -contains $m.Groups[1].Value) ('{0}: Regex.{1} is an APIM-allowed member' -f $file.Name, $m.Groups[1].Value)
    }
}
$inference = @(
    'AOAI_Policy-Managed_Identity_with_Retry_MultiRegion.xml',
    'OpenAIv1Messages_Policy-Managed_Identity_with_Retry_MultiRegion.xml',
    'Anthropic_Policy-Managed_Identity_with_Retry_MultiRegion.xml',
    'BlackForestLabs_Policy-Managed_Identity_with_Retry_MultiRegion.xml',
    'MAI_Image_Policy-Managed_Identity_with_Retry.xml'
)
foreach ($name in $inference + @('ClaudeAuto_Fragment.xml', 'RequestBodyLog_Fragment.xml', 'UsageTrace_Fragment.xml')) {
    $text = Get-Content -Raw (Join-Path $PolicyDir $name)
    # Only the usageId and usageName variables may read the subscription; without a key it is null.
    $reads = [regex]::Matches($text, 'context\.Subscription\.(Id|Name)').Count
    $allowed = if ($inference -contains $name) { 2 } else { 0 }
    Check ($reads -eq $allowed) ('{0}: reads context.Subscription.Id/Name {1} time(s), expected {2}' -f $name, $reads, $allowed)
}
foreach ($name in $inference) {
    $text = Get-Content -Raw (Join-Path $PolicyDir $name)
    $first = $text.IndexOf('name="usageId"')
    $use = $text.IndexOf('GetValueOrDefault(&quot;usageId&quot;')
    Check (($first -ge 0) -and ($use -gt $first)) ('{0}: usageId is set before it is read' -f $name)
    $base = $text.IndexOf('<base />')
    Check (($base -ge 0) -and ($first -gt $base)) ('{0}: usageId is set after the first <base /> (the product policy has run)' -f $name)
}
# Every image route limits requests per caller with one shared counter, set from usageId and
# placed before the request body log, so a refused request is neither sent nor stored.
$imageLimitKey = 'counter-key="@(&quot;images:&quot; + (string)context.Variables.GetValueOrDefault(&quot;usageId&quot;, &quot;&quot;))"'
foreach ($name in $inference) {
    $text = Get-Content -Raw (Join-Path $PolicyDir $name)
    $limits = [regex]::Matches($text, '<rate-limit-by-key [^>]*>')
    if ($name -like 'Anthropic*') {
        Check ($limits.Count -eq 0) ('{0}: no image request limit (no image routes)' -f $name)
        continue
    }
    # The AOAI policy (the deployment routes) also limits audio transcription requests, with their own counter.
    $audio = $name -like 'AOAI*'
    Check (($limits.Count -eq $(if ($audio) { 2 } else { 1 })) -and $limits[0].Value.Contains($imageLimitKey) -and $limits[0].Value.Contains('calls="__IMAGE_REQUESTS_PER_MINUTE__"')) ('{0}: image request limit, keyed images:usageId' -f $name)
    $at = $text.IndexOf('<rate-limit-by-key')
    Check (($at -gt $text.IndexOf('name="usageId"')) -and ($at -lt $text.IndexOf('<!-- __REQUEST_LOG__ -->'))) ('{0}: image limit is after usageId and before the request log' -f $name)
    if ($audio) {
        $audioKey = 'counter-key="@(&quot;audio:&quot; + (string)context.Variables.GetValueOrDefault(&quot;usageId&quot;, &quot;&quot;))"'
        Check ($limits[1].Value.Contains($audioKey) -and $limits[1].Value.Contains('calls="__AUDIO_REQUESTS_PER_MINUTE__"')) ('{0}: audio request limit, keyed audio:usageId' -f $name)
        $at = $text.LastIndexOf('<rate-limit-by-key')
        Check (($at -gt $text.IndexOf('name="usageId"')) -and ($at -lt $text.IndexOf('<!-- __REQUEST_LOG__ -->'))) ('{0}: audio limit is after usageId and before the request log' -f $name)
        Check ($text.Contains('name="isAudioRequest"') -and $text.Contains('name="Audio Count"')) ('{0}: skips the token limit for audio and counts audio requests' -f $name)
    }
}
# The three LLM policies hold one daily and one monthly token quota per caller, with the same
# counter keys so the budget is shared across the APIs and the limit of the caller's tier read from
# quotaDay and quotaMonth, placed after the tier fragment and before the request log, so a refused
# request is not stored.
foreach ($name in $inference | Where-Object { $_ -match '^(AOAI|OpenAIv1|Anthropic)' }) {
    $text = Get-Content -Raw (Join-Path $PolicyDir $name)
    $day = $text.IndexOf('counter-key="@(&quot;day:&quot; + (string)context.Variables.GetValueOrDefault(&quot;usageId&quot;, &quot;&quot;))" token-quota="@((long)context.Variables[&quot;quotaDay&quot;])" token-quota-period="Daily"')
    $month = $text.IndexOf('counter-key="@(&quot;month:&quot; + (string)context.Variables.GetValueOrDefault(&quot;usageId&quot;, &quot;&quot;))" token-quota="@((long)context.Variables[&quot;quotaMonth&quot;])" token-quota-period="Monthly"')
    $log = $text.IndexOf('<!-- __REQUEST_LOG__ -->')
    $tier = $text.IndexOf('<!-- __QUOTA_TIER__ -->')
    Check (($tier -gt $text.IndexOf('name="usageId"')) -and ($day -gt $tier) -and ($month -gt $day) -and ($month -lt $log)) ('{0}: daily and monthly token quota of the caller''s tier, keyed day:usageId and month:usageId, after the tier and before the request log' -f $name)
}
# Every inference policy runs the tier fragment once (a blocked key is refused on every route), after
# usageId is set and before the request log.
foreach ($name in $inference) {
    $text = Get-Content -Raw (Join-Path $PolicyDir $name)
    $tier = $text.IndexOf('<!-- __QUOTA_TIER__ -->')
    Check (([regex]::Matches($text, '__QUOTA_TIER__').Count -eq 1) -and ($tier -gt $text.IndexOf('name="usageId"')) -and ($tier -lt $text.IndexOf('<!-- __REQUEST_LOG__ -->'))) ('{0}: the quota tier fragment is inserted once, after usageId and before the request log' -f $name)
}
# The quota headers: outbound adds the tier and the two limits wherever the quota was counted. No
# limit element sends a header: remaining-quota-tokens-header-name sent none on dev, and the
# per-minute limit (set so high that it never applies) counts nothing useful.
foreach ($name in $inference | Where-Object { $_ -match '^(AOAI|OpenAIv1|Anthropic)' }) {
    $text = Get-Content -Raw (Join-Path $PolicyDir $name)
    $counted = $text.IndexOf('<set-variable name="quotaCounted" value="@(true)" />')
    Check (($counted -gt $text.IndexOf('token-quota-period="Monthly"')) -and ($counted -lt $text.IndexOf('<!-- __REQUEST_LOG__ -->'))) ('{0}: quotaCounted is set right after the quota limits' -f $name)
    [xml]$x = $text
    $when = $x.SelectSingleNode('//outbound/choose/when[contains(@condition, "quotaCounted")]')
    $names = @($when.SelectNodes('set-header') | ForEach-Object { $_.name }) -join ','
    Check ($names -eq 'x-aifapim-quota-tier,x-aifapim-quota-day-limit,x-aifapim-quota-month-limit') ('{0}: outbound sends the tier and the limits when the quota was counted' -f $name)
    Check (-not ($text -match '-header-name=')) ('{0}: no token limit sends a header of its own' -f $name)
}
# GET /usage/me names the caller like the inference policies, runs the tier fragment once (a blocked
# caller is refused), then limits calls per caller, all before Log Analytics is asked.
$usageText = Get-Content -Raw (Join-Path $PolicyDir 'Usage_Policy.xml')
Check ([regex]::Matches($usageText, 'context\.Subscription\.(Id|Name)').Count -eq 2) 'Usage_Policy.xml: reads context.Subscription.Id/Name only for usageId and usageName'
$uId = $usageText.IndexOf('name="usageId"'); $uTier = $usageText.IndexOf('<!-- __QUOTA_TIER__ -->'); $uLimit = $usageText.IndexOf('<rate-limit-by-key'); $uQuery = $usageText.IndexOf('<send-request')
Check (($usageText.IndexOf('<base />') -lt $uId) -and ($uId -lt $uTier) -and ($uTier -lt $uLimit) -and ($uLimit -lt $uQuery)) 'Usage_Policy.xml: product policy, usageId, tier fragment, rate limit, then the query'
Check ([regex]::Matches($usageText, '__QUOTA_TIER__').Count -eq 1) 'Usage_Policy.xml: the quota tier fragment is inserted once'
foreach ($v in @('usageId', 'usageName')) {
    $line = { param($s) [regex]::Match($s, '<set-variable name="' + $v + '" value="[^"]*" />').Value }
    $u = & $line $usageText
    $same = @($inference | ForEach-Object { & $line (Get-Content -Raw (Join-Path $PolicyDir $_)) } | Where-Object { $_ -ne $u }).Count -eq 0
    Check (($u.Length -gt 0) -and $same) ('Usage_Policy.xml: {0} is the same expression as in the five inference policies' -f $v)
}
$usageKey = 'key="@(&quot;usage:&quot; + (string)context.Variables[&quot;usageId&quot;] + &quot;:&quot; + ((DateTime)context.Variables[&quot;usagePeriod&quot;]).ToString(&quot;yyyy-MM-dd&quot;))"'
Check (([regex]::Matches($usageText, [regex]::Escape($usageKey)).Count -eq 2) -and $usageText.Contains('<cache-lookup-value ' + $usageKey) -and $usageText.Contains('<cache-store-value ' + $usageKey)) 'Usage_Policy.xml: the cache is keyed by the caller and the UTC day, the same key for lookup and store'
Check ($usageText.IndexOf('name="usagePeriod"') -lt $usageText.IndexOf('<cache-lookup-value')) 'Usage_Policy.xml: the period is fixed before the cache is read'
Check ($usageText.Contains('<rate-limit-by-key calls="10" renewal-period="60" counter-key="@(&quot;usage:&quot; + (string)context.Variables.GetValueOrDefault(&quot;usageId&quot;, &quot;&quot;))" />')) 'Usage_Policy.xml: 10 calls a minute per caller, keyed usage:usageId'
$usageComments = ([regex]::Matches($usageText.Replace('<!-- __QUOTA_TIER__ -->', ''), '<!--[\s\S]*?-->') | ForEach-Object { $_.Value }) -join "`n"
Check (-not ($usageComments -match '__[A-Z_]+__')) 'Usage_Policy.xml: no placeholder in a comment other than the tier marker'
$v2Text = Get-Content -Raw (Join-Path $PolicyDir '../aifapimv2.bicep')
Check ($v2Text.Contains("'__USAGE_WORKSPACE_ID__', logAnalyticsWorkspace.outputs.customerId") -and $v2Text.Contains("quotaTierMarker, quotaTiersXml), '__USAGE_WORKSPACE_ID__'")) 'aifapimv2.bicep fills in the tier fragment and the workspace in the usage policy'
Check (([regex]::Matches($usageText, '__USAGE_PRICES__').Count -eq 1) -and $v2Text.Contains("'__USAGE_PRICES__', usagePricesXml)") -and $v2Text.Contains("var usagePricesXml = base64(usagePricesJson)")) 'aifapim: the usage policy gets the price table once, as base64'
Check ($v2Text -match "(?s)module usageTableReader 'modules/workspace-table-reader\.bicep'.*?principalId: apiManagement\.outputs\.apiManagementIdentityPrincipalId\s*tableNames: \[ 'AppMetrics' \]") 'aifapimv2.bicep: the gateway identity may read AppMetrics only'

$global = Get-Content -Raw (Join-Path $PolicyDir 'Global_Policy.xml')
Check ($global.Contains('Source.Contains(&quot;token-limit&quot;)') -and $global.Contains('StatusCode == 403') -and $global.IndexOf('__SECURITY_EVENT__') -lt $global.IndexOf('<return-response>')) 'Global_Policy.xml: a token quota 403 gets a readable body, after the security event is logged'

# The request body log stores no audio: an audio upload is replaced by one text line.
$logText = Get-Content -Raw (Join-Path $PolicyDir 'RequestBodyLog_Fragment.xml')
Check ($logText.Contains('Path.Contains(&quot;/audio/&quot;)') -and $logText.Contains('audio upload not stored')) 'RequestBodyLog_Fragment.xml: audio uploads are not stored'

# Every API spec declares the gateway's credentials, not Azure's: the x-api-key header or an Entra
# token (bearer), at the top level, with no operation overriding them. A client generated from a
# spec otherwise sends the key under a name the gateway does not read.
$specDir = Join-Path $PolicyDir '../api_definitions'
foreach ($file in Get-ChildItem -Path $specDir -Filter '*.json') {
    $spec = Get-Content -Raw $file.FullName | ConvertFrom-Json -AsHashtable
    $schemes = $spec.components.securitySchemes
    $key = $schemes.apiKeyHeader
    $tok = $schemes.entraToken
    Check (($schemes.Keys.Count -eq 2) -and $key -and $tok) ('{0}: declares exactly apiKeyHeader and entraToken' -f $file.Name)
    Check ($key -and $key.type -eq 'apiKey' -and $key.in -eq 'header' -and $key.name -eq 'x-api-key') ('{0}: apiKeyHeader is the x-api-key header' -f $file.Name)
    Check ($tok -and $tok.type -eq 'http' -and $tok.scheme -eq 'bearer') ('{0}: entraToken is an HTTP bearer token' -f $file.Name)
    $top = @($spec.security | ForEach-Object { $_.Keys }) -join ','
    Check ($top -eq 'apiKeyHeader,entraToken') ('{0}: top-level security is apiKeyHeader or entraToken' -f $file.Name)
    $overrides = @($spec.paths.Values | ForEach-Object { $_.Values } | Where-Object { $_ -is [hashtable] -and $_.ContainsKey('security') }).Count
    Check ($overrides -eq 0) ('{0}: no operation overrides security' -f $file.Name)
}
foreach ($file in Get-ChildItem -Path $specDir -Filter '*.yaml') {
    # No YAML parser in PowerShell 7: check the text. Only the top-level security block may exist.
    $text = (Get-Content -Raw $file.FullName) -replace "`r`n", "`n"
    Check ($text -match "(?m)^security:\n  - apiKeyHeader: \[\]\n  - entraToken: \[\]\n(?!  )") ('{0}: top-level security is apiKeyHeader or entraToken' -f $file.Name)
    Check ([regex]::Matches($text, '(?m)^\s+security:').Count -eq 0) ('{0}: no operation overrides security' -f $file.Name)
    $block = [regex]::Match($text, "(?ms)^  securitySchemes:\n(.*?)(?=^  \S|\z)").Groups[1].Value
    $names = @([regex]::Matches($block, '(?m)^    (\w+):') | ForEach-Object { $_.Groups[1].Value }) -join ','
    Check ($names -eq 'apiKeyHeader,entraToken') ('{0}: declares exactly apiKeyHeader and entraToken' -f $file.Name)
    Check ($block -match "(?m)^      name: x-api-key$" -and $block -match "(?m)^      in: header$" -and $block -match "(?m)^      scheme: bearer$") ('{0}: apiKeyHeader is the x-api-key header, entraToken a bearer token' -f $file.Name)
}

[xml]$open = Get-Content -Raw (Join-Path $PolicyDir 'Product_EntraOpen_Policy.xml')
$comments = [regex]::Matches((Get-Content -Raw (Join-Path $PolicyDir 'Product_EntraOpen_Policy.xml')), '<!--[\s\S]*?-->') | ForEach-Object { $_.Value }
Check (-not (($comments -join "`n") -match '__[A-Z_]+__')) 'open product policy: no placeholder in a comment (aifapim.bicep replaces every occurrence)'
$validators = $open.SelectNodes('//validate-azure-ad-token')
Check ($validators.Count -eq 2) 'open product policy validates two kinds of token (a person, a service)'
$person = $open.SelectSingleNode('//choose/otherwise/validate-azure-ad-token')
$appBranch = $open.SelectSingleNode('//choose/when[contains(@condition, "callerIsApp")]')
$service = $appBranch.SelectSingleNode('validate-azure-ad-token')
foreach ($v in @($person, $service)) {
    Check (($v.GetAttribute('tenant-id') -eq '__ENTRA_TENANT_ID__') -and ($v.audiences.audience -eq '__ENTRA_AUDIENCE__') -and ($v.GetAttribute('output-token-variable-name') -eq 'callerJwt')) 'each token check validates the tenant and the audience and gives callerJwt'
}
Check ($person.SelectNodes('.//claim[@name="scp"]/value').InnerText -eq '__ENTRA_SCOPE__') 'a person needs the delegated scope (an app token has none)'
Check ($person.SelectNodes('.//claim[@name="roles"]/value').InnerText -eq '__ENTRA_USER_ROLE__') 'a person needs the user app role'
Check ($person.InnerXml.Contains('__ENTRA_CLIENT_APPS__') -and -not $service.InnerXml.Contains('__ENTRA_CLIENT_APPS__')) 'only the person check is limited to the listed client apps'
$claims = @{}; foreach ($n in $service.SelectNodes('.//claim')) { $claims[$n.name] = $n.value }
Check (($claims.Count -eq 3) -and ($claims['roles'] -eq '__ENTRA_ROLE__') -and ($claims['idtyp'] -eq 'app') -and ($claims['azpacr'] -eq '2')) 'a service needs the service app role, an app-only token and a certificate'
# The address check (or, when services are not configured, the 403 refusal) comes before the token is validated.
$appXml = $appBranch.InnerXml
Check (($appXml.IndexOf('__APP_ACCESS__') -ge 0) -and ($appXml.IndexOf('__APP_ACCESS__') -lt $appXml.IndexOf('<validate-azure-ad-token'))) 'the service branch checks the address before it validates the token'
$bicep = Get-Content -Raw (Join-Path $PolicyDir '../aifapimv2.bicep')
Check ($bicep.Contains("func appsAccepted(e object) bool => !empty(e.?role ?? '') && !empty(e.?appAllowedClientIps ?? [])")) 'aifapimv2.bicep accepts app tokens only with a role and a list of addresses'
Check ($bicep -match '(?s)func appAccessXml\(e object\) string => appsAccepted\(e\)\s*\? clientCheckXml\(clientRangeNumbers\(e\.appAllowedClientIps, false\)\)\s*: ''<return-response><set-status code="403"') 'aifapimv2.bicep renders the address check, or else a 403 refusal, for app tokens'
# The line that renders the open product's policy fills in every placeholder the file has, the app ones from entraAuth.
$openLine = ($bicep -split "`n" | Where-Object { $_.Contains('productEntraOpenPolicyTemplate, ') }) -join ''
$openHolders = @([regex]::Matches((Get-Content -Raw (Join-Path $PolicyDir 'Product_EntraOpen_Policy.xml')), '__[A-Z_]+__') | ForEach-Object { $_.Value } | Select-Object -Unique)
foreach ($h in $openHolders) { Check ($openLine.Contains("'$h', ")) ('aifapimv2.bicep fills in {0} in the open product policy' -f $h) }
Check ($openLine.Contains("'__APP_ACCESS__', appAccessXml(p.entraAuth)") -and $openLine.Contains("'__ENTRA_ROLE__', xmlEscape(appsAccepted(p.entraAuth) ? p.entraAuth.role : 'none')")) 'aifapimv2.bicep renders the app branch from the product''s entraAuth'

# A model offered in the first region only is not on the primary backend (a 404, never retried), so the
# two OpenAI policies start such a request on the secondary backend. No other policy carries the list.
$secondaryOnlyBackend = @{ 'AOAI_Policy-Managed_Identity_with_Retry_MultiRegion.xml' = 'aoai-secondary-backend'; 'OpenAIv1Messages_Policy-Managed_Identity_with_Retry_MultiRegion.xml' = 'aoai-v1-messages-secondary-backend' }
foreach ($name in $inference) {
    $text = Get-Content -Raw (Join-Path $PolicyDir $name)
    $n = [regex]::Matches($text, '__SECONDARY_ONLY_MODELS__').Count
    if ($secondaryOnlyBackend.ContainsKey($name)) {
        $when = [regex]::Match($text, '<when condition="@\{[^"]*__SECONDARY_ONLY_MODELS__[^"]*">\s*<set-backend-service backend-id="([^"]+)" />')
        Check (($n -eq 1) -and $when.Success -and ($when.Groups[1].Value -eq $secondaryOnlyBackend[$name])) ('{0}: models offered in the first region only start on {1}' -f $name, $secondaryOnlyBackend[$name])
        Check ($text.IndexOf('name="canFailover"') -lt $text.IndexOf('__SECONDARY_ONLY_MODELS__')) ('{0}: the secondary-only start comes after the model is known' -f $name)
    } else {
        Check ($n -eq 0) ('{0}: has no secondary-only model list' -f $name)
    }
}

# ---- compiled expressions ------------------------------------------------------------------
function MetaBody($xml, $name) {
    $v = ($xml.SelectNodes('//metadata') | Where-Object { $_.name -eq $name } | Select-Object -First 1).value.Trim()
    if ($v.StartsWith('@{') -and $v.EndsWith('}')) { return $v.Substring(2, $v.Length - 3) }
    if ($v.StartsWith('@(') -and $v.EndsWith(')')) { return 'return ' + $v.Substring(2, $v.Length - 3) + ';' }
    throw "metadata $name is not an expression"
}
$metaNames = @('RequestId', 'CallerType', 'CallerId', 'CallerName', 'Client', 'AgentClient', 'Api', 'Product', 'Model', 'QuotaTier', 'QuotaDay', 'QuotaMonth')
function Body($xml, $name) {
    $v = ($xml.SelectNodes('//set-variable') | Where-Object { $_.name -eq $name } | Select-Object -First 1).value.Trim()
    if ($v.StartsWith('@{') -and $v.EndsWith('}')) { return $v.Substring(2, $v.Length - 3) }
    if ($v.StartsWith('@(') -and $v.EndsWith(')')) { return 'return ' + $v.Substring(2, $v.Length - 3) + ';' }
    throw "$name is not an expression"
}
[xml]$anthropic = Get-Content -Raw (Join-Path $PolicyDir $inference[2])
$assistantApp = 'f55a0e38-0000-4000-8000-000000000000'
[xml]$aoai = Get-Content -Raw (Join-Path $PolicyDir $inference[0])
[xml]$v1 = Get-Content -Raw (Join-Path $PolicyDir $inference[1])
function SecondaryOnlyBody($xml, $list) {
    $n = $xml.SelectNodes('//when') | Where-Object { $_.GetAttribute('condition') -like '*__SECONDARY_ONLY_MODELS__*' } | Select-Object -First 1
    $v = $n.GetAttribute('condition').Trim().Replace('__SECONDARY_ONLY_MODELS__', $list)
    return $v.Substring(2, $v.Length - 3)
}
[xml]$trace = '<r>' + ((Get-Content -Raw (Join-Path $PolicyDir 'UsageTrace_Fragment.xml')) -replace '<!--[\s\S]*?-->', '') + '</r>'
[xml]$reqlog = '<r>' + ((Get-Content -Raw (Join-Path $PolicyDir 'RequestBodyLog_Fragment.xml')) -replace '<!--[\s\S]*?-->', '') + '</r>'
[xml]$secEvent = '<r>' + ((Get-Content -Raw (Join-Path $PolicyDir 'SecurityEvent_Fragment.xml')) -replace '<!--[\s\S]*?-->', '') + '</r>'
$tierNamed = @{ 'aifapim-tier-blocked-manual' = 'b1b1,Blocked-UPPER'; 'aifapim-tier-restricted' = 'r1r1'; 'aifapim-tier-heavy' = 'h1h1,svc-beamline-xf99id9'; 'aifapim-tier-premium' = 'p1p1,r1r1' }
$tierLimits = [ordered]@{ restricted = @(10, 100); heavy = @(250, 3000); premium = @(100, 1000); beamline = @(100, 1000); agent = @(100, 1000); service = @(50, 500); default = @(50, 500) }
$tierText = (Get-Content -Raw (Join-Path $PolicyDir 'QuotaTiers_Fragment.xml')) -replace '<!--[\s\S]*?-->', ''
foreach ($k in $tierNamed.Keys) { $tierText = $tierText.Replace('{{' + $k + '}}', $tierNamed[$k]) }
$cases = { param($i) ($tierLimits.Keys | ForEach-Object { 'if (tier == &quot;' + $_ + '&quot;) { return ' + $tierLimits[$_][$i] + '000000L; }' }) -join "`n    " }
$tierText = $tierText.Replace('__QUOTA_DAY_CASES__', (& $cases 0)).Replace('__QUOTA_MONTH_CASES__', (& $cases 1))
$tierText = $tierText.Replace('__USAGE_TRACE__', '')
[xml]$tiers = '<r>' + $tierText + '</r>'
[xml]$globalXml = Get-Content -Raw (Join-Path $PolicyDir 'Global_Policy.xml')
# The prices as the bicep puts them in: base64 of the JSON text, so a quote, an apostrophe or an XML character in a value is harmless.
$testPrices = (@{ models = [ordered]@{
    'gpt-5' = [ordered]@{ input = 2.0; cache_read = 0.5; cache_write = 0; output = 10.0 }
    'claude-opus-5-5' = [ordered]@{ input = 4.4; cache_read = 0.22; cache_write = 5.5; output = 22.0 }
    'partial' = [ordered]@{ input = 1.0; output = 2.0 }
    'nullrate' = [ordered]@{ input = 1.0; cache_read = $null; cache_write = 0; output = 2.0 }
    'tricky' = [ordered]@{ input = 1.0; cache_read = 1.0; cache_write = 1.0; output = 1.0; note = 'Anthropic''s <price> & "more"' } } } | ConvertTo-Json -Depth 5)
[xml]$usageXml = $usageText.Replace('__USAGE_PRICES__', [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($testPrices)))
function ExprCode($v) {
    $v = $v.Trim()
    if ($v.StartsWith('@{') -and $v.EndsWith('}')) { return $v.Substring(2, $v.Length - 3) }
    if ($v.StartsWith('@(') -and $v.EndsWith(')')) { return 'return ' + $v.Substring(2, $v.Length - 3) + ';' }
    throw "not an expression: $v"
}
$usageRefusedCode = ExprCode ($usageXml.SelectNodes('//when') | Where-Object { $_.GetAttribute('condition') -like '*Regex.IsMatch*' } | Select-Object -First 1).GetAttribute('condition')
$usageQueryCode = ExprCode $usageXml.SelectSingleNode('//send-request/set-body').InnerText
$usageAnswerCode = ExprCode $usageXml.SelectSingleNode('//return-response[set-status/@code="200"]/set-body').InnerText
function EventBody($xml) {
    $v = $xml.SelectSingleNode('//log-to-eventhub').InnerText.Trim()
    return $v.Substring(2, $v.Length - 3)
}
function HeaderBody($xml, $name) {
    $v = ($xml.SelectNodes('//set-header') | Where-Object { $_.name -eq $name } | Select-Object -First 1).value.Trim()
    if ($v.StartsWith('@{') -and $v.EndsWith('}')) { return $v.Substring(2, $v.Length - 3) }
    if ($v.StartsWith('@(') -and $v.EndsWith(')')) { return 'return ' + $v.Substring(2, $v.Length - 3) + ';' }
    throw "header $name is not an expression"
}
function SetBodyCode($xml) {
    $v = $xml.SelectSingleNode('//set-body').InnerText.Trim()
    return $v.Substring(2, $v.Length - 3)
}
# The client address and the address check, from aifapimv2.bicep, with the NSLS-II NAT pool as the list
# (130.199.137.0/28, network to broadcast, as clientRangeNumbers gives for a product).
$bicepText = Get-Content -Raw (Join-Path $PolicyDir '../aifapimv2.bicep')
$addrXml = [regex]::Match($bicepText, "var clientAddressXml = '(.*?)'\r?\n").Groups[1].Value.Replace("\'", "'")
$checkXml = [regex]::Match($bicepText, "func clientCheckXml\(numbers string\) string => '(.*?)'\r?\n").Groups[1].Value.Replace("\'", "'").Replace('${numbers}', '2194114816L, 2194114831L')
$addrValue = ([xml]$addrXml).DocumentElement.GetAttribute('value').Trim()
$checkCond = ([xml]$checkXml).SelectSingleNode('//when').GetAttribute('condition').Trim()
$code = @"
using System; using System.Collections.Generic; using System.Text; using System.Text.RegularExpressions; using System.Linq; using Newtonsoft.Json.Linq;
public class Hdrs { public Dictionary<string,string> d = new Dictionary<string,string>(); public string GetValueOrDefault(string k, string def){ return d.ContainsKey(k)? d[k]:def; } }
public class Bdy { public string text = ""; public T As<T>(bool preserveContent = false) { if (typeof(T)==typeof(JObject)) return (T)(object)JObject.Parse(text); if (typeof(T)==typeof(byte[])) return (T)(object)System.Text.Encoding.UTF8.GetBytes(text); throw new Exception("type"); } }
public class UrlInfo { public string Path = "/"; }
public class Req { public Hdrs Headers = new Hdrs(); public Bdy Body = new Bdy(); public UrlInfo Url = new UrlInfo(); public UrlInfo OriginalUrl = new UrlInfo(); public string IpAddress = "203.0.113.9"; public string Method = "POST"; }
public class RespInfo { public int StatusCode = 200; }
public class IResponse { public int StatusCode = 200; public Bdy Body = new Bdy(); }
public class ErrInfo { public string Source = ""; public string Reason = ""; }
public class Vars {
  public Dictionary<string,object> d = new Dictionary<string,object>();
  public T GetValueOrDefault<T>(string k, T def) { return d.ContainsKey(k) && d[k] is T ? (T)d[k] : def; }
  public object this[string k] { get { return d[k]; } }
}
public class Claims { public Dictionary<string,string> d = new Dictionary<string,string>(); public string GetValueOrDefault(string k, string def){ return d.ContainsKey(k)? d[k]:def; } }
public class Jwt { public Claims Claims = new Claims(); }
public class Sub { public string Id; public string Name; }
public class ApiInfo { public string Name = "Anthropic Service API"; }
public class ProdInfo { public string Id; }
public class Ctx { public Req Request = new Req(); public Vars Variables = new Vars(); public Sub Subscription; public ApiInfo Api = new ApiInfo(); public ProdInfo Product; public Guid RequestId = Guid.NewGuid(); public RespInfo Response = new RespInfo(); public ErrInfo LastError; public TimeSpan Elapsed = TimeSpan.FromMilliseconds(5); }
public static class Ext {
  public static Jwt AsJwt(this string s) {
    try {
      var parts = s.Split('.');
      if (parts.Length != 3) return null;
      var p = parts[1].Replace('-', '+').Replace('_', '/');
      while (p.Length % 4 != 0) p += "=";
      var o = JObject.Parse(System.Text.Encoding.UTF8.GetString(Convert.FromBase64String(p)));
      var j = new Jwt();
      foreach (var kv in o) { j.Claims.d[kv.Key] = kv.Value is JArray ? string.Join(",", ((JArray)kv.Value).Select(x => (string)x)) : (string)kv.Value; }
      return j;
    } catch { return null; }
  }
}
public static class Pol {
  public static object CallerIsApp(Ctx context) { $(Body $open 'callerIsApp') }
  public static object CallerId(Ctx context) { $(Body $open 'callerId') }
  public static object CallerClient(Ctx context) { $(Body $open 'callerClient') }
  public static object CallerName(Ctx context) { $(Body $open 'callerName') }
  public static object CallerType(Ctx context) { $(Body $open 'callerType') }
  public static object UsageId(Ctx context) { $(Body $anthropic 'usageId') }
  public static object UsageName(Ctx context) { $(Body $anthropic 'usageName') }
  public static object AgentClient(Ctx context) { $((Body $anthropic 'agentClient').Replace('__ASSISTANT_CLIENT_ID__', $assistantApp)) }
  public static object AgentClientNoAssistant(Ctx context) { $((Body $anthropic 'agentClient').Replace('__ASSISTANT_CLIENT_ID__', '')) }
  public static object SecondaryOnlyAoai(Ctx context) { $(SecondaryOnlyBody $aoai '|MAI-Image-2.6|gpt-6.2-sol|') }
  public static object SecondaryOnlyV1(Ctx context) { $(SecondaryOnlyBody $v1 '|MAI-Image-2.6|gpt-6.2-sol|') }
  public static object UsageModel(Ctx context) { $(Body $trace 'usageModel') }
  public static object StreamMeta(Ctx context) { $(HeaderBody $reqlog 'x-ms-meta-stream') }
  public static object LogContentType(Ctx context) { $(HeaderBody $reqlog 'x-ms-blob-content-type') }
  public static object LogBody(Ctx context) { $(SetBodyCode $reqlog) }
  public static object SecurityEvent(Ctx context) { $(EventBody $secEvent) }
  public static object QuotaTier(Ctx context) { $(Body $tiers 'quotaTier') }
  public static object QuotaDay(Ctx context) { $(Body $tiers 'quotaDay') }
  public static object QuotaMonth(Ctx context) { $(Body $tiers 'quotaMonth') }
  public static object QuotaMessage(Ctx context) { $(SetBodyCode $globalXml) }
  public static object UsageRefused(Ctx context) { $usageRefusedCode }
  public static object UsageQuery(Ctx context) { $usageQueryCode }
  public static object UsageData(Ctx context) { $(Body $usageXml 'usageData') }
  public static object UsageAnswer(Ctx context) { $usageAnswerCode }
  public static object ClientAddress(Ctx context) { $($addrValue.Substring(2, $addrValue.Length - 3)) }
  public static object ClientRefused(Ctx context) { $($checkCond.Substring(2, $checkCond.Length - 3)) }
$(($metaNames | ForEach-Object { '  public static object Meta' + $_ + '(Ctx context) { ' + (MetaBody $trace $_) + ' }' }) -join "`n")
}
"@
$refs = @((Join-Path $PSHOME 'Newtonsoft.Json.dll'), 'System.Collections', 'System.Runtime', 'System.Text.RegularExpressions', 'System.Linq', 'System.Linq.Expressions', 'System.ComponentModel.TypeConverter', 'System.ObjectModel', 'System.Private.CoreLib', 'netstandard')
Add-Type -TypeDefinition $code -ReferencedAssemblies $refs -IgnoreWarnings

function B64($s) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s)).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
function Token($claims) { (B64 '{"alg":"none"}') + '.' + (B64 ($claims | ConvertTo-Json -Compress)) + '.sig' }
function Context($auth) {
    $c = New-Object Ctx
    if ($null -ne $auth) { $c.Request.Headers.d['Authorization'] = $auth }
    return $c
}
$oid = '3F2A9C10-AAAA-4BBB-8CCC-0123456789AB'
$user = Token @{ oid = $oid; name = 'Ada Lovelace'; azp = '11111111-1111-1111-1111-111111111111'; scp = 'access_as_user' }
$app = Token @{ oid = $oid; idtyp = 'app'; azp = '22222222-2222-2222-2222-222222222222'; azpacr = '2'; roles = @('Inference.Invoke') }

# Which branch the token takes.
Check ([Pol]::CallerIsApp((Context "Bearer $app")) -eq $true) 'app-only token takes the service branch'
Check ([Pol]::CallerIsApp((Context "bearer $app")) -eq $true) 'the Bearer scheme is matched without regard to case'
Check ([Pol]::CallerIsApp((Context "Bearer $user")) -eq $false) 'delegated token takes the person branch'
Check ([Pol]::CallerIsApp((Context (('Bearer ' + (Token @{ oid = $oid; idtyp = 'user' }))))) -eq $false) 'idtyp user takes the person branch'
Check ([Pol]::CallerIsApp((Context $null)) -eq $false) 'no Authorization header takes the person branch (and then fails validation)'
Check ([Pol]::CallerIsApp((Context 'Bearer not.a.token')) -eq $false) 'garbage takes the person branch (and then fails validation)'
Check ([Pol]::CallerIsApp((Context "Basic $app")) -eq $false) 'a non-Bearer scheme is not read as a token'

# The caller named from a validated token.
function WithToken($t, $isApp) {
    $c = Context "Bearer $t"
    $c.Variables.d['callerJwt'] = ($t | ForEach-Object { [Ext]::AsJwt($_) })
    $c.Variables.d['callerIsApp'] = [bool]$isApp
    return $c
}
$c = WithToken $user $false
Check ([Pol]::CallerId($c) -eq $oid.ToLowerInvariant()) 'object id is read and lower-cased'
$c.Variables.d['callerId'] = [Pol]::CallerId($c)
Check ([Pol]::CallerClient($c) -eq '11111111-1111-1111-1111-111111111111') 'client app is azp'
$c.Variables.d['callerClient'] = [Pol]::CallerClient($c)
Check ([Pol]::CallerName($c) -eq 'Ada Lovelace') 'a person is named by the name claim'
Check ([Pol]::CallerType($c) -eq 'user') 'a person is caller type user'
$c = WithToken $app $true
Check (([Pol]::CallerId($c) -eq $oid.ToLowerInvariant()) -and ([Pol]::CallerType($c) -eq 'app')) 'a service is named by its object id, caller type app'
$c.Variables.d['callerId'] = [Pol]::CallerId($c)
Check (([Pol]::CallerClient($c) -eq '22222222-2222-2222-2222-222222222222') -and ([Pol]::CallerName($c) -eq $oid.ToLowerInvariant())) 'a service: its client is its own app, its name its object id (an app token has no name)'
Check ([Pol]::CallerId((WithToken (Token @{ name = 'x' }) $false)) -eq '') 'a token with no oid has no identity (the request is refused)'
Check ([Pol]::CallerId((WithToken (Token @{ oid = 'not-a-guid' }) $false)) -eq '') 'an oid that is not a GUID has no identity (the request is refused)'
Check ([Pol]::CallerId((WithToken (Token @{ oid = "$oid\nX" }) $false)) -eq '') 'an oid with extra text has no identity (the request is refused)'

function NameFor($claims, $isApp = $false) {
    $c = WithToken (Token $claims) $isApp
    $c.Variables.d['callerId'] = [Pol]::CallerId($c)
    $c.Variables.d['callerClient'] = [Pol]::CallerClient($c)
    return [Pol]::CallerName($c)
}
Check ((NameFor @{ oid = $oid; preferred_username = 'ada@example.org' }) -eq 'ada@example.org') 'without name, preferred_username is the name'
Check ((NameFor @{ oid = $oid }) -eq $oid.ToLowerInvariant()) 'with neither, the object id is the name'
Check ((NameFor @{ oid = $oid; name = "Ada`nLovelace`t" }) -eq 'Ada_Lovelace_') 'control characters in a name are replaced'
Check ((NameFor @{ oid = $oid; name = ('x' * 300) }).Length -eq 100) 'a long name is cut to 100 characters'

# Naming the caller in an inference policy: a key wins, a keyless request uses the caller.
$c = New-Object Ctx
$c.Subscription = New-Object Sub; $c.Subscription.Id = 'sub-oid'; $c.Subscription.Name = 'Grace Hopper'
$c.Variables.d['callerId'] = 'ignored'; $c.Variables.d['callerName'] = 'ignored'
Check (([Pol]::UsageId($c) -eq 'sub-oid') -and ([Pol]::UsageName($c) -eq 'Grace Hopper')) 'a keyed request is named by its subscription'
$c = New-Object Ctx
$c.Variables.d['callerId'] = $oid.ToLowerInvariant(); $c.Variables.d['callerName'] = 'Ada Lovelace'
Check (([Pol]::UsageId($c) -eq $oid.ToLowerInvariant()) -and ([Pol]::UsageName($c) -eq 'Ada Lovelace')) 'a keyless request is named by the token caller'
$c = New-Object Ctx
Check (([Pol]::UsageId($c) -eq '') -and ([Pol]::UsageName($c) -eq '')) 'no subscription and no caller gives an empty name (and does not throw)'

# Which requests start on the secondary backend: only a model in the first-region-only list, matched whole.
foreach ($case in @(
    @('gpt-6.2-sol', $true), @('MAI-Image-2.6', $true), @('gpt-6.2', $false), @('gpt-6.2-sol-extra', $false),
    @('gpt-6.1-sol', $false), @('', $false))) {
    $c = New-Object Ctx; $c.Variables.d['deploymentName'] = $case[0]
    Check (([Pol]::SecondaryOnlyAoai($c) -eq $case[1])) ('AOAI policy: deployment "{0}" starts on the secondary: {1}' -f $case[0], $case[1])
    $c = New-Object Ctx; $c.Variables.d['requestModel'] = $case[0]
    Check (([Pol]::SecondaryOnlyV1($c) -eq $case[1])) ('v1 policy: model "{0}" starts on the secondary: {1}' -f $case[0], $case[1])
}
$c = New-Object Ctx
Check (([Pol]::SecondaryOnlyAoai($c) -eq $false) -and ([Pol]::SecondaryOnlyV1($c) -eq $false)) 'a request with no model (a listing) stays on the primary'

# The model in the usage record comes from the client.
$c = New-Object Ctx; $c.Variables.d['requestModel'] = 'claude sonnet`n<x>'
Check ([Pol]::UsageModel($c) -eq 'claude_sonnet_n_x_') 'a model name is limited to a safe character set'
$c = New-Object Ctx; $c.Variables.d['requestModel'] = ('m' * 200)
Check ([Pol]::UsageModel($c).Length -eq 64) 'a long model name is cut to 64 characters'
$c = New-Object Ctx; $c.Variables.d['deploymentName'] = 'gpt-5'
Check ([Pol]::UsageModel($c) -eq 'gpt-5') 'the deployment name is the fallback model'
$c = New-Object Ctx
Check ([Pol]::UsageModel($c) -eq '-') 'no model gives a dash, never an empty value'

# Request body log: the stream flag comes from requestIsStream (Anthropic) or the JSON body (the others).
function StreamCase($var, $ctype, $body) {
    $c = New-Object Ctx
    if ($null -ne $var) { $c.Variables.d['requestIsStream'] = $var }
    $c.Request.Headers.d['Content-Type'] = $ctype
    $c.Request.Body.text = $body
    return [Pol]::StreamMeta($c)
}
Check ((StreamCase 'true' 'application/json' '{}') -eq 'true') 'request log stream: requestIsStream is used when set'
Check ((StreamCase $null 'application/json' '{"stream":true}') -eq 'true') 'request log stream: JSON body with stream true'
Check ((StreamCase $null 'application/json; charset=utf-8' '{"model":"m"}') -eq 'false') 'request log stream: JSON body without stream'
Check ((StreamCase $null 'multipart/form-data; boundary=x' '--x--') -eq '-') 'request log stream: not JSON gives a dash'
Check ((StreamCase $null 'application/json' 'not json') -eq '-') 'request log stream: unreadable JSON gives a dash'

# Every trace metadata value must be non-empty: APIM answers 500 (ExpressionValueValidationFailure,
# "The value field is required") when one is empty, and that happened to every keyed request on dev.
function MetaValues($c) {
    $c.Variables.d['usageModel'] = [Pol]::UsageModel($c)
    $o = @{}
    foreach ($n in $metaNames) { $o[$n] = [Pol]::('Meta' + $n).Invoke($c) }
    return $o
}
function AllNonEmpty($o) { foreach ($n in $metaNames) { if ([string]::IsNullOrEmpty([string]$o[$n])) { return $false } }; return $true }
# a keyed request: no caller variables at all, no client
$c = New-Object Ctx; $c.Subscription = New-Object Sub; $c.Subscription.Id = 'sub-oid'; $c.Subscription.Name = 'Grace Hopper'
$c.Product = New-Object ProdInfo; $c.Product.Id = 'nsls2aifapim'; $c.Variables.d['requestModel'] = 'gpt-4.1'
$c.Variables.d['usageId'] = [Pol]::UsageId($c); $c.Variables.d['usageName'] = [Pol]::UsageName($c)
$m = MetaValues $c
Check (AllNonEmpty $m) 'trace metadata, keyed request: no value is empty'
Check (($m['CallerType'] -eq 'key') -and ($m['Client'] -eq '-') -and ($m['CallerName'] -eq 'Grace Hopper')) 'trace metadata, keyed request: key type, no client, subscription name'
# a keyless request through the open product
$c = New-Object Ctx; $c.Product = New-Object ProdInfo; $c.Product.Id = 'nsls2aifapim-open'; $c.Variables.d['requestModel'] = 'claude-auto'
$c.Variables.d['callerId'] = $oid.ToLowerInvariant(); $c.Variables.d['callerName'] = 'Ada Lovelace'; $c.Variables.d['callerType'] = 'user'
$c.Variables.d['callerClient'] = '11111111-1111-1111-1111-111111111111'
$c.Variables.d['usageId'] = [Pol]::UsageId($c); $c.Variables.d['usageName'] = [Pol]::UsageName($c)
$m = MetaValues $c
Check (AllNonEmpty $m) 'trace metadata, keyless request: no value is empty'
Check (($m['CallerType'] -eq 'user') -and ($m['CallerId'] -eq $oid.ToLowerInvariant()) -and ($m['Product'] -eq 'nsls2aifapim-open') -and ($m['Model'] -eq 'claude-auto')) 'trace metadata, keyless request: caller, product and model are recorded'
# nothing known: a model listing with no model, no product, no caller
$c = New-Object Ctx
$m = MetaValues $c
Check (AllNonEmpty $m) 'trace metadata, nothing set: no value is empty (a dash is used)'
Check (($m['QuotaTier'] -eq '-') -and ($m['QuotaDay'] -eq '-') -and ($m['QuotaMonth'] -eq '-')) 'trace metadata: before the tier fragment has run the quota values are dashes'
$c.Variables.d['quotaTier'] = 'premium'; $c.Variables.d['quotaDay'] = [long]100000000; $c.Variables.d['quotaMonth'] = [long]1000000000
$m = MetaValues $c
Check (($m['QuotaTier'] -eq 'premium') -and ($m['QuotaDay'] -eq '100000000') -and ($m['QuotaMonth'] -eq '1000000000')) 'trace metadata: the caller''s tier and its daily and monthly limits in tokens'

# The calling tool: the web assistant by the client app of its token, else X-Agent-Client when it is
# a known name, else the User-Agent, else other. All five inference policies carry the same
# expression, and the trace and metrics read it.
$agentExpr = foreach ($name in $inference) { [xml]$x = Get-Content -Raw (Join-Path $PolicyDir $name); Body $x 'agentClient' }
Check (@($agentExpr | Select-Object -Unique).Count -eq 1) 'agentClient is the same expression in all five inference policies'
function Agent($xAgent, $ua, $client = $null, [switch]$NoAssistant) {
    $c = New-Object Ctx
    if ($null -ne $xAgent) { $c.Request.Headers.d['X-Agent-Client'] = $xAgent }
    if ($null -ne $ua) { $c.Request.Headers.d['User-Agent'] = $ua }
    if ($null -ne $client) { $c.Variables.d['callerClient'] = $client }
    if ($NoAssistant) { return [Pol]::AgentClientNoAssistant($c) }
    return [Pol]::AgentClient($c)
}
Check ((Agent 'opencode2' 'claude-cli/2.0 (external, cli)') -eq 'opencode2') 'agent client: X-Agent-Client wins over the User-Agent'
Check ((Agent ' Codex ' $null) -eq 'codex') 'agent client: X-Agent-Client is trimmed and lower-cased'
Check ((Agent 'evil' 'claude-cli/2.0 (external, cli)') -eq 'claude') 'agent client: an unknown X-Agent-Client falls back to the User-Agent'
Check ((Agent $null 'claude-cli/2.0.31 (external, cli)') -eq 'claude') 'agent client: Claude Code user agent'
Check ((Agent $null 'codex_cli_rs/0.50.0 (Linux 5.14; x86_64) tmux') -eq 'codex') 'agent client: Codex user agent'
Check ((Agent $null 'opencode/1.4.3 ai-sdk/anthropic/2.0.1 ai-sdk/provider-utils/3.0.0') -eq 'opencode') 'agent client: opencode 1 user agent (a /3. in an ai-sdk part is not version 2)'
Check ((Agent $null 'opencode/2.4.1') -eq 'opencode2') 'agent client: opencode 2 user agent'
Check ((Agent $null 'opencode/latest/2.4.1/cli') -eq 'opencode2') 'agent client: opencode 2 user agent, latest/<version>/cli form'
Check ((Agent $null 'python-httpx/0.27') -eq 'other') 'agent client: anything else is other'
Check ((Agent $null $null) -eq 'other') 'agent client: no headers is other'
Check ((Agent $null 'python-httpx/0.27' $assistantApp) -eq 'assistant') 'agent client: a token from the assistant app is assistant'
Check ((Agent 'opencode2' 'opencode/2.4.1' $assistantApp) -eq 'assistant') 'agent client: the assistant app wins over the headers'
Check ((Agent $null 'opencode/2.4.1' '11111111-1111-1111-1111-111111111111') -eq 'opencode2') 'agent client: a token from another app falls back to the headers'
Check ((Agent $null 'opencode/2.4.1' '') -eq 'opencode2') 'agent client: a keyed request (no client app) falls back to the headers'
Check ((Agent $null 'opencode/2.4.1' '' -NoAssistant) -eq 'opencode2') 'agent client: with no assistant app set, a request with no client app is not assistant'
Check ((Agent $null 'python-httpx/0.27' $assistantApp -NoAssistant) -eq 'other') 'agent client: with no assistant app set, nothing is assistant'

# The request body log keeps a text body as it is, and replaces an audio upload by one line.
$c = New-Object Ctx; $c.Request.Url.Path = '/openai/v1/responses'; $c.Request.Headers.d['Content-Type'] = 'application/json'; $c.Request.Body.text = '{"model":"gpt-5"}'
Check (([Text.Encoding]::UTF8.GetString([Pol]::LogBody($c)) -eq '{"model":"gpt-5"}') -and ([Pol]::LogContentType($c) -eq 'application/json')) 'request body log: a JSON body is stored as sent'
$c = New-Object Ctx; $c.Request.Url.Path = '/deployments/gpt-transcribe/audio/transcriptions'; $c.Request.Headers.d['Content-Type'] = 'multipart/form-data; boundary=x'
$c.Request.Headers.d['Content-Length'] = '3500000'; $c.Request.Body.text = 'SECRET-AUDIO-BYTES'
$stored = [Text.Encoding]::UTF8.GetString([Pol]::LogBody($c))
Check (($stored -eq 'audio upload not stored, content-length=3500000') -and ([Pol]::LogContentType($c) -eq 'text/plain')) 'request body log: an audio upload is replaced by its size'
$c.Request.Url.Path = '/deployments/gpt-4o-transcribe/audio/transcriptions'; $c.Request.Headers.d['Content-Length'] = "12`r`nX: y"
Check ([Text.Encoding]::UTF8.GetString([Pol]::LogBody($c)) -eq 'audio upload not stored, content-length=12') 'request body log: the declared size is reduced to digits'
$c.Request.Headers.d.Remove('Content-Length')
Check ([Text.Encoding]::UTF8.GetString([Pol]::LogBody($c)) -eq 'audio upload not stored, content-length=-') 'request body log: no declared size gives a dash'

# The security event names the caller: the address as the API policies resolve it, and key or keyless.
function Event($c) { return [Pol]::SecurityEvent($c) | ConvertFrom-Json }
$c = New-Object Ctx; $c.Request.IpAddress = '10.11.1.4'; $c.Request.Headers.d['X-Azure-SocketIP'] = '130.199.137.2'
Check ((Event $c).client -eq '130.199.137.2') 'security event: with no API policy run, a private peer (Front Door) gives X-Azure-SocketIP'
$c.Request.IpAddress = '203.0.113.9'; $c.Request.Headers.d['X-Azure-SocketIP'] = '198.51.100.7'
Check ((Event $c).client -eq '203.0.113.9') 'security event: a public peer is the caller, whatever X-Azure-SocketIP says'
$c.Variables.d['clientAddress'] = '130.199.137.5'
Check ((Event $c).client -eq '130.199.137.5') 'security event: clientAddress, when an API policy has set it, wins'
$c = New-Object Ctx; $c.Subscription = New-Object Sub; $c.Subscription.Id = 'svc-x'
Check ((Event $c).callerType -eq 'key') 'security event: a request with a subscription is a key caller'
$c = New-Object Ctx; $c.Variables.d['callerType'] = 'user'
Check ((Event $c).callerType -eq 'user') 'security event: a keyless request keeps the caller type the open product set'
$c.Variables.d['callerType'] = 'app'
Check ((Event $c).callerType -eq 'app') 'security event: a service token is caller type app'
$c = New-Object Ctx; $c.Subscription = New-Object Sub; $c.Subscription.Id = 'sub-oid'; $c.Subscription.Name = 'Grace Hopper'
Check (((Event $c).callerId -eq 'sub-oid') -and ((Event $c).callerName -eq 'Grace Hopper')) 'security event: before usageId is set, a keyed request is named by its subscription'
$c = New-Object Ctx; $c.Variables.d['callerId'] = 'oid-1'; $c.Variables.d['callerName'] = 'Ada Lovelace'
Check (((Event $c).callerId -eq 'oid-1') -and ((Event $c).callerName -eq 'Ada Lovelace')) 'security event: before usageId is set, a keyless request is named by the token check (catalog, early refusal)'
$c.Variables.d['usageId'] = 'u-1'; $c.Variables.d['usageName'] = 'U One'
Check (((Event $c).callerId -eq 'u-1') -and ((Event $c).callerName -eq 'U One')) 'security event: usageId and usageName win once an API policy has set them'
$c = New-Object Ctx; $c.LastError = New-Object ErrInfo; $c.LastError.Source = 'ip-filter'; $c.Response.StatusCode = 403
$e = Event $c
Check (($e.status -eq 403) -and ($e.errorSource -eq 'ip-filter') -and ($e.requestId.Length -gt 0)) 'security event: a refusal records its status and reason'

# Quota tiers: the tier comes from usageId, the first match wins, and a tier's limits are read from
# quotaDay and quotaMonth. The named values are filled in with test lists; the cases are the ones
# aifapim.bicep builds from tokenQuotaTiers.
function Tier($id, $type = $null) { $c = New-Object Ctx; $c.Variables.d['usageId'] = $id; if ($null -ne $type) { $c.Variables.d['callerType'] = $type }; $c.Variables.d['quotaTier'] = [Pol]::QuotaTier($c); return $c }
function TierOf($id, $type = $null) { return [string](Tier $id $type).Variables.d['quotaTier'] }
Check ((TierOf '0a0a-person') -eq 'default') 'quota tier: an id on no list is default'
Check ((TierOf '') -eq 'default') 'quota tier: no id is default, not a match on an empty list entry'
Check ((TierOf 'b1b1') -eq 'blocked') 'quota tier: an id on the blocked list is blocked'
Check ((TierOf 'BLOCKED-upper') -eq 'blocked') 'quota tier: the match ignores case on both sides'
Check ((TierOf 'h1h1') -eq 'heavy') 'quota tier: an id on the heavy list is heavy'
Check ((TierOf 'p1p1') -eq 'premium') 'quota tier: an id on the premium list is premium'
Check ((TierOf 'r1r1') -eq 'restricted') 'quota tier: restricted wins over premium for an id on both'
Check ((TierOf 'b1') -eq 'default') 'quota tier: part of a listed id does not match'
Check ((TierOf 'svc-beamline-xf12id2') -eq 'beamline') 'quota tier: a key named svc-beamline- is beamline'
Check ((TierOf 'svc-beamlinex') -eq 'service') 'quota tier: svc-beamlinex is not a beamline key'
Check ((TierOf 'svc-n2c-agent-x') -eq 'service') 'quota tier: any other svc- key is service'
Check ((TierOf 'svc-beamline-xf99id9') -eq 'heavy') 'quota tier: a listed beamline key takes the list''s tier'
Check ((TierOf 'xsvc-beamline-xf12id2') -eq 'default') 'quota tier: svc-beamline- must start the id'
Check ((TierOf 'a1a1-app' 'app') -eq 'agent') 'quota tier: an app-only token caller is agent'
Check ((TierOf 'a1a1-app' 'user') -eq 'default') 'quota tier: a person is not agent'
Check ((TierOf 'h1h1' 'app') -eq 'heavy') 'quota tier: a listed app takes the list''s tier'
Check ((TierOf 'b1b1' 'app') -eq 'blocked') 'quota tier: an app on the blocked list is blocked'
$c = New-Object Ctx; $c.Subscription = New-Object Sub; $c.Subscription.Id = 'svc-x'; $c.Variables.d['usageId'] = 'svc-x'; $c.Variables.d['callerType'] = 'app'
Check (([string][Pol]::QuotaTier($c)) -eq 'service') 'quota tier: a request with a valid key is not agent, whatever the caller type'
foreach ($tier in $tierLimits.Keys) {
    $id = switch ($tier) { 'restricted' { 'r1r1' } 'heavy' { 'h1h1' } 'premium' { 'p1p1' } 'beamline' { 'svc-beamline-xf12id2' } 'agent' { 'a1a1-app' } 'service' { 'svc-x' } default { '0a0a-person' } }
    $c = Tier $id $(if ($tier -eq 'agent') { 'app' } else { $null })
    Check (([Pol]::QuotaDay($c) -eq ([long]$tierLimits[$tier][0] * 1000000)) -and ([Pol]::QuotaMonth($c) -eq ([long]$tierLimits[$tier][1] * 1000000))) ('quota tier: {0} gets {1} M a day and {2} M a month' -f $tier, $tierLimits[$tier][0], $tierLimits[$tier][1])
}
$c = Tier 'b1b1'
Check (([Pol]::QuotaDay($c) -eq 1) -and ([Pol]::QuotaMonth($c) -eq 1)) 'quota tier: a tier with no case would get one token, not no limit'
$blocked = $tiers.SelectSingleNode('//when[contains(@condition, "blocked")]')
Check (($null -ne $blocked) -and ($blocked.SelectSingleNode('return-response/set-status').code -eq '403') -and ($blocked.SelectSingleNode('return-response/set-body').InnerText.Contains('key_blocked'))) 'quota tier: a blocked key is answered 403 in the fragment, before any limit'
Check ((Get-Content -Raw (Join-Path $PolicyDir 'QuotaTiers_Fragment.xml')) -match '(?s)<when condition="@\(\(string\)context\.Variables\[&quot;quotaTier&quot;\] == &quot;blocked&quot;\)">\s*__USAGE_TRACE__\s*<return-response>') 'quota tier: a blocked request writes the usage record (the trace placeholder) before it is refused'
Check ($tiers.OuterXml.IndexOf('name="quotaTier"') -lt $tiers.OuterXml.IndexOf('<return-response>') -and $tiers.OuterXml.IndexOf('<return-response>') -lt $tiers.OuterXml.IndexOf('name="quotaDay"')) 'quota tier: the fragment sets the tier, refuses a blocked key, then sets the limits'
$c = Tier 'h1h1'; $c.Variables.d['quotaDay'] = [Pol]::QuotaDay($c); $c.Variables.d['quotaMonth'] = [Pol]::QuotaMonth($c)
$msg = [Pol]::QuotaMessage($c) | ConvertFrom-Json
Check (($msg.error.code -eq 'token_quota_exceeded') -and $msg.error.message.Contains('250 million tokens a day') -and $msg.error.message.Contains('3000 million a month') -and $msg.error.message.Contains('tier heavy')) 'quota message: names the caller''s tier and its own limits'
$msg = [Pol]::QuotaMessage((New-Object Ctx)) | ConvertFrom-Json
Check ($msg.error.message.Contains('tier default')) 'quota message: before the tier is known it still builds, as default'

# GET /usage/me: only a plain id goes into the query, the query result is summed per model, and the
# answer has the tier and limits, with no usage when the query failed.
function UsageCtx($id, $period = [DateTime]::UtcNow.Date) { $c = New-Object Ctx; $c.Variables.d['usageId'] = $id; $c.Variables.d['usagePeriod'] = $period; return $c }
foreach ($case in @(@($oid.ToLowerInvariant(), $false), @('svc-beamline-xf12id2', $false), @('Grace.Hopper_1', $false), @('', $true),
    @('a"b', $true), @('a b', $true), @("a`nb", $true), @("svc-x`n", $true), @(('x' * 129), $true))) {
    Check ([bool][Pol]::UsageRefused((UsageCtx $case[0])) -eq $case[1]) ('usage: id "{0}" refused: {1}' -f ($case[0] -replace "`n", '\n'), $case[1])
}
$q = ([Pol]::UsageQuery((UsageCtx 'svc-x' ([DateTime]'2026-12-27'))) | ConvertFrom-Json).query
$q31 = ([Pol]::UsageQuery((UsageCtx 'svc-x' ([DateTime]'2026-12-31'))) | ConvertFrom-Json).query
Check ($q31.Contains('>= datetime(2026-12-01) and TimeGenerated < datetime(2027-01-01)') -and $q31.Contains('sumif(Sum, TimeGenerated >= datetime(2026-12-31))')) 'usage: on the last day of the month the query ends at the new year, not later'
Check ($q.Contains('| where tostring(Properties["Subscription ID"]) =~ "svc-x"') -and $q.Contains('Name in ("Prompt Tokens", "Prompt Cached Tokens", "Cache Creation Tokens", "Completion Tokens")') -and $q.Contains('| where TimeGenerated >= datetime(2026-12-01) and TimeGenerated < datetime(2026-12-28)') -and $q.Contains('sumif(Sum, TimeGenerated >= datetime(2026-12-27))') -and $q.Contains('by Model = tostring(Properties["Model"]), Api = tostring(Properties["API ID"]), Name') -and $q.EndsWith('| project Model, Api, Name, Day, Month')) 'usage: the query sums the four token metrics of the caller, today and this month (ending with the fixed day), per model, API and metric'
function UsageDataFor($status, $body) {
    $c = New-Object Ctx
    if ($null -ne $status) { $r = New-Object IResponse; $r.StatusCode = $status; $r.Body.text = $body; $c.Variables.d['usageQuery'] = $r.psobject.BaseObject }
    return [string][Pol]::UsageData($c)
}
function Row($model, $api, $metric, $day, $month) { '["{0}","{1}","{2}",{3},{4}]' -f $model, $api, $metric, $day, $month }
$oa = 'azure-openai-v1-messages-api'; $an = 'anthropic-service-api'
$rows = @(
    (Row 'gpt-5' $oa 'Prompt Tokens' 2000000 20000000), (Row 'gpt-5' $oa 'Prompt Cached Tokens' 1000000 10000000), (Row 'gpt-5' $oa 'Completion Tokens' 500000 5000000),
    (Row 'claude-opus-5-5' $an 'Prompt Tokens' 100000 1000000), (Row 'claude-opus-5-5' $an 'Prompt Cached Tokens' 5.0E7 4.0E8), (Row 'claude-opus-5-5' $an 'Cache Creation Tokens' 2000000 10000000), (Row 'claude-opus-5-5' $an 'Completion Tokens' 1000000 8000000),
    (Row '' $oa 'Prompt Tokens' 10 30), (Row 'Llama-x' $oa 'Prompt Tokens' 1 2))
$la = '{"tables":[{"name":"PrimaryResult","columns":[{"name":"Model"},{"name":"Api"},{"name":"Name"},{"name":"Day"},{"name":"Month"}],"rows":[' + ($rows -join ',') + ']}]}'
# ConvertFrom-Json turns a date into a DateTime, so the dates are checked in the JSON text.
$raw = UsageDataFor 200 $la
$d = $raw | ConvertFrom-Json
Check (($d.day -eq 55600011) -and ($d.month -eq 444000032) -and ($d.models.Count -eq 4) -and ($d.models[0].model -eq 'claude-opus-5-5') -and ($d.models[1].model -eq 'gpt-5') -and ($d.models[2].model -eq 'unknown') -and ($raw -match '"as_of":"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"')) 'usage: rows are summed (cache tokens included), sorted by month and a missing model is unknown'
$t = $d.tokens_day; $tm = $d.tokens_month
Check (($t.input -eq 1100011) -and ($t.cache_read -eq 51000000) -and ($t.cache_write -eq 2000000) -and ($t.output -eq 1500000) -and ($tm.input -eq 11000032) -and ($tm.cache_read -eq 410000000) -and ($tm.cache_write -eq 10000000) -and ($tm.output -eq 13000000)) 'usage: OpenAI input is the prompt less its cached part, Claude input is the prompt as it stands, and both are split into input, cache read, cache write and output'
Check (($d.quota_day -eq 3600011) -and ($d.quota_month -eq 34000032) -and ($d.quota_month -lt $d.month)) 'usage: quota_used is the prompt and completion metrics alone, so Claude cache tokens are left out and GPT cached tokens (inside the prompt) are in'
$gpt = $d.models | Where-Object model -eq 'gpt-5'; $opus = $d.models | Where-Object model -eq 'claude-opus-5-5'
Check (($gpt.tokens_month.input -eq 10000000) -and ($gpt.tokens_month.cache_read -eq 10000000) -and ($gpt.month -eq 25000000) -and ($opus.tokens_month.input -eq 1000000) -and ($opus.month -eq 419000000)) 'usage: a model row has its token types and total'
Check (([math]::Abs($gpt.cost_day - 7.5) -lt 0.001) -and ([math]::Abs($gpt.cost_month - 75) -lt 0.001) -and ([math]::Abs($opus.cost_day - 44.44) -lt 0.001) -and ([math]::Abs($opus.cost_month - 323.4) -lt 0.001)) 'usage: cost is each token type at its price per 1M tokens (OpenAI input 1M at 2, cache 1M at 0.5, output 0.5M at 10)'
Check (([math]::Abs($d.cost.day - 51.94) -lt 0.001) -and ([math]::Abs($d.cost.month - 398.4) -lt 0.001) -and ($d.cost.currency -eq 'USD') -and ($d.cost.estimated -eq $true) -and ($d.cost.unpriced_models -eq 2)) 'usage: the cost totals add the priced models, in USD, and count the used models that have no price'
$unk = $d.models | Where-Object model -eq 'unknown'
Check (($null -eq $unk.cost_day) -and ($null -eq $unk.cost_month) -and ($unk.month -eq 30)) 'usage: a model with no price has a null cost and still has its tokens'
$d = UsageDataFor 200 '{"tables":[{"rows":[["gpt-5","azure-openai-v1-messages-api","Prompt Tokens",1000000,1000000]]}]}' | ConvertFrom-Json
Check (($d.models[0].cost_day -eq 2) -and ($d.cost.unpriced_models -eq 0)) 'usage: costs are rounded to the cent, and a model with only input is priced at the input price'
$d = UsageDataFor 200 ('{"tables":[{"rows":[' + ((Row 'gpt-5' $oa 'Prompt Tokens' 100 100), (Row 'gpt-5' $oa 'Prompt Cached Tokens' 500 500) -join ',') + ']}]}') | ConvertFrom-Json
Check (($d.tokens_day.input -eq 0) -and ($d.tokens_day.cache_read -eq 500) -and ($d.day -eq 500) -and ($d.cost.day -ge 0)) 'usage: more cached than prompt tokens gives zero input, never a negative one'
$d = UsageDataFor 200 ('{"tables":[{"rows":[' + ((Row 'partial' $oa 'Prompt Tokens' 1000000 1000000), (Row 'nullrate' $oa 'Prompt Tokens' 1000000 1000000), (Row 'gpt-5' $oa 'Prompt Tokens' 1000000 1000000) -join ',') + ']}]}') | ConvertFrom-Json
$partial = $d.models | Where-Object model -eq 'partial'; $nullrate = $d.models | Where-Object model -eq 'nullrate'; $five = $d.models | Where-Object model -eq 'gpt-5'
Check (($null -eq $partial.cost_day) -and ($null -eq $nullrate.cost_day) -and ($d.cost.unpriced_models -eq 2) -and ($five.cost_day -eq 2) -and ($d.day -eq 3000000)) 'usage: a price entry with a missing or null price is unpriced, and the other models and the token counts are still returned'
$d = UsageDataFor 200 ('{"tables":[{"rows":[' + (Row 'tricky' $oa 'Prompt Tokens' 1000000 1000000) + ']}]}') | ConvertFrom-Json
Check (($d.models[0].cost_day -eq 1) -and ($d.cost.unpriced_models -eq 0)) 'usage: a price table with an apostrophe, quotes and XML characters in a value still prices (base64)'
$many = '{"tables":[{"rows":[' + ((1..60 | ForEach-Object { Row ('m' + $_) $oa 'Prompt Tokens' 1 $_ }) -join ',') + ']}]}'
$d = UsageDataFor 200 $many | ConvertFrom-Json
Check (($d.models.Count -eq 60) -and ($d.month -eq 1830) -and ($d.models[0].model -eq 'm60')) 'usage: every model is listed, so the rows add up to the totals'
$d = UsageDataFor 200 '{"tables":[{"rows":[]}]}' | ConvertFrom-Json
Check (($d.day -eq 0) -and ($d.month -eq 0) -and ($d.models.Count -eq 0) -and ($d.cost.day -eq 0) -and ($d.cost.unpriced_models -eq 0)) 'usage: no rows is zero use and zero cost'
Check (((UsageDataFor $null '') -eq '') -and ((UsageDataFor 403 '{}') -eq '') -and ((UsageDataFor 200 'not json') -eq '')) 'usage: a timeout, a refusal or an unreadable answer gives no usage (not cached)'
$partial = $la.TrimEnd('}') + ',"error":{"code":"PartialError","message":"There were some errors when processing your query."}}'
Check ((UsageDataFor 200 $partial) -eq '') 'usage: a partial result (200 with an error) gives no usage (not cached)'
Check ((UsageDataFor 200 ($la.TrimEnd('}') + ',"error":null}')) -ne '') 'usage: an error property that is null is not an error'
function UsageAnswerText($data, [switch]$Keyed, $period = [DateTime]::UtcNow.Date) {
    $c = UsageCtx 'oid-1' $period
    $c.Variables.d['usageName'] = 'Ada Lovelace'; $c.Variables.d['quotaTier'] = 'premium'
    $c.Variables.d['quotaDay'] = [long]100000000; $c.Variables.d['quotaMonth'] = [long]1000000000
    if ($Keyed) { $c.Subscription = New-Object Sub } else { $c.Variables.d['callerType'] = 'app' }
    if ($null -ne $data) { $c.Variables.d['usageData'] = $data }
    return [string][Pol]::UsageAnswer($c)
}
function UsageAnswer($data, [switch]$Keyed) { return UsageAnswerText $data -Keyed:$Keyed | ConvertFrom-Json }
$rawAnswer = UsageAnswerText $raw
$a = $rawAnswer | ConvertFrom-Json
$next = [DateTime]::UtcNow.Date.AddDays(1).ToString('yyyy-MM-ddTHH:mm:ssZ')
Check (($a.caller.id -eq 'oid-1') -and ($a.caller.type -eq 'app') -and ($a.tier -eq 'premium') -and ($a.day.limit -eq 100000000) -and ($a.day.used -eq 55600011) -and ($a.month.limit -eq 1000000000) -and ($a.month.used -eq 444000032) -and ($a.models.Count -eq 4) -and $rawAnswer.Contains('"resets": "' + $next + '"') -and ($rawAnswer -match '"resets": "\d{4}-\d\d-01T00:00:00Z"')) 'usage answer: caller, tier, limits, use, models and reset times'
Check (($a.day.quota_used -eq 3600011) -and ($a.month.quota_used -eq 34000032) -and ($a.day.quota_used -le $a.day.used) -and $a.note.Contains('Quota_used')) 'usage answer: day and month have quota_used next to used, and the note says what it is'
$a = UsageAnswer $null -Keyed
Check (($null -eq $a.day.quota_used) -and ($null -eq $a.month.quota_used)) 'usage answer: without usage quota_used is null too'
Check (($a.caller.type -eq 'key') -and ($a.day.limit -eq 100000000) -and ($null -eq $a.day.used) -and ($null -eq $a.month.used) -and ($null -eq $a.day.tokens) -and ($null -eq $a.cost) -and ($null -eq $a.models) -and ($null -eq $a.as_of) -and $a.note.Contains('not available')) 'usage answer: without usage the tier and limits are still given, use, tokens and cost are null'
$a = UsageAnswerText $raw | ConvertFrom-Json
Check (($a.day.tokens.cache_read -eq 51000000) -and ($a.month.tokens.output -eq 13000000) -and ([math]::Abs($a.cost.month - 398.4) -lt 0.001) -and ($a.cost.unpriced_models -eq 2) -and ($a.models[0].tokens_month.cache_write -eq 10000000) -and ($a.note -match 'cache') -and ($a.note -match 'unpriced_models')) 'usage answer: token types per period, the cost and the per-model figures are passed on, and the note says what cost leaves out'
$a = UsageAnswer ''
Check (($null -eq $a.day.used) -and ($a.tier -eq 'premium')) 'usage answer: an empty usage record counts as no usage'
$rawAnswer = UsageAnswerText $raw -period ([DateTime]'2026-12-31')
Check ($rawAnswer.Contains('"resets": "2027-01-01T00:00:00Z"') -and ([regex]::Matches($rawAnswer, '"resets": "2027-01-01T00:00:00Z"').Count -eq 2)) 'usage answer: the reset times come from the fixed period (31 Dec: both reset on 1 Jan)'

# The address check: the client address the API policy resolves, and the range test on it.
function Addr($peer, $socket = $null) { $c = New-Object Ctx; $c.Request.IpAddress = $peer; if ($null -ne $socket) { $c.Request.Headers.d['X-Azure-SocketIP'] = $socket }; return [string][Pol]::ClientAddress($c) }
Check ((Addr '203.0.113.9' '130.199.137.2') -eq '203.0.113.9') 'client address: a public peer is the caller, whatever X-Azure-SocketIP says'
Check ((Addr '10.11.1.4' '130.199.137.2') -eq '130.199.137.2') 'client address: behind Front Door (a private peer) it is X-Azure-SocketIP'
Check ((Addr '10.11.1.4') -eq '') 'client address: a private peer with no X-Azure-SocketIP has none (and is refused)'
function Refused($ip) { $c = New-Object Ctx; $c.Variables.d['clientAddress'] = $ip; return [bool][Pol]::ClientRefused($c) }
foreach ($case in @(@('130.199.137.0', $false), @('130.199.137.2', $false), @('130.199.137.15', $false), @('130.199.137.16', $true),
    @('130.199.136.255', $true), @('130.199.136.256', $true), @('999.199.137.2', $true), @('', $true), @('::1', $true),
    @('130.199.137.2,203.0.113.9', $true), @(' 130.199.137.2', $true))) {
    Check ((Refused $case[0]) -eq $case[1]) ('address check (NAT pool): "{0}" refused: {1}' -f $case[0], $case[1])
}

"failures: $bad"
if ($bad -gt 0) { exit 1 }
