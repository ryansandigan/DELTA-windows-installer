#Requires -Version 5.1
<#
.SYNOPSIS
    DELTA database upgrade - migrates an existing DELTA database to the
    schema the deployed runtime artifact expects, using that artifact's own
    migration chain.

.DESCRIPTION
    Owns database-upgrade orchestration for the DELTA Windows installer.
    setup.ps1 (Invoke-DeltaDatabaseUpgrade) runs it after every fresh
    installation and every update, never optionally.

    Installer v1.0.14: the schema gate is ARTIFACT-DRIVEN. Up to v1.0.13
    this script hard-coded a latest schema of 0.2.3 and a fixed list of
    upgradable versions, which made every 0.3.x artifact uninstallable and,
    for a database already at 0.2.3, reported "already current" while 0.3.x
    code went live on the 0.2.3 schema. Now the target schema and the
    migration path are read from the deployed artifact's own
    dts_database\dts_db_schema.sql and dts_database\upgrade_database.sql
    and validated before anything runs - see lib\DeltaDatabaseMigration.ps1
    (Get-DeltaArtifactSchemaContract, Resolve-DeltaSchemaMigrationPlan) for
    the contract and its fail-closed rules.

    Outcomes:
      - database already at the artifact's schema    -> "already current"
      - a chain in the artifact reaches the target    -> migrate, in ONE
        transaction, verified before commit (Invoke-DeltaSchemaMigration)
      - newer than the artifact, unknown version, broken or invalid chain,
        uninitialized or missing database             -> refuse, change
        nothing, exit 1

    Same two-mode support as init_db.ps1:

      Mode 1 - invoked by setup.ps1 with all connection values, including
      Password. No confirmation prompt: setup.ps1 has already taken and
      verified a database backup (Backup-DeltaDatabase) before calling this.
      -ExpectedFromVersion / -ExpectedTargetVersion carry the plan setup.ps1
      verified before it replaced any files; if the database or the deployed
      artifact no longer matches that plan, this refuses rather than
      re-deciding on its own.

      Mode 2 - standalone execution. Any connection value not supplied is
      prompted for, and the "back up your database first" confirmation is
      shown.

.PARAMETER PostgresHost
    PostgreSQL server host. Defaults to localhost.

.PARAMETER Port
    PostgreSQL server port. Prompted for (default 5432 shown) if not
    supplied.

.PARAMETER Username
    PostgreSQL superuser/administrative username. Defaults to postgres.

.PARAMETER Password
    PostgreSQL superuser password, as a SecureString. Prompted for if not
    supplied - never pass this as a plaintext command-line string. Its
    presence is also what selects Mode 1 vs Mode 2 (see above).

.PARAMETER DatabaseName
    Name of the DELTA database to upgrade. Prompted for (default delta_db
    shown) if not supplied.

.PARAMETER AppRoot
    The DELTA application (runtime) root directory, where the artifact's
    dts_database\ lives. Prompted for (default C:\DELTA shown) if not
    supplied.

.PARAMETER ExpectedFromVersion
    Mode 1 only: the schema version setup.ps1's preflight read. A database
    found at any other version is refused.

.PARAMETER ExpectedTargetVersion
    Mode 1 only: the target schema setup.ps1 verified on the staged
    artifact. A deployed artifact declaring any other target is refused.
