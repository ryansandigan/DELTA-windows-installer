#Requires -Version 5.1
<#
.SYNOPSIS
    Validates the installer v1.0.14 Node.js version policy: baseline (not
    exact-match) pinning, never-downgrade, upgrade offers, SHA-256
    verification of the MSI, and identical semantics across setup.ps1's
    three Node.js gates.

.DESCRIPTION
    Non-destructive: no installer is run, no Node.js is touched, nothing
    outside a per-run %TEMP% sandbox is written. Covers:

      A. ConvertTo-DeltaNodeVersion / Compare-DeltaNodeVersion parsing and
         ordering (numeric, not string; pre-release below release).
      B. Get-DeltaNodeRuntimeAssessment decision table - missing,
         unreadable, older/equal/newer 24.x, older/newer major,
         pre-release, malformed baseline.
      C. Resolve-DeltaNodeRuntimeOutcome - declined upgrade, failed
         upgrade with a usable runtime, MSI "success" that did not take
         effect, checksum mismatch with and without a usable runtime,
         unusable runtime, fresh install.
      D. Invoke-DeltaComponentInstallWithRetry -ReturnFailure.
      E. Get-NodeInstaller SHA-256 verification (cache, neighbouring copy,
         download, bounded re-fetch, download failure) - the real
         functions from setup.ps1 against stubbed downloads.
      F. End-to-end gate scenarios: Resolve-NodeJsRuntimePlan +
         Install-NodeJs from setup.ps1 with detection, prompt and msiexec
         stubbed (keep newer, keep newer major, decline, accept + success,
         failed upgrade keeps the old runtime, unusable + checksum
         mismatch blocks before DELTA would be suspended).
      G. Static wiring: no exact-match comparison left, all three gates on
         the shared state function, plan ordered before the suspension,
         configuration consistent (DELTA_VERSION, NODE_* values, and
         NODE_SHA256 against the cached MSI when one is present).

    Exits 0 if every case passes, 1 otherwise - same contract as the other
    tools\test-delta-*.ps1 suites.

.EXAMPLE
    .\tools\test-delta-node-version-policy.ps1
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Script:ProjectRoot = if ($PSScriptRoot) { Split-Path -Path $PSScriptRoot -Parent } else { (Get-Location).Path }
. (Join-Path -Path $Script:ProjectRoot -ChildPath 'lib\DeltaInstaller.Common.ps1')

$Script:Passes   = 0
$Script:Failures = 0

function Assert-True {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][bool]$Condition,
        [string]$Detail
    )
    if ($Condition) {
        Microsoft.PowerShell.Utility\Write-Host "[PASS] $Name" -ForegroundColor Green
        $Script:Passes++
    }
    else {
        Microsoft.PowerShell.Utility\Write-Host "[FAIL] $Name" -ForegroundColor Red
        if ($Detail) { Microsoft.PowerShell.Utility\Write-Host "       $Detail" -ForegroundColor Red }
        $Script:Failures++
    }
}

function Assert-Equal {
    param(
        [Parameter(Mandatory)][string]$Name,
        [AllowNull()]$Expected,
        [AllowNull()]$Actual
    )
    Assert-True -Name $Name -Condition ("$Expected" -eq "$Actual") -Detail "Expected '$Expected' but got '$Actual'."
}

function Import-FunctionFromScript {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$FunctionName
    )
    $errors = $null
    $tokens = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors) {
        throw "$Path failed to parse: $(($errors | ForEach-Object { $_.Message }) -join '; ')"
    }
    $definition = $ast.FindAll(
        { param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $FunctionName },
        $true
    ) | Select-Object -First 1
    if (-not $definition) {
        throw "$FunctionName was not found in $Path."
    }
    return $definition.Extent.Text
}

$Baseline = '24.22.3'

# ---------------------------------------------------------------------------
# A. Parsing and ordering
# ---------------------------------------------------------------------------

$parseCases = @(
    @{ In = 'v24.22.3';                Version = '24.22.3'; Major = 24; Pre = $false }
    @{ In = '24.22.3';                 Version = '24.22.3'; Major = 24; Pre = $false }
    @{ In = "  v24.19.0`r`n";          Version = '24.19.0'; Major = 24; Pre = $false }
    @{ In = 'v25.0.0-nightly20261101'; Version = '25.0.0';  Major = 25; Pre = $true }
    @{ In = 'v24.22.3+build.7';        Version = '24.22.3'; Major = 24; Pre = $false }
)
foreach ($c in $parseCases) {
    $p = ConvertTo-DeltaNodeVersion -VersionText $c.In
    Assert-True -Name "A. '$($c.In.Trim())' parses" -Condition ($null -ne $p)
    if ($p) {
        Assert-Equal -Name "A. '$($c.In.Trim())' -> version" -Expected $c.Version -Actual $p.Version
        Assert-Equal -Name "A. '$($c.In.Trim())' -> major" -Expected $c.Major -Actual $p.Major
        Assert-Equal -Name "A. '$($c.In.Trim())' -> pre-release flag" -Expected $c.Pre -Actual $p.IsPrerelease
    }
}
foreach ($bad in @($null, '', '   ', 'v24', '24.x', '24.22', 'node', 'v24.22.3.1', 'error: something')) {
    Assert-True -Name "A. '$bad' is rejected" -Condition ($null -eq (ConvertTo-DeltaNodeVersion -VersionText $bad))
}
$v = { param($t) ConvertTo-DeltaNodeVersion -VersionText $t }
Assert-Equal -Name 'A. 24.22.10 > 24.22.3 (numeric, not string, comparison)' -Expected 1 -Actual (Compare-DeltaNodeVersion -Left (& $v '24.22.10') -Right (& $v '24.22.3'))
Assert-Equal -Name 'A. 24.9.0 < 24.22.3' -Expected -1 -Actual (Compare-DeltaNodeVersion -Left (& $v '24.9.0') -Right (& $v '24.22.3'))
Assert-Equal -Name 'A. 24.22.3-rc.1 < 24.22.3' -Expected -1 -Actual (Compare-DeltaNodeVersion -Left (& $v '24.22.3-rc.1') -Right (& $v '24.22.3'))
Assert-Equal -Name 'A. v24.22.3 == 24.22.3' -Expected 0 -Actual (Compare-DeltaNodeVersion -Left (& $v 'v24.22.3') -Right (& $v '24.22.3'))

