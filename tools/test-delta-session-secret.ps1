<#
.SYNOPSIS
    Validates the installer's SESSION_SECRET handling (installer v1.0.16).

.DESCRIPTION
    DELTA signs its session cookies with SESSION_SECRET. The installer
    generates it for a new configuration and, on an update, replaces it only
    when it is missing, empty, the .env.example placeholder or a published
    value. An operator's own value is kept exactly. The value is never printed.

    Covered:
      A. Get-DeltaSessionSecretAssessment - every status, the parsing rules
         (quotes, trailing comments, case, duplicate lines: last wins) and
         that the result never carries the value.
      B. New-DeltaSessionSecret - format, length, decoded size, uniqueness.
      C. The production New-DeltaEnvironmentFile (taken from setup.ps1's own
         AST, never dot-sourcing setup.ps1) against temporary directories:
         fresh install, update with each published value, a missing line, a
         custom value kept, a weak custom value kept with a warning,
         idempotency, the Recreate path, the backup, every other line
         unchanged, and no secret in any console output.
      D. Protect-DeltaEnvironmentFiles - .env and .env.bak-* restricted,
         other files untouched, the service-account Read only on .env.
      E. setup.ps1 wiring - the runtime-backup copies and a restored .env are
         restricted; the completion screen notice; the .env.example
         placeholder.

    Exits 0 if every case passes, 1 otherwise.

.EXAMPLE
    .\tools\test-delta-session-secret.ps1
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Script:ProjectRoot = if ($PSScriptRoot) { Split-Path -Path $PSScriptRoot -Parent } else { (Get-Location).Path }
. (Join-Path -Path $Script:ProjectRoot -ChildPath 'lib\DeltaInstaller.Common.ps1')

$Script:Failures = 0
$Script:Total = 0
function Assert-Equal {
    param([Parameter(Mandatory)][string]$Name, [AllowNull()]$Expected, [AllowNull()]$Actual)
    $Script:Total++
    if ("$Expected" -ceq "$Actual") { Microsoft.PowerShell.Utility\Write-Host "[PASS] $Name" -ForegroundColor Green }
    else { $Script:Failures++; Microsoft.PowerShell.Utility\Write-Host "[FAIL] $Name`n       expected: $Expected`n       actual:   $Actual" -ForegroundColor Red }
}
function Assert-True { param([Parameter(Mandatory)][string]$Name, [bool]$Condition) Assert-Equal -Name $Name -Expected $true -Actual $Condition }

# Published values (public: the .env.example of installer v1.0.0-v1.0.15 and
# DELTA's development default). Used only as inputs here.
$PublishedExample = 'GhdfJDSKjdksdjasfnasdlkasjd=='
$DevDefault = 'not-random-dev-secret'

