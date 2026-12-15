#Requires -Version 5.1
<#
.SYNOPSIS
    Validates installer v1.0.14's first screen: installation-state detection,
    classification, the proposed operation and its confirmation, and how an
    approved proposal is carried into the rest of setup.ps1.

.DESCRIPTION
    Non-destructive: no registry write, no installer, no database. The
    registry, Windows service state, PostgreSQL and GitHub are stubbed;
    application directories are real folders in a per-run %TEMP% sandbox.

      A. Resolve-DeltaInstallationState decision table: fresh, legacy v1.0.11
         baseline (installer v1.0.11, runtime 0.2.3, no Windows service),
         unregistered legacy, current, current with a damaged service, newer
         than the installer, offline, incomplete and ambiguous states.
      B. Get-DeltaInstallationFacts against real sandbox directories.
      C. Show-MainMenu: confirm, decline, Enter, the legacy "1" alias,
         management menu, Review (no default, R = full installer), bounded
         invalid answers, and decline leaving the deployment byte-identical.
      D. Approval consumers: Resolve-DeltaAppRoot, Resolve-ExistingDeltaDeployment
         and Update-DeltaRuntimeArtifact skip only what was approved.
      E. Static wiring.

    Exits 0 if every case passes, 1 otherwise.
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Script:RepoRoot = if ($PSScriptRoot) { Split-Path -Path $PSScriptRoot -Parent } else { (Get-Location).Path }
$Script:ProjectRoot = $Script:RepoRoot
. (Join-Path $Script:RepoRoot 'lib\DeltaInstaller.Common.ps1')
. (Join-Path $Script:RepoRoot 'lib\DeltaRuntimeArtifact.ps1')
. (Join-Path $Script:RepoRoot 'lib\DeltaDatabaseMigration.ps1')

$Script:Passes = 0; $Script:Failures = 0
function Assert-True {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][bool]$Condition, [string]$Detail)
    if ($Condition) { Microsoft.PowerShell.Utility\Write-Host "[PASS] $Name" -ForegroundColor Green; $Script:Passes++ }
    else { Microsoft.PowerShell.Utility\Write-Host "[FAIL] $Name" -ForegroundColor Red; if ($Detail) { Microsoft.PowerShell.Utility\Write-Host "       $Detail" -ForegroundColor Red }; $Script:Failures++ }
}
function Assert-Equal { param([string]$Name, [AllowNull()]$Expected, [AllowNull()]$Actual) Assert-True -Name $Name -Condition ("$Expected" -eq "$Actual") -Detail "Expected '$Expected' but got '$Actual'." }

function Import-FunctionFromScript {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$FunctionName)
    $errors = $null; $tokens = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    $d = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $FunctionName }, $true) | Select-Object -First 1
    if (-not $d) { throw "$FunctionName not found in $Path" }
    return $d.Extent.Text
}

$setupPath = Join-Path $Script:RepoRoot 'setup.ps1'
foreach ($fn in 'Get-DeltaDeployedRuntimeVersion', 'Get-DeltaInstallationFacts', 'Compare-DeltaLooseVersion', 'Resolve-DeltaTargetRuntime', 'Resolve-DeltaInstallationState',
                'Assert-DeltaStagedRuntimeMatchesApproval',
                'Show-DeltaInstallationAssessment', 'Read-DeltaProposedOperationChoice', 'Show-MainMenu', 'Show-ComponentStatus',
                'Resolve-DeltaAppRoot', 'Resolve-ExistingDeltaDeployment', 'Get-ExistingDeltaDeploymentItems') {
    . ([scriptblock]::Create((Import-FunctionFromScript -Path $setupPath -FunctionName $fn)))
}

$Script:Console = New-Object System.Collections.Generic.List[string]
function Write-Host { param([Parameter(Position = 0)]$Object, $ForegroundColor, [switch]$NoNewline) $Script:Console.Add("$Object") }
$Script:Sandbox = Join-Path ([System.IO.Path]::GetTempPath()) "delta-detect-test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
New-Item -ItemType Directory -Path $Script:Sandbox -Force | Out-Null

$Script:DeltaInstallerVersion = '1.0.14'
$Script:RequiredNodeVersion = '24.22.3'; $Script:RequiredPostgresVersion = '17.6'; $Script:RequiredPostGISVersion = '3.6.2'
$Script:DefaultDeltaBackendPort = 3000

function New-Facts {
    param([hashtable]$Set = @{})
    $f = [ordered]@{
        InstallerVersion = '1.0.14'; RegistryPresent = $true; RegistryInstallPath = 'C:\DELTA'; RegistryVersion = '1.0.14'; RegistryPathExists = $true
        LegacyPath = 'C:\DELTA'; LegacyEnvPresent = $true; LegacyItemsPresent = $true
        AppRoot = 'C:\DELTA'; AppRootExists = $true; DeployedVersion = '0.3.3'; RuntimeFilesPresent = $true; EnvPresent = $true
        DatabaseUrlValid = $true; DatabaseName = 'delta_db'; ServiceInstalled = $true; ServiceHealthy = $true; RuntimeStatus = 'Running'
        DatabaseChecked = $true; DatabaseReachable = $true; DatabaseExists = $true; DatabaseInitialized = $true; DatabaseVersion = '0.3.3'
        BundledVersion = $null; BundledSchema = $null; LatestVersion = '0.3.3'
    }
    foreach ($k in $Set.Keys) { $f[$k] = $Set[$k] }
    return [pscustomobject]$f
}