#>
param(
    [string]$PostgresHost = 'localhost',
    [string]$Port,
    [string]$Username = 'postgres',
    [SecureString]$Password,
    [string]$DatabaseName,
    [string]$AppRoot,
    [string]$ExpectedFromVersion,
    [string]$ExpectedTargetVersion
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Script:ProjectRoot = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

# See lib\DeltaInstaller.Common.ps1's own header for why this is a plain
# dot-sourced file and why $Script:ProjectRoot must be set before this.
. (Join-Path -Path $Script:ProjectRoot -ChildPath 'lib\DeltaInstaller.Common.ps1')
. (Join-Path -Path $Script:ProjectRoot -ChildPath 'lib\DeltaDatabaseMigration.ps1')

# Mode detection, computed once at the top level, before anything else
# runs: if the caller already supplied a password, this is Mode 1 and the
# interactive confirmation is skipped.
$Script:IsInteractive = -not $Password

function Get-DeltaOutputTail {
    param([AllowNull()][string[]]$Lines, [int]$Count = 25)
    $kept = @($Lines | Where-Object { $_ -and $_.Trim() })
    if ($kept.Count -le $Count) { return ($kept -join "`n") }
    return ("... ($($kept.Count - $Count) earlier lines omitted)`n" + (($kept | Select-Object -Last $Count) -join "`n"))
}

function Update-DeltaDatabase {
    param(
        [Parameter(Mandatory)][string]$PostgresHost,
        [Parameter(Mandatory)][string]$Port,
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][SecureString]$Password,
        [Parameter(Mandatory)][string]$DatabaseName,
        [string]$ExpectedFromVersion,
        [string]$ExpectedTargetVersion
    )

    $bin = Get-PostgresBinDirectory
    $psqlExe = Join-Path -Path $bin -ChildPath 'psql.exe'
    if (-not (Test-Path -LiteralPath $psqlExe)) {
        Stop-Setup "Required PostgreSQL executable not found: $psqlExe"
    }

    Write-Step 'Reading the runtime artifact''s database contract...'
    $contract = Get-DeltaArtifactSchemaContract -RuntimeDirectory $Script:DeltaRuntimeRoot
    if (-not $contract.IsValid) {
        Stop-Setup "The DELTA runtime at $($Script:DeltaRuntimeRoot) does not carry a valid database migration contract, so no migration was attempted and the database was not changed:`n$(Format-DeltaSchemaContractErrors -Contract $contract)"
    }
    Write-Detail "Runtime package version: $(if ($contract.PackageVersion) { $contract.PackageVersion } else { '(unreadable)' })"
    Write-Detail "Target schema version  : $($contract.TargetSchemaVersion) (from $($Script:DeltaSchemaSeedScriptName))"
    Write-Detail "Can migrate from       : $(@($contract.UpgradableVersions) -join ', ')"

    if ($ExpectedTargetVersion -and $contract.TargetSchemaVersion -ne $ExpectedTargetVersion) {
        Stop-Setup "The deployed artifact targets schema $($contract.TargetSchemaVersion), but setup verified a staged artifact targeting $ExpectedTargetVersion. Refusing to migrate against an artifact that changed after verification. The database was not changed."
    }

    Write-Detail "Host: $PostgresHost"
    Write-Detail "Port: $Port"
    Write-Detail "Username: $Username"
    Write-Detail "Database: $DatabaseName"

    $connection = New-DeltaPgConnection -BinDirectory $bin -PostgresHost $PostgresHost -Port $Port -Username $Username -Password $Password

    Write-Step 'Checking database state...'
    $state = Get-DeltaDatabaseSchemaState -Connection $connection -DatabaseName $DatabaseName
    if (-not $state.Reachable) {
        $reason = Get-PostgresConnectionFailureReason -ErrorMessage $state.Error
        Stop-Setup "Could not connect to PostgreSQL to check database '$DatabaseName': $reason"
    }
    if (-not $state.Exists) {
        Stop-Setup "Database '$DatabaseName' does not exist. Run init_db.ps1 to create and initialize it before upgrading."
    }
    if ($state.Error) {
        Stop-Setup "Could not read the schema state of database '$DatabaseName': $($state.Error)"
    }
    Write-Detail "Current version: $(if ($state.Version) { $state.Version } else { '(none)' })"

    if ($ExpectedFromVersion -and $state.Version -ne $ExpectedFromVersion) {
        Stop-Setup "Database '$DatabaseName' is at schema '$($state.Version)', but setup's preflight found '$ExpectedFromVersion'. It changed after the plan was made, so nothing was run."
    }

    $plan = Resolve-DeltaSchemaMigrationPlan -Contract $contract -DatabaseExists $true -DatabaseInitialized $state.Initialized -CurrentVersion $state.Version

    $versionBefore = $state.Version
    $versionAfter  = $state.Version
    switch ($plan.Action) {
        'Current' {
            $outcomeMessage = 'Database already current.'
        }
        'Migrate' {
            Write-Step 'Running database migration (single transaction)...'
            Write-Detail $plan.Message
            foreach ($step in $plan.Steps) {
                Write-Detail "  $($step.FromVersion) -> $($step.ToVersion)  ($($step.File))"
            }
            $migration = Invoke-DeltaSchemaMigration -Connection $connection -DatabaseName $DatabaseName -Contract $contract -Plan $plan
            $versionAfter = $migration.VersionAfter
            if (-not $migration.Succeeded) {
                $tail = Get-DeltaOutputTail -Lines $migration.Output
                if (-not $migration.DatabaseChanged) {
                    Stop-Setup @"
Database migration FAILED and was rolled back. Database '$DatabaseName' is unchanged at schema $($migration.VersionAfter).

psql output:
$tail
"@
                }
                Stop-Setup @"
Database migration FAILED, and the database could not be confirmed unchanged (before: $($migration.VersionBefore), now: $($migration.VersionAfter)). Do not start DELTA against it. Restore the database from the backup taken before this run.

psql output:
$tail
"@
            }
            Write-Step 'Validating upgrade...'
            Write-Success "    Schema verified at $versionAfter."
            $outcomeMessage = 'Database migrated successfully.'
        }
        default {
            Stop-Setup @"
Database '$DatabaseName' cannot be used with this DELTA runtime, so nothing was changed.

$($plan.Message)

Runtime package version: $($contract.PackageVersion)
Target schema version  : $($contract.TargetSchemaVersion)
Database schema version: $($state.Version)
"@
        }
    }

    Write-Host ''
    Write-Success $outcomeMessage
    Write-Host ''
    Write-Host 'Version before:'
    Write-Host $versionBefore
    Write-Host ''
    Write-Host 'Version after:'
    Write-Host $versionAfter
    Write-Host ''
    Write-Host 'Database migration check completed.'
    Write-Host "Final schema version: $versionAfter"
}

