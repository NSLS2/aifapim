# Compiles the real expressions of the managed models policy (Managed_Policy.xml) against a fake
# APIM context and runs requests through them: which model and route are looked up from the URL,
# the per-model call limit, and which bodies are refused or accepted (the image must be base64 or
# a data:image URI that starts like a PNG, JPEG, GIF, WEBP or BMP file; a URL, a file path or a
# URL anywhere else in the body is refused) and how the accepted body is rewritten. It also checks
# the order and the fixed parts of the policy text. It needs PowerShell 7 (pwsh), which has the C#
# compiler and Newtonsoft.Json. It does not run APIM, so APIM's own limits on allowed types are
# not checked (the Regex members are checked by caller-policy-test.ps1).
#
#   pwsh -NoProfile -File tests/policy/managed-policy-test.ps1
#
# Exit status 1 when a check fails.
param(
    [string]$Policy = (Join-Path $PSScriptRoot '../../apim_policies/Managed_Policy.xml')
)
$WarningPreference = 'SilentlyContinue'
$ErrorActionPreference = 'Stop'
$bad = 0
function Check($ok, $what) {
    if (-not $ok) { $script:bad++ }
    '{0,-6} {1}' -f $(if ($ok) { 'OK' } else { 'WRONG' }), $what
}

$text = Get-Content -Raw $Policy
[xml]$x = $text

# The table of models, as aifapimv2.bicep writes it: names, host, deployment, rpm and the routes
# with the dotted path of their image field.
$table = '{"sam3":{"host":"sam3-abc.eastus.inference.ml.azure.com","deployment":"default","rpm":10,"routes":{"predict":{"image":"inputs"},"promptable-concept-segmentation":{"image":"inputs.image"}}}}'
function Expr($name) {
    $v = ($x.SelectNodes('//set-variable') | Where-Object { $_.name -eq $name }).value.Trim()
    $v = $v.Replace('__MANAGED_MODELS__', $table.Replace('"', '""'))
    if ($v.StartsWith('@{')) { return $v.Substring(2, $v.Length - 3) }
    return 'return ' + $v.Substring(2, $v.Length - 3) + ';'
}
$limitNode = $x.SelectSingleNode('//rate-limit-by-key')
$calls = $limitNode.GetAttribute('calls')
$code = @"
using System; using System.Collections.Generic; using Newtonsoft.Json.Linq;
public class Hdrs { public Dictionary<string,string> d = new Dictionary<string,string>(); public string GetValueOrDefault(string k, string def){ return d.ContainsKey(k)? d[k]:def; } }
public class Bdy { public string text; public T As<T>(bool preserveContent = false) { if (typeof(T)==typeof(string)) return (T)(object)text; if (typeof(T)==typeof(JObject)) return (T)(object)JObject.Parse(text); throw new Exception("type"); } }
public class Prm { public Dictionary<string,string> d = new Dictionary<string,string>(); public bool ContainsKey(string k) { return d.ContainsKey(k); } public string this[string k] { get { return d[k]; } } }
public class Req { public Hdrs Headers = new Hdrs(); public Bdy Body = new Bdy(); public Prm MatchedParameters = new Prm(); }
public class Vars { public Dictionary<string,object> d = new Dictionary<string,object>(); public T GetValueOrDefault<T>(string k, T def) { return d.ContainsKey(k) && d[k] is T ? (T)d[k] : def; } public object this[string k] { get { return d[k]; } } }
public class Ctx { public Req Request = new Req(); public Vars Variables = new Vars(); }
public static class Pol {
  public static object ManagedModel(Ctx context) { $(Expr 'managedModel') }
  public static object ManagedRoute(Ctx context) { $(Expr 'managedRoute') }
  public static object RequestModel(Ctx context) { $(Expr 'requestModel') }
  public static object Calls(Ctx context) { return $($calls.Substring(2, $calls.Length - 3)); }
  public static object ManagedBody(Ctx context) { $(Expr 'managedBody') }
  public static int RouteCount(Ctx context) { return ((JObject)context.Variables.d["managedRoute"]).Count; }
  // Set in C#: PowerShell turns an empty JObject, which is enumerable, into $null.
  public static void Prepare(Ctx context) {
    context.Variables.d["managedModel"] = ManagedModel(context);
    context.Variables.d["managedRoute"] = ManagedRoute(context);
  }
}
"@
$refs = @((Join-Path $PSHOME 'Newtonsoft.Json.dll'), 'System.Collections', 'System.Runtime', 'System.Text.RegularExpressions', 'System.Linq', 'System.Private.CoreLib', 'netstandard')
Add-Type -TypeDefinition $code -ReferencedAssemblies $refs -IgnoreWarnings

