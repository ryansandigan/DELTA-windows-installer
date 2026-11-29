<#
.SYNOPSIS
    Artifact-driven DELTA database schema contract, migration planning,
    transactional migration, and verified database backup (installer
    v1.0.14).

.DESCRIPTION
    Replaces the hard-coded schema gate upgrade_database.ps1 carried from
    installer v1.0.x through v1.0.13 ($Script:DeltaLatestSupportedSchemaVersion
    = '0.2.3' plus a fixed list of upgradable versions). That gate made every
    0.3.x artifact uninstallable, and, on a database already at 0.2.3, it
    reported "already current" while the 0.3.x runtime went live on the old
    schema.

    The schema contract is now read from the artifact being deployed, from
    the two files that actually define it, and from nothing else:

      dts_database\dts_db_schema.sql   The schema a fresh database is
                                       created from. Its single
                                       dts_system_info row is the version
                                       the artifact's runtime expects: the
                                       TARGET schema version.
      dts_database\upgrade_database.sql
                                       The artifact's own migration
                                       orchestrator: a sequence of
                                       "SELECT (version_no='X') ... \gset /
                                       \if / \ir <step file> / \endif"
                                       blocks. psql runs them top to bottom,
                                       so a block only fires for the version
                                       the previous block left behind. Each
                                       step file's own
                                       "SET version_no = 'Y'" is where that
                                       step lands.

    package.json's version is reported, never used as the schema version:
    the official 0.3.2 release is package 0.3.2 with schema 0.3.1, so the
    two are different facts.

    Fail closed. Any line of upgrade_database.sql outside the grammar above,
    a step file that is missing, outside dts_database, or lands on zero or
    several versions, a step that goes backwards, a seed that cannot be
    read unambiguously, or a chain that does not end on the seed version
    makes the contract invalid, and nothing is deployed or migrated. The
    checks run against the STAGED artifact before anything on the server
    changes, and again against the deployed copy right before the migration
    runs (Fingerprint).

    The migration itself still runs the artifact's own, unmodified
    upgrade_database.sql. Two things are added around it:
      - --single-transaction: psql wraps the whole chain, every \ir-included
        step, in one transaction and rolls it all back on the first error.
        PostgreSQL DDL is transactional, and no step in the official
        artifacts (0.2.3 through 0.3.3) uses a statement that cannot run
        in a transaction block (checked: no VACUUM, CONCURRENTLY,
        ALTER TYPE ... ADD VALUE, explicit BEGIN/COMMIT, or psql
        meta-commands inside step files).
      - a verification script, run as the last file of the same
        transaction, raises an exception unless dts_system_info holds
        exactly one row at the target version. A chain that "succeeds" but
        lands anywhere else therefore commits nothing.

    Every PostgreSQL client call goes through Invoke-DeltaPgCommand, so the
    test suite (tools\test-delta-database-migration.ps1) can replace that
    one function and exercise all of this without a database.

    Dot-sourced after lib\DeltaInstaller.Common.ps1 (console helpers,
    Stop-Setup, ConvertTo-PlainText).
#>

$Script:DeltaSchemaDatabaseDirectoryName = 'dts_database'
$Script:DeltaSchemaChainScriptName       = 'upgrade_database.sql'
$Script:DeltaSchemaSeedScriptName        = 'dts_db_schema.sql'
$Script:DeltaSchemaVersionPattern        = '^\d+(\.\d+){1,3}$'

# ---------------------------------------------------------------------------
# Versions
# ---------------------------------------------------------------------------

function ConvertTo-DeltaSchemaVersion {
    <#
      Strict: "0.3.3" -> [version]0.3.3. Anything that is not 2-4 dotted
      numbers returns $null. Schema versions are never suffixed, so there is
      no tolerance for one here (unlike the runtime artifact's own package
      version comparison).
    #>
    param([AllowNull()][AllowEmptyString()][string]$VersionText)

    if ([string]::IsNullOrWhiteSpace($VersionText)) { return $null }
    $trimmed = $VersionText.Trim()
    if ($trimmed -notmatch $Script:DeltaSchemaVersionPattern) { return $null }
    try { return [version]$trimmed } catch { return $null }
}

# ---------------------------------------------------------------------------
# Contract parsing
# ---------------------------------------------------------------------------

