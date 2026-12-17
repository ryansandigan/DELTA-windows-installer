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
      P. Post-chain steps (DELTA 0.3.4): accepted after the last chain
         block; rejected before/inside a block, missing, as a path, with
         meta-commands, setting version_no, not ledger-guarded, or reading
         an unknown setting; fingerprint coverage; planner (post-chain-only
         Migrate); ledger state; verification of version AND ledger;
         operator input passed only to the migration run (fake), with the
         REAL Invoke-DeltaPgCommand proven to set PGOPTIONS only for the
         child, escape it, restore it on success/failure/exception and
         redact echoed values; upgrade_database.ps1 prompt/retry/cancel;
         admin create-or-update SQL; setup.ps1 plan, Keep refusal,
         activation check, and the consent-only disabled-account notice.

    -LiveDatabase additionally runs against a REAL PostgreSQL + PostGIS (for
    a disposable test machine - never production): creates scratch
    databases only (<ScratchPrefix>_*, default delta_mig_test_*), migrates a
    real -FromArtifact schema to a real -ToArtifact schema, injects a
    failure into the last step to prove the whole chain rolls back, proves
    a backup restores, and drops every scratch database afterwards. Every
    migration attempt is preceded by a verified Backup-DeltaDatabase.

    When -ToArtifact carries post-chain steps (official DELTA 0.3.4) it also
    proves, live: the unattended upgrade (no input) succeeds, the optional
    legacy sweep skips without a ledger row, the mandatory published-seed
    remediation disables accounts still on a published seed and preserves
    rotated passwords; an INCORRECT supplied value (a fixed test fixture,
    never a guess) still rolls the whole run back; Current with only the
    optional marker absent stays Current; a database at the target with
    the mandatory row missing (post-chain-only migration); the fresh schema
    records its rows and seeds no administrator; the administrator
    create-or-update; and re-run idempotence. The CORRECT former default
    password is never taken from a file or the command line: it is either
    entered by the operator at a masked prompt
    (-PromptLegacySuperAdminPassword) or handed over as a SecureString by an
    interactive caller (-LegacySuperAdminPassword). Without either, the
    correct-value case is reported as SKIP (Not tested), not as passed.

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

.EXAMPLE
    # DELTA 0.3.4 target, disposable delta_syn_* databases, the operator types
    # the former default super-admin password at a masked prompt:
    .\tools\test-delta-database-migration.ps1 -LiveDatabase -PostgresBinDirectory 'C:\Program Files\PostgreSQL\17\bin' `
        -PostgresPassword (Read-Host -AsSecureString) -FromArtifact C:\a\0.3.3.zip -ToArtifact C:\a\0.3.4.zip `
        -ScratchPrefix delta_syn -PromptLegacySuperAdminPassword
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
    [string]$ToArtifact,
    [ValidatePattern('^[a-z_][a-z0-9_]{0,40}$')][string]$ScratchPrefix = 'delta_mig_test',
    [switch]$PromptLegacySuperAdminPassword,
    [SecureString]$LegacySuperAdminPassword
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
$Script:Skips    = 0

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
        [string]$SeedText,
        [object[]]$PostChain = @(),
        [switch]$SeedIncludesPostChain
    )
    $root = Join-Path -Path $Script:Sandbox -ChildPath "fixture-$Name"
    $db = Join-Path -Path $root -ChildPath 'dts_database'
    New-Item -ItemType Directory -Path $db -Force | Out-Null
    $pkg = if ($PackageVersion) { $PackageVersion } else { $Seed }
    Write-TextFile -Path (Join-Path $root 'package.json') -Text "{ `"name`": `"delta`", `"version`": `"$pkg`" }"
    $seedSql = if ($PSBoundParameters.ContainsKey('SeedText')) { $SeedText } else { Get-SeedSql -Version $Seed -Layout $SeedLayout }
    if ($SeedIncludesPostChain) { foreach ($p in $PostChain) { $seedSql += "`n\ir $($p.File)`n" } }
    Write-TextFile -Path (Join-Path $db 'dts_db_schema.sql') -Text $seedSql

    $chain = "\encoding UTF8`nSHOW client_encoding;`n`n\echo Checking current database version...`n"
    foreach ($s in $Steps) {
        $chain += Get-ChainBlock -From $s.From -File $s.File
        if ($SkipFile -contains $s.File) { continue }
        $text = if ($StepText.ContainsKey($s.File)) { $StepText[$s.File] } else { "ALTER TABLE x ADD COLUMN y int;`nUPDATE dts_system_info`nSET version_no = '$($s.To)',`nupdated_at = NOW();`n" }
        Write-TextFile -Path (Join-Path $db $s.File) -Text $text
    }
    # Post-chain includes: unconditional "\ir <file>" lines after the last block.
    if (@($PostChain).Count -gt 0) { $chain += "`n" }
    foreach ($p in $PostChain) {
        $chain += "\ir $($p.File)`n"
        if ($SkipFile -contains $p.File) { continue }
        Write-TextFile -Path (Join-Path $db $p.File) -Text $(if ($p.ContainsKey('Text')) { $p.Text } else { Get-RemediationSql })
    }
    Write-TextFile -Path (Join-Path $db 'upgrade_database.sql') -Text $(if ($PSBoundParameters.ContainsKey('ChainText')) { $ChainText } else { $chain })
    return $root
}

function Get-RemediationSql {
    <#
      A ledger-guarded post-chain step shaped like official DELTA 0.3.4's
      OPTIONAL 20261209120000_disable_legacy_super_admin_password.sql:
      without the former default it raises a NOTICE and returns WITHOUT
      recording itself (no real verifier: a static fixture, never
      executed). -RequireInput gives the pre-release form that refused
      instead (still classified optional - it reads operator input - and
      therefore fails closed under the installer).
    #>
    param([string]$Ledger = 'disable_legacy_super_admin_password', [string]$Setting = 'delta.legacy_super_admin_password', [string]$Extra = '', [switch]$RequireInput)
    $missing = if ($RequireInput) { "RAISE EXCEPTION 'Legacy super-admin password check requires operator input; see the installation guide.';" }
               else { "RAISE NOTICE 'Optional super-admin password sweep skipped: no former default supplied.';`n            RETURN;" }
    return @"
CREATE SCHEMA IF NOT EXISTS delta_migrations;
--> statement-breakpoint
CREATE TABLE IF NOT EXISTS delta_migrations.applied (
    name text PRIMARY KEY
);
--> statement-breakpoint
DO `$migration`$
DECLARE
    legacy_password text := current_setting('$Setting', true);
BEGIN
    IF EXISTS (
        SELECT 1 FROM delta_migrations.applied WHERE name = '$Ledger'
    ) THEN
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM public.super_admin_users WHERE password <> '') THEN
        IF COALESCE(legacy_password, '') = '' THEN
            $missing
        END IF;
        UPDATE public.super_admin_users SET password = '' WHERE password ~ '^\`$2[aby]\`$';
    END IF;
$Extra
    INSERT INTO delta_migrations.applied (name) VALUES ('$Ledger');
END
`$migration`$;
"@
}

function Get-SeedRemediationSql {
    <#
      Shaped like official DELTA 0.3.4's MANDATORY
      20261216030000_disable_published_super_admin_seeds.sql: no operator
      input, disables exact published seed strings, records itself.
    #>
    param([string]$Ledger = 'disable_published_super_admin_seeds')
    return @"
CREATE SCHEMA IF NOT EXISTS delta_migrations;
--> statement-breakpoint
CREATE TABLE IF NOT EXISTS delta_migrations.applied (
    name text PRIMARY KEY
);
--> statement-breakpoint
DO `$migration`$
BEGIN
    LOCK TABLE delta_migrations.applied IN SHARE ROW EXCLUSIVE MODE;
    IF EXISTS (
        SELECT 1 FROM delta_migrations.applied WHERE name = '$Ledger'
    ) THEN
        RETURN;
    END IF;
    UPDATE public.super_admin_users
    SET password = ''
    WHERE encode(sha256(convert_to(password, 'UTF8')), 'hex') IN ('00');
    INSERT INTO delta_migrations.applied (name) VALUES ('$Ledger');
END
`$migration`$;
"@
}

$Script:RemediationFile     = '20261209120000_disable_legacy_super_admin_password.sql'
$Script:SeedRemediationFile = '20261216030000_disable_published_super_admin_seeds.sql'
$Script:LegacySetting       = 'delta.legacy_super_admin_password'
$Script:SweepLedger         = 'disable_legacy_super_admin_password'
$Script:SeedLedger          = 'disable_published_super_admin_seeds'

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
    '0.3.4' = @{ Target = '0.3.4'; From = '0.1.1,0.1.3,0.2.0,0.2.1,0.2.2,0.2.3,0.3.0,0.3.1,0.3.3' }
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
    foreach ($p in @($c.PostChainSteps)) {
        Assert-True -Name "$label post-chain step $($p.File) is ledger-guarded ($($p.LedgerName))" -Condition ([bool]$p.LedgerName -and (Test-Path -LiteralPath $p.Path))
        Assert-True -Name "$label dts_db_schema.sql includes post-chain step $($p.File) (fresh databases record it)" -Condition (@($c.SeedIncludes) -contains $p.File)
    }
    if (@(Get-DeltaMandatoryPostChainSteps -Contract $c).Count -gt 0) {
        $pend = Resolve-DeltaSchemaMigrationPlan -Contract $c -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion $c.TargetSchemaVersion -PendingPostChainSteps @(Get-DeltaMandatoryPostChainSteps -Contract $c)
        Assert-True -Name "$label at target with mandatory post-chain steps not recorded -> post-chain-only Migrate" -Condition ($pend.Action -eq 'Migrate' -and $pend.PostChainOnly -and @($pend.Steps).Count -eq 0)
    }
    if (@(Get-DeltaOptionalPostChainSteps -Contract $c).Count -gt 0) {
        $optPend = Resolve-DeltaSchemaMigrationPlan -Contract $c -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion $c.TargetSchemaVersion -PendingPostChainSteps @(Get-DeltaOptionalPostChainSteps -Contract $c)
        Assert-Equal -Name "$label at target with only optional post-chain steps unrecorded -> Current" -Expected 'Current' -Actual $optPend.Action
    }
    if ($c.PackageVersion -eq '0.3.4') {
        $shape = ((@($c.PostChainSteps) | ForEach-Object { "$($_.File)|$($_.LedgerName)|$(@($_.Settings) -join ',')|$(if ($_.Optional) { 'optional' } else { 'mandatory' })" }) -join ';')
        if (@($c.PostChainSteps).Count -eq 1) {
            # the December 15 synthetic build (pre-release semantics)
            Assert-Equal -Name 'A. synthetic 0.3.4 artifact: one post-chain step, the legacy sweep (optional: reads operator input)' -Expected "$($Script:RemediationFile)|$($Script:SweepLedger)|$($Script:LegacySetting)|optional" -Actual $shape
        }
        else {
            Assert-Equal -Name 'A. official 0.3.4 artifact: optional legacy sweep, then the MANDATORY published-seed remediation' -Expected "$($Script:RemediationFile)|$($Script:SweepLedger)|$($Script:LegacySetting)|optional;$($Script:SeedRemediationFile)|$($Script:SeedLedger)||mandatory" -Actual $shape
            $seedOnly = Resolve-DeltaSchemaMigrationPlan -Contract $c -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.3.4' -PendingPostChainSteps @(Get-DeltaMandatoryPostChainSteps -Contract $c)
            Assert-True -Name 'A. official 0.3.4 artifact: at 0.3.4 with the seed remediation missing -> post-chain-only Migrate' -Condition ($seedOnly.Action -eq 'Migrate' -and $seedOnly.PostChainOnly -and ((@($seedOnly.PostChainSteps) | ForEach-Object { $_.LedgerName }) -join ',') -eq $Script:SeedLedger)
            $optOnly = Resolve-DeltaSchemaMigrationPlan -Contract $c -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.3.4' -PendingPostChainSteps @(Get-DeltaOptionalPostChainSteps -Contract $c)
            Assert-Equal -Name 'A. official 0.3.4 artifact: at 0.3.4 with ONLY the optional sweep marker absent -> Current (no backup, no re-run)' -Expected 'Current' -Actual $optOnly.Action
            $t034 = Get-Content -LiteralPath (Join-Path $c.DatabaseDirectory $Script:RemediationFile) -Raw
            Assert-True -Name 'A. official 0.3.4 artifact: the sweep skips (NOTICE + RETURN, no ledger row) without the former default' -Condition ($t034 -match "RAISE NOTICE 'Optional super-admin password sweep skipped" -and $t034 -notmatch 'requires operator input')
        }
        $p033 = Resolve-DeltaSchemaMigrationPlan -Contract $c -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.3.3'
        Assert-Equal -Name 'A. 0.3.4 artifact: 0.3.3 -> 0.3.4 path' -Expected 'upgrade_from_0.3.3_to_0.3.4.sql' -Actual ((@($p033.Steps) | ForEach-Object { $_.File }) -join ',')
        $p031 = Resolve-DeltaSchemaMigrationPlan -Contract $c -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.3.1'
        Assert-Equal -Name 'A. 0.3.4 artifact: 0.3.1 cascades 0.3.1 -> 0.3.3 -> 0.3.4' -Expected '0.3.3,0.3.4' -Actual ((@($p031.Steps) | ForEach-Object { $_.ToVersion }) -join ',')
    }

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
        # post-chain simulation (official DELTA 0.3.4): the optional legacy
        # sweep, then the mandatory published-seed remediation
        PostChain = $false; LedgerExists = $false; Ledger = @(); LedgerSkip = $false
        SuperAdminTable = $true; SuperAdminPasswords = $false; DisabledAccounts = @()
        PublishedSeed = $false; SweepRequiresInput = $false
        LegacyValue = $Script:FakeLegacyValue
    }
    $Script:PgCalls.Clear()
    $Script:VerifyScriptText = $null
}

$Script:FakeLegacyValue = 'Former default\ with spaces'   # test-only value, never a real one