# ---------------------------------------------------------------------------
# B. Assessment decision table
# ---------------------------------------------------------------------------

$assessCases = @(
    @{ Name = 'missing (no node.exe)';            Found = $false; Ver = $null;          Class = 'Missing';    Action = 'Install';      Usable = $false; Meets = $false; Warn = $false }
    @{ Name = 'unreadable (node -v no output)';   Found = $true;  Ver = $null;          Class = 'Unusable';   Action = 'Install';      Usable = $false; Meets = $false; Warn = $true }
    @{ Name = 'unreadable (garbage output)';      Found = $true;  Ver = 'Access denied'; Class = 'Unusable';  Action = 'Install';      Usable = $false; Meets = $false; Warn = $true }
    @{ Name = 'older 24.x (24.19.0, older patch)'; Found = $true; Ver = '24.19.0';      Class = 'Outdated';   Action = 'OfferUpgrade'; Usable = $true;  Meets = $false; Warn = $true }
    @{ Name = 'older 24.x (24.22.2)';             Found = $true;  Ver = '24.22.2';      Class = 'Outdated';   Action = 'OfferUpgrade'; Usable = $true;  Meets = $false; Warn = $true }
    @{ Name = 'pre-release of the baseline';      Found = $true;  Ver = '24.22.3-rc.1'; Class = 'Outdated';   Action = 'OfferUpgrade'; Usable = $true;  Meets = $false; Warn = $true }
    @{ Name = 'equal (24.22.3)';                  Found = $true;  Ver = '24.22.3';      Class = 'Current';    Action = 'Keep';         Usable = $true;  Meets = $true;  Warn = $false }
    @{ Name = 'newer 24.x (24.23.0)';             Found = $true;  Ver = '24.23.0';      Class = 'Newer';      Action = 'Keep';         Usable = $true;  Meets = $true;  Warn = $false }
    @{ Name = 'newer 24.x (24.22.10)';            Found = $true;  Ver = '24.22.10';     Class = 'Newer';      Action = 'Keep';         Usable = $true;  Meets = $true;  Warn = $false }
    @{ Name = 'older major (22.11.0)';            Found = $true;  Ver = '22.11.0';      Class = 'OlderMajor'; Action = 'OfferUpgrade'; Usable = $true;  Meets = $false; Warn = $true }
    @{ Name = 'newer major (25.1.0)';             Found = $true;  Ver = '25.1.0';       Class = 'NewerMajor'; Action = 'Keep';         Usable = $true;  Meets = $true;  Warn = $true }
    @{ Name = 'newer major (26.0.0)';             Found = $true;  Ver = '26.0.0';       Class = 'NewerMajor'; Action = 'Keep';         Usable = $true;  Meets = $true;  Warn = $true }
)
foreach ($c in $assessCases) {
    $a = Get-DeltaNodeRuntimeAssessment -BaselineVersion $Baseline -NodeFound $c.Found -DetectedVersion $c.Ver
    Assert-Equal -Name "B. $($c.Name) -> $($c.Class)" -Expected $c.Class -Actual $a.Classification
    Assert-Equal -Name "B. $($c.Name) -> action $($c.Action)" -Expected $c.Action -Actual $a.Action
    Assert-Equal -Name "B. $($c.Name) -> usable $($c.Usable)" -Expected $c.Usable -Actual $a.Usable
    Assert-Equal -Name "B. $($c.Name) -> meets baseline $($c.Meets)" -Expected $c.Meets -Actual $a.MeetsBaseline
    Assert-Equal -Name "B. $($c.Name) -> warns $($c.Warn)" -Expected $c.Warn -Actual (@($a.Warnings).Count -gt 0)
}
$nm = Get-DeltaNodeRuntimeAssessment -BaselineVersion $Baseline -NodeFound $true -DetectedVersion '26.0.0'
Assert-True -Name 'B. newer-major warning says "not validated" and "never downgrades"' `
    -Condition ((@($nm.Warnings) -join ' ') -match 'not been validated' -and (@($nm.Warnings) -join ' ') -match 'never downgrades')
foreach ($c in $assessCases) {
    $a = Get-DeltaNodeRuntimeAssessment -BaselineVersion $Baseline -NodeFound $c.Found -DetectedVersion $c.Ver
    Assert-True -Name "B. $($c.Name): no 'no vulnerabilities' style claim" `
        -Condition (-not ((@($a.Warnings) -join ' ') -match '(?i)no (known )?vulnerabilit|is secure|fully patched'))
}
foreach ($badBaseline in @('24', 'latest', '24.22.3-rc.1', '')) {
    $threw = $false
    try { Get-DeltaNodeRuntimeAssessment -BaselineVersion $badBaseline -NodeFound $false -DetectedVersion $null | Out-Null } catch { $threw = $true }
    Assert-True -Name "B. malformed baseline '$badBaseline' is a configuration error" -Condition $threw
}