function ConvertFrom-DeltaSqlValueList {
    <#
      Splits the inside of a SQL VALUES (...) list into its literals.
      Understands exactly what pg_dump --inserts emits: '...' strings with
      '' escapes, NULL, and bare numbers/booleans. Returns $null if the text
      is anything else, so an unexpected format fails closed.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $values = New-Object System.Collections.Generic.List[object]
    $i = 0
    $n = $Text.Length
    while ($true) {
        while ($i -lt $n -and [char]::IsWhiteSpace($Text[$i])) { $i++ }
        if ($i -ge $n) { return $null }

        if ($Text[$i] -eq "'") {
            $sb = New-Object System.Text.StringBuilder
            $i++
            $closed = $false
            while ($i -lt $n) {
                if ($Text[$i] -eq "'") {
                    if ($i + 1 -lt $n -and $Text[$i + 1] -eq "'") { [void]$sb.Append("'"); $i += 2; continue }
                    $i++
                    $closed = $true
                    break
                }
                [void]$sb.Append($Text[$i])
                $i++
            }
            if (-not $closed) { return $null }
            $values.Add($sb.ToString())
        }
        else {
            $start = $i
            while ($i -lt $n -and $Text[$i] -ne ',') { $i++ }
            $token = $Text.Substring($start, $i - $start).Trim()
            if ($token -ieq 'NULL') { $values.Add($null) }
            elseif ($token -match '^(-?\d+(\.\d+)?|true|false)$') { $values.Add($token) }
            else { return $null }
        }

        while ($i -lt $n -and [char]::IsWhiteSpace($Text[$i])) { $i++ }
        if ($i -ge $n) { break }
        if ($Text[$i] -ne ',') { return $null }
        $i++
    }
    return ,$values.ToArray()
}

function Get-DeltaSchemaSeedVersion {
    <#
      Reads the version the fresh schema seeds: the version_no of the one
      INSERT INTO public.dts_system_info in dts_db_schema.sql. The column is
      located by NAME from the CREATE TABLE (or from an explicit INSERT
      column list), never by position - 0.2.3 puts version_no fourth and
      0.3.x puts it second.

      Returns @{ Version; Error } - Version $null whenever anything is
      missing, repeated, or unparseable.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$SchemaText)

    $fail = { param($m) [pscustomobject]@{ Version = $null; Error = $m } }

    $createMatches = [regex]::Matches($SchemaText, '(?is)CREATE\s+TABLE\s+(?:public\.)?"?dts_system_info"?\s*\((.*?)\n\);')
    if ($createMatches.Count -ne 1) {
        return (& $fail "expected exactly one CREATE TABLE public.dts_system_info, found $($createMatches.Count)")
    }
    $columns = @()
    foreach ($line in ($createMatches[0].Groups[1].Value -split "`n")) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('--')) { continue }
        if ($t -match '^(CONSTRAINT|PRIMARY|UNIQUE|CHECK|FOREIGN)\b') { continue }
        if ($t -match '^"?([A-Za-z_][A-Za-z0-9_]*)"?\s') { $columns += $Matches[1] }
    }
    if ($columns.Count -eq 0) { return (& $fail 'could not read the dts_system_info column list') }

    $copyCount = [regex]::Matches($SchemaText, '(?im)^\s*COPY\s+(?:public\.)?"?dts_system_info"?\b').Count
    if ($copyCount -gt 0) { return (& $fail 'dts_system_info is seeded with COPY, which this installer does not read') }

    $insertMatches = [regex]::Matches($SchemaText, '(?im)^\s*INSERT\s+INTO\s+(?:public\.)?"?dts_system_info"?\s*(\(([^)]*)\))?\s*VALUES\s*\((.*)\)\s*;\s*$')
    if ($insertMatches.Count -ne 1) {
        return (& $fail "expected exactly one INSERT INTO public.dts_system_info, found $($insertMatches.Count)")
    }
    $insert = $insertMatches[0]
    if ($insert.Groups[2].Success) {
        $columns = @($insert.Groups[2].Value -split ',' | ForEach-Object { $_.Trim().Trim('"') })
    }

    $values = ConvertFrom-DeltaSqlValueList -Text $insert.Groups[3].Value
    if ($null -eq $values) { return (& $fail 'the dts_system_info INSERT values could not be parsed') }
    if ($values.Count -ne $columns.Count) {
        return (& $fail "the dts_system_info INSERT has $($values.Count) values for $($columns.Count) columns")
    }

    $index = [array]::IndexOf([string[]]$columns, 'version_no')
    if ($index -lt 0) { return (& $fail 'dts_system_info has no version_no column') }

    $version = $values[$index]
    if (-not (ConvertTo-DeltaSchemaVersion -VersionText $version)) {
        return (& $fail "the seeded version_no '$version' is not a schema version")
    }
    return [pscustomobject]@{ Version = $version.Trim(); Error = $null }
}

