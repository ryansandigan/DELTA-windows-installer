#Requires -Version 5.1
<#
.SYNOPSIS
    DELTA Windows Installer - orchestrator. Node.js, PostgreSQL, PostGIS,
    and the DELTA database itself.

.DESCRIPTION
    This script is the installation orchestrator: it coordinates each
    phase and, for the database lifecycle, invokes the reusable sibling
    scripts init_db.ps1 and upgrade_database.ps1 rather than duplicating
    their logic. Shared helpers (logging, error handling, PostgreSQL
    discovery, credential handling, DATABASE_URL construction) live in
    lib\DeltaInstaller.Common.ps1, dot-sourced by all three entry-point
    scripts - see that file's own header for the rationale.

    Phase 1 verifies whether the required Node.js version is already present
    on this machine and, if not, downloads and silently installs it from the
    official Node.js distribution.

    Phase 2A does the same for the PostgreSQL *server* only: detects an
    existing installation, and if none matches the required major version,
    downloads and silently installs it via the EDB installer's own
    unattended-mode support. If a matching, already-running installation IS
    found, the operator is offered a choice instead of an automatic skip:
    reuse it (recommended - see Resolve-ExistingPostgresCredentials, which
    validates the supplied password live and offers retry/reset/cancel on
    an authentication failure) or install a fresh instance alongside it.

    Phase 2B makes the PostGIS extension usable against that instance:
    downloads the official standalone PostGIS bundle installer (versioned to
    the installed PostgreSQL major version), verifies it against PostGIS's
    published checksum when available, installs it via its NSIS silent mode,
    and validates success by actually running CREATE EXTENSION postgis and
    SELECT PostGIS_Full_Version() - not just checking for files.

    Before any of that, Resolve-DeltaAppRoot asks where DELTA should
    actually be deployed - defaulting to C:\DELTA on a bare Enter, but
    never assumed to be that specific path anywhere else in this script.
    The answer is stored once, in $Script:DeltaRuntimeRoot, and every
    later phase reads that variable rather than a literal path - runtime
    deployment, the database stage's .env target, uploads/logs,
    dependency installation, and the eventual Windows Service working
    directory all follow whatever was chosen here.

    Install-DeltaRuntime then deploys the dts_shared_binary artifact -
    shipped inside this installer repository - into $Script:DeltaRuntimeRoot,
    the separate directory DELTA actually runs from, and
    Initialize-DeltaRuntimeDirectories creates its uploads\/logs\
    subdirectories (confirmed by source audit to be where the application
    resolves them, relative to its own working directory - not a fixed
    C:\DELTA assumption), grants the current account Modify permission on
    them, and proves they're actually writable before continuing. The
    database stage then resolves the DELTA database name - prompting for
    it (default delta_db) only for a genuine Fresh Installation with no
    existing configuration to consult; an Update instead extracts it
    automatically from the existing .env's own DATABASE_URL, never
    prompting - and generates or updates <AppRoot>\.env from the
    repository's .env.example template. The canonical database flow
    always ends with a
    migration check (upgrade_database.ps1) - never just initialization
    alone, and never gated behind an operator prompt: on a fresh
    PostgreSQL install, or when an existing PostgreSQL instance was
    reused but has no DELTA database yet, this means init_db.ps1 followed
    unconditionally by upgrade_database.ps1; when a reused instance
    already has a DELTA database, Complete-DatabaseSetupForExistingPostgres
    runs upgrade_database.ps1 against it unconditionally instead - never
    initialization again, and never a choice to recreate it. Destructive
    database recreation is out of scope for this normal install/update
    path entirely; it is not offered here in any form. <AppRoot>\.env is
    regenerated with the final connection information in every case.

    Phase 3 (Install-DeltaDependencies) installs the DELTA runtime's own
    Node dependencies - Yarn, `yarn install --production`, dotenv-cli - by
    running dts_shared_binary's own init_website.bat, unconditionally,
    every run. There is deliberately no existence-based idempotency gate
    in front of it: Install-DeltaRuntime always redeploys the latest
    package.json immediately before this phase runs, so the only question
    worth asking is whether dependencies currently match that file - and
    init_website.bat's own commands (npm/yarn install) already answer
    that correctly and cheaply every time they run, without this script
    trying to predict the answer from node_modules' mere presence first.
    A confirmed gap found during Windows validation - dotenv-cli lands in
    Yarn's own global bin, which nothing else puts on PATH - is fixed
    permanently and idempotently by Add-YarnGlobalBinToPersistentPath,
    which appends that directory to the persistent User PATH (not just
    this session's $env:Path), so `dotenv` still resolves in a brand-new
    console or after a reboot, not only for the remainder of this one run.

    Next, Confirm-DeltaRuntimeNotRunning detects whether a DELTA instance
    from a previous run is still active (by process command line, matched
    specifically to this runtime directory - never a generic node.exe
    sweep) and stops it, so a repeat run never leaves two instances bound
    to the same port. Finally, Resolve-DeltaApplicationPort/Update-
    DeltaApplicationPortEnvironment determine and, if necessary,
    interactively resolve a port conflict for DELTA's own port, and
    Start-DeltaRuntimeForValidation/Confirm-DeltaRuntimeStarted start
    DELTA and verify it (process, then port, then a real HTTP response)
    before Register-DeltaInstallation ever runs - a failed start or
    failed verification stops the installer outright, before the registry
    claims a completed installation. This automatic startup is an interim
    installation-validation convenience, not a supervised service - see
    Start-DeltaRuntimeForValidation's own header for what it deliberately
    does not do (restart policy, crash supervision, watchdog behavior),
    all of which are deferred to Phase 5 (Windows Service).

    This is a multi-phase DELTA installer, built incrementally - see "Future
    phases" at the bottom of this file for how later phases (the Windows
    Service, database upgrade auto-detection) are expected to be added.

    Safe to run repeatedly: if the required software is already installed,
    no download or install is performed for that phase.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# $PSScriptRoot is the directory containing this .ps1 file; falls back to
# the current directory only in the unlikely case a script file has no
# $PSScriptRoot (e.g. content piped in rather than run from a saved file).
# Computed first, before anything else, since the shared helper library,
# the installer cache, and the shipped dts_shared_binary artifact source
# are all resolved relative to it. The DELTA *runtime* directory
# ($Script:DeltaRuntimeRoot) is deliberately NOT relative to this at all -
# it's resolved later, interactively, by Resolve-DeltaAppRoot - see
# lib\DeltaInstaller.Common.ps1 for why even its default value
# ($Script:DefaultDeltaRuntimeRoot, C:\DELTA) isn't derived from
# $PSScriptRoot either.
$Script:ProjectRoot = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

# The dts_shared_binary artifact ships *inside* the installer repository
# (this is the source of the deployment copy, not where DELTA runs from -
# see Install-DeltaRuntime below and Resolve-DeltaAppRoot for how
# $Script:DeltaRuntimeRoot, the runtime destination, actually gets set).
# Update-DeltaRuntimeArtifact (lib\DeltaRuntimeArtifact.ps1, run in the
# orchestration block below before Install-DeltaRuntime) keeps this
# directory itself current against the DELTA GitHub Releases API -
# downloading/replacing it first if needed - so every phase after that
# point can keep treating it as a fixed, already-current input the same
# way it always has.
$Script:DeltaRuntimeSourceDirectory = Join-Path -Path $Script:ProjectRoot -ChildPath 'dts_shared_binary'

# See lib\DeltaInstaller.Common.ps1's own header for why this is a plain
# dot-sourced file rather than a .psm1 module, and why $Script:ProjectRoot
# must be set before this line rather than computed inside it.
. (Join-Path -Path $Script:ProjectRoot -ChildPath 'lib\DeltaInstaller.Common.ps1')

# Pinned Node.js/PostgreSQL/PostGIS/NGINX versions, installer filenames,
# and download URLs - see that file's own header. Dot-sourced immediately
# after DeltaInstaller.Common.ps1 since its own fail-fast error path uses
# Stop-Setup, defined there.
. (Join-Path -Path $Script:ProjectRoot -ChildPath 'lib\DeltaInstaller.Configuration.ps1')

# Single source of truth for this installer's own version - see that
# file's header. Dot-sourced separately from DeltaInstaller.Common.ps1
# so the version stays a plain, standalone piece of data rather than
# living inside the shared helper library.
. (Join-Path -Path $Script:ProjectRoot -ChildPath 'lib\DeltaInstaller.Version.ps1')

# Automatic dts_shared_binary acquisition/update (GitHub Releases API) -
# deliberately independent of the rest of this script; see that file's own
# header for why it takes its inputs as parameters rather than reading
# $Script: state defined below. Only borrows Write-Step/Write-Detail/
# Write-Success/Write-PhaseBanner/Stop-Setup from the dot-source above.
. (Join-Path -Path $Script:ProjectRoot -ChildPath 'lib\DeltaRuntimeArtifact.ps1')

# Artifact-driven database schema contract, migration planning, transactional
# migration and verified pg_dump backups (installer v1.0.14) - shared with
# init_db.ps1 and upgrade_database.ps1. See that file's own header.
. (Join-Path -Path $Script:ProjectRoot -ChildPath 'lib\DeltaDatabaseMigration.ps1')

# Reverse proxy detection (IIS, NGINX) and, through it, the reverse-proxy
# origin rule (installer v1.0.16, lib\DeltaReverseProxy.Origin.ps1): after a
# deployment, setup.ps1 repairs an existing IIS or NGINX configuration in
# place so HTTPS logins work with DELTA 0.3.3 and later - see
# Invoke-DeltaReverseProxyOriginRepair. The same files setup-iis.ps1,
# setup-nginx.ps1 and doctor.ps1 load; nothing in them runs on load.
. (Join-Path -Path $Script:ProjectRoot -ChildPath 'lib\DeltaDoctor.ReverseProxy.ps1')

# ---------------------------------------------------------------------------
# Deployment safety state (installer v1.0.14)
#
# $Script:DeltaArtifactContract  Assert-DeltaStagedArtifactContract: the
#                                validated contract of the STAGED artifact.
# $Script:DeltaDatabaseName /
# $Script:DeltaDatabaseDecision /
# $Script:DeltaDatabasePlan      Resolve-DeltaDatabasePlan: which database,
#                                what to do with it (Initialize | Upgrade |
#                                Recreate | Keep) and the migration plan -
#                                all decided before any application file is
#                                replaced. Complete-DatabaseSetup only
#                                carries the decision out.
# $Script:DeltaDeploymentState   What this run has actually done so far -
#                                backups, stopped app, replaced files,
#                                database changes, activation. The top-level
#                                catch reads it to decide what recovery is
#                                safe (Invoke-DeltaFailureRecovery).
# ---------------------------------------------------------------------------
$Script:DeltaArtifactContract = $null
$Script:DeltaDatabaseName     = $null
$Script:DeltaDatabaseDecision = $null
$Script:DeltaDatabasePlan     = $null
$Script:DeltaDeploymentState  = $null

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

# NODE_VERSION is the recommended security BASELINE, not an exact-match
# requirement (installer v1.0.14 - see the "Node.js version policy" section
# of lib\DeltaInstaller.Common.ps1 and docs/02-windows-installation.md).
# NODE_SHA256 is the official SHA-256 of NODE_INSTALLER from nodejs.org's
# SHASUMS256.txt; the MSI is never run without matching it.
$Script:RequiredNodeVersion = $Script:InstallerConfig.NODE_VERSION
$Script:NodeDownloadUrl     = $Script:InstallerConfig.NODE_URL
$Script:NodeInstallerSha256 = $Script:InstallerConfig.NODE_SHA256
$Script:NodeInstallerFailure = $null   # Get-NodeInstaller: why no MSI was returned
$Script:NodeRuntimePlan      = $null   # Resolve-NodeJsRuntimePlan -> Install-NodeJs
$Script:WorkingDirectory    = Join-Path -Path $env:TEMP -ChildPath 'delta-setup'

# Downloaded installers are cached project-locally in .\installers (sibling
# to this script), not in %TEMP% - so repeated smoke tests reuse the same
# ~350 MB+ downloads instead of re-fetching them every run.
$Script:InstallersDirectory = Join-Path -Path $Script:ProjectRoot -ChildPath 'installers'

# PostgreSQL (Phase 2A). EDB does not publish a stable, guaranteed
# download URL the way nodejs.org does - the version, installer filename,
# and download URL below (from .env.installer - see
# lib\DeltaInstaller.Configuration.ps1) were confirmed live via a direct
# HTTP request at the time they were pinned, not officially documented as
# permanent. Re-verify against
# https://www.enterprisedb.com/downloads/postgres-postgresql-downloads
# before bumping POSTGRES_VERSION/POSTGRES_INSTALLER/POSTGRES_URL in
# .env.installer. See docs/06-deployment-risks.md ("EDB installer has no
# stable download URL") for the full finding.
$Script:RequiredPostgresVersion      = $Script:InstallerConfig.POSTGRES_VERSION
$Script:RequiredPostgresMajorVersion = ($Script:RequiredPostgresVersion -split '\.')[0]
$Script:PostgresDownloadUrl          = $Script:InstallerConfig.POSTGRES_URL
$Script:PostgresInstallPrefix        = "C:\Program Files\PostgreSQL\$($Script:RequiredPostgresMajorVersion)"
$Script:PostgresDataDirectory        = Join-Path -Path $Script:PostgresInstallPrefix -ChildPath 'data'
$Script:PostgresServiceName          = "postgresql-x64-$($Script:RequiredPostgresMajorVersion)"
$Script:PostgresPort                 = '5432'
$Script:PostgresSuperuser            = 'postgres'
$Script:PostgresHost                 = 'localhost'

# Cached for reuse across phases within a single run - Phase 2A sets this
# the first time it actually prompts (fresh install, major-version
# mismatch, or the operator choosing to reuse an existing installation -
# see Resolve-ExistingPostgresCredentials); Phase 2B and the database
# stage below reuse it via Get-CachedPostgresSuperuserPassword rather
# than prompting again. Stays $null only if Phase 2A's original
# not-running idempotent-skip path fires, in which case the database
# stage prompts once itself.
$Script:PostgresSuperuserPassword = $null

# Set by Install-PostgreSql only when the operator explicitly chose to
# reuse an already-installed, already-running PostgreSQL instance rather
# than installing a fresh one. Read by Complete-DatabaseSetup to decide
# between the original "always create fresh" flow and the reuse-aware
# existence-check-then-migrate flow (Complete-DatabaseSetupForExistingPostgres)
# - a fresh install never needs that decision, since the DELTA database
# provably doesn't exist yet on an instance this run just created.
$Script:PostgresReuseMode = $false

# PostGIS (Phase 2B). Official standalone bundle installers, distributed by
# the PostGIS project itself (not EDB) at download.osgeo.org, versioned per
# PostgreSQL major version. Verified directly during the Phase 2B review:
# downloaded and ran postgis-bundle-pg16x64-setup-3.6.2-1.exe with /S
# against a real PostgreSQL 16 instance - confirmed silent (no window),
# confirmed CREATE EXTENSION postgis + SELECT PostGIS_Full_Version() both
# succeed afterward. Unlike the PostgreSQL installer, official MD5
# checksums are published alongside each release - see
# Test-PostGISInstallerIntegrity. Re-verify the version/build at
# https://download.osgeo.org/postgis/windows/pg<major>/ before bumping
# POSTGIS_VERSION/POSTGIS_INSTALLER/POSTGIS_URL in .env.installer.
# OSGeo moves a superseded build, unchanged, from pg<major>/ to
# pg<major>/archive/ (its .md5 alongside) when a newer one is published -
# 3.6.2-1 for pg17 moved when 3.7.0-2 appeared (old URL HTTP 404, seen
# 2026-12-15). A pinned build that is no longer the newest is therefore
# pinned at its archive/ URL; the checksum URL follows POSTGIS_URL.
$Script:RequiredPostGISVersion = $Script:InstallerConfig.POSTGIS_VERSION
$Script:PostGISDownloadUrl     = $Script:InstallerConfig.POSTGIS_URL
$Script:PostGISChecksumUrl     = "$($Script:PostGISDownloadUrl).md5"

# DELTA database + environment file. init_db.ps1/upgrade_database.ps1 own
# the actual database logic (invoked as sibling scripts, see
# Invoke-DeltaDatabaseInit below); this script only generates the
# environment file and collects the database name, per the database/
# environment workflow assessment's finding that dts_shared_binary\
# ships no .env template of its own - .env.example at the project root
# (this installer repository) is the only verified-accurate template
# found. The generated .env itself is written under $Script:DeltaRuntimeRoot
# (the operator-chosen application directory - see Resolve-DeltaAppRoot)
# - never anywhere inside the installer repository, so it survives
# independently of it.
#
# Deliberately NOT computed here as a top-level $Script:EnvTargetPath:
# $Script:DeltaRuntimeRoot's real value isn't known until
# Resolve-DeltaAppRoot prompts for it, which happens after this
# Configuration section runs - New-DeltaEnvironmentFile computes its
# target path itself, at the point it's actually needed, instead.
$Script:DefaultDeltaDatabaseName = 'delta_db'
$Script:EnvTemplatePath          = Join-Path -Path $Script:ProjectRoot -ChildPath '.env.example'

# The DELTA administrator account (first_name/last_name = 'admin', email =
# 'admin@admin.com') - a fixed installer value, identical to init_db.ps1's
# own local $adminEmail (Set-DeltaAdministratorPassword), never prompted for
# or read from configuration. Up to DELTA 0.3.3 dts_db_schema.sql seeded
# it; from 0.3.4 the schema seeds no super admin and init_db.ps1 creates
# it. Used by Invoke-DeltaAdminPasswordReset (Show-MainMenu's "Reset
# administrator password" option) to identify the one row it may update,
# or create with the operator's explicit consent.
$Script:DeltaAdminAccountEmail = 'admin@admin.com'

# Super-admin accounts found without password login after this run's
# database upgrade (Invoke-DeltaDatabaseUpgrade). Read-only; reported, and
# recovery offered with explicit consent, by Show-DeltaDisabledAdminAccountNotice.
$Script:DeltaDisabledSuperAdminAccounts = @()

# Set by Resolve-ExistingDeltaDeployment - 'Upgrade' (default), 'Recreate',
# or 'Fresh'. Stays 'Upgrade' unmodified whenever no existing DELTA
# deployment is found at all, which is exactly what makes that case behave
# identically to every phase's own pre-existing idempotent behavior with
# zero special-casing required elsewhere. Read by New-DeltaEnvironmentFile
# (via its -ForceRegenerateFromTemplate switch) once DATABASE_URL is
# finally known, later in the run - see Resolve-ExistingDeltaDeployment's
# own header for why the 'Recreate' choice can only be recorded here, not
# acted on immediately.
$Script:DeltaDeploymentLifecycle = 'Upgrade'

# Also set by Resolve-ExistingDeltaDeployment. True for a genuine Fresh
# Installation - either no existing DELTA deployment was found at all
# (the default, never touched by that function in that case - see its own
# header), or the operator explicitly chose lifecycle option 3 ('Fresh'),
# which backs the old deployment up out of the way first and then behaves
# exactly like a first-ever install for everything after it. False only
# when a real existing deployment was found and the operator chose to
# Upgrade or Recreate it in place - $Script:DeltaDeploymentLifecycle alone
# cannot distinguish "nothing ever existed here" from "explicitly chose to
# upgrade a real deployment" (both are 'Upgrade'), which is exactly why
# this separate flag exists. Read by Show-InstallationSummary to decide
# whether offering the optional reverse-proxy setup makes sense - never
# meaningful for Update/Recreate, which may already have one configured.
$Script:DeltaIsFreshInstallation = $true

# $Script:DeltaStartupPortTimeoutSeconds/DeltaStartupHttpTimeoutSeconds
# (how long Confirm-DeltaRuntimeStarted waits for the just-started process
# to bind $Script:DeltaBackendPort, and then to answer an HTTP request,
# before treating startup as failed rather than merely slow) now live in
# lib\DeltaInstaller.Common.ps1 (dot-sourced above) alongside
# Start-DeltaRuntimeForValidation/Confirm-DeltaRuntimeStarted themselves -
# promoted there once setup-nginx.ps1/setup-iis.ps1 needed the identical
# stop/start/verify sequence to restart DELTA after a successful reverse
# proxy configuration, so .env changes (PUBLIC_URL, which only setup.ps1
# previously ever wrote) actually take effect. See that file's own
# section header for the full rationale.

# Set by Resolve-DeltaApplicationPort only when the port conflict it found
# turned out to be the installer's own managed DELTA instance (per Get-
# RunningDeltaProcesses - never the registry, see Resolve-
# DeltaManagedInstanceRestartDecision) and the operator declined a
# restart, whether just now or via the remembered ManagedInstanceRestartPolicy
# registry preference (Get-/Set-DeltaManagedInstanceRestartPolicy, Registry
# Registration section below). Confirm-DeltaRuntimeNotRunning, Start-
# DeltaRuntimeForValidation, and Confirm-DeltaRuntimeStarted - all called
# unconditionally from the orchestration block - each become a no-op when
# this is $true, rather than any of them re-deciding or overriding that
# choice.
$Script:DeltaSkipManagedInstanceRestart = $false

# What New-DeltaEnvironmentFile did with SESSION_SECRET this run - Generated,
# Replaced or Kept - and why, for the completion screen. Never the value.
$Script:DeltaSessionSecretAction = $null
$Script:DeltaSessionSecretReason = $null

# ---------------------------------------------------------------------------
# Generic helpers
#
# Write-SetupBanner, Write-PhaseBanner, Write-Step, Write-Detail,
# Write-Success, Stop-Setup, Test-IsAdministrator, and ConvertTo-PlainText
# now live in lib\DeltaInstaller.Common.ps1 (dot-sourced above) - shared
# with init_db.ps1 and upgrade_database.ps1. Only what's genuinely
# specific to this script's own installation phases stays here.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Update-SessionEnvironmentPath now lives in lib\DeltaInstaller.Common.ps1 -
# uninstall.ps1 needs the identical Machine+User PATH refresh (e.g. right
# after an MSI uninstall) that this script does after an install.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Node.js detection now lives in lib\DeltaInstaller.Common.ps1
# (Find-NodeExecutable, Get-InstalledNodeVersion) - uninstall.ps1 needs the
# exact same "is Node.js actually usable right now" detection this script
# uses, so it was promoted to the shared file the same way PostgreSQL
# detection already was, rather than let a second copy of either function
# exist.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Presentation helpers (this script only)
#
# Purely cosmetic - none of these decide anything or perform any
# installation action. They exist so setup.ps1's own screens (the main
# menu, each phase's "component already present" check, and the final
# summary) share one consistent look instead of each call site hand-
# rolling its own sequence of blank-line-separated Write-Host calls.
#
# Deliberately kept local to this script rather than promoted into
# lib\DeltaInstaller.Common.ps1: Write-SetupBanner/Write-PhaseBanner/
# Write-Success there are still used unchanged by init_db.ps1,
# upgrade_database.ps1, and lib\DeltaRuntimeArtifact.ps1, and this
# refactor's scope is setup.ps1's own presentation only.
# ---------------------------------------------------------------------------

# Show-Section now lives in lib\DeltaInstaller.Common.ps1 (dot-sourced
# above) - promoted there alongside the DELTA runtime start/verify
# functions that call it once setup-nginx.ps1/setup-iis.ps1 needed those
# too. Still used throughout this file exactly as before.

function Show-Warning {
    <#
      A standalone warning screen - "WARNING" followed by one or more
      message lines, each followed by a blank line, matching this
      installer's existing warning formatting (Confirm-
      DeltaFreshInstallation) exactly, just named and reusable.
    #>
    param([Parameter(Mandatory)][string[]]$Message)
    Write-Host ''
    Write-Host 'WARNING' -ForegroundColor Yellow
    Write-Host ''
    foreach ($line in $Message) {
        Write-Host $line
        Write-Host ''
    }
}

function Show-Success {
    <#
      Presentation-layer success line for this script's own new UI
      call sites (Show-InstallationSummary's checklist, phase
      completion messages) - functionally identical to the shared
      Write-Success, kept as a distinct name so this region doesn't
      reach back into the older vocabulary.
    #>
    param([Parameter(Mandatory)][string]$Message)
    Write-Host $Message -ForegroundColor Green
}

function Show-ComponentStatus {
    <#
      The consistent "a component was already found on this machine"
      screen each phase's detection branch prints - Node.js,
      PostgreSQL, PostGIS, and Phase 3's runtime-dependency check all
      funnel their "already installed" / "needs updating" / "different
      version present" messaging through this one layout instead of
      each hand-rolling its own sequence of Write-Host calls.

      $Fields is an ordered label/value list (e.g. Version/Status, or
      Installed/Required) so every caller's labels line up on the same
      colon column regardless of how many rows it has. $Message is the
      trailing line(s) explaining what happens next ("Skipping
      installation.", "Updating installation...").
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$Fields,
        [string[]]$Message
    )

    $labelWidth = ($Fields.Keys | Measure-Object -Property Length -Maximum).Maximum
    $rowFormat  = "{0,-$labelWidth} : {1}"

    Write-Host ''
    Write-Host $Name
    Write-Host ''
    foreach ($label in $Fields.Keys) {
        Write-Host ($rowFormat -f $label, $Fields[$label])
    }
    if ($Message) {
        Write-Host ''
        foreach ($line in $Message) {
            Write-Host $line
        }
    }
}

function Get-DeltaServiceStatusLine {
    <#
      How the DeltaApp registration is described to an administrator, in one
      place, because two screens now show it: the management menu and the
      repair screen that can precede it. Two independently-worded versions of
      the same fact is exactly how a service reported as "not installed" on
      one screen ends up described as something subtly different on the next.

      Produces "DeltaApp (Running, Automatic)" or "DeltaApp (Stopped,
      Automatic)" - the SCM's own status and start mode, nothing added.
      ServiceStartTypeDescription rather than ServiceStartType only so a
      service with no readable start type reads as "Unknown" instead of
      leaving an empty pair of parentheses on screen.
    #>
    param([Parameter(Mandatory)][PSCustomObject]$RuntimeState)

    if (-not $RuntimeState.ServiceInstalled) {
        return 'not installed'
    }

    return "$($Script:DeltaServiceName) ($($RuntimeState.ServiceStatus), $($RuntimeState.ServiceStartTypeDescription))"
}

function Resolve-DeltaServiceRepairPlan {
    <#
      The complete assessment behind Show-MainMenu's automatic
      migration/repair behaviour, in the order that keeps the menu instant.

      Two stages, and the split is the point. Stage one
      (Get-DeltaServiceRepairCondition) is pure and answers "is there
      anything wrong with the registration at all?" from values
      Get-DeltaRuntimeState has already read - no process is spawned, no
      file is opened, and for a healthy installation (the overwhelmingly
      common case) that is the entire cost. Only when it reports an actual
      condition does stage two run the prerequisite survey
      (Get-DeltaServicePrerequisiteReport), which resolves node.exe and asks
      Node to resolve the serve CLI - worth ~a process spawn, which is fine
      once but not on every redraw of a menu the operator is navigating.

      Returns Get-DeltaServiceRepairPlan's own plan object unchanged; this
      function only decides what to feed it.
    #>
    param(
        [Parameter(Mandatory)][string]$AppRoot,
        [Parameter(Mandatory)][PSCustomObject]$RuntimeState,
        [AllowNull()][AllowEmptyString()][string]$RawPort
    )

    $condition = Get-DeltaServiceRepairCondition `
        -ServiceInstalled $RuntimeState.ServiceInstalled `
        -ServiceStartType $RuntimeState.ServiceStartType `
        -DelayedAutoStart $RuntimeState.DelayedAutoStart `
        -ExecutablePresent $RuntimeState.ServiceExecutablePresent `
        -DefinitionPresent $RuntimeState.ServiceDefinitionPresent `
        -DefinitionValid $RuntimeState.ServiceDefinitionValid `
        -BinaryPathMatches $RuntimeState.ServiceBinaryPathMatches `
        -ServiceAccount $RuntimeState.ServiceAccount

    if ($condition -eq 'None') {
        return Get-DeltaServiceRepairPlan -Condition 'None'
    }

    # A startup-mode correction needs nothing from the deployment, so the
    # survey is skipped for it too - see Get-DeltaServiceRepairPlan, which
    # decides Configure before it ever looks at prerequisites.
    $prerequisitesSatisfied = $true
    $missingPrerequisites   = @()
    if ($condition -ne 'StartTypeDrift') {
        $report = Get-DeltaServicePrerequisiteReport -AppRoot $AppRoot -RawPort $RawPort
        $prerequisitesSatisfied = $report.Satisfied
        $missingPrerequisites   = $report.Missing
    }

    # "Running" here means DELTA is actually serving right now, by the same
    # process-ownership evidence the menu itself displays - it decides only
    # whether the operator is asked before the repair interrupts it.
    $runtimeRunning = ($RuntimeState.State -in @('Running', 'Starting')) -or ($RuntimeState.ProcessCount -gt 0)

    return Get-DeltaServiceRepairPlan `
        -Condition $condition `
        -PrerequisitesSatisfied $prerequisitesSatisfied `
        -MissingPrerequisites $missingPrerequisites `
        -UnrelatedPortOwner $RuntimeState.UnrelatedPortOwner `
        -RuntimeRunning $runtimeRunning `
        -DisabledByUninstall $RuntimeState.ServiceDisabledByUninstall
}

function Invoke-DeltaServiceLifecycleRepair {
    <#
      Carries out a repair plan. The doing half of the lifecycle repair;
      Get-DeltaServiceRepairPlan (lib\DeltaInstaller.Service.ps1) owns every
      decision, and this function owns none - it presents the plan, takes
      the operator's answer where one is required, and then composes
      EXISTING phases.

      The composition is the whole implementation, and its shape is
      deliberate:

          Install-DeltaWindowsService   (WinSW acquire/verify -> binary ->
                                         definition -> register -> ACLs,
                                         each already idempotent)
          Confirm-DeltaRuntimeNotRunning (SCM stop, then the narrow legacy/
                                          orphan cleanup, then the refusal
                                          if an unrelated process holds the
                                          port)
          Start-DeltaRuntimeForValidation (starts THROUGH the SCM, because
                                           by now the service exists)
          Confirm-DeltaRuntimeStarted    (process -> port -> real HTTP
                                          round trip)

      That is exactly the tail of setup.ps1's own orchestration block, with
      every phase that deploys, installs, migrates or rewrites something
      left out - which is precisely the claim this feature makes: a missing
      service is repaired without redeploying the runtime, reinstalling
      dependencies, touching .env, or going near the database. Nothing new
      is implemented here to achieve that; the phases that do the work are
      the same ones a full install runs, unchanged.

      Note what is NOT called: Suspend-DeltaRuntimeForDeployment. Its job is
      protecting application FILES that are about to be replaced, and it
      aborts the whole run when declined. Neither applies here - no file of
      the application is touched, and declining a repair must return the
      operator to the menu they came from, with the installation exactly as
      it was found.

      Returns what the caller should do next:
        'Repaired' - the repair ran and passed readiness; redraw the menu.
        'Declined' - the operator said no; nothing was changed.
        'Update'   - a prerequisite is missing; the caller should let the
                     normal full installation flow proceed.
        'Blocked'  - refused, with the reason already printed.
    #>
    param(
        [Parameter(Mandatory)][string]$AppRoot,
        [AllowNull()][System.Nullable[int]]$Port,
        [Parameter(Mandatory)][PSCustomObject]$Plan,
        [Parameter(Mandatory)][PSCustomObject]$RuntimeState
    )

    # Deliberately the same opening the management menu itself uses. This
    # screen replaces that menu on a repair run, and an operator who ran
    # setup.ps1 against an existing installation needs to see WHICH
    # installation was found and what its service currently looks like before
    # being asked anything about it - not a bare instruction about a service
    # they may not know exists.
    Show-Section -Title 'DELTA Windows Service'

    Write-Host 'Existing DELTA installation detected.'
    Write-Host ''
    Write-Host 'Location:'
    Write-Host $AppRoot
    Write-Host ''
    Write-Host "Windows service: $(Get-DeltaServiceStatusLine -RuntimeState $RuntimeState)"
    Write-Host ''
    Write-Host $Plan.Headline
    if ($Plan.Details.Count -gt 0) {
        Write-Host ''
        foreach ($line in $Plan.Details) {
            Write-Host $line
        }
    }

    if ($Plan.Action -eq 'Blocked') {
        Write-Host ''
        return 'Blocked'
    }

    if ($Plan.RequiresConfirmation) {
        $confirmed = Read-DeltaYesNoConfirmation -Body {
            Write-Host 'Continue?'
        }
        if (-not $confirmed) {
            Write-Host ''
            Write-Detail 'No changes were made.'
            return 'Declined'
        }
    }
    else {
        Write-Host ''
        Read-Host -Prompt 'Press Enter to continue' | Out-Null
    }

    if ($Plan.Action -eq 'Update') {
        return 'Update'
    }

    if (-not (Test-IsAdministrator)) {
        Stop-Setup 'Administrator privileges are required to configure the DELTA Windows Service. Re-run this script from an elevated PowerShell session.'
    }

    if ($Plan.Action -eq 'Configure') {
        # The minimum operation that exists: one sc.exe start-mode change.
        # No stop, no start, no re-registration, no rewritten definition -
        # a DELTA that is serving keeps serving straight through this.
        Write-Host ''
        Set-DeltaServiceStartMode
        return 'Repaired'
    }

    # Both variables the phases below read are set from what this menu has
    # already discovered, rather than re-resolved - the same passing-through
    # Show-MainMenu's own Start/Restart actions already do for
    # Restart-DeltaRuntimeForReverseProxy. A $null port cannot reach here:
    # the prerequisite survey rejects an invalid PORT, and an absent one was
    # already resolved to the default by the caller.
    $Script:DeltaRuntimeRoot = $AppRoot
    $Script:DeltaBackendPort = $Port
    # Explicitly cleared: this flag suppresses both the stop and the
    # readiness verification, and a repair that skipped its own verification
    # would report success it never established.
    $Script:DeltaSkipManagedInstanceRestart = $false

    Install-DeltaWindowsService
    Confirm-DeltaRuntimeNotRunning
    Start-DeltaRuntimeForValidation
    Confirm-DeltaRuntimeStarted

    Show-Section -Title 'DELTA Windows Service Ready'
    Write-Host "DELTA now runs as the $($Script:DeltaServiceName) Windows service and will start"
    Write-Host 'automatically when Windows boots.'
    Write-Host ''

    return 'Repaired'
}

# ---------------------------------------------------------------------------
# Installation-state detection and proposed operation (installer v1.0.14)
#
# setup.ps1's first screen no longer asks an operator with a normal,
# existing deployment to pick "1. Update DELTA" from a menu. It cross-checks
# what is actually on the machine, classifies it, shows the detected and
# target versions with ONE proposed operation, and asks for an explicit
# confirmation before anything changes:
#
#   Get-DeltaInstallationFacts      read-only evidence: registry, the actual
#                                   application directory and runtime,
#                                   .env, the database (through .env), the
#                                   Windows service / legacy launch mode,
#                                   this installer's own artifact and the
#                                   latest published runtime
#   Resolve-DeltaInstallationState  pure classification + proposal
#   Show-MainMenu                   presentation + the confirmation
#
# Declining changes nothing. "M" opens the unchanged management menu
# (Show-DeltaManagementMenu), so Reinstall, service repair, Start/Stop and
# the maintenance actions all stay reachable. Incomplete or ambiguous states
# never get a default operation - they are shown, and the operator must pick
# a path explicitly from the management menu.
# ---------------------------------------------------------------------------

$Script:DeltaApprovedOperation      = $null   # 'Install' | 'Update' once confirmed on the first screen
$Script:DeltaApprovedAppRoot        = $null   # the detected application directory the Update targets
$Script:DeltaApprovedRuntimeVersion = $null   # the runtime version shown and approved (Update only)

function Get-DeltaInstallationFacts {
    <#
      Read-only. Gathers every piece of evidence the classification needs
      and nothing else: no prompt, no download (one GitHub API GET for the
      latest release's version), no write. Database reads are SELECTs via
      the existing .env's own DATABASE_URL, best effort.
    #>
    param([string]$LegacyInstallPath = 'C:\DELTA')

    $f = [ordered]@{
        InstallerVersion      = $Script:DeltaInstallerVersion
        RegistryPresent       = $false
        RegistryInstallPath   = $null
        RegistryVersion       = $null
        RegistryPathExists    = $false
        LegacyPath            = $LegacyInstallPath
        LegacyEnvPresent      = $false
        LegacyItemsPresent    = $false
        AppRoot               = $null
        AppRootExists         = $false
        DeployedVersion       = $null
        RuntimeFilesPresent   = $false
        EnvPresent            = $false
        DatabaseUrlValid      = $false
        DatabaseName          = $null
        ServiceInstalled      = $false
        ServiceHealthy        = $false
        RuntimeStatus         = $null
        DatabaseChecked       = $false
        DatabaseReachable     = $false
        DatabaseExists        = $false
        DatabaseInitialized   = $false
        DatabaseVersion       = $null
        BundledVersion        = $null
        BundledSchema         = $null
        LatestVersion         = $null
    }

    $reg = Get-ItemProperty -LiteralPath $Script:DeltaRegistryKeyPath -ErrorAction SilentlyContinue
    if ($reg) {
        $f.RegistryPresent     = $true
        $f.RegistryInstallPath = Get-RegistryPropertyValue -InputObject $reg -Name 'InstallPath'
        $f.RegistryVersion     = Get-RegistryPropertyValue -InputObject $reg -Name 'Version'
        $f.RegistryPathExists  = [bool]($f.RegistryInstallPath -and (Test-Path -LiteralPath $f.RegistryInstallPath -PathType Container))
    }

    $f.LegacyEnvPresent = Test-Path -LiteralPath (Join-Path -Path $LegacyInstallPath -ChildPath '.env')
    foreach ($item in 'package.json', 'uploads', 'logs', 'build') {
        if (Test-Path -LiteralPath (Join-Path -Path $LegacyInstallPath -ChildPath $item)) { $f.LegacyItemsPresent = $true }
    }

    $f.AppRoot = if ($f.RegistryPathExists) { $f.RegistryInstallPath }
                 elseif ($f.LegacyEnvPresent -or $f.LegacyItemsPresent) { $LegacyInstallPath }
                 elseif ($f.RegistryInstallPath) { $f.RegistryInstallPath }
                 else { $null }

    if ($f.AppRoot -and (Test-Path -LiteralPath $f.AppRoot -PathType Container)) {
        $f.AppRootExists = $true
        $f.DeployedVersion = Get-DeltaDeployedRuntimeVersion -AppRoot $f.AppRoot
        $f.RuntimeFilesPresent = [bool]($f.DeployedVersion -and (Test-Path -LiteralPath (Join-Path -Path $f.AppRoot -ChildPath 'build')))
        $envPath = Join-Path -Path $f.AppRoot -ChildPath '.env'
        $f.EnvPresent = Test-Path -LiteralPath $envPath
        $url = $null
        if ($f.EnvPresent) {
            $url = ConvertFrom-DatabaseUrl -DatabaseUrl (Get-EnvFileValue -Path $envPath -Key 'DATABASE_URL')
            if ($url) { $f.DatabaseUrlValid = $true; $f.DatabaseName = $url.DatabaseName }
        }

        try {
            $rawPort = if ($f.EnvPresent) { Get-EnvFileValue -Path $envPath -Key 'PORT' } else { $null }
            $port = if ($rawPort -and (Test-ValidTcpPort -Value $rawPort)) { [int]$rawPort } else { $Script:DefaultDeltaBackendPort }
            $runtime = Get-DeltaRuntimeState -AppRoot $f.AppRoot -Port $port
            $f.ServiceInstalled = [bool]$runtime.ServiceInstalled
            $f.ServiceHealthy   = [bool]($runtime.ServiceInstalled -and -not $runtime.ServiceDamaged)
            $f.RuntimeStatus    = $runtime.State
        }
        catch { $f.RuntimeStatus = 'Unknown' }

        if ($url) {
            $pg = Find-PostgresInstallation
            if ($pg.Found -and $pg.PsqlPath) {
                $connection = New-DeltaPgConnection -BinDirectory (Split-Path -Path $pg.PsqlPath -Parent) -PostgresHost $url.PostgresHost `
                    -Port $url.Port -Username $url.Username -Password $url.Password
                $db = Get-DeltaDatabaseSchemaState -Connection $connection -DatabaseName $url.DatabaseName
                $f.DatabaseChecked     = $true
                $f.DatabaseReachable   = [bool]($db.Reachable -and -not $db.Error)
                $f.DatabaseExists      = [bool]$db.Exists
                $f.DatabaseInitialized = [bool]$db.Initialized
                $f.DatabaseVersion     = $db.Version
            }
        }
    }

    if (Test-Path -LiteralPath (Join-Path -Path $Script:DeltaRuntimeSourceDirectory -ChildPath 'package.json')) {
        $bundled = Get-DeltaArtifactSchemaContract -RuntimeDirectory $Script:DeltaRuntimeSourceDirectory
        $f.BundledVersion = $bundled.PackageVersion
        if ($bundled.IsValid) { $f.BundledSchema = $bundled.TargetSchemaVersion }
    }
    $latest = Get-DeltaLatestReleaseInfo
    if ($latest) { $f.LatestVersion = $latest.Version }

    return [pscustomobject]$f
}

function Compare-DeltaLooseVersion {
    <# -1 / 0 / 1, or $null when either side cannot be compared. #>
    param([AllowNull()][string]$Left, [AllowNull()][string]$Right)
    if (-not $Left -or -not $Right) { return $null }
    $l = ConvertTo-DeltaComparableVersion -RawVersion $Left
    $r = ConvertTo-DeltaComparableVersion -RawVersion $Right
    if (-not $l -or -not $r) { return $null }
    return $l.CompareTo($r)
}

function Resolve-DeltaTargetRuntime {
    <#
      Pure. The runtime version this run would actually deploy - the same
      rule Update-DeltaRuntimeArtifact applies when it stages the artifact:
      a latest release that is NEWER than the bundled runtime is downloaded
      (after approval); otherwise the bundled runtime is kept. The first
      screen therefore never shows, approves or compares against a version
      lower than the one that will be staged (never downgrade).

      Source: 'Latest' | 'Bundled' | 'Ambiguous' (both known, but they
      cannot be compared - fail closed: no version is guessed) | $null
      (neither known).
    #>
    param([AllowNull()][string]$LatestVersion, [AllowNull()][string]$BundledVersion)

    if (-not $LatestVersion -and -not $BundledVersion) { return [pscustomobject]@{ Version = $null; Source = $null } }
    if (-not $LatestVersion)  { return [pscustomobject]@{ Version = $BundledVersion; Source = 'Bundled' } }
    if (-not $BundledVersion) { return [pscustomobject]@{ Version = $LatestVersion; Source = 'Latest' } }
    $cmp = Compare-DeltaLooseVersion -Left $LatestVersion -Right $BundledVersion
    if ($null -eq $cmp) { return [pscustomobject]@{ Version = $null; Source = 'Ambiguous' } }
    if ($cmp -gt 0)     { return [pscustomobject]@{ Version = $LatestVersion; Source = 'Latest' } }
    return [pscustomobject]@{ Version = $BundledVersion; Source = 'Bundled' }
}

function Resolve-DeltaInstallationState {
    <#
      Pure. Classifies the facts and proposes at most ONE operation.

      State                Proposal  Meaning
      Fresh                Install   nothing DELTA-related on this machine
      UpdateAvailable      Update    a complete, consistent deployment that
                                     is behind: runtime, database schema,
                                     installer registration, or launch mode
                                     (a legacy deployment with no Windows
                                     service, e.g. installer v1.0.11)
      Current              Manage    complete and up to date - no mutation
                                     is proposed
      NewerThanInstaller   Manage    the deployment or its database is newer
                                     than what this installer would deploy -
                                     an update would be a downgrade
      Incomplete           Review    something a deployment needs is missing
      Ambiguous            Review    the evidence disagrees about which
                                     deployment this is

      Review never carries a default operation: the operator has to pick a
      path (Reinstall, repair, ...) explicitly, so an incomplete or ambiguous
      installation is never overwritten on a single keypress.
    #>
    param([Parameter(Mandatory)]$Facts)

    $findings = New-Object System.Collections.Generic.List[string]
    $reasons  = New-Object System.Collections.Generic.List[string]
    $targetInfo = Resolve-DeltaTargetRuntime -LatestVersion $Facts.LatestVersion -BundledVersion $Facts.BundledVersion
    $target   = $targetInfo.Version
    $result = { param($state, $proposal)
        [pscustomobject]@{
            State          = $state
            Proposal       = $proposal
            AppRoot        = $Facts.AppRoot
            TargetVersion  = $target
            TargetSource   = $targetInfo.Source
            UpdateReasons  = $reasons.ToArray()
            Findings       = $findings.ToArray()
            LaunchMode     = if ($Facts.ServiceInstalled) { 'Windows service' } elseif ($Facts.AppRootExists) { 'Legacy (no Windows service)' } else { $null }
        }
    }

    $nothingRegistered = -not $Facts.RegistryPresent -or -not $Facts.RegistryInstallPath
    if ($nothingRegistered -and -not $Facts.LegacyEnvPresent -and -not $Facts.LegacyItemsPresent) {
        return (& $result 'Fresh' 'Install')
    }

    # Ambiguity: two different places both look like the deployment.
    if ($Facts.RegistryPathExists -and $Facts.LegacyEnvPresent -and
        ($Facts.RegistryInstallPath.TrimEnd('\') -ne $Facts.LegacyPath.TrimEnd('\'))) {
        $findings.Add("The registry points at $($Facts.RegistryInstallPath), but $($Facts.LegacyPath) also holds a configured deployment (.env).")
        return (& $result 'Ambiguous' 'Review')
    }
    if ($Facts.RegistryPresent -and $Facts.RegistryInstallPath -and -not $Facts.RegistryPathExists) {
        if ($Facts.LegacyEnvPresent -or $Facts.LegacyItemsPresent) {
            $findings.Add("The registry points at $($Facts.RegistryInstallPath), which does not exist; $($Facts.LegacyPath) holds DELTA files instead.")
            return (& $result 'Ambiguous' 'Review')
        }
        $findings.Add("DELTA is registered at $($Facts.RegistryInstallPath), but that directory does not exist.")
        return (& $result 'Incomplete' 'Review')
    }

    if (-not $Facts.RuntimeFilesPresent) { $findings.Add("No complete DELTA runtime in $($Facts.AppRoot) (package.json / build missing or unreadable).") }
    if (-not $Facts.EnvPresent)          { $findings.Add("No configuration (.env) in $($Facts.AppRoot).") }
    elseif (-not $Facts.DatabaseUrlValid) { $findings.Add('The .env has no usable DATABASE_URL.') }
    if ($Facts.DatabaseChecked -and $Facts.DatabaseReachable) {
        if (-not $Facts.DatabaseExists)          { $findings.Add("The configured database '$($Facts.DatabaseName)' does not exist.") }
        elseif (-not $Facts.DatabaseInitialized) { $findings.Add("The configured database '$($Facts.DatabaseName)' has no dts_system_info table.") }
        elseif (-not (ConvertTo-DeltaSchemaVersion -VersionText $Facts.DatabaseVersion)) { $findings.Add("The database's schema version '$($Facts.DatabaseVersion)' cannot be read as one version.") }
    }
    if ($findings.Count -gt 0) {
        return (& $result 'Incomplete' 'Review')
    }

    # Fail closed: when the latest release and the bundled runtime cannot be
    # compared, no target is guessed and no operation is proposed.
    if ($targetInfo.Source -eq 'Ambiguous') {
        $findings.Add("The target runtime cannot be determined: the latest release '$($Facts.LatestVersion)' and the bundled runtime '$($Facts.BundledVersion)' cannot be compared as versions.")
        return (& $result 'Ambiguous' 'Review')
    }

    # Complete deployment. Newer than what this installer would deploy?
    # The bundled artifact's schema is known now only when the bundled
    # runtime is the target; a newer latest release's schema is read from
    # its artifact and verified before anything changes.
    $runtimeCmp = Compare-DeltaLooseVersion -Left $Facts.DeployedVersion -Right $target
    $schemaCmp  = if ($targetInfo.Source -eq 'Bundled') { Compare-DeltaLooseVersion -Left $Facts.DatabaseVersion -Right $Facts.BundledSchema } else { $null }
    if ($runtimeCmp -eq 1 -or $schemaCmp -eq 1) {
        if ($runtimeCmp -eq 1) { $findings.Add("The deployed runtime $($Facts.DeployedVersion) is newer than $target, the runtime this installer would deploy.") }
        if ($schemaCmp -eq 1)  { $findings.Add("The database schema $($Facts.DatabaseVersion) is newer than $($Facts.BundledSchema), the schema this installer's artifact targets.") }
        return (& $result 'NewerThanInstaller' 'Manage')
    }

    if ($runtimeCmp -eq -1) { $reasons.Add("runtime $($Facts.DeployedVersion) -> $target") }
    elseif ($null -eq $runtimeCmp -and -not $target) { $findings.Add('The latest DELTA runtime version could not be determined (GitHub unreachable, nothing bundled) - it is checked again if you update.') }
    if ($schemaCmp -eq -1) { $reasons.Add("database schema $($Facts.DatabaseVersion) -> $($Facts.BundledSchema)") }
    $installerCmp = Compare-DeltaLooseVersion -Left $Facts.RegistryVersion -Right $Facts.InstallerVersion
    if (-not $Facts.RegistryVersion) { $reasons.Add("registration: not registered by any installer -> $($Facts.InstallerVersion)") }
    elseif ($installerCmp -eq -1) { $reasons.Add("installer $($Facts.RegistryVersion) -> $($Facts.InstallerVersion)") }
    if (-not $Facts.ServiceInstalled) { $reasons.Add('launch mode: legacy (no Windows service) -> DeltaApp Windows service') }

    if ($reasons.Count -gt 0) {
        if (-not $Facts.ServiceHealthy -and $Facts.ServiceInstalled) { $findings.Add('The DeltaApp service registration needs repair; the update re-creates it.') }
        return (& $result 'UpdateAvailable' 'Update')
    }

    if (-not $Facts.ServiceHealthy) { $findings.Add('The DeltaApp Windows service needs repair - choose M to repair it.') }
    return (& $result 'Current' 'Manage')
}

function Show-DeltaInstallationAssessment {
    param([Parameter(Mandatory)]$Facts, [Parameter(Mandatory)]$Assessment)

    $na = { param($v, $alt) if ($v) { $v } else { $alt } }
    $stateText = switch ($Assessment.State) {
        'Fresh'              { 'No DELTA installation found - fresh installation' }
        'UpdateAvailable'    { 'Existing DELTA installation - update available' }
        'Current'            { 'Existing DELTA installation - already current' }
        'NewerThanInstaller' { 'Existing DELTA installation - NEWER than this installer' }
        'Incomplete'         { 'INCOMPLETE DELTA installation' }
        'Ambiguous'          { 'AMBIGUOUS DELTA installation' }
    }

    $fields = [ordered]@{ 'This installer' = $Facts.InstallerVersion }
    if ($Assessment.State -ne 'Fresh') {
        $fields['Registration'] = if ($Facts.RegistryPresent) { "installer $(& $na $Facts.RegistryVersion '(no version)'), $(& $na $Facts.RegistryInstallPath '(no path)')" } else { 'not registered' }
        $fields['Application']  = "$(& $na $Facts.AppRoot '(none)'), runtime $(& $na $Facts.DeployedVersion '(unknown)')"
        $fields['Configuration'] = if ($Facts.EnvPresent) { if ($Facts.DatabaseUrlValid) { ".env, database $($Facts.DatabaseName)" } else { '.env (no usable DATABASE_URL)' } } else { 'missing' }
        $fields['Database'] = if (-not $Facts.DatabaseChecked) { 'not checked yet (verified before anything changes)' }
                              elseif (-not $Facts.DatabaseReachable) { 'not reachable now (verified before anything changes)' }
                              elseif (-not $Facts.DatabaseExists) { 'missing' }
                              else { "schema $(& $na $Facts.DatabaseVersion '(none)')" }
        $fields['Launch mode'] = "$($Assessment.LaunchMode)$(if ($Facts.RuntimeStatus) { ", $($Facts.RuntimeStatus)" })"
    }
    $fields['Target runtime'] = switch ($Assessment.TargetSource) {
        'Latest'    { "$($Assessment.TargetVersion) (latest release$(if ($Facts.BundledVersion -and $Facts.BundledVersion -ne $Assessment.TargetVersion) { "; bundled $($Facts.BundledVersion)" }))" }
        'Bundled'   { if ($Facts.LatestVersion) { if ($Facts.LatestVersion -eq $Assessment.TargetVersion) { "$($Assessment.TargetVersion) (latest release)" } else { "$($Assessment.TargetVersion) (bundled; latest release $($Facts.LatestVersion))" } } else { "$($Assessment.TargetVersion) (bundled; GitHub not reachable)" } }
        'Ambiguous' { "unknown (latest release $($Facts.LatestVersion) and bundled $($Facts.BundledVersion) cannot be compared)" }
        default     { 'unknown (GitHub not reachable, nothing bundled)' }
    }
    $fields['Target schema'] = if ($Facts.BundledSchema -and $Assessment.TargetSource -eq 'Bundled') { $Facts.BundledSchema } else { 'read from the artifact and verified before anything changes' }
    $fields['State'] = $stateText

    Show-ComponentStatus -Name 'DELTA installation check' -Fields $fields
    foreach ($line in $Assessment.Findings) { Write-Host "  ! $line" -ForegroundColor Yellow }
}

function Read-DeltaProposedOperationChoice {
    <#
      The one confirmation of the first screen. Returns 'Proceed', 'Menu',
      'Full' (Review only: the full installer with every choice asked, no
      approval carried over) or 'Exit'. Y is only accepted when an operation is proposed; Enter
      means the safe choice (Exit when something would change, the
      management menu when nothing is proposed). '1' is still accepted for
      an Update proposal, so an operator (or script) used to the old menu's
      "1. Update DELTA" lands on the same operation. Bounded like
      Read-DeltaNodeUpgradeConfirmation: five unusable answers (also what a
      closed stdin produces) exit without changes.
    #>
    param([Parameter(Mandatory)][string]$Proposal)

    $canProceed = $Proposal -in @('Install', 'Update')
    $canMenu    = $Proposal -ne 'Install'
    $prompt = switch ($Proposal) {
        'Install' { 'Proceed with the installation? [Y = install, N = exit without changes]' }
        'Update'  { 'Proceed? [Y = update, M = other options, N = exit without changes]' }
        'Review'  { 'Choose: [R = run the full installer, every step asked explicitly; M = management options; N = exit without changes]' }
        default   { 'Choose: [M = management options, N = exit without changes]' }
    }

    for ($try = 1; $try -le 5; $try++) {
        $answer = Read-Host -Prompt $prompt
        $answer = if ($null -eq $answer) { '' } else { $answer.Trim() }
        if ($canProceed -and ($answer -in @('Y', 'y') -or ($Proposal -eq 'Update' -and $answer -eq '1'))) { return 'Proceed' }
        if ($Proposal -eq 'Review' -and $answer -in @('R', 'r')) { return 'Full' }
        if ($canMenu -and ($answer -in @('M', 'm') -or ($Proposal -notin @('Install', 'Update') -and $answer -eq ''))) { return 'Menu' }
        if ($answer -in @('N', 'n') -or ($answer -eq '' -and $canProceed)) { return 'Exit' }
        Write-Host "'$answer' is not a valid choice here." -ForegroundColor Yellow
    }
    Write-Host 'No valid answer was given - exiting without changes.'
    return 'Exit'
}

function Show-MainMenu {
    <#
      Installer v1.0.14 first screen: detect, classify, propose, confirm -
      see the section header above. Returns $true when the full
      install/update flow should run (an approved Install/Update, or
      Update/Reinstall chosen from the management menu), $false to exit
      having changed nothing.

      An approved proposal is recorded ($Script:DeltaApproved*) so the flow
      does not ask again for what was just confirmed: the detected
      application directory (Resolve-DeltaAppRoot), the Upgrade lifecycle
      (Resolve-ExistingDeltaDeployment) and the runtime version that was
      shown (Update-DeltaRuntimeArtifact). Every later safety gate - the
      artifact contract, database preflight, backups, DELTA's own stop
      confirmation - still runs. Paths chosen from the management menu keep
      their full, unchanged prompts.
    #>
    $Script:DeltaApprovedOperation = $null
    $Script:DeltaApprovedAppRoot = $null
    $Script:DeltaApprovedRuntimeVersion = $null

    Write-Step 'Checking this machine for an existing DELTA installation (read-only)...'
    $facts = Get-DeltaInstallationFacts
    $assessment = Resolve-DeltaInstallationState -Facts $facts
    Show-DeltaInstallationAssessment -Facts $facts -Assessment $assessment

    Write-Host ''
    switch ($assessment.Proposal) {
        'Install' {
            Write-Host 'Proposed operation: install DELTA'
            Write-Host ''
            Write-Host '  - DELTA Application'
            Write-Host "  - Node.js v$($Script:RequiredNodeVersion) (an existing newer Node.js is kept)"
            Write-Host "  - PostgreSQL $($Script:RequiredPostgresVersion)"
            Write-Host "  - PostGIS $($Script:RequiredPostGISVersion)"
        }
        'Update' {
            Write-Host "Proposed operation: update the DELTA installation at $($assessment.AppRoot)"
            Write-Host ''
            foreach ($r in $assessment.UpdateReasons) { Write-Host "  - $r" }
            Write-Host ''
            Write-Host 'DELTA will be stopped during the update. The database is migrated only if the artifact''s'
            Write-Host 'verified migration chain requires it, after verified backups of the database and the'
            Write-Host 'application. Configuration, uploads and logs are preserved.'
        }
        'Manage' {
            Write-Host 'No installation or update is proposed - nothing will be changed unless you choose an option.'
        }
        'Review' {
            Write-Host 'No operation is proposed for an incomplete or ambiguous installation.' -ForegroundColor Yellow
            Write-Host 'Review the findings above. To proceed, open the management options and choose an'
            Write-Host 'operation explicitly (for example Reinstall DELTA, which backs up before replacing).'
        }
    }
    Write-Host ''

    $choice = Read-DeltaProposedOperationChoice -Proposal $assessment.Proposal
    Write-Host ''

    switch ($choice) {
        'Proceed' {
            $Script:DeltaApprovedOperation = $assessment.Proposal
            if ($assessment.Proposal -eq 'Update') {
                $Script:DeltaApprovedAppRoot = $assessment.AppRoot
                $Script:DeltaApprovedRuntimeVersion = $assessment.TargetVersion
            }
            return $true
        }
        'Full' {
            # Deliberately NO approvals: every prompt - application directory,
            # lifecycle (with its backups), database choice - is asked.
            return $true
        }
        'Menu' {
            $menuPath = if ($assessment.AppRoot -and (Test-Path -LiteralPath $assessment.AppRoot -PathType Container)) { $assessment.AppRoot } else { $null }
            if (-not $menuPath) {
                Write-Host 'There is no application directory to manage. Re-run setup.ps1 and choose R to run the full'
                Write-Host 'installer, or remove the stale registration (uninstall.ps1).'
                return $false
            }
            return (Show-DeltaManagementMenu -InstallPath $menuPath)
        }
        default {
            Write-Detail 'No changes were made.'
            return $false
        }
    }
}

function Assert-DeltaStagedRuntimeMatchesApproval {
    <#
      Runs right after Update-DeltaRuntimeArtifact has staged the artifact
      in the installer folder and BEFORE anything on the server changes.
      When the first screen's Update was approved for a specific runtime
      version, the staged runtime must be exactly that version - otherwise
      (GitHub unreachable or a different release between the screen and the
      download, a declined or failed download, an unreadable or unparsable
      version) setup stops: the operator never gets a runtime they did not
      approve. Exact string match after a leading v is dropped; anything
      that is not provably equal fails closed. No approval (fresh install,
      full installer, management menu): nothing to check - those paths keep
      their own prompts.
    #>
    param(
        [AllowNull()][AllowEmptyString()][string]$ApprovedVersion,
        [Parameter(Mandatory)][string]$RuntimeDirectory
    )
    if (-not $ApprovedVersion) { return }
    $staged = Get-DeltaRuntimeLocalVersion -RuntimeDirectory $RuntimeDirectory
    $norm = { param($v) if ($v) { $v.Trim().TrimStart('v', 'V') } else { $null } }
    if (-not $staged -or (& $norm $staged) -ne (& $norm $ApprovedVersion)) {
        Stop-Setup "The staged DELTA runtime is $(if ($staged) { $staged } else { 'unreadable' }), but runtime $ApprovedVersion was approved on the first screen. Nothing on this server was changed. Re-run setup.ps1 to review the update again."
    }
    Write-Detail "Staged runtime $staged matches the approved runtime."
}

function Show-DeltaManagementMenu {
    <#
      Installer v1.0.14: the existing-installation management menu, reached
      from Show-MainMenu's "M - more options" (and from the post-install
      reverse-proxy screen). Until v1.0.13 this WAS Show-MainMenu; the text
      below describes it unchanged.

      The first screen shown after the installer banner (Initialize-
      Setup). Also re-entered directly - same function, never a copy -
      by Invoke-DeltaOptionalReverseProxySetup's "Open DELTA Management
      Menu" option at the end of a fresh installation, once
      Register-DeltaInstallation has made this run's installation
      discoverable to the exact same Get-DeltaInstallPath detection
      below (see that call site for how the $true return is interpreted
      there). Purely a presentation-layer front door: it does not
      decide *how* an existing DELTA deployment is handled -
      Resolve-ExistingDeltaDeployment still owns that, completely
      unchanged, once Resolve-DeltaAppRoot below knows the target
      directory. It only tells the operator up front whether a DELTA
      installation was found (via the existing, unmodified
      Get-DeltaInstallPath discovery helper - never re-implemented
      here) and gives them a chance to back out before anything below
      touches disk.

      Returns $true if the orchestration below should proceed, $false
      if the operator chose to stop here (bare-N on the fresh-install
      prompt, or "Exit" on the existing-install menu) - the caller
      exits immediately in that case, before any installation action
      has run.

      Before the existing-installation menu is drawn, the DeltaApp service
      registration is assessed (Resolve-DeltaServiceRepairPlan) and, where
      it is missing, damaged, misdirected or disabled, repaired or migrated
      (Invoke-DeltaServiceLifecycleRepair) rather than presented as one more
      thing for the operator to diagnose. That is a lifecycle decision, not
      a presentation one, which is why neither the condition nor the action
      is decided in this file - both come from the pure decision table in
      lib\DeltaInstaller.Service.ps1, and the work itself is done by the
      same installation phases a full run uses. A healthy service-managed
      installation reaches none of it and sees the identical menu it always
      did.

      The existing-installation menu also shows the DELTA application's
      current runtime state and offers the matching runtime actions
      (Stop/Restart while running, Start while stopped) - state is
      re-derived at the top of every loop iteration (the same
      per-iteration re-read setup-nginx.ps1's own
      Show-DeltaNginxManagementMenu already uses) so a just-run action
      is reflected immediately rather than a stale snapshot. "Running"
      is decided ONLY by process ownership (Get-RunningDeltaProcesses'
      command-line match against this specific installation), never by
      the configured port being listened on - an unrelated process
      owning that port is reported as exactly that (via
      Test-TcpPortAvailable's own PID cross-referenced against the
      matched DELTA processes, the same cross-reference
      Resolve-DeltaApplicationPort already uses), and is never
      something any action here stops or kills. The displayed port
      follows Resolve-DeltaBackendPort's own contract (PORT from .env
      via Get-EnvFileValue; absent -> $Script:DefaultDeltaBackendPort;
      invalid -> flagged, and the Start/Restart actions themselves
      abort inside Resolve-DeltaBackendPort with the full corrective
      message).

      The runtime actions are recovery-style menu options like the
      password reset below - they fall back into this loop rather than
      returning, and reuse the existing lifecycle helpers unchanged:
      Stop-RunningDeltaInstance (graceful -> bounded wait -> force ->
      bounded wait) for Stop, and Restart-DeltaRuntimeForReverseProxy
      (Resolve-DeltaBackendPort -> Confirm-DeltaRuntimeNotRunning ->
      Start-DeltaRuntimeForValidation -> Confirm-DeltaRuntimeStarted,
      every wait bounded) for Start/Restart - Start differing only in
      refusing outright if a DELTA instance is already running by the
      time it's chosen (its stop stage would otherwise make "Start"
      silently behave as a restart). A failed action still calls
      Stop-Setup, which throws out to this script's own top-level
      try/catch - the same convention every other menu-triggered
      failure here already follows.
    #>
    param([Parameter(Mandatory)][string]$InstallPath)

    $existingInstallPath = $InstallPath
    $existingEnvPath = Join-Path -Path $existingInstallPath -ChildPath '.env'

    # Which repair conditions have already had their turn in THIS menu
    # session. A repair that succeeds does not recur (the condition is gone
    # when the state is re-derived), so this exists for the two cases where
    # it would: an operator who declined, and a repair that reported success
    # without actually resolving the condition. Either way the operator gets
    # the ordinary menu on the next pass instead of the same prompt forever.
    $handledRepairConditions = @()

    # Installer v1.0.16: once per menu session, an existing IIS or NGINX
    # front end that lacks the reverse-proxy origin rule (HTTPS logins fail
    # without it) is reported and its in-place repair offered - asked, not
    # automatic, because nothing on this path was approved to change yet.
    # Silent when every configuration is already current or none exists.
    [void](Invoke-DeltaReverseProxyOriginRepair -AppRoot $existingInstallPath -Mode Prompt -Quiet -Title 'Reverse Proxy Login Compatibility')

    while ($true) {
        $portNumber = $null
        $rawPort = Get-EnvFileValue -Path $existingEnvPath -Key 'PORT'
        if ([string]::IsNullOrWhiteSpace($rawPort)) {
            $portNumber = $Script:DefaultDeltaBackendPort
        }
        elseif (Test-ValidTcpPort -Value $rawPort) {
            $portNumber = [int]$rawPort
        }
        $portDisplay = if ($null -ne $portNumber) { "$portNumber" } else { "'$rawPort' (invalid - PORT in .env must be 1-65535)" }

        # One call replaces what used to be three separate derivations here
        # (process ownership, launcher orphan detection, port cross-
        # reference) and adds Service Control Manager state alongside them -
        # see Get-DeltaRuntimeState in lib\DeltaInstaller.Service.ps1. The
        # underlying evidence is unchanged: "Running" still requires this
        # installation's OWN process, matched by command line, and an
        # unrelated process on the configured port is still reported rather
        # than touched. No HTTP probe here - the menu redraws on every
        # action and must stay instant.
        $runtimeState = Get-DeltaRuntimeState -AppRoot $existingInstallPath -Port $portNumber

        # A DELTA deployment whose Windows Service is missing, damaged, or
        # disabled is a migration/repair condition, not a runtime state to
        # present as a choice: the service IS the supported way DELTA runs,
        # so an administrator should not have to know what WinSW is, or pick
        # "Update DELTA", merely to obtain it. Assessed before the menu is
        # drawn, and free for a healthy installation - see
        # Resolve-DeltaServiceRepairPlan for why the expensive half of the
        # assessment only runs once something is actually wrong.
        #
        # Nothing here decides anything itself: the condition, the action,
        # and whether the operator is asked all come from the pure decision
        # table in lib\DeltaInstaller.Service.ps1.
        $repairPlan = Resolve-DeltaServiceRepairPlan `
            -AppRoot $existingInstallPath `
            -RuntimeState $runtimeState `
            -RawPort $rawPort

        if ($repairPlan.Action -ne 'None' -and $repairPlan.Condition -notin $handledRepairConditions) {
            $handledRepairConditions += $repairPlan.Condition

            $outcome = Invoke-DeltaServiceLifecycleRepair `
                -AppRoot $existingInstallPath `
                -Port $portNumber `
                -Plan $repairPlan `
                -RuntimeState $runtimeState

            # 'Update' is the only outcome that leaves this menu: the
            # existing full installation flow is what owns restoring a
            # missing prerequisite, and returning $true is how this function
            # has always handed control to it. 'Repaired' and 'Declined'
            # both fall back into this loop, which re-derives the state from
            # scratch and draws the ordinary menu. 'Blocked' does the same,
            # having already printed why - the operator still has Update,
            # Reinstall and Exit available.
            if ($outcome -eq 'Update') {
                return $true
            }

            continue
        }

        # Whether DELTA has any runtime presence at all decides which menu
        # layout is shown - the same distinction the previous
        # ($isRunning -or $isLauncherOnly) test drew, now covering the
        # service-managed states too.
        $hasRuntimePresence = $runtimeState.State -in @('Running', 'Starting', 'Broken')
        $unrelatedPortOwner = $runtimeState.UnrelatedPortOwner

        Write-Host 'Existing DELTA installation detected.'
        Write-Host ''
        Write-Host 'Location:'
        Write-Host $existingInstallPath
        Write-Host ''
        # Shared with the repair screen (Get-DeltaServiceStatusLine), plus the
        # consequence, which only this screen is in a position to state: from
        # here the operator is choosing what to do next.
        $serviceLine = Get-DeltaServiceStatusLine -RuntimeState $runtimeState
        if (-not $runtimeState.ServiceInstalled) {
            $serviceLine += ' (DELTA will not start automatically at boot)'
        }
        Write-Host "Windows service  : $serviceLine"
        Write-Host "DELTA application: $($runtimeState.State)"
        Write-Host "Port: $portDisplay"

        switch ($runtimeState.State) {
            'Broken' {
                Write-Host ''
                if ($runtimeState.ServiceInstalled -and $runtimeState.ServiceStatus -eq 'Running' -and $runtimeState.ProcessCount -eq 0) {
                    Write-Host 'The DELTA service is running, but no DELTA application process was found.' -ForegroundColor Yellow
                }
                elseif ($runtimeState.LegacyLauncherCount -gt 0) {
                    Write-Host 'A DELTA launcher process is still running, but no DELTA server process was found.' -ForegroundColor Yellow
                }
                else {
                    Write-Host 'A DELTA process is running without its Windows service supervising it.' -ForegroundColor Yellow
                }
                Write-Host 'Choose "Stop DELTA" to clean it up, or "Restart DELTA" to recover.' -ForegroundColor Yellow
            }
            'Damaged' {
                # Only reached when the automatic repair above was declined,
                # blocked, or already attempted this session - it is the
                # normal handler for this state otherwise.
                Write-Host ''
                Write-Host "The $($Script:DeltaServiceName) service is registered, but its service files are missing or invalid." -ForegroundColor Yellow
                Write-Host 'Choose "Start DELTA" to repair the service, or "Update DELTA" to redeploy DELTA as well.' -ForegroundColor Yellow
            }
            'Starting' {
                Write-Host ''
                Write-Host 'DELTA is starting - it is running but not yet listening on its configured port.' -ForegroundColor Yellow
            }
        }

        if ($unrelatedPortOwner) {
            Write-Host ''
            Write-Host "Port $portNumber is currently in use by another process: $unrelatedPortOwner" -ForegroundColor Yellow
            Write-Host 'DELTA cannot use this port until it is free, or PORT in .env is changed.' -ForegroundColor Yellow
        }
        Write-Host ''
        Write-Host 'Choose an option:'
        Write-Host ''
        Write-Host '1. Update DELTA'
        Write-Host '2. Reinstall DELTA'
        if ($hasRuntimePresence) {
            Write-Host '3. Stop DELTA'
            Write-Host '4. Restart DELTA'
            Write-Host '5. Configure email / SMTP'
            Write-Host '6. Reset administrator password'
            Write-Host '7. DELTA access guide'
            Write-Host '8. Exit'
        }
        else {
            Write-Host '3. Start DELTA'
            Write-Host '4. Configure email / SMTP'
            Write-Host '5. Reset administrator password'
            Write-Host '6. DELTA access guide'
            Write-Host '7. Exit'
        }
        Write-Host ''
        $choice = Read-Host -Prompt 'Selection'
        Write-Host ''

        # Map the state-dependent numbering back to one stable set of
        # action names, so the action handling below stays a single
        # switch regardless of which menu layout was shown. Empty string,
        # not $null, for an unmatched choice - switch over $null iterates
        # zero times and would skip even its own default branch.
        $action = ''
        if ($hasRuntimePresence) {
            switch ($choice.Trim()) {
                '1' { $action = 'Update' }
                '2' { $action = 'Reinstall' }
                '3' { $action = 'Stop' }
                '4' { $action = 'Restart' }
                '5' { $action = 'ConfigureEmail' }
                '6' { $action = 'ResetPassword' }
                '7' { $action = 'AccessGuide' }
                '8' { $action = 'Exit' }
            }
        }
        else {
            switch ($choice.Trim()) {
                '1' { $action = 'Update' }
                '2' { $action = 'Reinstall' }
                '3' { $action = 'Start' }
                '4' { $action = 'ConfigureEmail' }
                '5' { $action = 'ResetPassword' }
                '6' { $action = 'AccessGuide' }
                '7' { $action = 'Exit' }
            }
        }

        switch ($action) {
            'Update'    { return $true }
            'Reinstall' { return $true }
            'Stop' {
                # Recovery-only action: never returns $true/$false itself -
                # falling out of this case with no `return` (same pattern
                # setup-nginx.ps1's own management menu already uses for
                # its own non-exiting actions) re-enters this while loop,
                # which re-derives the runtime state and redisplays the
                # menu. Same for Restart/Start/ResetPassword below.
                #
                # Service-managed installations stop through the Service
                # Control Manager. Terminating a supervised process instead
                # would achieve nothing - WinSW restarts it - so direct
                # termination is reached only for what the SCM cannot stop:
                # a legacy instance, an orphaned launcher, or a service stop
                # that genuinely exceeded its timeout.
                if ($runtimeState.ServiceInstalled) {
                    Write-Step "Stopping the $($Script:DeltaServiceName) service..."
                    if (Stop-DeltaWindowsService) {
                        Write-Success '    DELTA service stopped.'
                    }
                    else {
                        Write-Host 'The service did not stop within the timeout - cleaning up its processes directly.' -ForegroundColor Yellow
                    }
                }
                Stop-RunningDeltaInstance -DeltaRuntimeRoot $existingInstallPath
            }
            'Restart' {
                # $Script:DeltaInstallPath/$Script:DeltaEnvPath are the two
                # variables Restart-DeltaRuntimeForReverseProxy's other
                # callers have Resolve-DeltaInstallation set - this menu
                # already discovered the identical path itself
                # (Get-DeltaInstallPath above), so it is passed through
                # rather than re-resolved.
                $Script:DeltaInstallPath = $existingInstallPath
                $Script:DeltaEnvPath = $existingEnvPath
                Restart-DeltaRuntimeForReverseProxy
            }
            'Start' {
                # Starting DELTA means starting the service. This branch is
                # only reachable without one when the operator declined the
                # repair offered above (or it was blocked), and answering
                # "Start DELTA" is a clear statement that they do want DELTA
                # running - so the supported way to get there is offered
                # again rather than quietly falling back to the legacy
                # cmd.exe -> dotenv -> yarn -> node chain, which would start
                # DELTA in a form that does not survive a reboot and is not
                # what this installer now deploys.
                #
                # Clearing the suppression list and falling out of this case
                # (no `return`) re-enters the loop, which re-derives the
                # state and re-offers the repair - the same fall-through the
                # Stop case above documents.
                if (-not $runtimeState.ServiceInstalled -or $runtimeState.ServiceDamaged) {
                    $handledRepairConditions = @()
                    continue
                }

                # Re-checked at selection time, not trusted from the menu
                # render above - if a DELTA instance appeared in between,
                # Start must refuse rather than let the restart helper's
                # own stop stage silently turn "Start" into a restart.
                # Deliberately still the process-ownership check rather than
                # the service's own status: what must not be duplicated is a
                # running DELTA, and the service reporting Running while no
                # DELTA process exists is the Broken state, which Start
                # should be allowed to recover from.
                if (@(Get-RunningDeltaProcesses -DeltaRuntimeRoot $existingInstallPath).Count -gt 0) {
                    Write-Host 'DELTA is already running - not starting a second instance.' -ForegroundColor Yellow
                    Write-Host ''
                }
                else {
                    $Script:DeltaInstallPath = $existingInstallPath
                    $Script:DeltaEnvPath = $existingEnvPath
                    Restart-DeltaRuntimeForReverseProxy
                }
            }
            'ConfigureEmail' { Invoke-DeltaEmailConfiguration -InstallPath $existingInstallPath -EnvPath $existingEnvPath }
            'ResetPassword'  { Invoke-DeltaAdminPasswordReset }
            'AccessGuide'    { Show-DeltaAccessGuide -Port $portNumber }
            'Exit'           { return $false }
            default {
                Write-Host "'$choice' is not a valid option." -ForegroundColor Yellow
                Write-Host ''
            }
        }
    }
}

function Show-DeltaAccessGuide {
    <#
      The informational screen behind Show-MainMenu's "DELTA access
      guide" option. Configuration guidance only, never a reachability
      claim - which is why the menu offers it in both its Running and
      Stopped layouts, and why nothing here probes the runtime.

      $Port is Show-MainMenu's own already-resolved effective port
      (PORT from .env when valid, $Script:DefaultDeltaBackendPort when
      absent), passed through rather than re-read so this screen can
      never disagree with the "Port:" line the operator just saw.
      $null when .env's PORT is invalid - Show-MainMenu has already
      shown its yellow invalid-PORT warning by then, so this screen
      declines to print URLs it can't know rather than guessing.

      Deliberately local-only: a fresh installation's .env carries
      PUBLIC_URL as a localhost default pointing straight back at this
      same port, so its presence proves nothing about public
      reachability - public access is described only as requiring a
      configured reverse proxy, without ever printing PUBLIC_URL as an
      endpoint. The URLs below are built from $Port rather than read
      from PUBLIC_URL for that reason, which is also what keeps this
      screen correct once a reverse proxy has taken PUBLIC_URL over.
    #>
    param($Port)

    Show-Section -Title 'DELTA Access Guide'

    if ($null -ne $Port) {
        Write-Host 'Local application:'
        Write-Detail "http://localhost:$Port"
        Write-Host ''
        Write-Host 'Administrator login:'
        Write-Detail "http://localhost:$Port/en/admin/login"
        Write-Host ''
        Write-Host 'User login:'
        Write-Detail "http://localhost:$Port/en/user/login"
    }
    else {
        Write-Host 'PORT in .env is invalid, so local URLs cannot be shown.' -ForegroundColor Yellow
        Write-Host 'Set PORT to a value between 1 and 65535, then reopen this guide.' -ForegroundColor Yellow
    }

    Write-Host ''
    Write-Host 'Initial setup:'
    Write-Detail 'Sign in through the Administrator login first.'
    Write-Detail 'Administrators can create and manage DELTA users'
    Write-Detail 'from the admin interface.'
    Write-Host ''
    Write-Host 'Public access:'
    Write-Detail 'Public access requires a configured reverse proxy'
    Write-Detail 'such as NGINX or IIS.'
    Write-Host ''
    Write-Host 'Press Enter to return to the menu...' -NoNewline
    Read-Host | Out-Null
    Write-Host ''
}

function Read-DeltaEmailTransportChoice {
    <#
      The first screen of Show-MainMenu's "Configure email / SMTP"
      option: shows the transport currently configured in .env and asks
      which one the administrator wants - the same '=' banner/title and
      invalid-choice-redisplays-the-whole-screen shape
      Read-DeltaAdminPasswordResetMethodChoice already uses. Returns
      'file', 'smtp', or 'Cancel'; Cancel is a first-class option here
      because this screen is the flow's only gate - choosing it must
      leave .env completely untouched.
    #>
    param([AllowNull()][string]$CurrentTransport)

    while ($true) {
        Write-Host ''
        Write-Host ('=' * $Script:BannerWidth)
        Write-Host 'DELTA Email Configuration'
        Write-Host ('=' * $Script:BannerWidth)
        Write-Host ''
        $currentDisplay = if ([string]::IsNullOrWhiteSpace($CurrentTransport)) { '(not set)' } else { $CurrentTransport }
        Write-Host "Current transport: $currentDisplay"
        Write-Host ''
        Write-Host 'Choose email transport:'
        Write-Host ''
        Write-Host '1. File'
        Write-Host '2. SMTP'
        Write-Host '3. Cancel'
        Write-Host ''
        $choice = Read-Host -Prompt 'Selection'
        Write-Host ''

        switch ($choice.Trim()) {
            '1' { return 'file' }
            '2' { return 'smtp' }
            '3' { return 'Cancel' }
            default {
                Write-Host "'$choice' is not a valid option." -ForegroundColor Yellow
            }
        }
    }
}

function Read-DeltaEmailSettingValue {
    <#
      One prompt of the SMTP configuration flow: asks for a single
      non-secret email setting, showing the value currently in .env as
      the bracketed default - bare Enter keeps it, the same
      bare-Enter-picks-the-shown-default convention Read-DeltaAppRoot
      already follows. When there is no current value at all there is
      nothing for Enter to keep, so a real answer is required.

      Rejects a value containing BOTH quote characters - the one shape
      Update-ManagedEnvironmentLines' KEY="value"/KEY='value' framings
      genuinely cannot represent (see that function's own header) -
      and re-prompts on a failed $Validator, a scriptblock returning a
      human-readable error string for a bad answer and $null for a good
      one, so each caller states only its own rule (valid TCP port,
      true/false) without this function hardcoding any per-variable
      policy.
    #>
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [AllowNull()][AllowEmptyString()][string]$CurrentValue,
        [scriptblock]$Validator
    )

    while ($true) {
        $hasCurrent = -not [string]::IsNullOrEmpty($CurrentValue)
        $promptText = if ($hasCurrent) { "$Prompt [$CurrentValue]" } else { $Prompt }
        $answer = (Read-Host -Prompt $promptText).Trim()

        if (-not $answer) {
            if ($hasCurrent) {
                return $CurrentValue
            }
            Write-Host 'A value is required.' -ForegroundColor Yellow
            continue
        }
        if ($answer.Contains('"') -and $answer.Contains("'")) {
            Write-Host 'A value cannot contain both single and double quotes.' -ForegroundColor Yellow
            continue
        }
        if ($Validator) {
            $validationError = & $Validator $answer
            if ($validationError) {
                Write-Host $validationError -ForegroundColor Yellow
                continue
            }
        }
        return $answer
    }
}

function Read-DeltaSmtpPassword {
    <#
      The SMTP_PASS prompt of the SMTP configuration flow. Masked input
      (Read-Host -AsSecureString) with the same enter-twice-and-match
      rule every other operator-chosen credential here follows
      (Read-DeltaAdminNewPassword and the two password prompts that
      function's own header already cites) - but, unlike those, bare
      Enter on the first prompt is the documented "keep what's already
      configured" choice, returning $null: the current password is a
      live credential this screen must never display, so "keep it" has
      to be expressible without retyping it. The caller treats $null as
      "leave the existing .env line completely untouched" - the value
      is never even read back, let alone echoed or rewritten.

      Returns a SecureString for a replacement password, converted to
      plain text only at the single point it's written to .env -
      matching how every other credential in this project is handled.
    #>
    param([Parameter(Mandatory)][bool]$HasCurrent)

    $keepHint = if ($HasCurrent) { 'Enter = keep current' } else { 'Enter = leave unset' }
    while ($true) {
        $first = Read-Host -Prompt "SMTP Password [$keepHint]" -AsSecureString
        $plainFirst = ConvertTo-PlainText -SecureString $first
        if ($plainFirst.Length -eq 0) {
            return $null
        }
        if ($plainFirst.Contains('"') -and $plainFirst.Contains("'")) {
            Write-Host 'The password cannot contain both single and double quotes.' -ForegroundColor Yellow
            continue
        }

        $second = Read-Host -Prompt 'Confirm SMTP password' -AsSecureString
        $plainSecond = ConvertTo-PlainText -SecureString $second
        if ($plainFirst -cne $plainSecond) {
            Write-Host 'Passwords did not match. Try again.' -ForegroundColor Yellow
            continue
        }
        return $first
    }
}

function Invoke-DeltaEmailConfiguration {
    <#
      Show-MainMenu's "Configure email / SMTP" action - a recovery-style
      menu option like the password reset and access guide around it:
      never returns a value, always falls back into the menu loop.
      Configures DELTA's existing email variables (EMAIL_TRANSPORT,
      EMAIL_FROM, SMTP_*) in the installed .env and nothing else - no
      test email is ever sent, and no SMTP semantics are imposed: port,
      SMTP_SECURE, and host/user values are the administrator's own to
      set according to their SMTP service, validated only against the
      obvious existing contracts (Test-ValidTcpPort; SMTP_SECURE is the
      literal "true"/"false" .env.example documents).

      Collect-then-apply, deliberately in that order: every value is
      gathered and validated first, then written in ONE
      backup+read+update+write pass through the exact managed-values
      mechanism every other .env writer here uses
      (Backup-DeltaEnvironmentFile -> Get-Content ->
      Update-ManagedEnvironmentLines -> Set-Content, the same sequence
      as Sync-DeltaPublicUrlEnvironment) - so cancelling the transport
      screen, declining the apply confirmation, or failing validation
      can never leave a half-updated email configuration behind.
      Choosing the file transport writes EMAIL_TRANSPORT alone -
      EMAIL_FROM and every SMTP_* line stay byte-for-byte untouched, so
      switching back to smtp later still finds the previous settings as
      its defaults. A kept SMTP password is simply never added to the
      managed-values table at all: its existing line is passed through
      unmodified rather than read back and rewritten.

      The restart offer afterward reuses the exact runtime path the
      menu's own Restart action uses (Restart-DeltaRuntimeForReverseProxy,
      via the same $Script:DeltaInstallPath/$Script:DeltaEnvPath
      handoff), re-checking the running state at apply time rather than
      trusting the menu render - and only when DELTA is actually
      running: a stopped DELTA is never started merely because email
      configuration changed; Node reads .env at startup, so the saved
      values take effect on the next start regardless.
    #>
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][string]$EnvPath
    )

    if (-not (Test-Path -LiteralPath $EnvPath)) {
        Write-Host "No .env file was found at: $EnvPath" -ForegroundColor Yellow
        Write-Host 'Email cannot be configured until the DELTA configuration file exists.' -ForegroundColor Yellow
        Write-Host ''
        return
    }

    $currentTransport = Get-EnvFileValue -Path $EnvPath -Key 'EMAIL_TRANSPORT'
    $transport = Read-DeltaEmailTransportChoice -CurrentTransport $currentTransport
    if ($transport -eq 'Cancel') {
        Write-Host 'Email configuration cancelled - .env was not modified.'
        Write-Host ''
        return
    }

    $managedValues = [ordered]@{}
    if ($transport -eq 'file') {
        $managedValues['EMAIL_TRANSPORT'] = 'file'
    }
    else {
        $currentFrom        = Get-EnvFileValue -Path $EnvPath -Key 'EMAIL_FROM'
        $currentHost        = Get-EnvFileValue -Path $EnvPath -Key 'SMTP_HOST'
        $currentPort        = Get-EnvFileValue -Path $EnvPath -Key 'SMTP_PORT'
        $currentUser        = Get-EnvFileValue -Path $EnvPath -Key 'SMTP_USER'
        $currentSecure      = Get-EnvFileValue -Path $EnvPath -Key 'SMTP_SECURE'
        $hasCurrentPassword = -not [string]::IsNullOrEmpty((Get-EnvFileValue -Path $EnvPath -Key 'SMTP_PASS'))

        Write-Host 'Enter the SMTP configuration. Press Enter to keep the value shown in brackets.'
        Write-Host ''

        $emailFrom = Read-DeltaEmailSettingValue -Prompt 'Email From' -CurrentValue $currentFrom
        $smtpHost  = Read-DeltaEmailSettingValue -Prompt 'SMTP Host' -CurrentValue $currentHost
        $smtpPort  = Read-DeltaEmailSettingValue -Prompt 'SMTP Port' -CurrentValue $currentPort -Validator {
            param($value)
            if (Test-ValidTcpPort -Value $value) { $null } else { 'SMTP Port must be a valid TCP port number (1-65535).' }
        }
        $smtpUser = Read-DeltaEmailSettingValue -Prompt 'SMTP Username' -CurrentValue $currentUser
        $newSmtpPassword = Read-DeltaSmtpPassword -HasCurrent $hasCurrentPassword
        $smtpSecure = (Read-DeltaEmailSettingValue -Prompt 'SMTP Secure (true/false)' -CurrentValue $currentSecure -Validator {
            param($value)
            if ($value -in @('true', 'false')) { $null } else { 'SMTP Secure must be "true" or "false".' }
        }).ToLowerInvariant()

        $passwordDisplay = if ($newSmtpPassword) { '(will be updated)' } elseif ($hasCurrentPassword) { '(unchanged)' } else { '(not set)' }
        $confirmed = Read-DeltaYesNoConfirmation -Body {
            Write-Host 'Email transport : smtp'
            Write-Host "Email From      : $emailFrom"
            Write-Host "SMTP Host       : $smtpHost"
            Write-Host "SMTP Port       : $smtpPort"
            Write-Host "SMTP Username   : $smtpUser"
            Write-Host "SMTP Password   : $passwordDisplay"
            Write-Host "SMTP Secure     : $smtpSecure"
            Write-Host ''
            Write-Host 'Apply this email configuration?'
        }
        if (-not $confirmed) {
            Write-Host 'Email configuration cancelled - .env was not modified.'
            Write-Host ''
            return
        }

        $managedValues['EMAIL_FROM']      = $emailFrom
        $managedValues['EMAIL_TRANSPORT'] = 'smtp'
        $managedValues['SMTP_HOST']       = $smtpHost
        $managedValues['SMTP_PORT']       = $smtpPort
        $managedValues['SMTP_USER']       = $smtpUser
        if ($newSmtpPassword) {
            $managedValues['SMTP_PASS'] = ConvertTo-PlainText -SecureString $newSmtpPassword
        }
        $managedValues['SMTP_SECURE'] = $smtpSecure
    }

    Backup-DeltaEnvironmentFile -Path $EnvPath
    $sourceLines = Get-Content -LiteralPath $EnvPath
    $updatedLines = Update-ManagedEnvironmentLines -SourceLines $sourceLines -ManagedValues $managedValues
    Set-Content -LiteralPath $EnvPath -Value $updatedLines -Encoding utf8

    Write-Host ''
    Show-Success "Email configuration updated successfully (EMAIL_TRANSPORT=`"$transport`")."
    Write-Host ''

    if (@(Get-RunningDeltaProcesses -DeltaRuntimeRoot $InstallPath).Count -gt 0) {
        $restartNow = Read-DeltaYesNoConfirmation -Body {
            Write-Host 'DELTA only reads .env at startup.'
            Write-Host ''
            Write-Host 'Restart DELTA now to apply the changes?'
        }
        Write-Host ''
        if ($restartNow) {
            $Script:DeltaInstallPath = $InstallPath
            $Script:DeltaEnvPath = $EnvPath
            Restart-DeltaRuntimeForReverseProxy
        }
        else {
            Write-Host 'The saved email configuration will take effect the next time DELTA is restarted.'
            Write-Host ''
        }
    }
    else {
        Write-Host 'DELTA is not running - the saved email configuration will take effect the next time DELTA is started.'
        Write-Host ''
    }
}

function Show-DeltaAdminPasswordResetConfirmation {
    <#
      The confirmation screen for Show-MainMenu's "Reset administrator
      password" option - its own explicit yes/no gate rather than the
      shared Read-DeltaYesNoConfirmation helper (lib\
      DeltaInstaller.Common.ps1), because that helper's fixed '-' rule /
      "[y/N]" frame doesn't match this feature's required screen layout
      (a '=' banner and explicit "[Y] Yes" / "[N] No" labels, the same
      shape Show-MainMenu itself already uses for its own menus - this
      re-displays the whole screen on an invalid choice rather than only
      re-prompting, for the same reason). Unlike Get-
      DeltaManagedInstanceRestartPolicy's bare-Enter-means-recommended
      convention, there is no default here: resetting a live credential
      is significant enough that the operator must type Y explicitly.

      Returns $true only for an explicit Y; $false for N or anything
      that isn't a recognized option loops back to redisplay this same
      screen (matching Show-MainMenu's own invalid-choice handling)
      until one of the two is chosen.

      Deliberately silent on HOW the new password will be chosen -
      Read-DeltaAdminPasswordResetMethodChoice (below) asks that
      separately, only once the operator has confirmed they want to
      reset the password at all.
    #>
    while ($true) {
        Write-Host ''
        Write-Host ('=' * $Script:BannerWidth)
        Write-Host 'Reset Administrator Password'
        Write-Host ('=' * $Script:BannerWidth)
        Write-Host ''
        Write-Host 'This will reset the password for:'
        Write-Host ''
        Write-Host 'Email:'
        Write-Host $Script:DeltaAdminAccountEmail
        Write-Host ''
        Write-Host 'Continue?'
        Write-Host ''
        Write-Host '[Y] Yes'
        Write-Host '[N] No'
        Write-Host ''
        Write-Host 'Choose an option:'
        Write-Host ''
        $choice = Read-Host -Prompt 'Selection'
        Write-Host ''

        switch ($choice.Trim().ToUpperInvariant()) {
            'Y' { return $true }
            'N' { return $false }
            default {
                Write-Host "'$choice' is not a valid option." -ForegroundColor Yellow
            }
        }
    }
}

function Read-DeltaAdminPasswordResetMethodChoice {
    <#
      The second screen of the "Reset administrator password" flow,
      shown only after Show-DeltaAdminPasswordResetConfirmation's Y/N
      gate - lets the operator choose HOW the new password is set,
      rather than Invoke-DeltaAdminPasswordReset assuming a generated
      password is always what's wanted. Production operators generally
      want to choose their own administrator password; ad hoc/test
      installs may prefer a generated one - this is that choice, made
      explicit instead of assumed.

      Returns 'Manual', 'Generate', or 'Cancel'. Same '=' banner/title
      as the confirmation screen before it (this project's established
      shape for a full-screen prompt - see that function's own header),
      and the same invalid-choice-redisplays-the-whole-screen handling
      Show-MainMenu and Show-DeltaAdminPasswordResetConfirmation both
      already use.
    #>
    while ($true) {
        Write-Host ''
        Write-Host ('=' * $Script:BannerWidth)
        Write-Host 'Reset Administrator Password'
        Write-Host ('=' * $Script:BannerWidth)
        Write-Host ''
        Write-Host 'Choose how you would like to set the new administrator password.'
        Write-Host ''
        Write-Host '1. Enter a password'
        Write-Host '2. Generate a secure password'
        Write-Host '3. Cancel'
        Write-Host ''
        $choice = Read-Host -Prompt 'Selection'
        Write-Host ''

        switch ($choice.Trim()) {
            '1' { return 'Manual' }
            '2' { return 'Generate' }
            '3' { return 'Cancel' }
            default {
                Write-Host "'$choice' is not a valid option." -ForegroundColor Yellow
            }
        }
    }
}

function Read-DeltaAdminNewPassword {
    <#
      Prompts twice for the new DELTA administrator password and
      requires a match - masked input (Read-Host -AsSecureString) and
      the identical non-empty/match validation rules this project
      already uses for every other operator-chosen credential (Read-
      PostgresSuperuserPassword, lib\DeltaInstaller.Common.ps1;
      init_db.ps1's own Read-DeltaAdministratorPassword). Kept as its
      own small copy rather than sharing either of those, for the same
      reason init_db.ps1's own header already gives for not sharing
      Read-PostgresSuperuserPassword: this is a different, unrelated
      credential with its own prompt text, and duplicating this already-
      simple loop once more is lower-risk than reworking already-tested
      password logic just to parameterize it.

      Returns a SecureString, matching how a password is handled
      everywhere else in this project - converted to plain text only at
      the point Invoke-DeltaAdminPasswordReset actually needs it.
    #>
    while ($true) {
        $first  = Read-Host -Prompt 'Enter the new password' -AsSecureString
        $second = Read-Host -Prompt 'Confirm the new password' -AsSecureString

        $plainFirst  = ConvertTo-PlainText -SecureString $first
        $plainSecond = ConvertTo-PlainText -SecureString $second

        if ($plainFirst.Length -eq 0) {
            Write-Host 'Password cannot be empty. Try again.' -ForegroundColor Yellow
            continue
        }
        if ($plainFirst -cne $plainSecond) {
            Write-Host 'Passwords did not match. Try again.' -ForegroundColor Yellow
            continue
        }
        return $first
    }
}

function Invoke-DeltaAdminPasswordReset {
    <#
      Recovery path for a forgotten DELTA administrator password,
      offered from Show-MainMenu's existing-installation menu (option
      3) - deliberately independent of the Update/Reinstall lifecycle
      entirely: it never touches application files, .env, or any
      installer-managed configuration, only the one password column on
      the DELTA database's own seeded administrator row. Declining the
      confirmation screen (Show-DeltaAdminPasswordResetConfirmation) or
      choosing Cancel on the follow-up method screen (Read-
      DeltaAdminPasswordResetMethodChoice) both simply return here with
      nothing changed, back to the caller's own menu loop - the account
      lookup below runs read-only, before either the password itself or
      the database row it belongs to are ever touched.

      Deliberately reuses this project's already-established connection
      primitives rather than re-implementing any of them - Get-
      DeltaInstallPath (installation discovery, the same one Show-
      MainMenu itself already called to get here), Get-EnvFileValue +
      ConvertFrom-DatabaseUrl (reading and parsing the existing .env's
      DATABASE_URL, lib\DeltaInstaller.Common.ps1 - the same pair
      Resolve-ExistingPostgresCredentials/Get-DeltaUpgradeDatabaseUrlComponents
      already use for Upgrade-lifecycle credential reuse), Get-
      PostgresBinDirectory (psql.exe discovery), and Test-
      PostgresCredentials + Get-PostgresConnectionFailureReason (live
      connectivity validation with the same accurate, classified error
      reporting Resolve-ExistingPostgresCredentials's own retry loop
      relies on) - so this feature adds no second way to resolve or
      validate a PostgreSQL connection.

      The actual account lookup/update below intentionally mirrors
      init_db.ps1's own Set-DeltaAdministratorPassword as closely as a
      separate top-level script can (that function cannot be called
      directly - init_db.ps1 is a standalone entry point with its own
      top-level try/catch/exit, not a dot-sourceable library): same
      table (public.super_admin_users), same pgcrypto
      hashing call (crypt(:'password', gen_salt('bf', 10)) - the exact
      algorithm the schema itself seeds accounts with, so this changes
      only what the stored hash is, never how the application verifies
      it), and the same quoted-psql-variable + \getenv mechanism for
      passing the new password to psql -f without either SQL-escaping
      it by hand or exposing it to Windows argv-escaping (see that
      function's own header for why both those alternatives were ruled
      out - both apply exactly as much here).

      Since DELTA 0.3.4 the write is a create-or-update (INSERT ... ON
      CONFLICT (email) DO UPDATE, Get-DeltaAdminAccountUpsertSql - the same
      statement init_db.ps1 uses): the 0.3.4 schema seeds no administrator,
      and its remediation leaves an account still on a published release
      seed with an empty password (no password login).
      Resetting the password re-enables such an account; when the account
      does not exist at all, creating it is offered with its own explicit
      yes/no (default No) on top of the confirmation screen above. Nothing
      is ever created or reset without that consent.

      Looks the account up first (a plain SELECT) before asking how the
      new password should be set, generating one, or touching anything,
      so "the admin account does not exist" is reported precisely,
      distinct from a hashing/update failure -
      unlike Set-DeltaAdministratorPassword, which is only ever invoked
      immediately after this same schema was just restored (so a
      missing seeded row would mean the restore itself failed), this
      runs against a live, already-deployed database an operator could
      have modified, so that assumption no longer holds and the two
      failure modes are kept distinguishable.
    #>
    if (-not (Show-DeltaAdminPasswordResetConfirmation)) {
        return
    }

    $adminEmail = $Script:DeltaAdminAccountEmail

    Write-Step 'Locating DELTA installation...'
    $installPath = Get-DeltaInstallPath
    if (-not $installPath) {
        Stop-Setup 'No existing DELTA installation was detected.'
    }
    Write-Detail 'DELTA installation found.'

    Write-Step 'Loading DELTA configuration...'
    $envPath = Join-Path -Path $installPath -ChildPath '.env'
    if (-not (Test-Path -LiteralPath $envPath -PathType Leaf)) {
        Stop-Setup "DELTA configuration file not found: $envPath"
    }
    $databaseUrl = Get-EnvFileValue -Path $envPath -Key 'DATABASE_URL'
    if ([string]::IsNullOrWhiteSpace($databaseUrl)) {
        Stop-Setup "DATABASE_URL is not set in $envPath. Cannot determine how to connect to the DELTA database."
    }
    $connection = ConvertFrom-DatabaseUrl -DatabaseUrl $databaseUrl
    if (-not $connection) {
        Stop-Setup "DATABASE_URL in $envPath could not be parsed. Verify it is a well-formed postgresql:// connection string."
    }

    Write-Step 'Connecting to PostgreSQL...'
    $bin = Get-PostgresBinDirectory
    $psqlExe = Join-Path -Path $bin -ChildPath 'psql.exe'
    if (-not (Test-Path -LiteralPath $psqlExe)) {
        Stop-Setup "Required PostgreSQL executable not found: $psqlExe"
    }
    $connectivityCheck = Test-PostgresCredentials -PostgresHost $connection.PostgresHost -Port $connection.Port `
        -Username $connection.Username -Password $connection.Password
    if (-not $connectivityCheck.Success) {
        $failureReason = Get-PostgresConnectionFailureReason -ErrorMessage $connectivityCheck.ErrorMessage
        Stop-Setup "Unable to connect to PostgreSQL: $failureReason"
    }

    Write-Step 'Locating administrator account...'
    $escapedEmail = $adminEmail.Replace("'", "''")
    $lookupSqlPath = Join-Path -Path $env:TEMP -ChildPath "delta-admin-lookup-$([guid]::NewGuid().ToString('N')).sql"
    Set-Content -LiteralPath $lookupSqlPath -Encoding utf8 -Value "SELECT email FROM public.super_admin_users WHERE email = '$escapedEmail';"

    $plainConnectionPassword = ConvertTo-PlainText -SecureString $connection.Password
    $previousPgPassword = $env:PGPASSWORD
    $previousEap = $ErrorActionPreference
    $lookupOutput = $null
    $lookupExitCode = $null
    try {
        # Same reasoning as every other psql invocation in this project
        # (Test-PostgresCredentials, init_db.ps1's Set-
        # DeltaAdministratorPassword): psql's routine stderr output would
        # otherwise become a terminating error under this script's global
        # $ErrorActionPreference = 'Stop'.
        $ErrorActionPreference = 'Continue'
        $env:PGPASSWORD = $plainConnectionPassword
        $lookupOutput = & $psqlExe -h $connection.PostgresHost -p $connection.Port -U $connection.Username -d $connection.DatabaseName `
            --set ON_ERROR_STOP=on --tuples-only --no-align --quiet -f $lookupSqlPath 2>&1
        $lookupExitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousEap
        if ($null -eq $previousPgPassword) {
            Remove-Item -Path Env:\PGPASSWORD -ErrorAction SilentlyContinue
        }
        else {
            $env:PGPASSWORD = $previousPgPassword
        }
        Remove-Item -LiteralPath $lookupSqlPath -Force -ErrorAction SilentlyContinue
    }

    if ($lookupExitCode -ne 0) {
        $failureReason = Get-PostgresConnectionFailureReason -ErrorMessage (($lookupOutput | Out-String).Trim())
        Stop-Setup "Failed to query the DELTA database: $failureReason"
    }
    $matchedRows = @($lookupOutput | Where-Object { $_.Trim() })
    $createAccount = $false
    if ($matchedRows.Count -eq 0) {
        # DELTA 0.3.4 onward seeds no super admin, so a database created by
        # it - or by anything other than this installer - may have none.
        # Creating one is offered, never assumed: the operator must say yes.
        $createAccount = Read-DeltaYesNoConfirmation -Body {
            Write-Host "The administrator account '$adminEmail' does not exist in this database."
            Write-Host ''
            Write-Host 'Create it now, with a new password?'
        }
        Write-Host ''
        if (-not $createAccount) {
            Write-Host 'No administrator account was created. Nothing was changed.'
            return
        }
    }
    if ($matchedRows.Count -gt 1) {
        Stop-Setup "Expected exactly one administrator account for email '$adminEmail', but $($matchedRows.Count) rows matched. Refusing to continue with an ambiguous match."
    }

    $resetMethod = Read-DeltaAdminPasswordResetMethodChoice
    if ($resetMethod -eq 'Cancel') {
        return
    }

    if ($resetMethod -eq 'Manual') {
        $newPassword = Read-DeltaAdminNewPassword
        $newPlainPassword = ConvertTo-PlainText -SecureString $newPassword
    }
    else {
        Write-Step 'Generating secure password...'
        # 15 random bytes Base64-encodes to exactly 20 characters with no
        # padding (120 bits is evenly divisible by the 6 bits/character
        # Base64 uses) - squarely inside this feature's required ~16-20
        # character range. Reuses New-DeltaRandomPassword unchanged (lib\
        # DeltaInstaller.Common.ps1) rather than a second random-password
        # generator; that function's own CSPRNG (RNGCryptoServiceProvider)
        # is exactly what a credential like this needs.
        $newPlainPassword = New-DeltaRandomPassword -ByteLength 15
    }

    Write-Step $(if ($createAccount) { 'Creating administrator account...' } else { 'Updating administrator password...' })
    $updateSqlPath = Join-Path -Path $env:TEMP -ChildPath "delta-admin-reset-$([guid]::NewGuid().ToString('N')).sql"
    Set-Content -LiteralPath $updateSqlPath -Encoding utf8 -Value (Get-DeltaAdminAccountUpsertSql -Email $adminEmail)

    $previousAdminPwEnv = $env:DELTA_ADMIN_NEW_PASSWORD
    $updateOutput = $null
    $updateExitCode = $null
    try {
        $ErrorActionPreference = 'Continue'
        $env:PGPASSWORD = $plainConnectionPassword
        $env:DELTA_ADMIN_NEW_PASSWORD = $newPlainPassword
        $updateOutput = & $psqlExe -h $connection.PostgresHost -p $connection.Port -U $connection.Username -d $connection.DatabaseName `
            --set ON_ERROR_STOP=on --tuples-only --no-align --quiet -f $updateSqlPath 2>&1
        $updateExitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousEap
        if ($null -eq $previousPgPassword) {
            Remove-Item -Path Env:\PGPASSWORD -ErrorAction SilentlyContinue
        }
        else {
            $env:PGPASSWORD = $previousPgPassword
        }
        if ($null -eq $previousAdminPwEnv) {
            Remove-Item -Path Env:\DELTA_ADMIN_NEW_PASSWORD -ErrorAction SilentlyContinue
        }
        else {
            $env:DELTA_ADMIN_NEW_PASSWORD = $previousAdminPwEnv
        }
        $plainConnectionPassword = $null
        Remove-Item -LiteralPath $updateSqlPath -Force -ErrorAction SilentlyContinue
    }

    if ($updateExitCode -ne 0) {
        $failureReason = Get-PostgresConnectionFailureReason -ErrorMessage (($updateOutput | Out-String).Trim())
        Stop-Setup "Failed to update the administrator password: $failureReason"
    }
    $updatedRows = @($updateOutput | Where-Object { $_.Trim() })
    if ($updatedRows.Count -ne 1) {
        Stop-Setup "Password update did not affect exactly one row (matched $($updatedRows.Count)). Refusing to report success for an ambiguous update."
    }

    Write-Success $(if ($createAccount) { 'Administrator account has been created successfully.' } else { 'Administrator password has been reset successfully.' })
    Write-Host ''
    Write-Host 'Email:'
    Write-Host $adminEmail

    # Manual mode never echoes the password back - the operator just
    # typed it in themselves, twice, so printing it a third time would
    # only add it to scrollback/screen-capture risk for no benefit.
    # Generate mode is the one case the operator has no other record of
    # it, so it's shown once, here, with an explicit reminder to store
    # it - the same reasoning the previous, generate-only version of
    # this feature already applied, just no longer unconditional.
    if ($resetMethod -eq 'Generate') {
        Write-Host ''
        Write-Host 'Password:'
        Write-Host $newPlainPassword
        Write-Host ''
        Write-Host 'Please store this password securely.'
    }

    Write-Host ''
    Write-Host 'Press Enter to continue...' -NoNewline
    Read-Host | Out-Null

    $newPlainPassword = $null
}

function Invoke-DeltaOptionalReverseProxySetup {
    <#
      The final guided step of a Fresh Installation only - offered once
      DELTA has already been started and verified this run (called from
      inside Show-FreshInstallationSummary, right after it prints the
      "Browse to" URL, with nothing else printed after it returns).
      Never shown for Update or Recreate - see
      $Script:DeltaIsFreshInstallation's own declaration for why a real
      existing deployment may already have a reverse proxy configured,
      making this offer meaningless there - and never reached at all for
      a failed or aborted installation, since Show-InstallationSummary
      (and everything it dispatches to) is only ever called once every
      phase before it has already succeeded.

      Owns none of the actual reverse-proxy logic itself.
      setup-nginx.ps1/setup-iis.ps1 remain the single implementation of
      NGINX/IIS setup, invoked here exactly as an operator running either
      one manually would - via the call operator (&), the same
      established, empirically-verified pattern Invoke-DeltaDatabaseInit/
      Invoke-DeltaDatabaseUpgrade already use for init_db.ps1/
      upgrade_database.ps1: the child script's own top-level try/catch/
      exit is fully independent of this one, so its `exit 0`/`exit 1`
      never terminates this installer. Both scripts discover the DELTA
      installation they just helped create themselves (via the registry
      key Register-DeltaInstallation already wrote), so nothing needs to
      be passed to them.

      Deliberately does not branch on the child script's exit code -
      reverse proxy configuration is optional, so whether it succeeded,
      failed, or was cancelled, this always returns control back to its
      caller the same way, ending the installer's guided flow exactly as
      cleanly either way. A failure inside either script shows its own
      error naturally (both already print their own red failure banner
      before exiting 1) - never wrapped, duplicated, or re-interpreted
      here. Option 4 (Exit) needs no explicit `exit` call of its own -
      returning here simply lets setup.ps1's own orchestration block
      reach its normal `exit 0` moments later.

      Option 3 (Open DELTA Management Menu) transitions into the exact
      same Show-MainMenu the operator would reach by re-running setup.ps1
      against the now-registered installation - a direct internal call,
      never a second menu implementation and never a nested setup.ps1
      process. This works because Register-DeltaInstallation has already
      run by the time any completion screen prints (see its own header:
      "this function ran" and "the installation succeeded" are the same
      fact), so Show-MainMenu's own canonical discovery
      (Get-DeltaInstallPath, Get-RunningDeltaProcesses, PORT from .env)
      observes the fresh installation exactly as a subsequent invocation
      would - nothing is passed in from this run's fresh-install
      variables. Its return value needs one context-specific
      interpretation here: $true means the operator chose Update or
      Reinstall DELTA, which in a normal run tells the orchestration
      block to proceed with the install phases - phases this run has
      already completed moments ago. Re-running them from inside the
      completion screen is exactly the kind of re-entrant orchestration
      this installer avoids, so that choice gets an honest pointer to
      re-run setup.ps1 instead, and every other menu action (Stop/
      Start/Restart, email, password reset, access guide - all of which
      loop inside Show-MainMenu itself) plus Exit ($false) behaves
      identically to a normal run. This menu stays responsible for the
      one-time optional reverse-proxy offer only; ongoing application
      management remains entirely Show-MainMenu's.
    #>
    Show-Section -Title 'Optional Reverse Proxy Setup'

    Write-Host 'DELTA is running successfully.'
    Write-Host ''
    Write-Host 'Choose an option:'
    Write-Host ''
    Write-Host '1. Configure NGINX'
    Write-Host '2. Configure IIS'
    Write-Host '3. Open DELTA Management Menu'
    Write-Host '4. Exit'
    Write-Host ''

    while ($true) {
        $choice = Read-Host -Prompt 'Selection'
        Write-Host ''

        switch ($choice.Trim()) {
            '1' {
                & (Join-Path -Path $Script:ProjectRoot -ChildPath 'setup-nginx.ps1')
                return
            }
            '2' {
                & (Join-Path -Path $Script:ProjectRoot -ChildPath 'setup-iis.ps1')
                return
            }
            '3' {
                $managedPath = Get-DeltaInstallPath
                if ($managedPath -and (Show-DeltaManagementMenu -InstallPath $managedPath)) {
                    # Update/Reinstall chosen - see this function's header
                    # for why the just-completed install phases are not
                    # re-run from inside the completion screen.
                    Write-Host 'Update and Reinstall re-run the full installer flow, which this run has just completed.'
                    Write-Host 'Re-run setup.ps1 to update or reinstall this installation.'
                }
                return
            }
            '4' {
                return
            }
        }

        Write-Host "'$choice' is not a valid option." -ForegroundColor Yellow
        Write-Host ''
    }
}

function Show-InstallationSummary {
    <#
      The completion-screen dispatcher - the only completion function the
      orchestration block below calls directly. Fresh Installation,
      Update, and Recreate DELTA Application are deliberately unrelated
      operator experiences (see each target function's own header), so
      this holds no display logic of its own beyond choosing among them.

      Dispatches purely on the same authoritative deployment-state
      variables Resolve-ExistingDeltaDeployment already established
      earlier in this run ($Script:DeltaIsFreshInstallation /
      $Script:DeltaDeploymentLifecycle) - never by re-inferring the
      workflow from filesystem state at this late stage, which could
      disagree with the choice the operator actually made or the action
      this run actually took.

      The three branches are exhaustive and mutually exclusive:
      $Script:DeltaDeploymentLifecycle only ever holds 'Upgrade',
      'Recreate', or 'Fresh', and $Script:DeltaIsFreshInstallation is
      true for exactly the cases that mean a genuinely fresh deployment
      (see that flag's own declaration) - so "not fresh, not Recreate"
      and "an explicit, real Update" are the same thing.
    #>
    param(
        [Parameter(Mandatory)][string]$DeltaHome,
        [Parameter(Mandatory)][string]$EnvPath,
        [Parameter(Mandatory)][string]$StartBatPath,
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][bool]$Activated
    )

    Show-DeltaDeploymentFacts

    # Installer v1.0.16: a replaced SESSION_SECRET signs everyone out once.
    if ((Get-Variable -Name DeltaSessionSecretAction -Scope Script -ValueOnly -ErrorAction SilentlyContinue) -eq 'Replaced') {
        Write-Host ''
        Write-Host "Sign-in notice: SESSION_SECRET was $($Script:DeltaSessionSecretReason) and was replaced with a new random secret." -ForegroundColor Yellow
        Write-Host "$(if ($Activated) { 'DELTA is running with it now:' } else { 'Once DELTA is started with it:' }) everyone must sign in again. No data was changed by this." -ForegroundColor Yellow
    }

    if ($Script:DeltaIsFreshInstallation) {
        Show-FreshInstallationSummary -DeltaHome $DeltaHome -EnvPath $EnvPath -StartBatPath $StartBatPath -Port $Port -Activated $Activated
    }
    elseif ($Script:DeltaDeploymentLifecycle -eq 'Recreate') {
        Show-RecreateCompletionSummary -DeltaHome $DeltaHome -EnvPath $EnvPath -StartBatPath $StartBatPath -Port $Port -Activated $Activated
    }
    else {
        Show-UpdateCompletionSummary -DeltaHome $DeltaHome -EnvPath $EnvPath -Port $Port -Activated $Activated
    }
}

function Show-DeltaDeploymentFacts {
    <#
      Installer v1.0.14: the verified facts of this run, the same on every
      completion screen - what was staged versus what is deployed and
      running, the schema before and after, and where the backups are.
      Printed from $Script:DeltaDeploymentState, i.e. only what this run
      actually observed and verified.
    #>
    $state = $Script:DeltaDeploymentState
    if (-not $state -or -not $state.ArtifactStaged) { return }

    $before = if ($state.DeployedVersionBefore) { $state.DeployedVersionBefore } else { '(none)' }
    $schemaBefore = if ($state.DatabaseVersionBefore) { $state.DatabaseVersionBefore } else { '(new database)' }
    $schemaAfter  = if ($state.DatabaseVersionAfter) { $state.DatabaseVersionAfter } else { '(not verified)' }

    Show-ComponentStatus -Name 'Deployment' -Fields ([ordered]@{
        'Runtime before'  = $before
        'Runtime now'     = if ($state.Activated) { "$($state.ArtifactVersion) (deployed, running, verified)" } else { "$($state.ArtifactVersion) (deployed, NOT active)" }
        'Schema'          = "$schemaBefore -> $schemaAfter$(if ($state.Activated) { ' (verified)' })"
        'Database action' = $state.DatabaseAction
        'Backups'         = if ($state.BackupDirectory) { $state.BackupDirectory } else { '(none needed)' }
    })
}

function Show-FreshInstallationSummary {
    <#
      The detailed completion screen for a genuine Fresh Installation
      only (Show-InstallationSummary's $Script:DeltaIsFreshInstallation
      branch) - every piece of state it prints (DeltaHome, EnvPath,
      StartBatPath, Port, Activated) is supplied by its caller, already
      established by the phases that ran before it; this performs no
      installation actions of its own.

      $Activated distinguishes two different successful outcomes that
      must never be reported identically - "the deployment completed"
      (files, dependencies, .env, database - all updated regardless of
      $Activated) is not the same fact as "the deployment is active" (the
      running process is actually serving the code/config just deployed,
      confirmed by Confirm-DeltaRuntimeStarted's real HTTP check):

        - $true - the normal path: DELTA was started and verified this
          run. $Port is that already-running instance's actual port, and
          the "First Run" section below reports DELTA as already up with
          a URL to browse to, immediately followed by
          Invoke-DeltaOptionalReverseProxySetup - the last thing this
          screen prints in that case. No manual-start instructions follow
          it: DELTA is demonstrably already running, so "start it later"
          guidance would be actively misleading as a final step here.
        - $false - Resolve-DeltaApplicationPort found the configured
          port occupied by DELTA's own previous instance and the
          operator chose not to restart it (Resolve-
          DeltaManagedInstanceRestartDecision). Confirm-DeltaRuntimeStarted
          never ran its HTTP check, so this must never claim it did, and
          the reverse-proxy offer never makes sense against an instance
          that was never confirmed serving the just-installed code - the
          "First Run" section below instead reports the deployment as
          completed but not yet active, and points at the manual restart
          genuinely needed to activate it, with no browse-to URL or
          reverse-proxy offer implying otherwise.
    #>
    param(
        [Parameter(Mandatory)][string]$DeltaHome,
        [Parameter(Mandatory)][string]$EnvPath,
        [Parameter(Mandatory)][string]$StartBatPath,
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][bool]$Activated
    )

    Show-Section -Title 'Installation Complete' -Subtitle 'Installation completed successfully.'

    Write-Host 'Installed Components'
    Write-Host ''
    Show-Success '[OK] DELTA Runtime'
    Show-Success '[OK] Node.js'
    Show-Success '[OK] PostgreSQL'
    Show-Success '[OK] PostGIS'

    Write-Host ''
    Write-Host 'Application'
    Write-Host ''
    Write-Host 'Location :'
    Write-Detail $DeltaHome
    Write-Host ''
    Write-Host 'Configuration :'
    Write-Detail $EnvPath

    Show-ComponentStatus -Name 'Deployment Status' -Fields ([ordered]@{
        'Deployment' = 'Completed'
        'Activation' = if ($Activated) { 'Active' } else { 'Pending (manual restart required)' }
    })

    Write-Host ''
    Write-Host 'Configuration Notes'
    Write-Host ''
    Write-Host 'A default .env file has already been created. It is suitable for'
    Write-Host 'initial installation and local testing.'
    Write-Host ''
    Write-Host 'Before production deployment, review and update:'
    Write-Detail '- PUBLIC_URL'
    Write-Detail '- Database settings'
    Write-Detail '- SMTP configuration'
    Write-Detail '- Authentication settings'

    Write-Host ''
    Write-Host 'First Run'
    Write-Host ''
    if ($Activated) {
        Show-Success 'DELTA has been started and verified successfully.'
        Write-Host ''
        Write-Host 'Browse to:'
        Write-Detail "http://localhost:$Port"
        Write-Host ''

        Invoke-DeltaOptionalReverseProxySetup
    }
    else {
        Write-Host "The existing DELTA instance was left running, per the operator's choice above." -ForegroundColor Yellow
        Write-Host ''
        Write-Host 'Startup validation was skipped - HTTP validation did not run this time.'
        Write-Host ''
        Write-Host 'The currently running instance may still be serving the previous deployment,'
        Write-Host 'not the one just installed. Restart DELTA manually to activate it:'
        Write-Detail $StartBatPath
    }

    Write-Host ''
    Write-Host ('=' * $Script:BannerWidth)
    Write-Host ''
}

function Show-UpdateCompletionSummary {
    <#
      The concise completion screen for an Update only
      (Show-InstallationSummary's "real Upgrade, not a Fresh
      Installation" branch - see that function's own header). An operator
      updating an existing, already-configured DELTA deployment has
      already seen the installer's full component/configuration detail
      on a prior run; repeating "Installed Components", "First Run",
      default-.env guidance, production-configuration reminders, the
      reverse-proxy offer, and manual-startup instructions here would
      just be noise describing things that either haven't changed or
      were never touched this run (.env is reused as-is - see
      Get-DeltaUpgradeDatabaseUrlComponents). This intentionally has no
      $StartBatPath parameter - an Update has nothing left to tell the
      operator to do manually.
    #>
    param(
        [Parameter(Mandatory)][string]$DeltaHome,
        [Parameter(Mandatory)][string]$EnvPath,
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][bool]$Activated
    )

    Show-Section -Title 'Update Complete'

    if ($Activated) {
        Write-Host 'DELTA has been updated successfully.'
    }
    else {
        Write-Host 'The DELTA files were updated, but the new version is NOT active yet (see Runtime below).' -ForegroundColor Yellow
    }
    Write-Host ''
    Write-Host 'Runtime:'
    if ($Activated) {
        Write-Detail 'Running'
    }
    else {
        Write-Detail 'Not restarted - existing instance left running, per the operator''s choice above.'
    }
    Write-Host ''
    Write-Host 'Backend:'
    Write-Detail "http://localhost:$Port"
    Write-Host ''
    Write-Host 'Application:'
    Write-Detail $DeltaHome
    Write-Host ''
    Write-Host 'Configuration:'
    Write-Detail $EnvPath
    Write-Host ''
    Write-Host 'Done.'

    Write-Host ''
    Write-Host ('=' * $Script:BannerWidth)
    Write-Host ''

    Show-DeltaDisabledAdminAccountNotice
}

function Show-DeltaDisabledAdminAccountNotice {
    <#
      After an Update that is already complete: if the database has
      super-admin accounts with password login disabled (DELTA 0.3.4's
      remediation blanks the password of accounts still on a published
      release seed), say so - otherwise the operator may find
      they cannot log in - and OFFER the existing "Reset administrator
      password" flow. Default is No; nothing is reset, recreated or
      re-enabled without an explicit yes, and the reset flow then asks for
      its own confirmation as usual.

      Runs after the summary, so a problem here can never turn a
      completed, verified update into a reported failure: any error from
      the reset flow is caught and reported as such.
    #>
    $accounts = @($Script:DeltaDisabledSuperAdminAccounts | Where-Object { $_ })
    if ($accounts.Count -eq 0) { return }

    Write-Host "$($accounts.Count) super-admin account(s) can no longer log in with a password:" -ForegroundColor Yellow
    foreach ($a in $accounts) { Write-Detail $a }
    Write-Host ''
    Write-Host 'This DELTA release disables password login for super-admin accounts whose'
    Write-Host 'password was never changed from a published default. The update did not'
    Write-Host 'reset or re-enable any account.'

    $reset = Read-DeltaYesNoConfirmation -Body {
        Write-Host "Set a new password for the DELTA administrator account ($($Script:DeltaAdminAccountEmail)) now?"
    }
    Write-Host ''
    if (-not $reset) {
        Write-Host "No account was changed. You can do this later: run setup.ps1 and choose 'Reset administrator password'."
        Write-Host ''
        return
    }
    try {
        Invoke-DeltaAdminPasswordReset
    }
    catch {
        Write-Host ''
        Write-Host "The update completed, but the administrator password was not reset: $($_.Exception.Message)" -ForegroundColor Yellow
        Write-Host "Run setup.ps1 and choose 'Reset administrator password' to try again."
        Write-Host ''
    }
}

function Show-RecreateCompletionSummary {
    <#
      The completion screen for "Recreate DELTA application" only
      (Show-InstallationSummary's $Script:DeltaDeploymentLifecycle -eq
      'Recreate' branch) - deliberately distinct from both Fresh
      Installation and Update, per this feature's own requirement.
      Detailed like a Fresh Installation, because application files and
      .env were genuinely recreated this run (see
      Resolve-ExistingDeltaDeployment's own header for exactly what
      'Recreate' does and preserves), but never offers the reverse-proxy
      setup (Invoke-DeltaOptionalReverseProxySetup) - a real prior
      deployment existed here, which may already have one configured -
      and never uses "First Run" wording, since this is not this
      deployment's first run, just its latest one.
    #>
    param(
        [Parameter(Mandatory)][string]$DeltaHome,
        [Parameter(Mandatory)][string]$EnvPath,
        [Parameter(Mandatory)][string]$StartBatPath,
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][bool]$Activated
    )

    Show-Section -Title 'Recreation Complete' -Subtitle 'DELTA application was recreated successfully.'

    Write-Host 'Installed Components'
    Write-Host ''
    Show-Success '[OK] DELTA Runtime'
    Show-Success '[OK] Node.js'
    Show-Success '[OK] PostgreSQL'
    Show-Success '[OK] PostGIS'

    Write-Host ''
    Write-Host 'Application'
    Write-Host ''
    Write-Host 'Location :'
    Write-Detail $DeltaHome
    Write-Host ''
    Write-Host 'Configuration :'
    Write-Detail $EnvPath

    Show-ComponentStatus -Name 'Deployment Status' -Fields ([ordered]@{
        'Deployment' = 'Recreated'
        'Activation' = if ($Activated) { 'Active' } else { 'Pending (manual restart required)' }
    })

    Write-Host ''
    Write-Host 'Configuration Notes'
    Write-Host ''
    Write-Host 'A new .env file has been generated from the template. It is suitable for'
    Write-Host 'initial installation and local testing.'
    Write-Host ''
    Write-Host 'Before production deployment, review and update:'
    Write-Detail '- PUBLIC_URL'
    Write-Detail '- Database settings'
    Write-Detail '- SMTP configuration'
    Write-Detail '- Authentication settings'

    Write-Host ''
    Write-Host 'Startup'
    Write-Host ''
    if ($Activated) {
        Show-Success 'DELTA was recreated, started, and verified successfully.'
        Write-Host ''
        Write-Host 'Browse to:'
        Write-Detail "http://localhost:$Port"
    }
    else {
        Write-Host "The existing DELTA instance was left running, per the operator's choice above." -ForegroundColor Yellow
        Write-Host ''
        Write-Host 'Startup validation was skipped - HTTP validation did not run this time.'
        Write-Host ''
        Write-Host 'The currently running instance may still be serving the previous deployment,'
        Write-Host 'not the one just recreated. Restart DELTA manually to activate it:'
        Write-Detail $StartBatPath
    }

    Write-Host ''
    Write-Host ('=' * $Script:BannerWidth)
    Write-Host ''
}

# ---------------------------------------------------------------------------
# Download
# ---------------------------------------------------------------------------

function Get-NodeInstaller {
    <#
      Returns a cached Node.js installer from $DestinationDirectory if one is
      already present, downloading it only when missing. $DestinationDirectory
      is normally the project-local .\installers cache (see
      $Script:InstallersDirectory), not a per-run temp folder - the whole
      point is that repeated runs reuse the same download.

      SHA-256 (installer v1.0.14): every path - cache hit, neighbouring
      copy, fresh download - must match NODE_SHA256 before the file is
      returned (Test-DeltaNodeInstallerChecksum). A mismatching file is
      deleted and fetched once more, the same bounded recovery as
      Get-DeltaWinSwBinary, since a truncated earlier download is the likely
      cause.

      Unlike before, a failure here does NOT stop setup by itself: it
      returns $null and sets $Script:NodeInstallerFailure to
      'ChecksumMismatch' or 'DownloadFailed'. Whether that is fatal is the
      Node.js policy's decision (Resolve-DeltaNodeRuntimeOutcome) - it is
      not when a usable Node.js already exists, because a mismatch must
      block only THAT MSI, never the installation as a whole.
    #>
    param([Parameter(Mandatory)][string]$DestinationDirectory)

    $Script:NodeInstallerFailure = $null

    if (-not (Test-Path -Path $DestinationDirectory)) {
        New-Item -Path $DestinationDirectory -ItemType Directory -Force | Out-Null
    }

    $installerPath = Join-Path -Path $DestinationDirectory -ChildPath $Script:InstallerConfig.NODE_INSTALLER

    for ($attempt = 1; $attempt -le 2; $attempt++) {
        if (Test-Path -Path $installerPath) {
            Write-Step 'Using cached Node.js installer...'
            Write-Detail "Cache: $installerPath"
        }
        else {
            # Before paying for the download: an identical copy may already
            # sit in a neighbouring installer directory's own cache
            # (Copy-DeltaReusableInstaller, lib\DeltaInstaller.Common.ps1).
            # Exact filename only, and the copy must pass the same SHA-256
            # check before it is accepted, so the pinned file is still the
            # only one that can be installed.
            $reusedPath = Copy-DeltaReusableInstaller -FileName $Script:InstallerConfig.NODE_INSTALLER -DestinationDirectory $DestinationDirectory -Validate {
                param($CandidatePath)
                Test-DeltaNodeInstallerChecksum -Path $CandidatePath
            }

            if (-not $reusedPath) {
                Write-Step "Downloading Node.js v$($Script:RequiredNodeVersion) installer..."
                Write-Detail "Source: $($Script:NodeDownloadUrl)"
                Write-Detail "Target: $installerPath"

                try {
                    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
                    Invoke-WebRequest -Uri $Script:NodeDownloadUrl -OutFile $installerPath -UseBasicParsing
                }
                catch {
                    Write-Detail "Failed to download the Node.js installer from $($Script:NodeDownloadUrl): $($_.Exception.Message)"
                    $Script:NodeInstallerFailure = 'DownloadFailed'
                    return $null
                }

                if (-not (Test-Path -Path $installerPath) -or (Get-Item -Path $installerPath).Length -eq 0) {
                    Write-Detail "Download reported success but the installer file is missing or empty: $installerPath"
                    $Script:NodeInstallerFailure = 'DownloadFailed'
                    return $null
                }

                Write-Success '    Download complete.'
            }
        }

        if (Test-DeltaNodeInstallerChecksum -Path $installerPath) {
            Write-Success '    Node.js installer SHA-256 verified.'
            return $installerPath
        }

        $actualSha256 = (Get-FileHash -LiteralPath $installerPath -Algorithm SHA256).Hash.ToUpperInvariant()
        Write-Detail 'Node.js installer FAILED SHA-256 verification - it will not be run.'
        Write-Detail "Expected: $($Script:NodeInstallerSha256.ToUpperInvariant())"
        Write-Detail "Actual:   $actualSha256"
        Remove-Item -LiteralPath $installerPath -Force -ErrorAction SilentlyContinue
        if ($attempt -lt 2) {
            Write-Detail 'Discarded the mismatching file; fetching it once more...'
        }
    }

    Write-Detail "File: $installerPath (deleted). Source: $($Script:NodeDownloadUrl)"
    Write-Detail 'Check for a proxy or antivirus rewriting downloads, or place a verified copy of the official MSI in the installers cache.'
    $Script:NodeInstallerFailure = 'ChecksumMismatch'
    return $null
}

function Test-DeltaNodeInstallerChecksum {
    <#
      $true when $Path matches NODE_SHA256 (.env.installer). A thin,
      separately named wrapper so tests that exercise only the caching/
      reuse mechanics of Get-NodeInstaller can stub the digest out.
    #>
    param([Parameter(Mandatory)][string]$Path)
    return (Test-DeltaFileSha256 -Path $Path -ExpectedSha256 $Script:NodeInstallerSha256)
}

# ---------------------------------------------------------------------------
# Install
# ---------------------------------------------------------------------------

function Install-NodeMsi {
    <#
      Runs the MSI silently via msiexec and waits for it to finish, ONE
      attempt only. Exit code 0 = success. 3010 = success, reboot
      recommended (not required to continue this script). Any other exit
      code is RETURNED to the caller rather than stopping setup here -
      Install-NodeJs wraps this in Invoke-DeltaComponentInstallWithRetry
      (lib\DeltaInstaller.Common.ps1), which owns the bounded one-retry
      policy and the final failure handling.

      $Attempt selects an attempt-specific MSI log file so a retry never
      overwrites the first attempt's diagnostics. Attempt 1 keeps the
      original node-install.log name unchanged.
    #>
    param(
        [Parameter(Mandatory)][string]$InstallerPath,
        [int]$Attempt = 1
    )

    if (-not (Test-IsAdministrator)) {
        Stop-Setup 'Administrator privileges are required to install Node.js. Re-run this script from an elevated PowerShell session.'
    }

    $logFileName = if ($Attempt -le 1) { 'node-install.log' } else { "node-install-attempt$Attempt.log" }
    $logPath = Join-Path -Path $Script:WorkingDirectory -ChildPath $logFileName

    Write-Step 'Installing Node.js (silent MSI install)...'
    Write-Detail "Log: $logPath"
    Write-Detail 'This may take several minutes.'

    $argumentString = "/i `"$InstallerPath`" /qn /norestart /log `"$logPath`""
    $process = Start-ProcessWithActivityIndicator -FilePath 'msiexec.exe' -ArgumentList $argumentString -ActivityName 'Installing Node.js'

    switch ($process.ExitCode) {
        0 {
            Write-Success '    Installation completed successfully.'
        }
        3010 {
            Write-Detail 'Installation completed successfully. A reboot is recommended but not required to continue.'
        }
    }

    return $process.ExitCode
}

# ---------------------------------------------------------------------------
# Phase 1 entry point
# ---------------------------------------------------------------------------

function Get-DeltaNodeRuntimeState {
    <#
      Detection + classification in one call, used identically by all three
      Node.js gates (the up-front decision, the retry usability test, and
      the post-install validation): resolve node.exe the same way
      (Find-NodeExecutable, after an optional PATH refresh), read its
      version the same way (Get-InstalledNodeVersion), and classify it with
      the same pure policy (Get-DeltaNodeRuntimeAssessment). Returns the
      assessment with a NodePath property added.
    #>
    param([switch]$RefreshPath)

    if ($RefreshPath) {
        Update-SessionEnvironmentPath
    }
    $nodePath = Find-NodeExecutable
    $rawVersion = if ($nodePath) { Get-InstalledNodeVersion -NodeExecutablePath $nodePath } else { $null }
    $assessment = Get-DeltaNodeRuntimeAssessment -BaselineVersion $Script:RequiredNodeVersion -NodeFound ([bool]$nodePath) -DetectedVersion $rawVersion
    $assessment | Add-Member -NotePropertyName NodePath -NotePropertyValue $nodePath -Force
    return $assessment
}

function Read-DeltaNodeUpgradeConfirmation {
    <#
      Explicit Y/N - deliberately NO default, unlike every other prompt in
      this installer (Read-DeltaYesNoConfirmation treats Enter as No). A
      bare Enter must neither silently replace the Node.js runtime a
      production server is using nor silently wave through a runtime that
      is missing security fixes, so the operator has to choose. Never
      persisted: an operator who declines is asked again on the next run.

      Bounded: after five unusable answers (which is also what a
      redirected/closed stdin produces) the upgrade is treated as DECLINED
      - the choice that changes nothing on this machine - and that is said
      out loud.
    #>
    param([Parameter(Mandatory)]$Assessment)

    Write-Host ''
    Write-Host ('-' * $Script:BannerWidth)
    Write-Host ''
    Write-Host "Upgrade Node.js v$($Assessment.Detected.Text) to v$($Assessment.Baseline.Text) now?"
    Write-Host ''
    Write-Host '  Y - install the Node.js baseline (verified MSI, in-place upgrade).'
    Write-Host '  N - keep the current Node.js and continue the installation.'
    Write-Host ''
    Write-Host 'Security advisories: https://nodejs.org/en/blog/vulnerability'
    Write-Host ''

    for ($try = 1; $try -le 5; $try++) {
        $choice = Read-Host -Prompt 'Upgrade Node.js? [y/n]'
        $choice = if ($null -eq $choice) { '' } else { $choice.Trim() }
        if ($choice -in @('Y', 'y')) { $answer = $true;  break }
        if ($choice -in @('N', 'n')) { $answer = $false; break }
        Write-Host 'Please answer Y or N.'
        $answer = $null
    }

    if ($null -eq $answer) {
        Write-Host ''
        Write-Host 'No valid answer was given - treating the upgrade as declined (nothing is changed).'
        $answer = $false
    }

    Write-Host ''
    Write-Host ('-' * $Script:BannerWidth)
    return $answer
}

function Show-DeltaNodeWarnings {
    param([AllowNull()][string[]]$Warnings)
    foreach ($warning in @($Warnings | Where-Object { $_ })) {
        Write-Host "WARNING: $warning" -ForegroundColor Yellow
    }
}

function Resolve-NodeJsRuntimePlan {
    <#
      Phase 1, part 1 - the Node.js DECISION, made before anything is
      stopped or changed (setup.ps1's orchestration calls this ahead of
      Suspend-DeltaRuntimeForDeployment). Detects and classifies the
      existing runtime (gate 1), asks about an upgrade when the policy says
      to, and - when an install will happen - obtains and SHA-256-verifies
      the MSI up front. If the run cannot end with a usable Node.js (none
      present and no verified installer), it stops HERE, while a running
      DELTA is still running.

      Stores the plan in $Script:NodeRuntimePlan for Install-NodeJs:
        Before         the gate-1 assessment
        InstallerPath  verified MSI path, or $null when nothing will be run
        PreResult      NotAttempted | Declined | ChecksumMismatch |
                       DownloadFailed (why no MSI will run)
    #>

    Show-Section -Title 'Phase 1 - Node.js'
    Write-Step 'Checking for an existing Node.js installation...'
    $before = Get-DeltaNodeRuntimeState

    $plan = [ordered]@{
        Before        = $before
        InstallerPath = $null
        PreResult     = 'NotAttempted'
    }

    $installedText = if ($before.Detected) { "v$($before.Detected.Text)" } elseif ($before.NodePath) { '(unreadable version)' } else { '(not installed)' }
    $baselineText  = "v$($before.Baseline.Text)"

    switch ($before.Action) {
        'Keep' {
            $statusText = switch ($before.Classification) {
                'Current'    { 'Already installed (matches the security baseline)' }
                'Newer'      { 'Newer than the security baseline - kept' }
                'NewerMajor' { 'Newer major version - kept (not validated)' }
            }
            Show-ComponentStatus -Name 'Node.js' -Fields ([ordered]@{
                'Installed' = $installedText
                'Baseline'  = $baselineText
                'Status'    = $statusText
            }) -Message @('Skipping installation - this installer never downgrades Node.js.')
            Show-DeltaNodeWarnings -Warnings $before.Warnings
        }

        'OfferUpgrade' {
            Show-ComponentStatus -Name 'Node.js' -Fields ([ordered]@{
                'Installed' = $installedText
                'Baseline'  = $baselineText
                'Status'    = 'Older than the recommended security baseline'
            })
            Write-Host ''
            Show-DeltaNodeWarnings -Warnings $before.Warnings
            if (Read-DeltaNodeUpgradeConfirmation -Assessment $before) {
                Write-Host ''
                $plan.InstallerPath = Get-NodeInstaller -DestinationDirectory $Script:InstallersDirectory
                if (-not $plan.InstallerPath) {
                    $plan.PreResult = $Script:NodeInstallerFailure
                }
            }
            else {
                $plan.PreResult = 'Declined'
            }
        }

        'Install' {
            if ($before.Classification -eq 'Unusable') {
                Show-ComponentStatus -Name 'Node.js' -Fields ([ordered]@{
                    'Found'    = $before.NodePath
                    'Baseline' = $baselineText
                    'Status'   = 'Not usable'
                }) -Message @("Installing Node.js $baselineText...")
                Show-DeltaNodeWarnings -Warnings $before.Warnings
            }
            else {
                Write-Detail 'Node.js was not found on this system.'
            }
            Write-Host ''
            $plan.InstallerPath = Get-NodeInstaller -DestinationDirectory $Script:InstallersDirectory
            if (-not $plan.InstallerPath) {
                $plan.PreResult = $Script:NodeInstallerFailure
            }
        }
    }

    $Script:NodeRuntimePlan = [pscustomobject]$plan

    # No MSI will run: the outcome is already known, so a run that cannot
    # end with a usable Node.js stops now - before DELTA is suspended.
    if (-not $plan.InstallerPath) {
        $outcome = Resolve-DeltaNodeRuntimeOutcome -Before $before -After $before -InstallResult $plan.PreResult
        if (-not $outcome.Continue) {
            Stop-DeltaNodeSetup -Outcome $outcome -Before $before -After $before
        }
        if ($plan.PreResult -ne 'NotAttempted') {
            Write-Host ''
            Show-DeltaNodeWarnings -Warnings ($outcome.Warnings | Where-Object { $before.Warnings -notcontains $_ })
        }
    }
}

function Stop-DeltaNodeSetup {
    <#
      The one place a Node.js problem becomes fatal: only when
      Resolve-DeltaNodeRuntimeOutcome says no usable runtime exists. Puts
      the actionable facts in the message - what was found before and
      after, where the MSI logs are, and what to do next.
    #>
    param(
        [Parameter(Mandatory)]$Outcome,
        [Parameter(Mandatory)]$Before,
        [Parameter(Mandatory)]$After
    )

    $describe = {
        param($a)
        if ($a.Detected) { "v$($a.Detected.Text) at $($a.NodePath)" }
        elseif ($a.NodePath) { "$($a.NodePath) (no readable version from 'node -v')" }
        else { 'no node.exe found (PATH, HKLM\SOFTWARE\Node.js, Program Files)' }
    }

    $logs = "$(Join-Path -Path $Script:WorkingDirectory -ChildPath 'node-install.log'), $(Join-Path -Path $Script:WorkingDirectory -ChildPath 'node-install-attempt2.log')"
    Stop-Setup @"
$($Outcome.Message)

Before : $(& $describe $Before)
Now    : $(& $describe $After)
Logs   : $logs
Wanted : Node.js v$($After.Baseline.Text) (or any newer version)

Next steps: install Node.js v$($After.Baseline.Text) from https://nodejs.org/dist/v$($After.Baseline.Text)/ (or repair the existing installation), confirm 'node -v' works in a new elevated PowerShell, then re-run setup.ps1.
"@
}

function Install-NodeJs {
    <#
      Phase 1, part 2 - carries out the plan Resolve-NodeJsRuntimePlan made
      (Suspend-DeltaRuntimeForDeployment has run in between, so the MSI
      never replaces a node.exe a running DELTA service holds open).

      Idempotent: with nothing to install it only re-validates. Never
      downgrades (the plan never schedules the MSI over an equal or newer
      runtime). Whether a failure is fatal is decided by
      Resolve-DeltaNodeRuntimeOutcome on the RE-DETECTED runtime (gate 3):
      a failed upgrade with the old runtime still usable continues with a
      warning, and is never reported as an upgrade.
    #>

    $plan = $Script:NodeRuntimePlan
    if (-not $plan) {
        # Defensive: every caller runs the plan first. Running it here
        # keeps this function correct on its own as well.
        Resolve-NodeJsRuntimePlan
        $plan = $Script:NodeRuntimePlan
    }
    $before = $plan.Before

    if (-not $plan.InstallerPath) {
        $after = Get-DeltaNodeRuntimeState
        $outcome = Resolve-DeltaNodeRuntimeOutcome -Before $before -After $after -InstallResult $plan.PreResult
        if (-not $outcome.Continue) {
            Stop-DeltaNodeSetup -Outcome $outcome -Before $before -After $after
        }
        Write-Host ''
        Write-Step "Node.js: $($outcome.Message)"
        return
    }

    Show-Section -Title 'Phase 1 - Node.js (installing)'

    # Pre-install snapshot for the bounded-retry cleanup safety rules
    # below: retry cleanup may only ever remove artifacts the CURRENT
    # failed attempt created, never anything that existed before this
    # setup run - $before.NodePath (the gate-1 detection) distinguishes
    # the two, and the directory check catches a pre-existing (even
    # broken/partial) install tree the detection didn't count as usable.
    $installerPath = $plan.InstallerPath
    $nodeExistedBeforeSetup = [bool]$before.NodePath
    $nodeInstallDirectory = Join-Path -Path $env:ProgramFiles -ChildPath 'nodejs'
    $nodeInstallDirExistedBeforeSetup = Test-Path -LiteralPath $nodeInstallDirectory

    $installed = [bool](@(Invoke-DeltaComponentInstallWithRetry -ComponentName 'Node.js' `
        -ReturnFailure `
        -SuccessExitCodes @(0, 3010) `
        -FailureLogHint "Logs: $(Join-Path -Path $Script:WorkingDirectory -ChildPath 'node-install.log') (attempt 1), $(Join-Path -Path $Script:WorkingDirectory -ChildPath 'node-install-attempt2.log') (attempt 2)." `
        -InstallAction {
            param($Attempt)
            Install-NodeMsi -InstallerPath $installerPath -Attempt $Attempt
        } `
        -TestComponentUsable {
            # Gate 2 - same detection and policy as gates 1 and 3. An MSI
            # exit code is not trusted in either direction: only a
            # resolvable node.exe at or above the baseline counts as
            # installed. The OLD runtime still answering is not success.
            return [bool](Get-DeltaNodeRuntimeState -RefreshPath).MeetsBaseline
        } `
        -CleanupAction {
            if ($nodeExistedBeforeSetup -or $nodeInstallDirExistedBeforeSetup) {
                Write-Detail 'Node.js (or its install directory) existed before this setup run - leaving it untouched.'
                return
            }
            # Fresh install confirmed. A failed MSI normally rolls itself
            # back; only a directory left WITHOUT node.exe is treated as a
            # partial artifact of the failed attempt. If node.exe exists,
            # nothing is deleted - the MSI retry repairs in place.
            $nodeExeNow = Join-Path -Path $nodeInstallDirectory -ChildPath 'node.exe'
            if ((Test-Path -LiteralPath $nodeInstallDirectory) -and -not (Test-Path -LiteralPath $nodeExeNow)) {
                Write-Detail "Removing the partial Node.js directory created by the failed attempt: $nodeInstallDirectory"
                try {
                    Remove-Item -LiteralPath $nodeInstallDirectory -Recurse -Force -ErrorAction Stop
                }
                catch {
                    Write-Detail "Could not remove the partial directory ($($_.Exception.Message)) - continuing with the retry anyway."
                }
            }
            else {
                Write-Detail 'No partial Node.js artifacts found to clean up (a failed MSI install rolls itself back).'
            }
        }) | Select-Object -Last 1)

    Write-Step 'Refreshing environment variables for this session...'
    Write-Step 'Validating Node.js...'

    # Gate 3 - re-detect and let the policy decide. Never claims an
    # upgrade the re-detected version does not show.
    $after = Get-DeltaNodeRuntimeState -RefreshPath
    $installResult = if ($installed) { 'Succeeded' } else { 'Failed' }
    $outcome = Resolve-DeltaNodeRuntimeOutcome -Before $before -After $after -InstallResult $installResult
    if (-not $outcome.Continue) {
        Stop-DeltaNodeSetup -Outcome $outcome -Before $before -After $after
    }

    if ($outcome.Status -in @('Installed', 'Upgraded')) {
        $npmVersion = $null
        try {
            $npmVersion = & npm '-v' 2>$null
        }
        catch {
            $npmVersion = $null
        }
        if (-not $npmVersion) {
            Stop-Setup "Node.js v$($after.Detected.Text) is installed at $($after.NodePath), but npm was not found afterward. Repair the Node.js installation (it ships npm), open a new elevated PowerShell, and re-run setup.ps1."
        }

        Write-Host ''
        Show-Success $outcome.Message
        Write-Host ''
        Write-Host "Node : v$($after.Detected.Text)"
        Write-Host "npm  : $(($npmVersion | Select-Object -First 1).ToString().Trim())"
        Show-DeltaNodeWarnings -Warnings $outcome.Warnings
        return
    }

    Write-Host ''
    Show-DeltaNodeWarnings -Warnings $outcome.Warnings
    Write-Step "Node.js: $($outcome.Message)"
}

# ---------------------------------------------------------------------------
# PostgreSQL detection and credential handling now live in
# lib\DeltaInstaller.Common.ps1 (Find-PostgresInstallation,
# Get-PostgresBinDirectory, Read-PostgresSuperuserPassword) - shared with
# init_db.ps1 and upgrade_database.ps1.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# PostgreSQL download
# ---------------------------------------------------------------------------

function Get-PostgresInstaller {
    <#
      Returns a cached PostgreSQL installer from $DestinationDirectory if one
      is already present, downloading it only when missing - same caching
      contract as Get-NodeInstaller. See the download-URL caveat on
      $Script:PostgresDownloadUrl above and docs/06-deployment-risks.md -
      EDB does not guarantee this URL the way nodejs.org guarantees its
      dist server.
    #>
    param([Parameter(Mandatory)][string]$DestinationDirectory)

    if (-not (Test-Path -Path $DestinationDirectory)) {
        New-Item -Path $DestinationDirectory -ItemType Directory -Force | Out-Null
    }

    $installerPath = Join-Path -Path $DestinationDirectory -ChildPath $Script:InstallerConfig.POSTGRES_INSTALLER

    if (Test-Path -Path $installerPath) {
        Write-Step 'Using cached PostgreSQL installer...'
        Write-Detail "Cache: $installerPath"
        return $installerPath
    }

    # Sibling-cache reuse before downloading - see Get-NodeInstaller above.
    # This is the file that makes the feature worth having: EDB's installer
    # is the largest of the three, and its download URL is the least stable
    # (see $Script:PostgresDownloadUrl).
    $reusedPath = Copy-DeltaReusableInstaller -FileName $Script:InstallerConfig.POSTGRES_INSTALLER -DestinationDirectory $DestinationDirectory
    if ($reusedPath) {
        return $reusedPath
    }

    Write-Step "Downloading PostgreSQL $($Script:RequiredPostgresVersion) installer..."
    Write-Detail "Source: $($Script:PostgresDownloadUrl)"
    Write-Detail "Target: $installerPath"

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $Script:PostgresDownloadUrl -OutFile $installerPath -UseBasicParsing
    }
    catch {
        $downloadFailureDetail = 'EnterpriseDB does not publish a permanently stable download URL for this file (see docs/06-deployment-risks.md). Confirm the current filename at https://www.enterprisedb.com/downloads/postgres-postgresql-downloads and update POSTGRES_VERSION/POSTGRES_INSTALLER/POSTGRES_URL in .env.installer if it has changed.'
        Stop-Setup "Failed to download the PostgreSQL installer from $($Script:PostgresDownloadUrl): $($_.Exception.Message). $downloadFailureDetail"
    }

    if (-not (Test-Path -Path $installerPath) -or (Get-Item -Path $installerPath).Length -eq 0) {
        Stop-Setup "Download reported success but the installer file is missing or empty: $installerPath"
    }

    Write-Success '    Download complete.'
    return $installerPath
}

# ---------------------------------------------------------------------------
# PostgreSQL install
# ---------------------------------------------------------------------------

function New-ServiceAccountPassword {
    <#
      Generates a random password that satisfies Windows local account
      complexity requirements (upper, lower, digit, symbol; 20+ characters),
      for the Windows service account PostgreSQL runs under. Deliberately
      independent of the operator-entered superuser password - EDB's
      installer otherwise defaults --servicepassword to reusing
      --superpassword, which fails account creation if that value doesn't
      satisfy this machine's password policy. See docs/06-deployment-risks.md
      ("EDB installer default superuser password").
    #>
    param([int]$Length = 24)

    $charSets = @(
        'ABCDEFGHJKLMNPQRSTUVWXYZ'   # upper, no I/O (visual ambiguity)
        'abcdefghijkmnpqrstuvwxyz'   # lower, no l/o
        '23456789'                  # digits, no 0/1
        '!@#$%^&*-_=+'               # symbols
    )
    $allChars = -join $charSets

    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $bytes = New-Object byte[] $Length
        $rng.GetBytes($bytes)

        $passwordChars = New-Object System.Collections.Generic.List[char]
        # Guarantee at least one character from each required class first.
        for ($i = 0; $i -lt $charSets.Length; $i++) {
            $passwordChars.Add($charSets[$i][$bytes[$i] % $charSets[$i].Length])
        }
        for ($i = $charSets.Length; $i -lt $Length; $i++) {
            $passwordChars.Add($allChars[$bytes[$i] % $allChars.Length])
        }

        # Fisher-Yates shuffle so the guaranteed-class characters aren't
        # always in the first four positions.
        $shuffleBytes = New-Object byte[] $passwordChars.Count
        $rng.GetBytes($shuffleBytes)
        for ($i = $passwordChars.Count - 1; $i -gt 0; $i--) {
            $j = $shuffleBytes[$i] % ($i + 1)
            $tmp = $passwordChars[$i]
            $passwordChars[$i] = $passwordChars[$j]
            $passwordChars[$j] = $tmp
        }

        return -join $passwordChars
    }
    finally {
        $rng.Dispose()
    }
}

# Test-TcpPortAvailable now lives in lib\DeltaInstaller.Common.ps1
# (dot-sourced above) - promoted there alongside Confirm-DeltaRuntimeStarted
# (its own caller) once setup-nginx.ps1/setup-iis.ps1 needed the identical
# DELTA runtime restart/verify sequence. Still used exactly as before by
# Resolve-DeltaApplicationPort/Resolve-PostgresPort below.

function Resolve-PostgresPort {
    <#
      Picks the port PostgreSQL will actually listen on. Prefers
      $Script:PostgresPort (5432) when it's free. If occupied - e.g. by
      wslrelay.exe, which is how this was originally found, see
      docs/06-deployment-risks.md - reports the owning process and
      prompts the operator for an alternative, defaulting to 5433 (EDB's
      own installer default) on a bare Enter, and re-prompts until a free
      port is entered. 5433 is only a suggested default here, never a
      forced or globally hardcoded value - the preferred port is always
      5432 unless this function finds it taken.
    #>
    $preferredPort = $Script:PostgresPort
    $check = Test-TcpPortAvailable -Port $preferredPort
    if ($check.Available) {
        return $preferredPort
    }

    Write-Host ''
    Write-Host "Port $preferredPort is already in use." -ForegroundColor Yellow
    Write-Host ''
    Write-Host 'The default PostgreSQL port is currently occupied by another application or service.'
    Write-Host ''
    Write-Host 'Owning process:'
    Write-Host $check.OwnerDescription
    Write-Host ''
    Write-Host 'The process name is shown for diagnostic purposes only and helps identify what is currently using the port.'
    Write-Host ''
    Write-Host 'Please choose another available port to continue the installation.'

    $suggestedPort = '5433'
    while ($true) {
        $entered = Read-Host -Prompt "Enter PostgreSQL port [$suggestedPort]"
        $candidate = if ([string]::IsNullOrWhiteSpace($entered)) { $suggestedPort } else { $entered.Trim() }

        $portNumber = 0
        if (-not [int]::TryParse($candidate, [ref]$portNumber) -or $portNumber -lt 1 -or $portNumber -gt 65535) {
            Write-Host "'$candidate' is not a valid port number (1-65535). Try again." -ForegroundColor Yellow
            continue
        }

        $recheck = Test-TcpPortAvailable -Port $portNumber
        if ($recheck.Available) {
            return $portNumber
        }

        Write-Host ''
        Write-Host "Port $portNumber is also already in use." -ForegroundColor Yellow
        Write-Host ''
        Write-Host 'Owning process:'
        Write-Host $recheck.OwnerDescription
        Write-Host ''
        Write-Host 'Please choose another available port to continue the installation.'
    }
}

function Read-ManualPostgresPort {
    <#
      Prompts the operator to enter the PostgreSQL port directly - the
      last resort in Resolve-ExistingPostgresPort's detection chain, only
      reached once config-file parsing, live-socket detection, and a
      direct server query have all failed to produce an answer. Unlike
      Resolve-PostgresPort's "port already in use" prompt, no default is
      offered here: that prompt suggests 5433 because it KNOWS 5432 is
      occupied and 5433 is a reasonable next guess for a fresh install,
      but here every automated method has already failed and there is no
      safe guess left to fall back to - a confirmed real bug (see
      Get-PostgresListeningPort's own docstring) was caused by exactly
      that kind of guess. The operator must supply a real answer.
    #>
    while ($true) {
        Write-Host ''
        $entered = Read-Host -Prompt 'Enter the PostgreSQL port'

        $portNumber = 0
        if (-not [int]::TryParse($entered.Trim(), [ref]$portNumber) -or $portNumber -lt 1 -or $portNumber -gt 65535) {
            Write-Host "'$entered' is not a valid port number (1-65535). Try again." -ForegroundColor Yellow
            continue
        }

        return $portNumber
    }
}

function Resolve-ExistingPostgresPort {
    <#
      Determines the port an existing, already-running PostgreSQL
      instance is actually listening on, trying progressively more
      indirect/expensive methods before ever asking the operator - the
      goal, and the direct lesson from a confirmed prior bug (see
      Get-PostgresListeningPort's own docstring), is that a normal
      installation should never require the operator to already know the
      port:

        1. Parse postgresql.conf/postgresql.auto.conf directly
           (Get-PostgresPortFromConfigFile) - cheapest, usually enough on
           its own.
        2. Ask the OS what the service's own process is actually bound to
           (Get-PostgresListeningPort, via Get-NetTCPConnection) - catches
           an effective port that differs from anything on disk (e.g. a
           command-line override).
        3. Query the server directly on the well-known candidate ports
           this installer itself ever suggests (5432, 5433) - a real
           Postgres-protocol connection attempt
           (Test-PostgresServerRespondingOnPort), not just OS bookkeeping
           again.
        4. Only if all three come back empty, prompt the operator
           (Read-ManualPostgresPort) - and say so explicitly, rather than
           silently guessing a default.

      Each method returns a value it can stand behind or nothing at all -
      never a guess - so whichever one succeeds becomes the confirmed
      port for the rest of the run. Which method actually answered is
      logged (Write-Detail), so a future "why did it ask me for the
      port" question is answerable from the transcript instead of a
      repeat investigation.
    #>
    param([Parameter(Mandatory)][PSCustomObject]$Existing)

    $fromConfig = Get-PostgresPortFromConfigFile -Existing $Existing
    if ($fromConfig) {
        Write-Detail "Port detected from postgresql.conf: $fromConfig"
        return $fromConfig
    }

    $fromService = if ($Existing.ServiceName) { Get-PostgresListeningPort -ServiceName $Existing.ServiceName } else { $null }
    if ($fromService) {
        Write-Detail "Port detected from the running service's listening socket: $fromService"
        return $fromService
    }

    foreach ($candidate in @('5432', '5433')) {
        if (Test-PostgresServerRespondingOnPort -PostgresHost $Script:PostgresHost -Port $candidate -Username $Script:PostgresSuperuser) {
            Write-Detail "Port confirmed by querying the server directly: $candidate"
            return $candidate
        }
    }

    Write-Host ''
    Write-Host 'Unable to determine PostgreSQL listening port automatically.' -ForegroundColor Yellow
    Write-Host 'Please enter the PostgreSQL port.' -ForegroundColor Yellow
    return Read-ManualPostgresPort
}

function Install-PostgresServer {
    <#
      Runs the EDB installer's own documented unattended mode. Every flag
      here is drawn from EDB's published command-line parameter reference
      (docs/08-development-roadmap.md has the research summary with
      sources) - nothing here is a guessed or undocumented switch.

      This is a BitRock/InstallBuilder executable, not an MSI: msiexec
      conventions from Install-NodeMsi do not apply. In particular, EDB
      documents no exit-code table beyond "0 = success" and no
      reboot-required code equivalent to msiexec's 3010 - any non-zero
      exit code is therefore treated as an unconditional failure here.

      --errortrace is version-conditional: present in the PostgreSQL 16
      installer's own --help, removed from 17's (confirmed directly
      against both cached installers - see docs/08-development-roadmap.md).
      Passing it to 17 makes the installer reject the entire command line
      with "Unknown option: --errortrace" and exit 1 during argument
      parsing, before --debugtrace (or any log) is ever opened.

      Runs ONE attempt only and RETURNS the installer's exit code rather
      than stopping setup on a non-zero code itself - Install-PostgreSql
      wraps this in Invoke-DeltaComponentInstallWithRetry
      (lib\DeltaInstaller.Common.ps1), which owns the bounded one-retry
      policy and the final failure handling. $Attempt selects
      attempt-specific --debugtrace/--errortrace log files so a retry
      never overwrites the first attempt's diagnostics; attempt 1 keeps
      the original postgres-install.log name unchanged. Expects
      $Script:PostgresPort to have been resolved (Resolve-PostgresPort)
      by the caller before the first attempt - hoisted out of this
      function so a retry can never re-run the interactive port-conflict
      prompt mid-recovery.
    #>
    param(
        [Parameter(Mandatory)][string]$InstallerPath,
        [Parameter(Mandatory)][SecureString]$SuperuserPassword,
        [int]$Attempt = 1
    )

    if (-not (Test-IsAdministrator)) {
        Stop-Setup 'Administrator privileges are required to install PostgreSQL. Re-run this script from an elevated PowerShell session.'
    }

    Write-Step 'Installing PostgreSQL (silent, unattended install)...'

    $logSuffix          = if ($Attempt -le 1) { '' } else { "-attempt$Attempt" }
    $logPath            = Join-Path -Path $Script:WorkingDirectory -ChildPath "postgres-install$logSuffix.log"
    $supportsErrorTrace = [int]$Script:RequiredPostgresMajorVersion -lt 17
    $errorTracePath     = if ($supportsErrorTrace) { Join-Path -Path $Script:WorkingDirectory -ChildPath "postgres-errortrace$logSuffix.log" } else { $null }

    Write-Detail "Log: $logPath"
    if ($supportsErrorTrace) {
        Write-Detail "Error trace: $errorTracePath"
    }
    Write-Detail "Install directory: $($Script:PostgresInstallPrefix)"
    Write-Detail "Data directory: $($Script:PostgresDataDirectory)"
    Write-Detail "Port: $($Script:PostgresPort)"
    Write-Detail "Service name: $($Script:PostgresServiceName)"
    Write-Detail 'This may take several minutes.'

    $plainPassword   = ConvertTo-PlainText -SecureString $SuperuserPassword
    $servicePassword = New-ServiceAccountPassword
    $argumentString  = $null
    $process         = $null
    try {
        $argumentString = @(
            '--mode unattended'
            '--unattendedmodeui none'
            "--prefix `"$($Script:PostgresInstallPrefix)`""
            "--datadir `"$($Script:PostgresDataDirectory)`""
            "--serverport $($Script:PostgresPort)"
            "--servicename `"$($Script:PostgresServiceName)`""
            "--superaccount $($Script:PostgresSuperuser)"
            "--superpassword `"$plainPassword`""
            "--servicepassword `"$servicePassword`""
            '--enable-components server,commandlinetools'
            "--debugtrace `"$logPath`""
            if ($supportsErrorTrace) { "--errortrace `"$errorTracePath`"" }
        ) -join ' '

        $process = Start-ProcessWithActivityIndicator -FilePath $InstallerPath -ArgumentList $argumentString -ActivityName 'Installing PostgreSQL'
    }
    finally {
        # Best-effort clearing of the in-memory plaintext passwords. .NET
        # strings are immutable and this is not a guaranteed wipe, but it
        # avoids holding an extra live reference any longer than needed.
        $plainPassword   = $null
        $servicePassword = $null
        $argumentString  = $null
    }

    if ($process.ExitCode -eq 0) {
        Write-Success '    Installer reported success (exit code 0).'
    }

    return $process.ExitCode
}

function Get-CachedPostgresSuperuserPassword {
    <#
      Returns the PostgreSQL superuser password collected earlier in this
      run, prompting (via the shared Read-PostgresSuperuserPassword) and
      caching it only if nothing has been collected yet. The single
      mechanism by which every phase in the same setup.ps1 invocation
      reuses one credential instead of re-prompting - closes the "the
      password doesn't survive past Phase 2A/2B" gap identified in the
      database/environment workflow assessment (Part E). Phase 2A,
      Phase 2B, and the database stage all call this instead of
      Read-PostgresSuperuserPassword directly.
    #>
    if (-not $Script:PostgresSuperuserPassword) {
        $Script:PostgresSuperuserPassword = Read-PostgresSuperuserPassword
    }
    return $Script:PostgresSuperuserPassword
}

# ---------------------------------------------------------------------------
# Existing PostgreSQL reuse
# ---------------------------------------------------------------------------

function Read-ExistingPostgresChoice {
    <#
      Displays the existing-installation summary (version, service
      status, host, port) and asks whether to reuse it or install a
      fresh instance alongside it. Bare Enter defaults to "Reuse" - the
      recommended option per the installer's own design goals (avoid
      forcing an operator to give up a perfectly usable PostgreSQL
      instance just because setup.ps1 doesn't know about it yet).
    #>
    param(
        [Parameter(Mandatory)][PSCustomObject]$Existing,
        [Parameter(Mandatory)]$DisplayPort
    )

    Write-Host ''
    Write-Host 'An existing PostgreSQL installation was detected.'
    Write-Host ''
    Write-Host 'Version:'
    Write-Host $Existing.Version
    Write-Host ''
    Write-Host 'Service status:'
    Write-Host $Existing.ServiceStatus
    Write-Host ''
    Write-Host 'Host:'
    Write-Host $Script:PostgresHost
    Write-Host ''
    Write-Host 'Port:'
    Write-Host $DisplayPort
    Write-Host ''
    Write-Host '1) Reuse the existing PostgreSQL installation (recommended)'
    Write-Host '2) Install a new PostgreSQL instance'
    Write-Host ''

    while ($true) {
        $choice = Read-Host -Prompt 'Choose an option [1]'
        if ([string]::IsNullOrWhiteSpace($choice)) { $choice = '1' }

        switch ($choice.Trim()) {
            '1' { return 'Reuse' }
            '2' { return 'InstallNew' }
        }
        Write-Host "'$choice' is not a valid option." -ForegroundColor Yellow
    }
}

function Get-DeltaUpgradeDatabaseUrlComponents {
    <#
      Returns the parsed DATABASE_URL (ConvertFrom-DatabaseUrl, lib\
      DeltaInstaller.Common.ps1) from the DELTA deployment's EXISTING
      .env - but only when this run is a genuine Upgrade of a real prior
      deployment, never for a Fresh Installation. $null in every other
      case, which every caller here treats as "fall back to the normal,
      fully-interactive behavior" - never a reason to stop the installer.

      Two conditions, both required:

        1. $Script:DeltaDeploymentLifecycle -eq 'Upgrade'. Excludes
           'Recreate' and 'Fresh' - both explicit operator choices to
           NOT carry old configuration forward, even though 'Recreate'
           technically still has its old .env sitting on disk at the
           point this is called (New-DeltaEnvironmentFile's own backup+
           regenerate for that choice hasn't run yet) and 'Fresh' just
           moved theirs out of the way via Backup-ExistingDeltaDeployment.
           Reusing old credentials/database name is exactly what those
           two choices are asking NOT to happen.

        2. .env actually exists on disk at $Script:DeltaRuntimeRoot.
           Required IN ADDITION to check 1, not redundant with it:
           $Script:DeltaDeploymentLifecycle defaults to 'Upgrade' and
           stays there UNTOUCHED whenever Resolve-ExistingDeltaDeployment
           finds nothing at all at $Script:DeltaRuntimeRoot (see that
           function's own header) - a genuinely Fresh Installation never
           explicitly sets it to anything else, so the lifecycle flag
           ALONE cannot tell "nothing ever existed here" apart from "the
           operator explicitly chose to upgrade a real deployment". Only
           an .env that's actually, physically present proves the latter.

      Called independently (and cheaply - a file read plus a string
      parse, no live network/database call) from both Resolve-
      ExistingPostgresCredentials (password reuse) and Complete-
      DatabaseSetup (database name default) rather than computed once
      and cached in a new $Script: variable - no new persistent or
      cross-call state needed for something this cheap to just
      recompute.
    #>
    if ($Script:DeltaDeploymentLifecycle -ne 'Upgrade') {
        return $null
    }

    $envPath = Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath '.env'
    if (-not (Test-Path -LiteralPath $envPath)) {
        return $null
    }

    $databaseUrl = Get-EnvFileValue -Path $envPath -Key 'DATABASE_URL'
    return ConvertFrom-DatabaseUrl -DatabaseUrl $databaseUrl
}

function Resolve-ExistingPostgresCredentials {
    <#
      Prompts for and validates the superuser password when reusing an
      already-installed, already-running PostgreSQL instance - unlike a
      fresh install (where this script itself just set the password and
      therefore already knows it's correct), a reused instance's
      password is only an operator-supplied guess until it's actually
      checked against the live server via Test-PostgresCredentials.

      A failed check does not abort the installer: it offers to retry,
      to reset the password outright (Reset-PostgresSuperuserPassword),
      or to cancel - see the Authentication Failure Workflow in this
      feature's design notes. On success, caches the validated password
      into $Script:PostgresSuperuserPassword so every later phase
      (Get-CachedPostgresSuperuserPassword) reuses it without
      re-prompting or re-validating.

      Confirmed root cause of a real bug: this used to print a fixed
      "Authentication failed." message for ANY failure, including a
      wrong port (connection refused) - which misled the operator into
      choosing "Reset the PostgreSQL superuser password" for a problem a
      password reset could never fix, and which then failed the same
      way for the same reason. The actual psql error is now classified
      (Get-PostgresConnectionFailureReason) and shown instead, so a wrong
      port, a wrong password, and a missing database are no longer
      indistinguishable to the operator.

      Upgrade reuse: before ever prompting, tries the password already
      recorded in the existing DELTA .env's own DATABASE_URL (Get-
      DeltaUpgradeDatabaseUrlComponents - Upgrade lifecycle only, never
      Fresh Installation, see that function's own header for exactly
      what makes that distinction real) against this exact host/port/
      superuser, live, via the same Test-PostgresCredentials check the
      interactive prompt below uses. Only ever accepted on a genuine
      successful authentication - never merely because .env said so -
      so a stale or hand-edited password still falls straight through to
      the normal prompt, exactly as if nothing had been tried at all.
    #>
    param([Parameter(Mandatory)][PSCustomObject]$Existing)

    $existingUrlComponents = Get-DeltaUpgradeDatabaseUrlComponents
    if ($existingUrlComponents) {
        Write-Step 'Reading database configuration from .env...'
        Write-Detail 'Existing DATABASE_URL detected.'

        Write-Step "Checking whether the existing DELTA configuration's PostgreSQL credentials still work..."
        $existingCheck = Test-PostgresCredentials -PostgresHost $Script:PostgresHost -Port $Script:PostgresPort `
            -Username $Script:PostgresSuperuser -Password $existingUrlComponents.Password

        if ($existingCheck.Success) {
            Write-Success '    Authentication succeeded.'
            Write-Detail 'Reusing the existing PostgreSQL credentials.'
            $Script:PostgresSuperuserPassword = $existingUrlComponents.Password
            return
        }

        Write-Detail 'The stored credentials are no longer valid - prompting for the current password.'
    }

    while ($true) {
        $password = Read-Host -Prompt 'Enter the PostgreSQL superuser password' -AsSecureString
        Write-Step 'Validating credentials...'
        $check = Test-PostgresCredentials -PostgresHost $Script:PostgresHost -Port $Script:PostgresPort `
            -Username $Script:PostgresSuperuser -Password $password

        if ($check.Success) {
            Write-Success '    Authentication succeeded.'
            $Script:PostgresSuperuserPassword = $password
            return
        }

        $failureReason = Get-PostgresConnectionFailureReason -ErrorMessage $check.ErrorMessage

        $retryPassword = $false
        while (-not $retryPassword) {
            Write-Host ''
            Write-Host "Connection failed: $failureReason" -ForegroundColor Red
            Write-Host ''
            Write-Host '1) Try again'
            Write-Host '2) Reset the PostgreSQL superuser password'
            Write-Host '3) Cancel installation'
            Write-Host ''
            $choice = Read-Host -Prompt 'Choose an option [1]'
            if ([string]::IsNullOrWhiteSpace($choice)) { $choice = '1' }

            switch ($choice.Trim()) {
                '1' {
                    $retryPassword = $true
                }
                '2' {
                    $resetPassword = Reset-PostgresSuperuserPassword -Existing $Existing `
                        -PostgresHost $Script:PostgresHost -Port $Script:PostgresPort -Username $Script:PostgresSuperuser
                    if ($resetPassword) {
                        $Script:PostgresSuperuserPassword = $resetPassword
                        return
                    }
                    # Declined the confirmation warning - re-show this same menu.
                }
                '3' {
                    Stop-Setup 'Installation canceled by user.'
                }
                default {
                    Write-Host "'$choice' is not a valid option." -ForegroundColor Yellow
                }
            }
        }
        # $retryPassword -eq $true falls through to the outer loop, which
        # re-prompts for the password from the top.
    }
}

# ---------------------------------------------------------------------------
# Phase 2A entry point
# ---------------------------------------------------------------------------

function Install-PostgreSql {
    <#
      Phase 2A of the DELTA installer: PostgreSQL server only. Idempotent:
      if a PostgreSQL installation matching the required MAJOR version is
      already present and running, the operator is offered a choice
      (Read-ExistingPostgresChoice) between reusing it and installing a
      fresh instance alongside it - see Resolve-ExistingPostgresCredentials
      for what "reuse" actually validates before the rest of the
      installer proceeds.

      Deliberately matches on major version only, not exact version, unlike
      Install-NodeJs's exact-match rule - DELTA's schema is minor-version
      tolerant within PostgreSQL 16.x (docs/04-database.md), so requiring
      an exact patch match would force needless reinstalls on every routine
      PostgreSQL security update.

      Does NOT install PostGIS or initialize DELTA's database - those are
      separate phases (2B, the database stage below).
    #>

    Show-Section -Title 'Phase 2A - PostgreSQL'
    Write-Step 'Checking for an existing PostgreSQL installation...'
    $existing = Find-PostgresInstallation

    if ($existing.Found) {
        if ($existing.MajorVersion -eq $Script:RequiredPostgresMajorVersion) {
            if ($existing.ServiceStatus -eq 'Running') {
                $displayPort = Resolve-ExistingPostgresPort -Existing $existing

                $decision = Read-ExistingPostgresChoice -Existing $existing -DisplayPort $displayPort

                if ($decision -eq 'Reuse') {
                    $Script:PostgresPort = $displayPort
                    Resolve-ExistingPostgresCredentials -Existing $existing
                    $Script:PostgresReuseMode = $true

                    Write-Host ''
                    Show-Success 'Reusing the existing PostgreSQL installation.'
                    return
                }

                Write-Detail 'Proceeding with a new PostgreSQL installation alongside the existing one.'
            }
            elseif ($existing.ServiceName) {
                Show-ComponentStatus -Name 'PostgreSQL' -Fields ([ordered]@{
                    'Version' = $existing.Version
                    'Status'  = 'Already installed'
                }) -Message @('Skipping installation.')
                return
            }
            else {
                # psql.exe/postgres.exe were found, but no postgresql* Windows
                # service is registered at all - not a stopped service, no
                # service exists to start. Reproduced directly: EDB's own
                # installer can leave a fully populated bin\/lib\/share\ tree
                # behind with no data\ directory and no service if a prior
                # run was interrupted or only partially completed. Treating
                # that as "Already installed" was the exact false positive
                # this addresses - the next phase's psql connection then
                # fails with "connection refused" because nothing is
                # listening. Falling through here (no return) lets the
                # normal installer run below to repair it, same as the
                # "not found" and "different major version" paths already do.
                Show-ComponentStatus -Name 'PostgreSQL' -Fields ([ordered]@{
                    'Version' = $(if ($existing.Version) { $existing.Version } else { '(unknown version)' })
                    'Status'  = 'Incomplete installation (no PostgreSQL service registered)'
                }) -Message @('Proceeding with installation to repair it.')
            }
        }
        else {
            Show-ComponentStatus -Name 'PostgreSQL' -Fields ([ordered]@{
                'Installed' = $(if ($existing.Version) { $existing.Version } else { '(unknown version)' })
                'Required'  = "$($Script:RequiredPostgresMajorVersion).x"
            }) -Message @("A different PostgreSQL major version is installed. PostgreSQL major versions install side by side rather than in place, so PostgreSQL $($Script:RequiredPostgresMajorVersion) will be installed alongside the existing instance.")
        }
    }
    else {
        Write-Detail 'PostgreSQL was not found on this system.'
    }

    Write-Host ''
    $superuserPassword = Get-CachedPostgresSuperuserPassword
    $installerPath = Get-PostgresInstaller -DestinationDirectory $Script:InstallersDirectory

    # Resolved once, before any install attempt (previously inside
    # Install-PostgresServer) - a retry must reuse the port the operator
    # already settled on, never re-run the interactive port-conflict
    # prompt mid-recovery. Behavior-neutral on the common path: a free
    # 5432 still resolves silently. Updates the script-scoped value
    # itself so the --serverport argument and every later phase building
    # a connection string see whatever port was actually selected.
    $Script:PostgresPort = Resolve-PostgresPort

    # Pre-install snapshot for the bounded-retry cleanup safety rules
    # below: retry cleanup may only ever remove artifacts the CURRENT
    # failed attempt created. Anything at the target prefix/data
    # directory/service name that existed before this setup run - a
    # reused instance, a different-major-version install at another
    # prefix, even an incomplete tree left by some EARLIER interrupted
    # run (the repair path above) - is never this run's to delete.
    $pgPrefixExistedBeforeSetup  = Test-Path -LiteralPath $Script:PostgresInstallPrefix
    $pgDataDirExistedBeforeSetup = Test-Path -LiteralPath $Script:PostgresDataDirectory
    $pgServiceExistedBeforeSetup = [bool](Get-Service -Name $Script:PostgresServiceName -ErrorAction SilentlyContinue)

    Invoke-DeltaComponentInstallWithRetry -ComponentName 'PostgreSQL' `
        -FailureLogHint "Logs: $(Join-Path -Path $Script:WorkingDirectory -ChildPath 'postgres-install.log') (attempt 1), $(Join-Path -Path $Script:WorkingDirectory -ChildPath 'postgres-install-attempt2.log') (attempt 2)." `
        -InstallAction {
            param($Attempt)
            Install-PostgresServer -InstallerPath $installerPath -SuperuserPassword $superuserPassword -Attempt $Attempt
        } `
        -TestComponentUsable {
            # The same requirements the phase validation below enforces:
            # psql.exe and postgres.exe present, required major version,
            # and the Windows service registered and Running. An EDB exit
            # code is not trusted in either direction.
            Update-SessionEnvironmentPath
            $checkNow = Find-PostgresInstallation
            return [bool]($checkNow.Found -and $checkNow.PsqlPath -and $checkNow.PostgresExePath -and
                $checkNow.MajorVersion -eq $Script:RequiredPostgresMajorVersion -and
                $checkNow.ServiceName -and $checkNow.ServiceStatus -eq 'Running')
        } `
        -CleanupAction {
            # Targets the observed EDB failure class: non-zero exit during
            # extraction leaving an incomplete install directory with no
            # service and no initialized data directory. Anything beyond
            # that provably-safe shape is left in place - the retry then
            # runs against whatever is there, and the normal validation
            # still decides the outcome.
            $pgServiceExistsNow      = [bool](Get-Service -Name $Script:PostgresServiceName -ErrorAction SilentlyContinue)
            $pgDataDirInitializedNow = Test-Path -LiteralPath (Join-Path -Path $Script:PostgresDataDirectory -ChildPath 'PG_VERSION')

            $safeToClean = Test-PostgresFreshInstallCleanupSafe `
                -InstallPrefixExistedBeforeSetup $pgPrefixExistedBeforeSetup `
                -DataDirectoryExistedBeforeSetup $pgDataDirExistedBeforeSetup `
                -ServiceExistedBeforeSetup $pgServiceExistedBeforeSetup `
                -ServiceExistsNow $pgServiceExistsNow `
                -DataDirectoryInitializedNow $pgDataDirInitializedNow

            if (-not $safeToClean) {
                Write-Detail 'Not a confirmed fresh-install partial failure (a pre-existing installation, a registered service, or an initialized data directory is present) - nothing will be removed.'
                return
            }

            foreach ($partialPath in @($Script:PostgresDataDirectory, $Script:PostgresInstallPrefix)) {
                if (Test-Path -LiteralPath $partialPath) {
                    Write-Detail "Removing the incomplete directory created by the failed attempt: $partialPath"
                    try {
                        Remove-Item -LiteralPath $partialPath -Recurse -Force -ErrorAction Stop
                    }
                    catch {
                        Write-Detail "Could not remove it completely ($($_.Exception.Message)) - continuing with the retry anyway."
                    }
                }
            }
        }

    Write-Step 'Refreshing environment variables for this session...'
    Update-SessionEnvironmentPath

    Write-Step 'Validating installation...'
    $confirmed = Find-PostgresInstallation

    if (-not $confirmed.Found -or -not $confirmed.PsqlPath) {
        Stop-Setup 'PostgreSQL installation appeared to succeed, but psql.exe could not be located afterward.'
    }
    if ($confirmed.MajorVersion -ne $Script:RequiredPostgresMajorVersion) {
        Stop-Setup "Version mismatch after installation. Expected major version $($Script:RequiredPostgresMajorVersion).x but found $(if ($confirmed.Version) { $confirmed.Version } else { 'no reported version' })."
    }
    if (-not $confirmed.PostgresExePath) {
        Stop-Setup 'postgres.exe was not found alongside psql.exe after installation.'
    }
    if (-not $confirmed.ServiceName) {
        Stop-Setup 'No PostgreSQL Windows service was found after installation.'
    }
    if ($confirmed.ServiceStatus -ne 'Running') {
        Stop-Setup "The PostgreSQL service ('$($confirmed.ServiceName)') exists but is not running (status: $($confirmed.ServiceStatus))."
    }

    Write-Host ''
    Show-Success 'PostgreSQL successfully installed.'
    Write-Host ''
    Write-Host "Version : $($confirmed.Version)"
    Write-Host "Service : $($confirmed.ServiceStatus)"
    Write-Host 'psql    : Available'
}

# ---------------------------------------------------------------------------
# PostGIS detection and validation
# ---------------------------------------------------------------------------

function Get-PostGISFailureReason {
    <#
      Classifies why Test-PostGISAvailable's psql invocation didn't
      confirm PostGIS as available, into one of a small set of short,
      stable category labels - diagnostic-only, purely for the log.
      Never called by anything that changes behavior based on the
      result; it only makes the existing pass/fail outcome easier to
      read in the installer's own output. Mirrors the classification
      approach Get-PostgresConnectionFailureReason
      (lib\DeltaInstaller.Common.ps1) already uses for the credential-
      validation path - full-sentence explanations there, short category
      labels here - and adds an "Extension missing" category specific to
      this function's own CREATE EXTENSION postgis call.
    #>
    param(
        [Parameter(Mandatory)][int]$ExitCode,
        [AllowEmptyString()][string]$OutputText
    )

    if ($ExitCode -eq 0) {
        # psql itself reported success (exit 0) but the expected POSTGIS=
        # marker wasn't found in its output - not one of the normal,
        # anticipated failure shapes below.
        return 'Unexpected PostgreSQL error'
    }
    if ([string]::IsNullOrWhiteSpace($OutputText)) {
        return 'Unknown'
    }
    if ($OutputText -match '(?i)connection refused') {
        return 'Connection refused'
    }
    if ($OutputText -match '(?i)(timed out|timeout expired)') {
        return 'Connection timeout'
    }
    if ($OutputText -match '(?i)authentication failed') {
        return 'Authentication failure'
    }
    if ($OutputText -match 'database "[^"]*" does not exist') {
        return 'Database not found'
    }
    if ($OutputText -match '(?i)(extension "postgis" is not available|could not open extension control file)') {
        return 'Extension missing'
    }
    if ($OutputText -match '(?i)error:') {
        return 'Unexpected PostgreSQL error'
    }
    return 'Unknown'
}

function Test-PostGISAvailable {
    <#
      The functional definition of "PostGIS is installed" for this phase:
      CREATE EXTENSION IF NOT EXISTS postgis; followed by
      SELECT PostGIS_Full_Version(); against the instance's default
      postgres database, via psql, non-interactively. Deliberately the
      same function serves as both the idempotency check (called before
      installing anything) and the post-install validation (called
      after) - for PostGIS, "installed" only means something if it's
      actually usable, so there's no weaker file-existence signal worth
      trusting on its own. See docs/08-development-roadmap.md Phase 2B.

      Diagnostic logging (connection parameters, the exact psql command,
      exit code, stdout, stderr, and - on failure - a classified reason
      via Get-PostGISFailureReason) is unconditional, on every call,
      success or failure alike - added specifically so a future
      integration failure at either call site (the pre-install
      idempotency check or the post-install validation, Install-PostGIS
      above) leaves a complete, unambiguous record in the installer's
      own log instead of needing to be reconstructed after the fact.
      This is observability only: nothing below changes what this
      function returns or how any caller behaves - $output/$exitCode are
      captured exactly as before, and $stdoutLines/$stderrLines are
      derived from that same already-captured data purely for logging
      (PowerShell tags 2>&1-merged native stderr lines as ErrorRecord
      objects, which is what makes them separable from stdout after the
      fact without capturing the two streams differently).
    #>
    param(
        [Parameter(Mandatory)][string]$PsqlPath,
        [Parameter(Mandatory)][SecureString]$SuperuserPassword
    )

    Write-Detail 'Connection:'
    Write-Detail "  Host: $Script:PostgresHost"
    Write-Detail "  Port: $Script:PostgresPort"
    Write-Detail '  Database: postgres'
    Write-Detail "  Username: $Script:PostgresSuperuser"
    Write-Host ''

    $commandDisplay = "$PsqlPath -U $Script:PostgresSuperuser -h $Script:PostgresHost -p $Script:PostgresPort -d postgres --set ON_ERROR_STOP=on --tuples-only --no-align -c `"CREATE EXTENSION IF NOT EXISTS postgis;`" -c `"SELECT PostGIS_Full_Version();`""
    Write-Detail "Command: $commandDisplay"
    Write-Detail 'Password: supplied via PGPASSWORD environment variable (not shown, not part of the command line)'

    $plainPassword = ConvertTo-PlainText -SecureString $SuperuserPassword
    $previousPgPassword = $env:PGPASSWORD
    # psql writes routine NOTICE-level messages to stderr (e.g. "extension
    # postgis already exists, skipping" on every idempotent re-run) - under
    # this script's global $ErrorActionPreference = 'Stop', capturing
    # native stderr via 2>&1 would otherwise turn that routine notice into
    # a terminating error. Scope EAP down to 'Continue' for just this call
    # so the text is still captured (useful on real failures too) without
    # crashing the idempotency check on the common, expected path.
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $env:PGPASSWORD = $plainPassword
        $output = & $PsqlPath -U $Script:PostgresSuperuser -h $Script:PostgresHost -p $Script:PostgresPort -d 'postgres' `
            --set ON_ERROR_STOP=on --tuples-only --no-align `
            -c 'CREATE EXTENSION IF NOT EXISTS postgis;' `
            -c 'SELECT PostGIS_Full_Version();' 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
        if ($null -eq $previousPgPassword) {
            Remove-Item -Path Env:\PGPASSWORD -ErrorAction SilentlyContinue
        }
        else {
            $env:PGPASSWORD = $previousPgPassword
        }
        $plainPassword = $null
    }

    # Derived purely for logging - see this function's own header. Native
    # stderr lines merged via 2>&1 arrive as ErrorRecord objects; plain
    # stdout lines arrive as strings. $output/$exitCode themselves (used
    # by every check below) are untouched by this.
    $stdoutLines = @($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] })
    $stderrLines = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() })

    Write-Detail "Exit code: $exitCode"
    Write-Detail "Stdout: $(if ($stdoutLines.Count -gt 0) { ($stdoutLines -join ' | ') } else { '(empty)' })"
    Write-Detail "Stderr: $(if ($stderrLines.Count -gt 0) { ($stderrLines -join ' | ') } else { '(empty)' })"

    $outputText = ($output | Out-String).Trim()
    if ($exitCode -ne 0) {
        $failureReason = Get-PostGISFailureReason -ExitCode $exitCode -OutputText $outputText
        Write-Detail "Failure reason: $failureReason"
        return [PSCustomObject]@{ Available = $false; VersionString = $null; ErrorMessage = $outputText; FailureReason = $failureReason }
    }

    $versionLine = $output | Where-Object { $_ -match 'POSTGIS=' } | Select-Object -First 1
    if (-not $versionLine) {
        $failureReason = Get-PostGISFailureReason -ExitCode $exitCode -OutputText $outputText
        Write-Detail "Failure reason: $failureReason"
        return [PSCustomObject]@{ Available = $false; VersionString = $null; ErrorMessage = $outputText; FailureReason = $failureReason }
    }

    return [PSCustomObject]@{ Available = $true; VersionString = $versionLine.Trim(); ErrorMessage = $null; FailureReason = $null }
}

# ---------------------------------------------------------------------------
# PostGIS download
# ---------------------------------------------------------------------------

function Get-PostGISInstaller {
    <#
      Returns a cached PostGIS bundle installer from $DestinationDirectory
      if one is already present, downloading it only when missing - same
      caching contract as Get-NodeInstaller/Get-PostgresInstaller. The
      bundle is versioned per PostgreSQL major version; see
      $Script:PostGISDownloadUrl above.
    #>
    param([Parameter(Mandatory)][string]$DestinationDirectory)

    if (-not (Test-Path -Path $DestinationDirectory)) {
        New-Item -Path $DestinationDirectory -ItemType Directory -Force | Out-Null
    }

    $installerPath = Join-Path -Path $DestinationDirectory -ChildPath $Script:InstallerConfig.POSTGIS_INSTALLER

    if (Test-Path -Path $installerPath) {
        Write-Step 'Using cached PostGIS installer...'
        Write-Detail "Cache: $installerPath"
        return $installerPath
    }

    # Sibling-cache reuse before downloading - see Get-NodeInstaller above.
    # Unlike Node/PostgreSQL, this component HAS an integrity check, so the
    # reuse path runs that same check (Test-PostGISInstallerIntegrity, below)
    # against the copied file before accepting it - in its -NonFatal form,
    # because a bad neighbouring copy must fall back to a fresh download
    # rather than abort the installation. The unchanged fatal check in
    # Install-PostGIS still runs afterwards either way.
    $reusedPath = Copy-DeltaReusableInstaller -FileName $Script:InstallerConfig.POSTGIS_INSTALLER -DestinationDirectory $DestinationDirectory -Validate {
        param($CandidatePath)
        Test-PostGISInstallerIntegrity -InstallerPath $CandidatePath -NonFatal
    }
    if ($reusedPath) {
        return $reusedPath
    }

    Write-Step "Downloading PostGIS $($Script:RequiredPostGISVersion) installer..."
    Write-Detail "Source: $($Script:PostGISDownloadUrl)"
    Write-Detail "Target: $installerPath"

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $Script:PostGISDownloadUrl -OutFile $installerPath -UseBasicParsing
    }
    catch {
        Stop-Setup "Failed to download the PostGIS installer from $($Script:PostGISDownloadUrl): $($_.Exception.Message)"
    }

    if (-not (Test-Path -Path $installerPath) -or (Get-Item -Path $installerPath).Length -eq 0) {
        Stop-Setup "Download reported success but the installer file is missing or empty: $installerPath"
    }

    Write-Success '    Download complete.'
    return $installerPath
}

function Test-PostGISInstallerIntegrity {
    <#
      Verifies the cached/downloaded installer against the official MD5
      checksum PostGIS publishes alongside each release - unlike the main
      PostgreSQL installer, which publishes none at all (see
      docs/06-deployment-risks.md). Missing checksum file: skipped, not a
      failure (matches requirement: verify "if official checksums are
      available"). A checksum that WAS fetched but doesn't match is
      always fatal - never execute a binary that fails a check that was
      actually performed.

      -NonFatal changes exactly one thing, for exactly one caller: instead of
      stopping setup on a mismatch, the result is RETURNED as $true/$false.
      Get-PostGISInstaller uses it to vet an installer copied out of a
      neighbouring installer directory's cache (Copy-DeltaReusableInstaller,
      lib\DeltaInstaller.Common.ps1), where a mismatch means "don't reuse
      this file, download instead" rather than "abort". The checksum rule
      itself is unchanged - same URL, same comparison, same "a missing
      checksum file is skipped, not a failure" stance - and the fatal
      default path is untouched, including emitting no output value at all,
      so existing callers keep behaving identically.
    #>
    param(
        [Parameter(Mandatory)][string]$InstallerPath,
        [switch]$NonFatal
    )

    Write-Step 'Verifying installer checksum...'

    try {
        $response = Invoke-WebRequest -Uri $Script:PostGISChecksumUrl -UseBasicParsing -ErrorAction Stop
    }
    catch {
        Write-Detail "Checksum file not available at $($Script:PostGISChecksumUrl) - skipping integrity verification."
        if ($NonFatal) { return $true }
        return
    }

    # The .md5 file is served as application/octet-stream, which makes
    # Invoke-WebRequest's .Content a byte[] rather than a string, even with
    # -UseBasicParsing - decode explicitly rather than let -split coerce
    # the byte array into its (wrong) default string representation.
    $rawContent = $response.Content
    if ($rawContent -is [byte[]]) {
        $rawContent = [System.Text.Encoding]::UTF8.GetString($rawContent)
    }

    $expectedHash = (($rawContent -split '\s+') | Where-Object { $_ } | Select-Object -First 1).ToUpperInvariant()
    $actualHash = (Get-FileHash -Path $InstallerPath -Algorithm MD5).Hash.ToUpperInvariant()

    if ($expectedHash -ne $actualHash) {
        if ($NonFatal) {
            Write-Detail "Checksum mismatch for $InstallerPath. Expected $expectedHash but computed $actualHash."
            return $false
        }
        Stop-Setup "PostGIS installer checksum mismatch for $InstallerPath. Expected $expectedHash but computed $actualHash. Delete the cached file and re-run to force a fresh download."
    }

    Write-Success '    Checksum verified.'
    if ($NonFatal) { return $true }
}

# ---------------------------------------------------------------------------
# PostGIS install
# ---------------------------------------------------------------------------

function Install-PostGISBundle {
    <#
      Runs the standalone PostGIS bundle installer's NSIS silent mode
      (/S). A different installer technology from both Install-NodeMsi
      (MSI) and Install-PostgresServer (BitRock/InstallBuilder) - verified
      directly by running it during the Phase 2B review: no window
      appears, and it auto-detects the target PostgreSQL installation via
      registry rather than needing --prefix/--datadir-style arguments.
      Like the PostgreSQL installer, NSIS documents no exit-code table
      beyond "0 = success", so any non-zero code is treated as a failed
      attempt. Runs ONE attempt only and RETURNS the exit code rather
      than stopping setup itself - Install-PostGIS wraps this in
      Invoke-DeltaComponentInstallWithRetry (lib\DeltaInstaller.Common.ps1),
      which owns the bounded one-retry policy and the final failure
      handling.
    #>
    param([Parameter(Mandatory)][string]$InstallerPath)

    if (-not (Test-IsAdministrator)) {
        Stop-Setup 'Administrator privileges are required to install PostGIS. Re-run this script from an elevated PowerShell session.'
    }

    Write-Step 'Installing PostGIS (silent install)...'
    Write-Detail 'This may take several minutes.'

    $process = Start-ProcessWithActivityIndicator -FilePath $InstallerPath -ArgumentList '/S' -ActivityName 'Installing PostGIS'

    if ($process.ExitCode -eq 0) {
        Write-Success '    Installer reported success (exit code 0).'
    }

    return $process.ExitCode
}

# ---------------------------------------------------------------------------
# Phase 2B entry point
# ---------------------------------------------------------------------------

function Install-PostGIS {
    <#
      Phase 2B of the DELTA installer: makes the PostGIS extension usable
      against the PostgreSQL instance installed in Phase 2A. Idempotent:
      if CREATE EXTENSION postgis already succeeds, this returns
      immediately without downloading or installing anything.

      Does NOT create or initialize DELTA's own database - that's
      Phase 2C, kept deliberately separate (see docs/08-development-
      roadmap.md for why 2A/2B/2C are split rather than one phase).
      Validation runs against the instance's default "postgres" database
      only, so this phase stays fully self-contained regardless of
      whether Phase 2C has ever run.
    #>

    Show-Section -Title 'Phase 2B - PostGIS'

    $existing = Find-PostgresInstallation
    if (-not $existing.Found -or -not $existing.PsqlPath) {
        Stop-Setup 'No usable PostgreSQL installation was found. Run Phase 2A (Install-PostgreSql) first.'
    }

    Write-Step 'Checking whether PostGIS is already usable...'
    $superuserPassword = Get-CachedPostgresSuperuserPassword
    $check = Test-PostGISAvailable -PsqlPath $existing.PsqlPath -SuperuserPassword $superuserPassword

    if ($check.Available) {
        Show-ComponentStatus -Name 'PostGIS' -Fields ([ordered]@{
            'Version' = $check.VersionString
            'Status'  = 'Already installed and usable'
        }) -Message @('Skipping installation.')
        return
    }

    Write-Detail 'PostGIS is not yet usable on this instance.'
    Write-Host ''

    $installerPath = Get-PostGISInstaller -DestinationDirectory $Script:InstallersDirectory
    Test-PostGISInstallerIntegrity -InstallerPath $installerPath

    # Reaching this point already proves PostGIS was NOT usable before
    # this run (the Test-PostGISAvailable idempotency check above) - a
    # previously working PostGIS installation never gets here, so nothing
    # a retry does can affect one.
    Invoke-DeltaComponentInstallWithRetry -ComponentName 'PostGIS' `
        -FailureLogHint 'The PostGIS bundle installer writes no log file of its own; the psql validation diagnostics printed above are the primary record for both attempts.' `
        -InstallAction {
            param($Attempt)
            Install-PostGISBundle -InstallerPath $installerPath
        } `
        -TestComponentUsable {
            # The existing functional definition of "installed": psql
            # CREATE EXTENSION IF NOT EXISTS postgis +
            # SELECT PostGIS_Full_Version() actually succeeding.
            return [bool]((Test-PostGISAvailable -PsqlPath $existing.PsqlPath -SuperuserPassword $superuserPassword).Available)
        } `
        -CleanupAction {
            # Deliberately no file cleanup: the bundle's payload lands
            # inside the PostgreSQL installation tree (which may pre-date
            # this setup run), so deleting files there could damage
            # PostgreSQL itself - and the NSIS installer overwrites its
            # own payload on a re-run anyway, making deletion unnecessary
            # for a clean retry.
            Write-Detail 'No file cleanup is performed for PostGIS - the bundle installer safely overwrites its own files on retry.'
        }

    Write-Step 'Validating installation...'
    $confirmed = Test-PostGISAvailable -PsqlPath $existing.PsqlPath -SuperuserPassword $superuserPassword

    if (-not $confirmed.Available) {
        Stop-Setup "PostGIS installation appeared to succeed, but CREATE EXTENSION / PostGIS_Full_Version() still failed ($($confirmed.FailureReason)): $($confirmed.ErrorMessage)"
    }

    Write-Host ''
    Show-Success 'PostGIS successfully installed.'
    Write-Host ''
    Write-Host "Version : $($confirmed.VersionString)"
}

# ---------------------------------------------------------------------------
# DELTA runtime deployment
# ---------------------------------------------------------------------------

function Install-DeltaRuntime {
    <#
      Deploys the dts_shared_binary artifact - shipped inside this
      installer repository at $Script:DeltaRuntimeSourceDirectory - into
      $Script:DeltaRuntimeRoot (the operator-chosen application
      directory resolved by Resolve-DeltaAppRoot, C:\DELTA by default),
      the separate directory DELTA actually runs from. This is a
      deliberate split: the installer repository is installer code only,
      never the running application, so nothing downstream (the .env
      file, the database schema/upgrade SQL, a future Windows Service
      working directory) should ever point back inside the installer
      repository - see lib\DeltaInstaller.Common.ps1 for why the
      *default* is a fixed constant rather than derived from
      $PSScriptRoot, even though the actual value now comes from a
      prompt rather than being fixed itself.

      dts_shared_binary's contents become $Script:DeltaRuntimeRoot's
      contents directly (not nested under a further "dts_shared_binary"
      subfolder) - this matches how the artifact was always documented
      to be used: see docs/00-overview.md and docs/02-windows-
      installation.md, both of which treat "unpack dts_shared_binary" as
      producing the install root itself, not a subfolder of it.

      The *.sh files (init_db.sh, init_website.sh, start.sh,
      upgrade_database.sh) are deliberately excluded - see the runtime
      review in this refactor's validation notes: they cannot execute on
      Windows at all, and init_db.sh/upgrade_database.sh are fully
      replaced by this project's own init_db.ps1/upgrade_database.ps1.
      Everything else (dts_database\, the compiled build\, locales\,
      package.json, the .bat scripts) is still needed and is copied as-is.

      Idempotent by construction: dts_shared_binary never contains an
      "uploads" or "logs" directory, so re-running this (e.g. on a
      repeat setup.ps1 invocation) only ever overwrites files that also
      exist in the source artifact - it never touches runtime-generated
      state that may already exist in the target directory.

      dts_shared_binary IS confirmed to ship its own .env (a development
      example, committed upstream for local dev use - not this
      installer's deployment config) - a false assumption in an earlier
      version of this comment. That file is deliberately stripped from
      $Script:DeltaRuntimeRoot immediately after the copy below, the
      same way *.sh files already are: the runtime artifact is
      application code only and must never determine or override
      deployment configuration. <installer root>\.env.example
      ($Script:EnvTemplatePath) is the only template New-
      DeltaEnvironmentFile is ever meant to read - without this
      stripping step, that artifact-shipped .env would already exist at
      the target by the time New-DeltaEnvironmentFile runs (this
      function always runs first), so its own "does .env already exist"
      check would find it and preserve it instead of ever generating
      from the real template - confirmed as the actual root cause of a
      real reported bug.
    #>

    Show-Section -Title 'DELTA Runtime Deployment'

    if (-not (Test-Path -LiteralPath $Script:DeltaRuntimeSourceDirectory)) {
        Stop-Setup "DELTA artifact source not found: $($Script:DeltaRuntimeSourceDirectory)"
    }

    if (-not (Test-Path -LiteralPath $Script:DeltaRuntimeRoot)) {
        if (-not (Test-IsAdministrator)) {
            Stop-Setup "Administrator privileges are required to create $($Script:DeltaRuntimeRoot). Re-run this script from an elevated PowerShell session."
        }
        New-Item -Path $Script:DeltaRuntimeRoot -ItemType Directory -Force | Out-Null
    }

    Write-Step "Deploying DELTA runtime to $($Script:DeltaRuntimeRoot)..."

    # From the first file copied on, the deployment counts as changed for
    # recovery purposes (Invoke-DeltaFailureRecovery), partial copy included.
    if ($Script:DeltaDeploymentState) { $Script:DeltaDeploymentState.FilesReplaced = $true }

    # dts_shared_binary ships its own .env (application code's local-dev
    # example, not this installer's deployment config) - Copy-Item -Force
    # below would otherwise silently overwrite an operator's real,
    # already-generated .env with it (Force means "overwrite whatever's
    # already at the destination"), on every single re-run, not just a
    # fresh install. Moved aside first, and restored exactly afterward,
    # so the copy has nothing of the operator's to clobber at that path
    # in the first place - the runtime artifact must never determine or
    # override deployment configuration, fresh install or upgrade alike.
    $envTargetPath = Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath '.env'
    $preservedEnvPath = $null
    if (Test-Path -LiteralPath $envTargetPath) {
        $preservedEnvPath = Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath '.env.installer-preserved-tmp'
        Move-Item -LiteralPath $envTargetPath -Destination $preservedEnvPath -Force
    }

    Copy-Item -Path (Join-Path -Path $Script:DeltaRuntimeSourceDirectory -ChildPath '*') `
        -Destination $Script:DeltaRuntimeRoot -Recurse -Force

    Get-ChildItem -Path $Script:DeltaRuntimeRoot -Filter '*.sh' -Recurse -File |
        Remove-Item -Force

    # Whatever the copy just placed at these names is runtime-artifact
    # content (dts_shared_binary's own .env, and .env.example in case a
    # future release ships one) - never a legitimate deployment config,
    # so it's removed unconditionally. The operator's real .env, if any,
    # was already moved safely out of the way above and is restored next.
    foreach ($strayEnvFile in @('.env', '.env.example')) {
        $strayEnvPath = Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath $strayEnvFile
        if (Test-Path -LiteralPath $strayEnvPath) {
            Remove-Item -LiteralPath $strayEnvPath -Force
        }
    }

    if ($preservedEnvPath) {
        Move-Item -LiteralPath $preservedEnvPath -Destination $envTargetPath -Force
    }

    $schemaFile = Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath 'dts_database\dts_db_schema.sql'
    if (-not (Test-Path -LiteralPath $schemaFile)) {
        Stop-Setup "DELTA runtime deployment appeared to succeed, but the schema file was not found afterward: $schemaFile"
    }

    Write-Success '    DELTA runtime deployed.'
    Write-Detail "Location: $($Script:DeltaRuntimeRoot)"
}

# ---------------------------------------------------------------------------
# DELTA runtime directories
# ---------------------------------------------------------------------------

function New-DeltaRuntimeDirectory {
    <#
      Creates $DirectoryPath if it doesn't already exist - idempotent by
      construction (Test-Path guard), so a repeat setup.ps1 run never
      fails or resets anything just because uploads/logs already exist
      and already have real content in them from a previous run.
    #>
    param([Parameter(Mandatory)][string]$DirectoryPath)

    if (Test-Path -LiteralPath $DirectoryPath) {
        Write-Detail "Already exists: $DirectoryPath"
        return
    }

    New-Item -Path $DirectoryPath -ItemType Directory -Force | Out-Null
    Write-Detail "Created: $DirectoryPath"
}

function Grant-DeltaRuntimeDirectoryPermission {
    <#
      Grants Modify permission on $DirectoryPath, inherited to child
      files and folders ((OI)(CI) - Object Inherit, Container Inherit),
      to the account that will actually execute the DELTA Node.js
      runtime. Phase 5 (Windows Service) doesn't exist yet, so there is
      no dedicated service account configured anywhere in this installer
      today - per this feature's own design goal (never hardcode a
      specific account like Administrator), permissions are granted to
      whichever account is actually running this installer right now
      (WindowsIdentity.GetCurrent()), which is also the account that
      Start-DeltaRuntimeForValidation later starts DELTA as for this
      validation phase. Revisit once Phase 5 introduces an actual
      dedicated service account to grant this to instead - see docs/08
      for the open item.

      /T re-applies recursively to anything already inside the
      directory (a no-op on a freshly created empty one, but keeps this
      correct if ever re-run against a directory that already has real
      uploads/log files in it) and /C continues past any individual
      file-level error rather than aborting the whole grant - the
      overall exit code is still checked afterward.
    #>
    param([Parameter(Mandatory)][string]$DirectoryPath)

    $account = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

    Write-Detail "Granting Modify permission to '$account' on $DirectoryPath (inherited to child items)..."
    $output = & icacls.exe $DirectoryPath /grant "${account}:(OI)(CI)M" /T /C 2>&1
    if ($LASTEXITCODE -ne 0) {
        Stop-Setup "Failed to grant permissions on $DirectoryPath for '$account': $(($output | Out-String).Trim())"
    }
}

function Test-DeltaRuntimeDirectoryWritable {
    <#
      Proves $DirectoryPath is actually writable by creating a real
      temporary file, writing to it, reading the content back, then
      deleting it - a functional check, not an ACL inspection, so a
      permission problem is caught here, during installation, rather
      than during the application's first upload or log write. Throws
      via Stop-Setup with a clear, specific message identifying exactly
      which directory failed, per this feature's own requirement.
    #>
    param([Parameter(Mandatory)][string]$DirectoryPath)

    $testFilePath = Join-Path -Path $DirectoryPath -ChildPath ".delta-write-test-$([guid]::NewGuid().ToString('N')).tmp"
    $testContent = 'delta-installer-write-check'

    try {
        Set-Content -LiteralPath $testFilePath -Value $testContent -ErrorAction Stop
        $readBack = Get-Content -LiteralPath $testFilePath -ErrorAction Stop
        if (($readBack | Select-Object -First 1) -ne $testContent) {
            Stop-Setup "Write validation failed for $DirectoryPath - a test file was created but its content could not be read back correctly."
        }
    }
    catch {
        Stop-Setup "Directory is not writable: $DirectoryPath. $($_.Exception.Message)"
    }
    finally {
        Remove-Item -LiteralPath $testFilePath -Force -ErrorAction SilentlyContinue
    }
}

function Initialize-DeltaRuntimeDirectories {
    <#
      Creates the runtime-writable directories the application resolves
      relative to its own working directory at runtime - uploads/ and
      logs/, confirmed by source code audit (the application never
      assumes a fixed C:\DELTA path; it resolves everything from
      process.cwd(), which is $Script:DeltaRuntimeRoot regardless of
      what the operator chose it to be). Grants write access to the
      account that will run it, then proves that access actually works
      before installation is considered complete, rather than
      discovering a permissions problem at the first real upload or log
      write.

      Deliberately does NOT create a "public" directory - see docs/01
      (Static asset serving) for why the application doesn't need one;
      the same source audit that identified uploads/logs/translations/
      markdown content as cwd-relative did not identify any requirement
      for one.
    #>
    Show-Section -Title 'DELTA Runtime Directories'

    $directories = @(
        (Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath 'uploads'),
        (Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath 'logs')
    )

    foreach ($directory in $directories) {
        Write-Step "Preparing $directory..."
        New-DeltaRuntimeDirectory -DirectoryPath $directory
        Grant-DeltaRuntimeDirectoryPermission -DirectoryPath $directory
        Test-DeltaRuntimeDirectoryWritable -DirectoryPath $directory
        Write-Success "    Ready and writable: $directory"
    }
}

# ---------------------------------------------------------------------------
# DELTA database + environment
# ---------------------------------------------------------------------------

function Read-DeltaDatabaseName {
    <#
      Prompts for the DELTA database name, defaulting to $DefaultName on
      a bare Enter - same prompt-with-suggested-default shape as
      Resolve-PostgresPort.

      The DefaultName parameter is used only during the Fresh Installation
      workflow, where no existing DELTA configuration exists yet and the
      installer must ask which database should be created. The default
      suggestion is "delta_db" ($Script:DefaultDeltaDatabaseName).

      During an Update, the installer never prompts for the database name.
      Instead, it uses the database extracted from the existing
      DATABASE_URL, which is treated as the authoritative configuration -
      Complete-DatabaseSetup skips this function entirely in that case
      (Get-DeltaUpgradeDatabaseUrlComponents non-$null), so this function
      itself has no Update-path behavior to document beyond "never
      called."
    #>
    param([string]$DefaultName = $Script:DefaultDeltaDatabaseName)

    $entered = Read-Host -Prompt "Enter the DELTA database name [$DefaultName]"
    if ([string]::IsNullOrWhiteSpace($entered)) {
        return $DefaultName
    }
    return $entered.Trim()
}

function Resolve-DeltaEnvironmentTemplatePath {
    <#
      The priority order for which template New-DeltaEnvironmentFile
      reads when it needs to generate .env from scratch:

        1. <installer root>\.env.example ($Script:EnvTemplatePath) -
           the authoritative deployment template, always preferred when
           present.
        2. <dts_shared_binary source>\.env
           ($Script:DeltaRuntimeSourceDirectory\.env) - fallback only,
           for dts_shared_binary being used entirely outside this
           Windows installer (no .env.example shipped alongside it at
           all). This is the installer repository's own copy of the
           artifact, not the deployed copy under $Script:DeltaRuntimeRoot
           - Install-DeltaRuntime deliberately strips the runtime
           artifact's .env from the deployed copy on every run (see its
           own header) precisely so the runtime artifact can never
           silently determine deployment configuration there; this
           fallback is a distinct, explicit, last-resort case, not a
           reversal of that.

      Returns a PSCustomObject with Path and IsFallback, or stops the
      installer outright (Stop-Setup) with both checked paths named if
      neither template exists - never a silent, ambiguous default.
    #>
    if (Test-Path -LiteralPath $Script:EnvTemplatePath) {
        return [PSCustomObject]@{ Path = $Script:EnvTemplatePath; IsFallback = $false }
    }

    $fallbackTemplatePath = Join-Path -Path $Script:DeltaRuntimeSourceDirectory -ChildPath '.env'
    if (Test-Path -LiteralPath $fallbackTemplatePath) {
        return [PSCustomObject]@{ Path = $fallbackTemplatePath; IsFallback = $true }
    }

    Stop-Setup "No configuration template could be found. Checked the installer template ($($Script:EnvTemplatePath)) and the runtime artifact fallback ($fallbackTemplatePath). Cannot generate the environment file."
}

# Backup-DeltaEnvironmentFile now lives in lib\DeltaInstaller.Common.ps1
# (dot-sourced above) - promoted there alongside Update-ManagedEnvironmentLines
# once setup-nginx.ps1/setup-iis.ps1 needed the identical "back up before
# writing PUBLIC_URL" behavior this file's own New-DeltaEnvironmentFile/
# Update-DeltaApplicationPortEnvironment already relied on, rather than
# either script growing its own copy.

function New-DeltaEnvironmentFile {
    <#
      Generates <AppRoot>\.env (the deployed runtime directory - see
      Install-DeltaRuntime) from a template - resolved by Resolve-
      DeltaEnvironmentTemplatePath, .env.example preferred, the runtime
      artifact's own .env as a last-resort fallback, see that function's
      own header - or updates it in place if a .env already exists
      there, or, when -ForceRegenerateFromTemplate is set (Resolve-
      ExistingDeltaDeployment's "Recreate" lifecycle choice), always
      regenerates from that resolved template even though a .env
      already exists. An existing .env is always backed up (timestamped
      copy) before any write, in every one of those cases.

      Architecture: .env.example is the single source of truth for the
      application's default configuration - EMAIL_TRANSPORT, SMTP_*,
      SSO_*, AUTHENTICATION_SUPPORTED, SUPPORT_URL, SESSION_SECRET,
      every current and future default the application ships with. This
      installer's own job is narrower than "generate .env": it only ever
      overwrites the specific, named variables IT is actually
      responsible for supplying - $Script:DeltaManagedEnvironmentValues,
      built below from values this run collected or determined (right
      now: just DATABASE_URL, from the PostgreSQL connection info this
      script resolved). Every other line - regardless of what it is, or
      whether a future .env.example adds entirely new variables this
      installer has never heard of - passes through completely
      unmodified. That's what keeps .env.example authoritative for
      defaults: a new default added there shows up correctly in the
      next fresh install without this function needing to change at
      all, and this installer can never silently overwrite an
      application setting (feature flags, auth config, logging
      behavior, security settings, anything) it was never asked to
      manage.

      Adding a future installer-managed value means adding one more key
      to $managedValues below - never a new bespoke match/replace branch
      - since Update-ManagedEnvironmentLines already applies to every
      entry in that table generically. PORT itself deliberately did NOT
      end up here: its default (3000) is a plain, static line in
      .env.example now, like PUBLIC_URL or SESSION_SECRET, passed
      through completely unmanaged by this function exactly like every
      other application default - a fresh install gets it for free, no
      code change needed, precisely because of the architecture
      described above. Only the CONFLICT case - the operator being
      forced onto a different port - is genuinely installer-decided
      state, and that's handled by Update-DeltaApplicationPortEnvironment's
      own, separate, narrower $managedValues (below, in the DELTA
      application startup section) - never here, since this function has
      no idea yet whether the configured port is actually free. The same
      is true of PUBLIC_URL: its localhost default
      ("http://localhost:3000") is likewise a plain .env.example line
      passed through untouched here, and only the conflict case - where
      that default would otherwise name a port DELTA is no longer
      listening on - is installer-decided, again in
      Update-DeltaApplicationPortEnvironment rather than here.

      The "read the existing .env, else fall back to the template" dual
      source is orthogonal to that architecture, not an exception to
      it: once a real .env exists at the target, it - not .env.example
      - is this specific deployment's source of truth by default (it
      may already carry operator customizations: real SMTP credentials,
      a non-default SESSION_SECRET, SSO configuration), so re-running
      this installer against it must never silently reset those back to
      template defaults UNLESS the operator explicitly asked for that
      via the "Recreate" lifecycle choice (-ForceRegenerateFromTemplate)
      - an explicit, visible decision at that prompt, never an implicit
      side effect of merely re-running setup.ps1. Whichever path runs,
      the exact same managed-values table and the exact same generic
      replace mechanism apply - installer-managed variables get
      updated, everything else is left exactly as it already was in
      whichever file this run reads it from.

      The target path is computed here, from $Script:DeltaRuntimeRoot,
      rather than read from a precomputed module-level constant - by
      the time this runs, Resolve-DeltaAppRoot has already resolved the
      operator's actual choice, so reading it fresh here is what keeps
      this correct regardless of what that choice was.

      Never logs $DatabaseUrl or any part of it - only file paths are
      written to the console. $DatabaseUrl itself already came from
      New-DatabaseUrl, which only ever returns it as a value to be
      written to a file, never printed.
    #>
    param(
        [Parameter(Mandatory)][string]$DatabaseUrl,
        [switch]$ForceRegenerateFromTemplate
    )

    Write-Step 'Configuring application environment...'

    $envTargetPath = Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath '.env'

    $targetDirectory = Split-Path -Path $envTargetPath -Parent
    if (-not (Test-Path -Path $targetDirectory)) {
        Stop-Setup "DELTA runtime directory not found: $targetDirectory. Run Install-DeltaRuntime first."
    }

    # A pre-existing .env is always backed up before this function writes
    # anything, regardless of which branch below actually reads it back
    # in - including when -ForceRegenerateFromTemplate means its content
    # won't be reused at all, since "backed up" and "reused as the
    # source" are two different guarantees and the Recreate lifecycle
    # choice explicitly asks for exactly that combination (Option 2:
    # "Backup existing .env" + "Generate a new .env from .env.example").
    $targetExists = Test-Path -LiteralPath $envTargetPath
    if ($targetExists) {
        Backup-DeltaEnvironmentFile -Path $envTargetPath
    }

    $sourceLines = $null
    if ($ForceRegenerateFromTemplate -or -not $targetExists) {
        $template = Resolve-DeltaEnvironmentTemplatePath

        Write-Host ''
        Write-Host $(if ($template.IsFallback) { 'Using fallback configuration template:' } else { 'Using configuration template:' })
        Write-Host $template.Path
        Write-Host ''

        $sourceLines = Get-Content -LiteralPath $template.Path
    }
    else {
        $sourceLines = Get-Content -LiteralPath $envTargetPath
    }

    # The complete, explicit set of variables this installer is allowed to
    # write - never anything else. Ordered so a freshly-appended variable
    # (one absent from the source file entirely) lands in a stable,
    # predictable sequence rather than whatever order a hashtable would
    # otherwise enumerate in.
    $managedValues = [ordered]@{
        DATABASE_URL = $DatabaseUrl
    }

    # SESSION_SECRET (installer v1.0.16): generated for a new configuration,
    # and replaced in an existing one only when it is missing, empty, the
    # placeholder or a published value - see Get-DeltaSessionSecretAssessment.
    # An operator's own value is never touched. Written in this same managed
    # write, after the .env backup above, inside the install/update the
    # operator approved; the value is never printed.
    $sessionSecret = Get-DeltaSessionSecretAssessment -SourceLines $sourceLines
    $Script:DeltaSessionSecretAction = 'Kept'
    $Script:DeltaSessionSecretReason = $sessionSecret.Reason
    if ($sessionSecret.NeedsNewSecret) {
        $managedValues['SESSION_SECRET'] = New-DeltaSessionSecret
        # A secret DELTA was already running with is being replaced whenever a
        # .env existed before this write; otherwise this is a new configuration.
        $Script:DeltaSessionSecretAction = if ($targetExists) { 'Replaced' } else { 'Generated' }
    }

    $updatedLines = Update-ManagedEnvironmentLines -SourceLines $sourceLines -ManagedValues $managedValues
    if ($managedValues.Contains('SESSION_SECRET')) { $managedValues['SESSION_SECRET'] = $null }

    Set-Content -LiteralPath $envTargetPath -Value $updatedLines -Encoding utf8
    $updatedLines = $null

    switch ($Script:DeltaSessionSecretAction) {
        'Generated' { Write-Detail 'SESSION_SECRET: generated (random, 64 characters; not shown).' }
        'Replaced' {
            Write-Host ''
            Write-Host "SESSION_SECRET was $($Script:DeltaSessionSecretReason) and has been replaced with a newly generated random secret (not shown)." -ForegroundColor Yellow
            Write-Host 'Everyone signed in to DELTA is signed out once and must sign in again when DELTA restarts.' -ForegroundColor Yellow
            Write-Host 'The previous .env is in the backup listed above; nothing else changes.' -ForegroundColor Yellow
            Write-Host ''
        }
        default {
            if ($sessionSecret.Weak) {
                Write-Host "WARNING: SESSION_SECRET is shorter than $($Script:DeltaSessionSecretMinimumLength) characters. It was kept unchanged (it is an operator value); a long random value is recommended." -ForegroundColor Yellow
            }
            else { Write-Detail 'SESSION_SECRET: operator value kept unchanged.' }
        }
    }

    # .env holds DATABASE_URL (with the database password), SESSION_SECRET,
    # and SMTP_PASS. A freshly-created file inherits the application
    # directory's ACL, which grants BUILTIN\Users read - so without this,
    # every local account on the machine can read those secrets. Hardened
    # here, at the moment the file is written, rather than only later during
    # service installation, so the exposure window is not left open across
    # the database and port phases that run in between.
    #
    # No service account is passed: the DeltaApp service is registered later
    # in the run (Install-DeltaWindowsService), and its own Read grant is
    # applied there. Protect-DeltaSecretFile is idempotent, so applying it
    # twice is harmless.
    Protect-DeltaSecretFile -Path $envTargetPath

    Write-Success '    Environment file ready.'
    Write-Detail "Location: $envTargetPath"
}

# Update-ManagedEnvironmentLines now lives in lib\DeltaInstaller.Common.ps1
# (dot-sourced above) - promoted there once setup-nginx.ps1/setup-iis.ps1
# needed the identical generic "replace/append only these managed KEY=value
# lines" mechanism for PUBLIC_URL, rather than either script growing a
# second .env writer of its own. See that file's own header for the full
# mechanism description.

function Invoke-DeltaDatabaseInit {
    <#
      Invokes init_db.ps1 as a sibling script via the call operator (&) -
      not Start-Process, and not dot-sourced. This keeps the SecureString
      password an in-memory object reference passed directly into the
      child script's own scope: never serialized to a command line,
      never written to disk, never a new OS process. Two things were
      verified empirically before choosing this design: a SecureString
      passed via & arrives in the child as a real System.Security.
      SecureString (not a plaintext string); and the child script's own
      `exit` terminates only its own execution, not this process - so
      init_db.ps1's own top-level try/catch/exit is fully independent of
      this one.

      init_db.ps1 owns all the actual database-initialization logic;
      this function only supplies the connection values setup.ps1
      already has, so nothing here duplicates what init_db.ps1 does.
    #>
    param(
        [Parameter(Mandatory)][string]$DatabaseName,
        [Parameter(Mandatory)][SecureString]$SuperuserPassword
    )

    Write-Step 'Initializing the DELTA database...'

    $initScriptPath = Join-Path -Path $Script:ProjectRoot -ChildPath 'init_db.ps1'
    if (-not (Test-Path -LiteralPath $initScriptPath)) {
        Stop-Setup "init_db.ps1 not found at $initScriptPath."
    }

    & $initScriptPath `
        -PostgresHost $Script:PostgresHost `
        -Port $Script:PostgresPort `
        -Username $Script:PostgresSuperuser `
        -Password $SuperuserPassword `
        -DatabaseName $DatabaseName `
        -AppRoot $Script:DeltaRuntimeRoot

    if ($LASTEXITCODE -ne 0) {
        Stop-Setup "Database initialization failed (init_db.ps1 exited with code $LASTEXITCODE). See its output above for details."
    }

    Write-Success '    DELTA database initialized.'
}

function Invoke-DeltaDatabaseUpgrade {
    <#
      Invokes upgrade_database.ps1 as a sibling script - same design as
      Invoke-DeltaDatabaseInit (call operator, SecureString passed by
      reference, independent top-level try/catch/exit in the child).
      Supplying -Password here selects upgrade_database.ps1's own Mode 1
      (non-interactive): it skips the "back up your database first" Y/N
      prompt it would otherwise show. That confirmation belongs to
      upgrade_database.ps1's own standalone (Mode 2) execution, not to
      this installer's normal install/update flow, which never prompts
      before running the migration check - see
      Complete-DatabaseSetupForExistingPostgres.

      Called unconditionally after every successful Invoke-DeltaDatabaseInit
      (fresh install) and unconditionally for every existing database
      (Update) - upgrade_database.ps1 itself, not this wrapper, owns
      deciding whether that means "nothing to do" (already current), "ran
      the migration chain", or a hard failure; see its own state
      classification. This wrapper only ever supplies connection values
      and surfaces a non-zero exit as a Stop-Setup, exactly like
      Invoke-DeltaDatabaseInit.

      -FollowingInitialization only changes the success message printed
      here - a freshly initialized database already seeds the latest
      schema version directly (dts_db_schema.sql), so upgrade_database.ps1
      will itself report "already current" for that case. This switch
      exists purely so the operator sees that positive confirmation
      framed as part of initialization ("initialized, then confirmed
      current") rather than as an unrelated, unexplained upgrade step -
      it carries no version knowledge of its own, only sequencing context
      only this caller has.
    #>
    param(
        [Parameter(Mandatory)][string]$DatabaseName,
        [Parameter(Mandatory)][SecureString]$SuperuserPassword,
        [switch]$FollowingInitialization
    )

    Write-Step 'Checking DELTA database migration status...'

    $upgradeScriptPath = Join-Path -Path $Script:ProjectRoot -ChildPath 'upgrade_database.ps1'
    if (-not (Test-Path -LiteralPath $upgradeScriptPath)) {
        Stop-Setup "upgrade_database.ps1 not found at $upgradeScriptPath."
    }

    # Installer v1.0.14: the plan Resolve-DeltaDatabasePlan verified before
    # any file was replaced is handed over, so upgrade_database.ps1 refuses
    # rather than re-deciding if the database or the deployed artifact no
    # longer matches it. After a fresh initialization the database is
    # expected at the target already.
    $expectedFrom   = if ($FollowingInitialization) { $Script:DeltaArtifactContract.TargetSchemaVersion } else { $Script:DeltaDatabasePlan.FromVersion }
    $expectedTarget = $Script:DeltaArtifactContract.TargetSchemaVersion
    $willMigrate    = (-not $FollowingInitialization) -and $Script:DeltaDatabasePlan.Action -eq 'Migrate'

    if ($willMigrate -and $Script:DeltaDeploymentState) {
        $Script:DeltaDeploymentState.DatabaseMutationStarted = $true
    }

    & $upgradeScriptPath `
        -PostgresHost $Script:PostgresHost `
        -Port $Script:PostgresPort `
        -Username $Script:PostgresSuperuser `
        -Password $SuperuserPassword `
        -DatabaseName $DatabaseName `
        -AppRoot $Script:DeltaRuntimeRoot `
        -ExpectedFromVersion $expectedFrom `
        -ExpectedTargetVersion $expectedTarget
    $upgradeExitCode = $LASTEXITCODE

    # Re-read the database whatever happened: recovery decisions depend on
    # whether it actually changed, never on an exit code alone.
    if ($Script:DeltaDeploymentState) {
        $connection = New-DeltaPgConnection -BinDirectory (Get-PostgresBinDirectory) -PostgresHost $Script:PostgresHost `
            -Port $Script:PostgresPort -Username $Script:PostgresSuperuser -Password $SuperuserPassword
        $afterState = Get-DeltaDatabaseSchemaState -Connection $connection -DatabaseName $DatabaseName
        $Script:DeltaDeploymentState.DatabaseVersionAfter = $afterState.Version
        if ($willMigrate) {
            $changed = (-not $afterState.Reachable) -or ($afterState.Version -ne $Script:DeltaDatabasePlan.FromVersion)
            # A post-chain step changes data, not the version: the database
            # changed if any post-chain ledger row (mandatory or optional)
            # is recorded now that was not before this run (or the ledger
            # can no longer be read, which is not "unchanged").
            $recordedBefore = @()
            if (Test-Path -LiteralPath 'variable:Script:DeltaPostChainRecordedBefore') { $recordedBefore = @($Script:DeltaPostChainRecordedBefore) }
            $newlyRecorded = @()
            if (@($Script:DeltaArtifactContract.PostChainSteps).Count -gt 0) {
                $postAfter = Get-DeltaPostChainState -Connection $connection -DatabaseName $DatabaseName -Contract $Script:DeltaArtifactContract
                if ($postAfter.Error) { $changed = $true }
                else {
                    $newlyRecorded = @(@($postAfter.Recorded) | Where-Object { $recordedBefore -notcontains $_ })
                    if ($newlyRecorded.Count -gt 0) { $changed = $true }
                }
            }
            $Script:DeltaDeploymentState.DatabaseChanged = $changed
            $Script:DeltaDeploymentState.PostChainApplied = $newlyRecorded
        }
    }

    if ($upgradeExitCode -ne 0) {
        Stop-Setup "Database migration check failed (upgrade_database.ps1 exited with code $upgradeExitCode). See its output above for details. Setup is stopping before runtime activation and registry registration."
    }

    # Read-only: super-admin accounts left without password login (DELTA
    # 0.3.4's remediation disables accounts still on a published release
    # seed). Only reported and offered for recovery, with the operator's
    # explicit consent, after the update is verified and active
    # (Show-DeltaDisabledAdminAccountNotice) - never changed here.
    $Script:DeltaDisabledSuperAdminAccounts = @()
    if (-not $FollowingInitialization) {
        $connection = New-DeltaPgConnection -BinDirectory (Get-PostgresBinDirectory) -PostgresHost $Script:PostgresHost `
            -Port $Script:PostgresPort -Username $Script:PostgresSuperuser -Password $SuperuserPassword
        $disabled = Get-DeltaDisabledSuperAdminAccounts -Connection $connection -DatabaseName $DatabaseName
        if (-not $disabled.Error) { $Script:DeltaDisabledSuperAdminAccounts = @($disabled.Accounts) }
    }

    if ($FollowingInitialization) {
        Write-Success '    Database initialized, then confirmed current.'
    }
    else {
        Write-Success '    DELTA database migration check complete.'
    }
}

function Read-DeltaExistingDatabaseChoice {
    <#
      Shown only from Complete-DatabaseSetup's non-reuse branch, when the
      database name the operator just entered/accepted for what they
      believed was a new install turns out to already exist. Unlike
      Complete-DatabaseSetupForExistingPostgres's own silent,
      unconditional-Upgrade handling of an existing database (correct
      there because the operator was already told up front an existing
      PostgreSQL instance was being reused), an operator here was never
      told a database might already exist - so this makes the discovery
      explicit and asks what to do about it, rather than picking a
      behavior on their behalf.
    #>
    param([Parameter(Mandatory)][string]$DatabaseName)

    Write-Host ''
    Write-Host "The database '$DatabaseName' already exists on this PostgreSQL instance."
    Write-Host ''
    Write-Host 'Choose an option:'
    Write-Host ''
    Write-Host '1) Upgrade the existing database (recommended)'
    Write-Host '2) Recreate the database (destructive - all existing data will be lost)'
    Write-Host '3) Keep the existing database unchanged'
    Write-Host '4) Cancel setup'
    Write-Host ''

    while ($true) {
        $choice = Read-Host -Prompt 'Choose an option [1]'
        if ([string]::IsNullOrWhiteSpace($choice)) { $choice = '1' }

        switch ($choice.Trim()) {
            '1' { return 'Upgrade' }
            '2' { return 'Recreate' }
            '3' { return 'Keep' }
            '4' { return 'Cancel' }
        }
        Write-Host "'$choice' is not a valid option." -ForegroundColor Yellow
    }
}

function Confirm-DeltaDatabaseRecreate {
    <#
      The explicit confirmation gate for the "Recreate the database"
      choice above - the same typed-YES bar as Confirm-DeltaFreshInstallation,
      since this is exactly as destructive: unlike
      Backup-ExistingDeltaDeployment's rename-not-delete guarantee for
      the application directory, the database itself is dropped. Since
      installer v1.0.14 a verified pg_dump backup is taken before the drop
      (New-DeltaDeploymentBackup), and setup stops if that backup fails -
      but the drop is still the operator's explicit, typed decision.
    #>
    param([Parameter(Mandatory)][string]$DatabaseName)

    Show-Warning -Message @(
        "You are about to permanently delete the existing database '$DatabaseName' and all its data."
        'This cannot be undone.'
    )
    Write-Host 'Type YES to continue:'
    Write-Host ''
    $confirmation = Read-Host -Prompt '>'

    return ($confirmation -ceq 'YES')
}

function Remove-DeltaDatabase {
    <#
      Drops $DatabaseName via dropdb.exe - the only action "Recreate"
      performs on its own. It deliberately has no pipeline of its own
      beyond this: once the drop succeeds, Complete-DatabaseSetup falls
      straight back through into the exact same Init-then-Upgrade calls
      already used for a genuinely new database, rather than a second,
      parallel "recreate" implementation that could drift from it over
      time.
    #>
    param(
        [Parameter(Mandatory)][string]$DatabaseName,
        [Parameter(Mandatory)][SecureString]$SuperuserPassword
    )

    Write-Step "Dropping database '$DatabaseName'..."

    $bin = Get-PostgresBinDirectory
    $dropdbExe = Join-Path -Path $bin -ChildPath 'dropdb.exe'

    $plainPassword = ConvertTo-PlainText -SecureString $SuperuserPassword
    $previousPgPassword = $env:PGPASSWORD
    $previousEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $env:PGPASSWORD = $plainPassword
        $output = & $dropdbExe -h $Script:PostgresHost -p $Script:PostgresPort -U $Script:PostgresSuperuser $DatabaseName 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousEap
        if ($null -eq $previousPgPassword) {
            Remove-Item -Path Env:\PGPASSWORD -ErrorAction SilentlyContinue
        }
        else {
            $env:PGPASSWORD = $previousPgPassword
        }
        $plainPassword = $null
    }

    if ($exitCode -ne 0) {
        Stop-Setup "Failed to drop database '$DatabaseName': $(($output | Out-String).Trim())"
    }

    Write-Success "    Database '$DatabaseName' dropped."
}

function Complete-DatabaseSetup {
    <#
      The database stage of the installation flow - CARRIES OUT the
      decision Resolve-DeltaDatabasePlan made (installer v1.0.14), and owns
      no decision of its own any more. Up to v1.0.13 the database name
      prompt, the existing-database choice and the migration gate all ran
      here, AFTER Install-DeltaRuntime had already replaced the application
      files, so a database the installer could not handle was only
      discovered once the deployment had changed. Those decisions now run
      before deployment; this function only executes them:

        Initialize  no database yet -> init_db.ps1, then the migration
                    check confirms it at the artifact's schema
        Upgrade     an existing database -> upgrade_database.ps1 migrates
                    it along the verified plan, or confirms it current
        Recreate    the operator confirmed dropping it (typed YES), and a
                    verified backup was taken first -> drop, then Initialize
        Keep        left unchanged - only ever allowed when it is already
                    at the artifact's schema

      The deployed artifact is re-checked against the staged one first
      (Assert-DeltaDeployedArtifactMatchesStaged): the migration runs from
      the deployed copy of the SQL, which must be the copy that was
      verified.

      init_db.ps1/upgrade_database.ps1 still own all database logic; the
      .env is still regenerated with the final connection information on
      every path, after the database work (so a failed migration leaves the
      previous .env untouched).
    #>
    Show-Section -Title 'DELTA Database Setup'

    if (-not $Script:DeltaDatabasePlan) {
        # Defensive: the orchestration always resolves the plan before
        # Install-DeltaRuntime. Resolving it here keeps this correct alone.
        Resolve-DeltaDatabasePlan
    }

    Assert-DeltaDeployedArtifactMatchesStaged

    $deltaDatabaseName = $Script:DeltaDatabaseName
    $superuserPassword = Get-CachedPostgresSuperuserPassword

    Write-Host 'DELTA database:'
    Write-Detail $deltaDatabaseName
    Write-Host ''

    switch ($Script:DeltaDatabaseDecision) {
        'Initialize' {
            Invoke-DeltaDatabaseInit -DatabaseName $deltaDatabaseName -SuperuserPassword $superuserPassword
            if ($Script:DeltaDeploymentState) { $Script:DeltaDeploymentState.DatabaseCreated = $true }
            Invoke-DeltaDatabaseUpgrade -DatabaseName $deltaDatabaseName -SuperuserPassword $superuserPassword -FollowingInitialization
        }
        'Upgrade' {
            Invoke-DeltaDatabaseUpgrade -DatabaseName $deltaDatabaseName -SuperuserPassword $superuserPassword
        }
        'Recreate' {
            if ($Script:DeltaDeploymentState) {
                $Script:DeltaDeploymentState.DatabaseMutationStarted = $true
                $Script:DeltaDeploymentState.DatabaseChanged = $true
            }
            Remove-DeltaDatabase -DatabaseName $deltaDatabaseName -SuperuserPassword $superuserPassword
            Invoke-DeltaDatabaseInit -DatabaseName $deltaDatabaseName -SuperuserPassword $superuserPassword
            if ($Script:DeltaDeploymentState) { $Script:DeltaDeploymentState.DatabaseCreated = $true }
            Invoke-DeltaDatabaseUpgrade -DatabaseName $deltaDatabaseName -SuperuserPassword $superuserPassword -FollowingInitialization
        }
        'Keep' {
            Write-Detail "Database '$deltaDatabaseName' left unchanged, as requested - it is already at schema $($Script:DeltaArtifactContract.TargetSchemaVersion)."
        }
        default {
            Stop-Setup "Internal error: unknown database decision '$($Script:DeltaDatabaseDecision)'."
        }
    }

    $databaseUrl = New-DatabaseUrl -PostgresHost $Script:PostgresHost -Port $Script:PostgresPort `
        -Username $Script:PostgresSuperuser -Password $superuserPassword -DatabaseName $deltaDatabaseName
    New-DeltaEnvironmentFile -DatabaseUrl $databaseUrl -ForceRegenerateFromTemplate:($Script:DeltaDeploymentLifecycle -eq 'Recreate')
}
# ---------------------------------------------------------------------------
# DELTA runtime dependencies (Phase 3)
# ---------------------------------------------------------------------------

function Test-YarnAvailable {
    return [bool](Get-Command -Name 'yarn.cmd' -ErrorAction SilentlyContinue)
}

function Get-YarnGlobalBinDirectory {
    <#
      Resolves Yarn Classic's own global bin directory via `yarn global
      bin` - a different location from npm's global bin (%APPDATA%\npm,
      where `yarn` itself lands via `npm install --global yarn`, and
      which Node's own Windows installer already puts on the User PATH).
      This distinction is the entire reason dotenv-cli isn't resolvable
      after init_website.bat completes even though yarn itself is - see
      docs/06 - Installation tooling gaps. Returns $null (never throws)
      if Yarn isn't available or the command fails; callers treat that
      as "can't determine this yet," not a hard error.
    #>
    if (-not (Test-YarnAvailable)) {
        return $null
    }

    try {
        $output = & yarn global bin 2>$null
    }
    catch {
        return $null
    }
    if ($LASTEXITCODE -ne 0 -or -not $output) {
        return $null
    }

    return ($output | Select-Object -First 1).ToString().Trim()
}

function Invoke-DeltaWebsiteInitProcess {
    <#
      Runs dts_shared_binary's init_website.bat once - unmodified,
      exactly as shipped, with its existing error handling intact (see
      docs/06 - Installation tooling gaps for its known, pre-existing
      quoting/PATH issues, none of which this function works around).
      Returns the exit code alongside everything the script printed
      (stdout and stderr both), which is what makes
      Invoke-DeltaWebsiteInit's certificate-trust recovery possible
      without any second-guessing of what the script itself did.

      Four accommodations are made purely so it can run as one step of
      an otherwise unattended installer, none of which touches its
      actual install logic or exit code:

        - WorkingDirectory $Script:DeltaRuntimeRoot: `yarn install` and
          `yarn global add` both act on the current working directory,
          and init_website.bat itself never `cd`s anywhere (it was
          always meant to be run from inside the unpacked artifact) - so
          this MUST run with C:\DELTA as the working directory, or
          node_modules would silently land in the wrong place entirely.
        - Redirected standard input, closed immediately:
          init_website.bat ends in a bare `pause`, which would otherwise
          block waiting for a keypress that never comes. Closing the
          redirected stdin pipe straight after start gives `pause` the
          immediate EOF it needs to fall through without an operator
          present - the same effect the previous empty-file redirection
          had (Start-Process's -RedirectStandardInput requires an actual
          file path; driving System.Diagnostics.Process directly does
          not, so no placeholder file is needed any more), and equally
          without changing what the script installs or how it reports
          failure.
        - Merged, captured output: the child is started as
          `cmd /c ""<path>" 2>&1"` with stdout redirected and read line
          by line, each line echoed to the console as it arrives. The
          operator still sees npm/yarn progress live exactly as before -
          this is a tee, not a silencer - while the same lines are
          retained for the caller to inspect. cmd itself merges stderr
          into stdout so there is only ONE pipe to drain, which is what
          keeps this deadlock-free: reading two redirected streams
          sequentially from a single thread can block forever once the
          unread one fills its buffer.
        - $env:YARN_NETWORK_TIMEOUT set to 300000 for the duration of
          this one call: Yarn Classic's default TCP timeout is 30
          seconds (NETWORK_TIMEOUT in its own bundle), which a tester on
          a slow link hit as
          `error ... drizzle-orm-0.45.2.tgz: ESOCKETTIMEDOUT` during
          `yarn install`. Yarn retries that error class, but every retry
          re-uses the same 30-second ceiling, so retrying alone does not
          rescue a consistently slow connection. Yarn Classic merges any
          `YARN_*` environment variable into its own config
          (BaseRegistry.mergeEnv('yarn_'), which maps `_` to `-`), so
          YARN_NETWORK_TIMEOUT lands as the `network-timeout` option -
          verified directly against 1.22.22: `yarn config get
          network-timeout` reports `undefined` normally and `300000`
          with this variable set. That covers *both* registry-fetching
          commands in the script (`yarn install --production` and
          `yarn global add dotenv-cli`), which is why this is set here
          rather than appended to one command. An explicit
          `--network-timeout` flag would still win over this if
          init_website.bat ever grows one, which is the correct
          precedence. This is a ceiling on an idle socket, not on total
          install duration - a healthy network never reaches it. The
          previous value (usually none) is restored in a finally block
          so the variable does not leak into anything else this run
          starts, including the DELTA runtime itself.
    #>
    param([Parameter(Mandatory)][string]$InitWebsitePath)

    $capturedLines = New-Object System.Collections.Generic.List[string]
    $exitCode = $null

    # Scoped to this one call only - see this function's header for why
    # Yarn's 30-second default is the actual failure being addressed, and
    # why an environment variable (which both `yarn install` and `yarn
    # global add` pick up) is used rather than patching the .bat file.
    # The child cmd.exe inherits this process's environment block, so
    # setting it here reaches yarn identically on 5.1 and 7.x.
    $previousYarnNetworkTimeout = $env:YARN_NETWORK_TIMEOUT
    $env:YARN_NETWORK_TIMEOUT = '300000'

    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName               = 'cmd.exe'
        $startInfo.Arguments              = "/c `"`"$InitWebsitePath`" 2>&1`""
        $startInfo.WorkingDirectory       = $Script:DeltaRuntimeRoot
        $startInfo.UseShellExecute        = $false
        $startInfo.CreateNoWindow         = $true
        $startInfo.RedirectStandardInput  = $true
        $startInfo.RedirectStandardOutput = $true
        # Whatever this console itself uses - so captured text matches
        # what an operator watching the same run would have seen.
        $startInfo.StandardOutputEncoding = [Console]::OutputEncoding

        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $startInfo
        [void]$process.Start()

        # Immediate EOF for the trailing `pause` - see the header.
        $process.StandardInput.Close()

        while ($null -ne ($line = $process.StandardOutput.ReadLine())) {
            Write-Host $line
            [void]$capturedLines.Add($line)
        }

        # The parameterless overload guarantees the exit code is readable
        # on return (the same .NET synchronization note
        # Start-ProcessWithActivityIndicator documents).
        $process.WaitForExit()
        $exitCode = $process.ExitCode
    }
    finally {
        # Restoring "unset" has to be a Remove-Item, not an assignment:
        # assigning $null or '' leaves an empty-but-present variable
        # behind, which is not the same starting state a repeat run
        # would otherwise see.
        if ($null -eq $previousYarnNetworkTimeout) {
            Remove-Item -LiteralPath 'Env:\YARN_NETWORK_TIMEOUT' -ErrorAction SilentlyContinue
        }
        else {
            $env:YARN_NETWORK_TIMEOUT = $previousYarnNetworkTimeout
        }
    }

    return [PSCustomObject]@{
        ExitCode = $exitCode
        Output   = ($capturedLines -join [Environment]::NewLine)
    }
}

# Certificate-validation failures ONLY - the single failure class the
# strict-SSL workaround below can actually rescue. Every entry is a
# message npm or Yarn emits when OpenSSL refused to validate the registry
# certificate chain, which is what a TLS-inspecting corporate proxy
# (whose issuing CA the Node runtime does not trust) produces:
#
#   - the two OpenSSL forms of "the issuing CA is not in the trust store"
#     (npm prints the human-readable text, Node the error code);
#   - the self-signed-chain forms of the same underlying situation, whose
#     only fix is likewise trusting the CA or bypassing verification.
#
# Deliberately NOT here, and deliberately never matched loosely enough to
# catch them by accident: ESOCKETTIMEDOUT, connection timeouts, DNS
# failures, registry 4xx/5xx responses, or any generic "failed to install
# dependencies" line. Disabling certificate verification cannot fix any of
# those, so offering it for them would trade real security for nothing.
$Script:DeltaCertificateTrustFailurePatterns = @(
    'unable to get local issuer certificate'
    'UNABLE_TO_GET_ISSUER_CERT_LOCALLY'
    'self signed certificate in certificate chain'
    'self-signed certificate in certificate chain'
    'SELF_SIGNED_CERT_IN_CHAIN'
)

function Test-DeltaCertificateTrustFailure {
    <#
      True only when init_website.bat's captured output contains one of
      the certificate-validation failures listed above. Plain
      case-insensitive substring matching (not regex) so no pattern can
      accidentally widen itself, and so the OpenSSL error codes match
      whatever casing the emitting tool used.
    #>
    param([AllowNull()][AllowEmptyString()][string]$OutputText)

    if ([string]::IsNullOrWhiteSpace($OutputText)) {
        return $false
    }

    foreach ($pattern in $Script:DeltaCertificateTrustFailurePatterns) {
        if ($OutputText.IndexOf($pattern, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            return $true
        }
    }

    return $false
}

function Test-NpmAvailable {
    <#
      Get-Command 'npm' rather than 'npm.cmd' (the shape
      Test-YarnAvailable uses): npm ships as npm.cmd on Windows and
      PATHEXT resolves the bare name to it, and the bare name is also
      what init_website.bat itself calls.
    #>
    return [bool](Get-Command -Name 'npm' -ErrorAction SilentlyContinue)
}

function Get-NpmStrictSslState {
    <#
      Reads npm's CURRENT strict-ssl situation before anything is changed,
      which is what makes the change reversible:

        EffectiveValue         - what `npm config get strict-ssl` reports
                                 ('true' unless someone changed it, since
                                 that is npm's built-in default), or $null
                                 if npm could not be asked.
        IsExplicitlyConfigured - whether strict-ssl appears in
                                 `npm config list`. That command prints
                                 only the values actually written to a
                                 config file, never npm's own defaults
                                 (those need `npm config list -l`), so it
                                 is exactly the "did an administrator set
                                 this themselves?" answer needed to decide
                                 between restoring a value and deleting
                                 the key again afterwards.

      Never throws: npm being absent or unhappy is reported as "unknown",
      and Resolve-NpmStrictSslWorkaroundPlan decides what that means.
    #>
    $state = [PSCustomObject]@{
        Available              = $false
        EffectiveValue         = $null
        IsExplicitlyConfigured = $false
    }

    if (-not (Test-NpmAvailable)) {
        return $state
    }
    $state.Available = $true

    try {
        $value = & npm config get strict-ssl 2>$null
        if ($value) {
            $state.EffectiveValue = ($value | Select-Object -First 1).ToString().Trim()
        }
    }
    catch {
        $state.EffectiveValue = $null
    }

    try {
        $configList = & npm config list 2>$null
        if ($configList) {
            $state.IsExplicitlyConfigured = [bool](($configList -join "`n") -match '(?im)^\s*strict-ssl\s*=')
        }
    }
    catch {
        $state.IsExplicitlyConfigured = $false
    }

    return $state
}

function Resolve-NpmStrictSslWorkaroundPlan {
    <#
      The whole configuration-safety decision, kept as one pure function
      so it is testable without npm and cannot drift from the restore
      logic that consumes it:

        - npm unavailable            -> change nothing (init_website.bat
                                        could not have got as far as a
                                        registry certificate anyway).
        - strict-ssl already 'false' -> change nothing, and above all
                                        restore nothing afterwards.
                                        Re-enabling verification an
                                        administrator had deliberately
                                        turned off would be this
                                        installer silently reversing
                                        their decision.
        - explicitly configured      -> set it to false for the retry,
          (e.g. 'true' in .npmrc)       then write that exact value back.
        - not configured at all      -> set it to false for the retry,
                                        then DELETE the key rather than
                                        writing 'true'. Deleting restores
                                        the original state - npm's default
                                        - whereas writing 'true' would
                                        leave behind an .npmrc entry that
                                        was never there before.
    #>
    param(
        [Parameter(Mandatory)][bool]$NpmAvailable,
        [AllowNull()][AllowEmptyString()][string]$EffectiveValue,
        [bool]$IsExplicitlyConfigured
    )

    $plan = [PSCustomObject]@{
        NeedsChange      = $false
        AlreadyDisabled  = $false
        RestoreAction    = 'None'
        RestoreValue     = $null
    }

    if (-not $NpmAvailable) {
        return $plan
    }

    if ($EffectiveValue -and $EffectiveValue.Trim().ToLowerInvariant() -eq 'false') {
        $plan.AlreadyDisabled = $true
        return $plan
    }

    $plan.NeedsChange = $true
    if ($IsExplicitlyConfigured -and $EffectiveValue) {
        $plan.RestoreAction = 'Set'
        $plan.RestoreValue  = $EffectiveValue.Trim()
    }
    else {
        $plan.RestoreAction = 'Delete'
    }

    return $plan
}

function Set-NpmStrictSslDisabled {
    <#
      The single configuration change the workaround makes:
      `npm config set strict-ssl false`, confirmed by reading the value
      back rather than by trusting an exit code (npm reports plenty of
      things without failing outright). Returns $false - never throws -
      if the setting did not actually take, so the caller can say so and
      still run the retry, which then simply fails the same way it would
      have anyway.
    #>
    try {
        & npm config set strict-ssl false 2>&1 | Out-Null
    }
    catch {
        Write-Detail "Could not change npm's strict-ssl setting: $($_.Exception.Message)"
        return $false
    }

    $applied = Get-NpmStrictSslState
    if ($applied.EffectiveValue -and $applied.EffectiveValue.Trim().ToLowerInvariant() -eq 'false') {
        return $true
    }

    Write-Detail 'npm did not accept the strict-ssl change - retrying with the existing configuration instead.'
    return $false
}

function Restore-NpmStrictSslState {
    <#
      Puts strict-ssl back exactly as Resolve-NpmStrictSslWorkaroundPlan
      recorded it. Always called from a finally block, so it runs whether
      the retry succeeded or failed. Failures here are reported and never
      thrown: the retry's own outcome is what the operator needs to act
      on, and hiding it behind a configuration-restore error would help
      nobody.
    #>
    param([Parameter(Mandatory)]$Plan)

    try {
        switch ($Plan.RestoreAction) {
            'Set' {
                & npm config set strict-ssl $Plan.RestoreValue 2>&1 | Out-Null
                Write-Detail "Restored npm strict-ssl to its previous value ($($Plan.RestoreValue))."
            }
            'Delete' {
                & npm config delete strict-ssl 2>&1 | Out-Null
                Write-Detail 'Restored npm strict SSL certificate verification (setting removed again).'
            }
            default { }
        }
    }
    catch {
        Write-Detail "Could not restore npm's previous strict-ssl setting: $($_.Exception.Message)"
        Write-Detail 'Check `npm config get strict-ssl` and restore it manually if required.'
    }
}

function Read-DeltaCertificateTrustWorkaroundConfirmation {
    <#
      The one prompt this recovery flow adds, built on the shared
      Read-DeltaYesNoConfirmation frame (rule / body / '[y/N]' / rule) and
      Show-Warning's warning screen, exactly like every other consequential
      confirmation in this installer. Bare Enter - and anything other than
      Y/y - means No, so an operator who is not paying attention gets the
      secure outcome: no configuration change, and the original failure
      reported as-is.
    #>
    return Read-DeltaYesNoConfirmation -Body {
        Show-Warning -Message @(
            'A certificate trust error was detected while downloading DELTA dependencies.'
            "The current network environment may prevent npm/Yarn from validating`nthe package registry certificate."
            "DELTA can retry the dependency installation with strict SSL certificate`nverification disabled."
            "Disabling certificate verification reduces the security of package`ndownloads and should only be used if you trust the current network."
        )
        Write-Host 'Disable strict SSL verification and retry?'
    }
}

function Invoke-DeltaWebsiteInitWithStrictSslDisabled {
    <#
      The accepted workaround: disable strict SSL certificate
      verification for BOTH package managers init_website.bat drives, run
      the very same script again (never a hand-reproduced copy of the
      commands inside it), and put the configuration back afterwards.

      Two different mechanisms, each the minimum for its tool:

        - npm (`npm install --global yarn`) reads strict-ssl from its
          config files, so the config is changed - and, per
          Resolve-NpmStrictSslWorkaroundPlan, only when it is not already
          disabled, and always restored to its exact prior state in the
          finally block below, retry failure included.
        - Yarn Classic (`yarn install --production`,
          `yarn global add dotenv-cli`) merges any YARN_* environment
          variable into its own config - the same documented mechanism
          Invoke-DeltaWebsiteInitProcess already relies on for
          YARN_NETWORK_TIMEOUT - so YARN_STRICT_SSL=false covers Yarn for
          the duration of this one child process without writing to
          ~/.yarnrc at all. Verified directly against Yarn 1.22.22:
          `yarn config get strict-ssl` reports `true` normally, `false`
          with this variable set, and `true` again once it is removed.
          Nothing to restore beyond the variable itself, which is exactly
          why it is preferred here over `yarn config set` (which would
          write a persistent ~/.yarnrc entry that was never there
          before).

      Returns the retry's own result object unchanged; the caller decides
      what a non-zero exit code means.
    #>
    param([Parameter(Mandatory)][string]$InitWebsitePath)

    $state = Get-NpmStrictSslState
    $plan  = Resolve-NpmStrictSslWorkaroundPlan -NpmAvailable $state.Available `
        -EffectiveValue $state.EffectiveValue -IsExplicitlyConfigured $state.IsExplicitlyConfigured

    if ($plan.AlreadyDisabled) {
        Write-Detail 'npm strict SSL verification is already disabled - leaving the existing configuration unchanged.'
    }
    elseif ($plan.NeedsChange) {
        Write-Step 'Disabling strict SSL certificate verification for the retry...'
        [void](Set-NpmStrictSslDisabled)
    }

    $previousYarnStrictSsl = $env:YARN_STRICT_SSL
    $env:YARN_STRICT_SSL = 'false'

    try {
        Write-Step 'Retrying dependency installation (init_website.bat)...'
        return Invoke-DeltaWebsiteInitProcess -InitWebsitePath $InitWebsitePath
    }
    finally {
        if ($null -eq $previousYarnStrictSsl) {
            Remove-Item -LiteralPath 'Env:\YARN_STRICT_SSL' -ErrorAction SilentlyContinue
        }
        else {
            $env:YARN_STRICT_SSL = $previousYarnStrictSsl
        }

        if ($plan.NeedsChange) {
            Restore-NpmStrictSslState -Plan $plan
        }
    }
}

function Invoke-DeltaWebsiteInit {
    <#
      Phase 3's dependency installation: run init_website.bat, and - only
      for the one failure class a configuration change can actually
      rescue - offer the administrator a single retry with strict SSL
      certificate verification disabled.

      The successful path is completely unchanged: one run, no prompt, no
      configuration read or written. So is every failure that is not a
      certificate-validation failure (ESOCKETTIMEDOUT, DNS, a plain
      dependency resolution error, ...) - those still stop the installer
      immediately with the same message as before.

      Strictly one automatic retry, and the retry's own output is never
      re-inspected for certificate errors: whatever it reports is final.
      That is what makes an infinite recovery loop structurally
      impossible rather than merely unlikely.
    #>
    Write-Step 'Installing Yarn and application dependencies (init_website.bat)...'

    $initWebsitePath = Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath 'init_website.bat'
    if (-not (Test-Path -LiteralPath $initWebsitePath)) {
        Stop-Setup "init_website.bat not found at $initWebsitePath."
    }

    $result = Invoke-DeltaWebsiteInitProcess -InitWebsitePath $initWebsitePath

    if ($result.ExitCode -ne 0) {
        # The original failure, preserved verbatim: it is what gets
        # reported unless the administrator explicitly asks for the
        # workaround AND the retry then fails on its own terms.
        $originalFailureMessage = "init_website.bat failed with exit code $($result.ExitCode). See its output above for details."

        if (-not (Test-DeltaCertificateTrustFailure -OutputText $result.Output)) {
            Stop-Setup $originalFailureMessage
        }

        if (-not (Read-DeltaCertificateTrustWorkaroundConfirmation)) {
            Write-Detail 'Strict SSL certificate verification left enabled - no npm or Yarn configuration was changed.'
            Stop-Setup $originalFailureMessage
        }

        $result = Invoke-DeltaWebsiteInitWithStrictSslDisabled -InitWebsitePath $initWebsitePath
        if ($result.ExitCode -ne 0) {
            Stop-Setup "init_website.bat failed with exit code $($result.ExitCode) after retrying with strict SSL certificate verification disabled. See its output above for details."
        }
    }

    Write-Success '    Runtime dependencies installed.'
}

function Add-YarnGlobalBinToPersistentPath {
    <#
      Permanent fix for a confirmed gap - see docs/06 (Installation
      tooling gaps). Confirmed during end-to-end Windows validation: on
      a clean machine, dotenv-cli lands in Yarn Classic's own global bin
      (`yarn global bin`), which is neither npm's global bin (already on
      PATH via Node's installer) nor anywhere else this installer adds
      to PATH - so without this fix, `dotenv` failed to resolve not just
      in a brand-new session but in *any* session after the one
      init_website.bat originally ran in, including after a reboot -
      which is exactly what start.bat depends on
      (`dotenv -e .env -- yarn start`). A prior version of this function
      only ever updated $env:Path for the current process, which is why
      that gap survived past the run that installed dotenv-cli in the
      first place.

      Appends the Yarn global bin directory to the persistent *User*
      PATH environment variable (via
      [Environment]::SetEnvironmentVariable(...,'User'), the registry-
      backed value - not a passing $env:Path assignment) rather than
      Machine PATH: this doesn't require Administrator, and only the
      account running DELTA needs to resolve `dotenv`. Idempotent by
      construction: reads the current User PATH first (trailing
      backslashes and case ignored, matching how Windows itself treats
      PATH entries) and does nothing if the directory is already present,
      so repeat runs never accumulate duplicate entries.

      Finishes by calling Update-SessionEnvironmentPath (the same
      Machine+User PATH refresh already used right after the Node.js MSI
      install) so this same console - both the remainder of this
      setup.ps1 run and anything typed afterward - can resolve `dotenv`
      immediately, without needing a new shell.
    #>
    $yarnGlobalBin = Get-YarnGlobalBinDirectory
    if (-not $yarnGlobalBin) {
        Write-Detail 'Could not determine the Yarn global bin directory - skipping the dotenv-cli PATH fix.'
        return
    }
    $yarnGlobalBin = $yarnGlobalBin.TrimEnd('\')

    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $userPathEntries = if ($userPath) { $userPath -split ';' | Where-Object { $_ } } else { @() }
    $alreadyPresent = $userPathEntries | Where-Object { $_.TrimEnd('\') -ieq $yarnGlobalBin } | Select-Object -First 1

    if ($alreadyPresent) {
        Write-Detail "Yarn global bin already on the persistent User PATH: $yarnGlobalBin"
    }
    else {
        $newUserPath = if ($userPath) { "$userPath;$yarnGlobalBin" } else { $yarnGlobalBin }
        [Environment]::SetEnvironmentVariable('Path', $newUserPath, 'User')
        Write-Detail "Added Yarn global bin to the persistent User PATH: $yarnGlobalBin"
    }

    Update-SessionEnvironmentPath
}

function Install-DeltaDependencies {
    <#
      Phase 3 of the DELTA installer: Yarn, the application's own
      production dependencies, and dotenv-cli. Runs unconditionally,
      every time - Install-DeltaRuntime always redeploys the latest
      package.json immediately before this phase runs (fresh install,
      upgrade, or recreate alike), so init_website.bat's own npm/yarn
      install commands are the authoritative, always-correct answer to
      "does anything need installing," not a node_modules existence
      check performed here first. Those commands are themselves
      idempotent - a no-op re-run costs a quick resolution check, not a
      fresh install - so there is nothing to protect by gating them.

      The dotenv-cli PATH fix always runs after this - a *new*
      PowerShell session (this run) has no reason to already have
      Yarn's global bin on PATH even when dependencies were installed
      by an earlier run, and the fix itself
      (Add-YarnGlobalBinToPersistentPath) is idempotent either way.
    #>
    Show-Section -Title 'Phase 3 - DELTA Runtime Dependencies'

    Invoke-DeltaWebsiteInit
    Add-YarnGlobalBinToPersistentPath
}

# ---------------------------------------------------------------------------
# DELTA runtime process management (Get-RunningDeltaProcesses,
# Get-RunningDeltaLauncherProcesses, Wait-ForProcessExit,
# Invoke-DeltaTaskkill, Stop-RunningDeltaInstance) now lives in
# lib\DeltaInstaller.Common.ps1 - uninstall.ps1 needs the exact same
# "find and stop only THIS installation's own DELTA runtime" behavior
# before it ever touches PostGIS/PostgreSQL/Node.js, so it was promoted
# the same way PostgreSQL detection and Node.js detection already were.
# ---------------------------------------------------------------------------

# Confirm-DeltaRuntimeNotRunning now lives in lib\DeltaInstaller.Common.ps1
# (dot-sourced above) - promoted there alongside Start-DeltaRuntimeForValidation/
# Confirm-DeltaRuntimeStarted once setup-nginx.ps1/setup-iis.ps1 needed the
# identical stop/start/verify sequence to restart DELTA after a successful
# reverse proxy configuration. See that file's own section header.

# ---------------------------------------------------------------------------
# DELTA application startup (installer validation step)
#
# An interim convenience until Phase 5 (Windows Service, see
# docs/08-development-roadmap.md) supersedes it: starts DELTA once, right
# after installation/upgrade, so the operator gets a working URL
# immediately instead of having to run start.bat by hand. Deliberately
# does none of what a real service would - no restart policy, no crash
# supervision, no watchdog - see Start-DeltaRuntimeForValidation's own
# header. Registration of the installation as complete
# (Register-DeltaInstallation) only happens after every function in this
# section has succeeded - a failed start or a failed verification stops
# the installer before the registry ever claims success.
# ---------------------------------------------------------------------------

function Resolve-DeltaApplicationPort {
    <#
      Determines the port DELTA will be started on for this run, reusing
      the exact same PORT-reading contract setup-nginx.ps1/setup-iis.ps1
      already rely on (Resolve-DeltaBackendPort, lib\DeltaInstaller.Common.ps1)
      instead of a second .env parser: PORT absent -> $Script:
      DefaultDeltaBackendPort (3000); present and valid -> used as-is;
      present and invalid -> Stop-Setup. That call sets $Script:
      DeltaBackendPort, which this function then treats only as a
      starting point - .env is never assumed to already describe a port
      that's actually free right now.

      The "absent" branch is a backward-compatibility path now, not the
      expected case: .env.example ships PORT="3000" explicitly (a plain
      default, like PUBLIC_URL - see New-DeltaEnvironmentFile), so every
      fresh install's .env already states its port outright, and every
      later run of this installer reads that same value back as the
      authoritative one - never re-inferring a default on an installation
      that already has one. "Absent" only remains reachable for a .env
      an operator hand-edited to remove PORT, or one from before this
      default existed - Resolve-DeltaBackendPort still needs to do
      something sane there, but a normal install never exercises it.

      If that port is available, nothing else happens: $Script:
      DeltaBackendPort is left exactly as Resolve-DeltaBackendPort set
      it, $Script:DeltaApplicationPortChanged stays $false, and Update-
      DeltaApplicationPortEnvironment (called later, unconditionally,
      from the orchestration block) becomes a no-op - this is what keeps
      an already-correct .env completely untouched by this feature.

      If it's occupied, the FIRST question is whose process this actually
      is - Get-RunningDeltaProcesses cross-referenced by PID against
      Test-TcpPortAvailable's own OwningProcessId, never anything read
      from the registry (that stays exclusively a preference store - see
      Resolve-DeltaManagedInstanceRestartDecision):

        - If it's this installer's own managed DELTA instance (the
          previous version, still running), this is not a port conflict
          at all - it's the exact instance this run is about to replace.
          Resolve-DeltaManagedInstanceRestartDecision decides whether to
          proceed with a stop+restart, and $Script:DeltaBackendPort is
          left completely alone either way. A declined restart sets
          $Script:DeltaSkipManagedInstanceRestart so Confirm-
          DeltaRuntimeNotRunning/Start-DeltaRuntimeForValidation/Confirm-
          DeltaRuntimeStarted (called later, unconditionally, from the
          orchestration block) each become a no-op rather than
          overriding that choice.
        - Otherwise, it's a genuine conflict: explained (owning process,
          via the same Test-TcpPortAvailable diagnostic Resolve-
          PostgresPort's analogous prompt already uses) and the operator
          is prompted for a replacement - re-prompting on an invalid port
          number (Test-ValidTcpPort) or another occupied one, exactly
          like Resolve-PostgresPort's own loop, until a valid, genuinely
          free port is entered. The port is never changed silently: only
          an explicit operator answer here can move $Script:
          DeltaBackendPort away from whatever Resolve-DeltaBackendPort
          first read, and only then does $Script:DeltaApplicationPortChanged
          become $true.
    #>
    $Script:DeltaEnvPath = Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath '.env'
    $Script:DeltaSkipManagedInstanceRestart = $false

    Resolve-DeltaBackendPort
    # The port .env described on the way in, captured before anything
    # below can move $Script:DeltaBackendPort off it - this is what
    # Update-DeltaApplicationPortEnvironment needs to recognize an
    # installer-managed localhost PUBLIC_URL by (see its own header).
    $Script:DeltaApplicationPreviousPort = $Script:DeltaBackendPort
    $Script:DeltaApplicationPortChanged = $false

    $check = Test-TcpPortAvailable -Port $Script:DeltaBackendPort
    if ($check.Available) {
        Write-Success "    Port $($Script:DeltaBackendPort) is available."
        return
    }

    $managedProcess = Get-RunningDeltaProcesses -DeltaRuntimeRoot $Script:DeltaRuntimeRoot | Where-Object { [int]$_.ProcessId -eq [int]$check.OwningProcessId } | Select-Object -First 1
    if ($managedProcess) {
        Write-Host ''
        Write-Host ('-' * $Script:BannerWidth)
        Write-Host 'DELTA Runtime'
        Write-Host ('-' * $Script:BannerWidth)
        Write-Host ''
        Write-Host 'Configured backend port:'
        Write-Host $Script:DeltaBackendPort
        Write-Host ''
        Write-Host 'Existing DELTA instance detected.'
        Write-Host ''
        Write-Host 'PID:'
        Write-Host $managedProcess.ProcessId

        if (Resolve-DeltaManagedInstanceRestartDecision) {
            Write-Host ''
            Write-Host 'Preparing to stop and restart DELTA...'
        }
        else {
            $Script:DeltaSkipManagedInstanceRestart = $true
            Write-Host ''
            Write-Host 'Leaving the existing DELTA instance running, untouched, as requested.'
        }
        return
    }

    Write-Host ''
    Write-Host 'Configured backend port:'
    Write-Host $Script:DeltaBackendPort
    Write-Host ''
    Write-Host 'Port conflict detected.' -ForegroundColor Yellow
    Write-Host ''
    Write-Host "Port $($Script:DeltaBackendPort) is currently used by:"
    Write-Host ''
    Write-Host $check.OwnerDescription
    Write-Host ''
    Write-Host 'Choose another available port.'

    while ($true) {
        $entered = Read-Host -Prompt 'Enter DELTA application port'
        $candidate = $entered.Trim()

        if (-not (Test-ValidTcpPort -Value $candidate)) {
            Write-Host "'$candidate' is not a valid port number (1-65535). Try again." -ForegroundColor Yellow
            continue
        }

        $portNumber = [int]$candidate
        $recheck = Test-TcpPortAvailable -Port $portNumber
        if ($recheck.Available) {
            $Script:DeltaBackendPort = $portNumber
            $Script:DeltaApplicationPortChanged = $true
            Write-Host ''
            Write-Success "    Port $portNumber is available. DELTA will use this port."
            return
        }

        Write-Host ''
        Write-Host 'Port conflict detected.' -ForegroundColor Yellow
        Write-Host ''
        Write-Host "Port $portNumber is currently used by:"
        Write-Host ''
        Write-Host $recheck.OwnerDescription
        Write-Host ''
        Write-Host 'Choose another available port.'
    }
}

function Resolve-DeltaManagedInstanceRestartDecision {
    <#
      Decides whether to stop and restart an already-running, installer-
      managed DELTA instance that's occupying the configured port -
      called only once Resolve-DeltaApplicationPort has already confirmed
      (via Get-RunningDeltaProcesses, cross-referenced by PID - never via
      the registry) that the occupying process actually IS that managed
      instance. The ManagedInstanceRestartPolicy registry value this reads/
      writes (Get-/Set-DeltaManagedInstanceRestartPolicy - Registry Registration
      section, below) stores only the operator's remembered PREFERENCE;
      it plays no part in deciding whose process this is, which stays
      exclusively Get-RunningDeltaProcesses' job, unchanged.

      Three cases:
        - No preference recorded yet (Get-DeltaManagedInstanceRestartPolicy
          returns $null) - a brand new installation, or one from before
          this preference existed. Shows the one-time explanatory
          prompt below (bare Enter defaults to Yes/recommended - the same
          "blank means the recommended choice" convention Read-
          ExistingPostgresChoice's analogous reuse-instead-of-fresh-install
          prompt already uses, which is why this doesn't reuse the shared
          Read-DeltaYesNoConfirmation helper: that one's bare-Enter-means-
          No convention is for a different situation - an action with no
          particular recommended answer - not this one), persists
          whichever answer is given, and that same answer governs this
          run too - asking twice for the same decision in the same run
          would be exactly the repetitive UX this feature exists to
          remove.
        - Preference is 1 (always restart) - returns $true immediately,
          no prompt at all.
        - Preference is 0 (always ask) - asks every time via the shared
          Read-DeltaYesNoConfirmation helper (bare Enter means No here,
          correctly - unlike the one-time prompt above, this has no
          "recommended" framing, just a plain repeated confirmation, so
          the shared helper's own default fits as-is), but never
          re-persists a different value from a single answer - 0 means
          "keep asking me", not "downgrade to a different stored value by
          answering once".
    #>
    $preference = Get-DeltaManagedInstanceRestartPolicy

    if ($null -eq $preference) {
        Write-Host ''
        Write-Host ('-' * $Script:BannerWidth)
        Write-Host ''
        Write-Host 'Would you like future updates to automatically stop and restart this DELTA instance?'
        Write-Host ''
        Write-Host '[Y] Yes (recommended)'
        Write-Host '[N] No (always ask)'
        Write-Host ''
        Write-Host ('-' * $Script:BannerWidth)
        Write-Host ''

        while ($true) {
            $choice = Read-Host -Prompt 'Choice [Y]'
            if ([string]::IsNullOrWhiteSpace($choice)) { $choice = 'Y' }

            switch ($choice.Trim().ToUpperInvariant()) {
                'Y' {
                    Set-DeltaManagedInstanceRestartPolicy -Value 1
                    return $true
                }
                'N' {
                    Set-DeltaManagedInstanceRestartPolicy -Value 0
                    return $false
                }
            }
            Write-Host "'$choice' is not a valid option." -ForegroundColor Yellow
        }
    }

    if ($preference -eq 1) {
        Write-Host ''
        Write-Host 'Restart policy:'
        Write-Host 'Always restart automatically.'
        return $true
    }

    return Read-DeltaYesNoConfirmation -Body {
        Write-Host 'Stop and restart it now?'
    }
}

function Update-DeltaApplicationPortEnvironment {
    <#
      Writes the operator-selected DELTA application port back into .env,
      via Update-DeltaBackendPortEnvironment (lib\DeltaInstaller.Common.ps1),
      which in turn goes through the exact same managed-values mechanism
      (Update-ManagedEnvironmentLines) New-DeltaEnvironmentFile already
      uses for DATABASE_URL - no second .env-writing mechanism. This
      function's own remaining job is the parts that are genuinely
      setup.ps1's: the should-we-write-at-all gate, the target path, and
      the console reporting. A no-op whenever
      Resolve-DeltaApplicationPort didn't have to change anything
      ($Script:DeltaApplicationPortChanged still $false): a correctly-
      configured .env - PORT absent and 3000 free, or PORT already set to
      whatever's actually free - is left completely untouched, never
      rewritten to the same value it already had.

      PUBLIC_URL rides along in the same write, but only when it is still
      the installer's own localhost form for the port .env described on
      the way in ($Script:DeltaApplicationPreviousPort) - the ownership
      test lives in Resolve-DeltaLocalhostPublicUrlSync
      (lib\DeltaInstaller.Common.ps1), not here, since deciding "is this
      value still mine to rewrite" is the same question setup-nginx.ps1/
      setup-iis.ps1 answer for their own PUBLIC_URL writes. .env.example
      ships PUBLIC_URL="http://localhost:3000" alongside PORT="3000", so
      a fresh install forced onto 3001 has to move both together or ship
      a .env whose own two lines contradict each other. A PUBLIC_URL that
      is anything else - a real public domain, an https URL, a localhost
      URL carrying a path - is left exactly as it is, and PORT is written
      alone: past that point PUBLIC_URL describes what the reverse proxy
      serves, not what Node binds, and the two are legitimately different
      by design.

      When no sync applies, PUBLIC_URL never enters the managed-values
      table at all, so Update-ManagedEnvironmentLines cannot rewrite it -
      and cannot append it to a .env that never declared it either.
    #>
    if (-not $Script:DeltaApplicationPortChanged) {
        Write-Detail '.env already reflects an available port - no change needed.'
        return
    }

    Write-Step 'Updating .env with the selected DELTA application port...'

    $envTargetPath = Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath '.env'
    if (-not (Test-Path -LiteralPath $envTargetPath)) {
        Stop-Setup "DELTA environment file not found: $envTargetPath. Run the database setup phase first."
    }

    $result = Update-DeltaBackendPortEnvironment -Path $envTargetPath -PreviousPort $Script:DeltaApplicationPreviousPort -NewPort $Script:DeltaBackendPort

    Write-Success "    .env updated (PORT=$($Script:DeltaBackendPort))."
    if ($result.PublicUrl) {
        Write-Success "    .env updated (PUBLIC_URL=`"$($result.PublicUrl)`")."
    }
    elseif ($result.PreviousPublicUrl) {
        Write-Detail "PUBLIC_URL left unchanged ($($result.PreviousPublicUrl)) - it is not the installer's localhost default."
    }
}

# ---------------------------------------------------------------------------
# DELTA Windows Service (Phase 5)
#
# Supersedes the interim, unsupervised startup this section originally
# provided. The service itself - naming, acquisition, configuration
# rendering, registration, identity, ACLs, lifecycle, and state - lives
# entirely in lib\DeltaInstaller.Service.ps1; the two functions below are
# only the orchestration phases that call into it, so no raw sc.exe or WinSW
# invocation appears anywhere in this script.
# ---------------------------------------------------------------------------

function Suspend-DeltaRuntimeForDeployment {
    <#
      Stops any running DELTA - service-managed or legacy - BEFORE anything
      touches the application directory.

      Placement is the entire point of this function, and it runs earlier
      than any other lifecycle step for two concrete reasons:

        - Install-DeltaRuntime replaces the deployed application files with
          Copy-Item -Force. Under a supervisor, a running DELTA is not
          merely reading those files: WinSW will restart the process if it
          exits mid-copy, so the runtime can be relaunched against a
          half-replaced tree. Stopping first is what makes the deployment
          atomic from the application's point of view.
        - Resolve-ExistingDeltaDeployment (which runs immediately after
          this) can MOVE the entire application directory aside for the
          "Completely fresh installation" lifecycle choice. Moving a
          directory out from under a live, supervised process is worse
          still, so this has to precede even that.

      A no-op when nothing is running, which is the normal case for a fresh
      installation and for any re-run against an already-stopped deployment.

      The operator's remembered restart preference
      (Resolve-DeltaManagedInstanceRestartDecision) is still honoured, just
      consulted here rather than later in the flow. Declining now ABORTS the
      run instead of proceeding, and that is deliberate: deploying over a
      live service is exactly what this function exists to prevent, and at
      this point nothing whatsoever has been modified - no files copied, no
      directory moved, no .env written - so aborting is a genuinely clean
      no-op rather than a half-finished installation. The previous behaviour
      (deploy the files anyway, leave the old process serving old code from
      memory) was defensible only because nothing was supervising that
      process; it is not defensible once something is.
    #>
    Show-Section -Title 'DELTA Runtime Suspension'

    $serviceInstalled = Test-DeltaServiceInstalled
    $serviceRunning   = $false
    if ($serviceInstalled) {
        $service = Get-Service -Name $Script:DeltaServiceName -ErrorAction SilentlyContinue
        $serviceRunning = ($service -and $service.Status -ne 'Stopped')
    }

    $legacyProcesses = @(Get-RunningDeltaProcesses -DeltaRuntimeRoot $Script:DeltaRuntimeRoot).Count +
                       @(Get-RunningDeltaLauncherProcesses).Count

    if (-not $serviceRunning -and $legacyProcesses -eq 0) {
        Write-Detail 'No running DELTA instance detected - nothing to stop before deployment.'
        return
    }

    Write-Host ''
    Write-Host 'A running DELTA instance was detected.'
    Write-Host ''
    if ($serviceRunning) {
        Write-Host "Managed by the Windows service: $($Script:DeltaServiceName)"
    }
    if ($legacyProcesses -gt 0) {
        Write-Host "Directly-launched DELTA processes: $legacyProcesses"
    }
    Write-Host ''
    Write-Host 'DELTA must be stopped before its application files can be replaced.'

    if (-not (Resolve-DeltaManagedInstanceRestartDecision)) {
        Stop-Setup @'
Deployment canceled - DELTA is still running.

The DELTA application files cannot be safely replaced while DELTA is running, so this run has stopped without changing anything.

Nothing has been modified: no files were copied, no configuration was written, and the running DELTA instance was left untouched.

Re-run setup.ps1 and choose to stop DELTA when prompted, or stop it yourself first.
'@
    }

    if ($Script:DeltaDeploymentState) {
        $Script:DeltaDeploymentState.AppWasRunning = $true
        $Script:DeltaDeploymentState.StoppedLaunchMode = if ($serviceRunning) { 'Service' } else { 'Legacy' }
    }

    Write-Host ''
    Write-Step 'Stopping DELTA before deployment...'

    if ($serviceInstalled) {
        if (-not (Stop-DeltaWindowsService)) {
            Write-Detail 'The DELTA service did not stop within the timeout - falling back to direct process cleanup.'
        }
        else {
            Write-Detail "Service stopped: $($Script:DeltaServiceName)"
        }
    }

    # Always runs, even after a clean service stop: this is what removes a
    # LEGACY instance (the pre-service cmd.exe -> dotenv -> yarn -> node
    # chain) during migration, and any orphaned launcher left behind by one.
    # A no-op when the service stop already accounted for everything.
    Stop-RunningDeltaInstance -DeltaRuntimeRoot $Script:DeltaRuntimeRoot
    if ($Script:DeltaDeploymentState) { $Script:DeltaDeploymentState.AppStopped = $true }

    Write-Success '    DELTA stopped.'
}

function Install-DeltaWindowsService {
    <#
      Phase 5 - registers (or repairs, or leaves entirely alone) the DeltaApp
      Windows Service for this deployment.

      Runs after .env exists and the application port has been resolved,
      because the generated service definition embeds the resolved .env path
      and the ACL step needs .env present to secure it. Runs before
      Confirm-DeltaRuntimeNotRunning/Start-DeltaRuntimeForValidation, which
      then start DELTA *through* the service rather than as a detached
      process.

      Idempotency is decided from real, observable inputs, never from a
      "have we done this before" marker: the service is re-registered only
      when it is missing, damaged, running under the wrong identity, not set
      to automatic start, or when the WinSW binary or the rendered XML
      actually changed. An unchanged deployment therefore re-registers
      nothing and rewrites nothing.

      Permissions are re-applied on every run regardless. They are cheap,
      idempotent, and are the one thing most likely to have been altered
      out-of-band (a restored backup, a hand-edited ACL, a new uploads
      subdirectory created before the grant existed) - so "repair the
      permissions" is the correct default rather than something gated behind
      a change check.
    #>
    Show-Section -Title 'DELTA Windows Service'

    if (-not (Test-IsAdministrator)) {
        Stop-Setup 'Administrator privileges are required to install the DELTA Windows Service. Re-run this script from an elevated PowerShell session.'
    }

    $nodeExecutable = Find-NodeExecutable
    if (-not $nodeExecutable) {
        Stop-Setup 'node.exe could not be located, so the DELTA Windows Service cannot be configured to run it.'
    }

    Write-Step 'Resolving the DELTA runtime entry point...'
    $serveCliPath = Resolve-DeltaServeCliPath -AppRoot $Script:DeltaRuntimeRoot -NodeExecutable $nodeExecutable
    Write-Detail "Node       : $nodeExecutable"
    Write-Detail "Serve CLI  : $serveCliPath"

    $winswSource = Get-DeltaWinSwBinary -DestinationDirectory $Script:InstallersDirectory

    Write-Step 'Preparing the service directory...'
    $binaryChanged = Install-DeltaServiceBinary -AppRoot $Script:DeltaRuntimeRoot -SourcePath $winswSource
    Write-Detail "Location: $(Get-DeltaServiceDirectory -AppRoot $Script:DeltaRuntimeRoot)"

    Write-Step 'Generating the service configuration...'
    $envPath = Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath '.env'
    $postgresDependency = Get-DeltaPostgresServiceDependency -EnvPath $envPath
    if ($postgresDependency) {
        Write-Detail "Service dependency: $postgresDependency"
    }
    else {
        Write-Detail 'Service dependency: none (the database is not a local PostgreSQL service)'
    }

    $definitionContent = Get-DeltaServiceDefinitionContent `
        -TemplatePath (Join-Path -Path $Script:ProjectRoot -ChildPath 'templates\service\delta-service.xml') `
        -AppRoot $Script:DeltaRuntimeRoot `
        -NodeExecutable $nodeExecutable `
        -ServeCliPath $serveCliPath `
        -EnvPath $envPath `
        -LogDirectory (Get-DeltaServiceLogDirectory -AppRoot $Script:DeltaRuntimeRoot) `
        -PostgresServiceName $postgresDependency

    $definitionChanged = Save-DeltaServiceDefinition -AppRoot $Script:DeltaRuntimeRoot -Content $definitionContent
    if ($definitionChanged) {
        Write-Success "    Service configuration written: $(Get-DeltaServiceDefinitionPath -AppRoot $Script:DeltaRuntimeRoot)"
    }
    else {
        Write-Detail 'Service configuration already up to date - left unchanged.'
    }

    $registration = Get-DeltaServiceRegistration -AppRoot $Script:DeltaRuntimeRoot
    $needsRegistration =
        $binaryChanged -or
        $definitionChanged -or
        (-not $registration.Exists) -or
        $registration.Damaged -or
        # A registration pointing at a DIFFERENT application root supervises
        # the wrong deployment, which nothing else here would notice: the
        # binary and definition it names may well exist, just not the ones
        # this run just wrote.
        (-not $registration.BinaryPathMatches) -or
        ($registration.StartName -ne $Script:DeltaServiceAccount) -or
        ($registration.StartType -ne 'Automatic')

    if ($needsRegistration) {
        Write-Step 'Registering the DELTA Windows Service...'
        Register-DeltaWindowsService -AppRoot $Script:DeltaRuntimeRoot
        Write-Success "    Service registered: $($Script:DeltaServiceName)"
    }
    elseif ($registration.DelayedAutoStart) {
        # Already Automatic (so the re-registration test above passed) but
        # still carrying the delayed-autostart flag, which lives in a separate
        # registry value and is therefore invisible to that test. This is the
        # state EVERY deployment made by an earlier version of this installer
        # is in, so it is a migration rather than a rare drift - and the
        # correction is a single sc.exe call plus clearing that value. Tearing
        # down and rebuilding a working registration for it would restart a
        # DELTA that has no reason to be restarted.
        Write-Step 'Correcting the DELTA service startup mode...'
        Set-DeltaServiceStartMode
    }
    else {
        Write-Detail "Service registration already correct - left unchanged: $($Script:DeltaServiceName)"
    }

    Grant-DeltaServiceFileSystemPermission -AppRoot $Script:DeltaRuntimeRoot -EnvPath $envPath

    Write-Host ''
    Write-Host 'DELTA will now start automatically when Windows boots, with no interactive login required.'
}

# Get-DeltaStartupLogPaths, Start-DeltaRuntimeForValidation,
# Test-DeltaHttpEndpoint, Get-DeltaStartupFailureMessage, and
# Confirm-DeltaRuntimeStarted now live in lib\DeltaInstaller.Common.ps1
# (dot-sourced above) - promoted there together (they only ever call each
# other) once setup-nginx.ps1/setup-iis.ps1 needed the identical DELTA
# stop/start/verify sequence to restart DELTA after a successful reverse
# proxy configuration, so a freshly-synchronized PUBLIC_URL (or any other
# future runtime .env change) actually takes effect - Node only reads
# .env at startup. See that file's own section header for the full
# rationale; behavior here is unchanged.

# ---------------------------------------------------------------------------
# Deployment safety (installer v1.0.14): artifact contract, database
# preflight, verified backups, activation check, failure recovery
#
# The order the orchestration block enforces:
#
#   1. Update-DeltaRuntimeArtifact        artifact STAGED in the installer
#                                         folder - nothing on the server
#                                         has changed yet
#   2. Assert-DeltaStagedArtifactContract its database contract is valid
#   3. Invoke-DeltaEarlyDatabasePreflight read-only: the existing database
#                                         (from the deployed .env) can be
#                                         carried to the artifact's schema
#                                         - checked while DELTA still runs
#   4. Suspend ... Install-PostGIS        prerequisites only
#   5. Resolve-DeltaDatabasePlan          authoritative database decision
#                                         and plan, then verified backups
#                                         (New-DeltaDeploymentBackup)
#   6. Install-DeltaRuntime ...           first change to the deployment
#   7. Complete-DatabaseSetup             carries the plan out (one
#                                         transaction, verified)
#   8. start + Confirm-DeltaRuntimeStarted + Confirm-DeltaDeploymentActivated
#                                         only now is it reported as done
#
# A failure anywhere is handled by Invoke-DeltaFailureRecovery from the
# top-level catch, using $Script:DeltaDeploymentState.
# ---------------------------------------------------------------------------

function New-DeltaDeploymentState {
    return [ordered]@{
        ArtifactStaged          = $false
        ArtifactVersion         = $null
        ArtifactSchema          = $null
        DeployedVersionBefore   = $null
        AppWasRunning           = $false
        AppStopped              = $false
        StoppedLaunchMode       = $null    # Service | Legacy: how the DELTA this run stopped was running
        DatabaseName            = $null
        DatabaseVersionBefore   = $null
        DatabaseAction          = $null
        BackupDirectory         = $null
        DatabaseBackup          = $null
        RuntimeBackup           = $null
        FreshMoveBackup         = $null
        FilesReplaced           = $false
        DatabaseMutationStarted = $false
        DatabaseChanged         = $false
        PostChainApplied        = @()      # post-chain ledger rows this run committed (e.g. disable_published_super_admin_seeds)
        DatabaseCreated         = $false
        DatabaseVersionAfter    = $null
        Activated               = $false
        RuntimeRestored         = $false
        RuntimeRestoreError     = $null
        RestoredLaunchMode      = $null
        AppRestart              = $null    # Restarted | Failed | NotAttempted | NotApplicable (Resume-DeltaAfterFailureRecovery)
        AppRestartReason        = $null
    }
}

function Get-DeltaDeployedRuntimeVersion {
    param([Parameter(Mandatory)][string]$AppRoot)
    if (-not (Test-Path -LiteralPath (Join-Path -Path $AppRoot -ChildPath 'package.json'))) { return $null }
    return (Get-DeltaRuntimeLocalVersion -RuntimeDirectory $AppRoot)
}

function Assert-DeltaStagedArtifactContract {
    <#
      Validates the STAGED artifact (the installer folder's
      dts_shared_binary, as Update-DeltaRuntimeArtifact left it) before
      anything on the server is touched, and states plainly that it is
      staged, not deployed. An invalid contract stops setup here, with DELTA
      still running exactly as before.
    #>
    Show-Section -Title 'DELTA Runtime Artifact Verification'

    $contract = Get-DeltaArtifactSchemaContract -RuntimeDirectory $Script:DeltaRuntimeSourceDirectory
    if (-not $contract.IsValid) {
        Stop-Setup @"
The DELTA runtime artifact staged at $($Script:DeltaRuntimeSourceDirectory) does not carry a valid database migration contract:

$(Format-DeltaSchemaContractErrors -Contract $contract)

Nothing on this server has been changed: the artifact is only staged in the installer folder, and no DELTA files, configuration or database were touched.
"@
    }

    $Script:DeltaArtifactContract = $contract
    if ($Script:DeltaDeploymentState) {
        $Script:DeltaDeploymentState.ArtifactStaged  = $true
        $Script:DeltaDeploymentState.ArtifactVersion = $contract.PackageVersion
        $Script:DeltaDeploymentState.ArtifactSchema  = $contract.TargetSchemaVersion
    }

    Write-Success '    Artifact database contract verified.'
    Write-Detail "Staged at       : $($Script:DeltaRuntimeSourceDirectory) (staged only - not deployed yet)"
    Write-Detail "Runtime version : $(if ($contract.PackageVersion) { $contract.PackageVersion } else { '(unreadable package.json)' })"
    Write-Detail "Target schema   : $($contract.TargetSchemaVersion)"
    Write-Detail "Migrates from   : $(if (@($contract.UpgradableVersions).Count) { @($contract.UpgradableVersions) -join ', ' } else { '(no migrations - fresh databases only)' })"
    if (@($contract.PostChainSteps).Count -gt 0) {
        Write-Detail "Post-chain steps: $((@($contract.PostChainSteps) | ForEach-Object { $_.File }) -join ', ')"
    }
    if ($contract.PackageVersion -and $contract.PackageVersion -ne $contract.TargetSchemaVersion) {
        Write-Detail "Note: the runtime version ($($contract.PackageVersion)) and its schema version ($($contract.TargetSchemaVersion)) differ - the database must match the schema version, which is what this installer checks."
    }
}

function Assert-DeltaDeployedArtifactMatchesStaged {
    <#
      The migration runs the DEPLOYED copy of the artifact's SQL. Refuses
      unless that copy carries exactly the contract verified on the staged
      artifact (same fingerprint over upgrade_database.sql, every step file
      and dts_db_schema.sql).
    #>
    if (-not $Script:DeltaArtifactContract) {
        Stop-Setup 'Internal error: the staged artifact contract was never verified.'
    }
    $deployed = Get-DeltaArtifactSchemaContract -RuntimeDirectory $Script:DeltaRuntimeRoot
    if (-not $deployed.IsValid -or $deployed.Fingerprint -ne $Script:DeltaArtifactContract.Fingerprint) {
        $why = if (-not $deployed.IsValid) { Format-DeltaSchemaContractErrors -Contract $deployed } else { '  - its database files differ from the staged artifact that was verified' }
        Stop-Setup "The deployed runtime at $($Script:DeltaRuntimeRoot) does not match the verified staged artifact, so the database was not touched:`n$why"
    }
}

function Invoke-DeltaEarlyDatabasePreflight {
    <#
      Read-only, and deliberately BEFORE Suspend-DeltaRuntimeForDeployment:
      when an existing deployment's .env names a database this machine can
      reach, its schema is checked against the staged artifact now, while
      DELTA is still serving. A database the artifact cannot carry to its
      schema (newer, unknown version, broken chain) stops setup here,
      before anything is stopped or changed.

      Best effort by design: no .env, no DATABASE_URL, no PostgreSQL client
      or a connection failure only defers the check to
      Resolve-DeltaDatabasePlan, which always runs before any application
      file is replaced and is the authoritative gate.
    #>
    Show-Section -Title 'DELTA Database Preflight (read-only)'

    $deployedVersion = Get-DeltaDeployedRuntimeVersion -AppRoot $Script:DeltaRuntimeRoot
    if ($Script:DeltaDeploymentState) { $Script:DeltaDeploymentState.DeployedVersionBefore = $deployedVersion }

    $envPath = Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath '.env'
    if (-not (Test-Path -LiteralPath $envPath)) {
        Write-Detail 'No existing DELTA configuration - nothing to check before deployment.'
        return
    }

    $url = ConvertFrom-DatabaseUrl -DatabaseUrl (Get-EnvFileValue -Path $envPath -Key 'DATABASE_URL')
    if (-not $url) {
        Write-Detail 'The existing .env has no usable DATABASE_URL - the database is checked later, before any file is replaced.'
        return
    }

    $pg = Find-PostgresInstallation
    if (-not $pg.Found -or -not $pg.PsqlPath) {
        Write-Detail 'No PostgreSQL client found yet - the database is checked later, before any file is replaced.'
        return
    }

    $connection = New-DeltaPgConnection -BinDirectory (Split-Path -Path $pg.PsqlPath -Parent) -PostgresHost $url.PostgresHost `
        -Port $url.Port -Username $url.Username -Password $url.Password
    $state = Get-DeltaDatabaseSchemaState -Connection $connection -DatabaseName $url.DatabaseName
    if (-not $state.Reachable -or $state.Error) {
        Write-Detail 'The database could not be reached with the existing configuration - it is checked later, before any file is replaced.'
        return
    }
    if (-not $state.Exists) {
        Write-Detail "Database '$($url.DatabaseName)' does not exist yet - it will be created."
        return
    }

    $pendingPost = @()
    if ($state.Initialized) {
        $postState = Get-DeltaPostChainState -Connection $connection -DatabaseName $url.DatabaseName -Contract $Script:DeltaArtifactContract
        if (-not $postState.Error) { $pendingPost = @($postState.Pending) }
    }
    $plan = Resolve-DeltaSchemaMigrationPlan -Contract $Script:DeltaArtifactContract -DatabaseExists $true `
        -DatabaseInitialized $state.Initialized -CurrentVersion $state.Version -PendingPostChainSteps $pendingPost

    Write-Detail "Deployed runtime : $(if ($deployedVersion) { $deployedVersion } else { '(unknown)' })"
    Write-Detail "Database         : $($url.DatabaseName), schema $(if ($state.Version) { $state.Version } else { '(none)' })"
    Write-Detail "Staged artifact  : runtime $($Script:DeltaArtifactContract.PackageVersion), schema $($Script:DeltaArtifactContract.TargetSchemaVersion)"

    if ($plan.Action -eq 'Blocked') {
        Stop-Setup @"
This DELTA runtime cannot be deployed against the existing database.

$($plan.Message)

Nothing has been changed: DELTA was not stopped, and no files, configuration or database were touched.
"@
    }
    Write-Success "    $($plan.Message)"
}

function Resolve-DeltaDatabasePlan {
    <#
      The authoritative database decision - after PostgreSQL/PostGIS are
      confirmed, BEFORE Install-DeltaRuntime replaces anything. Moved here
      from Complete-DatabaseSetup (installer v1.0.14):

        - which database: the existing .env's (Upgrade lifecycle, no
          prompt) or Read-DeltaDatabaseName
        - what to do with an existing one: always Upgrade on a reused
          PostgreSQL instance; otherwise Read-DeltaExistingDatabaseChoice,
          with Recreate gated by Confirm-DeltaDatabaseRecreate
        - the migration plan against the verified artifact contract.
          Blocked stops here. Keep is only accepted when the database is
          already at the artifact's schema - keeping an older or newer
          schema would activate a runtime that does not match it.

      Then takes the verified backups (New-DeltaDeploymentBackup) - also
      before anything is replaced.
    #>
    Show-Section -Title 'DELTA Database Preflight'

    $existingUrlComponents = Get-DeltaUpgradeDatabaseUrlComponents
    if ($existingUrlComponents) {
        Write-Host 'Existing DELTA database:'
        Write-Detail $existingUrlComponents.DatabaseName
        Write-Host ''
        Write-Detail 'Using database from the existing DELTA configuration.'
        $databaseName = $existingUrlComponents.DatabaseName
    }
    else {
        $databaseName = Read-DeltaDatabaseName -DefaultName $Script:DefaultDeltaDatabaseName
    }

    $superuserPassword = Get-CachedPostgresSuperuserPassword
    $connection = New-DeltaPgConnection -BinDirectory (Get-PostgresBinDirectory) -PostgresHost $Script:PostgresHost `
        -Port $Script:PostgresPort -Username $Script:PostgresSuperuser -Password $superuserPassword

    Write-Step "Checking database '$databaseName'..."
    $state = Get-DeltaDatabaseSchemaState -Connection $connection -DatabaseName $databaseName
    if (-not $state.Reachable) {
        Stop-Setup "Could not connect to PostgreSQL to check database '$databaseName': $(Get-PostgresConnectionFailureReason -ErrorMessage $state.Error)`n`nNo DELTA application files or data were changed."
    }
    if ($state.Error) {
        Stop-Setup "Could not read the schema state of database '$databaseName': $($state.Error)`n`nNo DELTA application files or data were changed."
    }

    $contract = $Script:DeltaArtifactContract
    $decision = 'Initialize'
    if ($state.Exists) {
        $decision = if ($Script:PostgresReuseMode) { 'Upgrade' } else { Read-DeltaExistingDatabaseChoice -DatabaseName $databaseName }
    }

    # Post-chain steps (DELTA 0.3.4 onward): which MANDATORY steps the
    # database has not recorded yet. A database at the target with one
    # pending is planned as a post-chain-only Migrate, so it gets the same
    # verified backup as any migration. An optional step's missing row
    # alone (official 0.3.4's skipped sweep) leaves it Current.
    $postState = $null
    if ($state.Exists -and $state.Initialized) {
        $postState = Get-DeltaPostChainState -Connection $connection -DatabaseName $databaseName -Contract $contract
        if ($postState.Error) {
            Stop-Setup "Could not read the post-chain ledger (delta_migrations.applied) of database '$databaseName': $($postState.Error)`n`nNo DELTA application files or data were changed."
        }
    }
    $pendingPost = if ($postState) { @($postState.Pending) } else { @() }

    $plan = Resolve-DeltaSchemaMigrationPlan -Contract $contract -DatabaseExists $state.Exists `
        -DatabaseInitialized $state.Initialized -CurrentVersion $state.Version -PendingPostChainSteps $pendingPost

    switch ($decision) {
        'Cancel' {
            Stop-Setup 'Installation canceled by user. No DELTA application files or data were changed.'
        }
        'Recreate' {
            if (-not (Confirm-DeltaDatabaseRecreate -DatabaseName $databaseName)) {
                Stop-Setup 'Database recreation canceled by user. No DELTA application files or data were changed.'
            }
            $plan = [pscustomobject]@{
                Action = 'Recreate'; Reason = $null; FromVersion = $state.Version; TargetVersion = $contract.TargetSchemaVersion
                Steps = @(); PostChainSteps = @(); PostChainOnly = $false
                Message = "The database will be backed up, dropped and created again at schema $($contract.TargetSchemaVersion)."
            }
        }
        'Keep' {
            if ($plan.Action -eq 'Migrate' -and $plan.PostChainOnly) {
                Stop-Setup @"
The database '$databaseName' cannot be kept unchanged with this runtime: it is at schema $($state.Version), but the runtime's post-chain step(s) $((@($plan.PostChainSteps) | ForEach-Object { $_.File }) -join ', ') have not been applied to it yet.

Choose "Upgrade" instead to apply them (with a verified backup first). No DELTA application files or data were changed.
"@
            }
            if ($plan.Action -ne 'Current') {
                Stop-Setup @"
The database '$databaseName' cannot be kept unchanged with this runtime: it is at schema $(if ($state.Version) { $state.Version } else { '(unknown)' }), and this runtime requires schema $($contract.TargetSchemaVersion).

Keeping it would activate application code that does not match its database. Choose "Upgrade" instead, or deploy a runtime artifact whose schema matches. No DELTA application files or data were changed.
"@
            }
        }
        default {
            if ($plan.Action -eq 'Blocked') {
                Stop-Setup @"
This DELTA runtime cannot be deployed against database '$databaseName'.

$($plan.Message)

Runtime version : $($contract.PackageVersion)
Target schema   : $($contract.TargetSchemaVersion)
Database schema : $(if ($state.Version) { $state.Version } else { '(none)' })

No DELTA application files or data were changed.
"@
            }
        }
    }

    $Script:DeltaDatabaseName     = $databaseName
    $Script:DeltaDatabaseDecision = $decision
    $Script:DeltaDatabasePlan     = $plan
    # The ledger before this run: Invoke-DeltaDatabaseUpgrade compares it
    # afterwards to tell whether a post-chain step (mandatory or optional)
    # committed a change.
    $Script:DeltaPostChainRecordedBefore = if ($postState) { @($postState.Recorded) } else { @() }
    if ($Script:DeltaDeploymentState) {
        $Script:DeltaDeploymentState.DatabaseName          = $databaseName
        $Script:DeltaDeploymentState.DatabaseVersionBefore = $state.Version
        $Script:DeltaDeploymentState.DatabaseAction        = $plan.Action
    }

    Write-Host ''
    Write-Host 'Database plan:'
    Write-Detail "Database       : $databaseName"
    Write-Detail "Current schema : $(if ($state.Exists) { if ($state.Version) { $state.Version } else { '(none)' } } else { '(database does not exist yet)' })"
    Write-Detail "Target schema  : $($contract.TargetSchemaVersion)"
    Write-Detail "Action         : $($plan.Action)"
    Write-Detail $plan.Message
    foreach ($step in @($plan.Steps)) {
        Write-Detail "  $($step.FromVersion) -> $($step.ToVersion)  ($($step.File))"
    }
    if ($plan.Action -eq 'Migrate') {
        foreach ($step in @($plan.PostChainSteps)) {
            Write-Detail "  post-chain: $($step.File) (mandatory, not yet recorded)"
        }
    }
    if ($postState -and @($postState.OptionalUnrecorded).Count -gt 0) {
        Write-Detail "Optional post-chain step(s) not recorded (not required, no input is asked for): $((@($postState.OptionalUnrecorded) | ForEach-Object { $_.LedgerName }) -join ', ')"
    }

    New-DeltaDeploymentBackup -Connection $connection
}

function Invoke-DeltaRobocopy {
    <#
      robocopy with this installer's fixed safety options; returns its exit
      code (0-7 = success, 8+ = failure). /XJ: never follow junctions.
      Robocopy also handles paths beyond MAX_PATH, which node_modules trees
      reach and Copy-Item in Windows PowerShell 5.1 does not.
    #>
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string[]]$Options,
        [string[]]$ExcludeDirectories = @()
    )
    $arguments = @($Source, $Destination) + $Options + @('/XJ', '/R:1', '/W:1', '/NP', '/NFL', '/NDL', '/NJH', '/NJS')
    if (@($ExcludeDirectories).Count -gt 0) { $arguments += @('/XD') + $ExcludeDirectories }
    $null = & robocopy.exe @arguments
    return $LASTEXITCODE
}

function Get-DeltaRuntimeBackupExclusions {
    param([Parameter(Mandatory)][string]$AppRoot)
    # uploads\ and logs\ are runtime data the deployment never replaces
    # (Install-DeltaRuntime only writes artifact files), so they stay in
    # place on every path and are never part of the runtime copy.
    return @((Join-Path -Path $AppRoot -ChildPath 'uploads'), (Join-Path -Path $AppRoot -ChildPath 'logs'))
}

function Get-DeltaRuntimeRestoreExclusions {
    param([Parameter(Mandatory)][string]$AppRoot)
    # The file mirror additionally leaves service\ (the installer-managed
    # DeltaApp/WinSW directory) alone: whether a service belongs to the
    # restored deployment at all is decided separately, by
    # Restore-DeltaServiceLaunchMode - mirroring a legacy backup that has no
    # service\ would otherwise delete the executable a registered service
    # still points at.
    return @(Get-DeltaRuntimeBackupExclusions -AppRoot $AppRoot) + @(Join-Path -Path $AppRoot -ChildPath 'service')
}

function Format-DeltaRobocopyExclusions {
    <# The /XD arguments of a printed robocopy command: each path double-quoted. #>
    param([Parameter(Mandatory)][string[]]$Paths)
    return (($Paths | ForEach-Object { '"' + $_ + '"' }) -join ' ')
}

function Backup-DeltaRuntimeFiles {
    <#
      Copies the deployed runtime - application files, node_modules, .env
      and, when the deployment is service-managed, its service\ directory;
      everything except uploads\ and logs\ - to $Destination, then verifies
      it: a second, list-only robocopy pass must find no file that differs
      (size/timestamp) or is missing. Throws on any failure.
    #>
    param(
        [Parameter(Mandatory)][string]$AppRoot,
        [Parameter(Mandatory)][string]$Destination
    )
    $exclude = Get-DeltaRuntimeBackupExclusions -AppRoot $AppRoot
    $copy = Invoke-DeltaRobocopy -Source $AppRoot -Destination $Destination -Options @('/E', '/COPY:DAT', '/DCOPY:DAT') -ExcludeDirectories $exclude
    if ($copy -ge 8) { throw "robocopy could not copy the runtime to $Destination (exit code $copy)." }
    $verify = Invoke-DeltaRobocopy -Source $AppRoot -Destination $Destination -Options @('/E', '/L') -ExcludeDirectories $exclude
    if ($verify -ne 0) { throw "The runtime backup at $Destination does not match $AppRoot (verification pass exit code $verify)." }
}

function Restore-DeltaRuntimeFiles {
    <#
      Puts a verified runtime backup back: mirrors it onto $AppRoot (files
      this run added are removed) while uploads\, logs\ and service\ are
      excluded, so they are neither overwritten nor purged. Verified the
      same way as the backup. Throws on any failure. The service\ directory
      and registration are handled by Restore-DeltaServiceLaunchMode.
    #>
    param(
        [Parameter(Mandatory)][string]$BackupPath,
        [Parameter(Mandatory)][string]$AppRoot
    )
    $exclude = Get-DeltaRuntimeRestoreExclusions -AppRoot $AppRoot
    $copy = Invoke-DeltaRobocopy -Source $BackupPath -Destination $AppRoot -Options @('/MIR', '/COPY:DAT', '/DCOPY:DAT') -ExcludeDirectories $exclude
    if ($copy -ge 8) { throw "robocopy could not restore $BackupPath to $AppRoot (exit code $copy)." }
    # Verification: every backed-up file must now be present and identical -
    # a list-only pass may find nothing to copy (bit 1), no mismatch (bit 4)
    # and no failure (bit 8). Bit 2 ("extras") is tolerated: robocopy always
    # sets it for the excluded directories that exist only on the
    # destination (checked directly, with and without /XX), and files the
    # failed deployment added were already purged by the /MIR pass above,
    # which reports a purge failure as 8+.
    $verify = Invoke-DeltaRobocopy -Source $BackupPath -Destination $AppRoot -Options @('/E', '/L') -ExcludeDirectories $exclude
    if (($verify -band 13) -ne 0) { throw "After the restore, $AppRoot still differs from $BackupPath (verification pass exit code $verify)." }
}

function Restore-DeltaServiceLaunchMode {
    <#
      Returns the DELTA launch mode to what the backed-up deployment used.
      The service definition is generated against the deployed node_modules
      (Resolve-DeltaServeCliPath), so a definition written for the NEW
      runtime does not start the restored one (for example, 0.2.3's
      @react-router/serve has no bin.cjs -> MODULE_NOT_FOUND restart loop).

        backup has service\   the deployment was service-managed: its own
                              service\ files are mirrored back; the
                              registration (same name and path) is kept.
                              Returns 'Service'.
        backup has none       the deployment was legacy (installer v1.0.11
                              and earlier): the service this run registered
                              is unregistered (Uninstall-DeltaWindowsService)
                              and its directory removed. Returns 'Legacy'.
      Throws on failure.
    #>
    param(
        [Parameter(Mandatory)][string]$BackupPath,
        [Parameter(Mandatory)][string]$AppRoot
    )
    $backupService = Join-Path -Path $BackupPath -ChildPath 'service'
    $liveService   = Join-Path -Path $AppRoot -ChildPath 'service'
    if (Test-Path -LiteralPath $backupService -PathType Container) {
        if (Test-DeltaServiceInstalled) { $null = Stop-DeltaWindowsService }
        $copy = Invoke-DeltaRobocopy -Source $backupService -Destination $liveService -Options @('/MIR', '/COPY:DAT', '/DCOPY:DAT')
        if ($copy -ge 8) { throw "robocopy could not restore the service files to $liveService (exit code $copy)." }
        return 'Service'
    }
    if (Test-DeltaServiceInstalled) {
        if (-not (Uninstall-DeltaWindowsService -AppRoot $AppRoot)) {
            throw "The $($Script:DeltaServiceName) service registered by this run could not be removed; remove it with: sc.exe delete $($Script:DeltaServiceName)"
        }
    }
    if (Test-Path -LiteralPath $liveService) {
        Remove-Item -LiteralPath $liveService -Recurse -Force -ErrorAction Stop
    }
    return 'Legacy'
}

function Get-DeltaStartCommandText {
    param([Parameter(Mandatory)][string]$AppRoot, [bool]$ServiceInstalled)
    if ($ServiceInstalled) { return "Start-Service -Name $($Script:DeltaServiceName)" }
    return "cd `"$AppRoot`"; .\start.bat"
}

function Get-DeltaFullRollbackCommands {
    <#
      The printed full rollback. Whether the restored deployment runs as a
      service is decided by the BACKUP (does it hold service\), not by what
      is registered now - see Restore-DeltaServiceLaunchMode.
    #>
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$AppRoot,
        [bool]$ServiceInstalled,
        [string]$BinDirectory,
        [string]$PostgresHost = 'localhost',
        [string]$Port = '5432',
        [string]$Username = 'postgres'
    )
    $backupHasService = [bool]($State.RuntimeBackup -and (Test-Path -LiteralPath (Join-Path -Path $State.RuntimeBackup -ChildPath 'service') -PathType Container))
    $lines = @()
    $lines += "  1. Stop DELTA: $(if ($ServiceInstalled) { "Stop-Service -Name $($Script:DeltaServiceName)" } else { 'stop the DELTA node process (or Stop-Service -Name ' + $Script:DeltaServiceName + ' if this run registered it)' })"
    if ($State.DatabaseBackup) {
        $pgRestore = if ($BinDirectory) { Join-Path -Path $BinDirectory -ChildPath 'pg_restore.exe' } else { 'pg_restore.exe' }
        $lines += "  2. Restore the database (recreates '$($State.DatabaseName)' from the backup; prompts for the PostgreSQL password):"
        $lines += "     & `"$pgRestore`" -h $PostgresHost -p $Port -U $Username -d postgres --clean --if-exists --create --exit-on-error `"$($State.DatabaseBackup.Path)`""
    }
    else {
        $lines += '  2. (No database backup was needed for this run.)'
    }
    if ($State.RuntimeBackup) {
        $exclude = Get-DeltaRuntimeRestoreExclusions -AppRoot $AppRoot
        $lines += '  3. Restore the application files (uploads\, logs\ and service\ are left in place):'
        $lines += "     robocopy `"$($State.RuntimeBackup)`" `"$AppRoot`" /MIR /XJ /XD $(Format-DeltaRobocopyExclusions -Paths $exclude)"
        if ($backupHasService) {
            $lines += '  4. Restore the service files of the previous deployment:'
            $lines += "     robocopy `"$(Join-Path -Path $State.RuntimeBackup -ChildPath 'service')`" `"$(Join-Path -Path $AppRoot -ChildPath 'service')`" /MIR /XJ"
            $lines += "  5. Start DELTA: $(Get-DeltaStartCommandText -AppRoot $AppRoot -ServiceInstalled $true)"
        }
        else {
            $lines += '  4. The previous deployment ran WITHOUT a Windows service. If this run registered the DeltaApp service, remove it'
            $lines += '     (its definition was generated for the new runtime and does not start the restored one):'
            $lines += "     sc.exe delete $($Script:DeltaServiceName); Remove-Item -LiteralPath `"$(Join-Path -Path $AppRoot -ChildPath 'service')`" -Recurse -Force"
            $lines += "  5. Start DELTA the way it ran before: $(Get-DeltaStartCommandText -AppRoot $AppRoot -ServiceInstalled $false)"
        }
    }
    else {
        $lines += '  3. (No application files existed before this run.)'
        $lines += "  4. Start DELTA: $(Get-DeltaStartCommandText -AppRoot $AppRoot -ServiceInstalled $ServiceInstalled)"
    }
    return $lines
}
function New-DeltaDeploymentBackup {
    <#
      Verified backups before the first change to the deployment, under
      <AppRoot>-backups\<timestamp>\:
        runtime\        the deployed runtime (Backup-DeltaRuntimeFiles) -
                        whenever one exists
        <db>.dump       pg_dump -Fc, proven readable (Backup-DeltaDatabase)
                        - whenever the database will be migrated or dropped
        RECOVERY.txt    the full-rollback commands for exactly these files
      Any backup failure stops setup here - no deployment proceeds without
      the backup it needs. A fresh install with nothing deployed and no
      existing database needs none.
    #>
    param([Parameter(Mandatory)]$Connection)

    $plan = $Script:DeltaDatabasePlan
    $needDatabase = $plan.Action -in @('Migrate', 'Recreate')
    $runtimeExists = Test-Path -LiteralPath (Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath 'package.json')

    if (-not $needDatabase -and -not $runtimeExists) {
        Write-Detail 'Nothing deployed yet and no existing database to change - no backup needed.'
        return
    }

    Show-Section -Title 'Pre-deployment Backup'
    $backupDirectory = Join-Path -Path "$($Script:DeltaRuntimeRoot)-backups" -ChildPath (Get-Date -Format 'yyyy-MM-dd-HHmmss')
    try {
        New-Item -ItemType Directory -Path $backupDirectory -Force -ErrorAction Stop | Out-Null
    }
    catch {
        Stop-Setup "Could not create the backup directory $($backupDirectory): $($_.Exception.Message)`n`nNo DELTA application files or data were changed."
    }
    if ($Script:DeltaDeploymentState) { $Script:DeltaDeploymentState.BackupDirectory = $backupDirectory }
    Write-Detail "Backup directory: $backupDirectory"

    if ($runtimeExists) {
        $runtimeBackup = Join-Path -Path $backupDirectory -ChildPath 'runtime'
        Write-Step "Backing up the deployed runtime ($(Get-DeltaDeployedRuntimeVersion -AppRoot $Script:DeltaRuntimeRoot))..."
        try {
            Backup-DeltaRuntimeFiles -AppRoot $Script:DeltaRuntimeRoot -Destination $runtimeBackup
        }
        catch {
            Stop-Setup "The application backup failed, so the deployment was not started: $($_.Exception.Message)`n`nNo DELTA application files or data were changed."
        }
        if ($Script:DeltaDeploymentState) { $Script:DeltaDeploymentState.RuntimeBackup = $runtimeBackup }
        Write-Success '    Runtime backup verified.'
        # The copy of .env (and its .env.bak-* files) holds DATABASE_URL and
        # SESSION_SECRET; robocopy does not copy ACLs, so it is restricted here.
        Protect-DeltaEnvironmentFiles -Directory $runtimeBackup
    }

    if ($needDatabase) {
        $dumpPath = Join-Path -Path $backupDirectory -ChildPath "$($Script:DeltaDatabaseName).dump"
        Write-Step "Backing up database '$($Script:DeltaDatabaseName)' (pg_dump)..."
        $backup = Backup-DeltaDatabase -Connection $Connection -DatabaseName $Script:DeltaDatabaseName -DestinationFile $dumpPath
        if (-not $backup.Succeeded) {
            Stop-Setup "The database backup failed, so the deployment was not started: $($backup.Error)`n`nNo DELTA application files or data were changed."
        }
        if ($Script:DeltaDeploymentState) { $Script:DeltaDeploymentState.DatabaseBackup = $backup }
        Write-Success ('    Database backup verified ({0:N1} MB, schema {1}, SHA-256 {2}).' -f ($backup.SizeBytes / 1MB), $backup.SchemaVersion, $backup.Sha256)
    }

    if ($Script:DeltaDeploymentState) {
        $recoveryLines = @(
            "DELTA pre-deployment backup - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
            "Installer version : $($Script:DeltaInstallerVersion)"
            "Application       : $($Script:DeltaRuntimeRoot)"
            "Runtime before    : $($Script:DeltaDeploymentState.DeployedVersionBefore)"
            "Runtime deploying : $($Script:DeltaArtifactContract.PackageVersion) (schema $($Script:DeltaArtifactContract.TargetSchemaVersion))"
            "Database          : $($Script:DeltaDatabaseName), schema $($Script:DeltaDeploymentState.DatabaseVersionBefore), plan $($plan.Action)"
            ''
            'Full rollback to the state before this run (database AND files together -'
            'never the files alone once the database has been migrated):'
        ) + (Get-DeltaFullRollbackCommands -State $Script:DeltaDeploymentState -AppRoot $Script:DeltaRuntimeRoot `
                -ServiceInstalled (Test-DeltaServiceInstalled) -BinDirectory $Connection.BinDirectory `
                -PostgresHost $Connection.PostgresHost -Port $Connection.Port -Username $Connection.Username)
        Set-Content -LiteralPath (Join-Path -Path $backupDirectory -ChildPath 'RECOVERY.txt') -Value $recoveryLines -Encoding UTF8
        Write-Detail "Recovery instructions: $(Join-Path -Path $backupDirectory -ChildPath 'RECOVERY.txt')"
    }
}

function Confirm-DeltaDeploymentActivated {
    <#
      The last gate before anything is reported as done, after
      Confirm-DeltaRuntimeStarted proved process, port and HTTP. Verifies
      the facts the deployment claims: the deployed runtime IS the verified
      artifact (same database contract fingerprint and package version),
      the database IS at the artifact's schema with every post-chain step
      recorded in delta_migrations.applied, and, when service-managed, the
      service is running. Only then is the deployment "activated".

      If the operator left an existing instance running instead of
      restarting it, the new deployment is not active: that is reported as
      pending - unless the database was migrated, because then the
      still-running process is the previous version on the new schema, and
      that is a failure, not a pending success.
    #>
    Show-Section -Title 'Deployment Verification'

    $state = $Script:DeltaDeploymentState
    if ($Script:DeltaSkipManagedInstanceRestart) {
        if ($state -and $state.DatabaseChanged) {
            Stop-Setup "The database was migrated to schema $($Script:DeltaArtifactContract.TargetSchemaVersion), but the previously running DELTA instance was left running instead of being restarted. That process is the previous version running against the new schema. Restart DELTA now so the deployed version $($Script:DeltaArtifactContract.PackageVersion) is the one serving: $(Get-DeltaStartCommandText -AppRoot $Script:DeltaRuntimeRoot -ServiceInstalled (Test-DeltaServiceInstalled))"
        }
        Write-Host 'Deployment completed but NOT activated: the existing DELTA instance was left running.' -ForegroundColor Yellow
        return
    }

    $deployed = Get-DeltaArtifactSchemaContract -RuntimeDirectory $Script:DeltaRuntimeRoot
    if (-not $deployed.IsValid -or $deployed.Fingerprint -ne $Script:DeltaArtifactContract.Fingerprint -or
        $deployed.PackageVersion -ne $Script:DeltaArtifactContract.PackageVersion) {
        Stop-Setup "Deployment verification failed: the runtime at $($Script:DeltaRuntimeRoot) (version $($deployed.PackageVersion)) is not the verified artifact (version $($Script:DeltaArtifactContract.PackageVersion))."
    }

    $connection = New-DeltaPgConnection -BinDirectory (Get-PostgresBinDirectory) -PostgresHost $Script:PostgresHost `
        -Port $Script:PostgresPort -Username $Script:PostgresSuperuser -Password (Get-CachedPostgresSuperuserPassword)
    $db = Get-DeltaDatabaseSchemaState -Connection $connection -DatabaseName $Script:DeltaDatabaseName
    if ($db.Version -ne $Script:DeltaArtifactContract.TargetSchemaVersion) {
        Stop-Setup "Deployment verification failed: database '$($Script:DeltaDatabaseName)' is at schema '$($db.Version)', but the deployed runtime requires $($Script:DeltaArtifactContract.TargetSchemaVersion)."
    }
    $post = Get-DeltaPostChainState -Connection $connection -DatabaseName $Script:DeltaDatabaseName -Contract $Script:DeltaArtifactContract
    if ($post.Error -or @($post.Pending).Count -gt 0) {
        $what = if ($post.Error) { "its post-chain ledger could not be read: $($post.Error)" } else { "post-chain step(s) are not recorded in delta_migrations.applied: $((@($post.Pending) | ForEach-Object { $_.LedgerName }) -join ', ')" }
        Stop-Setup "Deployment verification failed: database '$($Script:DeltaDatabaseName)' is at schema $($db.Version), but $what."
    }

    if (Test-DeltaServiceInstalled) {
        $service = Get-Service -Name $Script:DeltaServiceName -ErrorAction SilentlyContinue
        if (-not $service -or $service.Status -ne 'Running') {
            Stop-Setup "Deployment verification failed: the $($Script:DeltaServiceName) service is not running (status: $(if ($service) { $service.Status } else { 'not found' }))."
        }
    }

    if ($state) {
        $state.Activated = $true
        $state.DatabaseVersionAfter = $db.Version
    }
    Write-Success '    Deployment verified and active.'
    Write-Detail "Runtime : $($deployed.PackageVersion) at $($Script:DeltaRuntimeRoot)"
    Write-Detail "Schema  : $($db.Version) (database $($Script:DeltaDatabaseName))"
    $mandatory = @(Get-DeltaMandatoryPostChainSteps -Contract $Script:DeltaArtifactContract)
    if ($mandatory.Count -gt 0) {
        Write-Detail "Ledger  : $(($mandatory | ForEach-Object { $_.LedgerName }) -join ', ') recorded"
    }
    if (@($post.OptionalUnrecorded).Count -gt 0) {
        Write-Detail "Optional: $((@($post.OptionalUnrecorded) | ForEach-Object { $_.LedgerName }) -join ', ') not applied (not required)"
    }
    if (Test-DeltaServiceInstalled) { Write-Detail "Service : $($Script:DeltaServiceName) running" }
    Write-Detail 'HTTP    : responding'
}

function Get-DeltaRecoveryGuidance {
    <#
      Pure: the operator-facing recovery text for wherever this run
      stopped, from $State alone. The rule it encodes: application files
      are only ever restored ON THEIR OWN while the database is verified
      unchanged. Once the database has changed, the only rollback offered
      is database and files together - or fixing forward.
    #>
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$AppRoot,
        [bool]$ServiceInstalled,
        [string]$BinDirectory,
        [string]$PostgresHost = 'localhost',
        [string]$Port = '5432',
        [string]$Username = 'postgres'
    )

    $start = Get-DeltaStartCommandText -AppRoot $AppRoot -ServiceInstalled $ServiceInstalled
    $lines = @('What this run changed, and how to recover:', '')

    if ($State.Activated) {
        $lines += "The new deployment is already active and verified (runtime $($State.ArtifactVersion), schema $($State.DatabaseVersionAfter)). Only a later step failed - fix the cause shown above and re-run setup.ps1."
    }
    elseif ($State.DatabaseChanged) {
        $from = if ($State.DatabaseVersionBefore) { $State.DatabaseVersionBefore } else { '(new)' }
        $now  = if ($State.DatabaseVersionAfter) { $State.DatabaseVersionAfter } else { '(unknown)' }
        $lines += "DATABASE CHANGED: '$($State.DatabaseName)' went from schema $from to $now. The new runtime is deployed but NOT activated."
        $lines += 'Do NOT restore the previous application files on their own - the previous version does not match the changed database.'
        $lines += ''
        $lines += 'Option A (recommended) - fix forward: resolve the cause shown above, then re-run setup.ps1 and choose Update DELTA. It finds the database already at the new schema and finishes the deployment.'
        $lines += ''
        $lines += 'Option B - full rollback, database AND files together:'
        $applied = @()
        try { $applied = @($State.PostChainApplied | Where-Object { $_ }) } catch { $applied = @() }   # StrictMode: absent on older state shapes
        if ($applied.Count -gt 0) {
            $lines += "  SECURITY NOTE: this run also applied $($applied -join ', '). Restoring the database backup UNDOES that: super-admin accounts it disabled (for example, passwords still at a published release seed) can log in again, and an older DELTA version may not refuse the former default password at sign-in. Prefer Option A; after a rollback, set new super-admin passwords before exposing DELTA again."
        }
        $lines += Get-DeltaFullRollbackCommands -State $State -AppRoot $AppRoot -ServiceInstalled $ServiceInstalled `
            -BinDirectory $BinDirectory -PostgresHost $PostgresHost -Port $Port -Username $Username
    }
    else {
        if ($State.DatabaseMutationStarted) {
            $lines += "The database migration failed and was ROLLED BACK: '$($State.DatabaseName)' is verified unchanged at schema $($State.DatabaseVersionBefore)."
            $lines += 'That includes the new version''s super-admin remediations: none of them was applied, so the previous version runs with its accounts exactly as before this run.'
        }
        elseif ($State.DatabaseCreated) {
            $lines += "A NEW database '$($State.DatabaseName)' was created by this run. It holds no previous data; re-running setup.ps1 will offer to upgrade, recreate or keep it."
        }
        else {
            $lines += 'The DELTA database was not changed.'
        }

        if ($State.FilesReplaced) {
            if ($State.RuntimeRestored) {
                $lines += "The previous application files were RESTORED automatically from the verified backup ($($State.RuntimeBackup)), so the deployment again matches the unchanged database. Launch mode restored: $(if ($State.RestoredLaunchMode -eq 'Legacy') { 'legacy (no Windows service), as before this run' } else { 'the previous DeltaApp service files' })."
            }
            elseif ($State.RuntimeBackup) {
                $lines += 'The new application files were deployed, and could not be restored automatically.'
                if ($State.RuntimeRestoreError) { $lines += "  ($($State.RuntimeRestoreError))" }
                $exclude = Get-DeltaRuntimeRestoreExclusions -AppRoot $AppRoot
                $lines += 'Restore them (safe - the database is unchanged), then return the launch mode to the previous one (see RECOVERY.txt step 4):'
                $lines += "  robocopy `"$($State.RuntimeBackup)`" `"$AppRoot`" /MIR /XJ /XD $(Format-DeltaRobocopyExclusions -Paths $exclude)"
            }
            elseif ($State.FreshMoveBackup) {
                $lines += "The previous deployment was moved to $($State.FreshMoveBackup) (Completely fresh installation) and is untouched there."
            }
            else {
                $lines += 'This was a first deployment - there were no previous application files to restore.'
            }
        }
        else {
            $lines += 'The deployed DELTA application files were not changed.'
            if ($State.ArtifactStaged -and $State.ArtifactVersion) {
                $lines += "The new runtime $($State.ArtifactVersion) was only STAGED in the installer folder - it was not deployed."
            }
        }

        if ($State.AppStopped) {
            $lines += ''
            $restartReason = if ($State.AppRestartReason) { $State.AppRestartReason } else { 'no automatic restart was attempted' }
            switch ($State.AppRestart) {
                'Restarted' {
                    $lines += "DELTA was stopped for this update and has been RESTARTED on the restored previous version: $($State.AppRestartReason)."
                }
                'Failed' {
                    $lines += 'RECOVERY INCOMPLETE: the database and the previous application files are restored and verified, but restarting DELTA FAILED:'
                    $lines += "  $($State.AppRestartReason)"
                    $lines += "DELTA is NOT running now. Check the startup logs, then start it: $start"
                }
                default {
                    $lines += "DELTA was stopped for this update and is NOT running now. It was not restarted automatically because $restartReason."
                    $lines += "Start it when it is safe to: $start"
                }
            }
        }
        elseif ($State.AppWasRunning) {
            $lines += ''
            $lines += 'DELTA was not stopped - it is still running as before.'
        }
    }

    if ($State.BackupDirectory) {
        $lines += ''
        $lines += "Backups and RECOVERY.txt: $($State.BackupDirectory)"
    }
    return $lines
}

function Resume-DeltaAfterFailureRecovery {
    <#
      After Invoke-DeltaFailureRecovery restored the previous application
      files, restarts the DELTA that THIS run stopped - but only when every
      fact proves the restored deployment is exactly the pair that was
      running before (fail closed otherwise):

        - this run stopped a running DELTA (AppWasRunning and AppStopped),
          and it was running as the DeltaApp service (StoppedLaunchMode);
        - the previous files were restored AND verified (RuntimeRestored),
          or were never replaced (the failure came before deployment);
        - the database is verified unchanged (not DatabaseChanged, not
          Activated) and, read again now, is at the schema it had before;
        - the restored runtime's package version is the one deployed before;
        - the restored launch mode is the DeltaApp service, still registered.

      Then the service is started and health-checked by the same
      Confirm-DeltaRuntimeStarted used for a deployment (process, port,
      HTTP). Result in $State.AppRestart: Restarted | Failed (a restart was
      attempted and did not come up healthy - reported as recovery
      incomplete) | NotAttempted (a precondition is not proven; the reason
      is in AppRestartReason) | NotApplicable (DELTA was not running before
      this run: it stays stopped). Never throws and never prompts: the
      database is read only with the credential this run already holds.

      A legacy deployment (no DeltaApp service, installer v1.0.11 and
      earlier) is never started by the installer, and no service is created
      for it: Restore-DeltaServiceLaunchMode has already removed the one
      this run registered, and its start command is printed instead.
      (Found in testing: a service-managed 0.3.3 update failed
      at the remediation, was rolled back and restored, and was left
      Stopped.)
    #>
    param([Parameter(Mandatory)]$State, [AllowNull()][string]$AppRoot)

    $set = { param($result, $reason) $State.AppRestart = $result; $State.AppRestartReason = $reason }
    # StrictMode-safe reads: none of these is guaranteed to be set when a run fails early.
    $scriptValue = { param($name) Get-Variable -Name $name -Scope Script -ValueOnly -ErrorAction SilentlyContinue }
    $pgPassword = & $scriptValue 'PostgresSuperuserPassword'
    if (-not ($State.AppWasRunning -and $State.AppStopped)) { & $set 'NotApplicable' 'DELTA was not running before this run'; return }
    if (-not $AppRoot) { & $set 'NotAttempted' 'the application directory is not known'; return }
    if ($State.FilesReplaced -and -not $State.RuntimeRestored) { & $set 'NotAttempted' 'the previous application files were not restored and verified'; return }
    if ($State.FreshMoveBackup) { & $set 'NotAttempted' 'the previous deployment was moved aside (Completely fresh installation)'; return }
    if ($State.DatabaseChanged -or $State.Activated) { & $set 'NotAttempted' 'the database is not verified unchanged'; return }
    if ($State.StoppedLaunchMode -ne 'Service' -or ($State.FilesReplaced -and $State.RestoredLaunchMode -ne 'Service')) { & $set 'NotAttempted' 'the previous deployment ran without the DeltaApp service (legacy launch mode), which the installer does not start'; return }
    if (& $scriptValue 'DeltaSkipManagedInstanceRestart') { & $set 'NotAttempted' 'restarting DELTA was declined for this run'; return }

    $serviceInstalled = $false
    try { $serviceInstalled = [bool](Test-DeltaServiceInstalled) } catch { & $set 'NotAttempted' "the $($Script:DeltaServiceName) service state could not be read: $($_.Exception.Message)"; return }
    if (-not $serviceInstalled) { & $set 'NotAttempted' "the $($Script:DeltaServiceName) service is not registered"; return }

    $runtime = $null
    try { $runtime = Get-DeltaDeployedRuntimeVersion -AppRoot $AppRoot } catch { $runtime = $null }
    if (-not $State.DeployedVersionBefore -or -not $runtime -or $runtime -ne $State.DeployedVersionBefore) {
        & $set 'NotAttempted' "the restored runtime ($(if ($runtime) { $runtime } else { 'unreadable' })) is not verified to be the one deployed before this run ($(if ($State.DeployedVersionBefore) { $State.DeployedVersionBefore } else { 'unknown' }))"
        return
    }

    if (-not $State.DatabaseName -or -not $State.DatabaseVersionBefore) { & $set 'NotAttempted' 'the database schema before this run is not known'; return }
    if (-not $pgPassword) { & $set 'NotAttempted' "database '$($State.DatabaseName)' could not be re-checked (no PostgreSQL credential was collected in this run)"; return }
    $dbVersion = $null; $dbError = $null
    try {
        $bin = $null
        $pg = Find-PostgresInstallation
        if ($pg.Found -and $pg.PsqlPath) { $bin = Split-Path -Path $pg.PsqlPath -Parent }
        if (-not $bin) { throw 'psql.exe was not found' }
        $connection = New-DeltaPgConnection -BinDirectory $bin -PostgresHost (& $scriptValue 'PostgresHost') -Port (& $scriptValue 'PostgresPort') `
            -Username (& $scriptValue 'PostgresSuperuser') -Password $pgPassword
        $db = Get-DeltaDatabaseSchemaState -Connection $connection -DatabaseName $State.DatabaseName
        if ($db.Error) { $dbError = $db.Error } elseif (-not $db.Exists -or -not $db.Initialized) { $dbError = 'the database or its dts_system_info table is missing' } else { $dbVersion = $db.Version }
    }
    catch { $dbError = $_.Exception.Message }
    if ($dbVersion -ne $State.DatabaseVersionBefore) {
        & $set 'NotAttempted' "database '$($State.DatabaseName)' could not be verified at schema $($State.DatabaseVersionBefore) ($(if ($dbError) { $dbError } else { "read: $dbVersion" }))"
        return
    }

    Write-Host ''
    Write-Step "Restarting DELTA: runtime $runtime on database schema $dbVersion, both verified as before this run..."
    try {
        if (-not (& $scriptValue 'DeltaBackendPort')) {
            if (-not (& $scriptValue 'DeltaEnvPath')) { $Script:DeltaEnvPath = Join-Path -Path $AppRoot -ChildPath '.env' }
            Resolve-DeltaBackendPort
        }
        Start-DeltaWindowsService
        Confirm-DeltaRuntimeStarted
        $service = Get-Service -Name $Script:DeltaServiceName -ErrorAction SilentlyContinue
        if (-not $service -or $service.Status -ne 'Running') { throw "the $($Script:DeltaServiceName) service is $(if ($service) { $service.Status } else { 'not found' }) after startup" }
        & $set 'Restarted' "runtime $runtime on schema $dbVersion; $($Script:DeltaServiceName) running; HTTP responding on port $($Script:DeltaBackendPort)"
        Write-Success '    DELTA restarted on the restored version and responding.'
    }
    catch {
        & $set 'Failed' "$($_.Exception.Message)"
        Write-Host "    Automatic restart FAILED: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

function Invoke-DeltaFailureRecovery {
    <#
      Called from the top-level catch. Never throws. The one automatic
      action it may take: when the new runtime files were deployed but the
      database is verified unchanged and nothing was activated, the
      verified runtime backup is restored, because then the restored files
      match the database exactly. Code is never rolled back on its own
      against a changed database. Then prints Get-DeltaRecoveryGuidance.
    #>
    $state = $Script:DeltaDeploymentState
    # Only the install/update flow has anything to recover; a failed
    # main-menu action (restart, e-mail settings, ...) never reached it.
    if (-not $state -or -not $state.ArtifactStaged) { return }

    try {
        if ($state.FilesReplaced -and $state.RuntimeBackup -and -not $state.DatabaseChanged -and -not $state.Activated) {
            Write-Host ''
            Write-Step 'Restoring the previous application files (the database is unchanged)...'
            try {
                # A failure during startup validation can leave the NEW
                # version running (or a supervisor restarting it) out of the
                # very files about to be replaced - stop it first, the same
                # way Suspend-DeltaRuntimeForDeployment does.
                if ($state.FilesReplaced -and (Test-DeltaServiceInstalled)) { $null = Stop-DeltaWindowsService }
                Stop-RunningDeltaInstance -DeltaRuntimeRoot $Script:DeltaRuntimeRoot
                Restore-DeltaRuntimeFiles -BackupPath $state.RuntimeBackup -AppRoot $Script:DeltaRuntimeRoot
                # The restored .env is exactly the previous one (previous
                # SESSION_SECRET included), but robocopy does not restore its
                # ACL: restrict it again, with Read for the service account
                # that starts DELTA from it.
                Protect-DeltaEnvironmentFiles -Directory $Script:DeltaRuntimeRoot -ReadAccounts $(if (Test-DeltaServiceInstalled) { @($Script:DeltaServiceAccount) } else { @() })
                $state.RestoredLaunchMode = Restore-DeltaServiceLaunchMode -BackupPath $state.RuntimeBackup -AppRoot $Script:DeltaRuntimeRoot
                $state.RuntimeRestored = $true
                Write-Success '    Previous application files restored and verified.'
            }
            catch {
                $state.RuntimeRestoreError = $_.Exception.Message
                Write-Host "    Automatic restore failed: $($_.Exception.Message)" -ForegroundColor Yellow
            }
        }

        # Restart only what this run stopped, only once the restored pair is
        # verified (Resume-DeltaAfterFailureRecovery); never throws.
        if ($state.AppStopped -and -not $state.Activated) {
            try { Resume-DeltaAfterFailureRecovery -State $state -AppRoot $Script:DeltaRuntimeRoot }
            catch { $state.AppRestart = 'Failed'; $state.AppRestartReason = $_.Exception.Message }
        }

        $bin = $null
        try { $pg = Find-PostgresInstallation; if ($pg.Found -and $pg.PsqlPath) { $bin = Split-Path -Path $pg.PsqlPath -Parent } } catch { $bin = $null }
        $serviceInstalled = $false
        try { $serviceInstalled = [bool](Test-DeltaServiceInstalled) } catch { $serviceInstalled = $false }

        $guidance = Get-DeltaRecoveryGuidance -State $state -AppRoot $Script:DeltaRuntimeRoot -ServiceInstalled $serviceInstalled `
            -BinDirectory $bin -PostgresHost $Script:PostgresHost -Port $Script:PostgresPort -Username $Script:PostgresSuperuser

        Write-Host ''
        foreach ($line in $guidance) { Write-Host $line -ForegroundColor Yellow }

        if ($state.BackupDirectory -and (Test-Path -LiteralPath $state.BackupDirectory)) {
            Add-Content -LiteralPath (Join-Path -Path $state.BackupDirectory -ChildPath 'RECOVERY.txt') -Encoding UTF8 -Value (@('', "---- Setup stopped at $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ----") + $guidance)
        }
    }
    catch {
        Write-Host "Recovery guidance could not be produced: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

function Initialize-Setup {
    Show-Section -Title 'DELTA Windows Installer' -Subtitle "Version $Script:DeltaInstallerVersion"

    # Install logs live under %TEMP% (ephemeral, per-run detail); cached
    # installer binaries live under .\installers (persistent, see
    # $Script:InstallersDirectory) - each phase's Get-*Installer function
    # creates that one when it's first needed.
    if (-not (Test-Path -Path $Script:WorkingDirectory)) {
        New-Item -Path $Script:WorkingDirectory -ItemType Directory -Force | Out-Null
    }
}

function Resolve-DeltaAppRoot {
    <#
      The first interactive step of installation: asks where DELTA
      should be deployed, defaulting to $Script:DefaultDeltaRuntimeRoot
      (C:\DELTA) on a bare Enter, and sets $Script:DeltaRuntimeRoot to
      the answer. Every later phase - runtime deployment, dependency
      install, .env generation, uploads/logs, the eventual Windows
      Service working directory - reads $Script:DeltaRuntimeRoot rather
      than a literal path, so this is the *only* thing that needs to
      change to install DELTA somewhere else.

      Must run before Install-DeltaRuntime (the first consumer) - see
      lib\DeltaInstaller.Common.ps1 for why the default itself is a
      separate, fixed constant rather than something computed from
      $PSScriptRoot, and why $Script:DeltaRuntimeRoot is never assumed
      to be a stable value the way that default is.
    #>
    if ($Script:DeltaApprovedOperation -eq 'Update' -and $Script:DeltaApprovedAppRoot) {
        # Installer v1.0.14: the directory was detected and the update of it
        # confirmed on the first screen (Show-MainMenu) - not asked again.
        $Script:DeltaRuntimeRoot = $Script:DeltaApprovedAppRoot
    }
    else {
        $Script:DeltaRuntimeRoot = Read-DeltaAppRoot
    }

    Write-Host ''
    Write-Host 'DELTA application directory:'
    Write-Host $Script:DeltaRuntimeRoot
}

# ---------------------------------------------------------------------------
# Existing DELTA deployment lifecycle
# ---------------------------------------------------------------------------

function Get-ExistingDeltaDeploymentItems {
    <#
      Reports which of the operator-meaningful deployment artifacts -
      .env, uploads\, logs\ - actually exist under $Script:DeltaRuntimeRoot
      right now. Purely a detection helper: Resolve-ExistingDeltaDeployment
      uses it both to decide whether an existing-deployment prompt is
      warranted at all, and to render the "what was found" checklist when
      it is. Deliberately checks for these specific artifacts rather than
      just "does the directory exist" - an empty directory an operator
      pre-created has nothing worth protecting, and should be treated
      exactly like "no existing deployment" rather than triggering a
      prompt about data that was never actually there.
    #>
    return [ordered]@{
        '.env'    = Test-Path -LiteralPath (Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath '.env')
        'uploads' = Test-Path -LiteralPath (Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath 'uploads')
        'logs'    = Test-Path -LiteralPath (Join-Path -Path $Script:DeltaRuntimeRoot -ChildPath 'logs')
    }
}

function Read-DeltaDeploymentLifecycleChoice {
    <#
      Displays the existing-deployment summary and the three lifecycle
      options, returning 'Upgrade' | 'Recreate' | 'Fresh'. Bare Enter
      defaults to Upgrade (option 1, recommended) - the same "blank
      means the safe/recommended choice" convention Read-
      ExistingPostgresChoice already uses for the analogous PostgreSQL
      reuse decision.

      Deliberately plain ASCII markers ("[x]", "-"), not Unicode
      checkmark/bullet characters, matching every other console message
      in this installer - confirmed directly that a Unicode character
      here renders as mojibake (or drops entirely) once setup.ps1's
      output is piped/redirected rather than written straight to an
      interactive console host, which is a realistic way this script
      can be invoked, not just a theoretical edge case.
    #>
    param([Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$FoundItems)

    Write-Host ''
    Write-Host ('=' * $Script:BannerWidth)
    Write-Host 'Existing DELTA deployment detected'
    Write-Host ('=' * $Script:BannerWidth)
    Write-Host ''
    Write-Host 'Application directory:'
    Write-Host $Script:DeltaRuntimeRoot
    Write-Host ''
    Write-Host 'The following deployment data was found:'
    Write-Host ''
    foreach ($name in $FoundItems.Keys) {
        if ($FoundItems[$name]) {
            Write-Host "    [x] $name"
        }
    }
    Write-Host ''
    Write-Host 'Choose how you would like to continue:'
    Write-Host ''
    Write-Host '1) Upgrade existing deployment (Recommended)'
    Write-Host ''
    Write-Host '   - Preserve existing .env'
    Write-Host '   - Preserve uploads'
    Write-Host '   - Preserve logs'
    Write-Host '   - Replace DELTA application files'
    Write-Host '   - Update installer-managed environment variables only'
    Write-Host ''
    Write-Host '2) Recreate DELTA application'
    Write-Host ''
    Write-Host '   - Backup existing .env'
    Write-Host '   - Generate a new .env from .env.example'
    Write-Host '   - Replace DELTA application files'
    Write-Host '   - Preserve uploads'
    Write-Host '   - Preserve logs'
    Write-Host ''
    Write-Host '3) Completely fresh installation'
    Write-Host ''
    Write-Host '   WARNING' -ForegroundColor Yellow
    Write-Host ''
    Write-Host '   This will recreate the DELTA application directory.'
    Write-Host ''
    Write-Host '   Existing application configuration will be backed up before removal.'
    Write-Host ''
    Write-Host '   The following will be removed:'
    Write-Host ''
    Write-Host '       - .env'
    Write-Host '       - uploads'
    Write-Host '       - logs'
    Write-Host '       - runtime files'
    Write-Host ''

    while ($true) {
        $choice = Read-Host -Prompt 'Choose an option [1]'
        if ([string]::IsNullOrWhiteSpace($choice)) { $choice = '1' }

        switch ($choice.Trim()) {
            '1' { return 'Upgrade' }
            '2' { return 'Recreate' }
            '3' { return 'Fresh' }
        }
        Write-Host "'$choice' is not a valid option." -ForegroundColor Yellow
    }
}

function Confirm-DeltaFreshInstallation {
    <#
      The explicit confirmation gate for lifecycle option 3 (Completely
      fresh installation) - requires the operator to type the exact,
      case-sensitive word YES, deliberately a harder bar than the plain
      Y/N this installer uses everywhere else (Reset-
      PostgresSuperuserPassword's confirmation, Confirm-UninstallIntent
      in uninstall.ps1): every other yes/no prompt in this project
      protects a single value or a database; this is the only one that
      removes an entire application directory tree, even though - see
      Backup-ExistingDeltaDeployment - "removes" always really means
      "moves to a timestamped backup," never an actual delete.
    #>
    Show-Warning -Message @(
        'You are about to perform a completely fresh DELTA installation.'
        'This will remove the existing application directory.'
    )
    Write-Host 'Type YES to continue:'
    Write-Host ''
    $confirmation = Read-Host -Prompt '>'

    return ($confirmation -ceq 'YES')
}

function Backup-ExistingDeltaDeployment {
    <#
      Lifecycle option 3's actual "removal" mechanism - and it never
      actually deletes anything. Moves (not copies - a same-volume
      rename, not a slow tree copy) $Script:DeltaRuntimeRoot to a
      timestamped sibling path (e.g. C:\DELTA-backup-2026-07-31-104530),
      leaving every byte of the prior deployment (.env, uploads, logs,
      runtime files) fully recoverable at that path indefinitely - never
      permanently deleted automatically, per this feature's own
      requirement.

      Once this succeeds, $Script:DeltaRuntimeRoot genuinely does not
      exist on disk anymore, which is deliberately sufficient on its own
      to make every later phase (Install-DeltaRuntime's directory
      creation, Initialize-DeltaRuntimeDirectories, New-
      DeltaEnvironmentFile's template-fallback branch) behave exactly
      like a first-ever install, without any of them needing to know
      lifecycle option 3 was ever chosen.
    #>
    $backupPath = "$($Script:DeltaRuntimeRoot)-backup-$(Get-Date -Format 'yyyy-MM-dd-HHmmss')"
    if (Test-Path -LiteralPath $backupPath) {
        Stop-Setup "Cannot back up the existing DELTA deployment: a directory already exists at the backup destination ($backupPath). Remove or rename it and re-run setup.ps1."
    }

    Write-Step "Backing up existing DELTA deployment to $backupPath..."
    try {
        Move-Item -LiteralPath $Script:DeltaRuntimeRoot -Destination $backupPath -ErrorAction Stop
    }
    catch {
        Stop-Setup "Failed to back up the existing DELTA deployment to $backupPath - nothing was removed. $($_.Exception.Message)"
    }
    if ($Script:DeltaDeploymentState) { $Script:DeltaDeploymentState.FreshMoveBackup = $backupPath }

    Write-Success "    Backup complete: $backupPath"
}

function Resolve-ExistingDeltaDeployment {
    <#
      Makes the lifecycle of an existing DELTA deployment explicit
      instead of silently assuming an upgrade. Runs once, immediately
      after Resolve-DeltaAppRoot has resolved $Script:DeltaRuntimeRoot
      and before anything (Install-DeltaRuntime first) ever touches it -
      deliberately before the Node.js/PostgreSQL/PostGIS phases too, so
      an operator who meant to decline lifecycle option 3 finds out
      immediately rather than after several minutes of unrelated
      installation work.

      If $Script:DeltaRuntimeRoot doesn't exist yet, or exists but has
      none of the operator-meaningful deployment artifacts Get-
      ExistingDeltaDeploymentItems checks for (e.g. an empty directory
      an operator pre-created), this does nothing at all and leaves
      $Script:DeltaDeploymentLifecycle at its default ('Upgrade') -
      every later phase already behaves correctly for a first-ever
      install, and this feature's own requirement is that that path
      stays completely unchanged.

      Otherwise, prompts for one of the three lifecycle choices
      (Read-DeltaDeploymentLifecycleChoice) and records the answer in
      $Script:DeltaDeploymentLifecycle:
        - Upgrade (default/recommended): no filesystem action here at
          all - every later phase's own existing idempotent behavior
          (Install-DeltaRuntime only overwrites its own files;
          Initialize-DeltaRuntimeDirectories and New-
          DeltaEnvironmentFile both already leave an existing
          uploads/logs/.env untouched) already does exactly this,
          unchanged, which is why this choice needed no new code
          anywhere else in the script.
        - Recreate: no filesystem action here either - only records the
          choice. New-DeltaEnvironmentFile reads
          $Script:DeltaDeploymentLifecycle later, at the point it
          actually runs (well after PostgreSQL is installed and
          DATABASE_URL is finally known - it cannot run any earlier
          than that), and backs up + regenerates .env from .env.example
          when it sees 'Recreate', via its own
          -ForceRegenerateFromTemplate parameter. uploads/logs are left
          alone the same idempotent way the Upgrade choice leaves them
          alone.
        - Fresh: the one choice that takes an immediate action right
          here - Confirm-DeltaFreshInstallation gates it behind an
          exact typed "YES", and Backup-ExistingDeltaDeployment moves
          the entire existing deployment out of the way before this
          returns. A declined confirmation re-shows the same
          three-option menu rather than aborting the installer outright.

      Also sets $Script:DeltaIsFreshInstallation to match: true only for
      Fresh, false for Upgrade/Recreate. Left at its own default (true)
      when this function returns early above, since "nothing was found"
      is itself a genuine Fresh Installation - see that flag's own
      declaration for why it has to exist separately from
      $Script:DeltaDeploymentLifecycle.
    #>
    $foundItems = Get-ExistingDeltaDeploymentItems
    $anyFound = @($foundItems.Values | Where-Object { $_ }).Count -gt 0

    if (-not (Test-Path -LiteralPath $Script:DeltaRuntimeRoot) -or -not $anyFound) {
        return
    }

    while ($true) {
        # Installer v1.0.14: an Update confirmed on the first screen IS the
        # Upgrade lifecycle - it is not asked a second time. Reinstall and
        # every path from the management menu still get this prompt.
        $choice = if ($Script:DeltaApprovedOperation -eq 'Update') { 'Upgrade' } else { Read-DeltaDeploymentLifecycleChoice -FoundItems $foundItems }

        if ($choice -eq 'Fresh') {
            if (-not (Confirm-DeltaFreshInstallation)) {
                Write-Host ''
                Write-Detail 'Fresh installation canceled.'
                continue
            }
            Backup-ExistingDeltaDeployment
        }

        $Script:DeltaDeploymentLifecycle = $choice
        $Script:DeltaIsFreshInstallation = ($choice -eq 'Fresh')
        break
    }

    Write-Host ''
    Write-Host 'Deployment lifecycle:'
    Write-Host $Script:DeltaDeploymentLifecycle
}

# ---------------------------------------------------------------------------
# Registry registration
# ---------------------------------------------------------------------------

# The single, authoritative location future DELTA utilities (setup-nginx.ps1,
# a future setup-iis.ps1, upgrade.ps1, uninstall.ps1) are meant to read to
# discover this installation, instead of each one separately assuming a fixed
# path the way this installer's own scripts historically have (see
# $Script:DefaultDeltaRuntimeRoot in lib\DeltaInstaller.Common.ps1 - that
# remains only a prompt default, never an assumption an installed copy
# actually lives there). Register-DeltaInstallation owns InstallPath/Version
# here; Get-/Set-DeltaManagedInstanceRestartPolicy (below) own a third,
# independent value on the same key, ManagedInstanceRestartPolicy - an
# operator PREFERENCE only, never used to identify which process is
# DELTA's (that stays exclusively Get-RunningDeltaProcesses' job, see
# Resolve-DeltaApplicationPort/Resolve-DeltaManagedInstanceRestartDecision).
#
# $Script:DeltaRegistryKeyPath itself now lives in lib\DeltaInstaller.Common.ps1
# (dot-sourced above), where Get-DeltaInstallPath and the service layer's
# intentional-disable marker also read it - one definition instead of the
# hand-copied path string this file and that one previously each carried.

function Register-DeltaInstallation {
    <#
      The last real phase of this installer - writes/updates
      $Script:DeltaRegistryKeyPath with where DELTA was installed
      (InstallPath, from $Script:DeltaRuntimeRoot - the actual resolved
      directory, per Resolve-DeltaAppRoot, never a hardcoded C:\DELTA) and
      which version of this installer put it there (Version, from
      $Script:DeltaInstallerVersion - lib\DeltaInstaller.Version.ps1 -
      never hand-duplicated here). Since installer v1.0.14 it also records
      RuntimeVersion/SchemaVersion - the verified deployed runtime and
      database schema - but only when Confirm-DeltaDeploymentActivated
      verified them this run.

      Called last in the orchestration block below, only once every real
      installation phase before it has already succeeded - a failed or
      canceled installation must never register itself as complete. Only
      the purely cosmetic final summary runs after this, so "this function
      ran" and "the installation succeeded" are the same fact.

      Still runs unconditionally even when $Script:DeltaSkipManagedInstanceRestart
      is set (the operator declined to restart an already-running managed
      instance - see Resolve-DeltaApplicationPort/Confirm-DeltaRuntimeStarted):
      "the deployment succeeded" (files, dependencies, .env, database -
      everything this registers) and "the deployment is active" (the
      running process actually reflects it) are different facts, and only
      the first one is this function's job. Show-InstallationSummary's own
      -Activated parameter is what reports the second one honestly -
      InstallPath/Version being current and accurate is true, and worth
      recording, regardless of which process happens to be listening on
      the configured port right now.

      Idempotent by construction, not by an explicit "does the key already
      exist" branch: Set-ItemProperty creates InstallPath/Version if
      they're missing and simply overwrites them if they're not, so the
      exact same two calls are correct whether this machine has never seen
      a DELTA installation before or is being upgraded/reinstalled over an
      existing one - confirmed directly that Set-ItemProperty does not
      throw the way New-ItemProperty (without -Force) does against a
      property that already exists.

      Requires Administrator privileges to write under HKLM - checked
      explicitly here (the same per-action pattern Install-NodeMsi/
      Install-PostgresServer already use above) rather than assumed,
      since a re-run against an already-fully-installed, unchanged
      environment can otherwise complete every phase above without ever
      needing to elevate.
    #>

    Show-Section -Title 'Registry Registration'
    Write-Step 'Registering the DELTA installation in the Windows Registry...'
    Write-Detail "Key: $($Script:DeltaRegistryKeyPath)"

    if (-not (Test-IsAdministrator)) {
        Stop-Setup "Administrator privileges are required to write to $($Script:DeltaRegistryKeyPath). Re-run this script from an elevated PowerShell session."
    }

    try {
        if (-not (Test-Path -LiteralPath $Script:DeltaRegistryKeyPath)) {
            New-Item -Path $Script:DeltaRegistryKeyPath -Force -ErrorAction Stop | Out-Null
        }

        Set-ItemProperty -LiteralPath $Script:DeltaRegistryKeyPath -Name 'InstallPath' -Value $Script:DeltaRuntimeRoot -Type String -ErrorAction Stop
        Set-ItemProperty -LiteralPath $Script:DeltaRegistryKeyPath -Name 'Version' -Value $Script:DeltaInstallerVersion -Type String -ErrorAction Stop

        # Installer v1.0.14: what is actually deployed, recorded only once
        # Confirm-DeltaDeploymentActivated verified it - never the staged
        # artifact's claim. Informational; no installer logic reads them.
        $state = $Script:DeltaDeploymentState
        if ($state -and $state.Activated -and $Script:DeltaArtifactContract) {
            Set-ItemProperty -LiteralPath $Script:DeltaRegistryKeyPath -Name 'RuntimeVersion' -Value $Script:DeltaArtifactContract.PackageVersion -Type String -ErrorAction Stop
            Set-ItemProperty -LiteralPath $Script:DeltaRegistryKeyPath -Name 'SchemaVersion' -Value $state.DatabaseVersionAfter -Type String -ErrorAction Stop
        }
    }
    catch {
        Stop-Setup "Failed to register the DELTA installation in the Windows Registry ($($Script:DeltaRegistryKeyPath)): $($_.Exception.Message). This usually means Administrator privileges are required - re-run this script from an elevated PowerShell session."
    }

    Write-Success '    Registry key written.'
    Write-Detail "InstallPath: $($Script:DeltaRuntimeRoot)"
    Write-Detail "Version: $($Script:DeltaInstallerVersion)"
}

function Get-DeltaManagedInstanceRestartPolicy {
    <#
      Reads ManagedInstanceRestartPolicy from $Script:DeltaRegistryKeyPath -
      the operator's remembered answer to "should future runs
      automatically stop and restart an already-running, installer-
      managed DELTA instance without asking" (Resolve-
      DeltaManagedInstanceRestartDecision). Returns $null when the value
      has never been set (a brand new installation, or one from before
      this preference existed) - callers use $null specifically to mean
      "ask the first-time setup question", never confusing it with an
      explicit 0 ("always ask").

      Uses the same Get-RegistryPropertyValue helper (lib\
      DeltaInstaller.Common.ps1) Get-DeltaInstallPath already relies on
      for the identical "read a possibly-absent registry value safely
      under Set-StrictMode" problem, rather than a second copy of that
      pattern. Read-only: never creates the registry key - a missing key
      here just means "no preference recorded yet", already
      indistinguishable from, and handled identically to, a key that
      exists but lacks this one value.
    #>
    $entry = Get-ItemProperty -LiteralPath $Script:DeltaRegistryKeyPath -Name 'ManagedInstanceRestartPolicy' -ErrorAction SilentlyContinue
    $rawValue = Get-RegistryPropertyValue -InputObject $entry -Name 'ManagedInstanceRestartPolicy'
    if ($null -eq $rawValue) {
        return $null
    }
    return [int]$rawValue
}

function Set-DeltaManagedInstanceRestartPolicy {
    <#
      Persists the operator's ManagedInstanceRestartPolicy answer to
      $Script:DeltaRegistryKeyPath - the same registry key Register-
      DeltaInstallation already owns (InstallPath/Version), just a third,
      independent value on it, stored as a DWord (Windows' own convention
      for a small-integer registry value). Named as a "policy", not an
      "AutoRestart" flag, specifically so a future third option (e.g. a
      maintenance-window-only restart) could be added as a new accepted
      value under this same name later, without a second registry value
      or a migration from the old one - even though only 0 ("ask") and 1
      ("always restart") are actually accepted today
      (Resolve-DeltaManagedInstanceRestartDecision).

      Requires Administrator privileges, the same per-action check every
      other HKLM write in this script already uses - but this can run
      before Register-DeltaInstallation itself (a first-time restart
      decision can arise before this installer would otherwise touch the
      registry at all, on an ordinary "Update DELTA" run), so the key is
      created here too if it doesn't exist yet, exactly the way Register-
      DeltaInstallation does for the same key.
    #>
    param([Parameter(Mandatory)][ValidateSet(0, 1)][int]$Value)

    if (-not (Test-IsAdministrator)) {
        Stop-Setup "Administrator privileges are required to write to $($Script:DeltaRegistryKeyPath). Re-run this script from an elevated PowerShell session."
    }

    try {
        if (-not (Test-Path -LiteralPath $Script:DeltaRegistryKeyPath)) {
            New-Item -Path $Script:DeltaRegistryKeyPath -Force -ErrorAction Stop | Out-Null
        }
        Set-ItemProperty -LiteralPath $Script:DeltaRegistryKeyPath -Name 'ManagedInstanceRestartPolicy' -Value $Value -Type DWord -ErrorAction Stop
    }
    catch {
        Stop-Setup "Failed to save the DELTA restart preference in the Windows Registry ($($Script:DeltaRegistryKeyPath)): $($_.Exception.Message). This usually means Administrator privileges are required - re-run this script from an elevated PowerShell session."
    }
}

# ---------------------------------------------------------------------------
# Orchestration
#
# Each phase is a single top-level function call, in dependency order.
# Add future phases here once they exist - nothing above this point needs
# to change to support them.
# ---------------------------------------------------------------------------

try {
    $Script:DeltaDeploymentState = New-DeltaDeploymentState
    Initialize-Setup

    if (-not (Show-MainMenu)) {
        Write-Host ''
        Write-Host 'Installation canceled.'
        exit 0
    }

    # STAGES the artifact in the installer folder only - nothing deployed.
    Update-DeltaRuntimeArtifact -RuntimeDirectory $Script:DeltaRuntimeSourceDirectory -ProjectRoot $Script:ProjectRoot -ApprovedVersion $Script:DeltaApprovedRuntimeVersion
    Assert-DeltaStagedRuntimeMatchesApproval -ApprovedVersion $Script:DeltaApprovedRuntimeVersion -RuntimeDirectory $Script:DeltaRuntimeSourceDirectory

    # Installer v1.0.14: the staged artifact's database contract is
    # validated before anything on the server changes.
    Assert-DeltaStagedArtifactContract
    Resolve-DeltaAppRoot

    # The Node.js DECISION (detect, classify, prompt for an upgrade, obtain
    # and SHA-256-verify the MSI) happens before DELTA is suspended, so a
    # declined upgrade, a failed download or a checksum mismatch never
    # leaves a running DELTA stopped for nothing - and a run that cannot
    # end with a usable Node.js stops while DELTA is still serving.
    # Install-NodeJs, below, carries the plan out after the suspension.
    Resolve-NodeJsRuntimePlan

    # Installer v1.0.14: read-only check of an existing deployment's
    # database against the staged artifact, while DELTA is still running -
    # a database the artifact cannot carry stops setup before anything is
    # stopped or changed.
    Invoke-DeltaEarlyDatabasePreflight

    # Must precede Resolve-ExistingDeltaDeployment, not merely
    # Install-DeltaRuntime: the "Completely fresh installation" lifecycle
    # choice MOVES the whole application directory aside, which is not
    # something to do while a supervised DELTA is running out of it. See
    # this function's own header.
    Suspend-DeltaRuntimeForDeployment

    Resolve-ExistingDeltaDeployment
    Install-NodeJs
    Install-PostgreSql
    Install-PostGIS

    # Installer v1.0.14: the authoritative database decision and migration
    # plan, then the verified backups - all before the first application
    # file is replaced. Complete-DatabaseSetup, below, only carries it out.
    Resolve-DeltaDatabasePlan
    Install-DeltaRuntime
    Install-DeltaDependencies
    Initialize-DeltaRuntimeDirectories
    Complete-DatabaseSetup
    Resolve-DeltaApplicationPort
    Update-DeltaApplicationPortEnvironment
    Install-DeltaWindowsService
    Confirm-DeltaRuntimeNotRunning
    Start-DeltaRuntimeForValidation
    Confirm-DeltaRuntimeStarted
    Confirm-DeltaDeploymentActivated
    Register-DeltaInstallation

    # Installer v1.0.16: an existing IIS or NGINX front end for this DELTA is
    # brought up to the reverse-proxy origin rule in place (custom rules,
    # headers and bindings kept; backed up, validated, rolled back on
    # failure). Runs after the deployment is registered and never throws: a
    # proxy problem is reported, it never triggers the deployment's own
    # failure recovery. A fresh install has no proxy yet - the optional
    # reverse-proxy setup offered in the summary uses templates that
    # already carry the rule.
    $Script:DeltaReverseProxyOriginResults = @(Invoke-DeltaReverseProxyOriginRepair -AppRoot $Script:DeltaRuntimeRoot -Mode Auto -Quiet -Title 'Reverse Proxy Login Compatibility')

    # Phase 5 (Windows Service) is now Install-DeltaWindowsService, above.
    # Start-DeltaRuntimeForValidation/Confirm-DeltaRuntimeStarted are
    # deliberately still called after it and are NOT redundant: the first
    # now starts DELTA through the Service Control Manager rather than as a
    # detached process, and the second is unchanged in what it proves - a
    # running service is not the same fact as a DELTA that has bound its
    # port and answered an HTTP request.
    #
    # Future phases (not yet implemented):
    # Validate-Deployment    (Phase 6)
    #
    # Database upgrade path (detect an existing DELTA installation ->
    # validate it -> update DATABASE_URL if required -> invoke
    # upgrade_database.ps1) is intentionally not wired in here yet -
    # upgrade_database.ps1 exists and is independently runnable today,
    # but the automatic fresh-vs-upgrade detection this orchestration
    # would need is deferred pending real operational experience with
    # the fresh-install path first. See docs/08-development-roadmap.md.

    $Script:PostgresSuperuserPassword = $null

    # Final installation summary - purely a console-output concern. Every
    # piece of state it prints (DeltaRuntimeRoot, the .env/start.bat paths
    # derived from it, the resolved application port, whether the
    # deployment is actually active) was already established by the
    # phases above; this section performs no installation actions of its
    # own, and reuses Show-InstallationSummary rather than inlining its
    # own formatting. Activated is the exact inverse of $Script:
    # DeltaSkipManagedInstanceRestart - "startup validation genuinely ran
    # and passed" is the only thing that flag ever gates.
    $deltaHome    = $Script:DeltaRuntimeRoot
    $envPath      = Join-Path -Path $deltaHome -ChildPath '.env'
    $startBatPath = Join-Path -Path $deltaHome -ChildPath 'start.bat'
    $activated    = -not $Script:DeltaSkipManagedInstanceRestart

    Show-InstallationSummary -DeltaHome $deltaHome -EnvPath $envPath -StartBatPath $startBatPath -Port $Script:DeltaBackendPort -Activated $activated

    exit 0
}
catch {
    Write-Host ''
    Write-Host ('=' * $Script:BannerWidth) -ForegroundColor Red
    Write-Host 'DELTA Setup failed.' -ForegroundColor Red
    Write-Host ('=' * $Script:BannerWidth) -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    Invoke-DeltaFailureRecovery
    exit 1
}