function Invoke-DeltaPgCommand {
    param([string]$FilePath, [string[]]$Arguments, [SecureString]$Password, [hashtable]$SessionSettings)
    $Script:PgCalls.Add([pscustomobject]@{ Exe = (Split-Path -Path $FilePath -Leaf); Arguments = $Arguments
            SessionSettingNames = @($(if ($SessionSettings) { $SessionSettings.Keys })) })
    $db = $Script:FakeDb
    $ok = { param($lines) [pscustomobject]@{ ExitCode = 0; Output = @($lines) } }
    $tf = { param($b) if ($b) { 't' } else { 'f' } }
    switch (Split-Path -Path $FilePath -Leaf) {
        'psql.exe' {
            if (-not $db.Reachable) { return [pscustomobject]@{ ExitCode = 2; Output = @('psql: error: connection to server failed: Connection refused') } }
            $ci = [array]::IndexOf($Arguments, '-c')
            if ($ci -ge 0) {
                $sql = $Arguments[$ci + 1]
                if ($sql -match 'pg_database_size') { return (& $ok @("$($db.SizeBytes)")) }
                if ($sql -match 'FROM pg_database WHERE') { return (& $ok @($(if ($db.Exists) { '1' } else { '' }))) }
                if ($sql -match "to_regclass\('delta_migrations\.applied'\)") { return (& $ok @(& $tf $db.LedgerExists)) }
                if ($sql -match 'SELECT name FROM delta_migrations\.applied') { return (& $ok @($db.Ledger)) }
                if ($sql -match "to_regclass\('public\.super_admin_users'\)") { return (& $ok @(& $tf $db.SuperAdminTable)) }
                if ($sql -match "password <> ''") { return (& $ok @(& $tf $db.SuperAdminPasswords)) }
                if ($sql -match "WHERE password = ''") { return (& $ok @($db.DisabledAccounts)) }
                if ($sql -match 'to_regclass') { return (& $ok @($(if ($db.Initialized) { 't' } else { 'f' }))) }
                if ($sql -match 'SELECT version_no') { return (& $ok @(1..$db.Rows | ForEach-Object { $db.Version })) }
                return [pscustomobject]@{ ExitCode = 1; Output = @("unexpected query: $sql") }
            }
            if ($Arguments -contains '--single-transaction') {
                $files = @(for ($i = 0; $i -lt $Arguments.Count; $i++) { if ($Arguments[$i] -eq '-f') { $Arguments[$i + 1] } })
                if ($files.Count -ge 2 -and (Test-Path -LiteralPath $files[-1])) { $Script:VerifyScriptText = Get-Content -LiteralPath $files[-1] -Raw }
                switch ($db.Migration) {
                    'Success'      {
                        # The two post-chain steps as official DELTA 0.3.4 writes
                        # them, in chain order, inside one transaction: anything
                        # refused returns BEFORE any change is kept.
                        $out = @('Upgrading...')
                        $newLedger = @($db.Ledger); $newDisabled = @($db.DisabledAccounts)
                        if ($db.PostChain -and @($db.Ledger) -notcontains $Script:SweepLedger) {
                            $recordSweep = $true
                            if ($db.SuperAdminPasswords) {
                                $given = if ($SessionSettings -and $SessionSettings.ContainsKey($Script:LegacySetting)) { ConvertTo-PlainText -SecureString $SessionSettings[$Script:LegacySetting] } else { '' }
                                if (-not $given) {
                                    if ($db.SweepRequiresInput) { return [pscustomobject]@{ ExitCode = 3; Output = @("psql:$($Script:RemediationFile):22: ERROR:  Legacy super-admin password check requires operator input; see the installation guide.") } }
                                    $out += "psql:$($Script:RemediationFile):30: NOTICE:  Optional super-admin password sweep skipped: no former default supplied."
                                    $recordSweep = $false
                                }
                                elseif ($given -cne $db.LegacyValue) { return [pscustomobject]@{ ExitCode = 3; Output = @("psql:$($Script:RemediationFile):34: ERROR:  Incorrect former default super-admin password; verify the value and retry the upgrade.") } }
                                else { $newDisabled = @($newDisabled + 'admin@admin.com' | Select-Object -Unique) }
                            }
                            if ($recordSweep) { $newLedger += $Script:SweepLedger }
                        }
                        if ($db.PostChain -and @($db.Ledger) -notcontains $Script:SeedLedger) {
                            if ($db.PublishedSeed) { $newDisabled = @($newDisabled + 'admin@admin.com' | Select-Object -Unique) }
                            if (-not $db.LedgerSkip) { $newLedger += $Script:SeedLedger }
                        }
                        if (@($newLedger).Count -gt @($db.Ledger).Count) { $db.LedgerExists = $true }
                        $db.Ledger = @($newLedger); $db.DisabledAccounts = @($newDisabled)
                        $db.Version = $db.Target; return (& $ok $out)
                    }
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
Assert-True -Name 'G9. migration rolled back: says no super-admin remediation was applied (accounts exactly as before)' -Condition ($text -match 'none of them was applied')
Assert-True -Name 'G9. migration rolled back: restoring the files alone is offered as safe' -Condition ($text -match 'safe - the database is unchanged' -and $text -match 'robocopy')

$st = New-DeltaDeploymentState; $st.ArtifactStaged = $true; $st.FilesReplaced = $true; $st.RuntimeBackup = $bk9; $st.DatabaseMutationStarted = $true
$st.DatabaseChanged = $true; $st.DatabaseVersionBefore = '0.2.3'; $st.DatabaseVersionAfter = '0.3.3'; $st.DatabaseName = 'delta_db'
$st.DatabaseBackup = [pscustomobject]@{ Path = 'C:\DELTA-backups\x\delta_db.dump' }
$text = & $guide $st
Assert-True -Name 'G9. migrated, activation failed: explicitly NOT the files on their own' -Condition ($text -match 'Do NOT restore the previous application files on their own')
Assert-True -Name 'G9. migrated, activation failed: fix-forward first, full rollback = database AND files' -Condition ($text -match 'fix forward' -and $text -match 'database AND files together' -and $text -match 'pg_restore\.exe' -and $text -match 'robocopy')
Assert-True -Name 'G9. printed file restore leaves uploads\, logs\ and service\ in place' -Condition ($text -match '/XD "[^"]*uploads" "[^"]*logs" "[^"]*service"')
Assert-True -Name 'G9. full rollback order: stop, database, files, launch mode, start' -Condition ($text.IndexOf('Stop-Service') -lt $text.IndexOf('pg_restore') -and $text.IndexOf('pg_restore') -lt $text.IndexOf('robocopy') -and $text.IndexOf('robocopy') -lt $text.IndexOf('sc.exe delete') -and $text.IndexOf('sc.exe delete') -lt $text.LastIndexOf('start.bat'))
Assert-True -Name 'G9. no post-chain row committed: no security note' -Condition ($text -notmatch 'SECURITY NOTE')
$st.PostChainApplied = @('disable_published_super_admin_seeds')
$text = & $guide $st
Assert-True -Name 'G9. the run committed the seed remediation: Option B warns a DB rollback re-enables disabled accounts and older versions do not refuse the former default' -Condition ($text -match 'SECURITY NOTE: this run also applied disable_published_super_admin_seeds' -and $text -match 'can log in again' -and $text -match 'may not refuse the former default' -and $text.IndexOf('SECURITY NOTE') -lt $text.IndexOf('pg_restore'))
$legacyShape = [pscustomobject]@{ ArtifactStaged = $true; Activated = $false; DatabaseChanged = $true; DatabaseVersionBefore = '0.2.3'; DatabaseVersionAfter = '0.3.3'; DatabaseName = 'delta_db'; DatabaseBackup = $st.DatabaseBackup; FilesReplaced = $true; RuntimeBackup = $bk9; AppStopped = $false; AppWasRunning = $false; StoppedLaunchMode = $null; BackupDirectory = $null; DatabaseCreated = $false; DatabaseMutationStarted = $true; RuntimeRestored = $false; FreshMoveBackup = $null; ArtifactVersion = '0.3.3'; RestoredLaunchMode = $null; RuntimeRestoreError = $null; AppRestart = $null; AppRestartReason = $null }
Assert-True -Name 'G9. a state without PostChainApplied (StrictMode) still produces guidance' -Condition ((& $guide $legacyShape) -match 'Option B')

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

# G9b. Restart after recovery (WS2022 VM run 20261215-174823: a service-managed
#      update failed at the remediation, was rolled back and restored, and was
#      left Stopped). Restart only what this run stopped, only when the restored
#      runtime/database pair is verified, and health-check it. Child scope: the
#      stubs below do not leak into later sections.
. ([scriptblock]::Create((Import-FunctionFromScript -Path $setupPath -FunctionName 'Resume-DeltaAfterFailureRecovery')))
$savedSkip = $Script:DeltaSkipManagedInstanceRestart
$Script:DeltaSkipManagedInstanceRestart = $false
& {
    $R = @{ Db = $null; StartThrows = $false; HealthThrows = $false; ServiceStatus = 'Running'; Starts = 0; Health = 0; Prompts = 0; VersionAtStart = @() }
    function Get-DeltaDatabaseSchemaState { param($Connection, $DatabaseName) return $R.Db }
    function Start-DeltaWindowsService { $R.Starts++; $R.VersionAtStart += (Get-DeltaDeployedRuntimeVersion -AppRoot $Script:DeltaRuntimeRoot); if ($R.StartThrows) { throw 'Failed to start the DELTA service: access denied' } }
    function Confirm-DeltaRuntimeStarted { $R.Health++; if ($R.HealthThrows) { throw 'DELTA did not start listening on port 3000 within 60 seconds.' } }
    function Get-Service { param($Name, $ErrorAction) [pscustomobject]@{ Status = $R.ServiceStatus } }
    function Resolve-DeltaBackendPort { $Script:DeltaBackendPort = 3000 }
    function Read-PostgresSuperuserPassword { $R.Prompts++; throw 'recovery must never prompt' }
    $dbAt = { param($v) [pscustomobject]@{ Reachable = $true; Exists = $true; Initialized = $true; Version = $v; Error = $null } }
    $savedPw = Get-Variable -Name PostgresSuperuserPassword -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    $Script:PostgresSuperuserPassword = ConvertTo-SecureString -String 'g9b-not-a-real-password' -AsPlainText -Force
    $Script:FakeServiceInstalled = $true
    $Script:DeltaRuntimeRoot = $app9
    $mk = { param([hashtable]$Set = @{})
        $s = New-DeltaDeploymentState
        $s.ArtifactStaged = $true; $s.AppWasRunning = $true; $s.AppStopped = $true; $s.StoppedLaunchMode = 'Service'
        $s.FilesReplaced = $true; $s.RuntimeBackup = $bk9; $s.RuntimeRestored = $true; $s.RestoredLaunchMode = 'Service'
        $s.DeployedVersionBefore = '0.2.3'; $s.DatabaseName = 'delta_db'; $s.DatabaseVersionBefore = '0.2.3'; $s.DatabaseMutationStarted = $true
        foreach ($k in $Set.Keys) { $s[$k] = $Set[$k] }
        return $s }
    $try = { param([hashtable]$Set = @{}) $R.Starts = 0; $R.Health = 0; $s = & $mk $Set; Resume-DeltaAfterFailureRecovery -State $s -AppRoot $app9; return $s }

    $R.Db = & $dbAt '0.2.3'
    $s = & $try
    Assert-True -Name 'G9b. service was running, files restored, runtime and schema verified as before: restarted and health-checked' -Condition ($s.AppRestart -eq 'Restarted' -and $R.Starts -eq 1 -and $R.Health -eq 1)
    $text = (Get-DeltaRecoveryGuidance -State $s -AppRoot $app9 -ServiceInstalled $true -BinDirectory 'C:\PG\bin') -join "`n"
    Assert-True -Name 'G9b. ... reported as RESTARTED on the restored version, not "NOT running"' -Condition ($text -match 'RESTARTED on the restored previous version' -and $text -notmatch 'NOT running now')

    $s = & $try @{ FilesReplaced = $false; RuntimeRestored = $false; RestoredLaunchMode = $null; RuntimeBackup = $null }
    Assert-True -Name 'G9b. failure before any file was replaced: the untouched deployment is restarted' -Condition ($s.AppRestart -eq 'Restarted' -and $R.Starts -eq 1)

    $s = & $try @{ AppWasRunning = $false; AppStopped = $false; StoppedLaunchMode = $null }
    Assert-True -Name 'G9b. DELTA was stopped before this run: stays stopped' -Condition ($s.AppRestart -eq 'NotApplicable' -and $R.Starts -eq 0)

    $s = & $try @{ StoppedLaunchMode = 'Legacy'; RestoredLaunchMode = 'Legacy' }
    $text = (Get-DeltaRecoveryGuidance -State $s -AppRoot $app9 -ServiceInstalled $false -BinDirectory 'C:\PG\bin') -join "`n"
    Assert-True -Name 'G9b. legacy launch mode: never started by the installer, start.bat printed' -Condition ($s.AppRestart -eq 'NotAttempted' -and $R.Starts -eq 0 -and $s.AppRestartReason -match 'legacy' -and $text -match 'start\.bat' -and $text -match 'not restarted automatically')

    $s = & $try @{ RuntimeRestored = $false; RuntimeRestoreError = 'robocopy exit 8' }
    Assert-True -Name 'G9b. files replaced but the restore failed: not restarted (fail closed)' -Condition ($s.AppRestart -eq 'NotAttempted' -and $R.Starts -eq 0)
    $s = & $try @{ DatabaseChanged = $true }
    Assert-True -Name 'G9b. database changed: not restarted' -Condition ($s.AppRestart -eq 'NotAttempted' -and $R.Starts -eq 0)
    $s = & $try @{ FreshMoveBackup = 'C:\DELTA-moved' }
    Assert-True -Name 'G9b. previous deployment moved aside: not restarted' -Condition ($s.AppRestart -eq 'NotAttempted' -and $R.Starts -eq 0)
    $s = & $try @{ DeployedVersionBefore = '0.2.2' }
    Assert-True -Name 'G9b. restored runtime is not the version deployed before: not restarted' -Condition ($s.AppRestart -eq 'NotAttempted' -and $R.Starts -eq 0 -and $s.AppRestartReason -match '0\.2\.3' -and $s.AppRestartReason -match '0\.2\.2')

    $R.Db = & $dbAt '0.3.4'
    $s = & $try
    Assert-True -Name 'G9b. database re-read at another schema: not restarted' -Condition ($s.AppRestart -eq 'NotAttempted' -and $R.Starts -eq 0 -and $s.AppRestartReason -match 'schema 0\.2\.3')
    $R.Db = [pscustomobject]@{ Reachable = $false; Exists = $false; Initialized = $false; Version = $null; Error = 'connection refused' }
    $s = & $try
    Assert-True -Name 'G9b. database unreadable: not restarted, reason given' -Condition ($s.AppRestart -eq 'NotAttempted' -and $R.Starts -eq 0 -and $s.AppRestartReason -match 'connection refused')
    $R.Db = & $dbAt '0.2.3'

    $pw = $Script:PostgresSuperuserPassword; $Script:PostgresSuperuserPassword = $null
    $s = & $try
    Assert-True -Name 'G9b. no PostgreSQL credential in this run: not restarted, and never prompts' -Condition ($s.AppRestart -eq 'NotAttempted' -and $R.Starts -eq 0 -and $R.Prompts -eq 0)
    $Script:PostgresSuperuserPassword = $pw

    $Script:FakeServiceInstalled = $false
    $s = & $try
    Assert-True -Name 'G9b. DeltaApp service not registered: not restarted' -Condition ($s.AppRestart -eq 'NotAttempted' -and $R.Starts -eq 0)
    $Script:FakeServiceInstalled = $true

    $R.StartThrows = $true
    $s = & $try
    $text = (Get-DeltaRecoveryGuidance -State $s -AppRoot $app9 -ServiceInstalled $true -BinDirectory 'C:\PG\bin') -join "`n"
    Assert-True -Name 'G9b. service start fails: reported distinctly as RECOVERY INCOMPLETE' -Condition ($s.AppRestart -eq 'Failed' -and $text -match 'RECOVERY INCOMPLETE' -and $text -match 'access denied' -and $text -match 'NOT running now')
    $R.StartThrows = $false
    $R.HealthThrows = $true
    $s = & $try
    Assert-True -Name 'G9b. started but not healthy (port/HTTP): Failed, not Restarted' -Condition ($s.AppRestart -eq 'Failed' -and $R.Health -eq 1 -and $s.AppRestartReason -match 'did not start listening')
    $R.HealthThrows = $false
    $R.ServiceStatus = 'Stopped'
    $s = & $try
    Assert-True -Name 'G9b. healthy probe but the service is not Running: Failed' -Condition ($s.AppRestart -eq 'Failed')
    $R.ServiceStatus = 'Running'

    $Script:DeltaSkipManagedInstanceRestart = $true
    $s = & $try
    Assert-True -Name 'G9b. restart declined for this run: not restarted' -Condition ($s.AppRestart -eq 'NotAttempted' -and $R.Starts -eq 0)
    $Script:DeltaSkipManagedInstanceRestart = $false

    # End to end through Invoke-DeltaFailureRecovery: service-managed deployment.
    $appS = New-FakeAppRoot -Name 'app-g9b-service'
    Write-TextFile -Path (Join-Path $appS 'service\DeltaApp.xml') -Text '<service>old</service>'
    $bkS = Join-Path $Script:Sandbox 'app-g9b-backups\stamp\runtime'
    Backup-DeltaRuntimeFiles -AppRoot $appS -Destination $bkS
    Write-TextFile -Path (Join-Path $appS 'package.json') -Text '{ "version": "0.3.4" }'
    Write-TextFile -Path (Join-Path $appS 'build\server\index.js') -Text 'NEW server 0.3.4'
    Write-TextFile -Path (Join-Path $appS 'service\DeltaApp.xml') -Text '<service>new</service>'
    $Script:DeltaRuntimeRoot = $appS
    $R.Starts = 0; $R.Health = 0; $R.VersionAtStart = @()
    $Script:DeltaDeploymentState = & $mk @{ RuntimeBackup = $bkS; RuntimeRestored = $false; RestoredLaunchMode = $null }
    $Script:Console.Clear()
    Invoke-DeltaFailureRecovery
    $st = $Script:DeltaDeploymentState
    Assert-True -Name 'G9b. end to end: files restored (service files too), then restarted on the restored 0.2.3' -Condition ($st.RuntimeRestored -and $st.RestoredLaunchMode -eq 'Service' -and $st.AppRestart -eq 'Restarted' -and @($R.VersionAtStart) -join ',' -eq '0.2.3' -and (Get-Content (Join-Path $appS 'service\DeltaApp.xml') -Raw) -eq '<service>old</service>')
    Assert-True -Name 'G9b. end to end: console says restarted' -Condition (($Script:Console -join "`n") -match 'RESTARTED on the restored previous version')

    $Script:PostgresSuperuserPassword = $savedPw
    $Script:FakeServiceInstalled = $false
    $Script:DeltaRuntimeRoot = $app9
}
$Script:DeltaSkipManagedInstanceRestart = $savedSkip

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
$recText = Import-FunctionFromScript -Path $setupPath -FunctionName 'Invoke-DeltaFailureRecovery'
Assert-True -Name 'H. failure recovery restarts only through Resume-DeltaAfterFailureRecovery, after the restore' -Condition ($recText.IndexOf('Restore-DeltaRuntimeFiles') -gt 0 -and $recText.IndexOf('Resume-DeltaAfterFailureRecovery') -gt $recText.IndexOf('Restore-DeltaRuntimeFiles') -and $recText -notmatch 'Start-DeltaWindowsService|Start-Service')
$suspText = Import-FunctionFromScript -Path $setupPath -FunctionName 'Suspend-DeltaRuntimeForDeployment'
Assert-True -Name 'H. the suspension records how the stopped DELTA was launched (service or legacy)' -Condition ($suspText -match [regex]::Escape('StoppedLaunchMode = if ($serviceRunning) { ''Service'' } else { ''Legacy'' }'))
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
# P. Post-chain steps, operator input and the admin account (DELTA 0.3.4)
# ---------------------------------------------------------------------------

$chain034 = @($Script:OfficialChain) + @(@{ From = '0.3.3'; To = '0.3.4'; File = 'upgrade_from_0.3.3_to_0.3.4.sql' })
$remediation     = @{ File = $Script:RemediationFile }
$seedRemediation = @{ File = $Script:SeedRemediationFile; Text = (Get-SeedRemediationSql) }

# P1. Accepted - official 0.3.4 shape: optional sweep, then mandatory seed remediation
$pcRoot = New-ArtifactFixture -Name pc-good -Seed '0.3.4' -Steps $chain034 -PostChain @($remediation, $seedRemediation) -SeedIncludesPostChain
$pc = Get-DeltaArtifactSchemaContract -RuntimeDirectory $pcRoot
Assert-True  -Name 'P1. post-chain includes after the last chain block are accepted' -Condition $pc.IsValid -Detail (($pc.Errors) -join '; ')
Assert-Equal -Name 'P1. ... reported as post-chain steps (file, ledger name, operator setting, optional/mandatory)' -Expected "$($Script:RemediationFile)|$($Script:SweepLedger)|$($Script:LegacySetting)|True;$($Script:SeedRemediationFile)|$($Script:SeedLedger)||False" -Actual ((@($pc.PostChainSteps) | ForEach-Object { "$($_.File)|$($_.LedgerName)|$(@($_.Settings) -join ',')|$($_.Optional)" }) -join ';')
Assert-Equal -Name 'P1. ... a step reading operator input is OPTIONAL, one reading none is MANDATORY' -Expected "$($Script:SeedLedger)/$($Script:SweepLedger)" -Actual "$((Get-DeltaMandatoryPostChainSteps -Contract $pc | ForEach-Object { $_.LedgerName }) -join ',')/$((Get-DeltaOptionalPostChainSteps -Contract $pc | ForEach-Object { $_.LedgerName }) -join ',')"
Assert-Equal -Name 'P1. ... not counted as chain steps (9 version blocks)' -Expected 9 -Actual @($pc.Steps).Count
Assert-Equal -Name 'P1. ... the schema''s includes of them are recorded' -Expected "$($Script:RemediationFile),$($Script:SeedRemediationFile)" -Actual (@($pc.SeedIncludes) -join ',')
$pcNoSeed = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name pc-noseed -Seed '0.3.4' -Steps $chain034 -PostChain @($remediation, $seedRemediation))
Assert-True  -Name 'P1. a post-chain step the fresh schema does not include is still valid' -Condition ($pcNoSeed.IsValid -and @($pcNoSeed.SeedIncludes).Count -eq 0)
$pcPlain = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name pc-nosettings -Seed '0.3.4' -Steps $chain034 -PostChain @(@{ File = 'zz_fix.sql'; Text = (Get-RemediationSql -Ledger 'zz_fix') -replace "current_setting\('delta\.legacy_super_admin_password', true\)", "NULL" }))
Assert-True  -Name 'P1. a ledger-guarded step needing no operator input is valid and mandatory' -Condition ($pcPlain.IsValid -and @(@($pcPlain.PostChainSteps)[0].Settings).Count -eq 0 -and -not @($pcPlain.PostChainSteps)[0].Optional) -Detail (($pcPlain.Errors) -join '; ')

# P2. Rejected
$blocks = ''; foreach ($s in $chain034) { $blocks += Get-ChainBlock -From $s.From -File $s.File }
$lastBlock = Get-ChainBlock -From '0.3.3' -File 'upgrade_from_0.3.3_to_0.3.4.sql'
$firstBlocks = ''; foreach ($s in $Script:OfficialChain) { $firstBlocks += Get-ChainBlock -From $s.From -File $s.File }
$rejects = @(
    @{ Name = 'before a chain block';            Chain = "\ir $($Script:RemediationFile)`n$blocks";                 Pattern = 'after the post-chain include' }
    @{ Name = 'between two chain blocks';        Chain = "$firstBlocks`n\ir $($Script:RemediationFile)`n$lastBlock"; Pattern = 'after the post-chain include' }
    @{ Name = 'between a SELECT and its \if';    Chain = "$firstBlocks`nSELECT (version_no='0.3.3') AS is_version_0_3_3 FROM dts_system_info LIMIT 1 \gset`n\ir $($Script:RemediationFile)`n\if :is_version_0_3_3`n\ir upgrade_from_0.3.3_to_0.3.4.sql`n\endif`n"; Pattern = 'between a version SELECT and its' }
    @{ Name = 'inside a chain block (second \ir)'; Chain = "$firstBlocks`nSELECT (version_no='0.3.3') AS is_version_0_3_3 FROM dts_system_info LIMIT 1 \gset`n\if :is_version_0_3_3`n\ir upgrade_from_0.3.3_to_0.3.4.sql`n\ir $($Script:RemediationFile)`n\endif`n"; Pattern = 'more than one \\ir inside one \\if' }
    @{ Name = 'as a chain block''s only step';     Chain = "$firstBlocks`nSELECT (version_no='0.3.3') AS is_version_0_3_3 FROM dts_system_info LIMIT 1 \gset`n\if :is_version_0_3_3`n\ir $($Script:RemediationFile)`n\endif`n"; Pattern = 'does not set version_no' }
    @{ Name = 'a parent-relative path';          Chain = "$blocks`n\ir ..\$($Script:RemediationFile)`n";            Pattern = 'not a plain file name' }
    @{ Name = 'a subdirectory path (/)';         Chain = "$blocks`n\ir sub/$($Script:RemediationFile)`n";           Pattern = 'not a plain file name' }
    @{ Name = 'a subdirectory path (\)';         Chain = "$blocks`n\ir sub\$($Script:RemediationFile)`n";           Pattern = 'not a plain file name' }
    @{ Name = 'an absolute path';                Chain = "$blocks`n\ir C:\x\$($Script:RemediationFile)`n";          Pattern = 'not a plain file name' }
    @{ Name = '\i instead of \ir';               Chain = "$blocks`n\i $($Script:RemediationFile)`n";                Pattern = 'unrecognized statement' }
    @{ Name = 'included twice';                  Chain = "$blocks`n\ir $($Script:RemediationFile)`n\ir $($Script:RemediationFile)`n"; Pattern = 'more than once' }
)
foreach ($r in $rejects) {
    $c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name "pc-rej-$([guid]::NewGuid().ToString('N').Substring(0,6))" -Seed '0.3.4' -Steps $chain034 -PostChain @($remediation) -ChainText $r.Chain)
    Assert-True -Name "P2. post-chain include $($r.Name) -> invalid" -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match $r.Pattern) -Detail (($c.Errors) -join '; ')
}
$fileRejects = @(
    @{ Name = 'missing';                         Skip = $true;  Text = $null; Pattern = 'referenced but missing' }
    @{ Name = 'carrying a psql meta-command';    Skip = $false; Text = "\ir other.sql`n" + (Get-RemediationSql); Pattern = 'meta-commands' }
    @{ Name = 'carrying \set';                   Skip = $false; Text = "\set ON_ERROR_STOP off`n" + (Get-RemediationSql); Pattern = 'meta-commands' }
    @{ Name = 'setting version_no';              Skip = $false; Text = (Get-RemediationSql -Extra "    UPDATE dts_system_info SET version_no = '0.3.5';"); Pattern = 'sets version_no' }
    @{ Name = 'writing dts_system_info';         Skip = $false; Text = (Get-RemediationSql -Extra "    DELETE FROM public.dts_system_info;"); Pattern = 'writes dts_system_info' }
    @{ Name = 'not recording itself in the ledger'; Skip = $false; Text = ((Get-RemediationSql) -replace "INSERT INTO delta_migrations\.applied \(name\) VALUES \('disable_legacy_super_admin_password'\);", ''); Pattern = 'ledger-guarded' }
    @{ Name = 'never checking the ledger first'; Skip = $false; Text = ((Get-RemediationSql) -replace "WHERE name = 'disable_legacy_super_admin_password'", "WHERE name = 'something_else'"); Pattern = 'not safe to re-run' }
    @{ Name = 'reading an unknown operator setting'; Skip = $false; Text = (Get-RemediationSql -Setting 'delta.unknown_secret'); Pattern = "cannot supply" }
)
foreach ($r in $fileRejects) {
    $spec = if ($r.Skip) { @{ File = $Script:RemediationFile } } else { @{ File = $Script:RemediationFile; Text = $r.Text } }
    $skip = if ($r.Skip) { @($Script:RemediationFile) } else { @() }
    $c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name "pc-frej-$([guid]::NewGuid().ToString('N').Substring(0,6))" -Seed '0.3.4' -Steps $chain034 -PostChain @($spec) -SkipFile $skip)
    Assert-True -Name "P2. post-chain step $($r.Name) -> invalid" -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match $r.Pattern) -Detail (($c.Errors) -join '; ')
}
$seedBad = (Get-SeedSql -Version '0.3.4') + "`n\ir undeclared.sql`n"
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name pc-seedbad -Seed '0.3.4' -Steps $chain034 -PostChain @($remediation) -SeedText $seedBad)
Assert-True -Name 'P2. dts_db_schema.sql including a file that is not a declared post-chain step -> invalid' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'does not declare as a post-chain step')
$seedBad = (Get-SeedSql -Version '0.3.4') + "`n\i $($Script:RemediationFile)`n"
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name pc-seedi -Seed '0.3.4' -Steps $chain034 -PostChain @($remediation) -SeedText $seedBad)
Assert-True -Name 'P2. dts_db_schema.sql using \i (not \ir) -> invalid' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'only \\ir of a declared post-chain step')
$c = Get-DeltaArtifactSchemaContract -RuntimeDirectory (New-ArtifactFixture -Name pc-dangling -Seed '0.3.4' -Steps $chain034 -ChainText ($blocks + "`nSELECT (version_no='9.9') AS is_x FROM dts_system_info LIMIT 1 \gset`n"))
Assert-True -Name 'P2. a version SELECT never followed by its \if -> invalid' -Condition (-not $c.IsValid -and (($c.Errors) -join ' ') -match 'never followed by its')