function ConvertFrom-DeltaUpgradeChainScript {
    <#
      Parses upgrade_database.sql against the strict grammar the artifact
      uses. Returns @{ Steps; Errors }. Steps are in file order:
      @{ Order; FromVersion; Variable; File; Line }. Any line outside the
      grammar is an error - the static plan is only trustworthy if it is
      provably what psql will do.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $steps  = New-Object System.Collections.Generic.List[object]
    $errors = New-Object System.Collections.Generic.List[string]

    $pendingVar     = $null
    $pendingVersion = $null
    $inIf           = $false
    $ifVar          = $null
    $ifFile         = $null
    $ifLine         = 0
    $lineNo         = 0

    foreach ($raw in ($Text -split "`r?`n")) {
        $lineNo++
        $line = $raw.Trim()
        if ($line -eq '' -or $line.StartsWith('--')) { continue }
        if ($line -match '^\\echo(\s.*)?$') { continue }
        if (-not $inIf -and $line -match '^\\encoding\s+\S+$') { continue }
        if (-not $inIf -and $line -match '^(?i)SHOW\s+client_encoding\s*;$') { continue }

        if (-not $inIf -and $line -match "^(?i)SELECT\s+\(\s*version_no\s*=\s*'([^']+)'\s*\)\s+AS\s+([A-Za-z_][A-Za-z0-9_]*)\s+FROM\s+(?:public\.)?dts_system_info\s+LIMIT\s+1\s*\\gset$") {
            $pendingVersion = $Matches[1]
            $pendingVar     = $Matches[2]
            if (-not (ConvertTo-DeltaSchemaVersion -VersionText $pendingVersion)) {
                $errors.Add("line ${lineNo}: '$pendingVersion' is not a schema version")
            }
            continue
        }

        if (-not $inIf -and $line -match '^\\if\s+:([A-Za-z_][A-Za-z0-9_]*)$') {
            if (-not $pendingVar -or $Matches[1] -ne $pendingVar) {
                $errors.Add("line ${lineNo}: \if :$($Matches[1]) does not test the version selected just before it")
            }
            $inIf   = $true
            $ifVar  = $Matches[1]
            $ifFile = $null
            $ifLine = $lineNo
            continue
        }

        if ($inIf -and $line -match '^\\ir\s+(\S+)$') {
            $file = $Matches[1]
            if ($ifFile) { $errors.Add("line ${lineNo}: more than one \ir inside one \if block") }
            elseif ($file -notmatch '^[A-Za-z0-9_.\-]+\.sql$' -or $file -match '\.\.') {
                $errors.Add("line ${lineNo}: '$file' is not a plain step file name inside dts_database")
            }
            else { $ifFile = $file }
            continue
        }

        if ($inIf -and $line -eq '\endif') {
            if (-not $ifFile) { $errors.Add("line ${ifLine}: \if block without an \ir step") }
            else {
                $steps.Add([pscustomobject]@{
                    Order       = $steps.Count + 1
                    FromVersion = $pendingVersion
                    Variable    = $ifVar
                    File        = $ifFile
                    Line        = $ifLine
                })
            }
            $inIf = $false
            $pendingVar = $null
            $pendingVersion = $null
            continue
        }

        $errors.Add("line ${lineNo}: unrecognized statement '$line'")
    }

    if ($inIf) { $errors.Add("line ${ifLine}: \if block is never closed") }

    return [pscustomobject]@{ Steps = $steps.ToArray(); Errors = $errors.ToArray() }
}

function Get-DeltaStepTargetVersion {
    <#
      The version a step file lands on: its "SET version_no = 'X'"
      assignment(s). Zero, or several DIFFERENT values, is an error; a psql
      meta-command inside a step file is too (it could include or connect
      to something the static plan cannot see).
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$StepText)

    $meta = [regex]::Matches($StepText, '(?m)^\s*\\[A-Za-z]')
    if ($meta.Count -gt 0) {
        return [pscustomobject]@{ Version = $null; Error = 'contains psql meta-commands' }
    }
    $sets = @([regex]::Matches($StepText, "(?is)\bSET\s+version_no\s*=\s*'([^']+)'") | ForEach-Object { $_.Groups[1].Value.Trim() } | Select-Object -Unique)
    if ($sets.Count -eq 0) { return [pscustomobject]@{ Version = $null; Error = 'does not set version_no' } }
    if ($sets.Count -gt 1) { return [pscustomobject]@{ Version = $null; Error = "sets version_no to several values ($($sets -join ', '))" } }
    if (-not (ConvertTo-DeltaSchemaVersion -VersionText $sets[0])) {
        return [pscustomobject]@{ Version = $null; Error = "sets version_no to '$($sets[0])', which is not a schema version" }
    }
    return [pscustomobject]@{ Version = $sets[0]; Error = $null }
}

