<#
.SYNOPSIS
    The DELTA reverse-proxy origin rule (installer v1.0.16): detection,
    targeted in-place repair, and validation for IIS and NGINX.

.DESCRIPTION
    Why this exists (docs\02-windows-installation.md, "Reverse proxy
    configuration - the origin rule"): DELTA 0.3.3 and later are built on
    React Router 8, whose action CSRF check compares the browser's Origin
    header with the origin of the URL the application rebuilds for the
    request. The application is reached over plain HTTP on localhost and
    never honours X-Forwarded-Proto, so behind an HTTPS reverse proxy the
    two always differ (Origin https://host, request http://host) and every
    form POST - login included - is refused with HTTP 400 before any
    application code runs.

    The origin rule is the proxy-side fix. It rewrites the Origin header
    ONLY when it is exactly the site's own public HTTPS origin, and only on
    an HTTPS request for exactly that host, into the http:// form the
    application rebuilds. Every other Origin value passes through untouched
    and is still refused by the application. CSRF protection stays on and
    the header is never stripped.

        IIS   : a URL Rewrite rule placed before the proxy rule, setting
                the HTTP_ORIGIN server variable (permitted machine-wide).
        NGINX : a map at http level plus proxy_set_header Origin in each
                HTTPS location that proxies to DELTA.

    Layout of this file:
      - Pure functions (no machine access): host validation, the exact rule
        text, and the detect/insert/update logic for web.config (XML DOM)
        and delta.conf (a brace-aware NGINX tokenizer). These carry every
        decision and are covered by tools\test-delta-reverse-proxy-origin.ps1.
      - Repair functions that touch the machine: one per provider, each
        backing up first, changing only the origin rule, validating, and
        rolling back on any failure.
      - Invoke-DeltaReverseProxyOriginRepair: the one orchestrator setup.ps1
        calls.

    Dependencies: nothing is dot-sourced here. The repair functions call
    helpers from lib\DeltaDoctor.IIS.ps1 and lib\DeltaDoctor.NGINX.ps1
    (Microsoft.Web.Administration access, NGINX paths and runtime state),
    resolved when they run - every caller loads lib\DeltaDoctor.ReverseProxy.ps1,
    which loads both. lib\DeltaDoctor.IIS.ps1 dot-sources THIS file, so the
    pure functions are available to the Doctor's own checks.

    What is deliberately NOT done here:
      - No whole-file replacement of an existing configuration. Custom
        rules, locations, headers and bindings are preserved.
      - No machine-wide proxy behaviour change. preserveHostHeader is
        required (the rule depends on the original Host) but never toggled
        here, because it affects every ARR site on the server - a False
        value is reported with the fix.
      - No guessing on layouts that are not recognised: server-level
        rewrite rules, more than one public host name, more than one proxy
        rule, a custom Origin header, and similar cases are reported and
        left unchanged.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Constants - the one place the rule's identity is defined
# ---------------------------------------------------------------------------

$Script:DeltaOriginRuleName          = 'DELTA Origin (fixed public origin)'
$Script:DeltaOriginServerVariable    = 'HTTP_ORIGIN'
$Script:DeltaNginxOriginVariable     = '$delta_proxy_origin'
$Script:DeltaNginxOriginMapSource    = '$scheme|$host|$http_origin'
$Script:DeltaOriginDocReference      = 'docs\02-windows-installation.md (Reverse proxy configuration - the origin rule)'

# ---------------------------------------------------------------------------
# Pure - host name and patterns
# ---------------------------------------------------------------------------

function Test-DeltaOriginHostName {
    <#
      Whether $HostName can be used to build the exact origin rule: a DNS
      name or IPv4 literal made of letters, digits, hyphens and dots, with
      no wildcard, port, path, underscore or IPv6 brackets. Anything else is
      reported as unsupported rather than turned into a rule that might
      match more than the one public origin.
    #>
    param([AllowNull()][AllowEmptyString()][string]$HostName)

    if ([string]::IsNullOrWhiteSpace($HostName)) { return $false }
    if ($HostName.Length -gt 253) { return $false }
    return [regex]::IsMatch($HostName, '^(?i)[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$')
}

function ConvertTo-DeltaOriginHostPattern {
    <#
      The regex-escaped form of a (validated, lower-cased) host for the
      anchored IIS and NGINX patterns. Only '.' can occur in a valid host,
      but every regex metacharacter is escaped so the function stays correct
      on its own. Escaping never produces \t, \r or \n (NGINX unescapes
      those inside quoted strings): a backslash is only ever placed before
      a metacharacter.
    #>
    param([Parameter(Mandatory)][string]$HostName)

    $builder = New-Object System.Text.StringBuilder
    foreach ($character in $HostName.ToCharArray()) {
        if ('\.+*?()[]{}|^$'.IndexOf($character) -ge 0) {
            [void]$builder.Append('\')
        }
        [void]$builder.Append($character)
    }
    return $builder.ToString()
}

function Get-DeltaOriginRuleSpec {
    <#
      Every value the origin rule is built from, derived once from the
      public host name. The host is lower-cased: browsers send it that way
      and the application's URL parser normalizes it the same way, so the
      rewritten origin always matches the origin the application rebuilds.
    #>
    param([Parameter(Mandatory)][string]$HostName)

    if (-not (Test-DeltaOriginHostName -HostName $HostName)) {
        throw "'$HostName' is not a host name the origin rule can be built for."
    }

    $lower = $HostName.ToLowerInvariant()
    $pattern = ConvertTo-DeltaOriginHostPattern -HostName $lower
    return [PSCustomObject]@{
        HostName     = $lower
        HostPattern  = $pattern
        HttpsOrigin  = "https://$lower"
        HttpOrigin   = "http://$lower"
        IisHostRegex   = "^$pattern$"
        IisOriginRegex = "^https://$pattern$"
        NginxMapKey    = "~*^https\|$pattern\|https://$pattern$"
    }
}

function Get-DeltaOriginTemplateReplacements {
    <#
      The two template tokens the origin rule adds to templates\iis\web.config
      and templates\nginx\delta-https.conf. Returns an empty table when the
      configured domain cannot carry the rule; the templates then render
      the tokens' literal fallback, which is reported by the post-write
      check rather than silently producing a wrong rule.
    #>
    param([Parameter(Mandatory)][string]$HostName)

    $spec = Get-DeltaOriginRuleSpec -HostName $HostName
    return @{
        '__DELTA_ORIGIN_HOST__'         = $spec.HostName
        '__DELTA_ORIGIN_HOST_PATTERN__' = $spec.HostPattern
    }
}

function Test-DeltaBackendTargetUrl {
    <#
      Whether $Url sends traffic to the DELTA application on this machine:
      http(s) to localhost, 127.0.0.1 or [::1] on exactly $Port. An IIS
      rewrite URL ("http://localhost:3000/{R:1}") and an NGINX proxy_pass
      ("http://localhost:3000", "http://127.0.0.1:3000/") both qualify.
    #>
    param(
        [AllowNull()][AllowEmptyString()][string]$Url,
        [Parameter(Mandatory)][int]$Port
    )

    if ([string]::IsNullOrWhiteSpace($Url)) { return $false }
    $match = [regex]::Match($Url.Trim(), '^(?i)https?://(localhost|127\.0\.0\.1|\[::1\]):(\d{1,5})(/|$)')
    return ($match.Success -and [int]$match.Groups[2].Value -eq $Port)
}

# ---------------------------------------------------------------------------
# Pure - IIS web.config
# ---------------------------------------------------------------------------

function Get-DeltaIisOriginRuleLines {
    <#
      The exact rule validated end to end (IIS 10 + ARR 3.0 with TLS, DELTA
      0.3.4: 15 of 15 probes as expected), as lines relative to the rule's own indentation.
      $Unit is one indentation step, matched to the surrounding file.
    #>
    param(
        [Parameter(Mandatory)][string]$HostName,
        [string]$Unit = '    '
    )

    $spec = Get-DeltaOriginRuleSpec -HostName $HostName
    $u1 = $Unit; $u2 = $Unit * 2
    return @(
        "<rule name=`"$($Script:DeltaOriginRuleName)`" stopProcessing=`"false`">"
        "$u1<match url=`".*`" />"
        "$u1<conditions logicalGrouping=`"MatchAll`" trackAllCaptures=`"false`">"
        "$u2<add input=`"{HTTPS}`" pattern=`"^on$`" />"
        "$u2<add input=`"{HTTP_HOST}`" pattern=`"$($spec.IisHostRegex)`" />"
        "$u2<add input=`"{HTTP_ORIGIN}`" pattern=`"$($spec.IisOriginRegex)`" />"
        "$u1</conditions>"
        "$u1<serverVariables>"
        "$u2<set name=`"HTTP_ORIGIN`" value=`"$($spec.HttpOrigin)`" />"
        "$u1</serverVariables>"
        "$u1<action type=`"None`" />"
        "</rule>"
    )
}

function ConvertTo-DeltaIisCanonicalElement {
    <#
      A whitespace-, comment- and attribute-order-independent text form of
      an XML element tree, used to decide whether an existing origin rule is
      exactly the validated one. Element and attribute names compare
      case-insensitively (IIS configuration does); values compare exactly.
      Attributes IIS treats as defaults when absent are normalised so an
      equivalent rule written by IIS Manager still counts as current.
    #>
    param([Parameter(Mandatory)][System.Xml.XmlElement]$Element)

    $defaults = @{
        'rule'       = @{ 'enabled' = 'true'; 'patternsyntax' = 'ECMAScript'; 'stopprocessing' = 'false' }
        'match'      = @{ 'negate' = 'false'; 'ignorecase' = 'true' }
        'conditions' = @{ 'logicalgrouping' = 'MatchAll'; 'trackallcaptures' = 'false' }
        'add'        = @{ 'negate' = 'false'; 'ignorecase' = 'true'; 'matchtype' = 'Pattern' }
        'set'        = @{ 'replace' = 'true' }
        'action'     = @{ }
    }

    $name = $Element.LocalName.ToLowerInvariant()
    $attributes = @{}
    foreach ($attribute in $Element.Attributes) {
        $attributes[$attribute.LocalName.ToLowerInvariant()] = $attribute.Value
    }
    if ($defaults.ContainsKey($name)) {
        foreach ($key in $defaults[$name].Keys) {
            if (-not $attributes.ContainsKey($key)) { $attributes[$key] = $defaults[$name][$key] }
        }
    }
    # Boolean attribute values are case-insensitive in IIS configuration.
    $parts = foreach ($key in ($attributes.Keys | Sort-Object)) {
        $value = [string]$attributes[$key]
        if ($value -match '^(?i)(true|false)$') { $value = $value.ToLowerInvariant() }
        "$key=$value"
    }

    $children = foreach ($child in $Element.ChildNodes) {
        if ($child -is [System.Xml.XmlElement]) { ConvertTo-DeltaIisCanonicalElement -Element $child }
    }

    return "<$name $($parts -join ' ')>" + ($children -join '') + "</$name>"
}

function Get-DeltaIisDesiredOriginRuleElement {
    param(
        [Parameter(Mandatory)][string]$HostName
    )
    $document = New-Object System.Xml.XmlDocument
    $document.LoadXml((Get-DeltaIisOriginRuleLines -HostName $HostName) -join "`n")
    return $document.DocumentElement
}

function Get-DeltaIisXmlElementChildren {
    param([Parameter(Mandatory)][System.Xml.XmlNode]$Node, [string]$LocalName)
    return @($Node.ChildNodes | Where-Object { $_ -is [System.Xml.XmlElement] -and (-not $LocalName -or $_.LocalName -eq $LocalName) })
}

function Get-DeltaIisWebConfigOriginAnalysis {
    <#
      Pure analysis of a web.config's text for one public host and backend
      port. Returns State plus the parsed document and the nodes the repair
      needs, so detection and repair can never disagree.

      State:
        NotProxy    - no rewrite rule in this file sends traffic to DELTA.
        Current     - the validated origin rule is present, unchanged, and
                      evaluated before the proxy rule.
        Missing     - the proxy rule is recognised; no origin rule yet.
        Stale       - an origin rule exists but differs from the validated
                      one (for example an older host name) or sits where it
                      cannot take effect.
        Unsupported - the layout is not one this installer edits; Reason
                      says why. Nothing is changed for this state.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][int]$BackendPort
    )

    $result = [PSCustomObject]@{
        State       = 'Unsupported'
        Reason      = $null
        Document    = $null
        RulesNode   = $null
        ProxyRule   = $null
        OriginRule  = $null
    }

    if (-not (Test-DeltaOriginHostName -HostName $HostName)) {
        $result.Reason = "the public host name '$HostName' cannot carry an exact origin rule (letters, digits, hyphens and dots only)."
        return $result
    }

    $document = New-Object System.Xml.XmlDocument
    $document.PreserveWhitespace = $true
    try {
        $document.LoadXml($Content)
    }
    catch {
        $result.Reason = "web.config is not well-formed XML ($($_.Exception.Message))."
        return $result
    }
    $result.Document = $document

    # Every inbound rule anywhere in the file whose action sends traffic to
    # the DELTA backend. Outbound rules have no action url and never match.
    $proxyRules = @($document.SelectNodes('//rule') | Where-Object {
        $action = $_.SelectSingleNode('action')
        $action -and ([string]$action.GetAttribute('type')) -ieq 'Rewrite' -and
            (Test-DeltaBackendTargetUrl -Url $action.GetAttribute('url') -Port $BackendPort)
    })

    if ($proxyRules.Count -eq 0) {
        $result.State = 'NotProxy'
        $result.Reason = "no rewrite rule in this web.config proxies to DELTA on port $BackendPort."
        return $result
    }
    if ($proxyRules.Count -gt 1) {
        $result.Reason = "more than one rewrite rule proxies to DELTA on port $BackendPort."
        return $result
    }

    $proxyRule = $proxyRules[0]
    $rulesNode = $proxyRule.ParentNode
    $expectedPath = $rulesNode -and $rulesNode.LocalName -eq 'rules' -and
        $rulesNode.ParentNode -and $rulesNode.ParentNode.LocalName -eq 'rewrite' -and
        $rulesNode.ParentNode.ParentNode -and $rulesNode.ParentNode.ParentNode.LocalName -eq 'system.webServer' -and
        $rulesNode.ParentNode.ParentNode.ParentNode -eq $document.DocumentElement -and
        $document.DocumentElement.LocalName -eq 'configuration'
    if (-not $expectedPath) {
        $result.Reason = 'the proxy rule is not directly under configuration/system.webServer/rewrite/rules (for example inside a <location> element).'
        return $result
    }
    if ($rulesNode.GetAttribute('configSource')) {
        $result.Reason = 'the rewrite rules are loaded from a separate file (configSource).'
        return $result
    }

    $result.RulesNode = $rulesNode
    $result.ProxyRule = $proxyRule

    $namedRules = @($document.SelectNodes('//rule') | Where-Object { ([string]$_.GetAttribute('name')) -ieq $Script:DeltaOriginRuleName })
    if ($namedRules.Count -gt 1) {
        $result.Reason = "more than one rule is named '$($Script:DeltaOriginRuleName)'."
        return $result
    }
    if ($namedRules.Count -eq 1 -and $namedRules[0].ParentNode -ne $rulesNode) {
        $result.Reason = "a rule named '$($Script:DeltaOriginRuleName)' exists outside the rules collection that holds the proxy rule."
        return $result
    }

    # Any OTHER rule that already sets HTTP_ORIGIN is custom origin handling
    # this installer does not override.
    $customOriginSetters = @($document.SelectNodes('//rule') | Where-Object {
        ([string]$_.GetAttribute('name')) -ine $Script:DeltaOriginRuleName -and
        @($_.SelectNodes('serverVariables/set') | Where-Object { ([string]$_.GetAttribute('name')) -ieq $Script:DeltaOriginServerVariable }).Count -gt 0
    })
    if ($customOriginSetters.Count -gt 0) {
        $result.Reason = "another rule ('$($customOriginSetters[0].GetAttribute('name'))') already sets HTTP_ORIGIN."
        return $result
    }

    if ($namedRules.Count -eq 0) {
        $result.State = 'Missing'
        return $result
    }

    $originRule = $namedRules[0]
    $result.OriginRule = $originRule

    $desired = ConvertTo-DeltaIisCanonicalElement -Element (Get-DeltaIisDesiredOriginRuleElement -HostName $HostName)
    $actual = ConvertTo-DeltaIisCanonicalElement -Element $originRule

    # Position: before the proxy rule, with no <clear/> in between (a clear
    # after the origin rule would remove it from the collection).
    $siblings = @(Get-DeltaIisXmlElementChildren -Node $rulesNode)
    $originIndex = [array]::IndexOf($siblings, $originRule)
    $proxyIndex = [array]::IndexOf($siblings, $proxyRule)
    $positionOk = $originIndex -ge 0 -and $originIndex -lt $proxyIndex
    if ($positionOk) {
        for ($i = $originIndex + 1; $i -lt $proxyIndex; $i++) {
            if ($siblings[$i].LocalName -eq 'clear') { $positionOk = $false }
        }
    }

    $result.State = if ($desired -ceq $actual -and $positionOk) { 'Current' } else { 'Stale' }
    if ($result.State -eq 'Stale') {
        $result.Reason = if ($desired -cne $actual) { 'the existing origin rule differs from the validated rule.' } else { 'the existing origin rule is not evaluated before the proxy rule.' }
    }
    return $result
}

function Get-DeltaXmlLeadingIndent {
    <# The indentation (text after the last newline) of the whitespace node right before $Node, or $null. #>
    param([Parameter(Mandatory)][System.Xml.XmlNode]$Node)
    $previous = $Node.PreviousSibling
    if ($previous -and ($previous.NodeType -eq [System.Xml.XmlNodeType]::Whitespace -or $previous.NodeType -eq [System.Xml.XmlNodeType]::SignificantWhitespace)) {
        $text = $previous.Value
        $newline = $text.LastIndexOf("`n")
        if ($newline -ge 0) { return $text.Substring($newline + 1) }
    }
    return $null
}

function ConvertTo-DeltaXmlText {
    <#
      Serializes an XmlDocument loaded with PreserveWhitespace back to text
      without re-indenting anything, keeping the XML declaration as written.
    #>
    param([Parameter(Mandatory)][System.Xml.XmlDocument]$Document)

    $settings = New-Object System.Xml.XmlWriterSettings
    $settings.Indent = $false
    $settings.NewLineHandling = [System.Xml.NewLineHandling]::None
    $settings.OmitXmlDeclaration = $true
    $settings.Encoding = New-Object System.Text.UTF8Encoding($false)

    $builder = New-Object System.Text.StringBuilder
    $writer = [System.Xml.XmlWriter]::Create((New-Object System.IO.StringWriter($builder)), $settings)
    try {
        foreach ($node in $Document.ChildNodes) {
            if ($node -is [System.Xml.XmlDeclaration]) { continue }
            $node.WriteTo($writer)
        }
    }
    finally {
        $writer.Flush()
        $writer.Close()
    }

    $declaration = $Document.ChildNodes | Where-Object { $_ -is [System.Xml.XmlDeclaration] } | Select-Object -First 1
    if ($declaration) {
        return "<?xml $($declaration.Value)?>" + $builder.ToString()
    }
    return $builder.ToString()
}

function Set-DeltaIisWebConfigOriginRule {
    <#
      Pure. Returns the web.config text with the validated origin rule
      inserted (Missing) or replaced in place (Stale), touching nothing
      else: every other rule, map, comment and attribute stays as it was.
      The new rule goes immediately before the first rule that follows any
      <clear/> preceding the proxy rule - in a normal file, the very first
      rule - matching the tested hotfix. Current, NotProxy and Unsupported
      return the content unchanged with Changed = $false.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][int]$BackendPort
    )

    $analysis = Get-DeltaIisWebConfigOriginAnalysis -Content $Content -HostName $HostName -BackendPort $BackendPort
    if ($analysis.State -notin @('Missing', 'Stale')) {
        return [PSCustomObject]@{ Changed = $false; Content = $Content; StateBefore = $analysis.State; Reason = $analysis.Reason }
    }

    $document = $analysis.Document
    $rulesNode = $analysis.RulesNode
    $newline = if ($Content.Contains("`r`n")) { "`r`n" } else { "`n" }

    if ($analysis.OriginRule) {
        Remove-DeltaIisRuleElement -RulesNode $rulesNode -Rule $analysis.OriginRule
    }
    Add-DeltaIisRuleBeforeProxy -Document $document -RulesNode $rulesNode -ProxyRule $analysis.ProxyRule -Newline $newline `
        -GetLines { param($unit) Get-DeltaIisOriginRuleLines -HostName $HostName -Unit $unit }

    $newContent = ConvertTo-DeltaXmlText -Document $document
    return [PSCustomObject]@{ Changed = $true; Content = $newContent; StateBefore = $analysis.State; Reason = $analysis.Reason }
}

function Remove-DeltaIisRuleElement {
    <#
      Removes $Rule and one whitespace node next to it, so no blank line is
      left behind. It is the exact inverse of Add-DeltaIisRuleBeforeProxy,
      which inserts [rule][newline+indent] in front of the next element:
      when another element follows, the whitespace AFTER the rule goes, so
      a file with mixed line endings returns byte for byte. Otherwise (the
      last element, for example a rule moved by hand), the whitespace in
      front of it goes, keeping the closing tag's own indentation.
    #>
    param([Parameter(Mandatory)][System.Xml.XmlNode]$RulesNode, [Parameter(Mandatory)][System.Xml.XmlNode]$Rule)
    $isWhitespace = { param($n) $n -and ($n.NodeType -eq [System.Xml.XmlNodeType]::Whitespace) }
    $next = $Rule.NextSibling
    $previous = $Rule.PreviousSibling
    if ((& $isWhitespace $next) -and $next.NextSibling -is [System.Xml.XmlElement]) {
        [void]$RulesNode.RemoveChild($next)
    }
    elseif (& $isWhitespace $previous) {
        [void]$RulesNode.RemoveChild($previous)
    }
    [void]$RulesNode.RemoveChild($Rule)
}

function Add-DeltaIisRuleBeforeProxy {
    <#
      Inserts a rule (text from -GetLines, given the file's indentation
      unit) at the start of the effective rule list: immediately before the
      first rule that follows the last <clear/> preceding the proxy rule,
      or before the proxy rule itself. Indentation and newline style are
      taken from the surrounding file.
    #>
    param(
        [Parameter(Mandatory)][System.Xml.XmlDocument]$Document,
        [Parameter(Mandatory)][System.Xml.XmlNode]$RulesNode,
        [Parameter(Mandatory)][System.Xml.XmlNode]$ProxyRule,
        [Parameter(Mandatory)][string]$Newline,
        [Parameter(Mandatory)][scriptblock]$GetLines
    )

    $siblings = @(Get-DeltaIisXmlElementChildren -Node $RulesNode)
    $proxyIndex = [array]::IndexOf($siblings, $ProxyRule)
    $startIndex = 0
    for ($i = 0; $i -lt $proxyIndex; $i++) {
        if ($siblings[$i].LocalName -eq 'clear') { $startIndex = $i + 1 }
    }
    $reference = $null
    for ($i = $startIndex; $i -le $proxyIndex; $i++) {
        if ($siblings[$i].LocalName -eq 'rule') { $reference = $siblings[$i]; break }
    }
    if (-not $reference) { $reference = $ProxyRule }

    $indent = Get-DeltaXmlLeadingIndent -Node $reference
    if ($null -eq $indent) { $indent = '' }
    $unit = '    '
    $firstChild = Get-DeltaIisXmlElementChildren -Node $reference | Select-Object -First 1
    if ($firstChild) {
        $childIndent = Get-DeltaXmlLeadingIndent -Node $firstChild
        if ($childIndent -and $childIndent.StartsWith($indent) -and $childIndent.Length -gt $indent.Length) {
            $unit = $childIndent.Substring($indent.Length)
        }
    }

    $lines = @(& $GetLines $unit)
    $ruleText = ($lines | ForEach-Object -Begin { $first = $true } -Process {
        if ($first) { $first = $false; $_ } else { $indent + $_ }
    }) -join $Newline

    $fragment = $Document.CreateDocumentFragment()
    $fragment.InnerXml = $ruleText
    [void]$RulesNode.InsertBefore($fragment, $reference)
    [void]$RulesNode.InsertBefore($Document.CreateWhitespace($Newline + $indent), $reference)
}

# ---------------------------------------------------------------------------
# Pure - IIS HTTPS-only rule and topology
# ---------------------------------------------------------------------------

$Script:DeltaHttpsOnlyRuleName = 'DELTA HTTPS only'

function Get-DeltaIisHttpsOnlyRuleLines {
    <#
      The IIS HTTPS-only rule (docs\02, "Proxy topology and HTTPS-only"):
      a permanent redirect of plain-HTTP requests for exactly the public
      host, except requests a TLS-offloading front end marks with
      X-Forwarded-Proto: https (no redirect loop).
    #>
    param([Parameter(Mandatory)][string]$HostName, [string]$Unit = '    ')
    $spec = Get-DeltaOriginRuleSpec -HostName $HostName
    $u1 = $Unit; $u2 = $Unit * 2
    return @(
        "<rule name=`"$($Script:DeltaHttpsOnlyRuleName)`" stopProcessing=`"true`">"
        "$u1<match url=`"(.*)`" />"
        "$u1<conditions logicalGrouping=`"MatchAll`" trackAllCaptures=`"false`">"
        "$u2<add input=`"{HTTPS}`" pattern=`"^off$`" />"
        "$u2<add input=`"{HTTP_HOST}`" pattern=`"$($spec.IisHostRegex)`" />"
        "$u2<add input=`"{HTTP_X_FORWARDED_PROTO}`" pattern=`"^https$`" negate=`"true`" />"
        "$u1</conditions>"
        "$u1<action type=`"Redirect`" url=`"https://$($spec.HostName)/{R:1}`" appendQueryString=`"true`" redirectType=`"Permanent`" />"
        "</rule>"
    )
}

function Get-DeltaIisWebConfigHttpsOnlyAnalysis {
    <#
      Pure. Whether web.config's HTTPS-only rule matches what the topology
      calls for. -Wanted says whether the site should redirect at all.
      State:
        Current   - wanted and present/correct, or not wanted and absent.
        Covered   - wanted, but another rule already redirects to https://
                    (the administrator's own; left alone).
        Missing   - wanted and absent.
        Stale     - present but different, misplaced, or no longer wanted
                    (for example the HTTPS binding was removed).
        NotProxy / Unsupported - as for the origin rule; nothing is changed.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][int]$BackendPort,
        [Parameter(Mandatory)][bool]$Wanted
    )

    $base = Get-DeltaIisWebConfigOriginAnalysis -Content $Content -HostName $HostName -BackendPort $BackendPort
    $result = [PSCustomObject]@{ State = $base.State; Reason = $base.Reason; Document = $base.Document; RulesNode = $base.RulesNode; ProxyRule = $base.ProxyRule; Rule = $null }
    if ($base.State -in @('NotProxy', 'Unsupported')) { return $result }

    $document = $base.Document
    $named = @($document.SelectNodes('//rule') | Where-Object { ([string]$_.GetAttribute('name')) -ieq $Script:DeltaHttpsOnlyRuleName })
    if ($named.Count -gt 1 -or ($named.Count -eq 1 -and $named[0].ParentNode -ne $base.RulesNode)) {
        $result.State = 'Unsupported'
        $result.Reason = "the rule '$($Script:DeltaHttpsOnlyRuleName)' appears more than once or outside the proxy's rules collection."
        return $result
    }
    $rule = if ($named.Count -eq 1) { $named[0] } else { $null }
    $result.Rule = $rule

    if (-not $Wanted) {
        $result.State = if ($rule) { 'Stale' } else { 'Current' }
        if ($rule) { $result.Reason = 'the HTTPS-only rule is no longer wanted (no HTTPS binding with a certificate, or no HTTP binding, for the host).' }
        return $result
    }

    if (-not $rule) {
        $others = @($document.SelectNodes('//rule') | Where-Object {
            $action = $_.SelectSingleNode('action')
            $action -and ([string]$action.GetAttribute('type')) -ieq 'Redirect' -and ([string]$action.GetAttribute('url')) -match '^(?i)https://'
        })
        if ($others.Count -gt 0) {
            $result.State = 'Covered'
            $result.Reason = "an existing rule ('$($others[0].GetAttribute('name'))') already redirects to https."
            return $result
        }
        $result.State = 'Missing'
        return $result
    }

    $desiredDocument = New-Object System.Xml.XmlDocument
    $desiredDocument.LoadXml((Get-DeltaIisHttpsOnlyRuleLines -HostName $HostName) -join "`n")
    $same = (ConvertTo-DeltaIisCanonicalElement -Element $desiredDocument.DocumentElement) -ceq (ConvertTo-DeltaIisCanonicalElement -Element $rule)

    $siblings = @(Get-DeltaIisXmlElementChildren -Node $base.RulesNode)
    $ruleIndex = [array]::IndexOf($siblings, $rule)
    $proxyIndex = [array]::IndexOf($siblings, $base.ProxyRule)
    $positionOk = $ruleIndex -ge 0 -and $ruleIndex -lt $proxyIndex
    if ($positionOk) {
        for ($i = $ruleIndex + 1; $i -lt $proxyIndex; $i++) { if ($siblings[$i].LocalName -eq 'clear') { $positionOk = $false } }
    }
    $result.State = if ($same -and $positionOk) { 'Current' } else { 'Stale' }
    if ($result.State -eq 'Stale') { $result.Reason = if (-not $same) { 'the HTTPS-only rule differs from the expected rule.' } else { 'the HTTPS-only rule is not evaluated before the proxy rule.' } }
    return $result
}