try {
    Write-PhaseBanner 'DELTA Database Upgrade'

    if ($Script:IsInteractive) {
        Write-Host 'WARNING: You are about to upgrade your DELTA database.'
        Write-Host 'Make sure to BACK UP your database before continuing.'
        Write-Host ''
        $confirm = Read-Host -Prompt 'Do you want to continue running the database upgrade? (Y/N)'
        if ($confirm -notin @('Y', 'y')) {
            Write-Host 'Upgrade canceled by user.'
            exit 1
        }
        Write-Host ''
    }

    if ([string]::IsNullOrWhiteSpace($AppRoot)) {
        $AppRoot = Read-DeltaAppRoot
    }
    $Script:DeltaRuntimeRoot = $AppRoot.TrimEnd('\')

    if ([string]::IsNullOrWhiteSpace($Port)) {
        $enteredPort = Read-Host -Prompt 'Enter PostgreSQL port [5432]'
        $Port = if ([string]::IsNullOrWhiteSpace($enteredPort)) { '5432' } else { $enteredPort.Trim() }
    }

    if (-not $Password) {
        $Password = Read-PostgresSuperuserPassword
    }

    if ([string]::IsNullOrWhiteSpace($DatabaseName)) {
        $enteredName = Read-Host -Prompt 'Enter the DELTA database name [delta_db]'
        $DatabaseName = if ([string]::IsNullOrWhiteSpace($enteredName)) { 'delta_db' } else { $enteredName.Trim() }
    }

    Update-DeltaDatabase -PostgresHost $PostgresHost -Port $Port -Username $Username -Password $Password -DatabaseName $DatabaseName `
        -ExpectedFromVersion $ExpectedFromVersion -ExpectedTargetVersion $ExpectedTargetVersion

    exit 0
}
catch {
    Write-Host ''
    Write-Host 'DELTA database upgrade failed.' -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
}
