#Requires -Version 5.1
<#
.SYNOPSIS
    Validates the reverse-proxy origin rule (installer v1.0.16): its exact
    patterns, the targeted in-place edits of IIS web.config and NGINX
    delta.conf, the templates, and the backup/validate/rollback behaviour of
    both repair functions.

.DESCRIPTION
    DELTA 0.3.3 and later refuse every form POST whose Origin header does not
    match the URL the application rebuilds; behind an HTTPS reverse proxy that
    is always http://<host>, so logins fail with HTTP 400. The origin rule
    (lib\DeltaReverseProxy.Origin.ps1) rewrites ONLY the site's own exact
    HTTPS origin into that form. This file checks, without IIS, NGINX or a
    running DELTA:

      - host validation and pattern escaping;
      - the regex semantics: the exact origin matches, every lookalike
        (suffix, subdomain, port, path, scheme, "null") does not;
      - IIS: the released v1.0.15 layout is repaired by inserting one rule
        and nothing else; custom rules, <clear/>, comments, attribute order,
        CRLF, the XML declaration and a byte-order mark survive; outdated
        and misplaced rules are updated; unrecognised layouts are refused;
      - NGINX: the same for delta.conf, including nested and additional
        DELTA locations, inherited proxy_set_header traps and parser edge
        cases;
      - both templates render to a configuration the analysis calls Current;
      - the repair functions back up, validate and restore byte for byte on
        failure (machine access replaced by stubs).

    Behaviour of the rule on a real server is proven by the end-to-end
    tests in a test environment (IIS done; NGINX pending), not here.

    Exits 0 if every case matches its expected result, 1 otherwise.

.EXAMPLE
    .\tools\test-delta-reverse-proxy-origin.ps1
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Script:ProjectRoot = if ($PSScriptRoot) { Split-Path -Path $PSScriptRoot -Parent } else { (Get-Location).Path }
. (Join-Path -Path $Script:ProjectRoot -ChildPath 'lib\DeltaDoctor.ReverseProxy.ps1')

# ---------------------------------------------------------------------------
# Harness
# ---------------------------------------------------------------------------

$Script:Failures = 0
$Script:Total = 0
$Script:TempRoot = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ("delta-origin-test-" + [guid]::NewGuid().ToString('N'))
New-Item -Path $Script:TempRoot -ItemType Directory -Force | Out-Null

function Assert-Equal {
    param([Parameter(Mandatory)][string]$Name, [AllowNull()]$Expected, [AllowNull()]$Actual)
    $Script:Total++
    $passed = if ($null -eq $Expected -or $null -eq $Actual) { ($null -eq $Expected) -and ($null -eq $Actual) } else { $Expected -ceq $Actual }
    if ($passed) {
        Write-Host "[PASS] $Name" -ForegroundColor Green
    }
    else {
        $Script:Failures++
        Write-Host "[FAIL] $Name" -ForegroundColor Red
        Write-Host "       Expected : $(if ($null -eq $Expected) { '<null>' } else { "'$Expected'" })"
        Write-Host "       Actual   : $(if ($null -eq $Actual) { '<null>' } else { "'$Actual'" })"
    }
}

function Assert-True {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][AllowNull()]$Condition)
    Assert-Equal -Name $Name -Expected $true -Actual ([bool]$Condition)
}

function Write-TestGroup {
    param([Parameter(Mandatory)][string]$Title)
    Write-Host ''
    Write-Host "---- $Title ----" -ForegroundColor DarkCyan
}

function ConvertTo-Crlf { param([string]$Text) return ($Text -replace "`r`n", "`n") -replace "`n", "`r`n" }
function ConvertTo-Lf { param([string]$Text) return $Text -replace "`r`n", "`n" }
# Fixtures state their line endings explicitly, so the result never depends on
# how this file itself was checked out (here-strings take the file's own).

function Remove-InsertedText {
    <# Removes $Inserted (once) from $Text - used to prove an edit only added text. #>
    param([string]$Text, [string]$Inserted)
    $index = $Text.IndexOf($Inserted)
    if ($index -lt 0) { return $null }
    return $Text.Remove($index, $Inserted.Length)
}

function Get-RuleNames {
    param([string]$Content)
    $document = New-Object System.Xml.XmlDocument
    $document.LoadXml($Content)
    return @($document.SelectNodes('/configuration/system.webServer/rewrite/rules/*') | ForEach-Object {
        if ($_.LocalName -eq 'rule') { $_.GetAttribute('name') } else { "<$($_.LocalName)>" }
    })
}

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

# The released v1.0.15 web.config layout (templates\iis\web.config at tag
# v1.0.15, header comment shortened) rendered for port 3000.
$Script:IisV1015 = ConvertTo-Crlf @'
<?xml version="1.0" encoding="UTF-8"?>
<!--
  DELTA - IIS Reverse Proxy Configuration (HTTP)

  Public hostname:

      delta.example.org
-->
<configuration>
    <system.webServer>
        <rewrite>
            <rewriteMaps>
                <rewriteMap name="DeltaForwardedProto">
                    <add key="on" value="https" />
                    <add key="off" value="http" />
                </rewriteMap>
                <rewriteMap name="DeltaForwardedPort">
                    <add key="on" value="443" />
                    <add key="off" value="80" />
                </rewriteMap>
            </rewriteMaps>
            <rules>
                <rule name="DELTA Reverse Proxy" stopProcessing="true">
                    <!--
                      DELTA Backend

                      Backend Port:

                          3000
                    -->
                    <match url="(.*)" />
                    <serverVariables>
                        <set name="HTTP_X_FORWARDED_PROTO" value="{DeltaForwardedProto:{HTTPS}}" />
                        <set name="HTTP_X_FORWARDED_HOST" value="{HTTP_HOST}" />
                        <set name="HTTP_X_FORWARDED_PORT" value="{DeltaForwardedPort:{HTTPS}}" />
                    </serverVariables>
                    <action type="Rewrite" url="http://localhost:3000/{R:1}" />
                </rule>
            </rules>
        </rewrite>
    </system.webServer>
</configuration>
'@

# An administrator's own site: <clear/>, an HTTP->HTTPS redirect first, a
# rule after the proxy rule, a static-files exclusion and 2-space indents
# (the layout IIS Manager writes). Proxies to 127.0.0.1 without a path.
$Script:IisCustom = ConvertTo-Lf @'
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <system.webServer>
    <rewrite>
      <rules>
        <clear />
        <rule name="Force HTTPS" stopProcessing="true">
          <match url="(.*)" />
          <conditions>
            <add input="{HTTPS}" pattern="^OFF$" />
          </conditions>
          <action type="Redirect" url="https://{HTTP_HOST}/{R:1}" redirectType="Permanent" />
        </rule>
        <rule name="Static assets" stopProcessing="true">
          <match url="^static/(.*)" />
          <action type="Rewrite" url="http://localhost:8080/{R:1}" />
        </rule>
        <rule name="ReverseProxyInboundRule1" stopProcessing="true">
          <match url="(.*)" />
          <action type="Rewrite" url="http://127.0.0.1:3000/{R:1}" />
        </rule>
        <rule name="After proxy" stopProcessing="false">
          <match url="never" />
          <action type="None" />
        </rule>
      </rules>
      <outboundRules>
        <rule name="Strip server header">
          <match serverVariable="RESPONSE_Server" pattern=".+" />
          <action type="Rewrite" value="" />
        </rule>
      </outboundRules>
    </rewrite>
    <httpErrors errorMode="Detailed" />
  </system.webServer>
</configuration>
'@

$Script:NginxV1015Https = ConvertTo-Crlf @'
# DELTA - NGINX Reverse Proxy Configuration (HTTPS)
#
# (header shortened)

server {
    listen       80;
    server_name  delta.example.org;
    return 301 https://$host$request_uri;
}

server {
    listen       443 ssl;
    server_name  delta.example.org;

    ssl_certificate     C:/nginx/certs/delta.crt;
    ssl_certificate_key C:/nginx/certs/delta.key;

    location / {
        proxy_pass http://localhost:3000;
        proxy_http_version 1.1;
        proxy_set_header Host              $host;
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host  $host;
        proxy_set_header X-Forwarded-Port  $server_port;
    }
}
'@

function Get-RenderedTemplate {
    param([Parameter(Mandatory)][string]$RelativePath, [Parameter(Mandatory)][string]$HostName, [int]$Port = 3000)
    $replacements = @{
        '__DELTA_BACKEND_PORT__' = $Port
        '__DELTA_SERVER_NAME__'  = $HostName
        '__DELTA_ENV_PATH__'     = 'C:\DELTA\.env'
    }
    $origin = Get-DeltaOriginTemplateReplacements -HostName $HostName
    foreach ($token in $origin.Keys) { $replacements[$token] = $origin[$token] }
    $destination = Join-Path -Path $Script:TempRoot -ChildPath ([guid]::NewGuid().ToString('N'))
    Write-DeltaTemplateFile -TemplatePath (Join-Path -Path $Script:ProjectRoot -ChildPath $RelativePath) -DestinationPath $destination -Description 'test render' -Replacements $replacements | Out-Null
    return [System.IO.File]::ReadAllText($destination)
}

# ---------------------------------------------------------------------------
Write-TestGroup 'Host names and patterns'
# ---------------------------------------------------------------------------