function Set-DeltaIisWebConfigHttpsOnlyRule {
    <#
      Pure. Adds, updates or removes ONLY the HTTPS-only rule so web.config
      matches -Wanted. Covered, Current, NotProxy and Unsupported return the
      content unchanged.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][int]$BackendPort,
        [Parameter(Mandatory)][bool]$Wanted
    )

    $analysis = Get-DeltaIisWebConfigHttpsOnlyAnalysis -Content $Content -HostName $HostName -BackendPort $BackendPort -Wanted $Wanted
    if ($analysis.State -notin @('Missing', 'Stale')) {
        return [PSCustomObject]@{ Changed = $false; Content = $Content; StateBefore = $analysis.State; Reason = $analysis.Reason }
    }
    $newline = if ($Content.Contains("`r`n")) { "`r`n" } else { "`n" }
    if ($analysis.Rule) {
        Remove-DeltaIisRuleElement -RulesNode $analysis.RulesNode -Rule $analysis.Rule
    }
    if ($Wanted) {
        Add-DeltaIisRuleBeforeProxy -Document $analysis.Document -RulesNode $analysis.RulesNode -ProxyRule $analysis.ProxyRule -Newline $newline `
            -GetLines { param($unit) Get-DeltaIisHttpsOnlyRuleLines -HostName $HostName -Unit $unit }
    }
    return [PSCustomObject]@{ Changed = $true; Content = (ConvertTo-DeltaXmlText -Document $analysis.Document); StateBefore = $analysis.State; Reason = $analysis.Reason }
}

function Resolve-DeltaProxyTopology {
    <#
      Pure. Classifies how TLS reaches DELTA for one proxied host
      (docs\02, "Proxy topology and HTTPS-only"):
        TlsAtProxy   - the proxy terminates TLS for the host itself.
        PlainHttp    - no TLS anywhere the installer can see.
        UpstreamTls  - no TLS at the proxy, but PUBLIC_URL is https://<host>:
                       a front end decrypts and forwards plain HTTP. Stop.
        Ambiguous    - an HTTPS binding whose certificate is missing. Stop.
    #>
    param(
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][bool]$HasTlsForHost,
        [bool]$CertificatePresent = $true,
        [AllowNull()][AllowEmptyString()][string]$PublicUrl
    )

    if ($HasTlsForHost -and -not $CertificatePresent) {
        return [PSCustomObject]@{ Topology = 'Ambiguous'; Reason = 'the HTTPS binding for the host has no certificate in the machine store.' }
    }
    if ($HasTlsForHost) {
        return [PSCustomObject]@{ Topology = 'TlsAtProxy'; Reason = $null }
    }
    $publicHttps = $false
    if (-not [string]::IsNullOrWhiteSpace($PublicUrl)) {
        $uri = $null
        if ([System.Uri]::TryCreate($PublicUrl.Trim().Trim('"'), [System.UriKind]::Absolute, [ref]$uri)) {
            $publicHttps = $uri.Scheme -eq 'https' -and $uri.Host -ieq $HostName
        }
    }
    if ($publicHttps) {
        return [PSCustomObject]@{ Topology = 'UpstreamTls'; Reason = "PUBLIC_URL is https://$HostName but the proxy has no TLS for that host: TLS appears to be terminated by a front end that forwards plain HTTP. The origin rule cannot see that TLS, and redirecting would loop. Forward over HTTPS to the proxy instead (docs\02, Proxy topology and HTTPS-only)." }
    }
    return [PSCustomObject]@{ Topology = 'PlainHttp'; Reason = $null }
}

# ---------------------------------------------------------------------------
# Pure - NGINX delta.conf
# ---------------------------------------------------------------------------

function Read-DeltaNginxConfigTokens {
    <#
      Tokenizes NGINX configuration text: words (quoted or bare), '{', '}'
      and ';', with source offsets. Comments are skipped. Inside quotes,
      \" \' and \\ are unescaped and every other backslash is kept, the
      same way NGINX's own parser treats them for the values used here.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Content)

    $tokens = New-Object System.Collections.Generic.List[object]
    $i = 0
    $length = $Content.Length
    while ($i -lt $length) {
        $c = $Content[$i]
        if ([char]::IsWhiteSpace($c)) { $i++; continue }
        if ($c -eq '#') {
            while ($i -lt $length -and $Content[$i] -ne "`n") { $i++ }
            continue
        }
        if ($c -eq '{' -or $c -eq '}' -or $c -eq ';') {
            $tokens.Add([PSCustomObject]@{ Kind = [string]$c; Value = [string]$c; Start = $i; End = $i + 1 })
            $i++
            continue
        }
        $start = $i
        $builder = New-Object System.Text.StringBuilder
        if ($c -eq '"' -or $c -eq "'") {
            $quote = $c
            $i++
            $closed = $false
            while ($i -lt $length) {
                $d = $Content[$i]
                if ($d -eq '\' -and $i + 1 -lt $length -and ($Content[$i + 1] -eq '"' -or $Content[$i + 1] -eq "'" -or $Content[$i + 1] -eq '\')) {
                    [void]$builder.Append($Content[$i + 1]); $i += 2; continue
                }
                if ($d -eq $quote) { $closed = $true; $i++; break }
                [void]$builder.Append($d); $i++
            }
            if (-not $closed) { throw "unterminated quoted string at offset $start." }
        }
        else {
            while ($i -lt $length) {
                $d = $Content[$i]
                if ([char]::IsWhiteSpace($d) -or $d -eq '{' -or $d -eq '}' -or $d -eq ';') { break }
                [void]$builder.Append($d); $i++
            }
        }
        $tokens.Add([PSCustomObject]@{ Kind = 'word'; Value = $builder.ToString(); Start = $start; End = $i })
    }
    return ,$tokens
}