function Invoke-DeltaChainSimulation {
    <#
      Exactly what psql does with upgrade_database.sql: walk the blocks top
      to bottom, firing each one whose FromVersion is the version the
      previous blocks left behind. Returns @{ Steps (fired); FinalVersion }.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Steps,
        [Parameter(Mandatory)][string]$StartVersion
    )
    $current = $StartVersion
    $fired = @()
    foreach ($step in $Steps) {
        if ($step.FromVersion -eq $current) {
            $fired += $step
            $current = $step.ToVersion
        }
    }
    return [pscustomobject]@{ Steps = $fired; FinalVersion = $current }
}

function Get-DeltaArtifactSchemaContract {
    <#
      Reads and validates the schema contract of the runtime artifact in
      $RuntimeDirectory (a staged dts_shared_binary or a deployed app root;
      both hold dts_database\ and package.json at their top level).

      Never throws for a bad artifact: returns IsValid = $false with every
      problem in Errors, so the caller words the stop for its own context.
    #>
    param([Parameter(Mandatory)][string]$RuntimeDirectory)

    $errors   = New-Object System.Collections.Generic.List[string]
    $dbDir    = Join-Path -Path $RuntimeDirectory -ChildPath $Script:DeltaSchemaDatabaseDirectoryName
    $chainPath = Join-Path -Path $dbDir -ChildPath $Script:DeltaSchemaChainScriptName
    $seedPath  = Join-Path -Path $dbDir -ChildPath $Script:DeltaSchemaSeedScriptName

    $packageVersion = $null
    $packagePath = Join-Path -Path $RuntimeDirectory -ChildPath 'package.json'
    if (Test-Path -LiteralPath $packagePath) {
        try {
            $pkg = Get-Content -LiteralPath $packagePath -Raw | ConvertFrom-Json
            if ($pkg -and $pkg.PSObject.Properties['version']) { $packageVersion = [string]$pkg.version }
        }
        catch { $packageVersion = $null }
    }

    $contract = [ordered]@{
        RuntimeDirectory     = $RuntimeDirectory
        DatabaseDirectory    = $dbDir
        ChainScriptPath      = $chainPath
        SeedScriptPath       = $seedPath
        PackageVersion       = $packageVersion
        SeedSchemaVersion    = $null
        TargetSchemaVersion  = $null
        Steps                = @()
        UpgradableVersions   = @()
        Fingerprint          = $null
        IsValid              = $false
        Errors               = @()
    }

    if (-not (Test-Path -LiteralPath $dbDir -PathType Container)) { $errors.Add("$dbDir does not exist") }
    if (-not (Test-Path -LiteralPath $chainPath -PathType Leaf))  { $errors.Add("$chainPath does not exist") }
    if (-not (Test-Path -LiteralPath $seedPath -PathType Leaf))   { $errors.Add("$seedPath does not exist") }
    if ($errors.Count -gt 0) {
        $contract.Errors = $errors.ToArray()
        return [pscustomobject]$contract
    }

    $hashes = New-Object System.Collections.Generic.List[string]
    $hashOf = { param($p) (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToUpperInvariant() }

    $seed = Get-DeltaSchemaSeedVersion -SchemaText (Get-Content -LiteralPath $seedPath -Raw)
    if ($seed.Error) { $errors.Add("$($Script:DeltaSchemaSeedScriptName): $($seed.Error)") }
    $contract.SeedSchemaVersion = $seed.Version
    $hashes.Add("$($Script:DeltaSchemaSeedScriptName):$(& $hashOf $seedPath)")

    $parsed = ConvertFrom-DeltaUpgradeChainScript -Text (Get-Content -LiteralPath $chainPath -Raw)
    foreach ($e in $parsed.Errors) { $errors.Add("$($Script:DeltaSchemaChainScriptName) $e") }
    $hashes.Add("$($Script:DeltaSchemaChainScriptName):$(& $hashOf $chainPath)")

    $steps = @()
    $seenFrom = @{}
    foreach ($s in $parsed.Steps) {
        $stepPath = Join-Path -Path $dbDir -ChildPath $s.File
        $to = $null
        if (-not (Test-Path -LiteralPath $stepPath -PathType Leaf)) {
            $errors.Add("step $($s.Order) ($($s.FromVersion)): $($s.File) is referenced but missing")
        }
        else {
            $target = Get-DeltaStepTargetVersion -StepText (Get-Content -LiteralPath $stepPath -Raw)
            if ($target.Error) { $errors.Add("step $($s.Order): $($s.File) $($target.Error)") }
            $to = $target.Version
            $hashes.Add("$($s.File):$(& $hashOf $stepPath)")
        }

        if ($seenFrom.ContainsKey($s.FromVersion)) {
            $errors.Add("version $($s.FromVersion) has more than one upgrade block (lines $($seenFrom[$s.FromVersion]) and $($s.Line))")
        }
        else { $seenFrom[$s.FromVersion] = $s.Line }

        $fromV = ConvertTo-DeltaSchemaVersion -VersionText $s.FromVersion
        $toV   = ConvertTo-DeltaSchemaVersion -VersionText $to
        if ($fromV -and $toV -and $toV -le $fromV) {
            $errors.Add("step $($s.Order): $($s.File) goes from $($s.FromVersion) to $to, which is not forward")
        }

        $steps += [pscustomobject]@{
            Order       = $s.Order
            FromVersion = $s.FromVersion
            ToVersion   = $to
            File        = $s.File
            Path        = $stepPath
        }
    }
    $contract.Steps = $steps

    if ($errors.Count -eq 0 -and $seed.Version) {
        $seedV = ConvertTo-DeltaSchemaVersion -VersionText $seed.Version
        foreach ($s in $steps) {
            if ((ConvertTo-DeltaSchemaVersion -VersionText $s.ToVersion) -gt $seedV) {
                $errors.Add("step $($s.Order) lands on $($s.ToVersion), beyond the seeded schema $($seed.Version)")
            }
            $sim = Invoke-DeltaChainSimulation -Steps $steps -StartVersion $s.FromVersion
            if ($sim.FinalVersion -ne $seed.Version) {
                $errors.Add("a database at $($s.FromVersion) would stop at $($sim.FinalVersion), not at the seeded schema $($seed.Version) - the chain is incomplete")
            }
        }
    }

    $contract.UpgradableVersions = @($steps | ForEach-Object { $_.FromVersion })
    $joined = ($hashes | Sort-Object) -join "`n"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $contract.Fingerprint = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($joined))) -replace '-', '')
    }
    finally { $sha.Dispose() }

    $contract.Errors  = $errors.ToArray()
    $contract.IsValid = ($errors.Count -eq 0 -and [bool]$seed.Version)
    if ($contract.IsValid) { $contract.TargetSchemaVersion = $seed.Version }
    return [pscustomobject]$contract
}

