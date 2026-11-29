#Requires -Version 5.1
<#
.SYNOPSIS
    Validates the installer v1.0.14 artifact-driven database schema gate,
    migration planning, transactional migration, verified backups, and the
    deployment safety / recovery flow in setup.ps1.

.DESCRIPTION
    Default mode is non-destructive: no database, no installer, nothing
    outside a per-run %TEMP% sandbox. Every PostgreSQL client call goes
    through Invoke-DeltaPgCommand (lib\DeltaDatabaseMigration.ps1), which
    this suite replaces with an in-memory fake database.

      A. Real artifacts (each -ArtifactPath, plus the working tree's
         dts_shared_binary when present): contract validity, target schema
         from dts_db_schema.sql (not package.json), the 0.2.3 -> 0.3.3 upgrade
         path, and newer-schema refusal.
      B. Contract fail-closed rules on synthetic artifacts: missing files,
         unknown statements, missing/ambiguous step targets, backward steps,
         duplicate blocks, incomplete chains, seed parsing (both column
         orders), path traversal, meta-commands in step files.
      C. Plan decision table: initialize, current, migrate, newer, unknown,
         broken chain, uninitialized, unreadable, invalid contract.
      D. Invoke-DeltaSchemaMigration: one transaction with ON_ERROR_STOP,
         the verification script, success, SQL failure (rolled back), wrong
         landing (rolled back), database moved since planning.
      E. Backup-DeltaDatabase: verified success, pg_dump failure, empty
         dump, unreadable archive, incomplete archive, low disk space.
      F. upgrade_database.ps1 Update-DeltaDatabase: current, migrate,
         blocked, expected-version mismatches, failed migration messages.
      G. setup.ps1 deployment safety, with real robocopy in the sandbox:
         runtime backup/restore (uploads/logs/.env preserved, long paths),
         Install-DeltaRuntime preserving .env and uploads, the database
         preflight decisions (Keep/Recreate/Blocked/Cancel), early
         preflight, Complete-DatabaseSetup dispatch, activation
         verification, recovery guidance, and automatic restore only while
         the database is unchanged.
      H. Static wiring: orchestration order, no hard-coded schema gate left.

    -LiveDatabase additionally runs against a REAL PostgreSQL + PostGIS (for
    a disposable test machine - never production): creates scratch
    databases only (delta_mig_test_*), migrates a real -FromArtifact schema
    to a real -ToArtifact schema, injects a failure into the last step to
    prove the whole chain rolls back, proves a backup restores, and drops
    every scratch database afterwards.

    Exits 0 if every case passes, 1 otherwise - same contract as the other
    tools\test-delta-*.ps1 suites.

.PARAMETER ArtifactPath
    Official dts_binary.zip files or extracted dts_shared_binary
    directories to run section A against.

.EXAMPLE
    .\tools\test-delta-database-migration.ps1 -ArtifactPath C:\staging\v0.2.3\dts_binary.zip, C:\staging\v0.3.3\dts_binary.zip

.EXAMPLE
    .\tools\test-delta-database-migration.ps1 -LiveDatabase -PostgresBinDirectory 'C:\Program Files\PostgreSQL\17\bin' `
        -PostgresPassword (Read-Host -AsSecureString) -FromArtifact C:\a\0.2.3.zip -ToArtifact C:\a\0.3.3.zip
#>

[CmdletBinding()]
param(
    [string[]]$ArtifactPath = @(),
    [switch]$LiveDatabase,
    [string]$PostgresBinDirectory,
    [string]$PostgresHost = 'localhost',
    [string]$PostgresPort = '5432',
    [string]$PostgresUser = 'postgres',
    [SecureString]$PostgresPassword,
    [string]$FromArtifact,
    [string]$ToArtifact
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Script:ProjectRoot = if ($PSScriptRoot) { Split-Path -Path $PSScriptRoot -Parent } else { (Get-Location).Path }
$Script:RepoRoot = $Script:ProjectRoot
. (Join-Path -Path $Script:RepoRoot -ChildPath 'lib\DeltaInstaller.Common.ps1')
. (Join-Path -Path $Script:RepoRoot -ChildPath 'lib\DeltaRuntimeArtifact.ps1')
. (Join-Path -Path $Script:RepoRoot -ChildPath 'lib\DeltaDatabaseMigration.ps1')

$Script:RealPgCommand = ${function:Invoke-DeltaPgCommand}

$Script:Passes   = 0
$Script:Failures = 0

function Assert-True {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][bool]$Condition, [string]$Detail)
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
    param([Parameter(Mandatory)][string]$Name, [AllowNull()]$Expected, [AllowNull()]$Actual)
    Assert-True -Name $Name -Condition ("$Expected" -eq "$Actual") -Detail "Expected '$Expected' but got '$Actual'."
}

function Assert-Throws {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Action, [string]$MessagePattern)
    $threw = $false; $message = $null
    try { & $Action } catch { $threw = $true; $message = $_.Exception.Message }
    $ok = $threw -and (-not $MessagePattern -or $message -match $MessagePattern)
    Assert-True -Name $Name -Condition $ok -Detail $(if (-not $threw) { 'Did not throw.' } else { "Message: $message" })
}

function Import-FunctionFromScript {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$FunctionName)
    $errors = $null; $tokens = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors) { throw "$Path failed to parse: $(($errors | ForEach-Object { $_.Message }) -join '; ')" }
    $definition = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $FunctionName }, $true) | Select-Object -First 1
    if (-not $definition) { throw "$FunctionName was not found in $Path." }
    return $definition.Extent.Text
}

$Script:Sandbox = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "delta-migration-test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
New-Item -ItemType Directory -Path $Script:Sandbox -Force | Out-Null
$Script:Secret = ConvertTo-SecureString -String 'test-only-not-a-secret' -AsPlainText -Force

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

function Write-TextFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $dir = Split-Path -Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-SeedSql {
    param([Parameter(Mandatory)][string]$Version, [ValidateSet('v03', 'v02')][string]$Layout = 'v03')
    if ($Layout -eq 'v02') {
        return @"
CREATE TABLE public.dts_system_info (
    id uuid NOT NULL,
    db_version_no text,
    created_at timestamp without time zone,
    version_no text NOT NULL,
    updated_at timestamp without time zone
);

INSERT INTO public.dts_system_info VALUES ('73f0defb-4eba-4398-84b3-5e6737fec2b7', NULL, '2026-05-06 15:14:48.195087', '$Version', NULL);
"@
    }
    return @"
CREATE TABLE public.dts_system_info (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    version_no text NOT NULL,
    created_at timestamp without time zone,
    updated_at timestamp without time zone
);

INSERT INTO public.dts_system_info VALUES ('73f0defb-4eba-4398-84b3-5e6737fec2b7', '$Version', '2026-09-15 16:01:28.401496', NULL);
"@
}

function Get-ChainBlock {
    param([Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$File)
    $var = 'is_version_' + $From.Replace('.', '_')
    return @"

-- ================================
-- Upgrade from $From
-- ================================
SELECT (version_no='$From') AS $var FROM dts_system_info LIMIT 1 \gset
\if :$var
    \echo Upgrading from $From...
    \ir $File
\endif
"@
}

function New-ArtifactFixture {
    <#
      A synthetic runtime artifact. $Steps: @(@{ From; To; File }) in chain
      order. -SkipFile / -StepText / -ChainText / -SeedText override pieces
      to break exactly one rule at a time.
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Seed,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Steps,
        [string]$PackageVersion,
        [string]$SeedLayout = 'v03',
        [string[]]$SkipFile = @(),
        [hashtable]$StepText = @{},
        [string]$ChainText,
        [string]$SeedText
    )
    $root = Join-Path -Path $Script:Sandbox -ChildPath "fixture-$Name"
    $db = Join-Path -Path $root -ChildPath 'dts_database'
    New-Item -ItemType Directory -Path $db -Force | Out-Null
    $pkg = if ($PackageVersion) { $PackageVersion } else { $Seed }
    Write-TextFile -Path (Join-Path $root 'package.json') -Text "{ `"name`": `"delta`", `"version`": `"$pkg`" }"
    Write-TextFile -Path (Join-Path $db 'dts_db_schema.sql') -Text $(if ($PSBoundParameters.ContainsKey('SeedText')) { $SeedText } else { Get-SeedSql -Version $Seed -Layout $SeedLayout })

    $chain = "\encoding UTF8`nSHOW client_encoding;`n`n\echo Checking current database version...`n"
    foreach ($s in $Steps) {
        $chain += Get-ChainBlock -From $s.From -File $s.File
        if ($SkipFile -contains $s.File) { continue }
        $text = if ($StepText.ContainsKey($s.File)) { $StepText[$s.File] } else { "ALTER TABLE x ADD COLUMN y int;`nUPDATE dts_system_info`nSET version_no = '$($s.To)',`nupdated_at = NOW();`n" }
        Write-TextFile -Path (Join-Path $db $s.File) -Text $text
    }
    Write-TextFile -Path (Join-Path $db 'upgrade_database.sql') -Text $(if ($PSBoundParameters.ContainsKey('ChainText')) { $ChainText } else { $chain })
    return $root
}

$Script:OfficialChain = @(
    @{ From = '0.1.1'; To = '0.1.3'; File = 'upgrade_from_0.1.2_to_0.1.3.sql' }
    @{ From = '0.1.3'; To = '0.2.0'; File = 'upgrade_from_0.1.3_to_0.2.0.sql' }
    @{ From = '0.2.0'; To = '0.2.1'; File = 'upgrade_from_0.2.0_to_0.2.1.sql' }
    @{ From = '0.2.1'; To = '0.2.2'; File = 'upgrade_from_0.2.1_to_0.2.2.sql' }
    @{ From = '0.2.2'; To = '0.2.3'; File = 'upgrade_from_0.2.2_to_0.2.3.sql' }
    @{ From = '0.2.3'; To = '0.3.0'; File = 'upgrade_from_0.2.3_to_0.3.0.sql' }
    @{ From = '0.3.0'; To = '0.3.1'; File = 'upgrade_from_0.3.0_to_0.3.1.sql' }
    @{ From = '0.3.1'; To = '0.3.3'; File = 'upgrade_from_0.3.1_to_0.3.3.sql' }
)