foreach ($valid in @('delta.example.org', 'localhost', '10.0.0.5', 'DELTA.Example.ORG', 'a-b.example.org', 'x1.y2.example')) {
    Assert-True -Name "Valid origin host: $valid" -Condition (Test-DeltaOriginHostName -HostName $valid)
}
foreach ($invalid in @('', ' ', '*.example.org', 'delta.example.org:443', 'delta.example.org/x', 'under_score.example.org', '[::1]', 'a..b', '-a.example.org', 'a-.example.org', 'https://delta.example.org')) {
    Assert-Equal -Name "Invalid origin host: '$invalid'" -Expected $false -Actual (Test-DeltaOriginHostName -HostName $invalid)
}
foreach ($domain in @('localhost', 'delta.example.org', 'delta-test.ministry.example.gov', 'x.y')) {
    if ((Test-DeltaWebsiteDomain -Domain $domain).Valid) {
        Assert-True -Name "Every accepted website domain is a valid origin host: $domain" -Condition (Test-DeltaOriginHostName -HostName $domain)
    }
}
Assert-Equal -Name 'Pattern escapes dots' -Expected 'delta\.example\.org' -Actual (ConvertTo-DeltaOriginHostPattern -HostName 'delta.example.org')
Assert-Equal -Name 'Pattern escapes every metacharacter' -Expected 'a\.b\+c\*\?\(\)\[\]\{\}\|\^\$\\' -Actual (ConvertTo-DeltaOriginHostPattern -HostName 'a.b+c*?()[]{}|^$\')
$spec = Get-DeltaOriginRuleSpec -HostName 'DELTA.Example.org'
Assert-Equal -Name 'Spec lower-cases the host' -Expected 'delta.example.org' -Actual $spec.HostName
Assert-Equal -Name 'Spec http origin' -Expected 'http://delta.example.org' -Actual $spec.HttpOrigin
Assert-Equal -Name 'Spec IIS host regex' -Expected '^delta\.example\.org$' -Actual $spec.IisHostRegex
Assert-Equal -Name 'Spec IIS origin regex' -Expected '^https://delta\.example\.org$' -Actual $spec.IisOriginRegex
Assert-Equal -Name 'Spec NGINX map key' -Expected '~*^https\|delta\.example\.org\|https://delta\.example\.org$' -Actual $spec.NginxMapKey

foreach ($case in @(
    @('http://localhost:3000/{R:1}', 3000, $true), @('http://127.0.0.1:3000', 3000, $true), @('http://[::1]:3000/', 3000, $true),
    @('HTTP://LOCALHOST:3000/x', 3000, $true), @('http://localhost:30001/', 3000, $false), @('http://localhost:3000x/', 3000, $false),
    @('http://example.org:3000/', 3000, $false), @('http://localhost/{R:1}', 3000, $false), @('', 3000, $false))) {
    Assert-Equal -Name "Backend target '$($case[0])' on port $($case[1])" -Expected $case[2] -Actual (Test-DeltaBackendTargetUrl -Url $case[0] -Port $case[1])
}

# ---------------------------------------------------------------------------
Write-TestGroup 'Pattern semantics (exact origin only)'
# ---------------------------------------------------------------------------
# IIS URL Rewrite patterns are case-insensitive by default; the NGINX map key
# uses ~* (case-insensitive PCRE). .NET regex with IgnoreCase evaluates the
# same anchored, escaped patterns identically.

$ignoreCase = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
foreach ($case in @(
    @('delta.example.org', $true), @('DELTA.EXAMPLE.ORG', $true), @('deltaXexample.org', $false),
    @('delta.example.org.evil.example', $false), @('evil.delta.example.org', $false), @('delta.example.org:8443', $false), @('', $false))) {
    Assert-Equal -Name "IIS {HTTP_HOST} '$($case[0])'" -Expected $case[1] -Actual ([regex]::IsMatch($case[0], $spec.IisHostRegex, $ignoreCase))
}
foreach ($case in @(
    @('https://delta.example.org', $true), @('HTTPS://Delta.Example.Org', $true), @('http://delta.example.org', $false),
    @('https://delta.example.org:8443', $false), @('https://delta.example.org.evil.example', $false), @('https://evil.delta.example.org', $false),
    @('https://delta.example.org/x', $false), @('https://evil.example', $false), @('null', $false), @('', $false))) {
    Assert-Equal -Name "IIS {HTTP_ORIGIN} '$($case[0])'" -Expected $case[1] -Actual ([regex]::IsMatch($case[0], $spec.IisOriginRegex, $ignoreCase))
}
$mapRegex = $spec.NginxMapKey.Substring(2)
foreach ($case in @(
    @('https|delta.example.org|https://delta.example.org', $true), @('http|delta.example.org|https://delta.example.org', $false),
    @('https|evil.example|https://delta.example.org', $false), @('https|delta.example.org|https://evil.example', $false),
    @('https|delta.example.org|', $false), @('https|delta.example.org|https://delta.example.org:8443', $false),
    @('https|delta.example.org|null', $false), @('https|delta.example.org|https://delta.example.org|x', $false))) {
    Assert-Equal -Name "NGINX map key '$($case[0])'" -Expected $case[1] -Actual ([regex]::IsMatch($case[0], $mapRegex, $ignoreCase))
}

# ---------------------------------------------------------------------------
Write-TestGroup 'IIS - released v1.0.15 layout'
# ---------------------------------------------------------------------------

$analysis = Get-DeltaIisWebConfigOriginAnalysis -Content $Script:IisV1015 -HostName 'delta.example.org' -BackendPort 3000
Assert-Equal -Name 'v1.0.15 web.config: origin rule Missing' -Expected 'Missing' -Actual $analysis.State
$edit = Set-DeltaIisWebConfigOriginRule -Content $Script:IisV1015 -HostName 'delta.example.org' -BackendPort 3000
Assert-True -Name 'v1.0.15 web.config: changed' -Condition $edit.Changed
Assert-Equal -Name 'v1.0.15 web.config: Current afterwards' -Expected 'Current' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content $edit.Content -HostName 'delta.example.org' -BackendPort 3000).State
Assert-Equal -Name 'v1.0.15 web.config: rule order' -Expected "$($Script:DeltaOriginRuleName)|DELTA Reverse Proxy" -Actual ((Get-RuleNames -Content $edit.Content) -join '|')
$inserted = ((Get-DeltaIisOriginRuleLines -HostName 'delta.example.org') | ForEach-Object -Begin { $i = 0 } -Process { if ($i++ -eq 0) { $_ } else { '                ' + $_ } }) -join "`r`n"
$inserted = $inserted + "`r`n                "
Assert-Equal -Name 'v1.0.15 web.config: the edit only inserts the rule (rest byte-identical)' -Expected $Script:IisV1015 -Actual (Remove-InsertedText -Text $edit.Content -Inserted $inserted)
Assert-Equal -Name 'v1.0.15 web.config: CRLF kept (no lone LF)' -Expected 0 -Actual ([regex]::Matches($edit.Content, "(?<!`r)`n").Count)
Assert-True -Name 'v1.0.15 web.config: XML declaration kept verbatim' -Condition ($edit.Content.StartsWith('<?xml version="1.0" encoding="UTF-8"?>'))
$again = Set-DeltaIisWebConfigOriginRule -Content $edit.Content -HostName 'delta.example.org' -BackendPort 3000
Assert-Equal -Name 'v1.0.15 web.config: second run changes nothing (idempotent)' -Expected $false -Actual $again.Changed
Assert-Equal -Name 'Wrong backend port: NotProxy' -Expected 'NotProxy' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content $Script:IisV1015 -HostName 'delta.example.org' -BackendPort 3001).State
Assert-Equal -Name 'Upper-case binding host produces a lower-case rule' -Expected 'Current' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content (Set-DeltaIisWebConfigOriginRule -Content $Script:IisV1015 -HostName 'DELTA.Example.ORG' -BackendPort 3000).Content -HostName 'delta.example.org' -BackendPort 3000).State

# ---------------------------------------------------------------------------
Write-TestGroup 'IIS - outdated and misplaced rules'
# ---------------------------------------------------------------------------

$stale = Get-DeltaIisWebConfigOriginAnalysis -Content $edit.Content -HostName 'new.example.org' -BackendPort 3000
Assert-Equal -Name 'Host renamed: Stale' -Expected 'Stale' -Actual $stale.State
$renamed = Set-DeltaIisWebConfigOriginRule -Content $edit.Content -HostName 'new.example.org' -BackendPort 3000
Assert-Equal -Name 'Host renamed: Current for the new host' -Expected 'Current' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content $renamed.Content -HostName 'new.example.org' -BackendPort 3000).State
Assert-Equal -Name 'Host renamed: still exactly one origin rule, first' -Expected "$($Script:DeltaOriginRuleName)|DELTA Reverse Proxy" -Actual ((Get-RuleNames -Content $renamed.Content) -join '|')
Assert-True -Name 'Host renamed: old host gone' -Condition (-not $renamed.Content.Contains('delta\.example\.org'))
Assert-Equal -Name 'Host renamed: only the rule text differs' -Expected ($edit.Content.Replace('delta\.example\.org', 'new\.example\.org').Replace('value="http://delta.example.org"', 'value="http://new.example.org"')) -Actual $renamed.Content

# Origin rule placed after the proxy rule: not evaluated (stopProcessing).
$document = New-Object System.Xml.XmlDocument
$document.PreserveWhitespace = $true
$document.LoadXml($edit.Content)
$rules = $document.SelectSingleNode('/configuration/system.webServer/rewrite/rules')
$origin = $rules.SelectSingleNode("rule[@name='$($Script:DeltaOriginRuleName)']")
[void]$rules.RemoveChild($origin)
[void]$rules.AppendChild($origin)
$misplaced = ConvertTo-DeltaXmlText -Document $document
Assert-Equal -Name 'Origin rule after the proxy rule: Stale' -Expected 'Stale' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content $misplaced -HostName 'delta.example.org' -BackendPort 3000).State
$moved = Set-DeltaIisWebConfigOriginRule -Content $misplaced -HostName 'delta.example.org' -BackendPort 3000
Assert-Equal -Name 'Origin rule after the proxy rule: moved before it' -Expected "$($Script:DeltaOriginRuleName)|DELTA Reverse Proxy" -Actual ((Get-RuleNames -Content $moved.Content) -join '|')

# Equivalent rule written differently (attribute order, defaults omitted,
# comment inside) still counts as the validated rule.
$equivalent = $Script:IisV1015.Replace('<rule name="DELTA Reverse Proxy"', (ConvertTo-Crlf @'
<rule stopProcessing="false" name="DELTA Origin (fixed public origin)" enabled="true">
                    <!-- added by hand -->
                    <match url=".*" ignoreCase="true" />
                    <conditions>
                        <add pattern="^on$" input="{HTTPS}" />
                        <add input="{HTTP_HOST}" pattern="^delta\.example\.org$" />
                        <add input="{HTTP_ORIGIN}" pattern="^https://delta\.example\.org$" negate="false" />
                    </conditions>
                    <serverVariables>
                        <set value="http://delta.example.org" name="HTTP_ORIGIN" />
                    </serverVariables>
                    <action type="None" />
                </rule>
                <rule name="DELTA Reverse Proxy"
'@).TrimEnd())
Assert-Equal -Name 'Equivalent rule (attribute order, defaults, comment): Current' -Expected 'Current' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content $equivalent -HostName 'delta.example.org' -BackendPort 3000).State
$widened = $equivalent.Replace('pattern="^https://delta\.example\.org$"', 'pattern="https://delta\.example\.org"')
Assert-Equal -Name 'Unanchored (widened) origin pattern: Stale' -Expected 'Stale' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content $widened -HostName 'delta.example.org' -BackendPort 3000).State
$negated = $equivalent.Replace('pattern="^https://delta\.example\.org$" negate="false"', 'pattern="^https://delta\.example\.org$" negate="true"')
Assert-Equal -Name 'Negated condition: Stale' -Expected 'Stale' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content $negated -HostName 'delta.example.org' -BackendPort 3000).State

# ---------------------------------------------------------------------------
Write-TestGroup 'IIS - custom site layout preserved'
# ---------------------------------------------------------------------------