function Read-DeltaNginxConfigTree {
    <#
      Parses NGINX configuration text into a tree of directives and blocks,
      each with its source offsets (Start = first character of the
      directive name, End = one past its ';' or closing '}'). Throws on
      unbalanced braces or a directive without a terminator, which callers
      report as an unsupported layout.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Content)

    $tokens = Read-DeltaNginxConfigTokens -Content $Content
    $position = [ref]0
    return ,(Read-DeltaNginxConfigBlock -Tokens $tokens -Position $position -TopLevel $true)
}

function Read-DeltaNginxConfigBlock {
    <# One level of Read-DeltaNginxConfigTree: reads nodes until the matching '}' (or the end, at top level). #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()]$Tokens,
        [Parameter(Mandatory)][ref]$Position,
        [Parameter(Mandatory)][bool]$TopLevel
    )

    $nodes = New-Object System.Collections.Generic.List[object]
    $words = New-Object System.Collections.Generic.List[object]
    while ($Position.Value -lt $Tokens.Count) {
        $token = $Tokens[$Position.Value]
        $Position.Value++
        switch ($token.Kind) {
            'word' { $words.Add($token) }
            ';' {
                if ($words.Count -eq 0) { throw "empty directive at offset $($token.Start)." }
                $nodes.Add([PSCustomObject]@{
                    Name = $words[0].Value; Args = @($words | Select-Object -Skip 1 | ForEach-Object { $_.Value })
                    Start = $words[0].Start; End = $token.End; IsBlock = $false
                    BodyStart = $null; BodyEnd = $null; Children = @()
                })
                $words.Clear()
            }
            '{' {
                if ($words.Count -eq 0) { throw "block without a name at offset $($token.Start)." }
                $name = $words[0]
                $blockArgs = @($words | Select-Object -Skip 1 | ForEach-Object { $_.Value })
                $words.Clear()
                $children = Read-DeltaNginxConfigBlock -Tokens $Tokens -Position $Position -TopLevel $false
                $closing = $Tokens[$Position.Value - 1]
                $nodes.Add([PSCustomObject]@{
                    Name = $name.Value; Args = $blockArgs
                    Start = $name.Start; End = $closing.End; IsBlock = $true
                    BodyStart = $token.End; BodyEnd = $closing.Start; Children = $children
                })
            }
            '}' {
                if ($TopLevel) { throw "unexpected '}' at offset $($token.Start)." }
                if ($words.Count -gt 0) { throw "directive without ';' before offset $($token.Start)." }
                return ,$nodes.ToArray()
            }
        }
    }
    if (-not $TopLevel) { throw 'unbalanced braces (a block is never closed).' }
    if ($words.Count -gt 0) { throw "directive without ';' at the end of the file." }
    return ,$nodes.ToArray()
}

function Get-DeltaNginxDescendants {
    <# Every node below $Nodes whose name is $Name, recursively (locations nest). #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Nodes, [Parameter(Mandatory)][string]$Name)
    foreach ($node in $Nodes) {
        if ($node.Name -eq $Name) { $node }
        if ($node.IsBlock) { Get-DeltaNginxDescendants -Nodes $node.Children -Name $Name }
    }
}

function Get-DeltaNginxOriginMapLines {
    <# The map block, as lines relative to its own indentation. #>
    param([Parameter(Mandatory)][string]$HostName, [string]$Unit = '    ')
    $spec = Get-DeltaOriginRuleSpec -HostName $HostName
    return @(
        "map `"$($Script:DeltaNginxOriginMapSource)`" $($Script:DeltaNginxOriginVariable) {"
        "$($Unit)default $('$http_origin');"
        "$($Unit)`"$($spec.NginxMapKey)`" `"$($spec.HttpOrigin)`";"
        '}'
    )
}

function Get-DeltaNginxOriginAnalysis {
    <#
      Pure analysis of a DELTA NGINX vhost's text against the backend port.
      Same State vocabulary as Get-DeltaIisWebConfigOriginAnalysis, plus:
        NotRequired - no TLS server block: plain HTTP needs no origin rule
                      (the browser's http:// Origin already matches).
      The public host comes from the HTTPS server block's own server_name.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][int]$BackendPort
    )

    $result = [PSCustomObject]@{
        State          = 'Unsupported'
        Reason         = $null
        HostName       = $null
        Tree           = $null
        MapNode        = $null
        FirstServer    = $null
        Locations      = @()
        MissingHeader  = @()
    }

    try {
        $tree = Read-DeltaNginxConfigTree -Content $Content
    }
    catch {
        $result.Reason = "delta.conf could not be parsed ($($_.Exception.Message))."
        return $result
    }
    $result.Tree = $tree

    $servers = @($tree | Where-Object { $_.Name -eq 'server' -and $_.IsBlock })
    $tlsServers = @($servers | Where-Object {
        @($_.Children | Where-Object { $_.Name -eq 'listen' -and ($_.Args -contains 'ssl') }).Count -gt 0
    })
    $result.FirstServer = $servers | Select-Object -First 1

    if ($tlsServers.Count -eq 0) {
        $result.State = 'NotRequired'
        $result.Reason = 'plain HTTP only (no TLS server block).'
        return $result
    }
    if ($tlsServers.Count -gt 1) {
        $result.Reason = 'more than one TLS server block.'
        return $result
    }
    $server = $tlsServers[0]

    $serverNames = @($server.Children | Where-Object { $_.Name -eq 'server_name' } | ForEach-Object { $_.Args })
    if ($serverNames.Count -ne 1 -or -not (Test-DeltaOriginHostName -HostName $serverNames[0])) {
        $result.Reason = "the HTTPS server block must name exactly one host in server_name (found: $(if ($serverNames.Count) { $serverNames -join ' ' } else { 'none' }))."
        return $result
    }
    $hostName = $serverNames[0].ToLowerInvariant()
    $result.HostName = $hostName

    $locations = @(Get-DeltaNginxDescendants -Nodes $server.Children -Name 'location' | Where-Object {
        $_.IsBlock -and @($_.Children | Where-Object { $_.Name -eq 'proxy_pass' -and (Test-DeltaBackendTargetUrl -Url ($_.Args | Select-Object -First 1) -Port $BackendPort) }).Count -gt 0
    })
    if ($locations.Count -eq 0) {
        $result.Reason = "the HTTPS server block has no location that proxies to DELTA on port $BackendPort."
        return $result
    }
    $result.Locations = $locations

    # proxy_set_header at http (top of this file) or server level is
    # inherited only by locations that set none of their own - adding one
    # to such a location would silently drop the inherited headers.
    $inheritedHeaders = @($tree | Where-Object { $_.Name -eq 'proxy_set_header' }) + @($server.Children | Where-Object { $_.Name -eq 'proxy_set_header' })
    if (@($inheritedHeaders | Where-Object { ($_.Args | Select-Object -First 1) -ieq 'Origin' }).Count -gt 0) {
        $result.Reason = 'an Origin header is already set at http or server level.'
        return $result
    }

    $missing = New-Object System.Collections.Generic.List[object]
    foreach ($location in $locations) {
        $headers = @($location.Children | Where-Object { $_.Name -eq 'proxy_set_header' })
        $origin = @($headers | Where-Object { ($_.Args | Select-Object -First 1) -ieq 'Origin' })
        if ($origin.Count -gt 1) {
            $result.Reason = 'a location sets the Origin header more than once.'
            return $result
        }
        if ($origin.Count -eq 1) {
            if (@($origin[0].Args).Count -ne 2 -or $origin[0].Args[1] -cne $Script:DeltaNginxOriginVariable) {
                $result.Reason = "a location already sets a custom Origin header ($(@($origin[0].Args) -join ' '))."
                return $result
            }
            continue
        }
        if ($headers.Count -eq 0 -and $inheritedHeaders.Count -gt 0) {
            $result.Reason = 'a DELTA location relies on inherited proxy_set_header directives; adding one there would drop them.'
            return $result
        }
        $missing.Add($location)
    }
    $result.MissingHeader = $missing.ToArray()

    $maps = @($tree | Where-Object { $_.Name -eq 'map' -and $_.IsBlock -and @($_.Args).Count -eq 2 -and $_.Args[1] -ceq $Script:DeltaNginxOriginVariable })
    $nestedMaps = @(Get-DeltaNginxDescendants -Nodes $servers -Name 'map')
    if ($maps.Count -gt 1 -or $nestedMaps.Count -gt 0) {
        $result.Reason = "the $($Script:DeltaNginxOriginVariable) map is defined more than once or in the wrong place."
        return $result
    }

    $mapCurrent = $false
    if ($maps.Count -eq 1) {
        $result.MapNode = $maps[0]
        $spec = Get-DeltaOriginRuleSpec -HostName $hostName
        $entries = @($maps[0].Children | ForEach-Object { "$($_.Name)=>$(@($_.Args) -join ' ')" })
        $expected = @("default=>`$http_origin", "$($spec.NginxMapKey)=>$($spec.HttpOrigin)")
        $mapCurrent = $maps[0].Args[0] -ceq $Script:DeltaNginxOriginMapSource -and
            $entries.Count -eq 2 -and (@($entries | Sort-Object) -join "`n") -ceq (@($expected | Sort-Object) -join "`n")
    }

    if ($mapCurrent -and $missing.Count -eq 0) {
        $result.State = 'Current'
    }
    elseif ($maps.Count -eq 0 -and $missing.Count -eq $locations.Count) {
        $result.State = 'Missing'
    }
    else {
        $result.State = 'Stale'
        $result.Reason = if (-not $mapCurrent -and $maps.Count -eq 1) { 'the origin map differs from the validated rule (for example an older host name).' } else { 'the origin rule is only partly present.' }
    }
    return $result
}