function Request($name, $route, $contentType, $body, $length = '1000') {
    $c = New-Object Ctx
    $c.Request.MatchedParameters.d['name'] = $name
    $c.Request.MatchedParameters.d['route'] = $route
    if ($contentType) { $c.Request.Headers.d['Content-Type'] = $contentType }
    $c.Request.Headers.d['Content-Length'] = $length
    $c.Request.Body.text = $body
    [Pol]::Prepare($c)
    return $c
}
function Json($o) { return (ConvertTo-Json -InputObject $o -Compress -Depth 8) }

# ---- lookup ---------------------------------------------------------------------------------
$c = Request 'sam3' 'predict' 'application/json' '{}'
Check (([Pol]::RequestModel($c)) -eq 'sam3') 'a listed model and route: the model name is recorded'
Check ([Pol]::Calls($c) -eq 10) 'the call limit is the rpm of the model'
Check (([string]$c.Variables.d['managedModel']['host']) -eq 'sam3-abc.eastus.inference.ml.azure.com') 'the host comes from the table'
foreach ($case in @(
        @('sam3', 'nope', 'a route that is not listed'),
        @('sam3', '..', 'a route of ..'),
        @('sam3', '', 'an empty route'),
        @('sam3', 'predict/x', 'a route with a slash'),
        @('SAM3', 'predict', 'the model name in another case'),
        @('other', 'predict', 'a model that is not listed'),
        @('', 'predict', 'no model name'),
        @('__proto__', 'predict', 'a name that is not a plain model'))) {
    $c = Request $case[0] $case[1] 'application/json' '{}'
    Check ((([Pol]::RequestModel($c)) -eq '') -and ([Pol]::RouteCount($c) -eq 0)) ('refused as not found: ' + $case[2])
}

# ---- images ---------------------------------------------------------------------------------
function B64($bytes) { [Convert]::ToBase64String([byte[]]$bytes) }
$pad = @(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
$png = B64 (@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A) + $pad)
$jpeg = B64 (@(0xFF, 0xD8, 0xFF, 0xE0) + $pad)
$gif = B64 (@(0x47, 0x49, 0x46, 0x38, 0x39, 0x61) + $pad)
$webp = B64 (@(0x52, 0x49, 0x46, 0x46, 0x10, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50) + $pad)
$bmp = B64 (@(0x42, 0x4D) + $pad)
$textB64 = B64 ([Text.Encoding]::ASCII.GetBytes('hello world, this is not an image'))
$pathLike = '/etc/passwd/etc/pass'   # 20 characters of the base64 alphabet, a multiple of 4

function Run($route, $obj, $contentType = 'application/json', $length = '1000') {
    $c = Request 'sam3' $route $contentType (Json $obj) $length
    return [Pol]::ManagedBody($c)
}
function Accepted($what, $route, $obj, $expectImage, $imagePath = 'inputs') {
    $out = Run $route $obj
    $ok = -not [string]::IsNullOrEmpty($out)
    if ($ok) {
        $j = $out | ConvertFrom-Json
        $got = if ($imagePath -eq 'inputs') { $j.inputs } else { $j.inputs.image }
        $ok = ($got -ceq $expectImage)
    }
    Check $ok ('accepted: ' + $what)
}
function Refused($what, $route, $obj, $contentType = 'application/json', $length = '1000') {
    Check ([string]::IsNullOrEmpty((Run $route $obj $contentType $length))) ('refused: ' + $what)
}