# P3. Fingerprint
$fpA = $pc.Fingerprint
$pcRoot2 = New-ArtifactFixture -Name pc-good2 -Seed '0.3.4' -Steps $chain034 -PostChain @($remediation, $seedRemediation) -SeedIncludesPostChain
Assert-Equal -Name 'P3. identical artifacts have the same fingerprint' -Expected $fpA -Actual (Get-DeltaArtifactSchemaContract -RuntimeDirectory $pcRoot2).Fingerprint
[System.IO.File]::AppendAllText((Join-Path $pcRoot2 "dts_database\$($Script:RemediationFile)"), "`n-- changed`n")
$fpB = (Get-DeltaArtifactSchemaContract -RuntimeDirectory $pcRoot2).Fingerprint
Assert-True -Name 'P3. the fingerprint covers the post-chain file (one changed byte changes it)' -Condition ($fpB -ne $fpA)
$Script:DeltaArtifactContract = $pc
$Script:DeltaRuntimeRoot = $pcRoot2
Assert-Throws -Name 'P3. a deployed post-chain file differing from the verified one is refused before the database is touched' -Action { Assert-DeltaDeployedArtifactMatchesStaged } -MessagePattern 'does not match the verified staged artifact'

# P4. Planner (Pending as Get-DeltaPostChainState reports it: mandatory only)
$mandatoryPc = @(Get-DeltaMandatoryPostChainSteps -Contract $pc)
$p = Resolve-DeltaSchemaMigrationPlan -Contract $pc -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.3.4' -PendingPostChainSteps $mandatoryPc
Assert-True  -Name 'P4. at target + mandatory post-chain step pending -> Migrate, post-chain only, no chain steps' -Condition ($p.Action -eq 'Migrate' -and $p.PostChainOnly -and @($p.Steps).Count -eq 0 -and @($p.PostChainSteps).Count -eq 1)
Assert-True  -Name 'P4. ... FromVersion = TargetVersion, message names the mandatory step' -Condition ($p.FromVersion -eq '0.3.4' -and $p.TargetVersion -eq '0.3.4' -and $p.Message -match [regex]::Escape($Script:SeedRemediationFile) -and $p.Message -notmatch [regex]::Escape($Script:RemediationFile))
$p = Resolve-DeltaSchemaMigrationPlan -Contract $pc -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.3.4' -PendingPostChainSteps @()
Assert-Equal -Name 'P4. at target + every mandatory post-chain step recorded -> Current' -Expected 'Current' -Actual $p.Action
$p = Resolve-DeltaSchemaMigrationPlan -Contract $pc -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.3.4' -PendingPostChainSteps @(Get-DeltaOptionalPostChainSteps -Contract $pc)
Assert-Equal -Name 'P4. at target + ONLY the optional sweep unrecorded (even if a caller passes it) -> Current' -Expected 'Current' -Actual $p.Action
$p = Resolve-DeltaSchemaMigrationPlan -Contract $pc -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.3.4'
Assert-Equal -Name 'P4. caller that does not read the ledger -> Current (v1.0.14 decision unchanged)' -Expected 'Current' -Actual $p.Action
$p = Resolve-DeltaSchemaMigrationPlan -Contract $pc -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.3.3' -PendingPostChainSteps $mandatoryPc
Assert-True  -Name 'P4. 0.3.3 + pending -> chain Migrate (not post-chain only) reporting the pending mandatory step' -Condition ($p.Action -eq 'Migrate' -and -not $p.PostChainOnly -and @($p.Steps).Count -eq 1 -and @($p.PostChainSteps).Count -eq 1)
$p = Resolve-DeltaSchemaMigrationPlan -Contract $pc -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.4.0' -PendingPostChainSteps $mandatoryPc
Assert-Equal -Name 'P4. newer database stays Blocked whatever the ledger says' -Expected 'Newer' -Actual $p.Reason