try {

# ---------------------------------------------------------------------------
# A. Decision table
# ---------------------------------------------------------------------------

$legacyBase = @{ RegistryVersion = '1.0.11'; DeployedVersion = '0.2.3'; DatabaseVersion = '0.2.3'; ServiceInstalled = $false; ServiceHealthy = $false }
$cases = @(
    @{ Name = 'fresh machine';                              Set = @{ RegistryPresent = $false; RegistryInstallPath = $null; RegistryVersion = $null; RegistryPathExists = $false; LegacyEnvPresent = $false; LegacyItemsPresent = $false; AppRoot = $null; AppRootExists = $false }; State = 'Fresh'; Proposal = 'Install' }
    @{ Name = 'legacy: v1.0.11, runtime 0.2.3, no service'; Set = $legacyBase; State = 'UpdateAvailable'; Proposal = 'Update' }
    @{ Name = 'unregistered legacy C:\DELTA (pre-registry installer)'; Set = @{ RegistryPresent = $false; RegistryInstallPath = $null; RegistryVersion = $null; RegistryPathExists = $false; DeployedVersion = '0.2.3'; DatabaseVersion = '0.2.3'; ServiceInstalled = $false; ServiceHealthy = $false }; State = 'UpdateAvailable'; Proposal = 'Update' }
    @{ Name = 'healthy and current';                        Set = @{}; State = 'Current'; Proposal = 'Manage' }
    @{ Name = 'current, service damaged';                   Set = @{ ServiceHealthy = $false }; State = 'Current'; Proposal = 'Manage' }
    @{ Name = 'older installer registration only';          Set = @{ RegistryVersion = '1.0.13' }; State = 'UpdateAvailable'; Proposal = 'Update' }
    @{ Name = 'runtime newer than the latest release';      Set = @{ DeployedVersion = '0.4.0' }; State = 'NewerThanInstaller'; Proposal = 'Manage' }
    @{ Name = 'offline: bundled 0.3.3 over deployed 0.2.3'; Set = @{ LatestVersion = $null; BundledVersion = '0.3.3'; BundledSchema = '0.3.3'; DeployedVersion = '0.2.3'; DatabaseVersion = '0.2.3' }; State = 'UpdateAvailable'; Proposal = 'Update' }
    @{ Name = 'offline: database newer than bundled schema'; Set = @{ LatestVersion = $null; BundledVersion = '0.3.1'; BundledSchema = '0.3.1'; DeployedVersion = '0.3.1'; DatabaseVersion = '0.3.3' }; State = 'NewerThanInstaller'; Proposal = 'Manage' }
    @{ Name = 'offline, nothing bundled, otherwise current'; Set = @{ LatestVersion = $null }; State = 'Current'; Proposal = 'Manage' }
    @{ Name = 'database unreachable: not misclassified';    Set = @{ DatabaseReachable = $false; DatabaseVersion = $null; RegistryVersion = '1.0.11' }; State = 'UpdateAvailable'; Proposal = 'Update' }
    @{ Name = 'registered directory missing';               Set = @{ RegistryPathExists = $false; LegacyEnvPresent = $false; LegacyItemsPresent = $false; AppRoot = 'D:\DELTA'; RegistryInstallPath = 'D:\DELTA'; AppRootExists = $false }; State = 'Incomplete'; Proposal = 'Review' }
    @{ Name = 'files but no .env (interrupted install)';    Set = @{ RegistryPresent = $false; RegistryInstallPath = $null; RegistryVersion = $null; RegistryPathExists = $false; LegacyEnvPresent = $false; EnvPresent = $false; DatabaseUrlValid = $false; DatabaseChecked = $false }; State = 'Incomplete'; Proposal = 'Review' }
    @{ Name = 'runtime files missing';                      Set = @{ RuntimeFilesPresent = $false; DeployedVersion = $null }; State = 'Incomplete'; Proposal = 'Review' }
    @{ Name = '.env without DATABASE_URL';                  Set = @{ DatabaseUrlValid = $false; DatabaseChecked = $false }; State = 'Incomplete'; Proposal = 'Review' }
    @{ Name = 'configured database missing';                Set = @{ DatabaseExists = $false; DatabaseInitialized = $false; DatabaseVersion = $null }; State = 'Incomplete'; Proposal = 'Review' }
    @{ Name = 'configured database uninitialized';          Set = @{ DatabaseInitialized = $false; DatabaseVersion = $null }; State = 'Incomplete'; Proposal = 'Review' }
    @{ Name = 'two dts_system_info rows';                   Set = @{ DatabaseVersion = '<2 rows>' }; State = 'Incomplete'; Proposal = 'Review' }
    @{ Name = 'registry D:\DELTA AND configured C:\DELTA';  Set = @{ RegistryInstallPath = 'D:\DELTA'; AppRoot = 'D:\DELTA' }; State = 'Ambiguous'; Proposal = 'Review' }
    @{ Name = 'registry path gone, files in C:\DELTA';      Set = @{ RegistryInstallPath = 'D:\DELTA'; RegistryPathExists = $false }; State = 'Ambiguous'; Proposal = 'Review' }
)
foreach ($c in $cases) {
    $a = Resolve-DeltaInstallationState -Facts (New-Facts -Set $c.Set)
    Assert-Equal -Name "A. $($c.Name) -> $($c.State)" -Expected $c.State -Actual $a.State
    Assert-Equal -Name "A. $($c.Name) -> proposal $($c.Proposal)" -Expected $c.Proposal -Actual $a.Proposal
}

$a = Resolve-DeltaInstallationState -Facts (New-Facts -Set $legacyBase)
$reasons = $a.UpdateReasons -join ' | '
Assert-True  -Name 'A. legacy: runtime 0.2.3 -> 0.3.3 shown'          -Condition ($reasons -match 'runtime 0\.2\.3 -> 0\.3\.3')
Assert-True  -Name 'A. legacy: installer 1.0.11 -> 1.0.14 shown'       -Condition ($reasons -match 'installer 1\.0\.11 -> 1\.0\.14')
Assert-True  -Name 'A. legacy: legacy launch mode recognized, not treated as broken' -Condition ($reasons -match 'legacy \(no Windows service\)' -and $a.LaunchMode -eq 'Legacy (no Windows service)' -and $a.Findings.Count -eq 0)
Assert-Equal -Name 'A. legacy: target is the latest release'            -Expected '0.3.3' -Actual $a.TargetVersion
$a = Resolve-DeltaInstallationState -Facts (New-Facts -Set @{ LatestVersion = $null; BundledVersion = '0.3.3'; BundledSchema = '0.3.3'; DeployedVersion = '0.2.3'; DatabaseVersion = '0.2.3' })
Assert-True  -Name 'A. offline: schema 0.2.3 -> 0.3.3 shown from the bundled contract' -Condition (($a.UpdateReasons -join ' ') -match 'database schema 0\.2\.3 -> 0\.3\.3')
$a = Resolve-DeltaInstallationState -Facts (New-Facts -Set @{ ServiceHealthy = $false })
Assert-True  -Name 'A. current + damaged service: repair pointed at, not an update' -Condition (($a.Findings -join ' ') -match 'needs repair')
$a = Resolve-DeltaInstallationState -Facts (New-Facts -Set @{ RegistryInstallPath = 'D:\DELTA'; AppRoot = 'D:\DELTA' })
Assert-True  -Name 'A. ambiguous: both locations are named' -Condition (($a.Findings -join ' ') -match 'D:\\DELTA' -and ($a.Findings -join ' ') -match 'C:\\DELTA')

# A2. Target runtime = what would actually be staged: never a version lower
#     than the bundled runtime (WS2022 VM run 20261215-164804: latest release
#     0.3.3, bundled 0.3.4 -> "already current" on 0.3.3, and "0.2.3 -> 0.3.3"
#     approved on the legacy install while 0.3.4 was deployed).
$b034 = @{ LatestVersion = '0.3.3'; BundledVersion = '0.3.4'; BundledSchema = '0.3.4' }
$a = Resolve-DeltaInstallationState -Facts (New-Facts -Set $b034)
Assert-True  -Name 'A2. bundled 0.3.4 newer than latest 0.3.3, deployed 0.3.3: UpdateAvailable / Update' -Condition ($a.State -eq 'UpdateAvailable' -and $a.Proposal -eq 'Update')
Assert-True  -Name 'A2. bundled newer: target 0.3.4 from the bundled runtime' -Condition ($a.TargetVersion -eq '0.3.4' -and $a.TargetSource -eq 'Bundled')
Assert-True  -Name 'A2. bundled newer: runtime 0.3.3 -> 0.3.4 and schema 0.3.3 -> 0.3.4 shown' -Condition ((($a.UpdateReasons -join ' | ') -match 'runtime 0\.3\.3 -> 0\.3\.4') -and (($a.UpdateReasons -join ' | ') -match 'database schema 0\.3\.3 -> 0\.3\.4'))
$a = Resolve-DeltaInstallationState -Facts (New-Facts -Set ($b034 + @{ DeployedVersion = '0.3.4'; DatabaseVersion = '0.3.4' }))
Assert-True  -Name 'A2. deployed 0.3.4 = bundled, latest 0.3.3: Current, not NewerThanInstaller' -Condition ($a.State -eq 'Current' -and $a.Proposal -eq 'Manage')
$a = Resolve-DeltaInstallationState -Facts (New-Facts -Set ($legacyBase + $b034))
Assert-True  -Name 'A2. legacy 0.2.3, latest 0.3.3, bundled 0.3.4: target 0.3.4, runtime 0.2.3 -> 0.3.4' -Condition ($a.State -eq 'UpdateAvailable' -and $a.TargetVersion -eq '0.3.4' -and (($a.UpdateReasons -join ' | ') -match 'runtime 0\.2\.3 -> 0\.3\.4') -and (($a.UpdateReasons -join ' | ') -notmatch '-> 0\.3\.3'))
$a = Resolve-DeltaInstallationState -Facts (New-Facts -Set @{ LatestVersion = '0.3.5'; BundledVersion = '0.3.4'; BundledSchema = '0.3.4' })
Assert-True  -Name 'A2. latest 0.3.5 newer than bundled 0.3.4: target 0.3.5 from the latest release (unchanged)' -Condition ($a.TargetVersion -eq '0.3.5' -and $a.TargetSource -eq 'Latest' -and (($a.UpdateReasons -join ' | ') -match 'runtime 0\.3\.3 -> 0\.3\.5'))
Assert-True  -Name 'A2. latest newer: bundled schema is not used as the target schema' -Condition (($a.UpdateReasons -join ' | ') -notmatch 'database schema')
$a = Resolve-DeltaInstallationState -Facts (New-Facts -Set @{ LatestVersion = $null; BundledVersion = '0.3.4'; BundledSchema = '0.3.4' })
Assert-True  -Name 'A2. GitHub unreachable: bundled 0.3.4 is the target (unchanged)' -Condition ($a.TargetVersion -eq '0.3.4' -and $a.TargetSource -eq 'Bundled' -and $a.State -eq 'UpdateAvailable')
$a = Resolve-DeltaInstallationState -Facts (New-Facts -Set @{ LatestVersion = 'v0.3.3'; BundledVersion = '0.3.3'; BundledSchema = '0.3.3' })
Assert-True  -Name 'A2. latest = bundled: Current' -Condition ($a.State -eq 'Current' -and $a.TargetVersion -eq '0.3.3')
$a = Resolve-DeltaInstallationState -Facts (New-Facts -Set @{ LatestVersion = 'nightly'; BundledVersion = '0.3.4'; BundledSchema = '0.3.4' })
Assert-True  -Name 'A2. latest and bundled cannot be compared: fail closed (Ambiguous / Review, no target)' -Condition ($a.State -eq 'Ambiguous' -and $a.Proposal -eq 'Review' -and -not $a.TargetVersion -and (($a.Findings -join ' ') -match 'cannot be compared'))
$a = Resolve-DeltaInstallationState -Facts (New-Facts -Set @{ RegistryPresent = $false; RegistryInstallPath = $null; RegistryVersion = $null; RegistryPathExists = $false; LegacyEnvPresent = $false; LegacyItemsPresent = $false; AppRoot = $null; AppRootExists = $false; LatestVersion = '0.3.3'; BundledVersion = '0.3.4' })
Assert-True  -Name 'A2. fresh machine: target is the bundled 0.3.4 when it is newer' -Condition ($a.State -eq 'Fresh' -and $a.TargetVersion -eq '0.3.4')
$t = Resolve-DeltaTargetRuntime -LatestVersion $null -BundledVersion $null
Assert-True  -Name 'A2. nothing known: no target, no source' -Condition (-not $t.Version -and -not $t.Source)

# ---------------------------------------------------------------------------
# B. Facts gathering against real sandbox directories
# ---------------------------------------------------------------------------

function New-SandboxDeployment {
    param([string]$Name, [string]$Version = '0.2.3', [switch]$NoEnv, [switch]$NoBuild)
    $root = Join-Path $Script:Sandbox $Name
    New-Item -ItemType Directory -Path (Join-Path $root 'uploads') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $root 'package.json') -Value "{ `"version`": `"$Version`" }"
    if (-not $NoBuild) { New-Item -ItemType Directory -Path (Join-Path $root 'build\server') -Force | Out-Null; Set-Content (Join-Path $root 'build\server\index.js') 'x' }
    if (-not $NoEnv) { Set-Content -LiteralPath (Join-Path $root '.env') -Value "DATABASE_URL=postgresql://postgres:pw@localhost:5432/delta_db`nPORT=3000" }
    Set-Content -LiteralPath (Join-Path $root 'uploads\file.pdf') -Value 'upload'
    return $root
}