function Format-DeltaSchemaContractErrors {
    param([Parameter(Mandatory)]$Contract)
    return (($Contract.Errors | ForEach-Object { "  - $_" }) -join "`n")
}

# ---------------------------------------------------------------------------
# Planning
# ---------------------------------------------------------------------------

function Resolve-DeltaSchemaMigrationPlan {
    <#
      Pure decision: what this run must do to the database, given the
      artifact contract and the database's observed state.

      Action
        Initialize  no database yet: create it from dts_db_schema.sql
        Current     already at the target schema: no migration
        Migrate     the artifact's chain carries it to the target (Steps)
        Blocked     nothing may be deployed against this database (Reason)

      Reason (Blocked)
        InvalidContract  the artifact's own contract failed validation
        Uninitialized    the database exists without dts_system_info
        Unreadable       version_no could not be read as one value
        Newer            the database is newer than the artifact - deploying
                         it would run older code on a newer schema
        BrokenChain      the chain starts but does not reach the target
        Unknown          no upgrade block for this version
    #>
    param(
        [Parameter(Mandatory)]$Contract,
        [Parameter(Mandatory)][bool]$DatabaseExists,
        [bool]$DatabaseInitialized,
        [AllowNull()][AllowEmptyString()][string]$CurrentVersion
    )

    $target = $Contract.TargetSchemaVersion
    $plan = [ordered]@{
        Action        = $null
        Reason        = $null
        FromVersion   = $CurrentVersion
        TargetVersion = $target
        Steps         = @()
        Message       = $null
    }
    $done = { param($a, $r, $m) $plan.Action = $a; $plan.Reason = $r; $plan.Message = $m; return [pscustomobject]$plan }

    if (-not $Contract.IsValid) {
        return (& $done 'Blocked' 'InvalidContract' "The runtime artifact's database migration contract is invalid:`n$(Format-DeltaSchemaContractErrors -Contract $Contract)")
    }
    if (-not $DatabaseExists) {
        return (& $done 'Initialize' $null "No database yet - it will be created at schema $target.")
    }
    if (-not $DatabaseInitialized) {
        return (& $done 'Blocked' 'Uninitialized' 'The database exists but has no dts_system_info table, so its schema version is unknown.')
    }
    if (-not (ConvertTo-DeltaSchemaVersion -VersionText $CurrentVersion)) {
        return (& $done 'Blocked' 'Unreadable' "The database's dts_system_info.version_no ('$CurrentVersion') is not a single readable schema version.")
    }
    $CurrentVersion = $CurrentVersion.Trim()
    $plan.FromVersion = $CurrentVersion

    if ($CurrentVersion -eq $target) {
        return (& $done 'Current' $null "The database is already at schema $target.")
    }

    $sim = Invoke-DeltaChainSimulation -Steps $Contract.Steps -StartVersion $CurrentVersion
    if ($sim.Steps.Count -gt 0) {
        $plan.Steps = $sim.Steps
        if ($sim.FinalVersion -eq $target) {
            $path = (@($CurrentVersion) + @($sim.Steps | ForEach-Object { $_.ToVersion })) -join ' -> '
            return (& $done 'Migrate' $null "Migration path: $path")
        }
        return (& $done 'Blocked' 'BrokenChain' "The artifact's chain carries schema $CurrentVersion only to $($sim.FinalVersion), not to $target.")
    }

    if ((ConvertTo-DeltaSchemaVersion -VersionText $CurrentVersion) -gt (ConvertTo-DeltaSchemaVersion -VersionText $target)) {
        return (& $done 'Blocked' 'Newer' "The database is at schema $CurrentVersion, NEWER than this artifact's schema $target. Deploying it would run older application code against a newer database, and this installer never downgrades a schema.")
    }
    return (& $done 'Blocked' 'Unknown' "The artifact has no migration from schema $CurrentVersion. It can upgrade from: $(@($Contract.UpgradableVersions) -join ', ').")
}