function Get-DeltaTextLineStart {
    param([string]$Content, [int]$Offset)
    if ($Offset -le 0) { return 0 }
    return $Content.LastIndexOf("`n", $Offset - 1) + 1
}

function Get-DeltaTextIndentAt {
    param([string]$Content, [int]$Offset)
    $lineStart = Get-DeltaTextLineStart -Content $Content -Offset $Offset
    $indent = $Content.Substring($lineStart, $Offset - $lineStart)
    if ($indent.Trim().Length -gt 0) { return '' }
    return $indent
}

function Set-DeltaNginxOriginRule {
    <#
      Pure. Returns delta.conf's text with the validated origin rule added
      (Missing) or brought up to date (Stale): the map is inserted before
      the first server block (or replaced in place), and each DELTA
      location in the HTTPS server block that lacks it gets
      `proxy_set_header Origin $delta_proxy_origin;` after its last
      proxy_set_header (or after proxy_pass). Nothing else in the file is
      touched. Other states return the content unchanged.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][int]$BackendPort
    )

    $analysis = Get-DeltaNginxOriginAnalysis -Content $Content -BackendPort $BackendPort
    if ($analysis.State -notin @('Missing', 'Stale')) {
        return [PSCustomObject]@{ Changed = $false; Content = $Content; StateBefore = $analysis.State; Reason = $analysis.Reason; HostName = $analysis.HostName }
    }

    $newline = if ($Content.Contains("`r`n")) { "`r`n" } else { "`n" }
    $edits = New-Object System.Collections.Generic.List[object]

    if ($analysis.MapNode) {
        $indent = Get-DeltaTextIndentAt -Content $Content -Offset $analysis.MapNode.Start
        $mapText = (Get-DeltaNginxOriginMapLines -HostName $analysis.HostName | ForEach-Object -Begin { $first = $true } -Process {
            if ($first) { $first = $false; $_ } else { $indent + $_ }
        }) -join $newline
        $edits.Add([PSCustomObject]@{ Start = $analysis.MapNode.Start; End = $analysis.MapNode.End; Text = $mapText })
    }
    else {
        $insertAt = Get-DeltaTextLineStart -Content $Content -Offset $analysis.FirstServer.Start
        $indent = Get-DeltaTextIndentAt -Content $Content -Offset $analysis.FirstServer.Start
        $block = @(
            "# $($Script:DeltaOriginRuleName): rewrites the Origin header only when it"
            '# is exactly this site''s own HTTPS origin, so DELTA''s CSRF check accepts'
            '# its own login and form posts. Every other Origin passes unchanged. See'
            "# $($Script:DeltaOriginDocReference)."
        ) + @(Get-DeltaNginxOriginMapLines -HostName $analysis.HostName)
        $text = (($block | ForEach-Object { $indent + $_ }) -join $newline) + $newline + $newline
        $edits.Add([PSCustomObject]@{ Start = $insertAt; End = $insertAt; Text = $text })
    }

    foreach ($location in $analysis.MissingHeader) {
        $reference = @($location.Children | Where-Object { $_.Name -eq 'proxy_set_header' }) | Select-Object -Last 1
        if (-not $reference) {
            $reference = @($location.Children | Where-Object { $_.Name -eq 'proxy_pass' }) | Select-Object -First 1
        }
        $indent = Get-DeltaTextIndentAt -Content $Content -Offset $reference.Start
        $text = $newline + $newline +
            $indent + "# $($Script:DeltaOriginRuleName) - see the map at the top of this file." + $newline +
            $indent + "proxy_set_header Origin            $($Script:DeltaNginxOriginVariable);"
        $edits.Add([PSCustomObject]@{ Start = $reference.End; End = $reference.End; Text = $text })
    }

    $newContent = $Content
    foreach ($edit in ($edits | Sort-Object -Property Start -Descending)) {
        $newContent = $newContent.Substring(0, $edit.Start) + $edit.Text + $newContent.Substring($edit.End)
    }

    return [PSCustomObject]@{ Changed = $true; Content = $newContent; StateBefore = $analysis.State; Reason = $analysis.Reason; HostName = $analysis.HostName }
}

# ---------------------------------------------------------------------------
# Pure - retirement (removing ONLY the installer-managed origin rule)
# ---------------------------------------------------------------------------
#
# The origin rule is a temporary workaround (docs\02, "Compatibility and
# retirement"). It is identified by installer-managed names only:
#   IIS   - the rule named $Script:DeltaOriginRuleName;
#   NGINX - the map defining $Script:DeltaNginxOriginVariable and every
#           "proxy_set_header Origin $delta_proxy_origin;", plus the marker
#           comments the installer wrote directly above them.
# Removal requires the rule to be EXACTLY the installer's (state Current). A
# rule an administrator changed is reported, never removed; nothing else in
# the file is touched.

function Remove-DeltaIisWebConfigOriginRule {
    <# Pure. web.config without the installer's origin rule. Changed only when that exact rule was present. #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][int]$BackendPort
    )
    $analysis = Get-DeltaIisWebConfigOriginAnalysis -Content $Content -HostName $HostName -BackendPort $BackendPort
    if ($analysis.State -ne 'Current') {
        $reason = switch ($analysis.State) {
            'Missing' { 'no origin rule is present.' }
            'Stale'   { 'the origin rule differs from the installer-managed rule (changed by hand?); it is not removed automatically.' }
            default   { $analysis.Reason }
        }
        return [PSCustomObject]@{ Changed = $false; Content = $Content; StateBefore = $analysis.State; Reason = $reason }
    }
    Remove-DeltaIisRuleElement -RulesNode $analysis.RulesNode -Rule $analysis.OriginRule
    return [PSCustomObject]@{ Changed = $true; Content = (ConvertTo-DeltaXmlText -Document $analysis.Document); StateBefore = 'Current'; Reason = $null }
}

function Get-DeltaTextLineRange {
    <# [start, end) of the whole line(s) spanning offsets $From..$To, including the final newline. #>
    param([string]$Content, [int]$From, [int]$To)
    $start = Get-DeltaTextLineStart -Content $Content -Offset $From
    $nl = $Content.IndexOf("`n", [Math]::Max($To - 1, 0))
    $end = if ($nl -lt 0) { $Content.Length } else { $nl + 1 }
    return @($start, $end)
}

function Remove-DeltaNginxOriginRule {
    <#
      Pure. delta.conf without the installer's origin map and Origin headers,
      including the marker comment lines directly above each and one blank
      line that separated them. Changed only when the rule was exactly the
      installer's (state Current).
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][int]$BackendPort
    )
    $analysis = Get-DeltaNginxOriginAnalysis -Content $Content -BackendPort $BackendPort
    if ($analysis.State -ne 'Current') {
        $reason = switch ($analysis.State) {
            'Missing'     { 'no origin rule is present.' }
            'NotRequired' { 'plain HTTP only.' }
            'Stale'       { 'the origin rule differs from the installer-managed rule or is partial; it is not removed automatically.' }
            default       { $analysis.Reason }
        }
        return [PSCustomObject]@{ Changed = $false; Content = $Content; StateBefore = $analysis.State; Reason = $reason }
    }

    $lines = New-Object System.Collections.Generic.List[object]
    $expand = {
        param([int]$From, [int]$To, [bool]$BlankAfter)
        $range = Get-DeltaTextLineRange -Content $Content -From $From -To $To
        $start = $range[0]; $end = $range[1]
        # marker comments directly above: a run of comment lines whose first
        # line names the rule
        $probeStart = $start
        $commentStart = $null
        while ($probeStart -gt 0) {
            $prevStart = Get-DeltaTextLineStart -Content $Content -Offset ($probeStart - 1)
            $prevLine = $Content.Substring($prevStart, $probeStart - $prevStart).Trim()
            if ($prevLine.StartsWith('#')) {
                $probeStart = $prevStart
                if ($prevLine.Contains($Script:DeltaOriginRuleName)) { $commentStart = $prevStart }
            }
            else { break }
        }
        if ($null -ne $commentStart) { $start = $commentStart }
        # one separating blank line (after the map, before a header comment)
        if ($BlankAfter) {
            $nl = $Content.IndexOf("`n", $end)
            if ($nl -ge 0 -and $Content.Substring($end, $nl - $end).Trim().Length -eq 0) { $end = $nl + 1 }
        }
        elseif ($start -gt 0) {
            $prevStart = Get-DeltaTextLineStart -Content $Content -Offset ($start - 1)
            if ($Content.Substring($prevStart, $start - $prevStart).Trim().Length -eq 0) { $start = $prevStart }
        }
        $lines.Add(@($start, $end))
    }
    & $expand $analysis.MapNode.Start $analysis.MapNode.End $true
    foreach ($location in $analysis.Locations) {
        foreach ($header in @($location.Children | Where-Object { $_.Name -eq 'proxy_set_header' -and ($_.Args | Select-Object -First 1) -ieq 'Origin' })) {
            & $expand $header.Start $header.End $false
        }
    }
    $newContent = $Content
    foreach ($range in ($lines | Sort-Object -Property { $_[0] } -Descending)) {
        $newContent = $newContent.Remove($range[0], $range[1] - $range[0])
    }
    return [PSCustomObject]@{ Changed = $true; Content = $newContent; StateBefore = 'Current'; Reason = $null }
}

function Get-DeltaOriginProbeVerdict {
    <#
      Pure. Reads the answer DELTA gave to a dummy login POST (no valid
      credentials, no CSRF token) that carried Origin: https://<host>:
        Rejected - React Router's origin check refused the request before
                   any action ran: plain "Bad Request" (document POST) or a
                   sanitized "Unexpected Server Error" (.data POST), status 400.
        Accepted - the origin check passed and the login action answered
                   (CSRF or credential error): the origin is handled.
        Unknown  - anything else (DELTA down, proxy error, unexpected page).
    #>
    param([AllowNull()][string]$Status, [AllowNull()][AllowEmptyString()][string]$Body)
    if ($null -eq $Body) { $Body = '' }
    if ($Body -match 'CSRF validation failed|Email or password do not match|email_or_password_do_not_match|csrf_validation_failed') { return 'Accepted' }
    # Document POST: plain "Bad Request". Single-fetch (.data) POST: a sanitized
    # "Unexpected Server Error" (React Router hides the original error). Any
    # other server error reads the same way - the safe side: keep the rule,
    # or roll a retirement back.
    if ("$Status" -eq '400' -and ($Body.Trim() -eq 'Bad Request' -or ($Body -match 'SanitizedError' -and $Body -match 'Unexpected Server Error'))) { return 'Rejected' }
    return 'Unknown'
}

# ---------------------------------------------------------------------------
# Machine access - shared helpers
# ---------------------------------------------------------------------------

function New-DeltaOriginResult {
    param(
        [Parameter(Mandatory)][ValidateSet('IIS', 'NGINX')][string]$Provider,
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][ValidateSet('Current', 'Changed', 'NotRequired', 'Repairable', 'Retirable', 'Retired', 'Unsupported', 'Failed', 'RollbackFailed')][string]$State,
        [string]$HostName,
        [string]$Reason,
        [string]$BackupPath,
        [string]$ConfigPath,
        [string]$SiteName,
        [string]$Topology,
        [bool]$HttpsOnlyWanted = $false,
        # False once the runtime itself handles the proxy (Invoke-DeltaOriginProbe -Mode Direct
        # accepted): the origin rule is then neither added nor kept (retirement).
        [bool]$OriginWanted = $true
    )
    return [PSCustomObject]@{
        Provider        = $Provider
        Target          = $Target
        SiteName        = $SiteName
        HostName        = $HostName
        State           = $State
        Reason          = $Reason
        BackupPath      = $BackupPath
        ConfigPath      = $ConfigPath
        Topology        = $Topology
        HttpsOnlyWanted = $HttpsOnlyWanted
        OriginWanted    = $OriginWanted
    }
}

function Read-DeltaTextFilePreservingEncoding {
    <# Reads a text file and reports whether it began with a UTF-8 byte-order mark, so it can be written back the same way. #>
    param([Parameter(Mandatory)][string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $offset = if ($hasBom) { 3 } else { 0 }
    $text = (New-Object System.Text.UTF8Encoding($false)).GetString($bytes, $offset, $bytes.Length - $offset)
    return [PSCustomObject]@{ Text = $text; HasBom = $hasBom; Bytes = $bytes }
}

function Write-DeltaTextFilePreservingEncoding {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][bool]$HasBom)
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($HasBom)))
}