function Expand-ArtifactForTest {
    <# A zip becomes a directory holding only package.json + dts_database\ (all the contract needs). #>
    param([Parameter(Mandatory)][string]$Path)
    if (Test-Path -LiteralPath $Path -PathType Container) { return $Path }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $dest = Join-Path -Path $Script:Sandbox -ChildPath ("artifact-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
    try {
        foreach ($e in $zip.Entries) {
            if ($e.FullName -match '^dts_shared_binary/(package\.json|dts_database/[^/]+)$') {
                $target = Join-Path -Path $dest -ChildPath ($Matches[1].Replace('/', '\'))
                $dir = Split-Path -Path $target -Parent
                if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($e, $target, $true)
            }
        }
    }
    finally { $zip.Dispose() }
    return $dest
}

try {

# ---------------------------------------------------------------------------
# A. Real artifacts
# ---------------------------------------------------------------------------

$artifactDirs = @()
# powershell -File passes "a,b" as one string - accept both forms.
foreach ($p in @($ArtifactPath | ForEach-Object { $_ -split ',' } | Where-Object { $_.Trim() })) { $artifactDirs += Expand-ArtifactForTest -Path $p.Trim() }
$workingTreeArtifact = Join-Path -Path $Script:RepoRoot -ChildPath 'dts_shared_binary'
if (Test-Path -LiteralPath (Join-Path $workingTreeArtifact 'dts_database')) { $artifactDirs += $workingTreeArtifact }

# What the official releases are known to declare (verified against the
# GitHub release assets). Anything else is checked generically.
$known = @{
    '0.2.3' = @{ Target = '0.2.3'; From = '0.1.1,0.1.3,0.2.0,0.2.1,0.2.2' }
    '0.3.1' = @{ Target = '0.3.1'; From = '0.1.1,0.1.3,0.2.0,0.2.1,0.2.2,0.2.3,0.3.0' }
    '0.3.2' = @{ Target = '0.3.1'; From = '0.1.1,0.1.3,0.2.0,0.2.1,0.2.2,0.2.3,0.3.0' }
    '0.3.3' = @{ Target = '0.3.3'; From = '0.1.1,0.1.3,0.2.0,0.2.1,0.2.2,0.2.3,0.3.0,0.3.1' }
}

if ($artifactDirs.Count -eq 0) {
    Microsoft.PowerShell.Utility\Write-Host '[SKIP] A. no real artifact available (pass -ArtifactPath)' -ForegroundColor Yellow
}
foreach ($dir in $artifactDirs) {
    $c = Get-DeltaArtifactSchemaContract -RuntimeDirectory $dir
    $label = "A. artifact $($c.PackageVersion)"
    Assert-True -Name "$label contract is valid" -Condition $c.IsValid -Detail (($c.Errors) -join '; ')
    if (-not $c.IsValid) { continue }
    Assert-Equal -Name "$label target = dts_db_schema.sql seed" -Expected $c.SeedSchemaVersion -Actual $c.TargetSchemaVersion
    if ($known.ContainsKey($c.PackageVersion)) {
        Assert-Equal -Name "$label target schema" -Expected $known[$c.PackageVersion].Target -Actual $c.TargetSchemaVersion
        Assert-Equal -Name "$label migrates from" -Expected $known[$c.PackageVersion].From -Actual (@($c.UpgradableVersions) -join ',')
    }
    foreach ($from in $c.UpgradableVersions) {
        $plan = Resolve-DeltaSchemaMigrationPlan -Contract $c -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion $from
        Assert-True -Name "$label $from -> $($c.TargetSchemaVersion) is a complete migration" -Condition ($plan.Action -eq 'Migrate' -and @($plan.Steps)[-1].ToVersion -eq $c.TargetSchemaVersion)
    }
    $current = Resolve-DeltaSchemaMigrationPlan -Contract $c -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion $c.TargetSchemaVersion
    Assert-Equal -Name "$label database at target is Current" -Expected 'Current' -Actual $current.Action
    $newer = Resolve-DeltaSchemaMigrationPlan -Contract $c -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '9.9.9'
    Assert-Equal -Name "$label newer database is refused (Newer)" -Expected 'Newer' -Actual $newer.Reason
    $fresh = Resolve-DeltaSchemaMigrationPlan -Contract $c -DatabaseExists $false
    Assert-Equal -Name "$label no database -> Initialize" -Expected 'Initialize' -Actual $fresh.Action

    if ($c.PackageVersion -eq '0.3.3') {
        $legacy023 = Resolve-DeltaSchemaMigrationPlan -Contract $c -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.2.3'
        Assert-Equal -Name 'A. 0.3.3 artifact: legacy 0.2.3 database -> Migrate' -Expected 'Migrate' -Actual $legacy023.Action
        Assert-Equal -Name 'A. 0.3.3 artifact: legacy upgrade path is 0.2.3 -> 0.3.0 -> 0.3.1 -> 0.3.3' -Expected '0.3.0,0.3.1,0.3.3' -Actual ((@($legacy023.Steps) | ForEach-Object { $_.ToVersion }) -join ',')
        Assert-Equal -Name 'A. 0.3.3 artifact: legacy upgrade path uses the artifact''s own step files' -Expected 'upgrade_from_0.2.3_to_0.3.0.sql,upgrade_from_0.3.0_to_0.3.1.sql,upgrade_from_0.3.1_to_0.3.3.sql' -Actual ((@($legacy023.Steps) | ForEach-Object { $_.File }) -join ',')
    }
    if ($c.PackageVersion -eq '0.2.3') {
        $down = Resolve-DeltaSchemaMigrationPlan -Contract $c -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.3.3'
        Assert-Equal -Name 'A. 0.2.3 artifact against a 0.3.3 database is refused (no schema downgrade, no older code on newer schema)' -Expected 'Newer' -Actual $down.Reason
    }
    if ($c.PackageVersion -eq '0.3.2') {
        Assert-True -Name 'A. 0.3.2: package version is NOT used as the schema version' -Condition ($c.TargetSchemaVersion -eq '0.3.1' -and $c.PackageVersion -eq '0.3.2')
    }
}

# ---------------------------------------------------------------------------
# B. Contract fail-closed rules
# ---------------------------------------------------------------------------

$good = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name good -Seed '0.3.3' -Steps $Script:OfficialChain)
Assert-True  -Name 'B. well-formed synthetic artifact is valid' -Condition $good.IsValid -Detail (($good.Errors) -join '; ')
Assert-Equal -Name 'B. target comes from the seed' -Expected '0.3.3' -Actual $good.TargetSchemaVersion
Assert-Equal -Name 'B. eight upgrade blocks parsed, in file order' -Expected '0.1.1,0.1.3,0.2.0,0.2.1,0.2.2,0.2.3,0.3.0,0.3.1' -Actual (@($good.UpgradableVersions) -join ',')
Assert-Equal -Name 'B. 0.1.1 block lands on 0.1.3 (target read from the step file, not its name)' -Expected '0.1.3' -Actual @($good.Steps)[0].ToVersion
Assert-True  -Name 'B. fingerprint is a SHA-256' -Condition ($good.Fingerprint -match '^[0-9A-F]{64}$')

$v02 = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name v02layout -Seed '0.2.3' -SeedLayout v02 -Steps @($Script:OfficialChain[0..4]))
Assert-True  -Name 'B. 0.2.x column order (version_no 4th) is read by column name' -Condition ($v02.IsValid -and $v02.TargetSchemaVersion -eq '0.2.3') -Detail (($v02.Errors) -join '; ')

$mismatch = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name pkgdiff -Seed '0.3.1' -PackageVersion '0.3.2' -Steps @($Script:OfficialChain[0..6]))
Assert-True  -Name 'B. package 0.3.2 with schema 0.3.1: target is 0.3.1' -Condition ($mismatch.IsValid -and $mismatch.TargetSchemaVersion -eq '0.3.1' -and $mismatch.PackageVersion -eq '0.3.2')

$f = New-ArtifactFixture -Name nochain -Seed '0.3.3' -Steps $Script:OfficialChain
Remove-Item -LiteralPath (Join-Path $f 'dts_database\upgrade_database.sql')
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory $f
Assert-True -Name 'B. missing upgrade_database.sql -> invalid' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'upgrade_database\.sql does not exist')

$f = New-ArtifactFixture -Name noseed -Seed '0.3.3' -Steps $Script:OfficialChain
Remove-Item -LiteralPath (Join-Path $f 'dts_database\dts_db_schema.sql')
Assert-True -Name 'B. missing dts_db_schema.sql -> invalid' -Condition (-not (Get-DeltaArtifactSchemaContract -RuntimeDirectory $f).IsValid)

Assert-True -Name 'B. missing dts_database directory -> invalid' -Condition (-not (Get-DeltaArtifactSchemaContract -RuntimeDirectory (Join-Path $Script:Sandbox 'nothing-here')).IsValid)

$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name missingstep -Seed '0.3.3' -Steps $Script:OfficialChain -SkipFile 'upgrade_from_0.3.0_to_0.3.1.sql')
Assert-True -Name 'B. referenced step file missing -> invalid' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'referenced but missing')

$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name noset -Seed '0.3.3' -Steps $Script:OfficialChain -StepText @{ 'upgrade_from_0.3.1_to_0.3.3.sql' = 'SELECT 1;' })
Assert-True -Name 'B. step that never sets version_no -> invalid' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'does not set version_no')

$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name twosets -Seed '0.3.3' -Steps $Script:OfficialChain -StepText @{ 'upgrade_from_0.3.1_to_0.3.3.sql' = "UPDATE dts_system_info SET version_no = '0.3.2';`nUPDATE dts_system_info SET version_no = '0.3.3';" })
Assert-True -Name 'B. step setting two different versions -> invalid (ambiguous)' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'several values')

$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name meta -Seed '0.3.3' -Steps $Script:OfficialChain -StepText @{ 'upgrade_from_0.3.1_to_0.3.3.sql' = "\ir ../../evil.sql`nUPDATE dts_system_info SET version_no = '0.3.3';" })
Assert-True -Name 'B. psql meta-command inside a step file -> invalid' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'meta-commands')

$back = @($Script:OfficialChain[0..6]) + @(@{ From = '0.3.1'; To = '0.3.0'; File = 'upgrade_from_0.3.1_back.sql' })
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name backward -Seed '0.3.1' -Steps $back)
Assert-True -Name 'B. step going backwards -> invalid (never downgrade a schema)' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'not forward')

$dup = @($Script:OfficialChain) + @(@{ From = '0.2.3'; To = '0.3.3'; File = 'upgrade_dup.sql' })
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name duplicate -Seed '0.3.3' -Steps $dup)
Assert-True -Name 'B. two blocks for the same version -> invalid (ambiguous)' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'more than one upgrade block')

$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name gap -Seed '0.3.3' -Steps @($Script:OfficialChain[0..6]))
Assert-True -Name 'B. chain ending at 0.3.1 with seed 0.3.3 -> invalid (incomplete chain)' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'chain is incomplete')

$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name beyond -Seed '0.3.1' -Steps $Script:OfficialChain)
Assert-True -Name 'B. chain going beyond the seed -> invalid' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'beyond the seeded schema')

$orderBroken = @($Script:OfficialChain[0..5]) + @($Script:OfficialChain[7]) + @($Script:OfficialChain[6])
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name order -Seed '0.3.3' -Steps $orderBroken)
Assert-True -Name 'B. blocks out of order (psql would stop at 0.3.1) -> invalid' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'chain is incomplete')

$chain = (Get-Content -Raw (Join-Path (New-ArtifactFixture -Name src1 -Seed '0.3.3' -Steps $Script:OfficialChain) 'dts_database\upgrade_database.sql')) + "`nDROP TABLE important;`n"
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name unknownstmt -Seed '0.3.3' -Steps $Script:OfficialChain -ChainText $chain)
Assert-True -Name 'B. unrecognized statement in upgrade_database.sql -> invalid' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'unrecognized statement')

$chain = "SELECT (version_no='0.3.1') AS is_a FROM dts_system_info LIMIT 1 \gset`n\if :is_b`n    \ir upgrade_from_0.3.1_to_0.3.3.sql`n\endif`n"
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name wrongvar -Seed '0.3.3' -Steps @($Script:OfficialChain[7]) -ChainText $chain)
Assert-True -Name 'B. \if testing a different variable than the SELECT -> invalid' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'does not test the version')

$chain = "SELECT (version_no='0.3.1') AS is_a FROM dts_system_info LIMIT 1 \gset`n\if :is_a`n    \ir ..\outside.sql`n\endif`n"
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name traversal -Seed '0.3.3' -Steps @($Script:OfficialChain[7]) -ChainText $chain)
Assert-True -Name 'B. \ir outside dts_database -> invalid' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'not a plain step file name')

$chain = "SELECT (version_no='0.3.1') AS is_a FROM dts_system_info LIMIT 1 \gset`n\if :is_a`n    \ir upgrade_from_0.3.1_to_0.3.3.sql`n"
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name unclosed -Seed '0.3.3' -Steps @($Script:OfficialChain[7]) -ChainText $chain)
Assert-True -Name 'B. unclosed \if -> invalid' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'never closed')

$twoInserts = (Get-SeedSql -Version '0.3.3') + "`nINSERT INTO public.dts_system_info VALUES ('x', '0.3.1', NULL, NULL);`n"
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name twoseed -Seed '0.3.3' -Steps $Script:OfficialChain -SeedText $twoInserts)
Assert-True -Name 'B. two seed rows -> invalid (ambiguous target)' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'exactly one INSERT')

$copySeed = (Get-SeedSql -Version '0.3.3') -replace "INSERT INTO[^\n]*", "COPY public.dts_system_info (id, version_no, created_at, updated_at) FROM stdin;"
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name copyseed -Seed '0.3.3' -Steps $Script:OfficialChain -SeedText $copySeed)
Assert-True -Name 'B. COPY-format seed -> invalid (not guessed)' -Condition (-not $c.IsValid)

$badSeed = Get-SeedSql -Version 'latest'
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name badseed -Seed '0.3.3' -Steps $Script:OfficialChain -SeedText $badSeed)
Assert-True -Name 'B. seed version that is not a schema version -> invalid' -Condition (-not $c.IsValid)