$Script:FakeRegistry = $null
$Script:FakeService = @{ ServiceInstalled = $false; ServiceDamaged = $false; State = 'Running' }
$Script:FakeDb = @{ Reachable = $true; Exists = $true; Initialized = $true; Version = '0.2.3'; Error = $null }
$Script:FakeLatest = '0.3.3'
function Get-ItemProperty { param($LiteralPath, $Name, $ErrorAction) return $Script:FakeRegistry }
function Get-DeltaRuntimeState { param($AppRoot, $Port) return [pscustomobject]$Script:FakeService }
function Find-PostgresInstallation { return [pscustomobject]@{ Found = $true; PsqlPath = 'C:\PG\bin\psql.exe' } }
function Get-DeltaDatabaseSchemaState { param($Connection, $DatabaseName) $Script:DbQueries++; return [pscustomobject]$Script:FakeDb }
function Get-DeltaLatestReleaseInfo { if ($Script:FakeLatest) { [pscustomobject]@{ Version = $Script:FakeLatest } } else { $null } }
$Script:DeltaRuntimeSourceDirectory = Join-Path $Script:Sandbox 'no-bundled-artifact'

$legacy = New-SandboxDeployment -Name 'legacy-c-delta'
$Script:FakeRegistry = [pscustomobject]@{ InstallPath = $legacy; Version = '1.0.11' }
$Script:DbQueries = 0
$f = Get-DeltaInstallationFacts -LegacyInstallPath $legacy
Assert-True  -Name 'B. legacy layout: registry path and version read' -Condition ($f.RegistryPresent -and $f.RegistryPathExists -and $f.RegistryVersion -eq '1.0.11')
Assert-True  -Name 'B. legacy layout: deployed runtime 0.2.3, complete files, .env + DATABASE_URL' -Condition ($f.DeployedVersion -eq '0.2.3' -and $f.RuntimeFilesPresent -and $f.EnvPresent -and $f.DatabaseUrlValid -and $f.DatabaseName -eq 'delta_db')
Assert-True  -Name 'B. legacy layout: no service = legacy launch mode' -Condition (-not $f.ServiceInstalled -and $f.RuntimeStatus -eq 'Running')
Assert-True  -Name 'B. legacy layout: database read through .env (read-only)' -Condition ($f.DatabaseChecked -and $f.DatabaseVersion -eq '0.2.3' -and $Script:DbQueries -eq 1)
Assert-Equal -Name 'B. legacy layout -> UpdateAvailable' -Expected 'UpdateAvailable' -Actual (Resolve-DeltaInstallationState -Facts $f).State