function New-DeltaOriginBackupDirectory {
    <#
      <AppRoot>-backups\proxy-origin-<timestamp>\ - next to the deployment
      backups setup.ps1 already writes, and deliberately outside every web
      root and outside NGINX's conf.d (a *.conf copy there would be loaded
      by NGINX; a web.config copy in a site root could be served).
    #>
    param([Parameter(Mandatory)][string]$AppRoot)
    $root = $AppRoot.TrimEnd('\') + '-backups'
    $base = Join-Path -Path $root -ChildPath ("proxy-origin-$(Get-Date -Format 'yyyyMMdd-HHmmss')")
    # Never reuse a folder: two runs within the same second must not mix
    # their backups or append to each other's RESTORE.txt.
    $path = $base
    $suffix = 1
    while (Test-Path -LiteralPath $path) {
        $suffix++
        $path = "$base-$suffix"
    }
    New-Item -Path $path -ItemType Directory -Force | Out-Null
    return $path
}

function Add-DeltaOriginRestoreNote {
    param([Parameter(Mandatory)][string]$BackupDirectory, [Parameter(Mandatory)][string[]]$Lines)
    $notePath = Join-Path -Path $BackupDirectory -ChildPath 'RESTORE.txt'
    if (-not (Test-Path -LiteralPath $notePath)) {
        $header = @(
            'DELTA reverse proxy origin rule - backups taken by setup.ps1 before changing anything.'
            "Taken: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
            "Why: $($Script:DeltaOriginDocReference)"
            ''
            'To undo by hand, run the commands below from an elevated PowerShell session.'
            ''
        )
        [System.IO.File]::WriteAllLines($notePath, $header)
    }
    [System.IO.File]::AppendAllText($notePath, (($Lines -join [Environment]::NewLine) + [Environment]::NewLine + [Environment]::NewLine))
}

function Invoke-DeltaOriginProbe {
    <#
      A dummy login POST (no valid credentials, no CSRF token, so it can
      never sign anyone in or create a session) carrying Origin:
      https://<host>, read with Get-DeltaOriginProbeVerdict:

        -Mode Direct  straight to DELTA on localhost with exactly the headers
                      a proxy forwards (Host, X-Forwarded-Proto/Host/Port) but
                      WITHOUT the origin rewrite. Accepted means the runtime
                      itself handles the proxy (a future DELTA honouring
                      X-Forwarded-Proto or configured allowed origins): the
                      origin rule is then no longer needed - and would break
                      logins, because it rewrites the origin to http://.
        -Mode Proxy   through the local IIS/NGINX over HTTPS (curl.exe, the
                      host resolved to 127.0.0.1, certificate not checked:
                      this is a loopback check of the login path, not of
                      PKI). Accepted means a browser's login POST passes the
                      origin check through the proxy as configured now.

      Never throws; Unknown when DELTA, the proxy or curl.exe is not usable.
      Each rejected probe leaves one "origin does not match" line in
      DELTA's error log.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('Direct', 'Proxy')][string]$Mode,
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][int]$BackendPort,
        [int]$HttpsPort = 443
    )
    $form = 'email=origin-probe%40example.invalid&password=origin-probe&csrfToken=origin-probe'
    $status = $null; $body = ''
    try {
        if ($Mode -eq 'Direct') {
            $req = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:$BackendPort/en/user/login.data")
            $req.Method = 'POST'; $req.AllowAutoRedirect = $false; $req.Timeout = 15000; $req.ReadWriteTimeout = 15000
            $req.Host = $HostName
            $req.ContentType = 'application/x-www-form-urlencoded'
            $req.Headers.Add('Origin', "https://$HostName")
            $req.Headers.Add('X-Forwarded-Proto', 'https')
            $req.Headers.Add('X-Forwarded-Host', $HostName)
            $req.Headers.Add('X-Forwarded-Port', '443')
            $bytes = [System.Text.Encoding]::ASCII.GetBytes($form)
            $req.ContentLength = $bytes.Length
            $stream = $req.GetRequestStream(); try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Close() }
            $resp = $null
            try { $resp = $req.GetResponse() } catch [System.Net.WebException] { $resp = $_.Exception.Response; if (-not $resp) { throw } }
            try {
                $status = [string][int]$resp.StatusCode
                $reader = New-Object System.IO.StreamReader($resp.GetResponseStream()); $body = $reader.ReadToEnd(); $reader.Dispose()
            }
            finally { $resp.Close() }
        }
        else {
            $curl = Join-Path -Path $env:windir -ChildPath 'System32\curl.exe'
            if (-not (Test-Path -LiteralPath $curl)) {
                return [PSCustomObject]@{ Mode = $Mode; Verdict = 'Unknown'; Status = $null; Detail = 'curl.exe is not available' }
            }
            $url = if ($HttpsPort -eq 443) { "https://$HostName/en/user/login.data" } else { "https://$($HostName):$HttpsPort/en/user/login.data" }
            $tmp = [System.IO.Path]::GetTempFileName()
            try {
                $previousEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
                try { $out = & $curl -s -k --max-time 15 --resolve "$($HostName):$($HttpsPort):127.0.0.1" -X POST -H "Origin: https://$HostName" -H 'Content-Type: application/x-www-form-urlencoded' --data-binary $form -o $tmp -w '%{http_code}' $url 2>$null }
                finally { $ErrorActionPreference = $previousEap }
                $status = "$out".Trim()
                $body = [System.IO.File]::ReadAllText($tmp)
            }
            finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        }
    }
    catch {
        return [PSCustomObject]@{ Mode = $Mode; Verdict = 'Unknown'; Status = $status; Detail = $_.Exception.Message }
    }
    $verdict = Get-DeltaOriginProbeVerdict -Status $status -Body $body
    $sample = ($body -replace '\s+', ' ').Trim()
    if ($sample.Length -gt 120) { $sample = $sample.Substring(0, 120) }
    return [PSCustomObject]@{ Mode = $Mode; Verdict = $verdict; Status = $status; Detail = $sample }
}

# ---------------------------------------------------------------------------
# Machine access - IIS
# ---------------------------------------------------------------------------

function Get-DeltaIisSiteOriginHostNames {
    <# The distinct, non-empty host names of $Site's http and https bindings, lower-cased. #>
    param([Parameter(Mandatory)]$Site)
    $names = foreach ($binding in $Site.Bindings) {
        if ($binding.Protocol -notin @('http', 'https')) { continue }
        $parts = ([string]$binding.BindingInformation) -split ':'
        if ($parts.Count -ge 3 -and $parts[-1]) { $parts[-1].ToLowerInvariant() }
    }
    return @($names | Sort-Object -Unique)
}

function Test-DeltaIisBindingCertificatePresent {
    <# Whether the certificate an https binding names is in the machine store (separate so the offline tests can stub it). #>
    param([Parameter(Mandatory)][string]$StoreName, [Parameter(Mandatory)][string]$Thumbprint)
    return (Test-Path -LiteralPath "Cert:\LocalMachine\$StoreName\$Thumbprint")
}

function Get-DeltaIisSiteTopologyFacts {
    <#
      The binding facts Resolve-DeltaProxyTopology needs for one host of
      $Site: whether an https binding serves it (its own host header, or
      none), whether that binding's certificate is in the machine store,
      and whether an http binding serves it (so a redirect is meaningful).
    #>
    param([Parameter(Mandatory)]$Site, [Parameter(Mandatory)][string]$HostName)

    $hasTls = $false; $certificatePresent = $false; $hasHttp = $false
    foreach ($binding in $Site.Bindings) {
        $parts = ([string]$binding.BindingInformation) -split ':'
        $bindingHost = if ($parts.Count -ge 3) { $parts[-1].ToLowerInvariant() } else { '' }
        if ($bindingHost -and $bindingHost -ne $HostName.ToLowerInvariant()) { continue }
        if ($binding.Protocol -eq 'http') { $hasHttp = $true }
        if ($binding.Protocol -eq 'https') {
            $hasTls = $true
            try {
                $hash = $binding.CertificateHash
                if ($hash -and $hash.Length -gt 0) {
                    $thumbprint = -join ($hash | ForEach-Object { $_.ToString('X2') })
                    $store = if ($binding.CertificateStoreName) { [string]$binding.CertificateStoreName } else { 'My' }
                    if (Test-DeltaIisBindingCertificatePresent -StoreName $store -Thumbprint $thumbprint) { $certificatePresent = $true }
                }
            }
            catch { }
        }
    }
    return [PSCustomObject]@{ HasTlsForHost = $hasTls; CertificatePresent = $certificatePresent; HasHttpForHost = $hasHttp }
}

function Get-DeltaIisServerLevelProxyFindings {
    <#
      Rewrite rules outside any site's web.config that send traffic to
      DELTA - server-level (global) rules, or site rules stored in
      applicationHost.config <location> sections. Those layouts are not
      edited automatically; each is reported. Best effort: an unreadable
      section yields no finding rather than an error.
    #>
    param([Parameter(Mandatory)]$ServerManager, [Parameter(Mandatory)][int]$BackendPort, [Parameter(Mandatory)][string[]]$SiteNames)

    $findings = New-Object System.Collections.Generic.List[string]
    $configuration = $ServerManager.GetApplicationHostConfiguration()

    $inspect = {
        param($Section, [string]$Where)
        try {
            foreach ($rule in $Section.GetCollection()) {
                $action = $rule.GetChildElement('action')
                if ($action -and ([string]$action.GetAttributeValue('type')) -ieq 'Rewrite' -and
                    (Test-DeltaBackendTargetUrl -Url ([string]$action.GetAttributeValue('url')) -Port $BackendPort)) {
                    $findings.Add("$Where rule '$($rule.GetAttributeValue('name'))' proxies to DELTA. Server-level rules are not changed automatically.")
                }
            }
        }
        catch { }
    }

    try { & $inspect ($configuration.GetSection('system.webServer/rewrite/globalRules')) 'Server-level (global)' } catch { }
    foreach ($siteName in $SiteNames) {
        try { & $inspect ($configuration.GetSection('system.webServer/rewrite/rules', $siteName)) "applicationHost.config <location path='$siteName'>" } catch { }
    }
    return $findings.ToArray()
}

function Get-DeltaIisOriginCandidates {
    <#
      Every IIS site whose root web.config proxies to DELTA on $BackendPort,
      each with its analysis. Read-only. Emits the results to the pipeline
      (callers collect them with @()); nothing when IIS or
      Microsoft.Web.Administration is not present.
    #>
    param([Parameter(Mandatory)][int]$BackendPort, [AllowNull()][AllowEmptyString()][string]$PublicUrl)

    $results = New-Object System.Collections.Generic.List[object]
    if (-not (Test-DeltaIisManagementAssemblyAvailable)) { return $results.ToArray() }

    try {
        $serverManager = Get-DeltaIisServerManager
        $sites = @($serverManager.Sites)
    }
    catch {
        return $results.ToArray()
    }

    $preserveHost = Test-DeltaIisPreserveHostHeaderEnabled
    foreach ($site in $sites) {
        $physicalPath = $null
        try {
            $physicalPath = [System.Environment]::ExpandEnvironmentVariables((Get-DeltaIisSitePhysicalPath -Site $site))
        }
        catch { continue }
        if (-not $physicalPath) { continue }
        $webConfigPath = Join-Path -Path $physicalPath -ChildPath 'web.config'
        if (-not (Test-Path -LiteralPath $webConfigPath)) { continue }

        try { $file = Read-DeltaTextFilePreservingEncoding -Path $webConfigPath } catch { continue }
        if (-not $file.Text.Contains([string]$BackendPort)) { continue }

        # @(): a site with exactly one host name comes back as a bare string,
        # whose .Count throws under Set-StrictMode and whose [0] is its first
        # character.
        $hostNames = @(Get-DeltaIisSiteOriginHostNames -Site $site)
        $target = "site '$($site.Name)'"
        # A placeholder host is enough to find out whether this file proxies
        # to DELTA at all before the host question is asked.
        $probe = Get-DeltaIisWebConfigOriginAnalysis -Content $file.Text -HostName 'origin-probe.invalid' -BackendPort $BackendPort
        if ($probe.State -eq 'NotProxy') { continue }

        $siteName = [string]$site.Name
        if ($hostNames.Count -ne 1) {
            $reason = if ($hostNames.Count -eq 0) { 'the site has no host name in its bindings, so its public origin is not known.' } else { "the site answers to more than one host name ($($hostNames -join ', '))." }
            $results.Add((New-DeltaOriginResult -Provider IIS -Target $target -SiteName $siteName -State Unsupported -Reason $reason -ConfigPath $webConfigPath))
            continue
        }

        $hostName = $hostNames[0]
        $facts = Get-DeltaIisSiteTopologyFacts -Site $site -HostName $hostName
        $topology = Resolve-DeltaProxyTopology -HostName $hostName -HasTlsForHost $facts.HasTlsForHost -CertificatePresent $facts.CertificatePresent -PublicUrl $PublicUrl
        $wanted = ($topology.Topology -eq 'TlsAtProxy') -and $facts.HasHttpForHost
        $common = @{ Provider = 'IIS'; Target = $target; SiteName = $siteName; HostName = $hostName; ConfigPath = $webConfigPath; Topology = $topology.Topology; HttpsOnlyWanted = $wanted }

        # Topologies the installer cannot handle safely stop here: nothing is
        # changed for this site (docs\02, Proxy topology and HTTPS-only).
        if ($topology.Topology -in @('UpstreamTls', 'Ambiguous')) {
            $results.Add((New-DeltaOriginResult @common -State Unsupported -Reason "topology $($topology.Topology): $($topology.Reason)"))
            continue
        }

        $analysis = Get-DeltaIisWebConfigOriginAnalysis -Content $file.Text -HostName $hostName -BackendPort $BackendPort
        if ($analysis.State -notin @('Current', 'Missing', 'Stale')) {
            $results.Add((New-DeltaOriginResult @common -State Unsupported -Reason $analysis.Reason))
            continue
        }
        if (-not $preserveHost) {
            # Without the original Host the rule cannot help (validated:
            # probe A13), and preserveHostHeader is a server-wide ARR setting
            # this function never changes.
            $results.Add((New-DeltaOriginResult @common -State Unsupported -Reason 'ARR preserveHostHeader is False. The origin rule depends on the original Host header, so it is not added until that is True. Run setup-iis.ps1, which sets it (a server-wide setting).'))
            continue
        }
        $httpsOnly = Get-DeltaIisWebConfigHttpsOnlyAnalysis -Content $file.Text -HostName $hostName -BackendPort $BackendPort -Wanted $wanted
        $needs = New-Object System.Collections.Generic.List[string]
        if ($analysis.State -ne 'Current') { $needs.Add("origin rule $($analysis.State.ToLowerInvariant())$(if ($analysis.Reason) { " ($($analysis.Reason.TrimEnd('.')))" })") }
        if (-not (Test-DeltaIisServerVariableAllowed -Name $Script:DeltaOriginServerVariable)) { $needs.Add('HTTP_ORIGIN not permitted at the server level') }
        if ($httpsOnly.State -in @('Missing', 'Stale')) { $needs.Add("HTTPS-only rule $($httpsOnly.State.ToLowerInvariant())$(if ($httpsOnly.Reason) { " ($($httpsOnly.Reason.TrimEnd('.')))" })") }
        $note = "topology $($topology.Topology)$(if ($httpsOnly.State -eq 'Covered') { "; HTTPS-only already provided: $($httpsOnly.Reason.TrimEnd('.'))" })"
        if ($needs.Count -gt 0) {
            $results.Add((New-DeltaOriginResult @common -State Repairable -Reason "$($needs -join '; ') [$note]"))
        }
        else {
            $results.Add((New-DeltaOriginResult @common -State Current -Reason $note))
        }
    }

    foreach ($finding in @(Get-DeltaIisServerLevelProxyFindings -ServerManager $serverManager -BackendPort $BackendPort -SiteNames @($sites | ForEach-Object { $_.Name }))) {
        $results.Add((New-DeltaOriginResult -Provider IIS -Target 'server configuration' -State Unsupported -Reason $finding))
    }
    return $results.ToArray()
}