# ---------------------------------------------------------------------------
# A. Assessment
# ---------------------------------------------------------------------------
$assess = { param([string[]]$Lines) Get-DeltaSessionSecretAssessment -SourceLines $Lines }
$cases = @(
    @{ Name = 'missing line';                         Lines = @('PORT=3000');                                                       Status = 'Missing' }
    @{ Name = 'no lines at all';                      Lines = @();                                                                  Status = 'Missing' }
    @{ Name = 'commented-out line ignored';           Lines = @("# SESSION_SECRET=`"$PublishedExample`"");                          Status = 'Missing' }
    @{ Name = 'empty unquoted';                       Lines = @('SESSION_SECRET=');                                                 Status = 'Empty' }
    @{ Name = 'empty quoted';                         Lines = @('SESSION_SECRET=""');                                               Status = 'Empty' }
    @{ Name = 'blank quoted';                         Lines = @('SESSION_SECRET="   "');                                            Status = 'Empty' }
    @{ Name = 'placeholder';                          Lines = @('SESSION_SECRET="__GENERATED_BY_INSTALLER__" # setup.ps1 replaces this with a random secret'); Status = 'Placeholder' }
    @{ Name = 'published example, double-quoted';     Lines = @("SESSION_SECRET=`"$PublishedExample`" # should be random string for production"); Status = 'KnownPublic' }
    @{ Name = 'published example, single-quoted';     Lines = @("SESSION_SECRET='$PublishedExample'");                              Status = 'KnownPublic' }
    @{ Name = 'published example, unquoted + comment'; Lines = @("SESSION_SECRET=$PublishedExample # note");                        Status = 'KnownPublic' }
    @{ Name = 'published example, spaces around =';   Lines = @("  SESSION_SECRET = `"$PublishedExample`"");                        Status = 'KnownPublic' }
    @{ Name = 'DELTA development default';            Lines = @("SESSION_SECRET=`"$DevDefault`"");                                  Status = 'KnownPublic' }
    @{ Name = 'lower-case key (installer matches case-insensitively)'; Lines = @("session_secret=$DevDefault");                     Status = 'KnownPublic' }
    @{ Name = 'custom long value';                    Lines = @('SESSION_SECRET="Q2xvdWRzLWFuZC1yYWluYm93cy1hcmUtbm90LXNlY3JldHMtMTIz"'); Status = 'Custom' }
    @{ Name = 'custom value that only contains the example'; Lines = @("SESSION_SECRET=`"x$PublishedExample`"");                    Status = 'Custom' }
    @{ Name = 'duplicates: custom first, published last (last wins)'; Lines = @('SESSION_SECRET="operator-chosen-secret-operator-chosen"', "SESSION_SECRET=`"$PublishedExample`""); Status = 'KnownPublic' }
    @{ Name = 'duplicates: published first, custom last (last wins)'; Lines = @("SESSION_SECRET=`"$PublishedExample`"", 'SESSION_SECRET="operator-chosen-secret-operator-chosen"'); Status = 'Custom' }
)
foreach ($c in $cases) {
    $a = & $assess $c.Lines
    Assert-Equal -Name "A. $($c.Name) -> $($c.Status)" -Expected $c.Status -Actual $a.Status
    Assert-Equal -Name "A. $($c.Name) -> NeedsNewSecret $($c.Status -ne 'Custom')" -Expected ($c.Status -ne 'Custom') -Actual $a.NeedsNewSecret
}
$weak = & $assess @('SESSION_SECRET="short-but-mine"')
Assert-True -Name 'A. a short operator value is Custom and Weak (kept, warned)' -Condition ($weak.Status -eq 'Custom' -and $weak.Weak -and -not $weak.NeedsNewSecret)
$strong = & $assess @('SESSION_SECRET="0123456789abcdef0123456789abcdef"')
Assert-True -Name 'A. a 32-character operator value is not Weak' -Condition (-not $strong.Weak)
foreach ($v in @($PublishedExample, $DevDefault, 'operator-chosen-secret-operator-chosen')) {
    $json = (& $assess @("SESSION_SECRET=`"$v`"")) | ConvertTo-Json -Compress
    Assert-True -Name "A. the assessment never carries the value ($($v.Length) chars)" -Condition (-not $json.Contains($v))
}

# ---------------------------------------------------------------------------
# B. Generation
# ---------------------------------------------------------------------------
$generated = @(1..200 | ForEach-Object { New-DeltaSessionSecret })
Assert-True -Name 'B. 64 characters of [A-Za-z0-9_-] (base64url, no padding)' -Condition (-not @($generated | Where-Object { $_ -notmatch '^[A-Za-z0-9_-]{64}$' }).Count)
Assert-Equal -Name 'B. 200 generated secrets are all different' -Expected 200 -Actual (@($generated | Sort-Object -Unique).Count)
$decoded = [Convert]::FromBase64String(($generated[0].Replace('-', '+').Replace('_', '/')))
Assert-Equal -Name 'B. decodes to 48 random bytes' -Expected 48 -Actual $decoded.Length
$generatedAssessment = & $assess @("SESSION_SECRET=`"$($generated[0])`"")
Assert-True -Name 'B. a generated secret is a strong Custom value (kept on the next run)' -Condition ($generatedAssessment.Status -eq 'Custom' -and -not $generatedAssessment.Weak)

# ---------------------------------------------------------------------------
# C. The production New-DeltaEnvironmentFile, on temporary directories
# ---------------------------------------------------------------------------
function Get-FunctionDefinitionText {
    param([string]$Path, [string]$FunctionName)
    $t = $null; $e = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$t, [ref]$e)
    $d = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $FunctionName }, $true)
    if (-not $d) { throw "$FunctionName not found in $Path" }
    return $d.Extent.Text
}
$setupPath = Join-Path -Path $Script:ProjectRoot -ChildPath 'setup.ps1'
. ([scriptblock]::Create((Get-FunctionDefinitionText -Path $setupPath -FunctionName 'New-DeltaEnvironmentFile')))

$Script:TempRoot = Join-Path -Path ([IO.Path]::GetTempPath()) -ChildPath ('delta-session-secret-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $Script:TempRoot -Force | Out-Null
$templatePath = Join-Path -Path $Script:ProjectRoot -ChildPath '.env.example'
function Resolve-DeltaEnvironmentTemplatePath { [pscustomobject]@{ Path = $templatePath; IsFallback = $false } }
function Stop-Setup { param([string]$Message) throw "Stop-Setup: $Message" }
# Every console line the function writes is captured, to prove the secret never appears.
$Script:Captured = New-Object System.Collections.Generic.List[string]
function Write-Host { param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, $ForegroundColor, [switch]$NoNewline) $Script:Captured.Add((@($Object) | ForEach-Object { "$_" }) -join ' ') }
$dbUrl = 'postgresql://delta:pw@localhost:5432/delta_db'

function Invoke-EnvCase {
    param([string]$Name, [AllowNull()][string[]]$Existing, [switch]$Recreate)
    $dir = Join-Path -Path $Script:TempRoot -ChildPath $Name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $Script:DeltaRuntimeRoot = $dir
    $envPath = Join-Path -Path $dir -ChildPath '.env'
    if ($null -ne $Existing) { Set-Content -LiteralPath $envPath -Value $Existing -Encoding utf8 }
    $Script:Captured.Clear(); $Script:DeltaSessionSecretAction = $null
    New-DeltaEnvironmentFile -DatabaseUrl $dbUrl -ForceRegenerateFromTemplate:$Recreate
    $lines = @(Get-Content -LiteralPath $envPath)
    $secretLines = @($lines | Where-Object { $_ -match '^\s*SESSION_SECRET\s*=' })
    $value = if ($secretLines.Count) { Get-EnvFileValue -Path $envPath -Key 'SESSION_SECRET' } else { $null }
    return [pscustomobject]@{ Dir = $dir; Lines = $lines; SecretLines = $secretLines; Value = $value; Action = $Script:DeltaSessionSecretAction
        Output = ($Script:Captured -join "`n"); Backups = @(Get-ChildItem -LiteralPath $dir -Filter '.env.bak-*' -Force | ForEach-Object { $_.FullName }) }
}
$template = @(Get-Content -LiteralPath $templatePath)
Assert-True -Name 'C. .env.example carries the placeholder, not a usable secret' -Condition ((& $assess $template).Status -eq 'Placeholder')

# C1 fresh install
$r = Invoke-EnvCase -Name 'fresh'
Assert-Equal -Name 'C1 fresh install: Generated' -Expected 'Generated' -Actual $r.Action
Assert-True -Name 'C1 fresh install: one SESSION_SECRET line, a generated 64-character value' -Condition ($r.SecretLines.Count -eq 1 -and $r.Value -match '^[A-Za-z0-9_-]{64}$')
Assert-True -Name 'C1 fresh install: the template comment is kept on the line' -Condition ($r.SecretLines[0].EndsWith('# setup.ps1 replaces this with a random secret'))
$otherTemplate = @($template | Where-Object { $_ -notmatch '^\s*(SESSION_SECRET|DATABASE_URL)\s*=' })
$otherWritten = @($r.Lines | Where-Object { $_ -notmatch '^\s*(SESSION_SECRET|DATABASE_URL)\s*=' })
Assert-True -Name 'C1 fresh install: every other template line unchanged' -Condition (($otherTemplate -join "`n") -ceq ($otherWritten -join "`n"))
Assert-True -Name 'C1 fresh install: the secret appears in no console output' -Condition (-not $r.Output.Contains($r.Value))
$freshValue = $r.Value

# C2 idempotency: a second run keeps the generated value
$Script:DeltaRuntimeRoot = $r.Dir; $Script:Captured.Clear(); $Script:DeltaSessionSecretAction = $null
New-DeltaEnvironmentFile -DatabaseUrl $dbUrl
Assert-Equal -Name 'C2 repeat run: Kept' -Expected 'Kept' -Actual $Script:DeltaSessionSecretAction
Assert-Equal -Name 'C2 repeat run: same secret' -Expected $freshValue -Actual (Get-EnvFileValue -Path (Join-Path $r.Dir '.env') -Key 'SESSION_SECRET')
Assert-True -Name 'C2 repeat run: secret not in output' -Condition (-not ($Script:Captured -join "`n").Contains($freshValue))

# C3 update with the published example (the v1.0.0-v1.0.15 fresh-install state)
$old = @($template | ForEach-Object { if ($_ -match '^\s*SESSION_SECRET\s*=') { "SESSION_SECRET=`"$PublishedExample`" # should be random string for production" } else { $_ } }) + @('SMTP_HOST="mail.example.org"', '# operator note')
$r = Invoke-EnvCase -Name 'published-example' -Existing $old
Assert-Equal -Name 'C3 published example: Replaced' -Expected 'Replaced' -Actual $r.Action
Assert-True -Name 'C3 published example: new 64-character value, not the published one' -Condition ($r.Value -match '^[A-Za-z0-9_-]{64}$' -and $r.Value -ne $PublishedExample)
Assert-True -Name 'C3 published example: the operator lines and comments are unchanged' -Condition ((@($r.Lines | Where-Object { $_ -notmatch '^\s*(SESSION_SECRET|DATABASE_URL)\s*=' }) -join "`n") -ceq (@($old | Where-Object { $_ -notmatch '^\s*(SESSION_SECRET|DATABASE_URL)\s*=' }) -join "`n"))
Assert-True -Name 'C3 published example: the line keeps its trailing comment' -Condition ($r.SecretLines[0].EndsWith('# should be random string for production'))
Assert-Equal -Name 'C3 published example: one .env backup taken before the write' -Expected 1 -Actual $r.Backups.Count
Assert-True -Name 'C3 published example: the backup holds the previous line exactly' -Condition (@(Get-Content -LiteralPath $r.Backups[0]) -contains "SESSION_SECRET=`"$PublishedExample`" # should be random string for production")
Assert-True -Name 'C3 published example: the user is told everyone must sign in again' -Condition ($r.Output -match 'must sign in again')
Assert-True -Name 'C3 published example: neither the old nor the new value is printed' -Condition (-not $r.Output.Contains($r.Value) -and -not $r.Output.Contains($PublishedExample))

# C4 update with DELTA's development default
$r = Invoke-EnvCase -Name 'dev-default' -Existing @("DATABASE_URL=`"$dbUrl`"", "SESSION_SECRET=$DevDefault", 'PORT=3000')
Assert-True -Name 'C4 development default: Replaced with a generated value' -Condition ($r.Action -eq 'Replaced' -and $r.Value -match '^[A-Za-z0-9_-]{64}$')
Assert-True -Name 'C4 development default: value not printed' -Condition (-not $r.Output.Contains($r.Value) -and -not $r.Output.Contains($DevDefault))

# C5 update with the line missing / empty
$r = Invoke-EnvCase -Name 'missing' -Existing @("DATABASE_URL=`"$dbUrl`"", 'PORT=3000')
Assert-True -Name 'C5 missing line: Replaced, appended once' -Condition ($r.Action -eq 'Replaced' -and $r.SecretLines.Count -eq 1 -and $r.Value -match '^[A-Za-z0-9_-]{64}$')
$r = Invoke-EnvCase -Name 'empty' -Existing @("DATABASE_URL=`"$dbUrl`"", 'SESSION_SECRET=', 'PORT=3000')
Assert-True -Name 'C5 empty value: Replaced in place' -Condition ($r.Action -eq 'Replaced' -and $r.SecretLines.Count -eq 1 -and $r.Value -match '^[A-Za-z0-9_-]{64}$')

# C6 operator value: kept exactly, line and file content unchanged
$custom = @("DATABASE_URL=`"$dbUrl`"", 'SESSION_SECRET="operator-chosen-secret-operator-chosen" # mine', 'PORT=3000')
$r = Invoke-EnvCase -Name 'custom' -Existing $custom
Assert-Equal -Name 'C6 operator value: Kept' -Expected 'Kept' -Actual $r.Action
Assert-Equal -Name 'C6 operator value: the line is byte-identical' -Expected $custom[1] -Actual $r.SecretLines[0]
Assert-True -Name 'C6 operator value: every line unchanged' -Condition (($r.Lines -join "`n") -ceq ($custom -join "`n"))
Assert-True -Name 'C6 operator value: not printed' -Condition (-not $r.Output.Contains('operator-chosen-secret-operator-chosen'))

# C7 weak operator value: kept with a warning
$r = Invoke-EnvCase -Name 'weak' -Existing @("DATABASE_URL=`"$dbUrl`"", 'SESSION_SECRET="short-but-mine"')
Assert-True -Name 'C7 weak operator value: kept exactly, warning shown, value not printed' -Condition ($r.Action -eq 'Kept' -and $r.Value -eq 'short-but-mine' -and $r.Output -match 'shorter than 32' -and -not $r.Output.Contains('short-but-mine'))

# C8 Recreate regenerates from the template: a new secret, the old .env backed up
$r = Invoke-EnvCase -Name 'recreate' -Existing $custom -Recreate
Assert-True -Name 'C8 Recreate: the template placeholder is replaced by a generated secret (Replaced, sign-in notice)' -Condition ($r.Action -eq 'Replaced' -and $r.Value -match '^[A-Za-z0-9_-]{64}$' -and $r.Output -match 'must sign in again')
Assert-Equal -Name 'C8 Recreate: the previous .env is backed up' -Expected 1 -Actual $r.Backups.Count

# C9 the .env and its backup are restricted (Protect-DeltaSecretFile)
$c3Dir = Join-Path $Script:TempRoot 'published-example'
$hasUsers = { param($p) [bool]((Get-Acl -LiteralPath $p).Access | Where-Object { "$($_.IdentityReference)" -in @('BUILTIN\Users', 'Everyone', 'NT AUTHORITY\Authenticated Users') }) }
Assert-True -Name 'C9 the written .env grants no broad principal' -Condition (-not (& $hasUsers (Join-Path $c3Dir '.env')))
Assert-True -Name 'C9 its .env.bak-* grants no broad principal' -Condition (-not (& $hasUsers @(Get-ChildItem -LiteralPath $c3Dir -Filter '.env.bak-*' -Force)[0].FullName))

# ---------------------------------------------------------------------------
# D. Protect-DeltaEnvironmentFiles (runtime-backup copies, restored .env)
# ---------------------------------------------------------------------------
$d = Join-Path $Script:TempRoot 'protect'
New-Item -ItemType Directory -Path $d -Force | Out-Null
foreach ($n in '.env', '.env.bak-20260101-000000', 'package.json') { Set-Content -LiteralPath (Join-Path $d $n) -Value 'x' }
& icacls.exe (Join-Path $d 'package.json') /grant 'BUILTIN\Users:(R)' | Out-Null
Protect-DeltaEnvironmentFiles -Directory $d -ReadAccounts @('NT AUTHORITY\LOCAL SERVICE')
$readers = { param($p) @((Get-Acl -LiteralPath $p).Access | ForEach-Object { "$($_.IdentityReference)" }) }
Assert-True -Name 'D. .env restricted' -Condition (-not (& $hasUsers (Join-Path $d '.env')))
Assert-True -Name 'D. .env.bak-* restricted' -Condition (-not (& $hasUsers (Join-Path $d '.env.bak-20260101-000000')))
Assert-True -Name 'D. other files untouched' -Condition (& $hasUsers (Join-Path $d 'package.json'))
Assert-True -Name 'D. the read account is granted on .env only' -Condition ((& $readers (Join-Path $d '.env')) -contains 'NT AUTHORITY\LOCAL SERVICE' -and -not ((& $readers (Join-Path $d '.env.bak-20260101-000000')) -contains 'NT AUTHORITY\LOCAL SERVICE'))

# ---------------------------------------------------------------------------
# E. setup.ps1 wiring
# ---------------------------------------------------------------------------
$setupText = [IO.File]::ReadAllText($setupPath)
$backupFn = Get-FunctionDefinitionText -Path $setupPath -FunctionName 'New-DeltaDeploymentBackup'
Assert-True -Name 'E. the runtime-backup copies of .env are restricted after the verified backup' -Condition ($backupFn -match "Runtime backup verified\.'\s*(#[^\n]*\n\s*)*Protect-DeltaEnvironmentFiles -Directory \`$runtimeBackup")
Assert-True -Name 'E. a .env put back by the automatic restore is restricted again, with the service account' -Condition ($setupText -match 'Restore-DeltaRuntimeFiles -BackupPath \$state\.RuntimeBackup -AppRoot \$Script:DeltaRuntimeRoot\s*(#[^\n]*\n\s*)*Protect-DeltaEnvironmentFiles -Directory \$Script:DeltaRuntimeRoot -ReadAccounts')
Assert-True -Name 'E. the completion screen tells everyone to sign in again after a replacement' -Condition ((Get-FunctionDefinitionText -Path $setupPath -FunctionName 'Show-InstallationSummary') -match "DeltaSessionSecretAction.*-eq 'Replaced'")

Remove-Item -LiteralPath $Script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
Microsoft.PowerShell.Utility\Write-Host ''
if ($Script:Failures -eq 0) { Microsoft.PowerShell.Utility\Write-Host "All $($Script:Total) test case(s) passed." -ForegroundColor Green; exit 0 }
else { Microsoft.PowerShell.Utility\Write-Host "$($Script:Failures) of $($Script:Total) test case(s) FAILED." -ForegroundColor Red; exit 1 }