# P5. Get-DeltaPostChainState (fake database)
$ledgerNamesOf = { param($steps) (@($steps) | ForEach-Object { $_.LedgerName }) -join ',' }
Reset-FakeDb -Version '0.3.3'; $Script:FakeDb.PostChain = $true; $Script:FakeDb.SuperAdminPasswords = $true
$st = Get-DeltaPostChainState -Connection $conn -DatabaseName 'delta_db' -Contract $pc
Assert-True -Name 'P5. no ledger table: the mandatory step is pending, the optional one only reported' -Condition (-not $st.LedgerExists -and (& $ledgerNamesOf $st.Pending) -eq $Script:SeedLedger -and (& $ledgerNamesOf $st.OptionalUnrecorded) -eq $Script:SweepLedger -and -not $st.Error)
Reset-FakeDb -Version '0.3.4'; $Script:FakeDb.LedgerExists = $true; $Script:FakeDb.Ledger = @($Script:SeedLedger); $Script:FakeDb.SuperAdminPasswords = $true
$st = Get-DeltaPostChainState -Connection $conn -DatabaseName 'delta_db' -Contract $pc
Assert-True -Name 'P5. mandatory row recorded, optional sweep marker absent: NOTHING pending (not an incomplete upgrade)' -Condition (@($st.Pending).Count -eq 0 -and (& $ledgerNamesOf $st.OptionalUnrecorded) -eq $Script:SweepLedger)
Reset-FakeDb -Version '0.3.4'; $Script:FakeDb.LedgerExists = $true; $Script:FakeDb.Ledger = @($Script:SweepLedger)
$st = Get-DeltaPostChainState -Connection $conn -DatabaseName 'delta_db' -Contract $pc
Assert-True -Name 'P5. optional row recorded, mandatory row missing: the mandatory step is pending' -Condition ((& $ledgerNamesOf $st.Pending) -eq $Script:SeedLedger -and @($st.OptionalUnrecorded).Count -eq 0)
Reset-FakeDb -Version '0.3.4'; $Script:FakeDb.LedgerExists = $true; $Script:FakeDb.Ledger = @($Script:SeedLedger, $Script:SweepLedger)
$st = Get-DeltaPostChainState -Connection $conn -DatabaseName 'delta_db' -Contract $pc
Assert-True -Name 'P5. both recorded: nothing pending, nothing unrecorded, super_admin_users never queried' -Condition (@($st.Pending).Count -eq 0 -and @($st.OptionalUnrecorded).Count -eq 0 -and @($Script:PgCalls | Where-Object { ($_.Arguments -join ' ') -match 'super_admin_users' }).Count -eq 0)
Reset-FakeDb -Version '0.3.3'
$st = Get-DeltaPostChainState -Connection $conn -DatabaseName 'delta_db' -Contract $good
Assert-True -Name 'P5. contract without post-chain steps: no query at all' -Condition ($Script:PgCalls.Count -eq 0 -and @($st.Pending).Count -eq 0)
Reset-FakeDb; $Script:FakeDb.Reachable = $false
$st = Get-DeltaPostChainState -Connection $conn -DatabaseName 'delta_db' -Contract $pc
Assert-True -Name 'P5. unreadable ledger is an Error, not "nothing pending"' -Condition ([bool]$st.Error)

# P6. Verification script
$vp = New-DeltaMigrationVerificationScript -TargetVersion '0.3.4' -RequiredLedgerNames @('disable_legacy_super_admin_password')
$vt = Get-Content -LiteralPath $vp -Raw; Remove-Item -LiteralPath $vp -Force
Assert-True -Name 'P6. verification proves the target version AND the post-chain ledger row' -Condition ($vt -match "'0\.3\.4'" -and $vt -match "to_regclass\('delta_migrations\.applied'\) IS NULL" -and $vt -match "name IN \('disable_legacy_super_admin_password'\)" -and $vt -match 'recorded <> 1' -and ([regex]::Matches($vt, 'RAISE EXCEPTION')).Count -eq 3)
$vp = New-DeltaMigrationVerificationScript -TargetVersion '0.3.3'
$vt = Get-Content -LiteralPath $vp -Raw; Remove-Item -LiteralPath $vp -Force
Assert-True -Name 'P6. without post-chain steps the verification is the v1.0.14 version check only' -Condition ($vt -notmatch 'delta_migrations' -and ([regex]::Matches($vt, 'RAISE EXCEPTION')).Count -eq 1)
Assert-Throws -Name 'P6. verification refuses a ledger name that is not plain' -Action { New-DeltaMigrationVerificationScript -TargetVersion '0.3.4' -RequiredLedgerNames @("x'); DROP TABLE y; --") }

# P7. Invoke-DeltaSchemaMigration with post-chain steps
$secretValue = $Script:FakeLegacyValue
$right = @{ $Script:LegacySetting = (ConvertTo-SecureString -String $secretValue -AsPlainText -Force) }
$wrong = @{ $Script:LegacySetting = (ConvertTo-SecureString -String 'not the value' -AsPlainText -Force) }
$plan033 = Resolve-DeltaSchemaMigrationPlan -Contract $pc -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.3.3' -PendingPostChainSteps $mandatoryPc
$newDb = { param($v) Reset-FakeDb -Version $v; $Script:FakeDb.Target = '0.3.4'; $Script:FakeDb.PostChain = $true; $Script:FakeDb.SuperAdminPasswords = $true }

# Official 0.3.4, unattended (no input): the sweep skips, the seed remediation runs.
& $newDb '0.3.3'; $Script:FakeDb.PublishedSeed = $true
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $pc -Plan $plan033
Assert-True -Name 'P7. no operator input (official 0.3.4): SUCCEEDS - 0.3.4, mandatory seed row recorded, optional sweep skipped' -Condition ($r.Succeeded -and $r.VersionAfter -eq '0.3.4' -and $r.DatabaseChanged -and @($r.PostChainPending).Count -eq 0 -and (@($r.OptionalSkipped) -join ',') -eq $Script:SweepLedger)
Assert-True -Name 'P7. ... the sweep left NO ledger row; the published seed account is disabled' -Condition (@($Script:FakeDb.Ledger) -notcontains $Script:SweepLedger -and @($Script:FakeDb.Ledger) -contains $Script:SeedLedger -and @($Script:FakeDb.DisabledAccounts) -contains 'admin@admin.com')
Assert-True -Name 'P7. ... the skip NOTICE is surfaced, not treated as an error' -Condition ((@($r.Notices) -join ' ') -match 'Optional super-admin password sweep skipped' -and -not $r.FailureKind)
Assert-True -Name 'P7. ... the in-transaction verification requires ONLY the mandatory row' -Condition ($Script:VerifyScriptText -match "name IN \('$($Script:SeedLedger)'\)" -and $Script:VerifyScriptText -notmatch $Script:SweepLedger -and $Script:VerifyScriptText -match 'recorded <> 1')
Assert-True -Name 'P7. ... and no call carried any session setting' -Condition (@($Script:PgCalls | Where-Object { @($_.SessionSettingNames).Count -gt 0 }).Count -eq 0)

& $newDb '0.3.3'; $Script:FakeDb.PublishedSeed = $false
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $pc -Plan $plan033
Assert-True -Name 'P7. rotated (non-seed) admin password: migrated, account NOT disabled' -Condition ($r.Succeeded -and @($Script:FakeDb.DisabledAccounts).Count -eq 0)

& $newDb '0.3.3'; $Script:FakeDb.SuperAdminPasswords = $false
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $pc -Plan $plan033
Assert-True -Name 'P7. no password accounts at all: both steps record themselves, nothing skipped' -Condition ($r.Succeeded -and @($r.OptionalSkipped).Count -eq 0 -and @($Script:FakeDb.Ledger) -contains $Script:SweepLedger -and @($Script:FakeDb.Ledger) -contains $Script:SeedLedger)

& $newDb '0.3.3'
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $pc -Plan $plan033 -SessionSettings $wrong
Assert-True -Name 'P7. an INCORRECT supplied value still fails transactionally: OperatorInputIncorrect, rolled back, unchanged, no ledger row' -Condition (-not $r.Succeeded -and $r.FailureKind -eq 'OperatorInputIncorrect' -and -not $r.DatabaseChanged -and $r.VersionAfter -eq '0.3.3' -and @($Script:FakeDb.Ledger).Count -eq 0)

& $newDb '0.3.3'
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $pc -Plan $plan033 -SessionSettings $right
Assert-True -Name 'P7. a correct supplied value (test fixture only): migrated, both rows recorded' -Condition ($r.Succeeded -and @($r.OptionalSkipped).Count -eq 0 -and @($Script:FakeDb.Ledger) -contains $Script:SweepLedger)
$withSettings = @($Script:PgCalls | Where-Object { @($_.SessionSettingNames).Count -gt 0 })
Assert-True -Name 'P7. a supplied value goes to exactly one call: the --single-transaction migration' -Condition ($withSettings.Count -eq 1 -and $withSettings[0].Arguments -contains '--single-transaction' -and @($withSettings[0].SessionSettingNames) -contains $Script:LegacySetting)
Assert-True -Name 'P7. ... and never into any argument list' -Condition (@($Script:PgCalls | Where-Object { ($_.Arguments -join ' ') -match [regex]::Escape($secretValue) }).Count -eq 0)

& $newDb '0.3.3'; $Script:FakeDb.SweepRequiresInput = $true
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $pc -Plan $plan033
Assert-True -Name 'P7. a sweep that REFUSES without input (pre-release form): fails closed as OperatorInputRequired, rolled back, unchanged' -Condition (-not $r.Succeeded -and $r.FailureKind -eq 'OperatorInputRequired' -and -not $r.DatabaseChanged -and $r.VersionAfter -eq '0.3.3' -and @($Script:FakeDb.Ledger).Count -eq 0)

& $newDb '0.3.3'; $Script:FakeDb.LedgerSkip = $true
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $pc -Plan $plan033
Assert-True -Name 'P7. exit 0 and the version landed, but the MANDATORY row missing: NOT reported as success' -Condition (-not $r.Succeeded -and @($r.PostChainPending) -contains $Script:SeedLedger)