function Test-DeltaIisServerVariableAllowed {
    param([Parameter(Mandatory)][string]$Name)
    # Assigned first, never wrapped in @(): the helper returns its array with
    # the unary comma, so @(...) around the call would yield an array that
    # holds the array, and -contains would never match.
    $names = Get-DeltaIisAllowedServerVariableNames
    return ($names -contains $Name)
}

function Set-DeltaIisServerVariableAllowed {
    <#
      Adds $Name to the machine-wide allowedServerVariables collection
      (MACHINE/WEBROOT/APPHOST), the same place setup-iis.ps1 puts the
      X-Forwarded variables, or removes it again ($Remove, used only to roll
      back an addition made by this same run). Returns $true if it changed
      anything.
    #>
    param([Parameter(Mandatory)][string]$Name, [switch]$Remove)

    $serverManager = Get-DeltaIisServerManager
    $configuration = Get-DeltaIisApplicationHostConfiguration -ServerManager $serverManager
    $section = Get-DeltaIisConfigurationSection -Configuration $configuration -SectionPath 'system.webServer/rewrite/allowedServerVariables'
    $collection = $section.GetCollection()
    $existing = @($collection | Where-Object { ([string]$_.GetAttributeValue('name')) -ieq $Name })

    if ($Remove) {
        if ($existing.Count -eq 0) { return $false }
        foreach ($element in $existing) { $collection.Remove($element) }
    }
    else {
        if ($existing.Count -gt 0) { return $false }
        $element = $collection.CreateElement('add')
        $element.SetAttributeValue('name', $Name)
        [void]$collection.Add($element)
    }
    Save-DeltaIisConfiguration -ServerManager $serverManager -SectionName 'system.webServer/rewrite/allowedServerVariables' -PropertyDescription "$(if ($Remove) { '-' } else { '+' })$Name"
    return $true
}

function Invoke-DeltaIisOriginRuleRepair {
    <#
      Applies the origin rule to one recognised IIS site, in this order:
        1. back up the site's web.config (and applicationHost.config, when
           the server-level allow-list must change) to $BackupDirectory;
        2. permit HTTP_ORIGIN machine-wide if it is not already permitted;
        3. write web.config with only the origin rule inserted or updated;
        4. validate: the file re-reads as Current, IIS itself parses the
           site's rewrite rules and finds the rule, and HTTP_ORIGIN reads
           back as permitted.
      Any failure restores web.config byte for byte and removes an
      HTTP_ORIGIN entry this run added. IIS picks up web.config and
      applicationHost.config changes on its own; nothing is restarted.
    #>
    param(
        [Parameter(Mandatory)][PSCustomObject]$Candidate,
        [Parameter(Mandatory)][int]$BackendPort,
        [Parameter(Mandatory)][string]$BackupDirectory
    )

    $siteName = $Candidate.SiteName
    $webConfigPath = $Candidate.ConfigPath
    $file = Read-DeltaTextFilePreservingEncoding -Path $webConfigPath
    $wanted = [bool]$Candidate.HttpsOnlyWanted
    $originWanted = if ($Candidate.PSObject.Properties.Name -contains 'OriginWanted') { [bool]$Candidate.OriginWanted } else { $true }
    $originEdit = if ($originWanted) { Set-DeltaIisWebConfigOriginRule -Content $file.Text -HostName $Candidate.HostName -BackendPort $BackendPort } else { [PSCustomObject]@{ Changed = $false; Content = $file.Text; StateBefore = 'NotWanted' } }
    $httpsEdit = Set-DeltaIisWebConfigHttpsOnlyRule -Content $originEdit.Content -HostName $Candidate.HostName -BackendPort $BackendPort -Wanted $wanted
    $edit = [PSCustomObject]@{ Changed = ($originEdit.Changed -or $httpsEdit.Changed); Content = $httpsEdit.Content; StateBefore = $originEdit.StateBefore }
    $needsVariable = $originWanted -and -not (Test-DeltaIisServerVariableAllowed -Name $Script:DeltaOriginServerVariable)

    if (-not $edit.Changed -and -not $needsVariable) {
        return (New-DeltaOriginResult -Provider IIS -Target $Candidate.Target -SiteName $siteName -HostName $Candidate.HostName -State Current -ConfigPath $webConfigPath)
    }

    $safeName = ($siteName -replace '[^A-Za-z0-9._-]', '_')
    $backupPath = Join-Path -Path $BackupDirectory -ChildPath "iis-site-$safeName-web.config"
    [System.IO.File]::WriteAllBytes($backupPath, $file.Bytes)
    $restoreLines = @("# IIS site '$siteName'", "Copy-Item -LiteralPath '$backupPath' -Destination '$webConfigPath' -Force")

    $addedVariable = $false
    $written = $false
    try {
        if ($needsVariable) {
            $applicationHostPath = Join-Path -Path $env:windir -ChildPath 'System32\inetsrv\config\applicationHost.config'
            if (Test-Path -LiteralPath $applicationHostPath) {
                Copy-Item -LiteralPath $applicationHostPath -Destination (Join-Path -Path $BackupDirectory -ChildPath 'applicationHost.config') -Force
            }
            $addedVariable = Set-DeltaIisServerVariableAllowed -Name $Script:DeltaOriginServerVariable
            if ($addedVariable) {
                $restoreLines += "& `"`$env:windir\System32\inetsrv\appcmd.exe`" set config -section:system.webServer/rewrite/allowedServerVariables /-`"[name='$($Script:DeltaOriginServerVariable)']`" /commit:apphost"
            }
        }
        Add-DeltaOriginRestoreNote -BackupDirectory $BackupDirectory -Lines $restoreLines

        if ($edit.Changed) {
            Write-DeltaTextFilePreservingEncoding -Path $webConfigPath -Text $edit.Content -HasBom $file.HasBom
            $written = $true
        }

        # Validation - re-read everything rather than trusting the writes.
        $reread = Read-DeltaTextFilePreservingEncoding -Path $webConfigPath
        $after = Get-DeltaIisWebConfigOriginAnalysis -Content $reread.Text -HostName $Candidate.HostName -BackendPort $BackendPort
        if ($originWanted -and $after.State -ne 'Current') {
            throw "after the change web.config reads as '$($after.State)'$(if ($after.Reason) { ": $($after.Reason)" })"
        }
        $afterHttps = Get-DeltaIisWebConfigHttpsOnlyAnalysis -Content $reread.Text -HostName $Candidate.HostName -BackendPort $BackendPort -Wanted $wanted
        if ($afterHttps.State -notin @('Current', 'Covered')) {
            throw "after the change the HTTPS-only rule reads as '$($afterHttps.State)'$(if ($afterHttps.Reason) { ": $($afterHttps.Reason)" })"
        }
        if ($originWanted -and -not (Test-DeltaIisServerVariableAllowed -Name $Script:DeltaOriginServerVariable)) {
            throw 'HTTP_ORIGIN does not read back as permitted at the server level.'
        }
        $verifyManager = Get-DeltaIisServerManager
        $rules = $verifyManager.GetWebConfiguration($siteName).GetSection('system.webServer/rewrite/rules').GetCollection()
        $names = @($rules | ForEach-Object { [string]$_.GetAttributeValue('name') })
        if ($originWanted -and $names -notcontains $Script:DeltaOriginRuleName) {
            throw "IIS does not report the rule '$($Script:DeltaOriginRuleName)' for site '$siteName'."
        }
        $proxyPosition = [array]::IndexOf($names, $after.ProxyRule.GetAttribute('name'))
        if ($originWanted -and [array]::IndexOf($names, $Script:DeltaOriginRuleName) -gt $proxyPosition) {
            throw 'IIS reports the origin rule after the proxy rule.'
        }
        $httpsPosition = [array]::IndexOf($names, $Script:DeltaHttpsOnlyRuleName)
        if ($afterHttps.State -eq 'Current' -and $wanted -and ($httpsPosition -lt 0 -or $httpsPosition -gt $proxyPosition)) {
            throw "IIS does not report the rule '$($Script:DeltaHttpsOnlyRuleName)' ahead of the proxy rule."
        }
        if (-not $wanted -and $httpsPosition -ge 0) {
            throw "IIS still reports the rule '$($Script:DeltaHttpsOnlyRuleName)', which this topology must not have."
        }

        $done = New-Object System.Collections.Generic.List[string]
        if ($originEdit.Changed) { $done.Add($(if ($originEdit.StateBefore -eq 'Stale') { 'origin rule updated in place' } else { 'origin rule inserted before the proxy rule' })) }
        if ($httpsEdit.Changed) { $done.Add($(if ($wanted) { if ($httpsEdit.StateBefore -eq 'Stale') { 'HTTPS-only rule updated' } else { 'HTTPS-only rule added' } } else { 'HTTPS-only rule removed (no longer applicable)' })) }
        if ($addedVariable) { $done.Add('HTTP_ORIGIN permitted at the server level') }
        return (New-DeltaOriginResult -Provider IIS -Target $Candidate.Target -SiteName $siteName -HostName $Candidate.HostName -State Changed -BackupPath $BackupDirectory -ConfigPath $webConfigPath `
            -Topology $Candidate.Topology -HttpsOnlyWanted $wanted -Reason (($done -join '; ') + '.'))
    }
    catch {
        $failure = $_.Exception.Message
        $rollbackErrors = New-Object System.Collections.Generic.List[string]
        if ($written) {
            try { [System.IO.File]::WriteAllBytes($webConfigPath, $file.Bytes) } catch { $rollbackErrors.Add("web.config could not be restored: $($_.Exception.Message)") }
        }
        if ($addedVariable) {
            try { [void](Set-DeltaIisServerVariableAllowed -Name $Script:DeltaOriginServerVariable -Remove) } catch { $rollbackErrors.Add("HTTP_ORIGIN could not be removed from allowedServerVariables: $($_.Exception.Message)") }
        }
        if ($rollbackErrors.Count -gt 0) {
            return (New-DeltaOriginResult -Provider IIS -Target $Candidate.Target -SiteName $siteName -HostName $Candidate.HostName -State RollbackFailed -BackupPath $BackupDirectory -ConfigPath $webConfigPath `
                -Reason "$failure Rollback incomplete: $($rollbackErrors -join ' ') Restore by hand using $BackupDirectory\RESTORE.txt.")
        }
        return (New-DeltaOriginResult -Provider IIS -Target $Candidate.Target -SiteName $siteName -HostName $Candidate.HostName -State Failed -BackupPath $BackupDirectory -ConfigPath $webConfigPath `
            -Reason "$failure The previous configuration was restored.")
    }
}

function Invoke-DeltaIisOriginRuleRetirement {
    <#
      Retires the installer-managed origin rule from one IIS site once the
      runtime handles the proxy itself (docs\02, Compatibility and
      retirement):
        1. back up web.config (kept; never deleted);
        2. remove ONLY the exact installer rule (a changed rule is refused);
        3. validate: the file re-reads without it, IIS no longer reports it,
           and a login POST through the proxy over HTTPS now passes the
           origin check (Invoke-DeltaOriginProbe -Mode Proxy = Accepted);
        4. on any failure restore web.config byte for byte and re-check.
      The HTTPS-only rule and the HTTP_ORIGIN allow-list entry stay.
    #>
    param(
        [Parameter(Mandatory)][PSCustomObject]$Candidate,
        [Parameter(Mandatory)][int]$BackendPort,
        [Parameter(Mandatory)][string]$BackupDirectory
    )
    $siteName = $Candidate.SiteName
    $path = $Candidate.ConfigPath
    $common = @{ Provider = 'IIS'; Target = $Candidate.Target; SiteName = $siteName; HostName = $Candidate.HostName; ConfigPath = $path; Topology = $Candidate.Topology; HttpsOnlyWanted = [bool]$Candidate.HttpsOnlyWanted; OriginWanted = $false }
    $file = Read-DeltaTextFilePreservingEncoding -Path $path
    $edit = Remove-DeltaIisWebConfigOriginRule -Content $file.Text -HostName $Candidate.HostName -BackendPort $BackendPort
    if (-not $edit.Changed) { return (New-DeltaOriginResult @common -State Unsupported -Reason "not retired: $($edit.Reason)") }

    $safeName = ($siteName -replace '[^A-Za-z0-9._-]', '_')
    $backupPath = Join-Path -Path $BackupDirectory -ChildPath "iis-site-$safeName-web.config.before-retirement"
    [System.IO.File]::WriteAllBytes($backupPath, $file.Bytes)
    Add-DeltaOriginRestoreNote -BackupDirectory $BackupDirectory -Lines @("# IIS site '$siteName' (origin rule retirement)", "Copy-Item -LiteralPath '$backupPath' -Destination '$path' -Force")

    $written = $false
    try {
        Write-DeltaTextFilePreservingEncoding -Path $path -Text $edit.Content -HasBom $file.HasBom
        $written = $true
        $after = Get-DeltaIisWebConfigOriginAnalysis -Content (Read-DeltaTextFilePreservingEncoding -Path $path).Text -HostName $Candidate.HostName -BackendPort $BackendPort
        if ($after.State -ne 'Missing') { throw "after retirement web.config reads as '$($after.State)'." }
        $names = @((Get-DeltaIisServerManager).GetWebConfiguration($siteName).GetSection('system.webServer/rewrite/rules').GetCollection() | ForEach-Object { [string]$_.GetAttributeValue('name') })
        if ($names -contains $Script:DeltaOriginRuleName) { throw "IIS still reports the rule '$($Script:DeltaOriginRuleName)'." }
        Start-Sleep -Seconds 2
        $check = Invoke-DeltaOriginProbe -Mode Proxy -HostName $Candidate.HostName -BackendPort $BackendPort
        if ($check.Verdict -ne 'Accepted') { throw "after retirement a login POST through the proxy was $($check.Verdict) (status $($check.Status))." }
        return (New-DeltaOriginResult @common -State Retired -BackupPath $BackupDirectory -Reason 'origin rule retired: the runtime handles the proxy itself, and the login path through the proxy passes without the rule.')
    }
    catch {
        $failure = $_.Exception.Message
        if ($written) {
            try { [System.IO.File]::WriteAllBytes($path, $file.Bytes) }
            catch { return (New-DeltaOriginResult @common -State RollbackFailed -BackupPath $BackupDirectory -Reason "$failure web.config could not be restored: $($_.Exception.Message). Restore by hand using $BackupDirectory\RESTORE.txt.") }
        }
        Start-Sleep -Seconds 2
        $recheck = Invoke-DeltaOriginProbe -Mode Proxy -HostName $Candidate.HostName -BackendPort $BackendPort
        return (New-DeltaOriginResult @common -State Failed -BackupPath $BackupDirectory -Reason "$failure The origin rule was restored (login path through the proxy now: $($recheck.Verdict)).")
    }
}

# ---------------------------------------------------------------------------
# Machine access - NGINX
# ---------------------------------------------------------------------------

function Invoke-DeltaNginxConfigurationTest {
    <#
      `nginx -t` against the installed configuration. Returns
      [PSCustomObject]@{ Passed; Output }. Removes the empty pid file
      `nginx -t` leaves behind when NGINX is stopped (the same side effect
      setup-nginx.ps1's own Test-DeltaNginxConfiguration cleans up), so a
      validation never makes a stopped NGINX look Broken.
    #>
    $stateBefore = Get-DeltaNginxRuntimeState
    $previousEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & $Script:NginxExePath '-t' '-p' $Script:NginxHome '-c' 'conf\nginx.conf' 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousEap
    }
    if ($stateBefore.State -eq 'Stopped') {
        $stateAfter = Get-DeltaNginxRuntimeState
        if ($stateAfter.State -eq 'Broken' -and @($stateAfter.ManagedProcesses).Count -eq 0) {
            Remove-Item -LiteralPath (Get-DeltaNginxPidFilePath) -Force -ErrorAction SilentlyContinue
        }
    }
    $text = (@($output | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine).Trim()
    return [PSCustomObject]@{ Passed = ($exitCode -eq 0); Output = $text }
}

function Get-DeltaNginxOriginCandidate {
    <#
      The DELTA-managed NGINX vhost (C:\nginx\conf\conf.d\delta.conf, owned
      by the DELTA template marker) with its analysis, plus a finding for
      any OTHER file in conf.d or nginx.conf that proxies to DELTA. Returns
      an empty list when NGINX is not installed or nothing proxies to DELTA.

      Topology (docs\02): a vhost without TLS whose host PUBLIC_URL names
      as https:// is "TLS terminated upstream" and is reported, not
      OK. A TLS vhost whose port 80 server proxies to DELTA instead of
      redirecting keeps its state, with a note (an administrator's choice;
      not changed).
    #>
    param([Parameter(Mandatory)][int]$BackendPort, [AllowNull()][AllowEmptyString()][string]$PublicUrl)

    $results = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $Script:NginxExePath)) { return $results.ToArray() }

    if (Test-Path -LiteralPath $Script:DeltaVHostConfigPath) {
        $file = Read-DeltaTextFilePreservingEncoding -Path $Script:DeltaVHostConfigPath
        $target = 'delta.conf'
        if (-not $file.Text.Contains($Script:DeltaNginxVHostOwnershipMarker)) {
            if ($file.Text.Contains([string]$BackendPort)) {
                $results.Add((New-DeltaOriginResult -Provider NGINX -Target $target -State Unsupported -Reason 'delta.conf exists but was not generated by this installer (no DELTA template marker).' -ConfigPath $Script:DeltaVHostConfigPath))
            }
        }
        else {
            $analysis = Get-DeltaNginxOriginAnalysis -Content $file.Text -BackendPort $BackendPort
            $state = switch ($analysis.State) {
                'Current'     { 'Current' }
                'NotRequired' { 'NotRequired' }
                'Missing'     { 'Repairable' }
                'Stale'       { 'Repairable' }
                default       { 'Unsupported' }
            }
            $reason = $analysis.Reason
            $hostName = $analysis.HostName
            $topologyName = $null
            $servers = @($analysis.Tree | Where-Object { $_.Name -eq 'server' -and $_.IsBlock })
            if ($analysis.State -eq 'NotRequired') {
                $plainName = @($servers | ForEach-Object { $_.Children } | Where-Object { $_.Name -eq 'server_name' } | ForEach-Object { $_.Args }) | Select-Object -First 1
                if ($plainName -and (Test-DeltaOriginHostName -HostName $plainName)) {
                    $hostName = $plainName.ToLowerInvariant()
                    $topology = Resolve-DeltaProxyTopology -HostName $hostName -HasTlsForHost $false -PublicUrl $PublicUrl
                    $topologyName = $topology.Topology
                    if ($topology.Topology -eq 'UpstreamTls') {
                        $state = 'Unsupported'
                        $reason = "topology UpstreamTls: $($topology.Reason)"
                    }
                }
            }
            elseif ($analysis.State -in @('Current', 'Missing', 'Stale')) {
                $topologyName = 'TlsAtProxy'
                $plainProxies = @($servers | Where-Object {
                    $server = $_
                    @($server.Children | Where-Object { $_.Name -eq 'listen' -and ($_.Args -contains 'ssl') }).Count -eq 0 -and
                    @(Get-DeltaNginxDescendants -Nodes $server.Children -Name 'proxy_pass' | Where-Object { Test-DeltaBackendTargetUrl -Url ($_.Args | Select-Object -First 1) -Port $BackendPort }).Count -gt 0
                })
                if ($plainProxies.Count -gt 0) {
                    $reason = (@($reason, 'note: a plain-HTTP server block also proxies to DELTA instead of redirecting to HTTPS (not changed; the HTTPS template redirects port 80)') | Where-Object { $_ }) -join ' '
                }
            }
            $results.Add((New-DeltaOriginResult -Provider NGINX -Target $target -HostName $hostName -State $state -Reason $reason -ConfigPath $Script:DeltaVHostConfigPath -Topology $topologyName))
        }
    }

    $otherFiles = @()
    if (Test-Path -LiteralPath $Script:NginxConfDDirectory) {
        $otherFiles += @(Get-ChildItem -LiteralPath $Script:NginxConfDDirectory -Filter '*.conf' -File | Where-Object { $_.FullName -ne $Script:DeltaVHostConfigPath })
    }
    if (Test-Path -LiteralPath $Script:NginxMainConfigPath) { $otherFiles += Get-Item -LiteralPath $Script:NginxMainConfigPath }
    foreach ($other in $otherFiles) {
        try {
            $text = [System.IO.File]::ReadAllText($other.FullName)
            $tree = Read-DeltaNginxConfigTree -Content $text
            $proxies = @(Get-DeltaNginxDescendants -Nodes $tree -Name 'proxy_pass' | Where-Object { Test-DeltaBackendTargetUrl -Url ($_.Args | Select-Object -First 1) -Port $BackendPort })
            if ($proxies.Count -gt 0) {
                $results.Add((New-DeltaOriginResult -Provider NGINX -Target $other.Name -State Unsupported -Reason "$($other.Name) also proxies to DELTA; only the installer's delta.conf is changed automatically." -ConfigPath $other.FullName))
            }
        }
        catch { }
    }
    return $results.ToArray()
}