# ---------------------------------------------------------------------------
# PostgreSQL client calls (the one seam the tests replace)
# ---------------------------------------------------------------------------

function Invoke-DeltaPgCommand {
    <#
      Runs a PostgreSQL client executable with PGPASSWORD set only for the
      duration of the call. Returns @{ ExitCode; Output } - never throws
      for a non-zero exit. psql writes NOTICEs to stderr, so the global
      'Stop' preference is relaxed around the call, as everywhere else in
      this installer.
    #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][SecureString]$Password
    )

    $plain = ConvertTo-PlainText -SecureString $Password
    $previousPgPassword = $env:PGPASSWORD
    $previousEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $env:PGPASSWORD = $plain
        $output = & $FilePath @Arguments 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousEap
        if ($null -eq $previousPgPassword) { Remove-Item -Path Env:\PGPASSWORD -ErrorAction SilentlyContinue }
        else { $env:PGPASSWORD = $previousPgPassword }
        $plain = $null
    }
    return [pscustomobject]@{ ExitCode = $exitCode; Output = @($output | ForEach-Object { "$_" }) }
}

function New-DeltaPgConnection {
    <# Bundles the connection values every call below needs. #>
    param(
        [Parameter(Mandatory)][string]$BinDirectory,
        [Parameter(Mandatory)][string]$PostgresHost,
        [Parameter(Mandatory)][string]$Port,
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][SecureString]$Password
    )
    return [pscustomobject]@{
        BinDirectory = $BinDirectory
        PostgresHost = $PostgresHost
        Port         = $Port
        Username     = $Username
        Password     = $Password
    }
}

function Invoke-DeltaPsqlQuery {
    param(
        [Parameter(Mandatory)]$Connection,
        [Parameter(Mandatory)][string]$DatabaseName,
        [Parameter(Mandatory)][string]$Sql
    )
    $psql = Join-Path -Path $Connection.BinDirectory -ChildPath 'psql.exe'
    return Invoke-DeltaPgCommand -FilePath $psql -Password $Connection.Password -Arguments @(
        '-h', $Connection.PostgresHost, '-p', $Connection.Port, '-U', $Connection.Username, '-d', $DatabaseName,
        '--no-psqlrc', '--set', 'ON_ERROR_STOP=on', '--tuples-only', '--no-align', '-c', $Sql)
}