Accepted 'plain PNG base64' 'predict' @{ inputs = $png } $png
Accepted 'plain JPEG base64' 'predict' @{ inputs = $jpeg } $jpeg
Accepted 'plain GIF base64' 'predict' @{ inputs = $gif } $gif
Accepted 'plain WEBP base64' 'predict' @{ inputs = $webp } $webp
Accepted 'plain BMP base64' 'predict' @{ inputs = $bmp } $bmp
Accepted 'PNG data URI, prefix removed' 'predict' @{ inputs = "data:image/png;base64,$png" } $png
Accepted 'JPEG data URI, prefix removed' 'predict' @{ inputs = "data:image/jpeg;base64,$jpeg" } $jpeg
Accepted 'white space inside the base64 is removed' 'predict' @{ inputs = ($png.Substring(0, 8) + "`r`n " + $png.Substring(8)) } $png
Accepted 'parameters are kept' 'predict' @{ inputs = $png; parameters = @{ threshold = 0.5 } } $png
$kept = (Run 'predict' @{ inputs = $png; parameters = @{ threshold = 0.5 } }) | ConvertFrom-Json
Check ($kept.parameters.threshold -eq 0.5) 'the other fields of the body are passed on'
Accepted 'concept segmentation: inputs.image and inputs.text' 'promptable-concept-segmentation' @{ inputs = @{ image = "data:image/png;base64,$png"; text = 'a cat' } } $png 'inputs.image'
$kept = (Run 'promptable-concept-segmentation' @{ inputs = @{ image = $png; text = 'a cat' } }) | ConvertFrom-Json
Check ($kept.inputs.text -eq 'a cat') 'concept segmentation: the text is passed on'
Check (-not [string]::IsNullOrEmpty((Run 'predict' @{ inputs = $png } 'application/json; charset=utf-8'))) 'accepted: Content-Type with a charset'
Check (-not [string]::IsNullOrEmpty((Run 'predict' @{ inputs = $png } 'Application/JSON'))) 'accepted: Content-Type in another case'

Refused 'a URL' 'predict' @{ inputs = 'https://example.com/a.png' }
Refused 'a file URL' 'predict' @{ inputs = 'file:///etc/passwd' }
Refused 'a file path' 'predict' @{ inputs = '/etc/passwd' }
Refused 'a file path in the base64 alphabet, a multiple of 4 long' 'predict' @{ inputs = $pathLike }
Refused 'a data URI of text' 'predict' @{ inputs = 'data:text/plain;base64,aGVsbG8gd29ybGQsIHRoaXMgaXMgbm90IGFuIGltYWdl' }
Refused 'a data URI of an image type that is not allowed' 'predict' @{ inputs = "data:image/svg+xml;base64,$png" }
Refused 'a data URI with an upper-case type' 'predict' @{ inputs = "data:image/PNG;base64,$png" }
Refused 'two data URI prefixes' 'predict' @{ inputs = "data:image/png;base64,data:image/png;base64,$png" }
Refused 'base64 of text' 'predict' @{ inputs = $textB64 }
Refused 'base64 whose length is not a multiple of 4' 'predict' @{ inputs = $png.Substring(0, $png.Length - 1) }
Refused 'URL-safe base64' 'predict' @{ inputs = ($png + '-_AA') }
Refused 'base64 with = in the middle' 'predict' @{ inputs = ($png.Substring(0, 8) + '=' + $png.Substring(9)) }
Refused 'a string that is too short to hold a signature' 'predict' @{ inputs = 'iVBOR' }
Refused 'an empty string' 'predict' @{ inputs = '' }
Refused 'inputs that is a number' 'predict' @{ inputs = 7 }
Refused 'inputs that is a list of images' 'predict' @{ inputs = @($png) }
Refused 'inputs that is an object on a route that wants a string' 'predict' @{ inputs = @{ image = $png } }
Refused 'no inputs' 'predict' @{ parameters = @{ threshold = 0.5 } }
Refused 'a URL nested in parameters' 'predict' @{ inputs = $png; parameters = @{ a = @{ b = @('x', 'http://169.254.169.254/') } } }
Refused 'a URL in the text of concept segmentation' 'promptable-concept-segmentation' @{ inputs = @{ image = $png; text = 'see http://example.com' } }
Refused 'concept segmentation with a URL as the image' 'promptable-concept-segmentation' @{ inputs = @{ image = 'https://example.com/a.png'; text = 'cat' } }
Refused 'concept segmentation with inputs as a string' 'promptable-concept-segmentation' @{ inputs = $png }
Refused 'concept segmentation without an image' 'promptable-concept-segmentation' @{ inputs = @{ text = 'cat' } }
Refused 'a body that is a list' 'predict' @(@{ inputs = $png })
Refused 'a Content-Type that is not JSON' 'predict' @{ inputs = $png } 'multipart/form-data; boundary=x'
Refused 'no Content-Type' 'predict' @{ inputs = $png } ''
Refused 'a Content-Length over 2,000,000' 'predict' @{ inputs = $png } 'application/json' '2000001'
Check (-not [string]::IsNullOrEmpty((Run 'predict' @{ inputs = $png } 'application/json' '2000000'))) 'accepted: a Content-Length of exactly 2,000,000'
# The size is measured on the body, not on the header: a chunked request has no Content-Length.
$bigBody = '{"inputs":"' + $png + '","parameters":{"pad":"' + ('a' * 2000000) + '"}}'
foreach ($length in @('1000', '0', '')) {
    $c = Request 'sam3' 'predict' 'application/json' $bigBody $length
    Check ([string]::IsNullOrEmpty([Pol]::ManagedBody($c))) ("refused: a body over 2,000,000 characters with Content-Length '$length'")
}
$okBody = '{"inputs":"' + $png + '","parameters":{"pad":"' + ('a' * 1999000) + '"}}'
$c = Request 'sam3' 'predict' 'application/json' $okBody ''
Check (-not [string]::IsNullOrEmpty([Pol]::ManagedBody($c))) 'accepted: a body just under 2,000,000 characters with no Content-Length'
Refused 'a URL as a property name' 'predict' @{ inputs = $png; parameters = @{ 'https://example.com/x' = $true } }
Refused 'a Content-Type of application/jsonp' 'predict' @{ inputs = $png } 'application/jsonp'
Refused 'a Content-Type of application/json-not' 'predict' @{ inputs = $png } 'application/json-not-json'
$c = Request 'sam3' 'predict' 'application/json' '{not json'
Check ([string]::IsNullOrEmpty([Pol]::ManagedBody($c))) 'refused: invalid JSON'
$c = Request 'sam3' 'predict' 'application/json' 'null'
Check ([string]::IsNullOrEmpty([Pol]::ManagedBody($c))) 'refused: a body of null'