function Invoke-DeltaNginxOriginRuleRepair {
    <#
      Applies the origin rule to the DELTA-managed delta.conf:
        1. back up delta.conf to $BackupDirectory;
        2. write delta.conf with only the map and Origin header added or
           updated;
        3. validate: the file re-reads as Current and `nginx -t` passes;
        4. if NGINX is running, reload it and confirm it is still running.
      Any failure restores delta.conf byte for byte (and reloads a running
      NGINX back onto it).
    #>
    param(
        [Parameter(Mandatory)][PSCustomObject]$Candidate,
        [Parameter(Mandatory)][int]$BackendPort,
        [Parameter(Mandatory)][string]$BackupDirectory
    )

    $path = $Candidate.ConfigPath
    $file = Read-DeltaTextFilePreservingEncoding -Path $path
    $edit = Set-DeltaNginxOriginRule -Content $file.Text -BackendPort $BackendPort
    if (-not $edit.Changed) {
        $state = if ($edit.StateBefore -eq 'Current') { 'Current' } else { 'Unsupported' }
        return (New-DeltaOriginResult -Provider NGINX -Target $Candidate.Target -HostName $edit.HostName -State $state -Reason $edit.Reason -ConfigPath $path)
    }

    $backupPath = Join-Path -Path $BackupDirectory -ChildPath 'nginx-delta.conf'
    [System.IO.File]::WriteAllBytes($backupPath, $file.Bytes)
    Add-DeltaOriginRestoreNote -BackupDirectory $BackupDirectory -Lines @(
        '# NGINX delta.conf'
        "Copy-Item -LiteralPath '$backupPath' -Destination '$path' -Force"
        "& '$($Script:NginxExePath)' -t -p '$($Script:NginxHome)' -c conf\nginx.conf"
        "& '$($Script:NginxExePath)' -s reload -p '$($Script:NginxHome)' -c conf\nginx.conf   # only if NGINX is running"
    )

    $wasRunning = (Get-DeltaNginxRuntimeState).State -eq 'Running'
    $written = $false
    $reloaded = $false
    try {
        Write-DeltaTextFilePreservingEncoding -Path $path -Text $edit.Content -HasBom $file.HasBom
        $written = $true

        $after = Get-DeltaNginxOriginAnalysis -Content (Read-DeltaTextFilePreservingEncoding -Path $path).Text -BackendPort $BackendPort
        if ($after.State -ne 'Current') {
            throw "after the change delta.conf reads as '$($after.State)'$(if ($after.Reason) { ": $($after.Reason)" })"
        }
        $test = Invoke-DeltaNginxConfigurationTest
        if (-not $test.Passed) {
            throw "nginx -t rejected the change: $($test.Output)"
        }
        if ($wasRunning) {
            Send-DeltaNginxSignal -Signal 'reload'
            $reloaded = $true
            Start-Sleep -Seconds 2
            if ((Get-DeltaNginxRuntimeState).State -ne 'Running') {
                throw 'NGINX is no longer running after the reload.'
            }
        }
        $note = if ($wasRunning) { 'origin rule added; NGINX reloaded.' } else { 'origin rule added; takes effect when NGINX starts.' }
        if ($edit.StateBefore -eq 'Stale') { $note = $note -replace '^origin rule added', 'origin rule updated in place' }
        return (New-DeltaOriginResult -Provider NGINX -Target $Candidate.Target -HostName $edit.HostName -State Changed -Reason $note -BackupPath $BackupDirectory -ConfigPath $path)
    }
    catch {
        $failure = $_.Exception.Message
        $rollbackErrors = New-Object System.Collections.Generic.List[string]
        if ($written) {
            try { [System.IO.File]::WriteAllBytes($path, $file.Bytes) } catch { $rollbackErrors.Add("delta.conf could not be restored: $($_.Exception.Message)") }
        }
        if ($wasRunning -and ($reloaded -or $written)) {
            try {
                if ((Get-DeltaNginxRuntimeState).State -eq 'Running') { Send-DeltaNginxSignal -Signal 'reload' }
            }
            catch { $rollbackErrors.Add("NGINX could not be reloaded onto the restored file: $($_.Exception.Message)") }
        }
        if ($rollbackErrors.Count -gt 0) {
            return (New-DeltaOriginResult -Provider NGINX -Target $Candidate.Target -HostName $edit.HostName -State RollbackFailed -BackupPath $BackupDirectory -ConfigPath $path `
                -Reason "$failure Rollback incomplete: $($rollbackErrors -join ' ') Restore by hand using $BackupDirectory\RESTORE.txt.")
        }
        return (New-DeltaOriginResult -Provider NGINX -Target $Candidate.Target -HostName $edit.HostName -State Failed -BackupPath $BackupDirectory -ConfigPath $path `
            -Reason "$failure The previous configuration was restored.")
    }
}

function Invoke-DeltaNginxOriginRuleRetirement {
    <#
      NGINX counterpart of Invoke-DeltaIisOriginRuleRetirement: backup,
      remove only the installer's map and Origin headers (with their marker
      comments), nginx -t, reload, then a login POST through NGINX must pass
      the origin check. Any failure restores delta.conf and reloads. A
      stopped NGINX is not retired: the login path cannot be validated.
    #>
    param(
        [Parameter(Mandatory)][PSCustomObject]$Candidate,
        [Parameter(Mandatory)][int]$BackendPort,
        [Parameter(Mandatory)][string]$BackupDirectory
    )
    $path = $Candidate.ConfigPath
    $common = @{ Provider = 'NGINX'; Target = $Candidate.Target; HostName = $Candidate.HostName; ConfigPath = $path; Topology = $Candidate.Topology; OriginWanted = $false }
    if ((Get-DeltaNginxRuntimeState).State -ne 'Running') {
        return (New-DeltaOriginResult @common -State Unsupported -Reason 'not retired: NGINX is not running, so the login path cannot be validated afterwards. Start NGINX and run setup.ps1 again.')
    }
    $file = Read-DeltaTextFilePreservingEncoding -Path $path
    $edit = Remove-DeltaNginxOriginRule -Content $file.Text -BackendPort $BackendPort
    if (-not $edit.Changed) { return (New-DeltaOriginResult @common -State Unsupported -Reason "not retired: $($edit.Reason)") }

    $backupPath = Join-Path -Path $BackupDirectory -ChildPath 'nginx-delta.conf.before-retirement'
    [System.IO.File]::WriteAllBytes($backupPath, $file.Bytes)
    Add-DeltaOriginRestoreNote -BackupDirectory $BackupDirectory -Lines @('# NGINX delta.conf (origin rule retirement)', "Copy-Item -LiteralPath '$backupPath' -Destination '$path' -Force", "& '$($Script:NginxExePath)' -s reload -p '$($Script:NginxHome)' -c conf\nginx.conf")

    $written = $false
    try {
        Write-DeltaTextFilePreservingEncoding -Path $path -Text $edit.Content -HasBom $file.HasBom
        $written = $true
        $after = Get-DeltaNginxOriginAnalysis -Content (Read-DeltaTextFilePreservingEncoding -Path $path).Text -BackendPort $BackendPort
        if ($after.State -ne 'Missing') { throw "after retirement delta.conf reads as '$($after.State)'." }
        $test = Invoke-DeltaNginxConfigurationTest
        if (-not $test.Passed) { throw "nginx -t rejected the retirement: $($test.Output)" }
        Send-DeltaNginxSignal -Signal 'reload'
        Start-Sleep -Seconds 2
        if ((Get-DeltaNginxRuntimeState).State -ne 'Running') { throw 'NGINX is no longer running after the reload.' }
        $check = Invoke-DeltaOriginProbe -Mode Proxy -HostName $Candidate.HostName -BackendPort $BackendPort
        if ($check.Verdict -ne 'Accepted') { throw "after retirement a login POST through NGINX was $($check.Verdict) (status $($check.Status))." }
        return (New-DeltaOriginResult @common -State Retired -BackupPath $BackupDirectory -Reason 'origin rule retired: the runtime handles the proxy itself, and the login path through NGINX passes without the rule; NGINX reloaded.')
    }
    catch {
        $failure = $_.Exception.Message
        if ($written) {
            try {
                [System.IO.File]::WriteAllBytes($path, $file.Bytes)
                if ((Get-DeltaNginxRuntimeState).State -eq 'Running') { Send-DeltaNginxSignal -Signal 'reload' }
            }
            catch { return (New-DeltaOriginResult @common -State RollbackFailed -BackupPath $BackupDirectory -Reason "$failure Restoring delta.conf failed: $($_.Exception.Message). Restore by hand using $BackupDirectory\RESTORE.txt.") }
        }
        Start-Sleep -Seconds 2
        $recheck = Invoke-DeltaOriginProbe -Mode Proxy -HostName $Candidate.HostName -BackendPort $BackendPort
        return (New-DeltaOriginResult @common -State Failed -BackupPath $BackupDirectory -Reason "$failure The origin rule was restored (login path through NGINX now: $($recheck.Verdict)).")
    }
}