$Script:FakeRegistry = $null
$f = Get-DeltaInstallationFacts -LegacyInstallPath (Join-Path $Script:Sandbox 'nothing-here')
Assert-Equal -Name 'B. empty machine -> Fresh' -Expected 'Fresh' -Actual (Resolve-DeltaInstallationState -Facts $f).State

$partial = New-SandboxDeployment -Name 'partial' -NoEnv
$f = Get-DeltaInstallationFacts -LegacyInstallPath $partial
Assert-Equal -Name 'B. files without .env, unregistered -> Incomplete (never treated as fresh)' -Expected 'Incomplete' -Actual (Resolve-DeltaInstallationState -Facts $f).State

$Script:FakeRegistry = [pscustomobject]@{ InstallPath = (Join-Path $Script:Sandbox 'gone'); Version = '1.0.13' }
$f = Get-DeltaInstallationFacts -LegacyInstallPath (Join-Path $Script:Sandbox 'nothing-here')
Assert-Equal -Name 'B. stale registration -> Incomplete' -Expected 'Incomplete' -Actual (Resolve-DeltaInstallationState -Facts $f).State

$other = New-SandboxDeployment -Name 'other-location' -Version '0.3.3'
$Script:FakeRegistry = [pscustomobject]@{ InstallPath = $other; Version = '1.0.14' }
$f = Get-DeltaInstallationFacts -LegacyInstallPath $legacy
Assert-Equal -Name 'B. registry and legacy path both configured -> Ambiguous' -Expected 'Ambiguous' -Actual (Resolve-DeltaInstallationState -Facts $f).State