$planPost = Resolve-DeltaSchemaMigrationPlan -Contract $pc -DatabaseExists $true -DatabaseInitialized $true -CurrentVersion '0.3.4' -PendingPostChainSteps $mandatoryPc
& $newDb '0.3.4'; $Script:FakeDb.PublishedSeed = $true
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $pc -Plan $planPost
Assert-True -Name 'P7. post-chain only (0.3.4, seed row missing): succeeds without input, version unchanged, DatabaseChanged' -Condition ($r.Succeeded -and $r.VersionBefore -eq '0.3.4' -and $r.VersionAfter -eq '0.3.4' -and $r.DatabaseChanged -and @($Script:FakeDb.Ledger) -contains $Script:SeedLedger)
& $newDb '0.3.4'
$r = Invoke-DeltaSchemaMigration -Connection $conn -DatabaseName 'delta_db' -Contract $pc -Plan $planPost -SessionSettings $wrong
Assert-True -Name 'P7. post-chain only, wrong supplied value: rolled back, verified unchanged (no ledger row added)' -Condition (-not $r.Succeeded -and -not $r.DatabaseChanged -and $r.FailureKind -eq 'OperatorInputIncorrect')
Assert-Equal -Name 'P7. an unrelated SQL failure has no operator FailureKind' -Expected '' -Actual "$(Get-DeltaMigrationFailureKind -Output @('ERROR:  relation ""x"" does not exist'))"
Assert-Equal -Name 'P7. NOTICE lines are parsed from psql output (with and without the file prefix)' -Expected 'a b|c' -Actual ((Get-DeltaPsqlNotices -Output @('psql:f.sql:3: NOTICE:  a b', 'x', 'NOTICE:  c', 'NOTICE:  a b')) -join '|')

# P8. upgrade_database.ps1 Update-DeltaDatabase: unattended - never asks, optional sweep never blocks
$Script:ReadHostCalls = 0
function Read-Host { param([string]$Prompt, [switch]$AsSecureString) $Script:ReadHostCalls++; throw "Read-Host must not be called during an upgrade (prompt: $Prompt)" }
$Script:DeltaRuntimeRoot = $pcRoot
$singleRuns = { @($Script:PgCalls | Where-Object { $_.Arguments -contains '--single-transaction' }).Count }

& $newDb '0.3.3'; $Script:FakeDb.PublishedSeed = $true; $Script:Console.Clear(); $Script:ReadHostCalls = 0
& $upd @{ ExpectedFromVersion = '0.3.3'; ExpectedTargetVersion = '0.3.4' }
$said = $Script:Console -join ' '
Assert-True -Name 'P8. 0.3.3 with password accounts, no input: ONE run, migrated, nothing asked' -Condition ($Script:ReadHostCalls -eq 0 -and (& $singleRuns) -eq 1 -and $Script:FakeDb.Version -eq '0.3.4' -and $said -match 'Database migrated successfully')
Assert-True -Name 'P8. ... reports the mandatory step verified and the optional sweep skipped (not required)' -Condition ($said -match "Mandatory post-chain steps verified as recorded: $($Script:SeedLedger)" -and $said -match "Optional post-chain step\(s\) skipped, not required: $($Script:SweepLedger)" -and $said -match 'Database notice: Optional super-admin password sweep skipped')
Assert-True -Name 'P8. ... lists the published-seed account left without password login, changing nothing' -Condition ($said -match 'cannot log in with a password' -and $said -match 'admin@admin\.com' -and $said -match 'Reset administrator password')
Assert-True -Name 'P8. ... the only writes were the migration run (no account reset/recreate)' -Condition (@($Script:PgCalls | Where-Object { ($_.Arguments -join ' ') -match '(?i)(UPDATE|INSERT INTO)\s+public\.super_admin_users' }).Count -eq 0)
Assert-True -Name 'P8. ... plan lists each post-chain step as mandatory/optional' -Condition ($said -match "post-chain \(optional\): $([regex]::Escape($Script:RemediationFile))" -and $said -match "post-chain \(mandatory\): $([regex]::Escape($Script:SeedRemediationFile))")

& $newDb '0.3.4'; $Script:FakeDb.LedgerExists = $true; $Script:FakeDb.Ledger = @($Script:SeedLedger); $Script:Console.Clear()
& $upd @{ ExpectedFromVersion = '0.3.4'; ExpectedTargetVersion = '0.3.4' }
Assert-True -Name 'P8. Current with ONLY the optional sweep marker absent: already current, NO backup-worthy run, nothing asked' -Condition ($Script:ReadHostCalls -eq 0 -and (& $singleRuns) -eq 0 -and ($Script:Console -join ' ') -match 'Database already current' -and ($Script:Console -join ' ') -match "Optional, not recorded : $($Script:SweepLedger) \(not required\)")
& $upd
Assert-True -Name 'P8. ... and again on a second run (idempotent: never re-forced)' -Condition ((& $singleRuns) -eq 0)

& $newDb '0.3.4'; $Script:FakeDb.LedgerExists = $true; $Script:FakeDb.Ledger = @($Script:SweepLedger); $Script:FakeDb.PublishedSeed = $true; $Script:Console.Clear()
& $upd @{ ExpectedFromVersion = '0.3.4'; ExpectedTargetVersion = '0.3.4' }
Assert-True -Name 'P8. 0.3.4 with the MANDATORY seed remediation missing: post-chain-only run, applied without asking' -Condition ($Script:ReadHostCalls -eq 0 -and (& $singleRuns) -eq 1 -and @($Script:FakeDb.Ledger) -contains $Script:SeedLedger -and ($Script:Console -join ' ') -match 'already at schema 0\.3\.4, but post-chain')

& $newDb '0.3.3'; $Script:FakeDb.SweepRequiresInput = $true; $Script:Console.Clear()
Assert-Throws -Name 'P8. an artifact whose sweep refuses without input: FAILED, rolled back, unchanged, explained (never prompts)' -Action { & $upd } -MessagePattern '(?s)rolled back\. Database ''delta_db'' is unchanged at schema 0\.3\.3.*refused to run without operator input.*never collects that value'
Assert-True   -Name 'P8. ... exactly one attempt, no prompt, no ledger row' -Condition ((& $singleRuns) -eq 1 -and $Script:ReadHostCalls -eq 0 -and @($Script:FakeDb.Ledger).Count -eq 0)

& $newDb '0.3.3'; $Script:FakeDb.SuperAdminPasswords = $false; $Script:Console.Clear()
& $upd
Assert-True -Name 'P8. 0.3.3 without password accounts: migrated, both rows recorded, nothing skipped' -Condition ($Script:FakeDb.Version -eq '0.3.4' -and @($Script:FakeDb.Ledger) -contains $Script:SweepLedger -and @($Script:FakeDb.Ledger) -contains $Script:SeedLedger -and ($Script:Console -join ' ') -notmatch 'skipped, not required')
Remove-Item function:\Read-Host
$upgradeSrc = Get-Content -LiteralPath $upgradePath -Raw
Assert-True -Name 'P8. upgrade_database.ps1 has no former-password prompt and passes no session settings' -Condition ($upgradeSrc -notmatch 'Read-DeltaLegacySuperAdminPassword' -and $upgradeSrc -notmatch '-SessionSettings' -and (Get-Content -LiteralPath (Join-Path $Script:RepoRoot "lib\DeltaDatabaseMigration.ps1") -Raw) -notmatch "function Read-DeltaLegacySuperAdminPassword")

# P9. The real Invoke-DeltaPgCommand: PGOPTIONS only for the call, escaped, restored, redacted
$probe = Join-Path $Script:Sandbox 'pgoptions-probe.ps1'
Write-TextFile -Path $probe -Text @'
param([string]$Out, [int]$Code, [string]$Echo)
$o = [ordered]@{ PGOPTIONS = $env:PGOPTIONS; PGPASSWORD_SET = [bool]$env:PGPASSWORD }
[System.IO.File]::WriteAllText($Out, ($o | ConvertTo-Json -Compress))
if ($Echo -eq 'echo') { Write-Output "FATAL:  invalid value in: $env:PGOPTIONS" }
exit $Code
'@
$psExe = Join-Path $PSHOME 'powershell.exe'
$probeOut = Join-Path $Script:Sandbox 'pgoptions-probe.json'
$runProbe = { param([int]$code, [string]$echo, [hashtable]$settings)
    $a = @{ FilePath = $psExe; Password = $Script:Secret; Arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $probe, $probeOut, "$code", $(if ($echo) { $echo } else { 'quiet' })) }
    if ($settings) { $a.SessionSettings = $settings }
    & $Script:RealPgCommand @a }