function Get-DeltaDatabaseSchemaState {
    <#
      Read-only. Reachable/Exists/Initialized/Version/Error for one
      database. version_no must be exactly one non-empty row - the table is
      a singleton (dts_system_info_singleton trigger), and anything else is
      reported, not guessed at.
    #>
    param(
        [Parameter(Mandatory)]$Connection,
        [Parameter(Mandatory)][string]$DatabaseName
    )

    $state = [ordered]@{ Reachable = $false; Exists = $false; Initialized = $false; Version = $null; Error = $null }
    $escaped = $DatabaseName.Replace("'", "''")

    $r = Invoke-DeltaPsqlQuery -Connection $Connection -DatabaseName 'postgres' -Sql "SELECT 1 FROM pg_database WHERE datname = '$escaped';"
    if ($r.ExitCode -ne 0) { $state.Error = ($r.Output -join "`n").Trim(); return [pscustomobject]$state }
    $state.Reachable = $true
    if ((($r.Output -join '').Trim()) -ne '1') { return [pscustomobject]$state }
    $state.Exists = $true

    $r = Invoke-DeltaPsqlQuery -Connection $Connection -DatabaseName $DatabaseName -Sql "SELECT (to_regclass('public.dts_system_info') IS NOT NULL);"
    if ($r.ExitCode -ne 0) { $state.Error = ($r.Output -join "`n").Trim(); return [pscustomobject]$state }
    if ((($r.Output -join '').Trim()) -ne 't') { return [pscustomobject]$state }
    $state.Initialized = $true

    $r = Invoke-DeltaPsqlQuery -Connection $Connection -DatabaseName $DatabaseName -Sql 'SELECT version_no FROM public.dts_system_info;'
    if ($r.ExitCode -ne 0) { $state.Error = ($r.Output -join "`n").Trim(); return [pscustomobject]$state }
    $rows = @($r.Output | Where-Object { "$_".Trim() })
    if ($rows.Count -eq 1) { $state.Version = "$($rows[0])".Trim() }
    else { $state.Version = "<$($rows.Count) rows>" }
    return [pscustomobject]$state
}

# ---------------------------------------------------------------------------
# Migration
# ---------------------------------------------------------------------------