# ---------------------------------------------------------------------------
# C. Show-MainMenu
# ---------------------------------------------------------------------------

$Script:Answers = New-Object System.Collections.Generic.Queue[string]
function Read-Host { param($Prompt, [switch]$AsSecureString) $Script:Prompts.Add("$Prompt"); if ($Script:Answers.Count) { $Script:Answers.Dequeue() } else { $null } }
function Show-DeltaManagementMenu { param($InstallPath) $Script:MenuCalls.Add($InstallPath); return $Script:MenuResult }
$Script:FactsFixture = $null
function Get-DeltaInstallationFacts { param($LegacyInstallPath) return $Script:FactsFixture }

function Invoke-Menu {
    param($Facts, [string[]]$Answers, $MenuResult = $false)
    $Script:FactsFixture = $Facts
    $Script:Answers.Clear(); foreach ($x in $Answers) { $Script:Answers.Enqueue($x) }
    $Script:Prompts = New-Object System.Collections.Generic.List[string]
    $Script:MenuCalls = New-Object System.Collections.Generic.List[string]
    $Script:MenuResult = $MenuResult
    $Script:Console.Clear()
    return (Show-MainMenu)
}

$legacyFacts = New-Facts -Set $legacyBase
$r = Invoke-Menu -Facts $legacyFacts -Answers 'Y'
Assert-True -Name 'C. legacy + Y: proceeds' -Condition ($r -eq $true)
Assert-True -Name 'C. legacy + Y: approval recorded (Update, C:\DELTA, 0.3.3)' -Condition ($Script:DeltaApprovedOperation -eq 'Update' -and $Script:DeltaApprovedAppRoot -eq 'C:\DELTA' -and $Script:DeltaApprovedRuntimeVersion -eq '0.3.3')
Assert-True -Name 'C. legacy: detected and target versions are shown before the question' -Condition (($Script:Console -join "`n") -match 'runtime 0\.2\.3' -and ($Script:Console -join "`n") -match 'installer 1\.0\.11' -and ($Script:Console -join "`n") -match 'Legacy \(no Windows service\)' -and ($Script:Console -join "`n") -match '0\.3\.3 \(latest release')
Assert-Equal -Name 'C. legacy: exactly one confirmation, no menu number needed' -Expected 1 -Actual $Script:Prompts.Count