# ---------------------------------------------------------------------------
# C. Final outcome
# ---------------------------------------------------------------------------

$A = { param($found, $ver) Get-DeltaNodeRuntimeAssessment -BaselineVersion $Baseline -NodeFound $found -DetectedVersion $ver }
$missing  = & $A $false $null
$unusable = & $A $true $null
$old      = & $A $true '24.19.0'
$current  = & $A $true '24.22.3'
$newer    = & $A $true '24.23.0'
$major26  = & $A $true '26.0.0'

$outcomeCases = @(
    @{ Name = 'equal kept';                                   B = $current;  Af = $current;  R = 'NotAttempted';     Continue = $true;  Status = 'Kept' }
    @{ Name = 'newer 24.x kept';                              B = $newer;    Af = $newer;    R = 'NotAttempted';     Continue = $true;  Status = 'Kept' }
    @{ Name = 'newer major kept (warns, continues)';          B = $major26;  Af = $major26;  R = 'NotAttempted';     Continue = $true;  Status = 'Kept' }
    @{ Name = 'declined upgrade continues';                   B = $old;      Af = $old;      R = 'Declined';         Continue = $true;  Status = 'KeptAfterDecline' }
    @{ Name = 'failed upgrade, old runtime usable';           B = $old;      Af = $old;      R = 'Failed';           Continue = $true;  Status = 'KeptAfterFailedUpgrade' }
    @{ Name = 'MSI success but old runtime still resolves';   B = $old;      Af = $old;      R = 'Succeeded';        Continue = $true;  Status = 'KeptAfterFailedUpgrade' }
    @{ Name = 'checksum mismatch, old runtime usable';        B = $old;      Af = $old;      R = 'ChecksumMismatch'; Continue = $true;  Status = 'KeptAfterFailedUpgrade' }
    @{ Name = 'download failed, old runtime usable';          B = $old;      Af = $old;      R = 'DownloadFailed';   Continue = $true;  Status = 'KeptAfterFailedUpgrade' }
    @{ Name = 'successful upgrade';                           B = $old;      Af = $current;  R = 'Succeeded';        Continue = $true;  Status = 'Upgraded' }
    @{ Name = 'installer exit failure but runtime validated'; B = $old;      Af = $current;  R = 'Failed';           Continue = $true;  Status = 'Upgraded' }
    @{ Name = 'fresh install';                                B = $missing;  Af = $current;  R = 'Succeeded';        Continue = $true;  Status = 'Installed' }
    @{ Name = 'unusable repaired by install';                 B = $unusable; Af = $current;  R = 'Succeeded';        Continue = $true;  Status = 'Installed' }
    @{ Name = 'checksum mismatch, nothing usable';            B = $missing;  Af = $missing;  R = 'ChecksumMismatch'; Continue = $false; Status = 'Blocked' }
    @{ Name = 'download failed, nothing usable';              B = $missing;  Af = $missing;  R = 'DownloadFailed';   Continue = $false; Status = 'Blocked' }
    @{ Name = 'install failed, runtime unusable';             B = $unusable; Af = $unusable; R = 'Failed';           Continue = $false; Status = 'Blocked' }
    @{ Name = 'MSI success but nothing usable afterwards';    B = $missing;  Af = $missing;  R = 'Succeeded';        Continue = $false; Status = 'Blocked' }
    @{ Name = 'upgrade wrecked the runtime';                  B = $old;      Af = $unusable; R = 'Failed';           Continue = $false; Status = 'Blocked' }
)
foreach ($c in $outcomeCases) {
    $o = Resolve-DeltaNodeRuntimeOutcome -Before $c.B -After $c.Af -InstallResult $c.R
    Assert-Equal -Name "C. $($c.Name) -> $($c.Status)" -Expected $c.Status -Actual $o.Status
    Assert-Equal -Name "C. $($c.Name) -> continue $($c.Continue)" -Expected $c.Continue -Actual $o.Continue
    if ($c.Status -eq 'KeptAfterFailedUpgrade') {
        Assert-True -Name "C. $($c.Name): never claims an upgrade" -Condition ($o.Message -notmatch '(?i)\bupgraded\b')
        Assert-True -Name "C. $($c.Name): warns that the upgrade did not take effect" -Condition ((@($o.Warnings) -join ' ') -match 'did NOT take effect')
    }
}
$o = Resolve-DeltaNodeRuntimeOutcome -Before $major26 -After $major26 -InstallResult 'NotAttempted'
Assert-True -Name 'C. newer-major outcome carries the not-validated warning' -Condition ((@($o.Warnings) -join ' ') -match 'not been validated')
$o = Resolve-DeltaNodeRuntimeOutcome -Before $missing -After $missing -InstallResult 'ChecksumMismatch'
Assert-True -Name 'C. blocked message names the checksum failure' -Condition ($o.Message -match 'SHA-256')