$freshOnly = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name freshonly -Seed '0.1.0' -Steps @() -ChainText "\echo nothing to upgrade`n")
Assert-True -Name 'B. artifact with no migrations is valid for fresh installs' -Condition ($freshOnly.IsValid -and @($freshOnly.Steps).Count -eq 0)

Assert-Equal -Name 'B. value list parser handles escaped quotes' -Expected "it's" -Actual (ConvertFrom-DeltaSqlValueList -Text "'it''s', NULL, 3")[0]
Assert-True  -Name 'B. value list parser rejects expressions' -Condition ($null -eq (ConvertFrom-DeltaSqlValueList -Text "'a', now()"))

# ---------------------------------------------------------------------------
# C. Plan decision table
# ---------------------------------------------------------------------------

$planCases = @(
    @{ Name = 'no database';               Exists = $false; Init = $false; Ver = $null;    Action = 'Initialize'; Reason = $null }
    @{ Name = 'at target';                 Exists = $true;  Init = $true;  Ver = '0.3.3';  Action = 'Current';    Reason = $null }
    @{ Name = '0.2.3 (legacy)';            Exists = $true;  Init = $true;  Ver = '0.2.3';  Action = 'Migrate';    Reason = $null }
    @{ Name = '0.1.1 (oldest)';            Exists = $true;  Init = $true;  Ver = '0.1.1';  Action = 'Migrate';    Reason = $null }
    @{ Name = '0.3.1';                     Exists = $true;  Init = $true;  Ver = '0.3.1';  Action = 'Migrate';    Reason = $null }
    @{ Name = 'newer 0.4.0';               Exists = $true;  Init = $true;  Ver = '0.4.0';  Action = 'Blocked';    Reason = 'Newer' }
    @{ Name = 'unknown 0.1.2';             Exists = $true;  Init = $true;  Ver = '0.1.2';  Action = 'Blocked';    Reason = 'Unknown' }
    @{ Name = 'unknown 0.3.2 (no block)';  Exists = $true;  Init = $true;  Ver = '0.3.2';  Action = 'Blocked';    Reason = 'Unknown' }
    @{ Name = 'uninitialized';             Exists = $true;  Init = $false; Ver = $null;    Action = 'Blocked';    Reason = 'Uninitialized' }
    @{ Name = 'unreadable';                Exists = $true;  Init = $true;  Ver = '<2 rows>'; Action = 'Blocked';  Reason = 'Unreadable' }
    @{ Name = 'empty version';             Exists = $true;  Init = $true;  Ver = '';       Action = 'Blocked';    Reason = 'Unreadable' }
)
foreach ($pc in $planCases) {
    $p = Resolve-DeltaSchemaMigrationPlan -Contract $good -DatabaseExists $pc.Exists -DatabaseInitialized $pc.Init -CurrentVersion $pc.Ver
    Assert-Equal -Name "C. $($pc.Name) -> $($pc.Action)" -Expected $pc.Action -Actual $p.Action
    Assert-Equal -Name "C. $($pc.Name) -> reason $($pc.Reason)" -Expected $pc.Reason -Actual $p.Reason
}
$p = Resolve-DeltaSchemaMigrationPlan -Contract $good -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.1.1'
Assert-Equal -Name 'C. 0.1.1 cascades through all eight blocks, like psql' -Expected 8 -Actual @($p.Steps).Count
$p = Resolve-DeltaSchemaMigrationPlan -Contract $good -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion ' 0.3.1 '
Assert-Equal -Name 'C. surrounding whitespace in version_no is tolerated' -Expected 'Migrate' -Actual $p.Action
$invalid = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name invalidplan -Seed '0.3.3' -Steps @($Script:OfficialChain[0..6]))
$p = Resolve-DeltaSchemaMigrationPlan -Contract $invalid -DatabaseExists $false
Assert-Equal -Name 'C. invalid contract blocks even a fresh install' -Expected 'InvalidContract' -Actual $p.Reason
$p = Resolve-DeltaSchemaMigrationPlan -Contract $good -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.4.0'
Assert-True -Name 'C. newer message explains "never downgrades"' -Condition ($p.Message -match 'never downgrades')

# ---------------------------------------------------------------------------
# Fake PostgreSQL (sections D-G)
# ---------------------------------------------------------------------------

$Script:FakeDb = $null
$Script:PgCalls = New-Object System.Collections.Generic.List[object]
$Script:VerifyScriptText = $null

function Reset-FakeDb {
    param([string]$Version = '0.2.3', [bool]$Exists = $true, [bool]$Initialized = $true, [int]$Rows = 1)
    $Script:FakeDb = @{
        Reachable = $true; Exists = $Exists; Initialized = $Initialized; Version = $Version; Rows = $Rows
        SizeBytes = 10MB; Migration = 'Success'; Target = '0.3.3'
        DumpFails = $false; DumpEmpty = $false; ListFails = $false; ListIncomplete = $false
    }
    $Script:PgCalls.Clear()
    $Script:VerifyScriptText = $null
}

function Invoke-DeltaPgCommand {
    param([string]$FilePath, [string[]]$Arguments, [SecureString]$Password)
    $Script:PgCalls.Add([pscustomobject]@{ Exe = (Split-Path -Path $FilePath -Leaf); Arguments = $Arguments })
    $db = $Script:FakeDb
    $ok = { param($lines) [pscustomobject]@{ ExitCode = 0; Output = @($lines) } }
    switch (Split-Path -Path $FilePath -Leaf) {
        'psql.exe' {
            if (-not $db.Reachable) { return [pscustomobject]@{ ExitCode = 2; Output = @('psql: error: connection to server failed: Connection refused') } }
            $ci = [array]::IndexOf($Arguments, '-c')
            if ($ci -ge 0) {
                $sql = $Arguments[$ci + 1]
                if ($sql -match 'pg_database_size') { return (& $ok @("$($db.SizeBytes)")) }
                if ($sql -match 'FROM pg_database WHERE') { return (& $ok @($(if ($db.Exists) { '1' } else { '' }))) }
                if ($sql -match 'to_regclass') { return (& $ok @($(if ($db.Initialized) { 't' } else { 'f' }))) }
                if ($sql -match 'SELECT version_no') { return (& $ok @(1..$db.Rows | ForEach-Object { $db.Version })) }
                return [pscustomobject]@{ ExitCode = 1; Output = @("unexpected query: $sql") }
            }
            if ($Arguments -contains '--single-transaction') {
                $files = @(for ($i = 0; $i -lt $Arguments.Count; $i++) { if ($Arguments[$i] -eq '-f') { $Arguments[$i + 1] } })
                if ($files.Count -ge 2 -and (Test-Path -LiteralPath $files[-1])) { $Script:VerifyScriptText = Get-Content -LiteralPath $files[-1] -Raw }
                switch ($db.Migration) {
                    'Success'      { $db.Version = $db.Target; return (& $ok @('Upgrading...')) }
                    'SqlError'     { return [pscustomobject]@{ ExitCode = 3; Output = @('psql:upgrade_from_0.3.0_to_0.3.1.sql:12: ERROR:  relation "x" does not exist') } }
                    'WrongLanding' { return [pscustomobject]@{ ExitCode = 3; Output = @('ERROR:  DELTA migration verification failed: expected exactly one dts_system_info row at 0.3.3, found 1 row(s), version 0.3.1') } }
                    'Partial'      { $db.Version = '0.3.0'; return [pscustomobject]@{ ExitCode = 3; Output = @('ERROR: server closed the connection unexpectedly') } }
                }
            }
            return [pscustomobject]@{ ExitCode = 1; Output = @('unexpected psql call') }
        }
        'pg_dump.exe' {
            if ($db.DumpFails) { return [pscustomobject]@{ ExitCode = 1; Output = @('pg_dump: error: query failed') } }
            $fi = [array]::IndexOf($Arguments, '--file')
            $target = $Arguments[$fi + 1]
            if ($db.DumpEmpty) { [System.IO.File]::WriteAllBytes($target, [byte[]]@()) }
            else { [System.IO.File]::WriteAllText($target, "PGDMP fake archive $($db.Version)") }
            return (& $ok @())
        }
        'pg_restore.exe' {
            if ($db.ListFails) { return [pscustomobject]@{ ExitCode = 1; Output = @('pg_restore: error: input file does not appear to be a valid archive') } }
            $lines = @(';', '; Archive created at 2026-01-01', '2591; 1259 16400 TABLE public dts_system_info postgres')
            if (-not $db.ListIncomplete) { $lines += '5012; 0 16400 TABLE DATA public dts_system_info postgres' }
            return (& $ok $lines)
        }
    }
    return [pscustomobject]@{ ExitCode = 1; Output = @("unexpected executable $FilePath") }
}

$Script:FakeBin = Join-Path -Path $Script:Sandbox -ChildPath 'pgbin'
New-Item -ItemType Directory -Path $Script:FakeBin -Force | Out-Null
foreach ($exe in 'psql.exe', 'pg_dump.exe', 'pg_restore.exe') { Write-TextFile -Path (Join-Path $Script:FakeBin $exe) -Text '' }
$conn = New-DeltaPgConnection -BinDirectory $Script:FakeBin -PostgresHost 'localhost' -Port '5432' -Username 'postgres' -Password $Script:Secret

# ---------------------------------------------------------------------------
# D. Invoke-DeltaSchemaMigration
# ---------------------------------------------------------------------------

$legacyPlan = Resolve-DeltaSchemaMigrationPlan -Contract $good -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.2.3'

Reset-FakeDb -Version '0.2.3'
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $good -Plan $legacyPlan
$run = @($Script:PgCalls | Where-Object { $_.Arguments -contains '--single-transaction' })
Assert-True  -Name 'D. success: migrated and verified at 0.3.3' -Condition ($r.Succeeded -and $r.VersionAfter -eq '0.3.3' -and $r.DatabaseChanged)
Assert-Equal -Name 'D. exactly one psql run for the whole chain' -Expected 1 -Actual $run.Count
Assert-True  -Name 'D. the run uses ON_ERROR_STOP and --single-transaction' -Condition ($run[0].Arguments -contains 'ON_ERROR_STOP=on')
$fileArgs = @(for ($i = 0; $i -lt $run[0].Arguments.Count; $i++) { if ($run[0].Arguments[$i] -eq '-f') { $run[0].Arguments[$i + 1] } })
Assert-Equal -Name 'D. the artifact''s own upgrade_database.sql runs first' -Expected $good.ChainScriptPath -Actual $fileArgs[0]
Assert-True  -Name 'D. the verification script runs last, inside the same transaction' -Condition ($fileArgs.Count -eq 2 -and $fileArgs[1] -like '*delta-migration-verify-*.sql')
Assert-True  -Name 'D. verification raises unless exactly one row is at the target' -Condition ($Script:VerifyScriptText -match 'RAISE EXCEPTION' -and $Script:VerifyScriptText -match "'0\.3\.3'" -and $Script:VerifyScriptText -match 'row_count <> 1')
Assert-True  -Name 'D. the temporary verification script is removed' -Condition (-not (Test-Path -LiteralPath $fileArgs[1]))

Reset-FakeDb -Version '0.2.3'; $Script:FakeDb.Migration = 'SqlError'
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $good -Plan $legacyPlan
Assert-True -Name 'D. SQL error: not succeeded, rolled back, database verified unchanged' -Condition (-not $r.Succeeded -and -not $r.DatabaseChanged -and $r.VersionAfter -eq '0.2.3')
Assert-True -Name 'D. SQL error: psql output is returned for the operator' -Condition ((@($r.Output) -join ' ') -match 'relation "x" does not exist')

Reset-FakeDb -Version '0.2.3'; $Script:FakeDb.Migration = 'WrongLanding'
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $good -Plan $legacyPlan
Assert-True -Name 'D. chain landing on the wrong version: verification fails, nothing committed' -Condition (-not $r.Succeeded -and -not $r.DatabaseChanged)

Reset-FakeDb -Version '0.2.3'; $Script:FakeDb.Migration = 'Partial'
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $good -Plan $legacyPlan
Assert-True -Name 'D. a changed version after a failure is reported as DatabaseChanged' -Condition (-not $r.Succeeded -and $r.DatabaseChanged)