$r = Invoke-Menu -Facts $legacyFacts -Answers 'N'
Assert-True -Name 'C. legacy + N: exits, nothing approved, no menu' -Condition ($r -eq $false -and -not $Script:DeltaApprovedOperation -and $Script:MenuCalls.Count -eq 0 -and ($Script:Console -join ' ') -match 'No changes were made')
$r = Invoke-Menu -Facts $legacyFacts -Answers ''
Assert-True -Name 'C. legacy + Enter: the safe default is exit' -Condition ($r -eq $false -and -not $Script:DeltaApprovedOperation)
$r = Invoke-Menu -Facts $legacyFacts -Answers '1'
Assert-True -Name 'C. legacy "1" (old "Update DELTA") still means update' -Condition ($r -eq $true -and $Script:DeltaApprovedOperation -eq 'Update')
$r = Invoke-Menu -Facts (New-Facts -Set ($legacyBase + @{ AppRoot = $legacy })) -Answers 'M' -MenuResult $true
Assert-True -Name 'C. M opens the management menu on the detected directory' -Condition ($r -eq $true -and $Script:MenuCalls.Count -eq 1 -and $Script:MenuCalls[0] -eq $legacy -and -not $Script:DeltaApprovedOperation)
$r = Invoke-Menu -Facts $legacyFacts -Answers 'x', 'k', 'z', 'q', 'w'
Assert-True -Name 'C. five invalid answers: exit without changes' -Condition ($r -eq $false -and $Script:Prompts.Count -eq 5)
$r = Invoke-Menu -Facts $legacyFacts -Answers @()
Assert-True -Name 'C. closed stdin: exit without changes' -Condition ($r -eq $false -and -not $Script:DeltaApprovedOperation)

$r = Invoke-Menu -Facts (New-Facts -Set ($legacyBase + $b034)) -Answers 'Y'
Assert-True -Name 'C. bundled newer than latest: screen shows "0.3.4 (bundled; latest release 0.3.3)" and the bundled schema' -Condition ((($Script:Console -join "`n") -match '0\.3\.4 \(bundled; latest release 0\.3\.3\)') -and (($Script:Console -join "`n") -match 'Target schema\s*:\s*0\.3\.4'))
Assert-True -Name 'C. bundled newer + Y: the approved runtime is 0.3.4, never 0.3.3' -Condition ($r -eq $true -and $Script:DeltaApprovedRuntimeVersion -eq '0.3.4')
$r = Invoke-Menu -Facts (New-Facts -Set $b034) -Answers 'Y'
Assert-True -Name 'C. current 0.3.3 with bundled 0.3.4: Update is offered (not "already current")' -Condition ($r -eq $true -and $Script:DeltaApprovedOperation -eq 'Update' -and ($Script:Console -join "`n") -notmatch 'already current')
$r = Invoke-Menu -Facts (New-Facts -Set @{ LatestVersion = 'nightly'; BundledVersion = '0.3.4'; BundledSchema = '0.3.4' }) -Answers 'Y', '', 'N'
Assert-True -Name 'C. versions cannot be compared: screen says so, nothing is approved' -Condition ($r -eq $false -and -not $Script:DeltaApprovedOperation -and (($Script:Console -join "`n") -match 'unknown \(latest release nightly and bundled 0\.3\.4 cannot be compared\)'))

$fresh = New-Facts -Set @{ RegistryPresent = $false; RegistryInstallPath = $null; RegistryVersion = $null; RegistryPathExists = $false; LegacyEnvPresent = $false; LegacyItemsPresent = $false; AppRoot = $null; AppRootExists = $false }
$r = Invoke-Menu -Facts $fresh -Answers 'Y'
Assert-True -Name 'C. fresh + Y: Install approved, no directory pre-approved (still asked)' -Condition ($r -eq $true -and $Script:DeltaApprovedOperation -eq 'Install' -and -not $Script:DeltaApprovedAppRoot)
$r = Invoke-Menu -Facts $fresh -Answers 'M', 'N'
Assert-True -Name 'C. fresh: M is not offered, N exits' -Condition ($r -eq $false -and $Script:MenuCalls.Count -eq 0)

$current = New-Facts -Set @{ AppRoot = $legacy }
$r = Invoke-Menu -Facts $current -Answers 'Y', ''
Assert-True -Name 'C. current: Y refused (nothing to do), Enter = management menu' -Condition ($Script:MenuCalls.Count -eq 1 -and -not $Script:DeltaApprovedOperation -and ($Script:Console -join ' ') -match "'Y' is not a valid choice")
$r = Invoke-Menu -Facts $current -Answers 'N'
Assert-True -Name 'C. current: N exits' -Condition ($r -eq $false -and $Script:MenuCalls.Count -eq 0)

$amb = New-Facts -Set @{ RegistryInstallPath = 'D:\DELTA'; AppRoot = 'D:\DELTA' }
$r = Invoke-Menu -Facts $amb -Answers 'Y', '', 'N'
Assert-True -Name 'C. ambiguous: neither Y nor Enter proceeds (no default operation)' -Condition ($r -eq $false -and -not $Script:DeltaApprovedOperation -and $Script:MenuCalls.Count -eq 0)
$r = Invoke-Menu -Facts $amb -Answers 'R'
Assert-True -Name 'C. ambiguous + R: full installer with NOTHING pre-approved' -Condition ($r -eq $true -and -not $Script:DeltaApprovedOperation -and -not $Script:DeltaApprovedAppRoot)
$gone = New-Facts -Set @{ RegistryPathExists = $false; LegacyEnvPresent = $false; LegacyItemsPresent = $false; AppRoot = (Join-Path $Script:Sandbox 'gone'); RegistryInstallPath = (Join-Path $Script:Sandbox 'gone'); AppRootExists = $false }
$r = Invoke-Menu -Facts $gone -Answers 'M'
Assert-True -Name 'C. incomplete with no directory: M explains, exits without changes' -Condition ($r -eq $false -and $Script:MenuCalls.Count -eq 0)