function Convert-DeltaOriginResultForProxyAwareRuntime {
    <#
      Re-decides one recognised configuration once the runtime is known to
      handle the proxy itself (direct probe Accepted). The origin rule is
      then not wanted:
        installer rule present          -> Retirable
        absent (IIS still needing only
          an HTTPS-only change)         -> Repairable with OriginWanted false
        absent                          -> NotRequired
        a rule that differs (by hand)   -> Unsupported (never removed)
    #>
    param([Parameter(Mandatory)][PSCustomObject]$Result, [Parameter(Mandatory)][int]$BackendPort)
    $text = (Read-DeltaTextFilePreservingEncoding -Path $Result.ConfigPath).Text
    $aware = 'the runtime handles the proxy itself (a direct login check with the forwarded headers accepted the https origin)'
    $common = @{ Provider = $Result.Provider; Target = $Result.Target; SiteName = $Result.SiteName; HostName = $Result.HostName; ConfigPath = $Result.ConfigPath; Topology = $Result.Topology; HttpsOnlyWanted = [bool]$Result.HttpsOnlyWanted; OriginWanted = $false }
    if ($Result.Provider -eq 'IIS') {
        $origin = (Get-DeltaIisWebConfigOriginAnalysis -Content $text -HostName $Result.HostName -BackendPort $BackendPort).State
        if ($origin -eq 'Current') { return (New-DeltaOriginResult @common -State Retirable -Reason "$aware; the installer-managed origin rule is no longer needed, and on such a runtime it would break logins.") }
        if ($origin -eq 'Stale') { return (New-DeltaOriginResult @common -State Unsupported -Reason "$aware, but an origin rule that differs from the installer's is present; review it by hand (not removed automatically).") }
        $https = (Get-DeltaIisWebConfigHttpsOnlyAnalysis -Content $text -HostName $Result.HostName -BackendPort $BackendPort -Wanted ([bool]$Result.HttpsOnlyWanted)).State
        if ($https -in @('Missing', 'Stale')) { return (New-DeltaOriginResult @common -State Repairable -Reason "HTTPS-only rule $($https.ToLowerInvariant()); no origin rule needed ($aware).") }
        return (New-DeltaOriginResult @common -State NotRequired -Reason "no origin rule needed: $aware.")
    }
    $nginx = (Get-DeltaNginxOriginAnalysis -Content $text -BackendPort $BackendPort).State
    if ($nginx -eq 'Current') { return (New-DeltaOriginResult @common -State Retirable -Reason "$aware; the installer-managed origin map and header are no longer needed, and on such a runtime they would break logins.") }
    if ($nginx -eq 'Stale') { return (New-DeltaOriginResult @common -State Unsupported -Reason "$aware, but a partial or changed origin rule is present; review it by hand (not removed automatically).") }
    return (New-DeltaOriginResult @common -State NotRequired -Reason "no origin rule needed: $aware.")
}

# ---------------------------------------------------------------------------
# Orchestration
# ---------------------------------------------------------------------------

function Get-DeltaReverseProxyOriginState {
    <# Read-only: every recognised or reported reverse proxy configuration for DELTA, with its origin rule state. #>
    param([Parameter(Mandatory)][int]$BackendPort, [AllowNull()][AllowEmptyString()][string]$PublicUrl)
    return @(Get-DeltaIisOriginCandidates -BackendPort $BackendPort -PublicUrl $PublicUrl) + @(Get-DeltaNginxOriginCandidate -BackendPort $BackendPort -PublicUrl $PublicUrl)
}

function Show-DeltaReverseProxyOriginResults {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results)

    foreach ($result in $Results) {
        $label = "$($result.Provider) $($result.Target)$(if ($result.HostName) { " ($($result.HostName))" })"
        switch ($result.State) {
            'Current'        { Write-Host "    [OK]      $label - origin rule present$(if ($result.Reason) { " ($($result.Reason))" })." -ForegroundColor Green }
            'NotRequired'    { Write-Host "    [OK]      $label - $(if ($result.Reason) { $result.Reason } else { 'not required.' })" -ForegroundColor Green }
            'Changed'        { Write-Host "    [FIXED]   $label - $($result.Reason)" -ForegroundColor Green
                               Write-Host "              Backup: $($result.BackupPath)" -ForegroundColor DarkGray }
            'Repairable'     { Write-Host "    [REPAIR]  $label - origin rule $(if ($result.Reason) { "needs repair: $($result.Reason)" } else { 'missing.' })" -ForegroundColor Yellow }
            'Retirable'      { Write-Host "    [RETIRE]  $label - $($result.Reason)" -ForegroundColor Yellow }
            'Retired'        { Write-Host "    [RETIRED] $label - $($result.Reason)" -ForegroundColor Green
                               Write-Host "              Backup: $($result.BackupPath)" -ForegroundColor DarkGray }
            'Unsupported'    { Write-Host "    [MANUAL]  $label - not changed: $($result.Reason)" -ForegroundColor Yellow }
            'Failed'         { Write-Host "    [FAILED]  $label - $($result.Reason)" -ForegroundColor Red }
            'RollbackFailed' { Write-Host "    [FAILED]  $label - $($result.Reason)" -ForegroundColor Red }
        }
    }
}

function Invoke-DeltaReverseProxyOriginRepair {
    <#
      The one entry point setup.ps1 calls: detect every reverse proxy
      configuration that sends traffic to this DELTA installation, repair
      each recognised one in place, and report the rest. Never throws for a
      proxy problem - the DELTA deployment itself is already complete when
      this runs, and a proxy issue must never trigger the deployment's own
      failure recovery. Returns the results.

      -Mode Auto    repairs without asking (an approved install/update run).
      -Mode Prompt  asks once before changing anything (management menu).
      -Mode Check   reports only.

      -Quiet prints nothing when there is nothing to act on (no proxy found,
      or every configuration already current). -Title, when given, is shown
      as a section banner before the first line this function prints.
    #>
    param(
        [Parameter(Mandatory)][string]$AppRoot,
        [ValidateSet('Auto', 'Prompt', 'Check')][string]$Mode = 'Auto',
        [switch]$Quiet,
        [string]$Title
    )

    $announceState = @{ Done = $false }
    $announce = {
        if ($Title -and -not $announceState.Done) {
            Show-Section -Title $Title
            $announceState.Done = $true
        }
    }

    $results = @()
    try {
        $envPath = Join-Path -Path $AppRoot -ChildPath '.env'
        $portInfo = Resolve-DeltaDoctorBackendPortInfo -EnvPath $envPath
        if (-not $portInfo.Valid) {
            if (-not $Quiet) {
                & $announce
                Write-Host "    [MANUAL]  Reverse proxy origin rule not checked: PORT in .env is invalid ('$($portInfo.RawValue)')." -ForegroundColor Yellow
            }
            return @()
        }
        $port = $portInfo.Port

        # PUBLIC_URL only tells "TLS terminated upstream" apart from plain
        # HTTP when the proxy itself has no TLS (Resolve-DeltaProxyTopology).
        $publicUrl = Get-EnvFileValue -Path $envPath -Key 'PUBLIC_URL'
        $results = @(Get-DeltaReverseProxyOriginState -BackendPort $port -PublicUrl $publicUrl)
        if ($results.Count -eq 0) {
            if (-not $Quiet) { & $announce; Write-Detail 'No reverse proxy configuration for DELTA was found - nothing to check.' }
            return @()
        }

        # Lifecycle (docs\02, Compatibility and retirement): before adding or
        # keeping the temporary origin rule, ask the RUNNING runtime whether it
        # still needs it - by behaviour, never by version number. Accepted
        # means a newer DELTA handles the proxy itself: the rule is then not
        # added, and an existing installer rule is retired (validated, with
        # rollback). Rejected (today's runtimes) or Unknown (DELTA not
        # running, no answer) keep the validated behaviour: the rule is needed.
        $runtimeChecks = @{}
        $reviewed = foreach ($result in $results) {
            if ($result.State -notin @('Current', 'Repairable') -or -not $result.HostName -or -not $result.ConfigPath) { $result; continue }
            if (-not $runtimeChecks.ContainsKey($result.HostName)) {
                $runtimeChecks[$result.HostName] = Invoke-DeltaOriginProbe -Mode Direct -HostName $result.HostName -BackendPort $port
            }
            if ($runtimeChecks[$result.HostName].Verdict -eq 'Accepted') {
                Convert-DeltaOriginResultForProxyAwareRuntime -Result $result -BackendPort $port
            }
            else { $result }
        }
        $results = @($reviewed)

        $repairable = @($results | Where-Object { $_.State -in @('Repairable', 'Retirable') })
        if ($repairable.Count -eq 0 -or $Mode -eq 'Check') {
            $allGood = @($results | Where-Object { $_.State -notin @('Current', 'NotRequired') }).Count -eq 0
            if (-not ($Quiet -and $allGood)) {
                & $announce
                Show-DeltaReverseProxyOriginResults -Results $results
            }
            return $results
        }

        & $announce
        if ($Mode -eq 'Prompt') {
            Show-DeltaReverseProxyOriginResults -Results $results
            Write-Host ''
            $retiring = @($results | Where-Object { $_.State -eq 'Retirable' }).Count -gt 0
            $approved = Read-DeltaYesNoConfirmation -Body {
                if ($retiring) {
                    Write-Host 'The running DELTA now handles the reverse proxy itself, so the temporary origin rule must be'
                    Write-Host 'retired (it would break logins on this runtime). Only the installer-managed rule is removed;'
                    Write-Host 'the login path is checked afterwards and the rule is restored if that check fails.'
                }
                else {
                    Write-Host 'HTTPS logins through this reverse proxy are refused until the origin rule is in place.'
                    Write-Host 'Only the origin rule is added or updated; every other rule, header and binding is kept.'
                }
                Write-Host 'The current files are backed up first and the backups are kept.'
                Write-Host ''
                Write-Host 'Apply now?'
            }
            if (-not $approved) {
                Write-Detail 'No changes were made.'
                return $results
            }
        }

        if (-not (Test-IsAdministrator)) {
            Write-Host '    [MANUAL]  The reverse proxy origin rule needs repair, but this session is not elevated. Re-run setup.ps1 as Administrator.' -ForegroundColor Yellow
            return $results
        }

        $backupDirectory = New-DeltaOriginBackupDirectory -AppRoot $AppRoot
        $final = foreach ($result in $results) {
            if ($result.State -notin @('Repairable', 'Retirable')) { $result; continue }
            try {
                if ($result.State -eq 'Retirable' -and $result.Provider -eq 'IIS') {
                    Invoke-DeltaIisOriginRuleRetirement -Candidate $result -BackendPort $port -BackupDirectory $backupDirectory
                }
                elseif ($result.State -eq 'Retirable') {
                    Invoke-DeltaNginxOriginRuleRetirement -Candidate $result -BackendPort $port -BackupDirectory $backupDirectory
                }
                elseif ($result.Provider -eq 'IIS') {
                    Invoke-DeltaIisOriginRuleRepair -Candidate $result -BackendPort $port -BackupDirectory $backupDirectory
                }
                else {
                    Invoke-DeltaNginxOriginRuleRepair -Candidate $result -BackendPort $port -BackupDirectory $backupDirectory
                }
            }
            catch {
                New-DeltaOriginResult -Provider $result.Provider -Target $result.Target -HostName $result.HostName -State Failed -BackupPath $backupDirectory -ConfigPath $result.ConfigPath `
                    -Reason "unexpected error before any change was made: $($_.Exception.Message)"
            }
        }
        $results = @($final)

        if (@(Get-ChildItem -LiteralPath $backupDirectory -Force -ErrorAction SilentlyContinue).Count -eq 0) {
            Remove-Item -LiteralPath $backupDirectory -Force -ErrorAction SilentlyContinue
        }

        Show-DeltaReverseProxyOriginResults -Results $results
        return $results
    }
    catch {
        & $announce
        Write-Host "    [FAILED]  Reverse proxy origin rule check stopped: $($_.Exception.Message)" -ForegroundColor Red
        return $results
    }
}