# ---- the policy text ------------------------------------------------------------------------
$inbound = $x.policies.inbound.InnerXml
function At($s) { return $inbound.IndexOf($s) }
Check ((At 'name="usageId"') -gt (At '<base />')) 'usageId is set after the first <base /> (the product policy has run)'
Check (([regex]::Matches($text, 'context\.Subscription\.(Id|Name)').Count) -eq 2) 'the subscription is read only by usageId and usageName'
$limits = $x.SelectNodes('//rate-limit-by-key')
Check (($limits.Count -eq 1) -and $limits[0].GetAttribute('counter-key').Contains('managed:') -and $limits[0].GetAttribute('counter-key').Contains('usageId')) 'one call limit, keyed managed:model:usageId'
Check (((At '<rate-limit-by-key') -gt (At 'name="usageId"')) -and ((At '<rate-limit-by-key') -lt (At '<!-- __QUOTA_TIER__ -->'))) 'the call limit is after usageId and before the quota tier'
Check (([regex]::Matches($text, '__QUOTA_TIER__').Count -eq 1) -and ((At '<!-- __QUOTA_TIER__ -->') -lt (At '<!-- __REQUEST_LOG__ -->'))) 'the quota tier fragment comes once, before the usage trace marker'
Check ((At '<!-- __REQUEST_LOG__ -->') -lt (At 'name="managedBody"')) 'the usage trace is written before the request is refused or sent'
Check ((At 'model_or_route_not_found') -lt (At 'name="managedBody"')) 'an unknown model or route is refused before the body is read'
Check ((At 'image_not_accepted') -lt (At '<set-body>@((string)context.Variables')) 'a refused body is answered before it is sent on'
Check ($x.policies.inbound.'authentication-managed-identity'.resource -eq 'https://ml.azure.com') 'the gateway authenticates with its identity for https://ml.azure.com'
Check (($x.policies.inbound.SelectNodes('set-header[@name="x-api-key"]')[0].'exists-action') -eq 'delete') 'the subscription key is not sent on'
Check (($x.policies.inbound.SelectNodes('set-header[@name="azureml-model-deployment"]').Count -eq 1)) 'the deployment is named in azureml-model-deployment'
Check (($x.policies.inbound.'rewrite-uri'.template -eq '/{route}') -and ($x.policies.inbound.'rewrite-uri'.'copy-unmatched-params' -eq 'false')) 'only the route is sent on, with no query string'
Check ($x.policies.inbound.'set-backend-service'.'base-url'.Contains('managedModel')) 'the backend host comes from the model table'
Check ((At '<set-body>@((string)context.Variables') -lt (At '<authentication-managed-identity')) 'the body is rewritten before it is sent'
Check ($text.Contains('context.Request.Headers.GetValueOrDefault(&quot;X-Forwarded-For&quot;, context.Request.IpAddress)')) 'the metric dimension has the text the v2 rewrite replaces with the client address'
Check ($x.policies.backend.retry.count -eq '2') 'two retries after the first call, three calls in all'
Check ($x.SelectNodes('//emit-metric').Count -eq 2) 'a request count and a latency metric, no token metric'

"failures: $bad"
if ($bad -gt 0) { exit 1 }