Reset-FakeDb -Version '0.3.1'
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $good -Plan $legacyPlan
Assert-True -Name 'D. database moved since planning: refused without running anything' -Condition (-not $r.Succeeded -and @($Script:PgCalls | Where-Object { $_.Arguments -contains '--single-transaction' }).Count -eq 0)

Assert-Throws -Name 'D. only a Migrate plan can be executed' -Action { Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $good -Plan ([pscustomobject]@{ Action = 'Current' }) }
Assert-Throws -Name 'D. verification script refuses a non-version target' -Action { New-DeltaMigrationVerificationScript -TargetVersion "0.3.3'; DROP TABLE x; --" }

Reset-FakeDb -Version '0.2.3' -Rows 2
$s = Get-DeltaDatabaseSchemaState -Connection $conn -DatabaseName 'delta_db'
Assert-Equal -Name 'D. two dts_system_info rows are reported, not guessed' -Expected '<2 rows>' -Actual $s.Version
Reset-FakeDb; $Script:FakeDb.Reachable = $false
$s = Get-DeltaDatabaseSchemaState -Connection $conn -DatabaseName 'delta_db'
Assert-True -Name 'D. unreachable server: Reachable false with the psql error' -Condition (-not $s.Reachable -and $s.Error -match 'Connection refused')

# ---------------------------------------------------------------------------
# E. Backup-DeltaDatabase
# ---------------------------------------------------------------------------

$dumpDir = Join-Path $Script:Sandbox 'dumps'
Reset-FakeDb -Version '0.2.3'
$b = Backup-DeltaDatabase -Connection $conn -DatabaseName 'delta_db' -DestinationFile (Join-Path $dumpDir 'ok.dump')
Assert-True  -Name 'E. verified backup succeeds' -Condition ($b.Succeeded -and $b.Sha256 -match '^[0-9A-F]{64}$' -and $b.SizeBytes -gt 0)
Assert-Equal -Name 'E. backup records the schema it was taken at' -Expected '0.2.3' -Actual $b.SchemaVersion
Assert-True  -Name 'E. backup is custom format and read back with pg_restore --list' -Condition (@($Script:PgCalls | Where-Object { $_.Exe -eq 'pg_dump.exe' -and $_.Arguments -contains '--format=custom' }).Count -eq 1 -and @($Script:PgCalls | Where-Object { $_.Exe -eq 'pg_restore.exe' -and $_.Arguments -contains '--list' }).Count -eq 1)

Reset-FakeDb; $Script:FakeDb.DumpFails = $true
$b = Backup-DeltaDatabase -Connection $conn -DatabaseName 'delta_db' -DestinationFile (Join-Path $dumpDir 'fail.dump')
Assert-True -Name 'E. pg_dump failure -> not succeeded, no file left' -Condition (-not $b.Succeeded -and $b.Error -match 'pg_dump failed' -and -not (Test-Path (Join-Path $dumpDir 'fail.dump')))

Reset-FakeDb; $Script:FakeDb.DumpEmpty = $true
$b = Backup-DeltaDatabase -Connection $conn -DatabaseName 'delta_db' -DestinationFile (Join-Path $dumpDir 'empty.dump')
Assert-True -Name 'E. empty dump -> not succeeded' -Condition (-not $b.Succeeded -and $b.Error -match 'missing or empty')

Reset-FakeDb; $Script:FakeDb.ListFails = $true
$b = Backup-DeltaDatabase -Connection $conn -DatabaseName 'delta_db' -DestinationFile (Join-Path $dumpDir 'unreadable.dump')
Assert-True -Name 'E. archive pg_restore cannot read -> not succeeded' -Condition (-not $b.Succeeded -and $b.Error -match 'could not be read back')

Reset-FakeDb; $Script:FakeDb.ListIncomplete = $true
$b = Backup-DeltaDatabase -Connection $conn -DatabaseName 'delta_db' -DestinationFile (Join-Path $dumpDir 'incomplete.dump')
Assert-True -Name 'E. archive without dts_system_info data -> not succeeded' -Condition (-not $b.Succeeded -and $b.Error -match 'not a complete DELTA database backup')

Reset-FakeDb; $Script:FakeDb.SizeBytes = 1PB
$b = Backup-DeltaDatabase -Connection $conn -DatabaseName 'delta_db' -DestinationFile (Join-Path $dumpDir 'huge.dump')
Assert-True -Name 'E. not enough disk space -> refused before pg_dump runs' -Condition (-not $b.Succeeded -and $b.Error -match 'Not enough free disk space' -and @($Script:PgCalls | Where-Object { $_.Exe -eq 'pg_dump.exe' }).Count -eq 0)

# ---------------------------------------------------------------------------
# F. upgrade_database.ps1 Update-DeltaDatabase
# ---------------------------------------------------------------------------

$upgradePath = Join-Path $Script:RepoRoot 'upgrade_database.ps1'
. ([scriptblock]::Create((Import-FunctionFromScript -Path $upgradePath -FunctionName 'Get-DeltaOutputTail')))
. ([scriptblock]::Create((Import-FunctionFromScript -Path $upgradePath -FunctionName 'Update-DeltaDatabase')))
function Get-PostgresBinDirectory { return $Script:FakeBin }
function Write-Host { param([Parameter(Position = 0)]$Object, $ForegroundColor, [switch]$NoNewline) $Script:Console.Add("$Object") }
$Script:Console = New-Object System.Collections.Generic.List[string]
$Script:DeltaRuntimeRoot = Split-Path -Path $good.DatabaseDirectory -Parent
$upd = { param($extra) $a = @{ PostgresHost = 'localhost'; Port = '5432'; Username = 'postgres'; Password = $Script:Secret; DatabaseName = 'delta_db' }; if ($extra) { foreach ($k in $extra.Keys) { $a[$k] = $extra[$k] } }; Update-DeltaDatabase @a }

Reset-FakeDb -Version '0.3.3'; $Script:Console.Clear()
& $upd
Assert-True -Name 'F. database at the artifact target: already current, nothing run' -Condition (($Script:Console -join ' ') -match 'Database already current' -and @($Script:PgCalls | Where-Object { $_.Arguments -contains '--single-transaction' }).Count -eq 0)

Reset-FakeDb -Version '0.2.3'; $Script:Console.Clear()
& $upd @{ ExpectedFromVersion = '0.2.3'; ExpectedTargetVersion = '0.3.3' }
Assert-True -Name 'F. 0.2.3 -> 0.3.3 migrates (the old installer said "already current" here)' -Condition (($Script:Console -join ' ') -match 'Database migrated successfully' -and $Script:FakeDb.Version -eq '0.3.3')
Assert-True -Name 'F. every step of the path is shown' -Condition (($Script:Console -join ' ') -match '0\.2\.3 -> 0\.3\.0' -and ($Script:Console -join ' ') -match '0\.3\.1 -> 0\.3\.3')

Reset-FakeDb -Version '0.4.0'
Assert-Throws -Name 'F. newer database refused, nothing run' -Action { & $upd } -MessagePattern 'NEWER than this artifact'
Assert-True   -Name 'F. newer database: no migration attempted' -Condition (@($Script:PgCalls | Where-Object { $_.Arguments -contains '--single-transaction' }).Count -eq 0)

Reset-FakeDb -Version '0.1.2'
Assert-Throws -Name 'F. unknown version refused with what it can migrate from' -Action { & $upd } -MessagePattern 'no migration from schema 0\.1\.2'

Reset-FakeDb -Exists $false
Assert-Throws -Name 'F. missing database refused (init_db.ps1 first)' -Action { & $upd } -MessagePattern 'does not exist'

Reset-FakeDb -Initialized $false
Assert-Throws -Name 'F. uninitialized database refused' -Action { & $upd } -MessagePattern 'no dts_system_info table'

Reset-FakeDb -Version '0.3.1'
Assert-Throws -Name 'F. database changed since setup''s preflight: refused' -Action { & $upd @{ ExpectedFromVersion = '0.2.3' } } -MessagePattern 'changed after the plan was made'

Reset-FakeDb -Version '0.2.3'
Assert-Throws -Name 'F. deployed artifact target differs from the verified one: refused' -Action { & $upd @{ ExpectedTargetVersion = '0.3.1' } } -MessagePattern 'changed after verification'

Reset-FakeDb -Version '0.2.3'; $Script:FakeDb.Migration = 'SqlError'
Assert-Throws -Name 'F. failed migration reports ROLLED BACK and unchanged' -Action { & $upd } -MessagePattern 'rolled back.*unchanged at schema 0\.2\.3'

Reset-FakeDb -Version '0.2.3'; $Script:FakeDb.Migration = 'Partial'
Assert-Throws -Name 'F. failure with a changed database says restore from backup' -Action { & $upd } -MessagePattern 'Restore the database from the backup'

$Script:DeltaRuntimeRoot = Split-Path -Path $invalid.DatabaseDirectory -Parent
Reset-FakeDb -Version '0.2.3'
Assert-Throws -Name 'F. invalid artifact contract: refused before touching the database' -Action { & $upd } -MessagePattern 'does not carry a valid database migration contract'
Assert-Equal  -Name 'F. invalid contract: zero database calls' -Expected 0 -Actual $Script:PgCalls.Count

# ---------------------------------------------------------------------------
# G. setup.ps1 deployment safety
# ---------------------------------------------------------------------------

$setupPath = Join-Path $Script:RepoRoot 'setup.ps1'
foreach ($fn in 'New-DeltaDeploymentState', 'Get-DeltaDeployedRuntimeVersion', 'Assert-DeltaStagedArtifactContract',
                'Assert-DeltaDeployedArtifactMatchesStaged', 'Invoke-DeltaEarlyDatabasePreflight', 'Resolve-DeltaDatabasePlan',
                'Invoke-DeltaRobocopy', 'Get-DeltaRuntimeBackupExclusions', 'Get-DeltaRuntimeRestoreExclusions', 'Format-DeltaRobocopyExclusions', 'Restore-DeltaServiceLaunchMode', 'Backup-DeltaRuntimeFiles', 'Restore-DeltaRuntimeFiles',
                'Get-DeltaStartCommandText', 'Get-DeltaFullRollbackCommands', 'New-DeltaDeploymentBackup',
                'Confirm-DeltaDeploymentActivated', 'Get-DeltaRecoveryGuidance', 'Invoke-DeltaFailureRecovery',
                'Complete-DatabaseSetup', 'Invoke-DeltaDatabaseUpgrade', 'Install-DeltaRuntime') {
    . ([scriptblock]::Create((Import-FunctionFromScript -Path $setupPath -FunctionName $fn)))
}

function Show-Section { param($Title, $Subtitle) $Script:Console.Add("== $Title") }
function Test-IsAdministrator { return $true }
function Test-DeltaServiceInstalled { return $Script:FakeServiceInstalled }
function Get-CachedPostgresSuperuserPassword { return $Script:Secret }
function Get-DeltaUpgradeDatabaseUrlComponents { return $Script:FakeUrlComponents }
function Read-DeltaDatabaseName { param($DefaultName) $Script:Prompts.Add('DatabaseName'); return 'delta_db' }
function Read-DeltaExistingDatabaseChoice { param($DatabaseName) $Script:Prompts.Add('ExistingChoice'); return $Script:FakeExistingChoice }
function Confirm-DeltaDatabaseRecreate { param($DatabaseName) $Script:Prompts.Add('RecreateConfirm'); return $Script:FakeRecreateConfirm }
function Find-PostgresInstallation { return [pscustomobject]@{ Found = $true; PsqlPath = (Join-Path $Script:FakeBin 'psql.exe') } }
function Stop-DeltaWindowsService { $Script:StopCalls++; return $true }
function Stop-RunningDeltaInstance { param($DeltaRuntimeRoot) $Script:StopCalls++ }
$Script:StopCalls = 0
$Script:FakeServiceInstalled = $false
$Script:FakeUrlComponents = $null
$Script:FakeExistingChoice = 'Upgrade'
$Script:FakeRecreateConfirm = $true
$Script:Prompts = New-Object System.Collections.Generic.List[string]
$Script:PostgresHost = 'localhost'; $Script:PostgresPort = '5432'; $Script:PostgresSuperuser = 'postgres'
$Script:DeltaInstallerVersion = '1.0.14'
$Script:DeltaServiceName = 'DeltaApp'
$Script:DefaultDeltaDatabaseName = 'delta_db'
$Script:DeltaDeploymentLifecycle = 'Upgrade'
$Script:DeltaSkipManagedInstanceRestart = $false
$Script:PostgresReuseMode = $false