# ---------------------------------------------------------------------------
# D. Invoke-DeltaComponentInstallWithRetry -ReturnFailure
# ---------------------------------------------------------------------------

$r = @(Invoke-DeltaComponentInstallWithRetry -ComponentName 'T' -ReturnFailure -RetryDelaySeconds 0 -InstallAction { param($a) 1603 } -TestComponentUsable { $false } 6>$null)
Assert-True -Name 'D. -ReturnFailure: exhausted attempts return $false instead of stopping' -Condition ($r.Count -eq 1 -and $r[0] -eq $false)
$r = @(Invoke-DeltaComponentInstallWithRetry -ComponentName 'T' -ReturnFailure -RetryDelaySeconds 0 -InstallAction { param($a) 0 } -TestComponentUsable { $false } 6>$null)
Assert-True -Name 'D. -ReturnFailure: success returns $true' -Condition ($r.Count -eq 1 -and $r[0] -eq $true)
$r = @(Invoke-DeltaComponentInstallWithRetry -ComponentName 'T' -ReturnFailure -RetryDelaySeconds 0 -InstallAction { param($a) 1603 } -TestComponentUsable { $true } 6>$null)
Assert-True -Name 'D. -ReturnFailure: validated-despite-exit-code returns $true' -Condition ($r.Count -eq 1 -and $r[0] -eq $true)
$threw = $false
try { Invoke-DeltaComponentInstallWithRetry -ComponentName 'T' -RetryDelaySeconds 0 -InstallAction { param($a) 1603 } -TestComponentUsable { $false } 6>$null | Out-Null } catch { $threw = $true }
Assert-True -Name 'D. without -ReturnFailure the failure is still fatal (PostgreSQL/PostGIS unchanged)' -Condition $threw
$r = @(Invoke-DeltaComponentInstallWithRetry -ComponentName 'T' -RetryDelaySeconds 0 -InstallAction { param($a) 0 } -TestComponentUsable { $false } 6>$null)
Assert-Equal -Name 'D. without -ReturnFailure success still returns nothing' -Expected 0 -Actual $r.Count

# ---------------------------------------------------------------------------
# Sandbox + setup.ps1 functions for E and F
# ---------------------------------------------------------------------------

$Script:SetupScriptPath = Join-Path -Path $Script:ProjectRoot -ChildPath 'setup.ps1'
foreach ($fn in @('Get-NodeInstaller', 'Test-DeltaNodeInstallerChecksum', 'Get-DeltaNodeRuntimeState', 'Read-DeltaNodeUpgradeConfirmation',
                  'Show-DeltaNodeWarnings', 'Resolve-NodeJsRuntimePlan', 'Stop-DeltaNodeSetup', 'Install-NodeJs', 'Show-ComponentStatus', 'Show-Success')) {
    . ([scriptblock]::Create((Import-FunctionFromScript -Path $Script:SetupScriptPath -FunctionName $fn)))
}

# Console capture: what the operator is told is part of the behaviour.
$Script:Console = New-Object System.Collections.Generic.List[string]
function Write-Host { param([Parameter(Position = 0)]$Object, $ForegroundColor, [switch]$NoNewline) $Script:Console.Add("$Object") }
function Test-ConsoleMentions { param([string]$Text) return [bool](@($Script:Console | Where-Object { $_ -like "*$Text*" }).Count -gt 0) }
function Start-Sleep { param($Seconds) }
function Update-SessionEnvironmentPath { }

$Script:SandboxRoot = Join-Path -Path (Get-Item -LiteralPath $env:TEMP).FullName -ChildPath "delta node policy tests $([guid]::NewGuid().ToString('N'))"
New-Item -Path $Script:SandboxRoot -ItemType Directory -Force | Out-Null

$goodPayload = 'official-node-msi-payload'
$goodHashFile = Join-Path $Script:SandboxRoot 'hash.bin'
Set-Content -LiteralPath $goodHashFile -Value $goodPayload -Encoding Ascii -NoNewline
$goodSha = (Get-FileHash -LiteralPath $goodHashFile -Algorithm SHA256).Hash

$Script:InstallerConfig     = @{ NODE_INSTALLER = 'node-v24.22.3-x64.msi' }
$Script:RequiredNodeVersion = $Baseline
$Script:NodeDownloadUrl     = 'https://example.invalid/node-v24.22.3-x64.msi'
$Script:NodeInstallerSha256 = $goodSha
$Script:NodeInstallerFailure = $null
$Script:WorkingDirectory    = Join-Path $Script:SandboxRoot 'work'
$Script:InstallersDirectory = Join-Path $Script:SandboxRoot 'installers'

$Script:DownloadCalls   = 0
$Script:DownloadPayload = $goodPayload
$Script:DownloadThrows  = $false
function Invoke-WebRequest {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Uri, $OutFile, [switch]$UseBasicParsing, $TimeoutSec)
    $Script:DownloadCalls++
    if ($Script:DownloadThrows) { throw 'stub: connection refused' }
    Set-Content -LiteralPath $OutFile -Value $Script:DownloadPayload -Encoding Ascii -NoNewline
}