function New-DeltaMigrationVerificationScript {
    <#
      The last file of the migration transaction. Raises - and so rolls the
      whole transaction back - unless dts_system_info holds exactly one row
      at $TargetVersion. $TargetVersion has already passed the strict
      schema-version pattern, so embedding it is safe.
    #>
    param([Parameter(Mandatory)][string]$TargetVersion)

    if ($TargetVersion -notmatch $Script:DeltaSchemaVersionPattern) {
        throw "Refusing to build a verification script for '$TargetVersion'."
    }
    $path = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "delta-migration-verify-$([guid]::NewGuid().ToString('N')).sql"
    $sql = @"
DO `$delta_verify`$
DECLARE
    row_count integer;
    landed text;
BEGIN
    SELECT count(*), max(version_no) INTO row_count, landed FROM public.dts_system_info;
    IF row_count <> 1 OR landed IS DISTINCT FROM '$TargetVersion' THEN
        RAISE EXCEPTION 'DELTA migration verification failed: expected exactly one dts_system_info row at $TargetVersion, found % row(s), version %', row_count, landed;
    END IF;
END
`$delta_verify`$;
"@
    [System.IO.File]::WriteAllText($path, $sql, (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

function Invoke-DeltaSchemaMigration {
    <#
      Runs the artifact's own upgrade_database.sql, unmodified, followed by
      the verification script, as ONE transaction (psql
      --single-transaction with ON_ERROR_STOP). Either the database lands on
      the target version, or nothing is committed.

      Re-reads the database first and refuses if it is no longer at the
      version the plan was made for. Returns
      @{ Succeeded; VersionBefore; VersionAfter; DatabaseChanged; Output }.
      DatabaseChanged is what recovery decisions key off: $false means the
      database was verified unchanged after a failure.
    #>
    param(
        [Parameter(Mandatory)]$Connection,
        [Parameter(Mandatory)][string]$DatabaseName,
        [Parameter(Mandatory)]$Contract,
        [Parameter(Mandatory)]$Plan
    )

    if ($Plan.Action -ne 'Migrate') { throw "Invoke-DeltaSchemaMigration called for a '$($Plan.Action)' plan." }

    $before = Get-DeltaDatabaseSchemaState -Connection $Connection -DatabaseName $DatabaseName
    if (-not $before.Initialized -or $before.Version -ne $Plan.FromVersion) {
        return [pscustomobject]@{
            Succeeded = $false; VersionBefore = $before.Version; VersionAfter = $before.Version; DatabaseChanged = $false
            Output = @("The database is at '$($before.Version)', not at '$($Plan.FromVersion)' as planned. Nothing was run.")
        }
    }

    $verifyPath = New-DeltaMigrationVerificationScript -TargetVersion $Plan.TargetVersion
    try {
        $psql = Join-Path -Path $Connection.BinDirectory -ChildPath 'psql.exe'
        $run = Invoke-DeltaPgCommand -FilePath $psql -Password $Connection.Password -Arguments @(
            '-h', $Connection.PostgresHost, '-p', $Connection.Port, '-U', $Connection.Username, '-d', $DatabaseName,
            '--no-psqlrc', '--set', 'ON_ERROR_STOP=on', '--single-transaction',
            '-f', $Contract.ChainScriptPath, '-f', $verifyPath)
    }
    finally {
        Remove-Item -LiteralPath $verifyPath -Force -ErrorAction SilentlyContinue
    }

    $after = Get-DeltaDatabaseSchemaState -Connection $Connection -DatabaseName $DatabaseName
    $succeeded = ($run.ExitCode -eq 0 -and $after.Version -eq $Plan.TargetVersion)
    return [pscustomobject]@{
        Succeeded       = $succeeded
        VersionBefore   = $before.Version
        VersionAfter    = $after.Version
        DatabaseChanged = ($after.Version -ne $before.Version) -or (-not $after.Reachable)
        Output          = $run.Output
    }
}

# ---------------------------------------------------------------------------
# Verified database backup
# ---------------------------------------------------------------------------

function Get-DeltaFreeBytes {
    param([Parameter(Mandatory)][string]$Path)
    $root = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($Path))
    return ([System.IO.DriveInfo]::new($root)).AvailableFreeSpace
}

function Backup-DeltaDatabase {
    <#
      pg_dump -Fc of the whole database to $DestinationFile, then proven
      restorable-as-an-archive: pg_restore --list must read it and list
      dts_system_info's data. Refuses up front if the drive has less free
      space than the database's own size plus 256 MB. Returns
      @{ Succeeded; Path; Sha256; SizeBytes; SchemaVersion; Error }.
    #>
    param(
        [Parameter(Mandatory)]$Connection,
        [Parameter(Mandatory)][string]$DatabaseName,
        [Parameter(Mandatory)][string]$DestinationFile
    )

    $result = [ordered]@{ Succeeded = $false; Path = $DestinationFile; Sha256 = $null; SizeBytes = 0; SchemaVersion = $null; Error = $null }
    $fail = { param($m) $result.Error = $m; return [pscustomobject]$result }

    $escaped = $DatabaseName.Replace("'", "''")
    $size = Invoke-DeltaPsqlQuery -Connection $Connection -DatabaseName 'postgres' -Sql "SELECT pg_database_size('$escaped');"
    $dbBytes = 0L
    if ($size.ExitCode -ne 0 -or -not [long]::TryParse((($size.Output -join '').Trim()), [ref]$dbBytes)) {
        return (& $fail "Could not read the size of database '$DatabaseName': $(($size.Output -join ' ').Trim())")
    }

    $dir = Split-Path -Path $DestinationFile -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $free = Get-DeltaFreeBytes -Path $dir
    $needed = $dbBytes + 256MB
    if ($free -lt $needed) {
        return (& $fail ("Not enough free disk space for the database backup in {0}: {1:N0} MB free, at least {2:N0} MB needed." -f $dir, ($free / 1MB), ($needed / 1MB)))
    }

    $state = Get-DeltaDatabaseSchemaState -Connection $Connection -DatabaseName $DatabaseName
    $result.SchemaVersion = $state.Version

    $pgDump = Join-Path -Path $Connection.BinDirectory -ChildPath 'pg_dump.exe'
    $dump = Invoke-DeltaPgCommand -FilePath $pgDump -Password $Connection.Password -Arguments @(
        '-h', $Connection.PostgresHost, '-p', $Connection.Port, '-U', $Connection.Username,
        '--format=custom', '--file', $DestinationFile, $DatabaseName)
    if ($dump.ExitCode -ne 0) {
        Remove-Item -LiteralPath $DestinationFile -Force -ErrorAction SilentlyContinue
        return (& $fail "pg_dump failed (exit $($dump.ExitCode)): $(($dump.Output -join ' ').Trim())")
    }
    if (-not (Test-Path -LiteralPath $DestinationFile) -or (Get-Item -LiteralPath $DestinationFile).Length -eq 0) {
        return (& $fail 'pg_dump reported success but the backup file is missing or empty.')
    }

    $pgRestore = Join-Path -Path $Connection.BinDirectory -ChildPath 'pg_restore.exe'
    $list = Invoke-DeltaPgCommand -FilePath $pgRestore -Password $Connection.Password -Arguments @('--list', $DestinationFile)
    if ($list.ExitCode -ne 0) {
        return (& $fail "The backup could not be read back with pg_restore --list (exit $($list.ExitCode)): $(($list.Output -join ' ').Trim())")
    }
    if (-not ($list.Output | Where-Object { $_ -match 'TABLE DATA\s+public\s+dts_system_info\b' })) {
        return (& $fail 'The backup was written, but its table of contents does not include the dts_system_info data - it is not a complete DELTA database backup.')
    }

    $result.SizeBytes = (Get-Item -LiteralPath $DestinationFile).Length
    $result.Sha256 = (Get-FileHash -LiteralPath $DestinationFile -Algorithm SHA256).Hash.ToUpperInvariant()
    $result.Succeeded = $true
    return [pscustomobject]$result
}