# decline leaves a real deployment byte-identical (real fact gathering)
. ([scriptblock]::Create((Import-FunctionFromScript -Path $setupPath -FunctionName 'Get-DeltaInstallationFacts')))
$Script:FakeRegistry = [pscustomobject]@{ InstallPath = $legacy; Version = '1.0.11' }
$hash = { (Get-ChildItem -LiteralPath $legacy -Recurse -File | Sort-Object FullName | ForEach-Object { "$($_.FullName)|$((Get-FileHash $_.FullName).Hash)|$($_.LastWriteTimeUtc.Ticks)" }) -join "`n" }
$before = & $hash
$Script:Answers.Clear(); $Script:Answers.Enqueue('N'); $Script:Prompts = New-Object System.Collections.Generic.List[string]; $Script:MenuCalls = New-Object System.Collections.Generic.List[string]
$global:DeltaTestLegacy = $legacy
function Get-DeltaInstallPath { return $global:DeltaTestLegacy }
$r = Show-MainMenu
Assert-True -Name 'C. real detection + decline: deployment byte-identical, nothing approved' -Condition ($r -eq $false -and (& $hash) -eq $before -and -not $Script:DeltaApprovedOperation)

# ---------------------------------------------------------------------------
# D. Approval consumers
# ---------------------------------------------------------------------------

$Script:AppRootPrompts = 0
function Read-DeltaAppRoot { $Script:AppRootPrompts++; return 'C:\Prompted' }
$Script:DeltaApprovedOperation = 'Update'; $Script:DeltaApprovedAppRoot = 'C:\Detected'
Resolve-DeltaAppRoot
Assert-True -Name 'D. approved Update: detected directory used, not asked again' -Condition ($Script:DeltaRuntimeRoot -eq 'C:\Detected' -and $Script:AppRootPrompts -eq 0)
$Script:DeltaApprovedOperation = $null; $Script:DeltaApprovedAppRoot = $null
Resolve-DeltaAppRoot
Assert-True -Name 'D. no approval: directory is asked as before' -Condition ($Script:DeltaRuntimeRoot -eq 'C:\Prompted' -and $Script:AppRootPrompts -eq 1)

$Script:LifecyclePrompts = 0
function Read-DeltaDeploymentLifecycleChoice { param($FoundItems) $Script:LifecyclePrompts++; return 'Recreate' }
$Script:DeltaRuntimeRoot = $legacy; $Script:DeltaDeploymentLifecycle = 'Upgrade'; $Script:DeltaIsFreshInstallation = $true
$Script:DeltaApprovedOperation = 'Update'
Resolve-ExistingDeltaDeployment
Assert-True -Name 'D. approved Update: lifecycle is Upgrade without a second prompt' -Condition ($Script:DeltaDeploymentLifecycle -eq 'Upgrade' -and -not $Script:DeltaIsFreshInstallation -and $Script:LifecyclePrompts -eq 0)
$Script:DeltaApprovedOperation = $null
Resolve-ExistingDeltaDeployment
Assert-True -Name 'D. no approval (e.g. Reinstall from the menu): lifecycle still asked' -Condition ($Script:LifecyclePrompts -eq 1 -and $Script:DeltaDeploymentLifecycle -eq 'Recreate')

$artifactLib = Join-Path $Script:RepoRoot 'lib\DeltaRuntimeArtifact.ps1'
. ([scriptblock]::Create((Import-FunctionFromScript -Path $artifactLib -FunctionName 'Update-DeltaRuntimeArtifact')))
$bundled = Join-Path $Script:Sandbox 'bundled'
New-Item -ItemType Directory -Path $bundled -Force | Out-Null
Set-Content -LiteralPath (Join-Path $bundled 'package.json') -Value '{ "version": "0.2.3" }'
$Script:UpdateCalls = 0; $Script:ChoicePrompts = 0
function Get-DeltaLatestReleaseInfo { [pscustomobject]@{ TagName = 'v0.3.3'; Version = '0.3.3'; AssetUrl = 'https://example.invalid/dts_binary.zip'; AssetDigestSha256 = ('A' * 64) } }
function Invoke-DeltaRuntimeArtifactUpdate { param($Latest, $ZipPath, $DownloadPath, $RuntimeDirectory, $HasExistingRuntime) $Script:UpdateCalls++ }
function Read-DeltaRuntimeUpdateChoice { param($LocalVersion, $LatestVersion) $Script:ChoicePrompts++; return 'Continue' }
Update-DeltaRuntimeArtifact -RuntimeDirectory $bundled -ProjectRoot $Script:Sandbox -ApprovedVersion '0.3.3'
Assert-True -Name 'D. approved runtime 0.3.3 = latest: downloaded without asking again' -Condition ($Script:UpdateCalls -eq 1 -and $Script:ChoicePrompts -eq 0)
Update-DeltaRuntimeArtifact -RuntimeDirectory $bundled -ProjectRoot $Script:Sandbox -ApprovedVersion '0.3.2'
Assert-True -Name 'D. latest differs from what was approved: asked as before' -Condition ($Script:ChoicePrompts -eq 1 -and $Script:UpdateCalls -eq 1)
Update-DeltaRuntimeArtifact -RuntimeDirectory $bundled -ProjectRoot $Script:Sandbox
Assert-True -Name 'D. no approval: asked as before' -Condition ($Script:ChoicePrompts -eq 2)