function New-Cache {
    $root = Join-Path $Script:SandboxRoot ([guid]::NewGuid().ToString('N'))
    $dest = Join-Path $root 'DELTA windows installer 1.0.14\installers'
    New-Item -Path $dest -ItemType Directory -Force | Out-Null
    $Script:DownloadCalls = 0
    $Script:DownloadPayload = $goodPayload
    $Script:DownloadThrows = $false
    $Script:Console.Clear()
    return [pscustomobject]@{ Root = $root; Dest = $dest; File = (Join-Path $dest 'node-v24.22.3-x64.msi') }
}

try {
    # -----------------------------------------------------------------------
    # E. Get-NodeInstaller SHA-256
    # -----------------------------------------------------------------------

    $c = New-Cache
    Set-Content -LiteralPath $c.File -Value $goodPayload -Encoding Ascii -NoNewline
    $r = Get-NodeInstaller -DestinationDirectory $c.Dest
    Assert-Equal -Name 'E1. verified cached MSI is returned' -Expected $c.File -Actual $r
    Assert-Equal -Name 'E1. verified cached MSI needs no download' -Expected 0 -Actual $Script:DownloadCalls
    Assert-True  -Name 'E1. verification is reported' -Condition (Test-ConsoleMentions 'SHA-256 verified')

    $c = New-Cache
    Set-Content -LiteralPath $c.File -Value 'truncated' -Encoding Ascii -NoNewline
    $r = Get-NodeInstaller -DestinationDirectory $c.Dest
    Assert-Equal -Name 'E2. corrupt cached MSI is replaced by one fresh download' -Expected 1 -Actual $Script:DownloadCalls
    Assert-Equal -Name 'E2. the re-downloaded, verified MSI is returned' -Expected $c.File -Actual $r

    $c = New-Cache
    $Script:DownloadPayload = 'tampered'
    $r = Get-NodeInstaller -DestinationDirectory $c.Dest
    Assert-True  -Name 'E3. persistent mismatch returns no MSI' -Condition ($null -eq $r)
    Assert-Equal -Name 'E3. failure reason is ChecksumMismatch' -Expected 'ChecksumMismatch' -Actual $Script:NodeInstallerFailure
    Assert-Equal -Name 'E3. re-fetch is bounded (2 downloads)' -Expected 2 -Actual $Script:DownloadCalls
    Assert-True  -Name 'E3. mismatching file is not left in the cache' -Condition (-not (Test-Path -LiteralPath $c.File))
    Assert-True  -Name 'E3. expected and actual digests are shown' -Condition ((Test-ConsoleMentions "Expected: $goodSha") -and (Test-ConsoleMentions 'Actual:'))

    $c = New-Cache
    $Script:DownloadThrows = $true
    $r = $null; $threw = $false
    try { $r = Get-NodeInstaller -DestinationDirectory $c.Dest } catch { $threw = $true }
    Assert-True  -Name 'E4. download failure does not stop setup by itself' -Condition (-not $threw -and $null -eq $r)
    Assert-Equal -Name 'E4. failure reason is DownloadFailed' -Expected 'DownloadFailed' -Actual $Script:NodeInstallerFailure

    $c = New-Cache
    $sib = Join-Path $c.Root 'DELTA windows installer 1.0.13\installers\node-v24.22.3-x64.msi'
    New-Item -Path (Split-Path $sib) -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath $sib -Value 'tampered-sibling' -Encoding Ascii -NoNewline
    $r = Get-NodeInstaller -DestinationDirectory $c.Dest
    Assert-Equal -Name 'E5. mismatching neighbouring copy is rejected and the download runs' -Expected 1 -Actual $Script:DownloadCalls
    Assert-Equal -Name 'E5. verified download is returned' -Expected $goodPayload -Actual (Get-Content -LiteralPath $r -Raw)

    $c = New-Cache
    $sib = Join-Path $c.Root 'DELTA windows installer 1.0.13\installers\node-v24.22.3-x64.msi'
    New-Item -Path (Split-Path $sib) -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath $sib -Value $goodPayload -Encoding Ascii -NoNewline
    $r = Get-NodeInstaller -DestinationDirectory $c.Dest
    Assert-Equal -Name 'E6. verified neighbouring copy is reused without a download' -Expected 0 -Actual $Script:DownloadCalls

    # -----------------------------------------------------------------------
    # F. End-to-end gate scenarios (stubbed detection / prompt / msiexec)
    # -----------------------------------------------------------------------

    $Script:FakeNodeVersion = $null    # what node -v reports; $null + FakeNodeFound = unreadable
    $Script:FakeNodeFound   = $false
    $Script:MsiExitCodes    = @()
    $Script:MsiRuns         = 0
    $Script:MsiInstalls     = $null    # version the MSI leaves behind on success
    $Script:Answers         = New-Object System.Collections.Generic.Queue[string]
    $Script:Prompts         = 0
    $Script:StubInstallerPath = $null

    function Find-NodeExecutable { if ($Script:FakeNodeFound) { 'C:\Program Files\nodejs\node.exe' } else { $null } }
    function Get-InstalledNodeVersion { param($NodeExecutablePath) $Script:FakeNodeVersion }
    function Read-Host { param($Prompt) $Script:Prompts++; if ($Script:Answers.Count) { $Script:Answers.Dequeue() } else { '' } }
    function Get-NodeInstaller { param($DestinationDirectory) $Script:NodeInstallerFailure = $Script:StubInstallerFailure; return $Script:StubInstallerPath }
    function Install-NodeMsi {
        param($InstallerPath, $Attempt)
        $Script:MsiRuns++
        $code = $Script:MsiExitCodes[[Math]::Min($Script:MsiRuns, $Script:MsiExitCodes.Count) - 1]
        if ($code -in 0, 3010 -and $Script:MsiInstalls) { $Script:FakeNodeFound = $true; $Script:FakeNodeVersion = $Script:MsiInstalls }
        return $code
    }
    function npm { '11.6.2' }

    function Invoke-NodePhase {
        param(
            [bool]$Found, [AllowNull()][string]$Version, [string[]]$Answers = @(),
            [string]$InstallerPath = 'C:\cache\node-v24.22.3-x64.msi', [AllowNull()][string]$InstallerFailure = $null,
            [int[]]$MsiExitCodes = @(0), [AllowNull()][string]$MsiInstalls = $Baseline
        )
        $Script:FakeNodeFound = $Found; $Script:FakeNodeVersion = $Version
        $Script:Answers.Clear(); foreach ($a in $Answers) { $Script:Answers.Enqueue($a) }
        $Script:Prompts = 0; $Script:MsiRuns = 0; $Script:MsiExitCodes = $MsiExitCodes; $Script:MsiInstalls = $MsiInstalls
        $Script:StubInstallerPath = $InstallerPath; $Script:StubInstallerFailure = $InstallerFailure
        $Script:NodeRuntimePlan = $null
        $Script:Console.Clear()
        $res = [ordered]@{ Stopped = $false; StoppedIn = $null; Message = $null }
        try { Resolve-NodeJsRuntimePlan } catch { $res.Stopped = $true; $res.StoppedIn = 'Plan'; $res.Message = "$($_.Exception.Message)"; return [pscustomobject]$res }
        try { Install-NodeJs } catch { $res.Stopped = $true; $res.StoppedIn = 'Install'; $res.Message = "$($_.Exception.Message)" }
        return [pscustomobject]$res
    }

    # F1. Newer 24.x present: kept, no prompt, MSI never runs (the 1603 bug).
    $r = Invoke-NodePhase -Found $true -Version '24.23.0'
    Assert-True  -Name 'F1. newer 24.x: setup continues' -Condition (-not $r.Stopped) -Detail $r.Message
    Assert-Equal -Name 'F1. newer 24.x: MSI never runs (no downgrade, no 1603)' -Expected 0 -Actual $Script:MsiRuns
    Assert-Equal -Name 'F1. newer 24.x: no prompt' -Expected 0 -Actual $Script:Prompts

    # F2. Newer major present: kept with a warning, continues.
    $r = Invoke-NodePhase -Found $true -Version '26.0.0'
    Assert-True  -Name 'F2. Node 26: setup continues (no Stop-Setup for version alone)' -Condition (-not $r.Stopped) -Detail $r.Message
    Assert-Equal -Name 'F2. Node 26: MSI never runs' -Expected 0 -Actual $Script:MsiRuns
    Assert-True  -Name 'F2. Node 26: not-validated warning shown' -Condition (Test-ConsoleMentions 'not been validated')

    # F3. Equal: kept silently.
    $r = Invoke-NodePhase -Found $true -Version $Baseline
    Assert-True  -Name 'F3. equal: continues, no MSI, no prompt' -Condition (-not $r.Stopped -and $Script:MsiRuns -eq 0 -and $Script:Prompts -eq 0)

    # F4. Older 24.x: 24.19.0, operator declines.
    $r = Invoke-NodePhase -Found $true -Version '24.19.0' -Answers @('n')
    Assert-True  -Name 'F4. 24.19.0 declined: setup continues' -Condition (-not $r.Stopped) -Detail $r.Message
    Assert-Equal -Name 'F4. 24.19.0 declined: MSI never runs' -Expected 0 -Actual $Script:MsiRuns
    Assert-True  -Name 'F4. 24.19.0 declined: decline warning shown' -Condition (Test-ConsoleMentions 'was declined')

    # F5. Bare Enter is not an answer (no default); then N.
    $r = Invoke-NodePhase -Found $true -Version '24.19.0' -Answers @('', 'maybe', 'N')
    Assert-Equal -Name 'F5. bare Enter / junk re-asks (no default)' -Expected 3 -Actual $Script:Prompts
    Assert-Equal -Name 'F5. ...and nothing is installed' -Expected 0 -Actual $Script:MsiRuns

    # F6. No answer at all (closed stdin) -> bounded, treated as declined.
    $r = Invoke-NodePhase -Found $true -Version '24.19.0' -Answers @()
    Assert-Equal -Name 'F6. unanswerable prompt is bounded at 5 tries' -Expected 5 -Actual $Script:Prompts
    Assert-True  -Name 'F6. ...treated as declined, setup continues' -Condition (-not $r.Stopped -and $Script:MsiRuns -eq 0)

    # F7. Older 24.x accepted: upgrade succeeds.
    $r = Invoke-NodePhase -Found $true -Version '24.19.0' -Answers @('y')
    Assert-True  -Name 'F7. 24.19.0 accepted: continues' -Condition (-not $r.Stopped) -Detail $r.Message
    Assert-Equal -Name 'F7. 24.19.0 accepted: MSI runs once' -Expected 1 -Actual $Script:MsiRuns
    Assert-True  -Name 'F7. 24.19.0 accepted: reports the upgrade' -Condition (Test-ConsoleMentions 'upgraded from v24.19.0 to v24.22.3')

    # F8. Accepted but both MSI attempts fail; the old runtime still works.
    $r = Invoke-NodePhase -Found $true -Version '24.19.0' -Answers @('y') -MsiExitCodes @(1603, 1603) -MsiInstalls $null
    Assert-True  -Name 'F8. failed upgrade with usable runtime: setup continues' -Condition (-not $r.Stopped) -Detail $r.Message
    Assert-Equal -Name 'F8. failed upgrade: bounded at 2 MSI attempts' -Expected 2 -Actual $Script:MsiRuns
    Assert-True  -Name 'F8. failed upgrade: says it did NOT take effect' -Condition (Test-ConsoleMentions 'did NOT take effect')
    Assert-True  -Name 'F8. failed upgrade: never claims success' -Condition (-not (Test-ConsoleMentions 'upgraded from'))

    # F9. MSI exit 0 but the old node.exe still resolves first (gate 2 must
    #     not accept the old runtime as "installed").
    $r = Invoke-NodePhase -Found $true -Version '24.19.0' -Answers @('y') -MsiExitCodes @(0) -MsiInstalls $null
    Assert-True  -Name 'F9. MSI 0 but old runtime resolves: continues with warning' -Condition (-not $r.Stopped -and (Test-ConsoleMentions 'did NOT take effect'))
    Assert-True  -Name 'F9. ...and does not claim an upgrade' -Condition (-not (Test-ConsoleMentions 'upgraded from'))

    # F10. Accepted, checksum mismatch: MSI not run, old runtime kept.
    $r = Invoke-NodePhase -Found $true -Version '24.19.0' -Answers @('y') -InstallerPath $null -InstallerFailure 'ChecksumMismatch'
    Assert-True  -Name 'F10. checksum mismatch with usable runtime: continues' -Condition (-not $r.Stopped) -Detail $r.Message
    Assert-Equal -Name 'F10. checksum mismatch: MSI never runs' -Expected 0 -Actual $Script:MsiRuns
    Assert-True  -Name 'F10. checksum mismatch: warning names SHA-256' -Condition (Test-ConsoleMentions 'SHA-256')

    # F11. Fresh machine: installs, no prompt.
    $r = Invoke-NodePhase -Found $false -Version $null
    Assert-True  -Name 'F11. missing: installs without an extra prompt' -Condition (-not $r.Stopped -and $Script:MsiRuns -eq 1 -and $Script:Prompts -eq 0) -Detail $r.Message
    Assert-True  -Name 'F11. missing: reports the install' -Condition (Test-ConsoleMentions 'v24.22.3 installed')

    # F12. Missing + checksum mismatch: blocks in the PLAN step, i.e. before
    #      DELTA would be suspended.
    $r = Invoke-NodePhase -Found $false -Version $null -InstallerPath $null -InstallerFailure 'ChecksumMismatch'
    Assert-True  -Name 'F12. missing + mismatch: blocks' -Condition $r.Stopped
    Assert-Equal -Name 'F12. ...in the plan step (before DELTA is stopped)' -Expected 'Plan' -Actual $r.StoppedIn
    Assert-True  -Name 'F12. ...with actionable diagnostics' -Condition ($r.Message -match 'Next steps' -and $r.Message -match 'SHA-256')

    # F13. Unusable runtime, install fails: blocks with diagnostics.
    $r = Invoke-NodePhase -Found $true -Version $null -MsiExitCodes @(1603, 1603) -MsiInstalls $null
    Assert-True  -Name 'F13. unusable + failed install: blocks' -Condition ($r.Stopped -and $r.StoppedIn -eq 'Install')
    Assert-True  -Name 'F13. ...naming the MSI logs' -Condition ($r.Message -match 'node-install\.log')

    # -----------------------------------------------------------------------
    # G. Static wiring and configuration
    # -----------------------------------------------------------------------

    $setupText = Get-Content -LiteralPath $Script:SetupScriptPath -Raw
    Assert-True -Name 'G. no exact-match Node.js version comparison remains in setup.ps1' `
        -Condition ($setupText -notmatch '-(eq|ne)\s+\$Script:RequiredNodeVersion')
    $planText    = Import-FunctionFromScript -Path $Script:SetupScriptPath -FunctionName 'Resolve-NodeJsRuntimePlan'
    $installText = Import-FunctionFromScript -Path $Script:SetupScriptPath -FunctionName 'Install-NodeJs'
    Assert-True -Name 'G. gate 1 (plan) uses Get-DeltaNodeRuntimeState' -Condition ($planText -match 'Get-DeltaNodeRuntimeState')
    Assert-True -Name 'G. gate 2 (retry usability) uses Get-DeltaNodeRuntimeState' -Condition ($installText -match 'TestComponentUsable\s*\{[^}]*Get-DeltaNodeRuntimeState')
    Assert-True -Name 'G. gate 3 (post-install) uses Get-DeltaNodeRuntimeState + Resolve-DeltaNodeRuntimeOutcome' `
        -Condition (([regex]::Matches($installText, 'Get-DeltaNodeRuntimeState')).Count -ge 3 -and $installText -match 'Resolve-DeltaNodeRuntimeOutcome')

    $orch = $setupText.Substring($setupText.LastIndexOf('Initialize-Setup'))
    # Call statements only (a line holding just the name), not comments.
    $callIndex = { param($name) $m = [regex]::Match($orch, "(?m)^\s*$name\s*`$"); if ($m.Success) { $m.Index } else { -1 } }
    $iPlan = & $callIndex 'Resolve-NodeJsRuntimePlan'; $iSusp = & $callIndex 'Suspend-DeltaRuntimeForDeployment'; $iInst = & $callIndex 'Install-NodeJs'
    Assert-True -Name 'G. orchestration: Node.js plan runs before DELTA is suspended' -Condition ($iPlan -gt 0 -and $iPlan -lt $iSusp)
    Assert-True -Name 'G. orchestration: Node.js install runs after the suspension' -Condition ($iInst -gt $iSusp)
    Assert-True -Name 'G. orchestration: artifact update still precedes Node.js' -Condition ($orch.IndexOf('Update-DeltaRuntimeArtifact -RuntimeDirectory') -lt $iPlan)

    # Real configuration, parsed the way setup.ps1 parses it.
    $Script:InstallerConfig = $null
    . (Join-Path -Path $Script:ProjectRoot -ChildPath 'lib\DeltaInstaller.Configuration.ps1')
    . (Join-Path -Path $Script:ProjectRoot -ChildPath 'lib\DeltaInstaller.Version.ps1')
    $cfg = $Script:InstallerConfig
    Assert-True  -Name 'G. NODE_SHA256 is a required configuration key' -Condition ($Script:RequiredInstallerConfigKeys -contains 'NODE_SHA256')
    Assert-True  -Name 'G. NODE_SHA256 is 64 hex characters' -Condition ($cfg.NODE_SHA256 -match '^[0-9A-Fa-f]{64}$')
    Assert-True  -Name 'G. NODE_VERSION is a valid release baseline' -Condition ($null -ne (ConvertTo-DeltaNodeVersion $cfg.NODE_VERSION))
    Assert-Equal -Name 'G. NODE_INSTALLER matches NODE_VERSION' -Expected "node-v$($cfg.NODE_VERSION)-x64.msi" -Actual $cfg.NODE_INSTALLER
    Assert-Equal -Name 'G. NODE_URL matches NODE_VERSION' -Expected "https://nodejs.org/dist/v$($cfg.NODE_VERSION)/node-v$($cfg.NODE_VERSION)-x64.msi" -Actual $cfg.NODE_URL
    Assert-Equal -Name 'G. DELTA_VERSION (.env.installer) is in sync with DeltaInstaller.Version.ps1' -Expected $Script:DeltaInstallerVersion -Actual $cfg.DELTA_VERSION

    # The shipped baseline, against what servers may already run: the previous
    # baseline is offered the upgrade, and every newer installation (24.x or a
    # newer major) is kept - never downgraded.
    $shipped = ConvertTo-DeltaNodeVersion $cfg.NODE_VERSION
    Assert-True -Name 'G. shipped baseline is a 24.x release' -Condition ($shipped.Major -eq 24)
    $realCases = @(
        @{ Ver = '24.22.3';                                                   Class = 'Outdated';   Action = 'OfferUpgrade' }
        @{ Ver = $cfg.NODE_VERSION;                                           Class = 'Current';    Action = 'Keep' }
        @{ Ver = "24.$($shipped.Version.Minor).$($shipped.Version.Build + 1)"; Class = 'Newer';      Action = 'Keep' }
        @{ Ver = "24.$($shipped.Version.Minor + 1).0";                  Class = 'Newer';      Action = 'Keep' }
        @{ Ver = '26.15.1';                                                   Class = 'NewerMajor'; Action = 'Keep' }
    )
    foreach ($c in $realCases) {
        $a = Get-DeltaNodeRuntimeAssessment -BaselineVersion $cfg.NODE_VERSION -NodeFound $true -DetectedVersion $c.Ver
        Assert-Equal -Name "G. shipped baseline $($cfg.NODE_VERSION): installed $($c.Ver) -> $($c.Class), $($c.Action)" -Expected "$($c.Class) $($c.Action)" -Actual "$($a.Classification) $($a.Action)"
    }

    $cachedMsi = Join-Path -Path $Script:ProjectRoot -ChildPath "installers\$($cfg.NODE_INSTALLER)"
    if (Test-Path -LiteralPath $cachedMsi) {
        Assert-True -Name 'G. NODE_SHA256 matches the cached official MSI' -Condition (Test-DeltaFileSha256 -Path $cachedMsi -ExpectedSha256 $cfg.NODE_SHA256)
    }
    else {
        Microsoft.PowerShell.Utility\Write-Host "[SKIP] G. cached MSI not present ($cachedMsi) - NODE_SHA256 not compared to a file"
    }
}
finally {
    Remove-Item -LiteralPath $Script:SandboxRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Microsoft.PowerShell.Utility\Write-Host ''
Microsoft.PowerShell.Utility\Write-Host "Passed: $($Script:Passes)  Failed: $($Script:Failures)"
if ($Script:Failures -gt 0) { exit 1 }
exit 0