Assert-Equal -Name 'Custom site: Missing' -Expected 'Missing' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content $Script:IisCustom -HostName 'portal.example.org' -BackendPort 3000).State
$custom = Set-DeltaIisWebConfigOriginRule -Content $Script:IisCustom -HostName 'portal.example.org' -BackendPort 3000
Assert-Equal -Name 'Custom site: origin rule inserted after <clear/>, every custom rule kept in order' `
    -Expected "<clear>|$($Script:DeltaOriginRuleName)|Force HTTPS|Static assets|ReverseProxyInboundRule1|After proxy" -Actual ((Get-RuleNames -Content $custom.Content) -join '|')
Assert-True -Name 'Custom site: 2-space indentation matched' -Condition ($custom.Content.Contains("`n        <rule name=`"$($Script:DeltaOriginRuleName)`"") -and $custom.Content.Contains("`n          <match url=`".*`" />"))
Assert-True -Name 'Custom site: outbound rules and other sections untouched' -Condition ($custom.Content.Contains('<outboundRules>') -and $custom.Content.Contains('<httpErrors errorMode="Detailed" />'))
Assert-Equal -Name 'Custom site: Current afterwards' -Expected 'Current' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content $custom.Content -HostName 'portal.example.org' -BackendPort 3000).State
Assert-Equal -Name 'Custom site: LF line endings kept (no CR added)' -Expected 0 -Actual ([regex]::Matches($custom.Content, "`r").Count)
Assert-True -Name 'Custom site: lower-case XML declaration kept verbatim' -Condition ($custom.Content.StartsWith('<?xml version="1.0" encoding="utf-8"?>'))

# A <clear/> between an earlier rule and the proxy rule: the origin rule must
# follow the clear, or it would be removed from the collection.
$clearBetween = $Script:IisCustom.Replace("        <clear />`n", '').Replace("        <rule name=`"ReverseProxyInboundRule1`"", "        <clear />`n        <rule name=`"ReverseProxyInboundRule1`"")
$clearFixed = Set-DeltaIisWebConfigOriginRule -Content $clearBetween -HostName 'portal.example.org' -BackendPort 3000
Assert-Equal -Name '<clear/> before the proxy rule: origin rule placed after it' `
    -Expected "Force HTTPS|Static assets|<clear>|$($Script:DeltaOriginRuleName)|ReverseProxyInboundRule1|After proxy" -Actual ((Get-RuleNames -Content $clearFixed.Content) -join '|')

# ---------------------------------------------------------------------------
Write-TestGroup 'IIS - unsupported layouts are refused unchanged'
# ---------------------------------------------------------------------------

$twoProxies = $Script:IisCustom.Replace('http://localhost:8080/{R:1}', 'http://localhost:3000/{R:1}')
$inLocation = (ConvertTo-Crlf @'
<?xml version="1.0" encoding="UTF-8"?>
<configuration>
    <location path="app">
        <system.webServer>
            <rewrite>
                <rules>
                    <rule name="p"><match url="(.*)" /><action type="Rewrite" url="http://localhost:3000/{R:1}" /></rule>
                </rules>
            </rewrite>
        </system.webServer>
    </location>
</configuration>
'@)
$customOrigin = $Script:IisV1015.Replace('<set name="HTTP_X_FORWARDED_PORT"', '<set name="HTTP_ORIGIN" value="https://x" /><set name="HTTP_X_FORWARDED_PORT"')
$duplicateNames = $edit.Content.Replace('<rule name="DELTA Reverse Proxy"', "<rule name=`"$($Script:DeltaOriginRuleName)`"><match url=`"x`" /><action type=`"None`" /></rule><rule name=`"DELTA Reverse Proxy`"")
foreach ($case in @(
    @('two rules proxy to DELTA', $twoProxies, 'portal.example.org'),
    @('proxy rule inside <location>', $inLocation, 'delta.example.org'),
    @('another rule already sets HTTP_ORIGIN', $customOrigin, 'delta.example.org'),
    @('duplicate origin rule names', $duplicateNames, 'delta.example.org'),
    @('malformed XML', ($Script:IisV1015 -replace '</rules>', ''), 'delta.example.org'),
    @('wildcard host', $Script:IisV1015, '*.example.org'))) {
    $result = Set-DeltaIisWebConfigOriginRule -Content $case[1] -HostName $case[2] -BackendPort 3000
    Assert-Equal -Name "Unsupported ($($case[0])): state" -Expected 'Unsupported' -Actual $result.StateBefore
    Assert-True -Name "Unsupported ($($case[0])): content unchanged, reason given" -Condition ((-not $result.Changed) -and ($result.Content -ceq $case[1]) -and $result.Reason)
}

# ---------------------------------------------------------------------------
Write-TestGroup 'IIS - template and web.config writer'
# ---------------------------------------------------------------------------

foreach ($hostName in @('delta.example.org', 'localhost', 'Delta-Test.Example.org')) {
    $rendered = Get-RenderedTemplate -RelativePath 'templates\iis\web.config' -HostName $hostName
    Assert-True -Name "Template ($hostName): every token replaced" -Condition (-not $rendered.Contains('__DELTA_'))
    Assert-Equal -Name "Template ($hostName): origin rule Current" -Expected 'Current' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content $rendered -HostName $hostName -BackendPort 3000).State
}
$templateRules = Get-RuleNames -Content (Get-RenderedTemplate -RelativePath 'templates\iis\web.config' -HostName 'delta.example.org')
Assert-Equal -Name 'Template: origin rule first, proxy rule second' -Expected "$($Script:DeltaOriginRuleName)|DELTA Reverse Proxy" -Actual ($templateRules -join '|')

$Script:DeltaInstallPath = Join-Path -Path $Script:TempRoot -ChildPath 'site'
New-Item -Path $Script:DeltaInstallPath -ItemType Directory -Force | Out-Null
$Script:DeltaBackendPort = 3000
$Script:DeltaWebsiteDomain = 'delta.example.org'
New-DeltaIisWebConfig 6>$null | Out-Null
$written = [System.IO.File]::ReadAllText((Join-Path -Path $Script:DeltaInstallPath -ChildPath 'web.config'))
Assert-Equal -Name 'New-DeltaIisWebConfig writes a web.config with the current origin rule' -Expected 'Current' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content $written -HostName 'delta.example.org' -BackendPort 3000).State
Assert-True -Name 'HTTP_ORIGIN is in the server-level allow-list setup-iis.ps1 maintains' -Condition ($Script:DeltaIisRequiredForwardedServerVariables -contains 'HTTP_ORIGIN')

# ---------------------------------------------------------------------------
Write-TestGroup 'NGINX - released v1.0.15 layout'
# ---------------------------------------------------------------------------

$nginx = Get-DeltaNginxOriginAnalysis -Content $Script:NginxV1015Https -BackendPort 3000
Assert-Equal -Name 'v1.0.15 delta.conf (HTTPS): Missing' -Expected 'Missing' -Actual $nginx.State
Assert-Equal -Name 'v1.0.15 delta.conf (HTTPS): host from the TLS server block' -Expected 'delta.example.org' -Actual $nginx.HostName
$nginxEdit = Set-DeltaNginxOriginRule -Content $Script:NginxV1015Https -BackendPort 3000
Assert-True -Name 'v1.0.15 delta.conf: changed' -Condition $nginxEdit.Changed
Assert-Equal -Name 'v1.0.15 delta.conf: Current afterwards' -Expected 'Current' -Actual (Get-DeltaNginxOriginAnalysis -Content $nginxEdit.Content -BackendPort 3000).State
Assert-Equal -Name 'v1.0.15 delta.conf: second run changes nothing (idempotent)' -Expected $false -Actual (Set-DeltaNginxOriginRule -Content $nginxEdit.Content -BackendPort 3000).Changed
$originalLines = @($Script:NginxV1015Https -split "`r`n")
$editedLines = @($nginxEdit.Content -split "`r`n")
$remaining = New-Object System.Collections.Generic.List[string]
$cursor = 0
foreach ($line in $editedLines) {
    if ($cursor -lt $originalLines.Count -and $line -ceq $originalLines[$cursor]) { $cursor++ } else { $remaining.Add($line) }
}
Assert-Equal -Name 'v1.0.15 delta.conf: every original line kept, in order' -Expected $originalLines.Count -Actual $cursor
Assert-True -Name 'v1.0.15 delta.conf: only the map, its comment and the Origin header were added' -Condition (@($remaining | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('#') -and $_ -notmatch '^(map |    default |    "~\*\^https|\}$|        proxy_set_header Origin )' }).Count -eq 0)
Assert-Equal -Name 'v1.0.15 delta.conf: CRLF kept (no lone LF)' -Expected 0 -Actual ([regex]::Matches($nginxEdit.Content, "(?<!`r)`n").Count)
Assert-True -Name 'v1.0.15 delta.conf: map defined before the first server block' -Condition ($nginxEdit.Content.IndexOf('map "$scheme|$host|$http_origin"') -lt $nginxEdit.Content.IndexOf('server {'))
Assert-True -Name 'v1.0.15 delta.conf: Origin header after the last existing header' -Condition ($nginxEdit.Content.IndexOf('proxy_set_header Origin') -gt $nginxEdit.Content.IndexOf('X-Forwarded-Port'))

$renamedConf = $nginxEdit.Content.Replace('server_name  delta.example.org;', 'server_name  new.example.org;')
Assert-Equal -Name 'Host renamed in server_name: Stale' -Expected 'Stale' -Actual (Get-DeltaNginxOriginAnalysis -Content $renamedConf -BackendPort 3000).State
$renamedFix = Set-DeltaNginxOriginRule -Content $renamedConf -BackendPort 3000
Assert-Equal -Name 'Host renamed: Current afterwards' -Expected 'Current' -Actual (Get-DeltaNginxOriginAnalysis -Content $renamedFix.Content -BackendPort 3000).State
Assert-Equal -Name 'Host renamed: map updated in place (one map, one header)' -Expected '1|1' -Actual "$(([regex]::Matches($renamedFix.Content, 'map "')).Count)|$(([regex]::Matches($renamedFix.Content, 'proxy_set_header Origin')).Count)"

$headerOnly = Remove-InsertedText -Text $nginxEdit.Content -Inserted ((ConvertTo-Crlf ((Get-DeltaNginxOriginMapLines -HostName 'delta.example.org') -join "`n")) + "`r`n")
Assert-Equal -Name 'Header present but map missing: Stale (partial)' -Expected 'Stale' -Actual (Get-DeltaNginxOriginAnalysis -Content $headerOnly -BackendPort 3000).State
Assert-Equal -Name 'Header present but map missing: repaired to Current' -Expected 'Current' -Actual (Get-DeltaNginxOriginAnalysis -Content (Set-DeltaNginxOriginRule -Content $headerOnly -BackendPort 3000).Content -BackendPort 3000).State

# ---------------------------------------------------------------------------
Write-TestGroup 'NGINX - custom layouts preserved'
# ---------------------------------------------------------------------------