# D2. The staged runtime must be exactly the approved one before anything changes.
$staged = Join-Path $Script:Sandbox 'staged'
New-Item -ItemType Directory -Path $staged -Force | Out-Null
$setStaged = { param($v) if ($null -eq $v) { Remove-Item -LiteralPath (Join-Path $staged 'package.json') -ErrorAction SilentlyContinue } else { Set-Content -LiteralPath (Join-Path $staged 'package.json') -Value "{ `"version`": `"$v`" }" } }
$check = { param($approved) try { Assert-DeltaStagedRuntimeMatchesApproval -ApprovedVersion $approved -RuntimeDirectory $staged; 'ok' } catch { "stopped: $($_.Exception.Message)" } }
& $setStaged '0.3.4'
Assert-Equal -Name 'D2. approved 0.3.4, staged 0.3.4: continues' -Expected 'ok' -Actual (& $check '0.3.4')
Assert-Equal -Name 'D2. approved v0.3.4 (tag form), staged 0.3.4: continues' -Expected 'ok' -Actual (& $check 'v0.3.4')
$r = & $check '0.3.3'
Assert-True  -Name 'D2. approved 0.3.3, staged 0.3.4 (run 20261215 T2-jordan): stops, nothing changed' -Condition ($r -match '^stopped: ' -and $r -match '0\.3\.4' -and $r -match '0\.3\.3 was approved' -and $r -match 'Nothing on this server was changed')
& $setStaged '0.3.4-beta'
Assert-True  -Name 'D2. staged 0.3.4-beta vs approved 0.3.4: not provably equal, stops' -Condition ((& $check '0.3.4') -match '^stopped: ')
& $setStaged $null
Assert-True  -Name 'D2. staged version unreadable: stops' -Condition ((& $check '0.3.4') -match '^stopped: .*unreadable')
Assert-Equal -Name 'D2. no approval (fresh install / full installer / menu): nothing to check' -Expected 'ok' -Actual (& $check $null)

# D3. Bundled 0.3.4 newer than latest 0.3.3, approved 0.3.4: kept without a download or prompt, check passes.
& $setStaged '0.3.4'
$Script:UpdateCalls = 0; $Script:ChoicePrompts = 0
Update-DeltaRuntimeArtifact -RuntimeDirectory $staged -ProjectRoot $Script:Sandbox -ApprovedVersion '0.3.4'
Assert-True  -Name 'D3. approved bundled 0.3.4 over latest 0.3.3: no download, no prompt, staged = approved' -Condition ($Script:UpdateCalls -eq 0 -and $Script:ChoicePrompts -eq 0 -and (& $check '0.3.4') -eq 'ok')

# ---------------------------------------------------------------------------
# E. Static wiring
# ---------------------------------------------------------------------------

$setupText = Get-Content -LiteralPath $setupPath -Raw
Assert-True -Name 'E. the orchestration passes the approved runtime version' -Condition ($setupText -match 'Update-DeltaRuntimeArtifact -RuntimeDirectory \$Script:DeltaRuntimeSourceDirectory -ProjectRoot \$Script:ProjectRoot -ApprovedVersion \$Script:DeltaApprovedRuntimeVersion')
Assert-True -Name 'E. staged runtime is checked against the approval right after staging, before the contract check and any server change' -Condition ($setupText -match '(?s)-ApprovedVersion \$Script:DeltaApprovedRuntimeVersion\s*\r?\n\s*Assert-DeltaStagedRuntimeMatchesApproval -ApprovedVersion \$Script:DeltaApprovedRuntimeVersion -RuntimeDirectory \$Script:DeltaRuntimeSourceDirectory\s*\r?\n(\s*#[^\n]*\r?\n)*\s*Assert-DeltaStagedArtifactContract')
Assert-True -Name 'E. the post-install screen opens the management menu directly (no re-detection prompt)' -Condition ($setupText -match 'Show-DeltaManagementMenu -InstallPath \$managedPath')
$menuText = Import-FunctionFromScript -Path $setupPath -FunctionName 'Show-DeltaManagementMenu'
Assert-True -Name 'E. the management menu still offers Update, Reinstall, Start/Stop and maintenance' -Condition ($menuText -match "'1\. Update DELTA'" -and $menuText -match "'2\. Reinstall DELTA'" -and $menuText -match 'Reset administrator password' -and $menuText -match 'Resolve-DeltaServiceRepairPlan')
$factsText = Import-FunctionFromScript -Path $setupPath -FunctionName 'Get-DeltaInstallationFacts'
Assert-True -Name 'E. detection performs no writes' -Condition ($factsText -notmatch '\b(Set-ItemProperty|New-Item|Remove-Item|Set-Content|Copy-Item|Move-Item|Invoke-DeltaSchemaMigration|Start-Service|Stop-Service)\b')

}
finally {
    if (Test-Path -LiteralPath $Script:Sandbox) { $null = & cmd.exe /c "rmdir /s /q `"$($Script:Sandbox)`"" 2>$null }
}

Microsoft.PowerShell.Utility\Write-Host ''
Microsoft.PowerShell.Utility\Write-Host "Passed: $($Script:Passes)  Failed: $($Script:Failures)"
if ($Script:Failures -gt 0) { exit 1 }
exit 0