function New-FakeAppRoot {
    param([Parameter(Mandatory)][string]$Name, [string]$Version = '0.2.3', [switch]$LongPaths)
    $root = Join-Path $Script:Sandbox $Name
    Write-TextFile -Path (Join-Path $root 'package.json') -Text "{ `"version`": `"$Version`" }"
    Write-TextFile -Path (Join-Path $root 'build\server\index.js') -Text "old server $Version"
    Write-TextFile -Path (Join-Path $root '.env') -Text "DATABASE_URL=postgresql://postgres:x@localhost:5432/delta_db`nPORT=3000`n"
    Write-TextFile -Path (Join-Path $root 'uploads\report.pdf') -Text 'operator upload'
    Write-TextFile -Path (Join-Path $root 'logs\delta.log') -Text 'old log'
    if (-not $LongPaths) { return $root }
    # node_modules paths beyond MAX_PATH - Copy-Item in PS 5.1 cannot copy these, robocopy can.
    $deep = Join-Path $root ('node_modules\' + ((1..9 | ForEach-Object { 'very-long-package-directory-name-' + $_ }) -join '\'))
    $longFile = "\\?\$deep\index.js"
    [System.IO.Directory]::CreateDirectory("\\?\$deep") | Out-Null
    [System.IO.File]::WriteAllText($longFile, 'module.exports = 1;')
    return $root
}