$readProbe = { Get-Content -LiteralPath $probeOut -Raw | ConvertFrom-Json }
$savedPgOptions = $env:PGOPTIONS; Remove-Item Env:\PGOPTIONS -ErrorAction SilentlyContinue
try {
    $tricky = "a b\c`td"
    $settings = @{ $Script:LegacySetting = (ConvertTo-SecureString -String $tricky -AsPlainText -Force) }
    $res = & $runProbe 0 'quiet' $settings
    $seen = & $readProbe
    Assert-Equal -Name 'P9. PGOPTIONS reaches the child as -c setting=value, spaces/backslashes/tabs escaped for libpq' -Expected "-c $($Script:LegacySetting)=a\ b\\c\`td" -Actual $seen.PGOPTIONS
    Assert-True  -Name 'P9. ... alongside PGPASSWORD, as before' -Condition ($seen.PGPASSWORD_SET -and $res.ExitCode -eq 0)
    Assert-True  -Name 'P9. PGOPTIONS is removed after a successful call' -Condition (-not (Test-Path Env:\PGOPTIONS) -and -not (Test-Path Env:\PGPASSWORD))
    $res = & $runProbe 3 'quiet' $settings
    Assert-True  -Name 'P9. PGOPTIONS is removed after a failing call (non-zero exit)' -Condition ($res.ExitCode -eq 3 -and -not (Test-Path Env:\PGOPTIONS))
    $threw = $false
    try { $null = & $Script:RealPgCommand -FilePath (Join-Path $Script:Sandbox 'no-such-psql.exe') -Arguments @('-c', 'x') -Password $Script:Secret -SessionSettings $settings } catch { $threw = $true }
    Assert-True  -Name 'P9. PGOPTIONS is removed when the client cannot even start' -Condition (-not (Test-Path Env:\PGOPTIONS) -and -not (Test-Path Env:\PGPASSWORD))
    $env:PGOPTIONS = '-c statement_timeout=0'
    $res = & $runProbe 0 'quiet' $settings
    $seen = & $readProbe
    Assert-True  -Name 'P9. an operator''s own PGOPTIONS is kept (value appended) and restored afterwards' -Condition ($seen.PGOPTIONS -like '-c statement_timeout=0 -c delta.legacy_super_admin_password=*' -and $env:PGOPTIONS -eq '-c statement_timeout=0')
    Remove-Item Env:\PGOPTIONS
    $res = & $runProbe 0 'quiet' $null
    $seen = & $readProbe
    Assert-True  -Name 'P9. no -SessionSettings: PGOPTIONS is not set at all' -Condition ([string]::IsNullOrEmpty($seen.PGOPTIONS) -and -not (Test-Path Env:\PGOPTIONS))
    $plainSettings = @{ $Script:LegacySetting = (ConvertTo-SecureString -String $secretValue -AsPlainText -Force) }
    $res = & $runProbe 1 'echo' $plainSettings
    $all = ($res.Output -join "`n")
    Assert-True  -Name 'P9. a client message echoing the value is redacted (plain and escaped forms)' -Condition ($all -match '<redacted>' -and $all -notmatch [regex]::Escape($secretValue) -and $all -notmatch [regex]::Escape((ConvertTo-DeltaPgOptionsValue -Value $secretValue)))
    Assert-Throws -Name 'P9. an empty operator value is refused before anything runs' -Action { & $runProbe 0 'quiet' @{ $Script:LegacySetting = (New-Object System.Security.SecureString) } } -MessagePattern 'empty value'
    Assert-Throws -Name 'P9. a setting name that is not a plain dotted name is refused' -Action { & $runProbe 0 'quiet' @{ 'x -c log_statement=all' = (ConvertTo-SecureString -String 'v' -AsPlainText -Force) } } -MessagePattern 'not a plain dotted setting name'
    Assert-True  -Name 'P9. ... and still leaves no PGOPTIONS behind' -Condition (-not (Test-Path Env:\PGOPTIONS))
}
finally {
    if ($null -ne $savedPgOptions) { $env:PGOPTIONS = $savedPgOptions } else { Remove-Item Env:\PGOPTIONS -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $probeOut -Force -ErrorAction SilentlyContinue
}
Assert-Equal -Name 'P9. escaping: backslash doubled, whitespace backslash-escaped, nothing else touched' -Expected 'p\\q\ r''s"' -Actual (ConvertTo-DeltaPgOptionsValue -Value 'p\q r''s"')

# P10. Admin account create-or-update
$sql = (Get-DeltaAdminAccountUpsertSql -Email 'admin@admin.com') -join "`n"
Assert-True -Name 'P10. admin SQL is INSERT ... ON CONFLICT (email) DO UPDATE SET password = EXCLUDED.password RETURNING email' -Condition ($sql -match '(?s)INSERT INTO public\.super_admin_users \(first_name, last_name, email, password\)\s+VALUES \(''admin'', ''admin'', ''admin@admin\.com'', crypt\(:''password'', gen_salt\(''bf'', 10\)\)\)\s+ON CONFLICT \(email\) DO UPDATE SET password = EXCLUDED\.password\s+RETURNING email;')
Assert-True -Name 'P10. ... the password comes from \getenv into the quoted :''password'' variable, never inline' -Condition ($sql -match '^\\getenv password DELTA_ADMIN_NEW_PASSWORD' -and $sql -notmatch "crypt\('")
Assert-True -Name 'P10. ... a quote in the email is escaped' -Condition (((Get-DeltaAdminAccountUpsertSql -Email "o'neil@x") -join ' ') -match "'o''neil@x'")
$initText = Get-Content -LiteralPath (Join-Path $Script:RepoRoot 'init_db.ps1') -Raw
$setupText = Get-Content -LiteralPath $setupPath -Raw
Assert-True -Name 'P10. init_db.ps1 and the setup.ps1 reset flow both use the create-or-update, no UPDATE-only admin statement left' -Condition ($initText -match 'Get-DeltaAdminAccountUpsertSql' -and $setupText -match 'Get-DeltaAdminAccountUpsertSql' -and $initText -notmatch 'UPDATE public\.super_admin_users' -and $setupText -notmatch 'UPDATE public\.super_admin_users')
Assert-True -Name 'P10. init_db.ps1 verifies the schema''s post-chain ledger rows after restore' -Condition ($initText -match 'Get-DeltaPostChainState' -and $initText -match 'SeedIncludes')
$initPath = Join-Path $Script:RepoRoot 'init_db.ps1'
. ([scriptblock]::Create((Import-FunctionFromScript -Path $initPath -FunctionName 'Read-DeltaAdministratorPasswordMethod')))
$Script:ReadHostAnswers = New-Object System.Collections.Generic.Queue[string]
function Read-Host { param([string]$Prompt, [switch]$AsSecureString) return $Script:ReadHostAnswers.Dequeue() }
foreach ($case in @(@{ In = @(''); Out = 'Generate' }, @{ In = @('1'); Out = 'Generate' }, @{ In = @('2'); Out = 'Manual' }, @{ In = @('x', '2'); Out = 'Manual' })) {
    $Script:ReadHostAnswers.Clear(); foreach ($a in $case.In) { $Script:ReadHostAnswers.Enqueue($a) }
    Assert-Equal -Name "P10. fresh install password method: answers [$($case.In -join '|')] -> $($case.Out)" -Expected $case.Out -Actual (Read-DeltaAdministratorPasswordMethod)
}
Remove-Item function:\Read-Host
$setAdminText = Import-FunctionFromScript -Path $initPath -FunctionName 'Set-DeltaAdministratorPassword'
Assert-True -Name 'P10. fresh install offers the reset flow''s secure generator (New-DeltaRandomPassword -ByteLength 15 = 20 characters) as the default' -Condition ($setAdminText -match 'Read-DeltaAdministratorPasswordMethod' -and $setAdminText -match 'New-DeltaRandomPassword -ByteLength 15' -and (Import-FunctionFromScript -Path $initPath -FunctionName 'Read-DeltaAdministratorPasswordMethod') -match '1\. Generate a secure password \(recommended\)')
Assert-True -Name 'P10. ... the generated password is shown once, only after the account was stored' -Condition ($setAdminText.IndexOf('Write-Host $generatedPlain') -gt $setAdminText.IndexOf("Administrator account configured successfully") -and $setAdminText.IndexOf("Administrator account configured successfully") -gt 0)
Assert-Equal -Name 'P10. ... the generator yields exactly 20 characters' -Expected 20 -Actual (New-DeltaRandomPassword -ByteLength 15).Length
$libDbText = Get-Content -LiteralPath (Join-Path $Script:RepoRoot 'lib\DeltaDatabaseMigration.ps1') -Raw
Assert-True -Name 'P10. the installer has no former-password prompt any more (official 0.3.4 upgrades run unattended)' -Condition ($libDbText -notmatch 'function (Read-DeltaLegacySuperAdminPassword|Test-DeltaOperatorPromptAvailable)' -and (Get-Content -LiteralPath $setupPath -Raw) -notmatch 'Read-DeltaLegacySuperAdminPassword')
$resetText = Import-FunctionFromScript -Path $setupPath -FunctionName 'Invoke-DeltaAdminPasswordReset'
Assert-True -Name 'P10. reset flow offers to create a missing account (explicit yes, no Stop-Setup on "does not exist")' -Condition ($resetText -match 'Read-DeltaYesNoConfirmation' -and $resetText -match 'Create it now' -and $resetText -notmatch [regex]::Escape("Stop-Setup `"The administrator account '`$adminEmail' does not exist"))
$upgradeText = Get-Content -LiteralPath $upgradePath -Raw
Assert-True -Name 'P10. upgrade_database.ps1 never writes super_admin_users itself' -Condition ($upgradeText -notmatch '(?i)(UPDATE|INSERT INTO)\s+public\.super_admin_users' -and $upgradeText -notmatch 'Get-DeltaAdminAccountUpsertSql')

# P11. setup.ps1 wiring
foreach ($fn in 'Resolve-DeltaDatabasePlan', 'Invoke-DeltaDatabaseUpgrade', 'Confirm-DeltaDeploymentActivated', 'Show-DeltaDisabledAdminAccountNotice') {
    . ([scriptblock]::Create((Import-FunctionFromScript -Path $setupPath -FunctionName $fn)))
}
function New-DeltaDeploymentBackup { param($Connection) $Script:BackupCalls++ }
$Script:DeltaArtifactContract = $pc
$Script:DeltaRuntimeRoot = New-FakeAppRoot -Name 'app-p11' -Version '0.3.4'
& $resetPlan; & $newDb '0.3.4'; $Script:PostgresReuseMode = $true; $Script:FakeUrlComponents = [pscustomobject]@{ DatabaseName = 'delta_db' }; $Script:Console.Clear()
Resolve-DeltaDatabasePlan
Assert-True -Name 'P11. setup: database at 0.3.4 with the mandatory seed remediation pending -> post-chain-only Migrate, backed up' -Condition ($Script:DeltaDatabasePlan.Action -eq 'Migrate' -and $Script:DeltaDatabasePlan.PostChainOnly -and $Script:BackupCalls -eq 1)
Assert-True -Name 'P11. ... shows the mandatory step, reports the optional one as not required, and announces NO password prompt' -Condition (($Script:Console -join ' ') -match "post-chain: $([regex]::Escape($Script:SeedRemediationFile)) \(mandatory" -and ($Script:Console -join ' ') -match 'not required, no input is asked for' -and ($Script:Console -join ' ') -notmatch 'asked for the former default')
& $resetPlan; & $newDb '0.3.4'; $Script:FakeDb.LedgerExists = $true; $Script:FakeDb.Ledger = @($Script:SeedLedger); $Script:PostgresReuseMode = $true; $Script:FakeUrlComponents = [pscustomobject]@{ DatabaseName = 'delta_db' }; $Script:Console.Clear()
Resolve-DeltaDatabasePlan
Assert-True -Name 'P11. setup: 0.3.4 with only the optional sweep marker absent -> Current, NOT re-migrated (backup still taken as for any update)' -Condition ($Script:DeltaDatabasePlan.Action -eq 'Current' -and -not $Script:DeltaDatabasePlan.PostChainOnly -and (@($Script:DeltaPostChainRecordedBefore) -join ',') -eq $Script:SeedLedger)
& $resetPlan; & $newDb '0.3.4'; $Script:PostgresReuseMode = $false; $Script:FakeUrlComponents = $null; $Script:FakeExistingChoice = 'Keep'
Assert-Throws -Name 'P11. setup: Keep is refused while a post-chain step is pending' -Action { Resolve-DeltaDatabasePlan } -MessagePattern 'have not been applied to it yet'
& $resetPlan; & $newDb '0.3.4'; $Script:FakeDb.LedgerExists = $true; $Script:FakeDb.Ledger = @($Script:SeedLedger); $Script:FakeExistingChoice = 'Keep'
Resolve-DeltaDatabasePlan
Assert-True -Name 'P11. setup: Keep accepted once every MANDATORY post-chain step is recorded (optional sweep marker absent)' -Condition ($Script:DeltaDatabaseDecision -eq 'Keep' -and $Script:DeltaDatabasePlan.Action -eq 'Current')
$Script:FakeExistingChoice = 'Upgrade'; $Script:PostgresReuseMode = $true

# Invoke-DeltaDatabaseUpgrade: post-chain-only success counts as a database change
$Script:ProjectRoot = $fakeRoot
$Script:DeltaDatabasePlan = $planPost
$Script:DeltaDeploymentState = New-DeltaDeploymentState
$Script:DeltaPostChainRecordedBefore = @()
& $newDb '0.3.4'; $fdb = $Script:FakeDb
$global:DeltaTestUpgradeHook = { $fdb.LedgerExists = $true; $fdb.Ledger = @('disable_published_super_admin_seeds'); $fdb.DisabledAccounts = @('admin@admin.com') }.GetNewClosure(); $global:DeltaTestUpgradeExit = 0
Invoke-DeltaDatabaseUpgrade -DatabaseName 'delta_db' -SuperuserPassword $Script:Secret
Assert-True -Name 'P11. setup: post-chain-only migration that committed is recorded as DatabaseChanged (no automatic file rollback)' -Condition ($Script:DeltaDeploymentState.DatabaseMutationStarted -and $Script:DeltaDeploymentState.DatabaseChanged -and $Script:DeltaDeploymentState.DatabaseVersionAfter -eq '0.3.4')
Assert-Equal -Name 'P11. setup: disabled super-admin accounts are read after the upgrade (read-only)' -Expected 'admin@admin.com' -Actual ($Script:DeltaDisabledSuperAdminAccounts -join ',')
Assert-Equal -Name 'P11. ... and the run records WHICH post-chain rows it committed (for the rollback security note)' -Expected $Script:SeedLedger -Actual (@($Script:DeltaDeploymentState.PostChainApplied) -join ',')
$Script:DeltaDeploymentState = New-DeltaDeploymentState
$Script:DeltaPostChainRecordedBefore = @($Script:SeedLedger)
& $newDb '0.3.4'; $Script:FakeDb.LedgerExists = $true; $Script:FakeDb.Ledger = @($Script:SeedLedger); $fdb = $Script:FakeDb
$global:DeltaTestUpgradeHook = { $fdb.Ledger = @('disable_published_super_admin_seeds', 'disable_legacy_super_admin_password') }.GetNewClosure(); $global:DeltaTestUpgradeExit = 0
Invoke-DeltaDatabaseUpgrade -DatabaseName 'delta_db' -SuperuserPassword $Script:Secret
Assert-True -Name 'P11. setup: a newly recorded OPTIONAL row is still a committed database change' -Condition ($Script:DeltaDeploymentState.DatabaseChanged -and (@($Script:DeltaDeploymentState.PostChainApplied) -join ',') -eq $Script:SweepLedger) -Detail "changed=$($Script:DeltaDeploymentState.DatabaseChanged) applied=$(@($Script:DeltaDeploymentState.PostChainApplied) -join ',') ledger=$(@($Script:FakeDb.Ledger) -join ',') before=$(@($Script:DeltaPostChainRecordedBefore) -join ',')"
$Script:DeltaPostChainRecordedBefore = @()
$Script:DeltaDeploymentState = New-DeltaDeploymentState
& $newDb '0.3.4'
$global:DeltaTestUpgradeHook = { }; $global:DeltaTestUpgradeExit = 1
Assert-Throws -Name 'P11. setup: post-chain-only migration that failed stops setup' -Action { Invoke-DeltaDatabaseUpgrade -DatabaseName 'delta_db' -SuperuserPassword $Script:Secret }
Assert-True   -Name 'P11. ... rolled back: DatabaseChanged stays false (ledger re-read)' -Condition ($Script:DeltaDeploymentState.DatabaseMutationStarted -and -not $Script:DeltaDeploymentState.DatabaseChanged)
$Script:ProjectRoot = $savedRoot

# Confirm-DeltaDeploymentActivated: version AND ledger
$Script:DeltaRuntimeRoot = $pcRoot
$Script:DeltaDatabaseName = 'delta_db'
$Script:DeltaSkipManagedInstanceRestart = $false
$Script:DeltaDeploymentState = New-DeltaDeploymentState
& $newDb '0.3.4'
Assert-Throws -Name 'P11. activation refused when the database is at 0.3.4 but the MANDATORY seed remediation is not recorded' -Action { Confirm-DeltaDeploymentActivated } -MessagePattern 'not recorded in delta_migrations\.applied: disable_published_super_admin_seeds.'
$Script:FakeDb.LedgerExists = $true; $Script:FakeDb.Ledger = @($Script:SeedLedger); $Script:Console.Clear()
Confirm-DeltaDeploymentActivated
Assert-True -Name 'P11. activation verified with the mandatory row only (optional sweep marker absent is NOT incomplete)' -Condition ($Script:DeltaDeploymentState.Activated -and ($Script:Console -join ' ') -match "Optional: $($Script:SweepLedger) not applied \(not required\)")

# Show-DeltaDisabledAdminAccountNotice: explicit consent only
$Script:DeltaAdminAccountEmail = 'admin@admin.com'
$Script:ResetCalls = 0
function Invoke-DeltaAdminPasswordReset { $Script:ResetCalls++; if ($Script:ResetThrows) { throw 'reset failed for test' } }
function Read-DeltaYesNoConfirmation { param([scriptblock]$Body) & $Body; return $Script:FakeYes }
$Script:ResetThrows = $false
$Script:DeltaDisabledSuperAdminAccounts = @(); $Script:FakeYes = $true; $Script:Console.Clear()
Show-DeltaDisabledAdminAccountNotice
Assert-True -Name 'P11. no disabled accounts: no notice, no offer' -Condition ($Script:ResetCalls -eq 0 -and $Script:Console.Count -eq 0)
$Script:DeltaDisabledSuperAdminAccounts = @('admin@admin.com'); $Script:FakeYes = $false; $Script:Console.Clear()
Show-DeltaDisabledAdminAccountNotice
Assert-True -Name 'P11. disabled account, operator declines (default): told, nothing reset' -Condition ($Script:ResetCalls -eq 0 -and ($Script:Console -join ' ') -match 'can no longer log in' -and ($Script:Console -join ' ') -match 'No account was changed')
$Script:FakeYes = $true
Show-DeltaDisabledAdminAccountNotice
Assert-Equal -Name 'P11. operator says yes: the existing reset flow runs (with its own confirmation)' -Expected 1 -Actual $Script:ResetCalls
$Script:ResetThrows = $true; $Script:Console.Clear()
Show-DeltaDisabledAdminAccountNotice
Assert-True -Name 'P11. a failing reset never turns the completed update into a failure' -Condition (($Script:Console -join ' ') -match 'The update completed, but the administrator password was not reset')
Remove-Item function:\Invoke-DeltaAdminPasswordReset, function:\Read-DeltaYesNoConfirmation

# P12. The operator value never appears anywhere this suite captured
$everything = (@($Script:Console) + @($Script:PgCalls | ForEach-Object { $_.Arguments -join ' ' })) -join "`n"
Assert-True -Name 'P12. the former default value used in these tests appears in no console line and no argument list' -Condition ($everything -notmatch [regex]::Escape($secretValue))
Assert-True -Name 'P12. no session setting is ever passed on a command line (-c delta.* / --set)' -Condition (@($Script:PgCalls | Where-Object { ($_.Arguments -join ' ') -match 'delta\.legacy_super_admin_password' }).Count -eq 0)

# ---------------------------------------------------------------------------
# Live database (opt-in, disposable test machine only)
# ---------------------------------------------------------------------------

if ($LiveDatabase) {
    ${function:Invoke-DeltaPgCommand} = $Script:RealPgCommand
    if (-not $PostgresBinDirectory -or -not $PostgresPassword -or -not $FromArtifact -or -not $ToArtifact) {
        throw '-LiveDatabase needs -PostgresBinDirectory, -PostgresPassword, -FromArtifact and -ToArtifact.'
    }
    $skip = { param($name, $why) Microsoft.PowerShell.Utility\Write-Host "[SKIP] $name - $why" -ForegroundColor Yellow; $Script:Skips++ }
    $info = { param($text) Microsoft.PowerShell.Utility\Write-Host "[INFO] $text" -ForegroundColor Cyan }
    $live = New-DeltaPgConnection -BinDirectory $PostgresBinDirectory -PostgresHost $PostgresHost -Port $PostgresPort -Username $PostgresUser -Password $PostgresPassword
    $fromDir = Expand-ArtifactForTest -Path $FromArtifact
    $toDir   = Expand-ArtifactForTest -Path $ToArtifact
    $fromC = Get-DeltaArtifactSchemaContract -RuntimeDirectory $fromDir
    $toC   = Get-DeltaArtifactSchemaContract -RuntimeDirectory $toDir
    Assert-True -Name "L. -FromArtifact ($($fromC.PackageVersion)) contract is valid" -Condition $fromC.IsValid -Detail (($fromC.Errors) -join '; ')
    Assert-True -Name "L. -ToArtifact ($($toC.PackageVersion)) contract is valid" -Condition $toC.IsValid -Detail (($toC.Errors) -join '; ')
    $suffix = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $dbMain    = "${ScratchPrefix}_$suffix"
    $dbRestore = "${ScratchPrefix}_${suffix}_restore"
    $dbFresh   = "${ScratchPrefix}_${suffix}_fresh"
    $dbTarget  = "${ScratchPrefix}_${suffix}_target"
    & $info "scratch databases: $dbMain, $dbRestore, $dbFresh, $dbTarget (all dropped at the end)"
    $createdb = Join-Path $PostgresBinDirectory 'createdb.exe'
    $dropdb   = Join-Path $PostgresBinDirectory 'dropdb.exe'
    $psql     = Join-Path $PostgresBinDirectory 'psql.exe'
    $base = @('-h', $PostgresHost, '-p', $PostgresPort, '-U', $PostgresUser)
    $q = { param($db, $sql) ((Invoke-DeltaPsqlQuery -Connection $live -DatabaseName $db -Sql $sql).Output -join "`n").Trim() }
    $schemaSignature = "SELECT md5(string_agg(table_name || '.' || column_name || ':' || data_type, ',' ORDER BY table_name, column_name)) FROM information_schema.columns WHERE table_schema = 'public';"
    $adminSig   = "SELECT coalesce(md5(string_agg(email || ':' || password, ',' ORDER BY email)), 'none') FROM public.super_admin_users;"
    $adminCount = 'SELECT count(*) FROM public.super_admin_users;'
    $blankCount = "SELECT count(*) FROM public.super_admin_users WHERE password = '';"
    $hasPost    = @($toC.PostChainSteps).Count -gt 0
    $setting    = $Script:DeltaLegacySuperAdminPasswordSetting
    $wrongValue = ConvertTo-SecureString -String 'delta-live-test-not-the-former-default' -AsPlainText -Force

    # The CORRECT value: only from an interactive operator, never from a file
    # or an argument string. Without it the correct-value cases are SKIPPED.
    $correct = $null
    if ($hasPost) {
        if ($LegacySuperAdminPassword -and $LegacySuperAdminPassword.Length -gt 0) { $correct = $LegacySuperAdminPassword }
        elseif ($PromptLegacySuperAdminPassword) {
            Microsoft.PowerShell.Utility\Write-Host 'Enter the former default super-admin password from your authorized release records.'
            Microsoft.PowerShell.Utility\Write-Host 'Masked; used only for this test run against scratch databases; never stored or displayed. Empty skips the correct-value cases.'
            $v = Read-Host -Prompt 'Former default super-admin password' -AsSecureString
            if ($v -and $v.Length -gt 0) { $correct = $v }
        }
    }

    # Every migration attempt: a verified backup first, then the real
    # Invoke-DeltaSchemaMigration (operator value via -SessionSettings only).
    $migrate = {
        param($db, $contract, $plan, $secure, $tag)
        $bk = Backup-DeltaDatabase -Connection $live -DatabaseName $db -DestinationFile (Join-Path $Script:Sandbox "live-$db-$tag.dump")
        Assert-True -Name "L. [$tag] verified backup taken before the migration attempt" -Condition $bk.Succeeded -Detail $bk.Error
        if (-not $bk.Succeeded) { return $null }
        $a = @{ Connection = $live; DatabaseName = $db; Contract = $contract; Plan = $plan }
        if ($secure) { $a.SessionSettings = @{ $setting = $secure } }
        return (Invoke-DeltaSchemaMigration @a)
    }
    $planFor = {
        param($db, $contract)
        $s = Get-DeltaDatabaseSchemaState -Connection $live -DatabaseName $db
        $p = Get-DeltaPostChainState -Connection $live -DatabaseName $db -Contract $contract
        return (Resolve-DeltaSchemaMigrationPlan -Contract $contract -DatabaseExists $true -DatabaseInitialized $s.Initialized -CurrentVersion $s.Version -PendingPostChainSteps @($p.Pending))
    }
    $pending = { param($db) @((Get-DeltaPostChainState -Connection $live -DatabaseName $db -Contract $toC).Pending).Count }
    $optionalUnrecorded = { param($db) (@((Get-DeltaPostChainState -Connection $live -DatabaseName $db -Contract $toC).OptionalUnrecorded) | ForEach-Object { $_.LedgerName }) -join ',' }
    $ledgerRows = { param($db) if ((& $q $db "SELECT (to_regclass('delta_migrations.applied') IS NOT NULL);") -eq 't') { & $q $db "SELECT coalesce(string_agg(name, ',' ORDER BY name), '') FROM delta_migrations.applied;" } else { '(no ledger table)' } }
    # Published seed fingerprints: read from the To artifact's own mandatory
    # step (SHA-256 of the published bcrypt strings - public release data).
    $seedFingerprints = @()
    foreach ($p in @(Get-DeltaMandatoryPostChainSteps -Contract $toC)) {
        $seedFingerprints += @([regex]::Matches((Get-Content -LiteralPath $p.Path -Raw), "'([0-9a-f]{64})'") | ForEach-Object { $_.Groups[1].Value })
    }
    $fpList = ($seedFingerprints | Select-Object -Unique | ForEach-Object { "'$_'" }) -join ', '
    $publishedCount = { param($db) if (-not $fpList) { '0' } else { & $q $db "SELECT count(*) FROM public.super_admin_users WHERE encode(sha256(convert_to(password, 'UTF8')), 'hex') IN ($fpList);" } }
    # A published seed string as shipped in the From artifact's own schema
    # (public release data, e.g. v0.3.3's admin@admin.com row), if any.
    $publishedSeed = $null
    foreach ($m in [regex]::Matches((Get-Content -LiteralPath $fromC.SeedScriptPath -Raw), '\$2[aby]\$\d\d\$[./A-Za-z0-9]{53}')) {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $hex = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($m.Value))) -replace '-', '').ToLowerInvariant() } finally { $sha.Dispose() }
        if ($seedFingerprints -contains $hex) { $publishedSeed = $m.Value; break }
    }
    # Runs a psql script with one extra variable in that child's environment
    # only (the administrator password, a TEST-ONLY generated value).
    $runWithAdminPassword = {
        param($db, [string[]]$lines, [string]$plainPw)
        $f = Join-Path $Script:Sandbox "live-admin-$([guid]::NewGuid().ToString('N')).sql"
        Set-Content -LiteralPath $f -Encoding utf8 -Value $lines
        $prevPg = $env:PGPASSWORD; $prevA = $env:DELTA_ADMIN_NEW_PASSWORD; $eap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $env:PGPASSWORD = ConvertTo-PlainText -SecureString $PostgresPassword
            $env:DELTA_ADMIN_NEW_PASSWORD = $plainPw
            $out = & $psql @base -d $db --no-psqlrc --set ON_ERROR_STOP=on --tuples-only --no-align --quiet -f $f 2>&1
            $code = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $eap
            if ($null -eq $prevPg) { Remove-Item Env:\PGPASSWORD -ErrorAction SilentlyContinue } else { $env:PGPASSWORD = $prevPg }
            if ($null -eq $prevA) { Remove-Item Env:\DELTA_ADMIN_NEW_PASSWORD -ErrorAction SilentlyContinue } else { $env:DELTA_ADMIN_NEW_PASSWORD = $prevA }
            Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
        }
        return [pscustomobject]@{ ExitCode = $code; Output = @(Hide-DeltaSecretText -Lines @($out | ForEach-Object { "$_" } | Where-Object { $_.Trim() }) -Secrets @($plainPw)) }
    }
    $restoreSchema = {
        param($db, $seedPath)
        $r = Invoke-DeltaPgCommand -FilePath $psql -Password $PostgresPassword -Arguments ($base + @('-d', $db, '--set', 'ON_ERROR_STOP=on', '-q', '-f', $seedPath))
        return $r
    }

    try {
        foreach ($db in $dbMain, $dbFresh) {
            $r = Invoke-DeltaPgCommand -FilePath $createdb -Password $PostgresPassword -Arguments ($base + @($db))
            Assert-True -Name "L. created scratch database $db" -Condition ($r.ExitCode -eq 0) -Detail ($r.Output -join ' ')
        }

        # ---- L1. Upgrade: From schema -> To schema (unattended) ------------
        $r = & $restoreSchema $dbMain $fromC.SeedScriptPath
        Assert-True  -Name "L1. $($fromC.PackageVersion) schema restored" -Condition ($r.ExitCode -eq 0) -Detail (($r.Output | Select-Object -Last 5) -join ' ')
        Assert-Equal -Name "L1. restored schema is at the $($fromC.PackageVersion) contract target" -Expected $fromC.TargetSchemaVersion -Actual (& $q $dbMain 'SELECT version_no FROM dts_system_info;')
        $null = & $q $dbMain "CREATE TABLE zz_migration_marker (id int PRIMARY KEY, note text); INSERT INTO zz_migration_marker SELECT g, 'row ' || g FROM generate_series(1, 50) g;"
        # a ROTATED super-admin password (random, test-only, nobody knows it): must survive
        $null = & $q $dbMain "INSERT INTO public.super_admin_users (first_name, last_name, email, password) VALUES ('live', 'rotated', 'delta-live-rotated@example.invalid', crypt(gen_random_uuid()::text, gen_salt('bf', 10)));"
        $rotatedSql = "SELECT password FROM public.super_admin_users WHERE email = 'delta-live-rotated@example.invalid';"
        $rotatedBefore = & $q $dbMain $rotatedSql
        $markerSql = "SELECT md5(string_agg(id || ':' || note, ',' ORDER BY id)) FROM zz_migration_marker;"
        $markerBefore = & $q $dbMain $markerSql
        $sigBefore = & $q $dbMain $schemaSignature
        $adminBefore = & $q $dbMain $adminSig
        $ledgerBefore = & $ledgerRows $dbMain
        $publishedBefore = & $publishedCount $dbMain
        & $info "$($fromC.PackageVersion) database: $(& $q $dbMain $adminCount) super-admin row(s), $(& $q $dbMain $blankCount) without password, $publishedBefore still on a published seed"
        $unchanged = {
            param($label, $res)
            Assert-True  -Name "L1. [$label] rolled back: DatabaseChanged false, version still $($fromC.TargetSchemaVersion)" -Condition ($res -and -not $res.DatabaseChanged -and (& $q $dbMain 'SELECT version_no FROM dts_system_info;') -eq $fromC.TargetSchemaVersion)
            Assert-Equal -Name "L1. [$label] schema signature identical to before" -Expected $sigBefore -Actual (& $q $dbMain $schemaSignature)
            Assert-Equal -Name "L1. [$label] data intact" -Expected $markerBefore -Actual (& $q $dbMain $markerSql)
            Assert-Equal -Name "L1. [$label] super-admin rows untouched" -Expected $adminBefore -Actual (& $q $dbMain $adminSig)
            Assert-Equal -Name "L1. [$label] ledger untouched" -Expected $ledgerBefore -Actual (& $ledgerRows $dbMain)
        }

        if (@($toC.Steps).Count -gt 0) {
            $broken = Join-Path $Script:Sandbox 'live-broken'
            Copy-Item -LiteralPath $toDir -Destination $broken -Recurse
            $lastStep = @($toC.Steps)[-1]
            [System.IO.File]::AppendAllText((Join-Path $broken "dts_database\$($lastStep.File)"), "`nSELECT delta_injected_failure_does_not_exist();`n")
            $brokenC = Get-DeltaArtifactSchemaContract -RuntimeDirectory $broken
            $plan = & $planFor $dbMain $brokenC
            Assert-Equal -Name "L1. plan $($fromC.TargetSchemaVersion) -> $($toC.TargetSchemaVersion) is a Migrate" -Expected 'Migrate' -Actual $plan.Action
            $res = & $migrate $dbMain $brokenC $plan $null 'injected-failure'
            Assert-True -Name 'L1. [injected failure in the last chain step] migration fails' -Condition ($res -and -not $res.Succeeded)
            & $unchanged 'injected failure' $res
        }

        $dump = Join-Path $Script:Sandbox "live-$dbMain.dump"
        $b = Backup-DeltaDatabase -Connection $live -DatabaseName $dbMain -DestinationFile $dump
        Assert-True -Name 'L1. verified backup of the pre-migration database (kept for the restore proof)' -Condition $b.Succeeded -Detail $b.Error

        $plan = & $planFor $dbMain $toC
        Assert-Equal -Name "L1. plan for the real migration is Migrate" -Expected 'Migrate' -Actual $plan.Action
        $hasOptional = @(Get-DeltaOptionalPostChainSteps -Contract $toC).Count -gt 0
        if ($hasOptional) {
            # An INCORRECT supplied value (a test fixture, not a guess) must
            # still fail the whole transaction.
            $res = & $migrate $dbMain $toC $plan $wrongValue 'wrong-input'
            Assert-Equal -Name 'L1. [incorrect supplied value] refused as OperatorInputIncorrect' -Expected 'OperatorInputIncorrect' -Actual $(if ($res) { $res.FailureKind })
            & $unchanged 'incorrect value' $res
        }
        # The installer's way: no input at all.
        $res = & $migrate $dbMain $toC $plan $null 'unattended'
        Assert-True -Name "L1. [unattended, no input] migration $($fromC.TargetSchemaVersion) -> $($toC.TargetSchemaVersion) succeeds" -Condition ($res -and $res.Succeeded) -Detail $(if ($res) { (@($res.Output) | Select-Object -Last 6) -join ' ' })
        $migrated = [bool]($res -and $res.Succeeded)

        if ($migrated) {
            Assert-Equal -Name 'L1. ... lands on the target' -Expected $toC.TargetSchemaVersion -Actual (& $q $dbMain 'SELECT version_no FROM dts_system_info;')
            Assert-Equal -Name 'L1. ... operator data preserved' -Expected $markerBefore -Actual (& $q $dbMain $markerSql)
            Assert-Equal -Name 'L1. ... a ROTATED super-admin password is preserved byte for byte' -Expected $rotatedBefore -Actual (& $q $dbMain $rotatedSql)
            if ($hasPost) {
                Assert-Equal -Name 'L1. ... every MANDATORY post-chain row recorded' -Expected 0 -Actual (& $pending $dbMain)
                Assert-Equal -Name 'L1. ... no account is still on a published seed (disabled by the mandatory step)' -Expected '0' -Actual (& $publishedCount $dbMain)
                if ([int]$publishedBefore -gt 0) {
                    Assert-True -Name "L1. ... the $publishedBefore published-seed account(s) now have password login disabled" -Condition ([int](& $q $dbMain $blankCount) -ge [int]$publishedBefore)
                }
                if ($hasOptional) {
                    Assert-Equal -Name 'L1. ... the optional sweep SKIPPED without input: no ledger row' -Expected ((Get-DeltaOptionalPostChainSteps -Contract $toC | ForEach-Object { $_.LedgerName }) -join ',') -Actual (& $optionalUnrecorded $dbMain)
                    Assert-True  -Name 'L1. ... and said so (NOTICE surfaced)' -Condition ((@($res.Notices) -join ' ') -match 'sweep skipped') -Detail (@($res.Notices) -join ' | ')
                }
            }
            Assert-Equal -Name 'L1. ... a re-run plans Current although the optional marker is absent (idempotent, no forced re-run)' -Expected 'Current' -Actual (& $planFor $dbMain $toC).Action
            if ($hasPost) {
                # Each post-chain file again, alone, without input: no-op.
                $adminMid = & $q $dbMain $adminSig
                $ledgerMid = & $ledgerRows $dbMain
                $bk = Backup-DeltaDatabase -Connection $live -DatabaseName $dbMain -DestinationFile (Join-Path $Script:Sandbox "live-$dbMain-rerun.dump")
                Assert-True -Name 'L1. [re-run post-chain steps] verified backup taken first' -Condition $bk.Succeeded -Detail $bk.Error
                foreach ($p in @($toC.PostChainSteps)) {
                    $r = Invoke-DeltaPgCommand -FilePath $psql -Password $PostgresPassword -Arguments ($base + @('-d', $dbMain, '--no-psqlrc', '--set', 'ON_ERROR_STOP=on', '--single-transaction', '-q', '-f', $p.Path))
                    Assert-True -Name "L1. [re-run] $($p.File) again, without input: success" -Condition ($r.ExitCode -eq 0) -Detail (($r.Output | Select-Object -Last 4) -join ' ')
                }
                Assert-Equal -Name 'L1. [re-run] super-admin rows unchanged' -Expected $adminMid -Actual (& $q $dbMain $adminSig)
                Assert-Equal -Name 'L1. [re-run] ledger unchanged' -Expected $ledgerMid -Actual (& $ledgerRows $dbMain)
            }
            if ($correct -and $hasOptional) {
                & $skip 'L1. correct former default value' 'the unattended migration already completed on this database; the correct-value sweep is exercised in L3'
            }
        }
        else { & $skip 'L1. post-migration checks (target, data, ledger, Current, re-run)' 'the migration was not run to completion' }

        $pgRestore = Join-Path $PostgresBinDirectory 'pg_restore.exe'
        $r = Invoke-DeltaPgCommand -FilePath $createdb -Password $PostgresPassword -Arguments ($base + @($dbRestore))
        $r = Invoke-DeltaPgCommand -FilePath $pgRestore -Password $PostgresPassword -Arguments ($base + @('-d', $dbRestore, '--exit-on-error', $dump))
        Assert-True  -Name 'L1. the pre-migration backup restores' -Condition ($r.ExitCode -eq 0) -Detail (($r.Output | Select-Object -Last 5) -join ' ')
        Assert-Equal -Name 'L1. ... to the pre-migration schema' -Expected $fromC.TargetSchemaVersion -Actual (& $q $dbRestore 'SELECT version_no FROM dts_system_info;')
        Assert-Equal -Name 'L1. ... with the data' -Expected $markerBefore -Actual (& $q $dbRestore $markerSql)
        Assert-Equal -Name 'L1. ... and the pre-migration super-admin rows (a rollback re-enables what the upgrade disabled)' -Expected $adminBefore -Actual (& $q $dbRestore $adminSig)

        # ---- L2. Fresh To schema + administrator create-or-update ------------
        $r = & $restoreSchema $dbFresh $toC.SeedScriptPath
        Assert-True  -Name "L2. fresh $($toC.PackageVersion) schema restores in place (ON_ERROR_STOP, \ir resolved)" -Condition ($r.ExitCode -eq 0) -Detail (($r.Output | Select-Object -Last 5) -join ' ')
        $fs = Get-DeltaDatabaseSchemaState -Connection $live -DatabaseName $dbFresh
        Assert-Equal -Name 'L2. fresh database is at the contract target' -Expected $toC.TargetSchemaVersion -Actual $fs.Version
        if ($hasPost) {
            Assert-Equal -Name 'L2. fresh database recorded every MANDATORY post-chain step the schema includes' -Expected 0 -Actual (& $pending $dbFresh)
            Assert-Equal -Name 'L2. ... and, with no super-admin account yet, the optional sweep recorded itself too' -Expected '' -Actual (& $optionalUnrecorded $dbFresh)
            & $info "fresh $($toC.PackageVersion) schema seeds $(& $q $dbFresh $adminCount) super-admin row(s)"
        }
        Assert-Equal -Name 'L2. fresh database: migration check says Current' -Expected 'Current' -Actual (& $planFor $dbFresh $toC).Action
        $testPw = New-DeltaRandomPassword -ByteLength 15   # TEST-ONLY, scratch database, never printed
        foreach ($round in 1, 2) {
            $r = & $runWithAdminPassword $dbFresh (Get-DeltaAdminAccountUpsertSql -Email 'admin@admin.com') $testPw
            Assert-True -Name "L2. admin create-or-update (run $round) returns exactly admin@admin.com" -Condition ($r.ExitCode -eq 0 -and @($r.Output).Count -eq 1 -and $r.Output[0].Trim() -eq 'admin@admin.com') -Detail ($r.Output -join ' ')
        }
        Assert-Equal -Name 'L2. ... exactly one admin@admin.com row after two runs (ON CONFLICT path)' -Expected '1' -Actual (& $q $dbFresh "SELECT count(*) FROM public.super_admin_users WHERE email = 'admin@admin.com';")
        $r = & $runWithAdminPassword $dbFresh @('\getenv password DELTA_ADMIN_NEW_PASSWORD', "SELECT (password = crypt(:'password', password)) FROM public.super_admin_users WHERE email = 'admin@admin.com';") $testPw
        Assert-True -Name 'L2. ... the stored bcrypt hash verifies against the password that was set' -Condition ($r.ExitCode -eq 0 -and ($r.Output -join '').Trim() -eq 't') -Detail ($r.Output -join ' ')
        Assert-True -Name 'L2. ... stored as bcrypt ($2a$10$...), never as plain text' -Condition ((& $q $dbFresh "SELECT password ~ '^\`$2[aby]\`$10\`$' FROM public.super_admin_users WHERE email = 'admin@admin.com';") -eq 't')
        $testPw = $null

        # ---- L3. Database at the target: mandatory row missing vs optional only
        if ($hasPost) {
            $r = Invoke-DeltaPgCommand -FilePath $createdb -Password $PostgresPassword -Arguments ($base + @($dbTarget))
            Assert-True -Name "L3. created scratch database $dbTarget" -Condition ($r.ExitCode -eq 0) -Detail ($r.Output -join ' ')
            $r = & $restoreSchema $dbTarget $toC.SeedScriptPath
            Assert-True -Name "L3. $($toC.PackageVersion) schema restored" -Condition ($r.ExitCode -eq 0)
            $allNames = (@($toC.PostChainSteps) | ForEach-Object { "'$($_.LedgerName)'" }) -join ', '
            $mandNames = (@(Get-DeltaMandatoryPostChainSteps -Contract $toC) | ForEach-Object { "'$($_.LedgerName)'" }) -join ', '
            $optNames = (@(Get-DeltaOptionalPostChainSteps -Contract $toC) | ForEach-Object { "'$($_.LedgerName)'" }) -join ', '
            # a rotated password nobody knows (random, test-only) ...
            $null = & $q $dbTarget "INSERT INTO public.super_admin_users (first_name, last_name, email, password) VALUES ('live', 'rotated', 'delta-live-rotated@example.invalid', crypt(gen_random_uuid()::text, gen_salt('bf', 10)));"
            # ... and, when the From schema ships one, an account still on a published seed
            if ($publishedSeed) {
                $null = & $q $dbTarget "INSERT INTO public.super_admin_users (first_name, last_name, email, password) VALUES ('live', 'seed', 'delta-live-seed@example.invalid', '$publishedSeed');"
            }
            else { & $info "no published seed string found in the $($fromC.PackageVersion) schema; L3 seeds only a rotated account" }

            if ($optNames) {
                # Current + ONLY the optional marker absent: must stay Current.
                $null = & $q $dbTarget "DELETE FROM delta_migrations.applied WHERE name IN ($optNames);"
                Assert-Equal -Name 'L3. at the target, mandatory recorded, optional sweep marker absent -> Current (no backup, no re-run)' -Expected 'Current' -Actual (& $planFor $dbTarget $toC).Action
            }

            $null = & $q $dbTarget "DELETE FROM delta_migrations.applied WHERE name IN ($allNames);"
            $tAdmin = & $q $dbTarget $adminSig
            $tSig = & $q $dbTarget $schemaSignature
            $tRotated = & $q $dbTarget $rotatedSql
            $plan = & $planFor $dbTarget $toC
            Assert-True -Name 'L3. at the target with the MANDATORY row missing: post-chain-only Migrate' -Condition ($plan.Action -eq 'Migrate' -and $plan.PostChainOnly -and @($plan.Steps).Count -eq 0)
            if ($optNames) {
                $res = & $migrate $dbTarget $toC $plan $wrongValue 'target-wrong-input'
                Assert-Equal -Name 'L3. [incorrect supplied value] refused as OperatorInputIncorrect' -Expected 'OperatorInputIncorrect' -Actual $(if ($res) { $res.FailureKind })
                Assert-True  -Name 'L3. [incorrect supplied value] rolled back: DatabaseChanged false, no ledger row, accounts untouched' -Condition ($res -and -not $res.DatabaseChanged -and (& $pending $dbTarget) -eq @(Get-DeltaMandatoryPostChainSteps -Contract $toC).Count -and (& $q $dbTarget $adminSig) -eq $tAdmin)
            }
            $res = & $migrate $dbTarget $toC $plan $null 'target-unattended'
            Assert-True  -Name 'L3. [unattended] post-chain-only migration succeeds without input, recorded as a database change' -Condition ($res -and $res.Succeeded -and $res.DatabaseChanged) -Detail $(if ($res) { (@($res.Output) | Select-Object -Last 6) -join ' ' })
            Assert-Equal -Name 'L3. ... version unchanged, schema signature unchanged (data-only steps)' -Expected "$($toC.TargetSchemaVersion)|$tSig" -Actual "$(& $q $dbTarget 'SELECT version_no FROM dts_system_info;')|$(& $q $dbTarget $schemaSignature)"
            Assert-Equal -Name 'L3. ... the rotated password is NOT disabled' -Expected $tRotated -Actual (& $q $dbTarget $rotatedSql)
            if ($publishedSeed) {
                Assert-Equal -Name 'L3. ... the published-seed account IS disabled (password login off)' -Expected '' -Actual (& $q $dbTarget "SELECT password FROM public.super_admin_users WHERE email = 'delta-live-seed@example.invalid';")
            }
            Assert-Equal -Name 'L3. ... mandatory row recorded' -Expected 0 -Actual (& $pending $dbTarget)
            if ($optNames) { Assert-Equal -Name 'L3. ... optional sweep skipped (password accounts exist, no input): no row' -Expected ($optNames -replace "'", '') -Actual (& $optionalUnrecorded $dbTarget) }
            Assert-Equal -Name 'L3. ... then Current, and stays Current' -Expected 'Current|Current' -Actual "$((& $planFor $dbTarget $toC).Action)|$((& $planFor $dbTarget $toC).Action)"

            if ($optNames) {
                if ($correct) {
                    $null = & $q $dbTarget "DELETE FROM delta_migrations.applied WHERE name IN ($allNames);"
                    $plan = & $planFor $dbTarget $toC
                    $res = & $migrate $dbTarget $toC $plan $correct 'target-correct-input'
                    Assert-True  -Name 'L3. [correct value, operator-supplied] the optional sweep runs and records itself' -Condition ($res -and $res.Succeeded -and -not (& $optionalUnrecorded $dbTarget)) -Detail $(if ($res) { (@($res.Output) | Select-Object -Last 6) -join ' ' })
                    Assert-Equal -Name 'L3. ... a rotated (non-default) password is still NOT disabled' -Expected $tRotated -Actual (& $q $dbTarget $rotatedSql)
                }
                else { & $skip 'L3. correct former default value: optional sweep applied' 'no -PromptLegacySuperAdminPassword / -LegacySuperAdminPassword value given (Not tested)' }
            }

            # no password account at all: every step records itself
            $null = & $q $dbTarget "DELETE FROM public.super_admin_users WHERE email LIKE 'delta-live-%@example.invalid'; DELETE FROM delta_migrations.applied WHERE name IN ($allNames);"
            if ((& $q $dbTarget "SELECT count(*) FROM public.super_admin_users WHERE password <> '';") -eq '0') {
                $plan = & $planFor $dbTarget $toC
                $res = & $migrate $dbTarget $toC $plan $null 'target-no-accounts'
                Assert-True  -Name 'L3. [no password accounts] post-chain-only migration succeeds; every post-chain row recorded, nothing skipped' -Condition ($res -and $res.Succeeded -and (& $pending $dbTarget) -eq 0 -and -not (& $optionalUnrecorded $dbTarget)) -Detail $(if ($res) { (@($res.Output) | Select-Object -Last 6) -join ' ' })
            }
        }
        else { & $skip 'L3. database at the target with a pending post-chain step' "-ToArtifact $($toC.PackageVersion) has no post-chain steps" }
    }
    finally {
        foreach ($db in $dbMain, $dbRestore, $dbFresh, $dbTarget) {
            $null = Invoke-DeltaPgCommand -FilePath $dropdb -Password $PostgresPassword -Arguments ($base + @('--if-exists', $db))
        }
        $left = ((Invoke-DeltaPsqlQuery -Connection $live -DatabaseName 'postgres' -Sql "SELECT count(*) FROM pg_database WHERE left(datname, $($ScratchPrefix.Length + 1)) = '${ScratchPrefix}_';").Output -join '').Trim()
        Assert-Equal -Name "L. every ${ScratchPrefix}_* scratch database was dropped" -Expected '0' -Actual $left
        $correct = $null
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
Microsoft.PowerShell.Utility\Write-Host "Passed: $($Script:Passes)  Failed: $($Script:Failures)$(if ($Script:Skips) { "  Skipped: $($Script:Skips)" })"
if ($Script:Failures -gt 0) { exit 1 }
exit 0
