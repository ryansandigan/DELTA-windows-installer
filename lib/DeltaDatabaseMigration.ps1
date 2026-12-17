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

    Post-chain steps (added after v1.0.14 for DELTA 0.3.4). After the last
    version-chain block, upgrade_database.sql may include further files
    unconditionally, outside any \if: "\ir <plain-file>.sql". psql runs them
    on every upgrade, whatever version the chain started from, in the same
    --single-transaction run, before the verification script. They exist
    for data remediations that are not schema-version steps (the first is
    DELTA 0.3.4's 20261209120000_disable_legacy_super_admin_password.sql).
    The contract accepts one only if:
      - it comes after the last chain block (never before, between or
        inside one);
      - its name is a plain file name inside dts_database, and the file
        exists;
      - it contains no psql meta-command, never sets version_no and never
        writes dts_system_info;
      - it is LEDGER-GUARDED: it checks delta_migrations.applied for its
        own name before acting and records exactly one name there
        ("INSERT INTO delta_migrations.applied (name) VALUES ('<name>')").
        That name is how the installer knows whether the step has already
        been applied to a database;
      - any custom session setting it reads (current_setting('x.y')) is one
        this installer knows of ($Script:DeltaOperatorSessionSettings).
    dts_db_schema.sql may include post-chain steps the same way (a fresh
    database is then created with them applied); any \ir in it must name a
    declared post-chain step. Post-chain files are part of the fingerprint.

    MANDATORY and OPTIONAL post-chain steps (official DELTA 0.3.4). A step
    that reads no operator setting is MANDATORY: it needs nothing from
    anyone, so it must have run - its ledger row is required. A step that
    reads an operator setting is OPTIONAL: the installer never collects
    that input (unattended upgrades), and the step is expected to skip
    itself WITHOUT recording its ledger row when the input is absent.
    Official 0.3.4 has one of each:
      - 20261216030000_disable_published_super_admin_seeds.sql (mandatory,
        ledger disable_published_super_admin_seeds): disables super-admin
        passwords still exactly as a published release seeded them;
      - 20261209120000_disable_legacy_super_admin_password.sql (optional,
        ledger disable_legacy_super_admin_password): the sweep for
        independently salted copies of the former default; without the
        former default it raises a NOTICE and returns unrecorded (or records
        itself when no account has a password at all).
    Only MANDATORY ledger rows decide anything: a database at the target
    with a mandatory row missing is planned as a Migrate with no chain
    steps (PostChainOnly), with the same backup, transaction and
    verification as any migration; an optional row missing alone is NOT
    an incomplete upgrade and never triggers a migration. The verification
    script proves the final version_no AND every mandatory ledger row, so a
    failed mandatory step rolls the whole run back. An optional step that
    refuses instead of skipping (e.g. an artifact whose step demands the
    input) also fails the single transaction - fail closed, nothing is
    committed - and is reported as such.

    Session settings for a step (only ever supplied by the test suite; the
    installer's own flows supply none) are passed to that one psql process
    only, as PGOPTIONS "-c <setting>=<value>", set and removed by
    Invoke-DeltaPgCommand exactly like PGPASSWORD, and redacted from any
    captured output. Never written to a file, a command line or a log.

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
$Script:DeltaPlainSqlFilePattern         = '^[A-Za-z0-9_.\-]+\.sql$'
$Script:DeltaLedgerNamePattern           = '^[A-Za-z0-9_]+$'

# Custom session settings a post-chain step may read. A step reading one
# is OPTIONAL (see the header): the installer never supplies it. Anything
# else a post-chain step reads with current_setting('x.y') makes the
# contract invalid - an unknown input dependency.
$Script:DeltaLegacySuperAdminPasswordSetting = 'delta.legacy_super_admin_password'
$Script:DeltaOperatorSessionSettings = @{
    'delta.legacy_super_admin_password' = 'LegacySuperAdminPassword'
}

# Messages DELTA's legacy super-admin sweep can raise. "requires operator
# input" is the pre-release (mandatory-input) form; official 0.3.4 skips
# instead. Both refusals happen before the step changes anything, and the
# run is one transaction, so the database is unchanged.
$Script:DeltaRemediationInputRequiredPattern  = 'Legacy super-admin password check requires operator input'
$Script:DeltaRemediationInputIncorrectPattern = 'Incorrect former default super-admin password'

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
      uses. Returns @{ Steps; PostChainSteps; Errors }. Steps are in file
      order: @{ Order; FromVersion; Variable; File; Line }. PostChainSteps
      are the unconditional "\ir <file>" lines after the last chain block:
      @{ Order; File; Line }. Any line outside the grammar is an error - the
      static plan is only trustworthy if it is provably what psql will do.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $steps     = New-Object System.Collections.Generic.List[object]
    $postChain = New-Object System.Collections.Generic.List[object]
    $errors    = New-Object System.Collections.Generic.List[string]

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
            if ($postChain.Count -gt 0) {
                $errors.Add("line ${lineNo}: version-chain block after the post-chain include on line $($postChain[0].Line) - post-chain includes must come after the last chain block")
            }
            continue
        }

        if (-not $inIf -and $line -match '^\\ir\s+(\S+)$') {
            $file = $Matches[1]
            if ($pendingVar) {
                $errors.Add("line ${lineNo}: '\ir $file' comes between a version SELECT and its \if - a post-chain include must come after the last chain block")
            }
            elseif ($file -notmatch $Script:DeltaPlainSqlFilePattern -or $file -match '\.\.') {
                $errors.Add("line ${lineNo}: post-chain include '$file' is not a plain file name inside dts_database")
            }
            else {
                $postChain.Add([pscustomobject]@{ Order = $postChain.Count + 1; File = $file; Line = $lineNo })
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
            elseif ($file -notmatch $Script:DeltaPlainSqlFilePattern -or $file -match '\.\.') {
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
    if ($pendingVar) { $errors.Add("a version SELECT for :$pendingVar is never followed by its \if") }

    return [pscustomobject]@{ Steps = $steps.ToArray(); PostChainSteps = $postChain.ToArray(); Errors = $errors.ToArray() }
}

function Get-DeltaPostChainStepFacts {
    <#
      Static checks on one post-chain file (see the header). Returns
      @{ LedgerName; Settings; Errors }: the one name the step records in
      delta_migrations.applied, the operator-supplied session settings it
      reads, and every rule it breaks.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$StepText)

    $errors = New-Object System.Collections.Generic.List[string]

    if ([regex]::Matches($StepText, '(?m)^\s*\\[A-Za-z]').Count -gt 0) {
        $errors.Add('contains psql meta-commands')
    }
    if ($StepText -match "(?is)\bSET\s+version_no\s*=") {
        $errors.Add('sets version_no - a post-chain step must not change the schema version')
    }
    elseif ($StepText -match '(?is)\b(INSERT\s+INTO|UPDATE|DELETE\s+FROM|TRUNCATE(\s+TABLE)?)\s+(ONLY\s+)?(public\.)?"?dts_system_info\b') {
        $errors.Add('writes dts_system_info - a post-chain step must not change the schema version')
    }

    $ledger = $null
    $names = @([regex]::Matches($StepText, "(?is)INSERT\s+INTO\s+delta_migrations\.applied\s*\(\s*name\s*\)\s*VALUES\s*\(\s*'([^']*)'\s*\)") |
            ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
    if ($names.Count -eq 0) {
        $errors.Add("does not record itself in delta_migrations.applied - a post-chain step must be ledger-guarded")
    }
    elseif ($names.Count -gt 1) {
        $errors.Add("records several names in delta_migrations.applied ($($names -join ', '))")
    }
    elseif ($names[0] -notmatch $Script:DeltaLedgerNamePattern) {
        $errors.Add("records '$($names[0])' in delta_migrations.applied, which is not a plain ledger name")
    }
    else {
        $ledger = $names[0]
        if ($StepText -notmatch "(?is)FROM\s+delta_migrations\.applied\s+WHERE\s+name\s*=\s*'$([regex]::Escape($ledger))'") {
            $errors.Add("never checks delta_migrations.applied for '$ledger' before acting, so it is not safe to re-run")
        }
    }

    $settings = @()
    foreach ($m in [regex]::Matches($StepText, "(?i)current_setting\(\s*'([^']+)'")) {
        $name = $m.Groups[1].Value
        if ($name -notmatch '\.') { continue }   # a built-in setting, not operator input
        if ($Script:DeltaOperatorSessionSettings.ContainsKey($name)) {
            if ($settings -notcontains $name) { $settings += $name }
        }
        else {
            $errors.Add("reads session setting '$name', which this installer cannot supply")
        }
    }

    return [pscustomobject]@{ LedgerName = $ledger; Settings = $settings; Errors = $errors.ToArray() }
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
        PostChainSteps       = @()
        SeedIncludes         = @()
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

    $seedText = Get-Content -LiteralPath $seedPath -Raw
    $seed = Get-DeltaSchemaSeedVersion -SchemaText $seedText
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

    # Post-chain steps: unconditional includes after the last chain block.
    $postSteps = @()
    $seenPostFile = @{}
    $seenLedger = @{}
    $chainFiles = @($steps | ForEach-Object { $_.File })
    foreach ($p in $parsed.PostChainSteps) {
        $label = "post-chain step $($p.Order) ($($p.File), line $($p.Line))"
        $postPath = Join-Path -Path $dbDir -ChildPath $p.File
        $facts = $null
        if ($seenPostFile.ContainsKey($p.File)) { $errors.Add("$label is included more than once (also line $($seenPostFile[$p.File]))") }
        else { $seenPostFile[$p.File] = $p.Line }
        if ($chainFiles -contains $p.File) { $errors.Add("$label is also a version-chain step") }
        if (-not (Test-Path -LiteralPath $postPath -PathType Leaf)) {
            $errors.Add("$label is referenced but missing")
        }
        else {
            $facts = Get-DeltaPostChainStepFacts -StepText (Get-Content -LiteralPath $postPath -Raw)
            foreach ($e in $facts.Errors) { $errors.Add("${label}: $e") }
            $hashes.Add("$($p.File):$(& $hashOf $postPath)")
            if ($facts.LedgerName) {
                if ($seenLedger.ContainsKey($facts.LedgerName)) { $errors.Add("$label records the same ledger name '$($facts.LedgerName)' as $($seenLedger[$facts.LedgerName])") }
                else { $seenLedger[$facts.LedgerName] = $p.File }
            }
        }
        $settings = $(if ($facts) { @($facts.Settings) } else { @() })
        $postSteps += [pscustomobject]@{
            Order      = $p.Order
            File       = $p.File
            Path       = $postPath
            Line       = $p.Line
            LedgerName = $(if ($facts) { $facts.LedgerName } else { $null })
            Settings   = $settings
            # Reads operator input the installer never supplies -> optional.
            Optional   = (@($settings).Count -gt 0)
        }
    }
    $contract.PostChainSteps = $postSteps

    # A fresh database is created by running dts_db_schema.sql in place, so
    # anything it includes runs too: only declared post-chain steps may be.
    $seedIncludes = @()
    foreach ($m in [regex]::Matches($seedText, '(?m)^[ \t]*\\(i|include|ir|include_relative)[ \t]+(\S+)[ \t]*\r?$')) {
        $cmd = $m.Groups[1].Value; $file = $m.Groups[2].Value
        if ($cmd -notin @('ir', 'include_relative')) {
            $errors.Add("$($Script:DeltaSchemaSeedScriptName) uses \$cmd $file - only \ir of a declared post-chain step is accepted")
        }
        elseif (-not $seenPostFile.ContainsKey($file)) {
            $errors.Add("$($Script:DeltaSchemaSeedScriptName) includes $file, which $($Script:DeltaSchemaChainScriptName) does not declare as a post-chain step")
        }
        else { $seedIncludes += $file }
    }
    $contract.SeedIncludes = $seedIncludes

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

function Get-DeltaMandatoryPostChainSteps {
    <# The contract's post-chain steps whose ledger row is required (see the header). #>
    param([Parameter(Mandatory)]$Contract)
    return @(@($Contract.PostChainSteps) | Where-Object { $_ -and -not $_.Optional })
}

function Get-DeltaOptionalPostChainSteps {
    <# The contract's post-chain steps that may legitimately stay unrecorded. #>
    param([Parameter(Mandatory)]$Contract)
    return @(@($Contract.PostChainSteps) | Where-Object { $_ -and $_.Optional })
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
        Current     already at the target schema, and no post-chain step
                    pending: no migration
        Migrate     the artifact's chain carries it to the target (Steps),
                    or - PostChainOnly - it is already at the target but
                    post-chain steps are not all recorded yet
                    (PostChainSteps): the same backed-up, verified,
                    single-transaction run applies them
        Blocked     nothing may be deployed against this database (Reason)

      $PendingPostChainSteps is the caller's reading of the database's
      ledger (Get-DeltaPostChainState .Pending: MANDATORY steps not yet
      recorded - an optional step missing its row never makes a database
      at the target anything but Current). Callers that pass nothing get
      the v1.0.14 decision: Current means nothing to run.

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
        [AllowNull()][AllowEmptyString()][string]$CurrentVersion,
        [AllowNull()][AllowEmptyCollection()][object[]]$PendingPostChainSteps = @()
    )

    $target = $Contract.TargetSchemaVersion
    # Defence in depth: an optional step never drives a migration, even if a
    # caller hands one over.
    $pendingPost = @($PendingPostChainSteps | Where-Object { $_ -and -not ($_.PSObject.Properties['Optional'] -and $_.Optional) })
    $plan = [ordered]@{
        Action         = $null
        Reason         = $null
        FromVersion    = $CurrentVersion
        TargetVersion  = $target
        Steps          = @()
        PostChainSteps = @()
        PostChainOnly  = $false
        Message        = $null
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
        if ($pendingPost.Count -gt 0) {
            $plan.PostChainSteps = $pendingPost
            $plan.PostChainOnly  = $true
            return (& $done 'Migrate' $null "The database is already at schema $target, but post-chain step(s) not yet recorded will be applied: $(($pendingPost | ForEach-Object { $_.File }) -join ', ').")
        }
        return (& $done 'Current' $null "The database is already at schema $target.")
    }

    $sim = Invoke-DeltaChainSimulation -Steps $Contract.Steps -StartVersion $CurrentVersion
    if ($sim.Steps.Count -gt 0) {
        $plan.Steps = $sim.Steps
        $plan.PostChainSteps = $pendingPost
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

function ConvertTo-DeltaPgOptionsValue {
    <#
      Escapes one value for PGOPTIONS. libpq splits PGOPTIONS on
      whitespace and treats a backslash as "take the next character
      literally" (pg_split_opts), so every backslash is doubled and every
      whitespace character is preceded by a backslash. Nothing else needs
      escaping: the value is never parsed by a shell.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') { [void]$sb.Append('\\') }
        elseif ([char]::IsWhiteSpace($ch)) { [void]$sb.Append('\').Append($ch) }
        else { [void]$sb.Append($ch) }
    }
    return $sb.ToString()
}

function ConvertTo-DeltaPgOptionsText {
    <#
      "-c name=value" for each session setting, escaped for PGOPTIONS.
      $Settings maps a setting name to a SecureString. Names must be plain
      dotted identifiers; values must not be empty. The returned text
      contains the plain values: the caller puts it in the environment of
      one child process and drops it.
    #>
    param([Parameter(Mandatory)][hashtable]$Settings)
    $parts = @()
    foreach ($name in @($Settings.Keys | Sort-Object)) {
        if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)+$') {
            throw "Refusing to pass session setting '$name': not a plain dotted setting name."
        }
        $secure = $Settings[$name]
        if ($secure -isnot [SecureString]) { throw "Session setting '$name' must be passed as a SecureString." }
        $plainValue = ConvertTo-PlainText -SecureString $secure
        if ($plainValue.Length -eq 0) { throw "Session setting '$name' has an empty value." }
        $parts += "-c $name=$(ConvertTo-DeltaPgOptionsValue -Value $plainValue)"
        $plainValue = $null
    }
    return ($parts -join ' ')
}

function Hide-DeltaSecretText {
    <#
      Replaces every occurrence of each secret (and its PGOPTIONS-escaped
      form) in captured client output with <redacted>. Defence in depth:
      PostgreSQL and the DELTA steps never echo these values, but a
      malformed option or a future error message must not be able to put
      one on the console or in a transcript. Values shorter than 3
      characters are not searched for (they would mangle ordinary text).
    #>
    param(
        [AllowNull()][AllowEmptyCollection()][string[]]$Lines,
        [AllowNull()][AllowEmptyCollection()][string[]]$Secrets
    )
    $forms = @()
    foreach ($s in @($Secrets | Where-Object { $_ -and $_.Length -ge 3 })) {
        $forms += $s
        $escaped = ConvertTo-DeltaPgOptionsValue -Value $s
        if ($escaped -ne $s) { $forms += $escaped }
    }
    $forms = @($forms | Sort-Object -Property Length -Descending)
    return @(foreach ($line in @($Lines)) {
            $text = "$line"
            foreach ($f in $forms) { $text = $text.Replace($f, '<redacted>') }
            $text
        })
}

function Invoke-DeltaPgCommand {
    <#
      Runs a PostgreSQL client executable with PGPASSWORD set only for the
      duration of the call. Returns @{ ExitCode; Output } - never throws
      for a non-zero exit. psql writes NOTICEs to stderr, so the global
      'Stop' preference is relaxed around the call, as everywhere else in
      this installer.

      -SessionSettings (name -> SecureString) is the only way an operator
      value reaches a SQL step: it becomes PGOPTIONS "-c name=value" for
      this one child process, appended to any PGOPTIONS the operator
      already had, and PGOPTIONS is restored (or removed) in the same
      finally block that restores PGPASSWORD - on success, on a non-zero
      exit and on an exception alike. The values never appear in the
      argument list, and the connection password and every session value
      are redacted from the returned output.
    #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][SecureString]$Password,
        [hashtable]$SessionSettings
    )

    $plain = ConvertTo-PlainText -SecureString $Password
    $secrets = @($plain)
    $optionsText = $null
    if ($SessionSettings -and $SessionSettings.Count -gt 0) {
        $optionsText = ConvertTo-DeltaPgOptionsText -Settings $SessionSettings
        foreach ($v in $SessionSettings.Values) { $secrets += (ConvertTo-PlainText -SecureString $v) }
    }
    $hadPgOptions = Test-Path -Path Env:\PGOPTIONS
    $previousPgOptions = $env:PGOPTIONS
    $previousPgPassword = $env:PGPASSWORD
    $previousEap = $ErrorActionPreference
    $output = @()
    $exitCode = $null
    try {
        $ErrorActionPreference = 'Continue'
        $env:PGPASSWORD = $plain
        if ($optionsText) {
            $env:PGOPTIONS = if ($hadPgOptions -and $previousPgOptions) { "$previousPgOptions $optionsText" } else { $optionsText }
        }
        $output = & $FilePath @Arguments 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousEap
        if ($null -eq $previousPgPassword) { Remove-Item -Path Env:\PGPASSWORD -ErrorAction SilentlyContinue }
        else { $env:PGPASSWORD = $previousPgPassword }
        if ($optionsText) {
            if ($hadPgOptions) { $env:PGOPTIONS = $previousPgOptions }
            else { Remove-Item -Path Env:\PGOPTIONS -ErrorAction SilentlyContinue }
        }
        $plain = $null
        $optionsText = $null
    }
    $lines = @(Hide-DeltaSecretText -Lines @($output | ForEach-Object { "$_" }) -Secrets $secrets)
    $secrets = $null
    return [pscustomobject]@{ ExitCode = $exitCode; Output = $lines }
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

function Get-DeltaPostChainState {
    <#
      Read-only. Which of the contract's post-chain steps this database has
      already recorded in delta_migrations.applied.

      Returns @{ LedgerExists; Recorded; Pending; OptionalUnrecorded; Error }.
        Pending             MANDATORY steps not recorded - the only thing
                            that makes a database at the target need a run
        OptionalUnrecorded  OPTIONAL steps not recorded - informational
                            only; never "incomplete", never a reason to
                            migrate or to refuse activation
      A contract with no post-chain steps runs no query.
    #>
    param(
        [Parameter(Mandatory)]$Connection,
        [Parameter(Mandatory)][string]$DatabaseName,
        [Parameter(Mandatory)]$Contract
    )

    $result = [ordered]@{ LedgerExists = $false; Recorded = @(); Pending = @(); OptionalUnrecorded = @(); Error = $null }
    $steps = @($Contract.PostChainSteps)
    if ($steps.Count -eq 0) { return [pscustomobject]$result }
    $fail = { param($r) $result.Error = ($r.Output -join "`n").Trim(); return [pscustomobject]$result }

    $r = Invoke-DeltaPsqlQuery -Connection $Connection -DatabaseName $DatabaseName -Sql "SELECT (to_regclass('delta_migrations.applied') IS NOT NULL);"
    if ($r.ExitCode -ne 0) { return (& $fail $r) }
    if ((($r.Output -join '').Trim()) -eq 't') {
        $result.LedgerExists = $true
        $r = Invoke-DeltaPsqlQuery -Connection $Connection -DatabaseName $DatabaseName -Sql 'SELECT name FROM delta_migrations.applied ORDER BY name;'
        if ($r.ExitCode -ne 0) { return (& $fail $r) }
        $result.Recorded = @($r.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    }
    $result.Pending            = @(Get-DeltaMandatoryPostChainSteps -Contract $Contract | Where-Object { $result.Recorded -notcontains $_.LedgerName })
    $result.OptionalUnrecorded = @(Get-DeltaOptionalPostChainSteps -Contract $Contract | Where-Object { $result.Recorded -notcontains $_.LedgerName })
    return [pscustomobject]$result
}

function Get-DeltaDisabledSuperAdminAccounts {
    <#
      Read-only. The super-admin accounts whose password is empty - i.e.
      password login disabled, as DELTA 0.3.4's remediations leave an
      account whose password was still a published release seed (or, with
      the optional sweep, the former default).
      Reported to the operator after an upgrade; never changed here.
      Returns @{ Accounts; Error }.
    #>
    param(
        [Parameter(Mandatory)]$Connection,
        [Parameter(Mandatory)][string]$DatabaseName
    )
    $r = Invoke-DeltaPsqlQuery -Connection $Connection -DatabaseName $DatabaseName -Sql "SELECT (to_regclass('public.super_admin_users') IS NOT NULL);"
    if ($r.ExitCode -ne 0) { return [pscustomobject]@{ Accounts = @(); Error = ($r.Output -join "`n").Trim() } }
    if ((($r.Output -join '').Trim()) -ne 't') { return [pscustomobject]@{ Accounts = @(); Error = $null } }
    $r = Invoke-DeltaPsqlQuery -Connection $Connection -DatabaseName $DatabaseName -Sql "SELECT email FROM public.super_admin_users WHERE password = '' ORDER BY email;"
    if ($r.ExitCode -ne 0) { return [pscustomobject]@{ Accounts = @(); Error = ($r.Output -join "`n").Trim() } }
    return [pscustomobject]@{ Accounts = @($r.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ }); Error = $null }
}

# ---------------------------------------------------------------------------
# Migration
# ---------------------------------------------------------------------------

function New-DeltaMigrationVerificationScript {
    <#
      The last file of the migration transaction. Raises - and so rolls the
      whole transaction back - unless dts_system_info holds exactly one row
      at $TargetVersion AND every name in $RequiredLedgerNames (the
      contract's MANDATORY post-chain steps) is recorded in
      delta_migrations.applied.
      Both inputs have already passed strict patterns (schema version,
      plain ledger name), so embedding them is safe; anything else is
      refused here too.
    #>
    param(
        [Parameter(Mandatory)][string]$TargetVersion,
        [AllowEmptyCollection()][string[]]$RequiredLedgerNames = @()
    )

    if ($TargetVersion -notmatch $Script:DeltaSchemaVersionPattern) {
        throw "Refusing to build a verification script for '$TargetVersion'."
    }
    $names = @($RequiredLedgerNames | Where-Object { $_ } | Select-Object -Unique)
    foreach ($n in $names) {
        if ($n -notmatch $Script:DeltaLedgerNamePattern) { throw "Refusing to build a verification script for ledger name '$n'." }
    }
    $ledgerCheck = ''
    if ($names.Count -gt 0) {
        $list = ($names | ForEach-Object { "'$_'" }) -join ', '
        $label = $names -join ', '
        $ledgerCheck = @"

    IF to_regclass('delta_migrations.applied') IS NULL THEN
        RAISE EXCEPTION 'DELTA migration verification failed: delta_migrations.applied does not exist, so post-chain step(s) $label were not recorded';
    END IF;
    SELECT count(DISTINCT name) INTO recorded FROM delta_migrations.applied WHERE name IN ($list);
    IF recorded <> $($names.Count) THEN
        RAISE EXCEPTION 'DELTA migration verification failed: expected post-chain step(s) $label recorded in delta_migrations.applied, found % of $($names.Count)', recorded;
    END IF;
"@
    }
    $path = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "delta-migration-verify-$([guid]::NewGuid().ToString('N')).sql"
    $sql = @"
DO `$delta_verify`$
DECLARE
    row_count integer;
    landed text;
    recorded integer;
BEGIN
    SELECT count(*), max(version_no) INTO row_count, landed FROM public.dts_system_info;
    IF row_count <> 1 OR landed IS DISTINCT FROM '$TargetVersion' THEN
        RAISE EXCEPTION 'DELTA migration verification failed: expected exactly one dts_system_info row at $TargetVersion, found % row(s), version %', row_count, landed;
    END IF;$ledgerCheck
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
      @{ Succeeded; VersionBefore; VersionAfter; DatabaseChanged;
         PostChainPending; OptionalSkipped; Notices; FailureKind; Output }.
      Succeeded requires the target version AND every MANDATORY post-chain
      step recorded in the ledger (re-read after the run, on top of the
      in-transaction verification). OptionalSkipped names the optional
      steps still unrecorded after a successful run (they skipped
      themselves - not a failure); Notices are the NOTICE lines psql
      printed (e.g. "Optional super-admin password sweep skipped").
      DatabaseChanged is what recovery decisions key off: $false means the
      database was verified unchanged after a failure - same version, and
      no post-chain ledger row (mandatory or optional) added. FailureKind
      maps the legacy super-admin sweep's two refusals
      ('OperatorInputRequired', 'OperatorInputIncorrect'); both leave the
      database unchanged.

      -SessionSettings (setting name -> SecureString) is handed to the one
      psql process that runs the chain, and to no other call. The
      installer's own flows pass none; only the test suite does.
    #>
    param(
        [Parameter(Mandatory)]$Connection,
        [Parameter(Mandatory)][string]$DatabaseName,
        [Parameter(Mandatory)]$Contract,
        [Parameter(Mandatory)]$Plan,
        [hashtable]$SessionSettings
    )

    if ($Plan.Action -ne 'Migrate') { throw "Invoke-DeltaSchemaMigration called for a '$($Plan.Action)' plan." }

    $allLedgerNames = @($Contract.PostChainSteps | ForEach-Object { $_.LedgerName } | Where-Object { $_ })
    $mandatoryNames = @(Get-DeltaMandatoryPostChainSteps -Contract $Contract | ForEach-Object { $_.LedgerName } | Where-Object { $_ })
    $before = Get-DeltaDatabaseSchemaState -Connection $Connection -DatabaseName $DatabaseName
    if (-not $before.Initialized -or $before.Version -ne $Plan.FromVersion) {
        return [pscustomobject]@{
            Succeeded = $false; VersionBefore = $before.Version; VersionAfter = $before.Version; DatabaseChanged = $false
            PostChainPending = @(); OptionalSkipped = @(); Notices = @(); FailureKind = $null
            Output = @("The database is at '$($before.Version)', not at '$($Plan.FromVersion)' as planned. Nothing was run.")
        }
    }
    $postBefore = Get-DeltaPostChainState -Connection $Connection -DatabaseName $DatabaseName -Contract $Contract

    $verifyPath = New-DeltaMigrationVerificationScript -TargetVersion $Plan.TargetVersion -RequiredLedgerNames $mandatoryNames
    $pgArgs = @{
        FilePath  = (Join-Path -Path $Connection.BinDirectory -ChildPath 'psql.exe')
        Password  = $Connection.Password
        Arguments = @(
            '-h', $Connection.PostgresHost, '-p', $Connection.Port, '-U', $Connection.Username, '-d', $DatabaseName,
            '--no-psqlrc', '--set', 'ON_ERROR_STOP=on', '--single-transaction',
            '-f', $Contract.ChainScriptPath, '-f', $verifyPath)
    }
    if ($SessionSettings -and $SessionSettings.Count -gt 0) { $pgArgs.SessionSettings = $SessionSettings }
    try {
        $run = Invoke-DeltaPgCommand @pgArgs
    }
    finally {
        Remove-Item -LiteralPath $verifyPath -Force -ErrorAction SilentlyContinue
    }

    $after = Get-DeltaDatabaseSchemaState -Connection $Connection -DatabaseName $DatabaseName
    $postAfter = Get-DeltaPostChainState -Connection $Connection -DatabaseName $DatabaseName -Contract $Contract
    $ledgerComplete = ($mandatoryNames.Count -eq 0) -or (-not $postAfter.Error -and @($postAfter.Pending).Count -eq 0)
    # Any new ledger row - mandatory or optional - is a committed change.
    $ledgerChanged = ($allLedgerNames.Count -gt 0) -and (
        [bool]$postAfter.Error -or @(@($postAfter.Recorded) | Where-Object { @($postBefore.Recorded) -notcontains $_ }).Count -gt 0)
    $succeeded = ($run.ExitCode -eq 0 -and $after.Version -eq $Plan.TargetVersion -and $ledgerComplete)
    return [pscustomobject]@{
        Succeeded        = $succeeded
        VersionBefore    = $before.Version
        VersionAfter     = $after.Version
        DatabaseChanged  = ($after.Version -ne $before.Version) -or (-not $after.Reachable) -or $ledgerChanged
        PostChainPending = @($postAfter.Pending | ForEach-Object { $_.LedgerName })
        OptionalSkipped  = $(if ($succeeded) { @($postAfter.OptionalUnrecorded | ForEach-Object { $_.LedgerName }) } else { @() })
        Notices          = @(Get-DeltaPsqlNotices -Output $run.Output)
        FailureKind      = $(if ($succeeded) { $null } else { Get-DeltaMigrationFailureKind -Output $run.Output })
        Output           = $run.Output
    }
}

function Get-DeltaPsqlNotices {
    <#
      The NOTICE messages in psql output ("psql:<file>:<line>: NOTICE:  <text>"
      or "NOTICE:  <text>"), text only, de-duplicated in order. Official
      DELTA 0.3.4 reports a skipped optional sweep this way.
    #>
    param([AllowNull()][AllowEmptyCollection()][string[]]$Output)
    $seen = New-Object System.Collections.Generic.List[string]
    foreach ($line in @($Output)) {
        if ("$line" -match 'NOTICE:\s+(.+?)\s*$') {
            $text = $Matches[1]
            if (-not $seen.Contains($text)) { $seen.Add($text) }
        }
    }
    return $seen.ToArray()
}

function Get-DeltaMigrationFailureKind {
    <#
      'OperatorInputRequired' / 'OperatorInputIncorrect' when the psql
      output carries the legacy super-admin sweep's own refusal; $null for
      any other failure. The installer supplies no input, so with official
      0.3.4 neither occurs; 'OperatorInputRequired' means an artifact whose
      step demands input the installer does not collect (fail closed).
    #>
    param([AllowNull()][AllowEmptyCollection()][string[]]$Output)
    $text = (@($Output) -join "`n")
    if ($text -match $Script:DeltaRemediationInputRequiredPattern) { return 'OperatorInputRequired' }
    if ($text -match $Script:DeltaRemediationInputIncorrectPattern) { return 'OperatorInputIncorrect' }
    return $null
}

# ---------------------------------------------------------------------------
# Administrator account
# ---------------------------------------------------------------------------

function Get-DeltaAdminAccountUpsertSql {
    <#
      The psql script that creates the DELTA administrator account or, when
      it already exists, sets its password - the one statement both the
      fresh-install step (init_db.ps1) and the operator-confirmed reset
      flow (setup.ps1) run. Since DELTA 0.3.4 the schema no longer seeds an
      administrator, so an UPDATE alone finds nothing on a fresh database.

      The password never appears in the script: psql's \getenv imports it
      from $PasswordVariable (set by the caller for that one psql process
      only) and the quoted :'password' form escapes it as a literal. The
      email is a fixed installer value, quoted here. RETURNING email gives
      the caller exactly one row to verify.
    #>
    param(
        [Parameter(Mandatory)][string]$Email,
        [string]$PasswordVariable = 'DELTA_ADMIN_NEW_PASSWORD'
    )
    if ($PasswordVariable -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw "Invalid environment variable name '$PasswordVariable'." }
    $escapedEmail = $Email.Replace("'", "''")
    return @(
        "\getenv password $PasswordVariable"
        'INSERT INTO public.super_admin_users (first_name, last_name, email, password)'
        "VALUES ('admin', 'admin', '$escapedEmail', crypt(:'password', gen_salt('bf', 10)))"
        'ON CONFLICT (email) DO UPDATE SET password = EXCLUDED.password'
        'RETURNING email;'
    )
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