# G1. Runtime backup / restore with real robocopy
$app = New-FakeAppRoot -Name 'app-g1' -LongPaths
$bk = Join-Path $Script:Sandbox 'app-g1-backups\runtime'
Backup-DeltaRuntimeFiles -AppRoot $app -Destination $bk
Assert-True -Name 'G1. runtime backup holds application files, node_modules (beyond MAX_PATH) and .env' -Condition ((Test-Path (Join-Path $bk 'build\server\index.js')) -and (Test-Path (Join-Path $bk '.env')) -and [System.IO.File]::Exists("\\?\$bk\node_modules\" + ((1..9 | ForEach-Object { 'very-long-package-directory-name-' + $_ }) -join '\') + '\index.js'))
Assert-True -Name 'G1. runtime backup excludes uploads\ and logs\' -Condition (-not (Test-Path (Join-Path $bk 'uploads')) -and -not (Test-Path (Join-Path $bk 'logs')))

# simulate the new deployment, then a failure: new files, a removed file, new uploads during the run
Write-TextFile -Path (Join-Path $app 'build\server\index.js') -Text 'NEW server 0.3.3'
Write-TextFile -Path (Join-Path $app 'package.json') -Text '{ "version": "0.3.3" }'
Write-TextFile -Path (Join-Path $app 'build\server\new-chunk.js') -Text 'new'
Write-TextFile -Path (Join-Path $app 'uploads\during-run.pdf') -Text 'uploaded meanwhile'
Restore-DeltaRuntimeFiles -BackupPath $bk -AppRoot $app
Assert-Equal -Name 'G1. restore puts the previous application files back' -Expected 'old server 0.2.3' -Actual (Get-Content (Join-Path $app 'build\server\index.js') -Raw)
Assert-Equal -Name 'G1. restore puts the previous package.json back' -Expected '0.2.3' -Actual (Get-DeltaRuntimeLocalVersion -RuntimeDirectory $app)
Assert-True  -Name 'G1. restore removes files the failed deployment added' -Condition (-not (Test-Path (Join-Path $app 'build\server\new-chunk.js')))
Assert-True  -Name 'G1. restore keeps every upload, including ones added during the run' -Condition ((Test-Path (Join-Path $app 'uploads\report.pdf')) -and (Test-Path (Join-Path $app 'uploads\during-run.pdf')))
Assert-True  -Name 'G1. restore keeps logs\' -Condition (Test-Path (Join-Path $app 'logs\delta.log'))
Assert-True  -Name 'G1. restore keeps .env' -Condition ((Get-Content (Join-Path $app '.env') -Raw) -match 'PORT=3000')
# G1b. launch mode follows the BACKUP (legacy -> service rollback)
$Script:Uninstalls = 0
function Uninstall-DeltaWindowsService { param($AppRoot) $Script:Uninstalls++; $Script:FakeServiceInstalled = $false; return $true }
$appS = New-FakeAppRoot -Name 'app-g1b'
$bkS = Join-Path $Script:Sandbox 'app-g1b-backups\runtime'
Backup-DeltaRuntimeFiles -AppRoot $appS -Destination $bkS                      # legacy: no service\ yet
Write-TextFile -Path (Join-Path $appS 'service\DeltaApp.exe') -Text 'winsw'    # the update registers the service
Write-TextFile -Path (Join-Path $appS 'service\DeltaApp.xml') -Text '<service new-runtime/>'
Write-TextFile -Path (Join-Path $appS 'build\server\index.js') -Text 'NEW server 0.3.3'
Restore-DeltaRuntimeFiles -BackupPath $bkS -AppRoot $appS
Assert-True  -Name 'G1b. the file mirror never deletes service\ on its own' -Condition (Test-Path (Join-Path $appS 'service\DeltaApp.exe'))
Assert-Equal -Name 'G1b. ... while the application files are restored' -Expected 'old server 0.2.3' -Actual (Get-Content (Join-Path $appS 'build\server\index.js') -Raw)
$Script:FakeServiceInstalled = $true
$mode = Restore-DeltaServiceLaunchMode -BackupPath $bkS -AppRoot $appS
Assert-True  -Name 'G1b. legacy backup: the service this run registered is unregistered and its files removed' -Condition ($mode -eq 'Legacy' -and $Script:Uninstalls -eq 1 -and -not (Test-Path (Join-Path $appS 'service')))

$appT = New-FakeAppRoot -Name 'app-g1c'
Write-TextFile -Path (Join-Path $appT 'service\DeltaApp.exe') -Text 'winsw'
Write-TextFile -Path (Join-Path $appT 'service\DeltaApp.xml') -Text '<service old-runtime/>'
$bkT = Join-Path $Script:Sandbox 'app-g1c-backups\runtime'
Backup-DeltaRuntimeFiles -AppRoot $appT -Destination $bkT
Assert-True  -Name 'G1b. a service-managed deployment''s service\ IS part of the runtime backup' -Condition (Test-Path (Join-Path $bkT 'service\DeltaApp.xml'))
Write-TextFile -Path (Join-Path $appT 'service\DeltaApp.xml') -Text '<service new-runtime/>'
$Script:FakeServiceInstalled = $true; $Script:Uninstalls = 0
Restore-DeltaRuntimeFiles -BackupPath $bkT -AppRoot $appT
$mode = Restore-DeltaServiceLaunchMode -BackupPath $bkT -AppRoot $appT
Assert-True  -Name 'G1b. service backup: the previous service definition is restored, registration kept' -Condition ($mode -eq 'Service' -and $Script:Uninstalls -eq 0 -and (Get-Content (Join-Path $appT 'service\DeltaApp.xml') -Raw) -eq '<service old-runtime/>')
$Script:FakeServiceInstalled = $false

$stL = New-DeltaDeploymentState; $stL.RuntimeBackup = $bkS
$cmdL = (Get-DeltaFullRollbackCommands -State $stL -AppRoot $appS -ServiceInstalled $true) -join "`n"
Assert-True  -Name 'G1b. printed rollback (legacy origin): remove the service, then start.bat' -Condition ($cmdL -match 'sc\.exe delete DeltaApp' -and $cmdL -match 'start\.bat' -and $cmdL -notmatch 'Start-Service')
$stS = New-DeltaDeploymentState; $stS.RuntimeBackup = $bkT
$cmdS = (Get-DeltaFullRollbackCommands -State $stS -AppRoot $appT -ServiceInstalled $true) -join "`n"
Assert-True  -Name 'G1b. printed rollback (service origin): restore service\, then Start-Service' -Condition ($cmdS -match 'runtime\\service' -and $cmdS -match 'Start-Service -Name DeltaApp' -and $cmdS -notmatch 'sc\.exe delete')
Assert-Throws -Name 'G1. a backup that cannot be written fails loudly' -Action { Backup-DeltaRuntimeFiles -AppRoot (Join-Path $Script:Sandbox 'no-such-app') -Destination (Join-Path $Script:Sandbox 'x\runtime') }

# G2. Install-DeltaRuntime preserves .env and uploads (unchanged v1.0.13 behaviour, now asserted)
$src = Join-Path $Script:Sandbox 'artifact-g2'
Write-TextFile -Path (Join-Path $src 'package.json') -Text '{ "version": "0.3.3" }'
Write-TextFile -Path (Join-Path $src 'build\server\index.js') -Text 'NEW server 0.3.3'
Write-TextFile -Path (Join-Path $src '.env') -Text 'ARTIFACT_DEV_ENV=1'
Write-TextFile -Path (Join-Path $src 'start.sh') -Text '#!/bin/sh'
Write-TextFile -Path (Join-Path $src 'dts_database\dts_db_schema.sql') -Text (Get-SeedSql -Version '0.3.3')
$app2 = New-FakeAppRoot -Name 'app-g2'
$Script:DeltaRuntimeSourceDirectory = $src
$Script:DeltaRuntimeRoot = $app2
$Script:DeltaDeploymentState = New-DeltaDeploymentState
Install-DeltaRuntime
Assert-Equal -Name 'G2. deployment replaces application files' -Expected 'NEW server 0.3.3' -Actual (Get-Content (Join-Path $app2 'build\server\index.js') -Raw)
Assert-True  -Name 'G2. deployment keeps the operator .env (not the artifact''s)' -Condition ((Get-Content (Join-Path $app2 '.env') -Raw) -match 'PORT=3000' -and (Get-Content (Join-Path $app2 '.env') -Raw) -notmatch 'ARTIFACT_DEV_ENV')
Assert-True  -Name 'G2. deployment keeps uploads and logs' -Condition ((Test-Path (Join-Path $app2 'uploads\report.pdf')) -and (Test-Path (Join-Path $app2 'logs\delta.log')))
Assert-True  -Name 'G2. deployment strips *.sh' -Condition (-not (Test-Path (Join-Path $app2 'start.sh')))
Assert-True  -Name 'G2. deployment is recorded as FilesReplaced' -Condition $Script:DeltaDeploymentState.FilesReplaced

# G3. Resolve-DeltaDatabasePlan
$Script:DeltaArtifactContract = $good
$Script:DeltaRuntimeRoot = New-FakeAppRoot -Name 'app-g3'
function New-DeltaDeploymentBackup { param($Connection) $Script:BackupCalls++ }
$resetPlan = { $Script:DeltaDatabasePlan = $null; $Script:DeltaDatabaseDecision = $null; $Script:DeltaDatabaseName = $null; $Script:BackupCalls = 0; $Script:Prompts.Clear(); $Script:DeltaDeploymentState = New-DeltaDeploymentState }

& $resetPlan; Reset-FakeDb -Version '0.2.3'; $Script:PostgresReuseMode = $true; $Script:FakeUrlComponents = [pscustomobject]@{ DatabaseName = 'delta_db' }
Resolve-DeltaDatabasePlan
Assert-True  -Name 'G3. reuse + existing 0.2.3 database: Upgrade/Migrate decided with no prompt' -Condition ($Script:DeltaDatabaseDecision -eq 'Upgrade' -and $Script:DeltaDatabasePlan.Action -eq 'Migrate' -and $Script:Prompts.Count -eq 0)
Assert-Equal -Name 'G3. backups are taken as part of the preflight' -Expected 1 -Actual $Script:BackupCalls
Assert-Equal -Name 'G3. state records the schema before' -Expected '0.2.3' -Actual $Script:DeltaDeploymentState.DatabaseVersionBefore

& $resetPlan; Reset-FakeDb -Version '0.4.0'
Assert-Throws -Name 'G3. newer database: stops before deployment' -Action { Resolve-DeltaDatabasePlan } -MessagePattern 'No DELTA application files or data were changed'
Assert-Equal  -Name 'G3. newer database: no backup, no plan stored' -Expected '0|' -Actual "$($Script:BackupCalls)|$($Script:DeltaDatabasePlan)"

& $resetPlan; Reset-FakeDb -Version '0.2.3'; $Script:PostgresReuseMode = $false; $Script:FakeUrlComponents = $null; $Script:FakeExistingChoice = 'Keep'
Assert-Throws -Name 'G3. Keep with a 0.2.3 database and a 0.3.3 runtime is refused (mismatched activation)' -Action { Resolve-DeltaDatabasePlan } -MessagePattern 'cannot be kept unchanged'

& $resetPlan; Reset-FakeDb -Version '0.3.3'; $Script:FakeExistingChoice = 'Keep'
Resolve-DeltaDatabasePlan
Assert-True -Name 'G3. Keep is accepted when the database already matches' -Condition ($Script:DeltaDatabaseDecision -eq 'Keep' -and $Script:DeltaDatabasePlan.Action -eq 'Current')

& $resetPlan; Reset-FakeDb -Version '0.4.0'; $Script:FakeExistingChoice = 'Recreate'; $Script:FakeRecreateConfirm = $true
Resolve-DeltaDatabasePlan
Assert-True -Name 'G3. Recreate (typed YES) is allowed even for a newer database, and is backed up first' -Condition ($Script:DeltaDatabasePlan.Action -eq 'Recreate' -and $Script:BackupCalls -eq 1 -and $Script:Prompts -contains 'RecreateConfirm')

& $resetPlan; Reset-FakeDb -Version '0.2.3'; $Script:FakeExistingChoice = 'Recreate'; $Script:FakeRecreateConfirm = $false
Assert-Throws -Name 'G3. Recreate declined: stops, nothing changed' -Action { Resolve-DeltaDatabasePlan } -MessagePattern 'canceled'

& $resetPlan; Reset-FakeDb -Version '0.2.3'; $Script:FakeExistingChoice = 'Cancel'
Assert-Throws -Name 'G3. Cancel stops, nothing changed' -Action { Resolve-DeltaDatabasePlan } -MessagePattern 'No DELTA application files or data were changed'

& $resetPlan; Reset-FakeDb -Exists $false
Resolve-DeltaDatabasePlan
Assert-True -Name 'G3. no database: Initialize, name prompted' -Condition ($Script:DeltaDatabaseDecision -eq 'Initialize' -and $Script:Prompts -contains 'DatabaseName')

& $resetPlan; Reset-FakeDb; $Script:FakeDb.Reachable = $false
Assert-Throws -Name 'G3. unreachable PostgreSQL: stops before deployment' -Action { Resolve-DeltaDatabasePlan } -MessagePattern 'Could not connect'

# G4. New-DeltaDeploymentBackup (real implementation, fake pg tools, real robocopy)
. ([scriptblock]::Create((Import-FunctionFromScript -Path $setupPath -FunctionName 'New-DeltaDeploymentBackup')))
$Script:DeltaRuntimeRoot = New-FakeAppRoot -Name 'app-g4'
$Script:DeltaDeploymentState = New-DeltaDeploymentState
$Script:DeltaDatabaseName = 'delta_db'
$Script:DeltaDatabasePlan = $legacyPlan
Reset-FakeDb -Version '0.2.3'
New-DeltaDeploymentBackup -Connection $conn
$st = $Script:DeltaDeploymentState
Assert-True -Name 'G4. backup directory is <AppRoot>-backups\<timestamp>' -Condition ($st.BackupDirectory -like "$($Script:DeltaRuntimeRoot)-backups\*")
Assert-True -Name 'G4. verified runtime copy and database dump both recorded' -Condition ($st.RuntimeBackup -and (Test-Path (Join-Path $st.RuntimeBackup 'package.json')) -and $st.DatabaseBackup.Succeeded)
$recovery = Get-Content (Join-Path $st.BackupDirectory 'RECOVERY.txt') -Raw
Assert-True -Name 'G4. RECOVERY.txt holds database AND file restore commands' -Condition ($recovery -match 'pg_restore\.exe' -and $recovery -match '--clean --if-exists --create' -and $recovery -match 'robocopy' -and $recovery -match 'never the files alone')
Assert-True -Name 'G4. RECOVERY.txt never contains the password' -Condition ($recovery -notmatch 'test-only-not-a-secret')

$Script:DeltaDeploymentState = New-DeltaDeploymentState
Reset-FakeDb -Version '0.2.3'; $Script:FakeDb.DumpFails = $true
Assert-Throws -Name 'G4. database backup failure stops the deployment' -Action { New-DeltaDeploymentBackup -Connection $conn } -MessagePattern '(?s)database backup failed.*No DELTA application files or data were changed'

$Script:DeltaRuntimeRoot = Join-Path $Script:Sandbox 'app-g4-fresh'
$Script:DeltaDeploymentState = New-DeltaDeploymentState
$Script:DeltaDatabasePlan = [pscustomobject]@{ Action = 'Initialize' }
$Script:Console.Clear()
New-DeltaDeploymentBackup -Connection $conn
Assert-True -Name 'G4. fresh install with no database: no backup needed' -Condition (-not $Script:DeltaDeploymentState.BackupDirectory -and ($Script:Console -join ' ') -match 'no backup needed')

# G5. Complete-DatabaseSetup dispatch
$Script:DbCalls = New-Object System.Collections.Generic.List[string]
function Invoke-DeltaDatabaseInit { param($DatabaseName, $SuperuserPassword) $Script:DbCalls.Add('Init') }
function Invoke-DeltaDatabaseUpgrade { param($DatabaseName, $SuperuserPassword, [switch]$FollowingInitialization) $Script:DbCalls.Add($(if ($FollowingInitialization) { 'Check' } else { 'Upgrade' })) }
function Remove-DeltaDatabase { param($DatabaseName, $SuperuserPassword) $Script:DbCalls.Add('Drop') }
function New-DatabaseUrl { param($PostgresHost, $Port, $Username, $Password, $DatabaseName) return 'postgresql://x' }
function New-DeltaEnvironmentFile { param($DatabaseUrl, [switch]$ForceRegenerateFromTemplate) $Script:DbCalls.Add('Env') }
function Resolve-DeltaDatabasePlan { $Script:DbCalls.Add('LatePlan') }

$fixtureRoot = Split-Path -Path $good.DatabaseDirectory -Parent
$Script:DeltaRuntimeRoot = $fixtureRoot
$Script:DeltaArtifactContract = $good
$Script:DeltaDatabaseName = 'delta_db'
$Script:DeltaDatabasePlan = $legacyPlan
$Script:DeltaDeploymentState = New-DeltaDeploymentState
foreach ($case in @(
        @{ Decision = 'Initialize'; Expected = 'Init,Check,Env' }
        @{ Decision = 'Upgrade';    Expected = 'Upgrade,Env' }
        @{ Decision = 'Recreate';   Expected = 'Drop,Init,Check,Env' }
        @{ Decision = 'Keep';       Expected = 'Env' })) {
    $Script:DbCalls.Clear(); $Script:DeltaDatabaseDecision = $case.Decision
    Complete-DatabaseSetup
    Assert-Equal -Name "G5. $($case.Decision) carries out exactly: $($case.Expected)" -Expected $case.Expected -Actual ($Script:DbCalls -join ',')
}
Assert-True -Name 'G5. no prompt is left in the database stage' -Condition (-not ($Script:DbCalls -contains 'LatePlan') -and $Script:Prompts.Count -ge 0)

$tampered = New-ArtifactFixture -Name tampered -Seed '0.3.3' -Steps $Script:OfficialChain -StepText @{ 'upgrade_from_0.3.1_to_0.3.3.sql' = "DROP TABLE hazard;`nUPDATE dts_system_info SET version_no = '0.3.3';" }
$Script:DeltaRuntimeRoot = $tampered
$Script:DbCalls.Clear(); $Script:DeltaDatabaseDecision = 'Upgrade'
Assert-Throws -Name 'G5. deployed SQL differing from the verified staged artifact: refused' -Action { Complete-DatabaseSetup } -MessagePattern 'does not match the verified staged artifact'
Assert-Equal  -Name 'G5. ... before any database call' -Expected '' -Actual ($Script:DbCalls -join ',')

# G6. Invoke-DeltaDatabaseUpgrade records whether the database changed
. ([scriptblock]::Create((Import-FunctionFromScript -Path $setupPath -FunctionName 'Invoke-DeltaDatabaseUpgrade')))
$fakeRoot = Join-Path $Script:Sandbox 'fake-installer'
Write-TextFile -Path (Join-Path $fakeRoot 'upgrade_database.ps1') -Text "param(`$PostgresHost,`$Port,`$Username,`$Password,`$DatabaseName,`$AppRoot,`$ExpectedFromVersion,`$ExpectedTargetVersion)`n`$global:DeltaTestUpgradeArgs = @{ From = `$ExpectedFromVersion; Target = `$ExpectedTargetVersion }`n& `$global:DeltaTestUpgradeHook`nexit `$global:DeltaTestUpgradeExit`n"
$savedRoot = $Script:ProjectRoot
$Script:ProjectRoot = $fakeRoot
$Script:DeltaRuntimeRoot = $fixtureRoot
$Script:DeltaDatabasePlan = $legacyPlan

$Script:DeltaDeploymentState = New-DeltaDeploymentState
Reset-FakeDb -Version '0.2.3'
$fdb = $Script:FakeDb; $global:DeltaTestUpgradeHook = { $fdb.Version = '0.3.3' }.GetNewClosure(); $global:DeltaTestUpgradeExit = 0
Invoke-DeltaDatabaseUpgrade -DatabaseName 'delta_db' -SuperuserPassword $Script:Secret
Assert-True -Name 'G6. successful migration: DatabaseChanged, schema after recorded' -Condition ($Script:DeltaDeploymentState.DatabaseChanged -and $Script:DeltaDeploymentState.DatabaseVersionAfter -eq '0.3.3' -and $Script:DeltaDeploymentState.DatabaseMutationStarted)
Assert-True -Name 'G6. the verified plan is handed to upgrade_database.ps1' -Condition ($global:DeltaTestUpgradeArgs.From -eq '0.2.3' -and $global:DeltaTestUpgradeArgs.Target -eq '0.3.3')

$Script:DeltaDeploymentState = New-DeltaDeploymentState
Reset-FakeDb -Version '0.2.3'
$global:DeltaTestUpgradeHook = { }; $global:DeltaTestUpgradeExit = 1
Assert-Throws -Name 'G6. failed migration stops setup' -Action { Invoke-DeltaDatabaseUpgrade -DatabaseName 'delta_db' -SuperuserPassword $Script:Secret }
Assert-True   -Name 'G6. failed + rolled back: DatabaseChanged stays false (re-read, not assumed)' -Condition ($Script:DeltaDeploymentState.DatabaseMutationStarted -and -not $Script:DeltaDeploymentState.DatabaseChanged)

$Script:DeltaDeploymentState = New-DeltaDeploymentState
Reset-FakeDb -Version '0.2.3'
$fdb = $Script:FakeDb; $global:DeltaTestUpgradeHook = { $fdb.Version = '0.3.0' }.GetNewClosure(); $global:DeltaTestUpgradeExit = 1
Assert-Throws -Name 'G6. failed with a moved version stops setup' -Action { Invoke-DeltaDatabaseUpgrade -DatabaseName 'delta_db' -SuperuserPassword $Script:Secret }
Assert-True   -Name 'G6. failed + version moved: DatabaseChanged true' -Condition $Script:DeltaDeploymentState.DatabaseChanged

$Script:DeltaDeploymentState = New-DeltaDeploymentState
Reset-FakeDb -Version '0.3.3'
$global:DeltaTestUpgradeHook = { }; $global:DeltaTestUpgradeExit = 0
Invoke-DeltaDatabaseUpgrade -DatabaseName 'delta_db' -SuperuserPassword $Script:Secret -FollowingInitialization
Assert-True -Name 'G6. after initialization the check expects the target, and nothing counts as migrated' -Condition ($global:DeltaTestUpgradeArgs.From -eq '0.3.3' -and -not $Script:DeltaDeploymentState.DatabaseMutationStarted)
$Script:ProjectRoot = $savedRoot

# G7. Confirm-DeltaDeploymentActivated
$Script:DeltaRuntimeRoot = $fixtureRoot
$Script:DeltaArtifactContract = $good
$Script:DeltaDatabaseName = 'delta_db'
$Script:DeltaSkipManagedInstanceRestart = $false
$Script:DeltaDeploymentState = New-DeltaDeploymentState
Reset-FakeDb -Version '0.3.3'
Confirm-DeltaDeploymentActivated
Assert-True -Name 'G7. matching runtime + schema: activated and verified' -Condition ($Script:DeltaDeploymentState.Activated -and $Script:DeltaDeploymentState.DatabaseVersionAfter -eq '0.3.3')

$Script:DeltaDeploymentState = New-DeltaDeploymentState
Reset-FakeDb -Version '0.2.3'
Assert-Throws -Name 'G7. database not at the runtime''s schema: not activated' -Action { Confirm-DeltaDeploymentActivated } -MessagePattern 'requires 0\.3\.3'
Assert-True   -Name 'G7. ... and not marked Activated' -Condition (-not $Script:DeltaDeploymentState.Activated)

$Script:DeltaRuntimeRoot = $tampered
Reset-FakeDb -Version '0.3.3'
Assert-Throws -Name 'G7. deployed runtime is not the verified artifact: not activated' -Action { Confirm-DeltaDeploymentActivated } -MessagePattern 'is not the verified artifact'

$Script:DeltaRuntimeRoot = $fixtureRoot
$Script:FakeServiceInstalled = $true
function Get-Service { param($Name, $ErrorAction) [pscustomobject]@{ Status = 'Stopped' } }
Assert-Throws -Name 'G7. service-managed and the service is not running: not activated' -Action { Confirm-DeltaDeploymentActivated } -MessagePattern 'service is not running'
Remove-Item function:\Get-Service
$Script:FakeServiceInstalled = $false

$Script:DeltaSkipManagedInstanceRestart = $true
$Script:DeltaDeploymentState = New-DeltaDeploymentState; $Script:DeltaDeploymentState.DatabaseChanged = $true
Assert-Throws -Name 'G7. old instance left running on a MIGRATED database is a failure, not success' -Action { Confirm-DeltaDeploymentActivated } -MessagePattern 'previous version running against the new schema'
$Script:DeltaDeploymentState = New-DeltaDeploymentState
Confirm-DeltaDeploymentActivated
Assert-True -Name 'G7. old instance left running, database unchanged: pending, not activated' -Condition (-not $Script:DeltaDeploymentState.Activated)
$Script:DeltaSkipManagedInstanceRestart = $false

# G8. Early (read-only) preflight
. ([scriptblock]::Create((Import-FunctionFromScript -Path $setupPath -FunctionName 'Invoke-DeltaEarlyDatabasePreflight')))
$Script:DeltaArtifactContract = $good
$Script:DeltaRuntimeRoot = New-FakeAppRoot -Name 'app-g8'
$Script:DeltaDeploymentState = New-DeltaDeploymentState
Reset-FakeDb -Version '0.4.0'
Assert-Throws -Name 'G8. newer database stops BEFORE DELTA is stopped' -Action { Invoke-DeltaEarlyDatabasePreflight } -MessagePattern 'DELTA was not stopped'
Assert-True   -Name 'G8. early preflight is read-only (queries only)' -Condition (@($Script:PgCalls | Where-Object { -not ($_.Arguments -contains '-c') }).Count -eq 0)
Assert-Equal  -Name 'G8. records the deployed runtime version' -Expected '0.2.3' -Actual $Script:DeltaDeploymentState.DeployedVersionBefore
Reset-FakeDb -Version '0.2.3'; $Script:Console.Clear()
Invoke-DeltaEarlyDatabasePreflight
Assert-True -Name 'G8. legacy 0.2.3: early preflight passes with the migration path' -Condition (($Script:Console -join ' ') -match 'Migration path: 0\.2\.3 -> 0\.3\.0 -> 0\.3\.1 -> 0\.3\.3')
Reset-FakeDb; $Script:FakeDb.Reachable = $false
Invoke-DeltaEarlyDatabasePreflight
Assert-True -Name 'G8. unreachable database: deferred to the authoritative preflight, not fatal' -Condition $true
$Script:DeltaRuntimeRoot = Join-Path $Script:Sandbox 'app-g8-none'
Invoke-DeltaEarlyDatabasePreflight
Assert-True -Name 'G8. no existing deployment: nothing to check' -Condition $true

# G9. Recovery guidance and automatic restore
$app9 = New-FakeAppRoot -Name 'app-g9'
$bk9 = Join-Path $Script:Sandbox 'app-g9-backups\stamp\runtime'
Backup-DeltaRuntimeFiles -AppRoot $app9 -Destination $bk9
$Script:DeltaRuntimeRoot = $app9

$guide = { param($st) (Get-DeltaRecoveryGuidance -State $st -AppRoot $app9 -ServiceInstalled $true -BinDirectory 'C:\PG\bin') -join "`n" }

$st = New-DeltaDeploymentState; $st.ArtifactStaged = $true; $st.ArtifactVersion = '0.3.3'; $st.AppWasRunning = $true
$text = & $guide $st
Assert-True -Name 'G9. stopped before anything changed: files and database untouched, artifact only staged' -Condition ($text -match 'not changed' -and $text -match 'only STAGED' -and $text -match 'still running')

$st.AppStopped = $true
$text = & $guide $st
Assert-True -Name 'G9. DELTA stopped for the update: says so and how to start it' -Condition ($text -match 'NOT running now' -and $text -match 'Start-Service -Name DeltaApp')

$st = New-DeltaDeploymentState; $st.ArtifactStaged = $true; $st.FilesReplaced = $true; $st.RuntimeBackup = $bk9; $st.DatabaseMutationStarted = $true; $st.DatabaseVersionBefore = '0.2.3'; $st.DatabaseName = 'delta_db'; $st.AppStopped = $true
$text = & $guide $st
Assert-True -Name 'G9. migration rolled back: says the database is verified unchanged' -Condition ($text -match 'ROLLED BACK' -and $text -match 'unchanged at schema 0\.2\.3')
Assert-True -Name 'G9. migration rolled back: restoring the files alone is offered as safe' -Condition ($text -match 'safe - the database is unchanged' -and $text -match 'robocopy')

$st = New-DeltaDeploymentState; $st.ArtifactStaged = $true; $st.FilesReplaced = $true; $st.RuntimeBackup = $bk9; $st.DatabaseMutationStarted = $true
$st.DatabaseChanged = $true; $st.DatabaseVersionBefore = '0.2.3'; $st.DatabaseVersionAfter = '0.3.3'; $st.DatabaseName = 'delta_db'
$st.DatabaseBackup = [pscustomobject]@{ Path = 'C:\DELTA-backups\x\delta_db.dump' }
$text = & $guide $st
Assert-True -Name 'G9. migrated, activation failed: explicitly NOT the files on their own' -Condition ($text -match 'Do NOT restore the previous application files on their own')
Assert-True -Name 'G9. migrated, activation failed: fix-forward first, full rollback = database AND files' -Condition ($text -match 'fix forward' -and $text -match 'database AND files together' -and $text -match 'pg_restore\.exe' -and $text -match 'robocopy')
Assert-True -Name 'G9. printed file restore leaves uploads\, logs\ and service\ in place' -Condition ($text -match '/XD "[^"]*uploads" "[^"]*logs" "[^"]*service"')
Assert-True -Name 'G9. full rollback order: stop, database, files, launch mode, start' -Condition ($text.IndexOf('Stop-Service') -lt $text.IndexOf('pg_restore') -and $text.IndexOf('pg_restore') -lt $text.IndexOf('robocopy') -and $text.IndexOf('robocopy') -lt $text.IndexOf('sc.exe delete') -and $text.IndexOf('sc.exe delete') -lt $text.LastIndexOf('start.bat'))

$st = New-DeltaDeploymentState; $st.ArtifactStaged = $true; $st.Activated = $true; $st.ArtifactVersion = '0.3.3'; $st.DatabaseVersionAfter = '0.3.3'
Assert-True -Name 'G9. failure after activation: reported as active, nothing rolled back' -Condition ((& $guide $st) -match 'already active and verified')

# automatic restore: only while the database is unchanged
Write-TextFile -Path (Join-Path $app9 'build\server\index.js') -Text 'NEW server 0.3.3'
$Script:DeltaDeploymentState = New-DeltaDeploymentState
$Script:DeltaDeploymentState.ArtifactStaged = $true; $Script:DeltaDeploymentState.FilesReplaced = $true; $Script:DeltaDeploymentState.RuntimeBackup = $bk9
Invoke-DeltaFailureRecovery
Assert-True -Name 'G9. DELTA is stopped before the files are restored' -Condition ($Script:StopCalls -ge 1)
Assert-True -Name 'G9. files replaced, database unchanged: previous files restored automatically' -Condition ($Script:DeltaDeploymentState.RestoredLaunchMode -eq 'Legacy' -and $Script:DeltaDeploymentState.RuntimeRestored -and (Get-Content (Join-Path $app9 'build\server\index.js') -Raw) -eq 'old server 0.2.3')

Write-TextFile -Path (Join-Path $app9 'build\server\index.js') -Text 'NEW server 0.3.3'
$Script:DeltaDeploymentState = New-DeltaDeploymentState
$Script:DeltaDeploymentState.ArtifactStaged = $true; $Script:DeltaDeploymentState.FilesReplaced = $true; $Script:DeltaDeploymentState.RuntimeBackup = $bk9; $Script:DeltaDeploymentState.DatabaseChanged = $true
Invoke-DeltaFailureRecovery
Assert-True -Name 'G9. database changed: code is NOT rolled back on its own' -Condition (-not $Script:DeltaDeploymentState.RuntimeRestored -and (Get-Content (Join-Path $app9 'build\server\index.js') -Raw) -eq 'NEW server 0.3.3')

$Script:DeltaDeploymentState = New-DeltaDeploymentState
$Script:DeltaDeploymentState.ArtifactStaged = $true; $Script:DeltaDeploymentState.FilesReplaced = $true; $Script:DeltaDeploymentState.RuntimeBackup = $bk9; $Script:DeltaDeploymentState.Activated = $true
Invoke-DeltaFailureRecovery
Assert-True -Name 'G9. already activated: nothing is restored' -Condition (-not $Script:DeltaDeploymentState.RuntimeRestored)

$Script:DeltaDeploymentState = New-DeltaDeploymentState
$Script:Console.Clear()
Invoke-DeltaFailureRecovery
Assert-Equal -Name 'G9. a failed main-menu action (never reached deployment) prints no recovery text' -Expected 0 -Actual $Script:Console.Count

# G10. Assert-DeltaStagedArtifactContract
. ([scriptblock]::Create((Import-FunctionFromScript -Path $setupPath -FunctionName 'Assert-DeltaStagedArtifactContract')))
$Script:DeltaDeploymentState = New-DeltaDeploymentState
$Script:DeltaRuntimeSourceDirectory = Split-Path -Path $invalid.DatabaseDirectory -Parent
Assert-Throws -Name 'G10. invalid staged artifact: stops with "Nothing on this server has been changed"' -Action { Assert-DeltaStagedArtifactContract } -MessagePattern 'Nothing on this server has been changed'
$Script:DeltaRuntimeSourceDirectory = Split-Path -Path $mismatch.DatabaseDirectory -Parent
$Script:Console.Clear()
Assert-DeltaStagedArtifactContract
Assert-True -Name 'G10. staged artifact is reported as staged, not deployed' -Condition (($Script:Console -join ' ') -match 'staged only - not deployed yet' -and $Script:DeltaDeploymentState.ArtifactStaged)
Assert-True -Name 'G10. package/schema difference is explained' -Condition (($Script:Console -join ' ') -match 'runtime version \(0\.3\.2\) and its schema version \(0\.3\.1\) differ')

# ---------------------------------------------------------------------------
# H. Static wiring
# ---------------------------------------------------------------------------

$setupText = Get-Content -LiteralPath $setupPath -Raw
$errors = $null; $tokens = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($setupPath, [ref]$tokens, [ref]$errors)
$topTry = @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.TryStatementAst] })[-1]
$calls = @($topTry.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
$at = { param($name) [array]::IndexOf($calls, $name) }
$order = @('Update-DeltaRuntimeArtifact', 'Assert-DeltaStagedArtifactContract', 'Resolve-DeltaAppRoot', 'Resolve-NodeJsRuntimePlan',
           'Invoke-DeltaEarlyDatabasePreflight', 'Suspend-DeltaRuntimeForDeployment', 'Install-NodeJs', 'Install-PostGIS',
           'Resolve-DeltaDatabasePlan', 'Install-DeltaRuntime', 'Complete-DatabaseSetup', 'Confirm-DeltaRuntimeStarted',
           'Confirm-DeltaDeploymentActivated', 'Register-DeltaInstallation')
for ($i = 1; $i -lt $order.Count; $i++) {
    Assert-True -Name "H. orchestration: $($order[$i - 1]) before $($order[$i])" -Condition ((& $at $order[$i - 1]) -ge 0 -and (& $at $order[$i - 1]) -lt (& $at $order[$i]))
}
$catchCalls = @($topTry.CatchClauses[0].Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
Assert-True -Name 'H. the top-level catch runs Invoke-DeltaFailureRecovery' -Condition ($catchCalls -contains 'Invoke-DeltaFailureRecovery')

$upgradeText = Get-Content -LiteralPath $upgradePath -Raw
Assert-True -Name 'H. upgrade_database.ps1 no longer hard-codes a schema gate' -Condition ($upgradeText -notmatch "DeltaLatestSupportedSchemaVersion\s*=" -and $upgradeText -notmatch "DeltaUpgradableSchemaVersions\s*=")
Assert-True -Name 'H. upgrade_database.ps1 reads the artifact contract' -Condition ($upgradeText -match 'Get-DeltaArtifactSchemaContract' -and $upgradeText -match 'Invoke-DeltaSchemaMigration')
$initText = Get-Content -LiteralPath (Join-Path $Script:RepoRoot 'init_db.ps1') -Raw
Assert-True -Name 'H. init_db.ps1 validates the contract before createdb and the seed after restore' -Condition ($initText.IndexOf('Get-DeltaArtifactSchemaContract') -lt $initText.IndexOf('& $createdbExe') -and $initText -match 'TargetSchemaVersion')
$libText = Get-Content -LiteralPath (Join-Path $Script:RepoRoot 'lib\DeltaDatabaseMigration.ps1') -Raw
Assert-True -Name 'H. the migration runs as one transaction with ON_ERROR_STOP' -Condition ($libText -match "'--single-transaction'" -and $libText -match "'ON_ERROR_STOP=on'")
$completeText = Import-FunctionFromScript -Path $setupPath -FunctionName 'Complete-DatabaseSetup'
Assert-True -Name 'H. Complete-DatabaseSetup no longer prompts' -Condition ($completeText -notmatch 'Read-Delta(DatabaseName|ExistingDatabaseChoice)\b' -and $completeText -notmatch 'Read-Host')
$buildText = Get-Content -LiteralPath (Join-Path $Script:RepoRoot 'tools\build-release.ps1') -Raw
Assert-True -Name 'H. release build packages lib\ (so lib\DeltaDatabaseMigration.ps1 ships)' -Condition ($buildText -match "'lib'")

# ---------------------------------------------------------------------------
# Live database (opt-in, disposable test machine only)
# ---------------------------------------------------------------------------

if ($LiveDatabase) {
    ${function:Invoke-DeltaPgCommand} = $Script:RealPgCommand
    if (-not $PostgresBinDirectory -or -not $PostgresPassword -or -not $FromArtifact -or -not $ToArtifact) {
        throw '-LiveDatabase needs -PostgresBinDirectory, -PostgresPassword, -FromArtifact and -ToArtifact.'
    }
    $live = New-DeltaPgConnection -BinDirectory $PostgresBinDirectory -PostgresHost $PostgresHost -Port $PostgresPort -Username $PostgresUser -Password $PostgresPassword
    $fromDir = Expand-ArtifactForTest -Path $FromArtifact
    $toDir   = Expand-ArtifactForTest -Path $ToArtifact
    $fromC = Get-DeltaArtifactSchemaContract -RuntimeDirectory $fromDir
    $toC   = Get-DeltaArtifactSchemaContract -RuntimeDirectory $toDir
    $suffix = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $dbMain = "delta_mig_test_$suffix"; $dbRestore = "delta_mig_test_${suffix}_restore"; $dbFresh = "delta_mig_test_${suffix}_fresh"
    $createdb = Join-Path $PostgresBinDirectory 'createdb.exe'
    $dropdb   = Join-Path $PostgresBinDirectory 'dropdb.exe'
    $psql     = Join-Path $PostgresBinDirectory 'psql.exe'
    $base = @('-h', $PostgresHost, '-p', $PostgresPort, '-U', $PostgresUser)
    $q = { param($db, $sql) ((Invoke-DeltaPsqlQuery -Connection $live -DatabaseName $db -Sql $sql).Output -join "`n").Trim() }
    $schemaSignature = "SELECT md5(string_agg(table_name || '.' || column_name || ':' || data_type, ',' ORDER BY table_name, column_name)) FROM information_schema.columns WHERE table_schema = 'public';"
    try {
        foreach ($db in $dbMain, $dbFresh) {
            $r = Invoke-DeltaPgCommand -FilePath $createdb -Password $PostgresPassword -Arguments ($base + @($db))
            Assert-True -Name "L. created scratch database $db" -Condition ($r.ExitCode -eq 0) -Detail ($r.Output -join ' ')
        }
        $r = Invoke-DeltaPgCommand -FilePath $psql -Password $PostgresPassword -Arguments ($base + @('-d', $dbMain, '--set', 'ON_ERROR_STOP=on', '-q', '-f', $fromC.SeedScriptPath))
        Assert-True  -Name "L. $($fromC.PackageVersion) schema restored" -Condition ($r.ExitCode -eq 0) -Detail (($r.Output | Select-Object -Last 5) -join ' ')
        Assert-Equal -Name "L. restored schema is at the $($fromC.PackageVersion) contract target" -Expected $fromC.TargetSchemaVersion -Actual (& $q $dbMain 'SELECT version_no FROM dts_system_info;')
        $null = & $q $dbMain "CREATE TABLE zz_migration_marker (id int PRIMARY KEY, note text); INSERT INTO zz_migration_marker SELECT g, 'row ' || g FROM generate_series(1, 50) g;"
        $markerSql = "SELECT md5(string_agg(id || ':' || note, ',' ORDER BY id)) FROM zz_migration_marker;"
        $markerBefore = & $q $dbMain $markerSql
        $sigBefore = & $q $dbMain $schemaSignature

        # failure injection in the LAST step: everything before it must roll back too
        $broken = Join-Path $Script:Sandbox 'live-broken'
        Copy-Item -LiteralPath $toDir -Destination $broken -Recurse
        $lastStep = @($toC.Steps)[-1]
        [System.IO.File]::AppendAllText((Join-Path $broken "dts_database\$($lastStep.File)"), "`nSELECT delta_injected_failure_does_not_exist();`n")
        $brokenC = Get-DeltaArtifactSchemaContract -RuntimeDirectory $broken
        $plan = Resolve-DeltaSchemaMigrationPlan -Contract $brokenC -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion $fromC.TargetSchemaVersion
        Assert-Equal -Name "L. plan $($fromC.TargetSchemaVersion) -> $($toC.TargetSchemaVersion) is a Migrate" -Expected 'Migrate' -Actual $plan.Action
        $res = Invoke-DeltaSchemaMigration -Connection $live -DatabaseName $dbMain -Contract $brokenC -Plan $plan
        Assert-True  -Name 'L. injected failure in the last step: migration fails' -Condition (-not $res.Succeeded)
        Assert-True  -Name 'L. ... and the WHOLE chain rolled back (version unchanged)' -Condition (-not $res.DatabaseChanged -and (& $q $dbMain 'SELECT version_no FROM dts_system_info;') -eq $fromC.TargetSchemaVersion)
        Assert-Equal -Name 'L. ... schema signature identical to before (earlier steps undone)' -Expected $sigBefore -Actual (& $q $dbMain $schemaSignature)
        Assert-Equal -Name 'L. ... data intact' -Expected $markerBefore -Actual (& $q $dbMain $markerSql)

        $dump = Join-Path $Script:Sandbox "live-$dbMain.dump"
        $b = Backup-DeltaDatabase -Connection $live -DatabaseName $dbMain -DestinationFile $dump
        Assert-True -Name 'L. verified backup of the pre-migration database' -Condition $b.Succeeded -Detail $b.Error

        $plan = Resolve-DeltaSchemaMigrationPlan -Contract $toC -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion $fromC.TargetSchemaVersion
        $res = Invoke-DeltaSchemaMigration -Connection $live -DatabaseName $dbMain -Contract $toC -Plan $plan
        Assert-True  -Name "L. real migration $($fromC.TargetSchemaVersion) -> $($toC.TargetSchemaVersion) succeeds" -Condition $res.Succeeded -Detail ((@($res.Output) | Select-Object -Last 8) -join ' ')
        Assert-Equal -Name 'L. ... lands on the target' -Expected $toC.TargetSchemaVersion -Actual (& $q $dbMain 'SELECT version_no FROM dts_system_info;')
        Assert-Equal -Name 'L. ... operator data preserved' -Expected $markerBefore -Actual (& $q $dbMain $markerSql)
        $again = Resolve-DeltaSchemaMigrationPlan -Contract $toC -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion (& $q $dbMain 'SELECT version_no FROM dts_system_info;')
        Assert-Equal -Name 'L. ... a re-run finds it Current (idempotent)' -Expected 'Current' -Actual $again.Action

        $pgRestore = Join-Path $PostgresBinDirectory 'pg_restore.exe'
        $r = Invoke-DeltaPgCommand -FilePath $createdb -Password $PostgresPassword -Arguments ($base + @($dbRestore))
        $r = Invoke-DeltaPgCommand -FilePath $pgRestore -Password $PostgresPassword -Arguments ($base + @('-d', $dbRestore, '--exit-on-error', $dump))
        Assert-True  -Name 'L. the backup restores' -Condition ($r.ExitCode -eq 0) -Detail (($r.Output | Select-Object -Last 5) -join ' ')
        Assert-Equal -Name 'L. ... to the pre-migration schema' -Expected $fromC.TargetSchemaVersion -Actual (& $q $dbRestore 'SELECT version_no FROM dts_system_info;')
        Assert-Equal -Name 'L. ... with the data' -Expected $markerBefore -Actual (& $q $dbRestore $markerSql)

        $r = Invoke-DeltaPgCommand -FilePath $psql -Password $PostgresPassword -Arguments ($base + @('-d', $dbFresh, '--set', 'ON_ERROR_STOP=on', '-q', '-f', $toC.SeedScriptPath))
        Assert-True  -Name "L. fresh $($toC.PackageVersion) schema restores" -Condition ($r.ExitCode -eq 0)
        $fs = Get-DeltaDatabaseSchemaState -Connection $live -DatabaseName $dbFresh
        Assert-Equal -Name 'L. fresh database is at the contract target' -Expected $toC.TargetSchemaVersion -Actual $fs.Version
        $fp = Resolve-DeltaSchemaMigrationPlan -Contract $toC -DatabaseExists $true -DatabaseInitialized $fs.Initialized -CurrentVersion $fs.Version
        Assert-Equal -Name 'L. fresh database: migration check says Current' -Expected 'Current' -Actual $fp.Action
    }
    finally {
        foreach ($db in $dbMain, $dbRestore, $dbFresh) {
            $null = Invoke-DeltaPgCommand -FilePath $dropdb -Password $PostgresPassword -Arguments ($base + @('--if-exists', $db))
        }
    }
}

}
finally {
    $global:DeltaTestUpgradeHook = $null
    if (Test-Path -LiteralPath $Script:Sandbox) {
        $null = & cmd.exe /c "rmdir /s /q `"$($Script:Sandbox)`"" 2>$null
    }
}

Microsoft.PowerShell.Utility\Write-Host ''
Microsoft.PowerShell.Utility\Write-Host "Passed: $($Script:Passes)  Failed: $($Script:Failures)"
if ($Script:Failures -gt 0) { exit 1 }
exit 0