$multi = $Script:NginxV1015Https.Replace("    location / {", (ConvertTo-Crlf @'
    # a comment with { braces } and ; semicolons
    location /legacy/ {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host $host;
    }

    location /uploads/ {
        client_max_body_size 50m;
        location ~ "\.(pdf|png)$" {
            proxy_pass http://127.0.0.1:3000;
            proxy_set_header Host "$host";
        }
        proxy_pass http://127.0.0.1:3000/;
        proxy_set_header Host $host;
    }

    location / {
'@).TrimEnd()).Replace('listen       443 ssl;', 'listen       443 ssl http2;' + "`r`n" + '    listen       [::]:443 ssl http2;')
$multiAnalysis = Get-DeltaNginxOriginAnalysis -Content $multi -BackendPort 3000
Assert-Equal -Name 'Extra DELTA locations (nested too), IPv6 listen, comments: Missing' -Expected 'Missing' -Actual $multiAnalysis.State
Assert-Equal -Name 'Extra DELTA locations: three DELTA locations found, the non-DELTA one ignored' -Expected 3 -Actual @($multiAnalysis.Locations).Count
$multiFix = Set-DeltaNginxOriginRule -Content $multi -BackendPort 3000
Assert-Equal -Name 'Extra DELTA locations: header added to each DELTA location' -Expected 3 -Actual ([regex]::Matches($multiFix.Content, 'proxy_set_header Origin ')).Count
Assert-Equal -Name 'Extra DELTA locations: Current afterwards' -Expected 'Current' -Actual (Get-DeltaNginxOriginAnalysis -Content $multiFix.Content -BackendPort 3000).State
Assert-True -Name 'Extra DELTA locations: non-DELTA location untouched' -Condition ($multiFix.Content.Contains("proxy_pass http://127.0.0.1:8080;`r`n        proxy_set_header Host `$host;`r`n    }"))

# ---------------------------------------------------------------------------
Write-TestGroup 'NGINX - plain HTTP and unsupported layouts'
# ---------------------------------------------------------------------------

$httpRendered = Get-RenderedTemplate -RelativePath 'templates\nginx\delta-http.conf' -HostName 'delta.example.org'
Assert-Equal -Name 'HTTP-only delta.conf: NotRequired' -Expected 'NotRequired' -Actual (Get-DeltaNginxOriginAnalysis -Content $httpRendered -BackendPort 3000).State
Assert-Equal -Name 'HTTP-only delta.conf: never edited' -Expected $false -Actual (Set-DeltaNginxOriginRule -Content $httpRendered -BackendPort 3000).Changed

$serverLevelHeaders = $Script:NginxV1015Https.Replace("    ssl_certificate     C:/nginx/certs/delta.crt;", "    proxy_set_header X-Real-IP `$remote_addr;`r`n    ssl_certificate     C:/nginx/certs/delta.crt;") -replace '(?m)^        proxy_set_header .*\r\n', ''
foreach ($case in @(
    @('two TLS server blocks', ($Script:NginxV1015Https + "`r`nserver {`r`n    listen 8443 ssl;`r`n    server_name other.example.org;`r`n}`r`n")),
    @('two names in server_name', $Script:NginxV1015Https.Replace('server_name  delta.example.org;', 'server_name  delta.example.org www.delta.example.org;')),
    @('catch-all server_name', $Script:NginxV1015Https.Replace("listen       443 ssl;`r`n    server_name  delta.example.org;", "listen       443 ssl;`r`n    server_name  _;")),
    @('custom Origin header in the location', $Script:NginxV1015Https.Replace('proxy_set_header X-Forwarded-Port  $server_port;', 'proxy_set_header X-Forwarded-Port  $server_port; proxy_set_header Origin $http_origin;')),
    @('Origin header at server level', $Script:NginxV1015Https.Replace("    location / {", "    proxy_set_header Origin `"`";`r`n    location / {")),
    @('location relies on inherited headers', $serverLevelHeaders),
    @('no DELTA location (other port)', $Script:NginxV1015Https.Replace('localhost:3000', 'localhost:3001')),
    @('unbalanced braces', $Script:NginxV1015Https.TrimEnd().TrimEnd('}')),
    @('map defined twice', ($nginxEdit.Content + "`r`n" + ((Get-DeltaNginxOriginMapLines -HostName 'delta.example.org') -join "`r`n")))
)) {
    $result = Set-DeltaNginxOriginRule -Content $case[1] -BackendPort 3000
    Assert-Equal -Name "Unsupported ($($case[0])): state" -Expected 'Unsupported' -Actual $result.StateBefore
    Assert-True -Name "Unsupported ($($case[0])): content unchanged, reason given" -Condition ((-not $result.Changed) -and ($result.Content -ceq $case[1]) -and $result.Reason)
}

# ---------------------------------------------------------------------------
Write-TestGroup 'NGINX - template'
# ---------------------------------------------------------------------------

foreach ($hostName in @('delta.example.org', 'localhost', 'Delta-Test.Example.org')) {
    $rendered = Get-RenderedTemplate -RelativePath 'templates\nginx\delta-https.conf' -HostName $hostName
    Assert-True -Name "HTTPS template ($hostName): every token replaced" -Condition (-not $rendered.Contains('__DELTA_'))
    Assert-Equal -Name "HTTPS template ($hostName): origin rule Current" -Expected 'Current' -Actual (Get-DeltaNginxOriginAnalysis -Content $rendered -BackendPort 3000).State
}
# Checked on the bytes: .NET Framework's culture-sensitive StartsWith treats
# U+FEFF as ignorable and would match any string.
$bomProbe = Join-Path -Path $Script:TempRoot -ChildPath 'bom-probe.conf'
$probeReplacements = @{ '__DELTA_BACKEND_PORT__' = 3000; '__DELTA_SERVER_NAME__' = 'delta.example.org'; '__DELTA_ENV_PATH__' = 'C:\DELTA\.env' } + (Get-DeltaOriginTemplateReplacements -HostName 'delta.example.org')
Write-DeltaTemplateFile -TemplatePath (Join-Path -Path $Script:ProjectRoot -ChildPath 'templates\nginx\delta-https.conf') -DestinationPath $bomProbe -Description 'test render' -Replacements $probeReplacements | Out-Null
$probeBytes = [System.IO.File]::ReadAllBytes($bomProbe)
Assert-True -Name 'HTTPS template: no byte-order mark (nginx rejects one)' -Condition (-not ($probeBytes[0] -eq 0xEF -and $probeBytes[1] -eq 0xBB -and $probeBytes[2] -eq 0xBF))

# ---------------------------------------------------------------------------
Write-TestGroup 'Topology classification'
# ---------------------------------------------------------------------------

foreach ($case in @(
    @('TLS at proxy, certificate present', $true, $true, 'https://delta.example.org', 'TlsAtProxy'),
    @('TLS binding, certificate missing', $true, $false, 'https://delta.example.org', 'Ambiguous'),
    @('no TLS, PUBLIC_URL https for the host (WAF/LB offload)', $false, $true, 'https://delta.example.org', 'UpstreamTls'),
    @('no TLS, PUBLIC_URL https quoted and upper-case', $false, $true, '"https://DELTA.example.org/"', 'UpstreamTls'),
    @('no TLS, PUBLIC_URL https for another host', $false, $true, 'https://other.example.org', 'PlainHttp'),
    @('no TLS, PUBLIC_URL http', $false, $true, 'http://delta.example.org', 'PlainHttp'),
    @('no TLS, PUBLIC_URL localhost default', $false, $true, 'http://localhost:3000', 'PlainHttp'),
    @('no TLS, no PUBLIC_URL', $false, $true, $null, 'PlainHttp'),
    @('no TLS, PUBLIC_URL unparseable', $false, $true, 'not a url', 'PlainHttp'))) {
    Assert-Equal -Name "Topology: $($case[0])" -Expected $case[4] -Actual (Resolve-DeltaProxyTopology -HostName 'delta.example.org' -HasTlsForHost $case[1] -CertificatePresent $case[2] -PublicUrl $case[3]).Topology
}

# ---------------------------------------------------------------------------
Write-TestGroup 'IIS - HTTPS-only rule'
# ---------------------------------------------------------------------------

$withOrigin = $edit.Content   # v1.0.15 layout + origin rule (from the group above)
Assert-Equal -Name 'HTTPS-only wanted, absent: Missing' -Expected 'Missing' -Actual (Get-DeltaIisWebConfigHttpsOnlyAnalysis -Content $withOrigin -HostName 'delta.example.org' -BackendPort 3000 -Wanted $true).State
Assert-Equal -Name 'HTTPS-only not wanted, absent: Current' -Expected 'Current' -Actual (Get-DeltaIisWebConfigHttpsOnlyAnalysis -Content $withOrigin -HostName 'delta.example.org' -BackendPort 3000 -Wanted $false).State
$https = Set-DeltaIisWebConfigHttpsOnlyRule -Content $withOrigin -HostName 'delta.example.org' -BackendPort 3000 -Wanted $true
Assert-True -Name 'HTTPS-only added: changed' -Condition $https.Changed
Assert-Equal -Name 'HTTPS-only added: rule order' -Expected "$($Script:DeltaHttpsOnlyRuleName)|$($Script:DeltaOriginRuleName)|DELTA Reverse Proxy" -Actual ((Get-RuleNames -Content $https.Content) -join '|')
Assert-Equal -Name 'HTTPS-only added: Current' -Expected 'Current' -Actual (Get-DeltaIisWebConfigHttpsOnlyAnalysis -Content $https.Content -HostName 'delta.example.org' -BackendPort 3000 -Wanted $true).State
Assert-Equal -Name 'HTTPS-only added: origin rule still Current' -Expected 'Current' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content $https.Content -HostName 'delta.example.org' -BackendPort 3000).State
Assert-Equal -Name 'HTTPS-only: second run changes nothing' -Expected $false -Actual (Set-DeltaIisWebConfigHttpsOnlyRule -Content $https.Content -HostName 'delta.example.org' -BackendPort 3000 -Wanted $true).Changed
$redirectDoc = New-Object System.Xml.XmlDocument
$redirectDoc.LoadXml($https.Content)
$redirectRule = $redirectDoc.SelectSingleNode("//rule[@name='$($Script:DeltaHttpsOnlyRuleName)']")
Assert-Equal -Name 'HTTPS-only: redirects to the exact host, permanent, query kept' -Expected 'Redirect|https://delta.example.org/{R:1}|Permanent|true' -Actual ("$($redirectRule.action.type)|$($redirectRule.action.url)|$($redirectRule.action.redirectType)|$($redirectRule.action.appendQueryString)")
Assert-Equal -Name 'HTTPS-only: only plain HTTP for the exact host, never when X-Forwarded-Proto is https' -Expected '{HTTPS}=^off$|{HTTP_HOST}=^delta\.example\.org$|{HTTP_X_FORWARDED_PROTO}=^https$!' -Actual ((@($redirectRule.SelectNodes('conditions/add') | ForEach-Object { "$($_.input)=$($_.pattern)$(if ($_.GetAttribute('negate') -eq 'true') { '!' })" })) -join '|')
$removed = Set-DeltaIisWebConfigHttpsOnlyRule -Content $https.Content -HostName 'delta.example.org' -BackendPort 3000 -Wanted $false
Assert-True -Name 'HTTPS-only no longer wanted (HTTPS binding gone): removed' -Condition ($removed.Changed -and $removed.StateBefore -eq 'Stale')
Assert-Equal -Name 'HTTPS-only removed: file back to the origin-only content, byte for byte' -Expected $withOrigin -Actual $removed.Content
$renamedHttps = Set-DeltaIisWebConfigHttpsOnlyRule -Content (Set-DeltaIisWebConfigOriginRule -Content $https.Content -HostName 'new.example.org' -BackendPort 3000).Content -HostName 'new.example.org' -BackendPort 3000 -Wanted $true
Assert-Equal -Name 'HTTPS-only: host renamed, updated in place' -Expected "Current|$($Script:DeltaHttpsOnlyRuleName)|$($Script:DeltaOriginRuleName)|DELTA Reverse Proxy" -Actual ("$((Get-DeltaIisWebConfigHttpsOnlyAnalysis -Content $renamedHttps.Content -HostName 'new.example.org' -BackendPort 3000 -Wanted $true).State)|$((Get-RuleNames -Content $renamedHttps.Content) -join '|')")
$customWithOrigin = (Set-DeltaIisWebConfigOriginRule -Content $Script:IisCustom -HostName 'portal.example.org' -BackendPort 3000).Content
$covered = Set-DeltaIisWebConfigHttpsOnlyRule -Content $customWithOrigin -HostName 'portal.example.org' -BackendPort 3000 -Wanted $true
Assert-True -Name 'HTTPS-only: an administrator''s own redirect to https is respected (Covered, unchanged)' -Condition ((-not $covered.Changed) -and $covered.StateBefore -eq 'Covered' -and $covered.Content -ceq $customWithOrigin)
$customNoRedirect = $customWithOrigin.Replace('<action type="Redirect" url="https://{HTTP_HOST}/{R:1}" redirectType="Permanent" />', '<action type="None" />')
$customHttps = Set-DeltaIisWebConfigHttpsOnlyRule -Content $customNoRedirect -HostName 'portal.example.org' -BackendPort 3000 -Wanted $true
Assert-Equal -Name 'HTTPS-only in a custom site: placed after <clear/>, custom rules kept in order' -Expected "<clear>|$($Script:DeltaHttpsOnlyRuleName)|$($Script:DeltaOriginRuleName)|Force HTTPS|Static assets|ReverseProxyInboundRule1|After proxy" -Actual ((Get-RuleNames -Content $customHttps.Content) -join '|')
Assert-Equal -Name 'HTTPS-only on an unsupported layout: unchanged' -Expected 'Unsupported' -Actual (Set-DeltaIisWebConfigHttpsOnlyRule -Content $twoProxies -HostName 'portal.example.org' -BackendPort 3000 -Wanted $true).StateBefore

# ---------------------------------------------------------------------------
Write-TestGroup 'File encoding helpers'
# ---------------------------------------------------------------------------

$bomPath = Join-Path -Path $Script:TempRoot -ChildPath 'bom.config'
[System.IO.File]::WriteAllText($bomPath, $Script:IisV1015, (New-Object System.Text.UTF8Encoding($true)))
$read = Read-DeltaTextFilePreservingEncoding -Path $bomPath
Assert-True -Name 'BOM detected' -Condition $read.HasBom
Assert-Equal -Name 'BOM stripped from text' -Expected $Script:IisV1015 -Actual $read.Text
Write-DeltaTextFilePreservingEncoding -Path $bomPath -Text $read.Text -HasBom $read.HasBom
Assert-Equal -Name 'BOM written back (byte-identical round trip)' -Expected ([Convert]::ToBase64String($read.Bytes)) -Actual ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes($bomPath)))

$appRootForBackups = Join-Path -Path $Script:TempRoot -ChildPath 'DELTA'
$firstBackup = New-DeltaOriginBackupDirectory -AppRoot $appRootForBackups
$secondBackup = New-DeltaOriginBackupDirectory -AppRoot $appRootForBackups
Assert-True -Name 'Backup folders: two runs in the same second never share a folder' -Condition (($firstBackup -ne $secondBackup) -and (Test-Path $firstBackup) -and (Test-Path $secondBackup))
Assert-True -Name 'Backup folders: next to the application, under <AppRoot>-backups' -Condition ($firstBackup.StartsWith("$appRootForBackups-backups\proxy-origin-"))

# ---------------------------------------------------------------------------
Write-TestGroup 'NGINX repair - backup, validation and rollback (stubbed NGINX)'
# ---------------------------------------------------------------------------

$Script:NginxHome = Join-Path -Path $Script:TempRoot -ChildPath 'nginx'
$Script:NginxExePath = Join-Path -Path $Script:NginxHome -ChildPath 'nginx.exe'
$Script:NginxConfDirectory = Join-Path -Path $Script:NginxHome -ChildPath 'conf'
$Script:NginxMainConfigPath = Join-Path -Path $Script:NginxConfDirectory -ChildPath 'nginx.conf'
$Script:NginxConfDDirectory = Join-Path -Path $Script:NginxConfDirectory -ChildPath 'conf.d'
$Script:DeltaVHostConfigPath = Join-Path -Path $Script:NginxConfDDirectory -ChildPath 'delta.conf'
New-Item -Path $Script:NginxConfDDirectory -ItemType Directory -Force | Out-Null
[System.IO.File]::WriteAllText($Script:NginxExePath, 'stub')
[System.IO.File]::WriteAllText($Script:NginxMainConfigPath, "http {`r`n    include conf.d/*.conf;`r`n}`r`n")
$v1015Owned = $Script:NginxV1015Https.Replace('(header shortened)', $Script:DeltaNginxVHostOwnershipMarker)

$Script:StubNginxTestPasses = $true
$Script:StubNginxState = 'Running'
$Script:StubReloads = 0
$Script:StubReloadFails = $false
function Invoke-DeltaNginxConfigurationTest { return [PSCustomObject]@{ Passed = $Script:StubNginxTestPasses; Output = 'stub nginx -t' } }
function Get-DeltaNginxRuntimeState { return [PSCustomObject]@{ State = $Script:StubNginxState; ManagedProcesses = @() } }
function Send-DeltaNginxSignal { param([string]$Signal) $Script:StubReloads++; if ($Script:StubReloadFails -and $Script:StubReloads -eq 1) { throw 'stub reload failure' } }
function Start-Sleep { param([int]$Seconds) }

function Reset-NginxStub {
    param([string]$Content)
    [System.IO.File]::WriteAllText($Script:DeltaVHostConfigPath, $Content)
    $Script:StubNginxTestPasses = $true; $Script:StubNginxState = 'Running'; $Script:StubReloads = 0; $Script:StubReloadFails = $false
    $backup = Join-Path -Path $Script:TempRoot -ChildPath ('backup-' + [guid]::NewGuid().ToString('N'))
    New-Item -Path $backup -ItemType Directory -Force | Out-Null
    return $backup
}

$backupDir = Reset-NginxStub -Content $v1015Owned
$candidates = @(Get-DeltaNginxOriginCandidate -BackendPort 3000)
Assert-Equal -Name 'Candidate: owned v1.0.15 delta.conf is Repairable' -Expected 'Repairable' -Actual (($candidates | Where-Object { $_.Target -eq 'delta.conf' }).State)
$result = Invoke-DeltaNginxOriginRuleRepair -Candidate ($candidates | Where-Object { $_.Target -eq 'delta.conf' }) -BackendPort 3000 -BackupDirectory $backupDir
Assert-Equal -Name 'Repair (running NGINX): Changed' -Expected 'Changed' -Actual $result.State
Assert-Equal -Name 'Repair (running NGINX): reloaded once' -Expected 1 -Actual $Script:StubReloads
Assert-Equal -Name 'Repair: delta.conf now Current' -Expected 'Current' -Actual (Get-DeltaNginxOriginAnalysis -Content ([System.IO.File]::ReadAllText($Script:DeltaVHostConfigPath)) -BackendPort 3000).State
Assert-Equal -Name 'Repair: backup is the original, byte for byte' -Expected $v1015Owned -Actual ([System.IO.File]::ReadAllText((Join-Path $backupDir 'nginx-delta.conf')))
Assert-True -Name 'Repair: RESTORE.txt written' -Condition (Test-Path -LiteralPath (Join-Path $backupDir 'RESTORE.txt'))
Assert-Equal -Name 'Repair: no backup left inside conf.d' -Expected 1 -Actual @(Get-ChildItem -LiteralPath $Script:NginxConfDDirectory -File).Count

$backupDir = Reset-NginxStub -Content $v1015Owned
$Script:StubNginxTestPasses = $false
$result = Invoke-DeltaNginxOriginRuleRepair -Candidate ($candidates | Where-Object { $_.Target -eq 'delta.conf' }) -BackendPort 3000 -BackupDirectory $backupDir
Assert-Equal -Name 'nginx -t rejects the change: Failed' -Expected 'Failed' -Actual $result.State
Assert-Equal -Name 'nginx -t rejects the change: delta.conf restored byte for byte' -Expected $v1015Owned -Actual ([System.IO.File]::ReadAllText($Script:DeltaVHostConfigPath))

$backupDir = Reset-NginxStub -Content $v1015Owned
$Script:StubReloadFails = $true
$result = Invoke-DeltaNginxOriginRuleRepair -Candidate ($candidates | Where-Object { $_.Target -eq 'delta.conf' }) -BackendPort 3000 -BackupDirectory $backupDir
Assert-Equal -Name 'Reload fails: Failed' -Expected 'Failed' -Actual $result.State
Assert-Equal -Name 'Reload fails: delta.conf restored and NGINX reloaded onto it' -Expected "$v1015Owned|2" -Actual "$([System.IO.File]::ReadAllText($Script:DeltaVHostConfigPath))|$($Script:StubReloads)"

$backupDir = Reset-NginxStub -Content $v1015Owned
$Script:StubNginxState = 'Stopped'
$result = Invoke-DeltaNginxOriginRuleRepair -Candidate ($candidates | Where-Object { $_.Target -eq 'delta.conf' }) -BackendPort 3000 -BackupDirectory $backupDir
Assert-Equal -Name 'Stopped NGINX: Changed without a reload' -Expected 'Changed|0' -Actual "$($result.State)|$($Script:StubReloads)"

[void](Reset-NginxStub -Content $Script:NginxV1015Https.Replace('# DELTA - NGINX Reverse Proxy Configuration (HTTPS)', '# hand-written vhost'))
Assert-Equal -Name 'Candidate: delta.conf without the DELTA marker is not edited' -Expected 'Unsupported' -Actual (@(Get-DeltaNginxOriginCandidate -BackendPort 3000) | Where-Object { $_.Target -eq 'delta.conf' }).State
[void](Reset-NginxStub -Content $v1015Owned)
[System.IO.File]::WriteAllText((Join-Path $Script:NginxConfDDirectory 'other.conf'), "server {`r`n    listen 8081;`r`n    location / { proxy_pass http://localhost:3000; }`r`n}`r`n")
Assert-Equal -Name 'Candidate: another conf.d file proxying to DELTA is reported, not edited' -Expected 'Unsupported' -Actual (@(Get-DeltaNginxOriginCandidate -BackendPort 3000) | Where-Object { $_.Target -eq 'other.conf' }).State

# ---------------------------------------------------------------------------
Write-TestGroup 'IIS repair - backup, validation and rollback (stubbed IIS)'
# ---------------------------------------------------------------------------

$Script:StubAllowed = New-Object System.Collections.Generic.List[string]
$Script:StubIisReportsRule = $true
function Get-DeltaIisAllowedServerVariableNames { return ,@($Script:StubAllowed) }
function Set-DeltaIisServerVariableAllowed {
    param([string]$Name, [switch]$Remove)
    if ($Remove) { return $Script:StubAllowed.Remove($Name) }
    if ($Script:StubAllowed.Contains($Name)) { return $false }
    $Script:StubAllowed.Add($Name); return $true
}
function Get-DeltaIisServerManager {
    $collection = if ($Script:StubIisReportsRule) {
        @(foreach ($name in (Get-RuleNames -Content ([System.IO.File]::ReadAllText($Script:StubWebConfig)))) {
            $item = New-Object PSObject
            $item | Add-Member -MemberType NoteProperty -Name RuleName -Value $name
            $item | Add-Member -MemberType ScriptMethod -Name GetAttributeValue -Value { param($n) $this.RuleName }
            $item
        })
    } else { @() }
    $section = New-Object PSObject
    $section | Add-Member -MemberType NoteProperty -Name Items -Value $collection
    $section | Add-Member -MemberType ScriptMethod -Name GetCollection -Value { ,$this.Items }
    $configuration = New-Object PSObject
    $configuration | Add-Member -MemberType NoteProperty -Name Section -Value $section
    $configuration | Add-Member -MemberType ScriptMethod -Name GetSection -Value { param($p) $this.Section }
    $manager = New-Object PSObject
    $manager | Add-Member -MemberType NoteProperty -Name Configuration -Value $configuration
    $manager | Add-Member -MemberType ScriptMethod -Name GetWebConfiguration -Value { param($s) $this.Configuration }
    return $manager
}

$Script:StubWebConfig = Join-Path -Path $Script:TempRoot -ChildPath 'iis-web.config'
[System.IO.File]::WriteAllText($Script:StubWebConfig, $Script:IisV1015, (New-Object System.Text.UTF8Encoding($true)))
$originalBytes = [System.IO.File]::ReadAllBytes($Script:StubWebConfig)
$iisCandidate = New-DeltaOriginResult -Provider IIS -Target "site 'DELTA'" -SiteName 'DELTA' -HostName 'delta.example.org' -State Repairable -ConfigPath $Script:StubWebConfig
$backupDir = Join-Path -Path $Script:TempRoot -ChildPath 'iis-backup-1'
New-Item -Path $backupDir -ItemType Directory -Force | Out-Null
$result = Invoke-DeltaIisOriginRuleRepair -Candidate $iisCandidate -BackendPort 3000 -BackupDirectory $backupDir
Assert-Equal -Name 'IIS repair: Changed' -Expected 'Changed' -Actual $result.State
Assert-True -Name 'IIS repair: HTTP_ORIGIN permitted' -Condition ($Script:StubAllowed.Contains('HTTP_ORIGIN'))
Assert-Equal -Name 'IIS repair: web.config Current' -Expected 'Current' -Actual (Get-DeltaIisWebConfigOriginAnalysis -Content (Read-DeltaTextFilePreservingEncoding -Path $Script:StubWebConfig).Text -HostName 'delta.example.org' -BackendPort 3000).State
Assert-True -Name 'IIS repair: byte-order mark kept' -Condition (Read-DeltaTextFilePreservingEncoding -Path $Script:StubWebConfig).HasBom
Assert-Equal -Name 'IIS repair: backup is the original, byte for byte' -Expected ([Convert]::ToBase64String($originalBytes)) -Actual ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes((Join-Path $backupDir 'iis-site-DELTA-web.config'))))
$result = Invoke-DeltaIisOriginRuleRepair -Candidate $iisCandidate -BackendPort 3000 -BackupDirectory $backupDir
Assert-Equal -Name 'IIS repair: second run reports Current' -Expected 'Current' -Actual $result.State

[System.IO.File]::WriteAllBytes($Script:StubWebConfig, $originalBytes)
$Script:StubAllowed.Clear()
$Script:StubIisReportsRule = $false
$backupDir = Join-Path -Path $Script:TempRoot -ChildPath 'iis-backup-2'
New-Item -Path $backupDir -ItemType Directory -Force | Out-Null
$result = Invoke-DeltaIisOriginRuleRepair -Candidate $iisCandidate -BackendPort 3000 -BackupDirectory $backupDir
Assert-Equal -Name 'IIS does not confirm the rule: Failed' -Expected 'Failed' -Actual $result.State
Assert-Equal -Name 'IIS does not confirm the rule: web.config restored byte for byte' -Expected ([Convert]::ToBase64String($originalBytes)) -Actual ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Script:StubWebConfig)))
Assert-Equal -Name 'IIS does not confirm the rule: HTTP_ORIGIN added by this run removed again' -Expected $false -Actual ($Script:StubAllowed.Contains('HTTP_ORIGIN'))

[System.IO.File]::WriteAllBytes($Script:StubWebConfig, $originalBytes)
$Script:StubAllowed.Clear()
$Script:StubIisReportsRule = $true
$httpsCandidate = New-DeltaOriginResult -Provider IIS -Target "site 'DELTA'" -SiteName 'DELTA' -HostName 'delta.example.org' -State Repairable -ConfigPath $Script:StubWebConfig -Topology 'TlsAtProxy' -HttpsOnlyWanted $true
$backupDir = Join-Path -Path $Script:TempRoot -ChildPath 'iis-backup-https'
New-Item -Path $backupDir -ItemType Directory -Force | Out-Null
$result = Invoke-DeltaIisOriginRuleRepair -Candidate $httpsCandidate -BackendPort 3000 -BackupDirectory $backupDir
Assert-Equal -Name 'IIS repair with HTTPS-only (TLS at proxy, http binding): Changed' -Expected 'Changed' -Actual $result.State
Assert-Equal -Name 'IIS repair with HTTPS-only: both rules, in order' -Expected "$($Script:DeltaHttpsOnlyRuleName)|$($Script:DeltaOriginRuleName)|DELTA Reverse Proxy" -Actual ((Get-RuleNames -Content (Read-DeltaTextFilePreservingEncoding -Path $Script:StubWebConfig).Text) -join '|')
Assert-True -Name 'IIS repair with HTTPS-only: reason names every change' -Condition ($result.Reason -match 'origin rule inserted' -and $result.Reason -match 'HTTPS-only rule added' -and $result.Reason -match 'HTTP_ORIGIN permitted')
$noHttpsCandidate = New-DeltaOriginResult -Provider IIS -Target "site 'DELTA'" -SiteName 'DELTA' -HostName 'delta.example.org' -State Repairable -ConfigPath $Script:StubWebConfig -Topology 'PlainHttp' -HttpsOnlyWanted $false
$result = Invoke-DeltaIisOriginRuleRepair -Candidate $noHttpsCandidate -BackendPort 3000 -BackupDirectory $backupDir
Assert-Equal -Name 'IIS repair after the HTTPS binding is removed: HTTPS-only rule removed, origin kept' -Expected "Changed|$($Script:DeltaOriginRuleName)|DELTA Reverse Proxy" -Actual ("$($result.State)|$((Get-RuleNames -Content (Read-DeltaTextFilePreservingEncoding -Path $Script:StubWebConfig).Text) -join '|')")

[System.IO.File]::WriteAllBytes($Script:StubWebConfig, $originalBytes)
$Script:StubIisReportsRule = $false
$Script:StubAllowed.Clear(); $Script:StubAllowed.Add('HTTP_ORIGIN')
$backupDir = Join-Path -Path $Script:TempRoot -ChildPath 'iis-backup-3'
New-Item -Path $backupDir -ItemType Directory -Force | Out-Null
$result = Invoke-DeltaIisOriginRuleRepair -Candidate $iisCandidate -BackendPort 3000 -BackupDirectory $backupDir
Assert-Equal -Name 'Rollback never removes an HTTP_ORIGIN entry that was already there' -Expected 'Failed|True' -Actual "$($result.State)|$($Script:StubAllowed.Contains('HTTP_ORIGIN'))"

# ---------------------------------------------------------------------------
Write-TestGroup 'Lifecycle - runtime probe verdicts'
# ---------------------------------------------------------------------------

foreach ($case in @(
    @('400', 'Bad Request', 'Rejected', 'React Router origin refusal (plain body)'),
    @('400', "Bad Request`r`n", 'Rejected', 'origin refusal with a trailing newline'),
    @('400', '[{"_1":2},"error",["SanitizedError",3,4,-7],"Error","Unexpected Server Error"]', 'Rejected', 'origin refusal of a .data POST (body recorded in the test environment)'),
    @('400', '[{"_1":2},"data",{"_3":4},"errors",{"_5":6},"general",[7],"Email or password do not match"]', 'Accepted', '.data POST past the origin check (body recorded in the test environment)'),
    @('400', '<html>...CSRF validation failed. Please ensure...</html>', 'Accepted', 'origin passed, CSRF refused by the action'),
    @('400', '{"errors":{"general":["Email or password do not match"]}}', 'Accepted', 'origin passed, credentials refused'),
    @('502', 'Bad Gateway', 'Unknown', 'proxy error'),
    @('200', '<html>login page</html>', 'Unknown', 'unexpected page'),
    @($null, '', 'Unknown', 'no answer'))) {
    Assert-Equal -Name "Probe verdict: $($case[3])" -Expected $case[2] -Actual (Get-DeltaOriginProbeVerdict -Status $case[0] -Body $case[1])
}

# ---------------------------------------------------------------------------
Write-TestGroup 'Lifecycle - exact removal of the installer-managed rule'
# ---------------------------------------------------------------------------

$iisWithRule = (Set-DeltaIisWebConfigOriginRule -Content $Script:IisV1015 -HostName 'delta.example.org' -BackendPort 3000).Content
$iisRemoved = Remove-DeltaIisWebConfigOriginRule -Content $iisWithRule -HostName 'delta.example.org' -BackendPort 3000
Assert-True -Name 'IIS removal: changed' -Condition $iisRemoved.Changed
Assert-Equal -Name 'IIS removal: web.config back to the released v1.0.15 layout, byte for byte' -Expected $Script:IisV1015 -Actual $iisRemoved.Content
$iisBoth = (Set-DeltaIisWebConfigHttpsOnlyRule -Content $iisWithRule -HostName 'delta.example.org' -BackendPort 3000 -Wanted $true).Content
Assert-Equal -Name 'IIS removal keeps the HTTPS-only rule' -Expected "$($Script:DeltaHttpsOnlyRuleName)|DELTA Reverse Proxy" -Actual ((Get-RuleNames -Content (Remove-DeltaIisWebConfigOriginRule -Content $iisBoth -HostName 'delta.example.org' -BackendPort 3000).Content) -join '|')
$iisHandEdited = $iisWithRule.Replace('value="http://delta.example.org"', 'value="http://delta.example.org:8080"')
$refused = Remove-DeltaIisWebConfigOriginRule -Content $iisHandEdited -HostName 'delta.example.org' -BackendPort 3000
Assert-True -Name 'IIS removal: a hand-changed rule is NOT removed (reported)' -Condition ((-not $refused.Changed) -and $refused.StateBefore -eq 'Stale' -and $refused.Content -ceq $iisHandEdited -and $refused.Reason -match 'not removed')
Assert-Equal -Name 'IIS removal: nothing to remove when absent' -Expected $false -Actual (Remove-DeltaIisWebConfigOriginRule -Content $Script:IisV1015 -HostName 'delta.example.org' -BackendPort 3000).Changed
$customRule = (Set-DeltaIisWebConfigOriginRule -Content $Script:IisCustom -HostName 'portal.example.org' -BackendPort 3000).Content
Assert-Equal -Name 'IIS removal in a custom site: every custom rule kept, file back to the original' -Expected $Script:IisCustom -Actual (Remove-DeltaIisWebConfigOriginRule -Content $customRule -HostName 'portal.example.org' -BackendPort 3000).Content
$templateIis = Get-RenderedTemplate -RelativePath 'templates\iis\web.config' -HostName 'delta.example.org'
$templateIisRemoved = Remove-DeltaIisWebConfigOriginRule -Content $templateIis -HostName 'delta.example.org' -BackendPort 3000
Assert-Equal -Name 'IIS removal from a fresh template: only the proxy rule remains' -Expected 'Missing|DELTA Reverse Proxy' -Actual ("$((Get-DeltaIisWebConfigOriginAnalysis -Content $templateIisRemoved.Content -HostName 'delta.example.org' -BackendPort 3000).State)|$((Get-RuleNames -Content $templateIisRemoved.Content) -join '|')")

$ngxRemoved = Remove-DeltaNginxOriginRule -Content $nginxEdit.Content -BackendPort 3000
Assert-True -Name 'NGINX removal: changed' -Condition $ngxRemoved.Changed
Assert-Equal -Name 'NGINX removal: delta.conf back to the released v1.0.15 layout, byte for byte' -Expected $Script:NginxV1015Https -Actual $ngxRemoved.Content
Assert-Equal -Name 'NGINX removal with extra DELTA locations: back to the original, byte for byte' -Expected $multi -Actual (Remove-DeltaNginxOriginRule -Content $multiFix.Content -BackendPort 3000).Content
$templateNgx = Get-RenderedTemplate -RelativePath 'templates\nginx\delta-https.conf' -HostName 'delta.example.org'
$templateNgxRemoved = Remove-DeltaNginxOriginRule -Content $templateNgx -BackendPort 3000
Assert-Equal -Name 'NGINX removal from a fresh template: rule gone, marker comments gone, the rest parses' -Expected 'Missing|0|0' -Actual ("$((Get-DeltaNginxOriginAnalysis -Content $templateNgxRemoved.Content -BackendPort 3000).State)|$(([regex]::Matches($templateNgxRemoved.Content, 'delta_proxy_origin')).Count)|$(([regex]::Matches($templateNgxRemoved.Content, [regex]::Escape($Script:DeltaOriginRuleName))).Count)")
$ngxHandEdited = $nginxEdit.Content.Replace('"http://delta.example.org";', '"http://other.example.org";')
$ngxRefused = Remove-DeltaNginxOriginRule -Content $ngxHandEdited -BackendPort 3000
Assert-True -Name 'NGINX removal: a changed map is NOT removed (reported)' -Condition ((-not $ngxRefused.Changed) -and $ngxRefused.Content -ceq $ngxHandEdited -and $ngxRefused.Reason -match 'not removed')
Assert-Equal -Name 'NGINX removal: HTTP-only vhost untouched' -Expected $false -Actual (Remove-DeltaNginxOriginRule -Content $httpRendered -BackendPort 3000).Changed

# ---------------------------------------------------------------------------
Write-TestGroup 'Lifecycle - retirement with validation and rollback (stubbed probes)'
# ---------------------------------------------------------------------------

$Script:StubProbeVerdict = 'Accepted'
$Script:StubProbeCalls = New-Object System.Collections.Generic.List[string]
function Invoke-DeltaOriginProbe { param([string]$Mode, [string]$HostName, [int]$BackendPort, [int]$HttpsPort = 443) $Script:StubProbeCalls.Add($Mode); return [PSCustomObject]@{ Mode = $Mode; Verdict = $Script:StubProbeVerdict; Status = '400'; Detail = 'stub' } }

# IIS: success
[System.IO.File]::WriteAllText($Script:StubWebConfig, $iisWithRule, (New-Object System.Text.UTF8Encoding($true)))
$withRuleBytes = [System.IO.File]::ReadAllBytes($Script:StubWebConfig)
$Script:StubIisReportsRule = $true
$retireCandidate = New-DeltaOriginResult -Provider IIS -Target "site 'DELTA'" -SiteName 'DELTA' -HostName 'delta.example.org' -State Retirable -ConfigPath $Script:StubWebConfig -Topology 'TlsAtProxy' -OriginWanted $false
$retireBackup = Join-Path -Path $Script:TempRoot -ChildPath 'retire-iis'
New-Item -Path $retireBackup -ItemType Directory -Force | Out-Null
$result = Invoke-DeltaIisOriginRuleRetirement -Candidate $retireCandidate -BackendPort 3000 -BackupDirectory $retireBackup
Assert-Equal -Name 'IIS retirement (login path accepted without the rule): Retired' -Expected 'Retired' -Actual $result.State
Assert-Equal -Name 'IIS retirement: rule removed, rest of web.config unchanged' -Expected $Script:IisV1015 -Actual (Read-DeltaTextFilePreservingEncoding -Path $Script:StubWebConfig).Text
Assert-Equal -Name 'IIS retirement: backup kept, byte for byte' -Expected ([Convert]::ToBase64String($withRuleBytes)) -Actual ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes((Join-Path $retireBackup 'iis-site-DELTA-web.config.before-retirement'))))
Assert-True -Name 'IIS retirement: the login path was validated through the proxy' -Condition ($Script:StubProbeCalls -contains 'Proxy')

# IIS: validation fails -> rollback
[System.IO.File]::WriteAllBytes($Script:StubWebConfig, $withRuleBytes)
$Script:StubProbeVerdict = 'Rejected'
$result = Invoke-DeltaIisOriginRuleRetirement -Candidate $retireCandidate -BackendPort 3000 -BackupDirectory $retireBackup
Assert-Equal -Name 'IIS retirement, login path refused afterwards: Failed' -Expected 'Failed' -Actual $result.State
Assert-Equal -Name 'IIS retirement rollback: web.config restored byte for byte' -Expected ([Convert]::ToBase64String($withRuleBytes)) -Actual ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Script:StubWebConfig)))
$handBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($iisHandEdited)
[System.IO.File]::WriteAllBytes($Script:StubWebConfig, $handBytes)
Assert-Equal -Name 'IIS retirement refuses a hand-changed rule (Unsupported, file untouched)' -Expected "Unsupported|$([Convert]::ToBase64String($handBytes))" -Actual ("$((Invoke-DeltaIisOriginRuleRetirement -Candidate $retireCandidate -BackendPort 3000 -BackupDirectory $retireBackup).State)|$([Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Script:StubWebConfig)))")
$Script:StubIisReportsRule = $false

# NGINX: success, rollback, stopped
$ngxOwned = $nginxEdit.Content.Replace('(header shortened)', $Script:DeltaNginxVHostOwnershipMarker)
$ngxOwnedOriginal = $Script:NginxV1015Https.Replace('(header shortened)', $Script:DeltaNginxVHostOwnershipMarker)
$ngxCandidate = New-DeltaOriginResult -Provider NGINX -Target 'delta.conf' -HostName 'delta.example.org' -State Retirable -ConfigPath $Script:DeltaVHostConfigPath -Topology 'TlsAtProxy' -OriginWanted $false
$retireBackup = Reset-NginxStub -Content $ngxOwned
$Script:StubProbeVerdict = 'Accepted'
$result = Invoke-DeltaNginxOriginRuleRetirement -Candidate $ngxCandidate -BackendPort 3000 -BackupDirectory $retireBackup
Assert-Equal -Name 'NGINX retirement: Retired, NGINX reloaded once' -Expected 'Retired|1' -Actual "$($result.State)|$($Script:StubReloads)"
Assert-Equal -Name 'NGINX retirement: delta.conf back to the released layout, byte for byte' -Expected $ngxOwnedOriginal -Actual ([System.IO.File]::ReadAllText($Script:DeltaVHostConfigPath))
Assert-True -Name 'NGINX retirement: backup kept outside conf.d' -Condition ((Test-Path (Join-Path $retireBackup 'nginx-delta.conf.before-retirement')) -and @(Get-ChildItem -LiteralPath $Script:NginxConfDDirectory -File -Filter '*.conf' | Where-Object { $_.Name -ne 'other.conf' }).Count -eq 1)
$retireBackup = Reset-NginxStub -Content $ngxOwned
$Script:StubProbeVerdict = 'Rejected'
$result = Invoke-DeltaNginxOriginRuleRetirement -Candidate $ngxCandidate -BackendPort 3000 -BackupDirectory $retireBackup
Assert-Equal -Name 'NGINX retirement, login path refused afterwards: Failed, restored, reloaded back' -Expected "Failed|$ngxOwned|2" -Actual "$($result.State)|$([System.IO.File]::ReadAllText($Script:DeltaVHostConfigPath))|$($Script:StubReloads)"
$retireBackup = Reset-NginxStub -Content $ngxOwned
$Script:StubNginxState = 'Stopped'
Assert-Equal -Name 'NGINX retirement refused while NGINX is stopped (cannot validate)' -Expected "Unsupported|$ngxOwned" -Actual "$((Invoke-DeltaNginxOriginRuleRetirement -Candidate $ngxCandidate -BackendPort 3000 -BackupDirectory $retireBackup).State)|$([System.IO.File]::ReadAllText($Script:DeltaVHostConfigPath))"

# ---------------------------------------------------------------------------
Write-TestGroup 'Lifecycle - decision for a runtime that handles the proxy itself'
# ---------------------------------------------------------------------------

[System.IO.File]::WriteAllText($Script:StubWebConfig, $iisWithRule)
$iisResult = New-DeltaOriginResult -Provider IIS -Target "site 'DELTA'" -SiteName 'DELTA' -HostName 'delta.example.org' -State Current -ConfigPath $Script:StubWebConfig -Topology 'PlainHttp'
Assert-Equal -Name 'Proxy-aware runtime + installer rule present (IIS): Retirable' -Expected 'Retirable' -Actual (Convert-DeltaOriginResultForProxyAwareRuntime -Result $iisResult -BackendPort 3000).State
[System.IO.File]::WriteAllText($Script:StubWebConfig, $Script:IisV1015)
Assert-Equal -Name 'Proxy-aware runtime + no rule (IIS): NotRequired, the rule is never added' -Expected 'NotRequired' -Actual (Convert-DeltaOriginResultForProxyAwareRuntime -Result $iisResult -BackendPort 3000).State
$iisHttpsResult = New-DeltaOriginResult -Provider IIS -Target "site 'DELTA'" -SiteName 'DELTA' -HostName 'delta.example.org' -State Repairable -ConfigPath $Script:StubWebConfig -Topology 'TlsAtProxy' -HttpsOnlyWanted $true
$converted = Convert-DeltaOriginResultForProxyAwareRuntime -Result $iisHttpsResult -BackendPort 3000
Assert-Equal -Name 'Proxy-aware runtime + HTTPS-only still due (IIS): Repairable without the origin rule' -Expected 'Repairable|False' -Actual "$($converted.State)|$($converted.OriginWanted)"
[System.IO.File]::WriteAllText($Script:StubWebConfig, $iisHandEdited)
Assert-Equal -Name 'Proxy-aware runtime + hand-changed rule (IIS): Unsupported, never removed' -Expected 'Unsupported' -Actual (Convert-DeltaOriginResultForProxyAwareRuntime -Result $iisResult -BackendPort 3000).State
[System.IO.File]::WriteAllText($Script:DeltaVHostConfigPath, $ngxOwned)
$ngxResult = New-DeltaOriginResult -Provider NGINX -Target 'delta.conf' -HostName 'delta.example.org' -State Current -ConfigPath $Script:DeltaVHostConfigPath -Topology 'TlsAtProxy'
Assert-Equal -Name 'Proxy-aware runtime + installer rule present (NGINX): Retirable' -Expected 'Retirable' -Actual (Convert-DeltaOriginResultForProxyAwareRuntime -Result $ngxResult -BackendPort 3000).State
[System.IO.File]::WriteAllText($Script:DeltaVHostConfigPath, $ngxOwnedOriginal)
Assert-Equal -Name 'Proxy-aware runtime + no rule (NGINX): NotRequired' -Expected 'NotRequired' -Actual (Convert-DeltaOriginResultForProxyAwareRuntime -Result $ngxResult -BackendPort 3000).State

# IIS repair with OriginWanted false applies the HTTPS-only rule only
[System.IO.File]::WriteAllBytes($Script:StubWebConfig, $originalBytes)
$Script:StubAllowed.Clear()
$Script:StubIisReportsRule = $true
$result = Invoke-DeltaIisOriginRuleRepair -Candidate $converted -BackendPort 3000 -BackupDirectory $retireBackup
Assert-Equal -Name 'IIS repair for a proxy-aware runtime: HTTPS-only added, no origin rule, HTTP_ORIGIN not touched' -Expected "Changed|$($Script:DeltaHttpsOnlyRuleName)|DELTA Reverse Proxy|False" -Actual ("$($result.State)|$((Get-RuleNames -Content (Read-DeltaTextFilePreservingEncoding -Path $Script:StubWebConfig).Text) -join '|')|$($Script:StubAllowed.Contains('HTTP_ORIGIN'))")
$Script:StubIisReportsRule = $false

# ---------------------------------------------------------------------------
Write-TestGroup 'IIS site discovery under StrictMode (stubbed server manager)'
# ---------------------------------------------------------------------------
# Get-DeltaIisOriginCandidates walks real IIS sites; until now only the VM ran it. A site with ONE
# host name returned a bare string there, whose .Count threw under StrictMode (acceptance stop).

function New-StubIisBinding([string]$Protocol, [string]$Information, [byte[]]$Hash = $null) {
    [PSCustomObject]@{ Protocol = $Protocol; BindingInformation = $Information; CertificateHash = $Hash; CertificateStoreName = 'My' }
}
function New-StubIisSite([string]$Name, [object[]]$Bindings, [string]$PhysicalPath) {
    [PSCustomObject]@{ Name = $Name; Bindings = $Bindings; StubPath = $PhysicalPath }
}
function Test-DeltaIisManagementAssemblyAvailable { return $true }
function Get-DeltaIisSitePhysicalPath { param($Site) return $Site.StubPath }
$Script:StubPreserveHost = $true
function Test-DeltaIisPreserveHostHeaderEnabled { return $Script:StubPreserveHost }
$Script:StubCertificatePresent = $true
function Test-DeltaIisBindingCertificatePresent { param([string]$StoreName, [string]$Thumbprint) return $Script:StubCertificatePresent }
$Script:StubSites = @()
function Get-DeltaIisServerManager {
    $section = New-Object PSObject
    $section | Add-Member -MemberType ScriptMethod -Name GetCollection -Value { ,@() }
    $configuration = New-Object PSObject
    $configuration | Add-Member -MemberType NoteProperty -Name Section -Value $section
    $configuration | Add-Member -MemberType ScriptMethod -Name GetSection -Value { param($p, $s) $this.Section }
    $manager = New-Object PSObject
    $manager | Add-Member -MemberType NoteProperty -Name Sites -Value $Script:StubSites
    $manager | Add-Member -MemberType ScriptMethod -Name GetApplicationHostConfiguration -Value { $this.Configuration }
    $manager | Add-Member -MemberType NoteProperty -Name Configuration -Value $configuration
    return $manager
}

$siteRoot = Join-Path -Path $Script:TempRoot -ChildPath 'iis-site'
New-Item -Path $siteRoot -ItemType Directory -Force | Out-Null
[System.IO.File]::WriteAllText((Join-Path $siteRoot 'web.config'), $Script:IisV1015)
$Script:StubAllowed.Clear()
$certHash = [byte[]](0x41, 0x05, 0x84)

$Script:StubSites = @(New-StubIisSite -Name 'DELTA' -PhysicalPath $siteRoot -Bindings @(
    (New-StubIisBinding -Protocol http -Information '*:80:delta.example.org'),
    (New-StubIisBinding -Protocol https -Information '*:443:delta.example.org' -Hash $certHash)))
$found = @(Get-DeltaIisOriginCandidates -BackendPort 3000 -PublicUrl 'https://delta.example.org')
Assert-Equal -Name 'Discovery: one host, TLS at IIS (the acceptance layout) - found once, no StrictMode error' -Expected 1 -Actual $found.Count
Assert-Equal -Name 'Discovery: one host, TLS at IIS - Repairable, exact host (not its first character), TlsAtProxy, HTTPS-only wanted' -Expected 'Repairable|delta.example.org|TlsAtProxy|True' -Actual "$($found[0].State)|$($found[0].HostName)|$($found[0].Topology)|$($found[0].HttpsOnlyWanted)"
$stateAll = @(Get-DeltaReverseProxyOriginState -BackendPort 3000 -PublicUrl 'https://delta.example.org' | Where-Object { $_.Provider -eq 'IIS' })
Assert-Equal -Name 'Discovery through Get-DeltaReverseProxyOriginState (what setup.ps1 and the VM call): one IIS result, Repairable' -Expected '1|Repairable' -Actual "$($stateAll.Count)|$(if ($stateAll.Count) { $stateAll[0].State })"

$Script:StubPreserveHost = $false
$found = @(Get-DeltaIisOriginCandidates -BackendPort 3000 -PublicUrl 'https://delta.example.org')
Assert-True -Name 'Discovery: preserveHostHeader False - Unsupported, named' -Condition (($found.Count -eq 1) -and ($found[0].State -eq 'Unsupported') -and ("$($found[0].Reason)" -match 'preserveHostHeader'))
$Script:StubPreserveHost = $true

$Script:StubCertificatePresent = $false
$found = @(Get-DeltaIisOriginCandidates -BackendPort 3000 -PublicUrl 'https://delta.example.org')
Assert-True -Name 'Discovery: https binding whose certificate is missing - Unsupported (Ambiguous), nothing changed' -Condition (($found.Count -eq 1) -and ($found[0].State -eq 'Unsupported') -and ("$($found[0].Reason)" -match 'Ambiguous'))
$Script:StubCertificatePresent = $true

$Script:StubSites = @(New-StubIisSite -Name 'DELTA' -PhysicalPath $siteRoot -Bindings @((New-StubIisBinding -Protocol http -Information '*:80:delta.example.org')))
$found = @(Get-DeltaIisOriginCandidates -BackendPort 3000 -PublicUrl 'http://delta.example.org')
Assert-Equal -Name 'Discovery: one host, plain HTTP - Repairable, PlainHttp, no HTTPS-only' -Expected '1|Repairable|delta.example.org|PlainHttp|False' -Actual "$($found.Count)|$($found[0].State)|$($found[0].HostName)|$($found[0].Topology)|$($found[0].HttpsOnlyWanted)"
$found = @(Get-DeltaIisOriginCandidates -BackendPort 3000 -PublicUrl 'https://delta.example.org')
Assert-True -Name 'Discovery: no TLS at IIS but PUBLIC_URL https - Unsupported (UpstreamTls)' -Condition (($found.Count -eq 1) -and ($found[0].State -eq 'Unsupported') -and ("$($found[0].Reason)" -match 'UpstreamTls'))

$Script:StubSites = @(New-StubIisSite -Name 'DELTA' -PhysicalPath $siteRoot -Bindings @(
    (New-StubIisBinding -Protocol http -Information '*:80:delta.example.org'),
    (New-StubIisBinding -Protocol http -Information '*:80:other.example.org')))
$found = @(Get-DeltaIisOriginCandidates -BackendPort 3000 -PublicUrl 'http://delta.example.org')
Assert-True -Name 'Discovery: two host names - Unsupported, both named' -Condition (($found.Count -eq 1) -and ($found[0].State -eq 'Unsupported') -and ("$($found[0].Reason)" -match 'more than one host name \(delta\.example\.org, other\.example\.org\)'))

$Script:StubSites = @(New-StubIisSite -Name 'DELTA' -PhysicalPath $siteRoot -Bindings @((New-StubIisBinding -Protocol http -Information '*:80:')))
$found = @(Get-DeltaIisOriginCandidates -BackendPort 3000 -PublicUrl 'http://delta.example.org')
Assert-True -Name 'Discovery: no host name in the bindings - Unsupported' -Condition (($found.Count -eq 1) -and ($found[0].State -eq 'Unsupported') -and ("$($found[0].Reason)" -match 'no host name'))

$otherRoot = Join-Path -Path $Script:TempRoot -ChildPath 'iis-other'
New-Item -Path $otherRoot -ItemType Directory -Force | Out-Null
[System.IO.File]::WriteAllText((Join-Path $otherRoot 'web.config'), '<?xml version="1.0" encoding="UTF-8"?><configuration><system.webServer /></configuration>')
$Script:StubSites = @((New-StubIisSite -Name 'Default Web Site' -PhysicalPath $otherRoot -Bindings @((New-StubIisBinding -Protocol http -Information '*:80:'))),
    (New-StubIisSite -Name 'DELTA' -PhysicalPath $siteRoot -Bindings @((New-StubIisBinding -Protocol http -Information '*:80:delta.example.org'))))
$found = @(Get-DeltaIisOriginCandidates -BackendPort 3000 -PublicUrl 'http://delta.example.org')
Assert-Equal -Name 'Discovery: a site that does not proxy to DELTA is ignored; the DELTA site is found' -Expected "1|site 'DELTA'" -Actual "$($found.Count)|$(if ($found.Count) { $found[0].Target })"
$Script:StubSites = @()

# ---------------------------------------------------------------------------
Write-TestGroup 'IIS - mixed line endings (an administrator edit left one CRLF in an LF file)'
# ---------------------------------------------------------------------------
# Removal must be the exact inverse of insertion. It used to drop the whitespace in FRONT of the rule,
# while insertion adds its own AFTER the rule, so removing and re-adding the HTTPS-only rule changed one
# line ending in a mixed file. The XML was the same and only one byte differed (seen in VM acceptance, check T2).
$mixed = (ConvertTo-Lf $Script:IisV1015)
$firstBreak = $mixed.IndexOf("`n")
$mixed = $mixed.Substring(0, $firstBreak) + "`r`n" + $mixed.Substring($firstBreak + 1)
$mOrigin = Set-DeltaIisWebConfigOriginRule -Content $mixed -HostName 'delta.example.org' -BackendPort 3000
$mRepaired = (Set-DeltaIisWebConfigHttpsOnlyRule -Content $mOrigin.Content -HostName 'delta.example.org' -BackendPort 3000 -Wanted $true).Content
$mRemoved = (Set-DeltaIisWebConfigHttpsOnlyRule -Content $mRepaired -HostName 'delta.example.org' -BackendPort 3000 -Wanted $false).Content
$mReadded = (Set-DeltaIisWebConfigHttpsOnlyRule -Content $mRemoved -HostName 'delta.example.org' -BackendPort 3000 -Wanted $true).Content
Assert-Equal -Name 'Mixed endings: HTTPS-only removed then re-added - byte for byte the repaired file' -Expected $mRepaired -Actual $mReadded
Assert-Equal -Name 'Mixed endings: HTTPS-only removed - byte for byte the file with the origin rule only' -Expected $mOrigin.Content -Actual $mRemoved
$mBack = (Set-DeltaIisWebConfigHttpsOnlyRule -Content (Remove-DeltaIisWebConfigOriginRule -Content $mReadded -HostName 'delta.example.org' -BackendPort 3000).Content -HostName 'delta.example.org' -BackendPort 3000 -Wanted $false).Content
Assert-Equal -Name 'Mixed endings: both installer rules removed - byte for byte the original file' -Expected $mixed -Actual $mBack

# ---------------------------------------------------------------------------

Remove-Item -LiteralPath $Script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ''
if ($Script:Failures -eq 0) {
    Write-Host "All $($Script:Total) test case(s) passed." -ForegroundColor Green
    exit 0
}
else {
    Write-Host "$($Script:Failures) of $($Script:Total) test case(s) FAILED." -ForegroundColor Red
    exit 1
}
