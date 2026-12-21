param([switch]$Integration)
$ErrorActionPreference='Stop'
$parseErrors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'BackupWebsite.ps1'),[ref]$null,[ref]$parseErrors)
if ($parseErrors.Count) {throw 'BackupWebsite.ps1 has PowerShell parse errors.'}
$functions=@($ast.EndBlock.Statements | Where-Object {$_ -is [System.Management.Automation.Language.FunctionDefinitionAst]})
. ([scriptblock]::Create(($functions.Extent.Text -join "`n")))
function Assert-Rejected([scriptblock]$Operation,[string]$Expected) {
    $message=''
    try {$null=& $Operation} catch {$message=$_.Exception.Message}
    if ($message -match 'FAKE_SECRET') {throw 'Diagnostic contained the synthetic secret.'}
    if ($message -notmatch $Expected) {
        # The integration environment uses only fixed, disposable data and credentials.
        $safe=if ($message -match '^(MySQL|Supply|No verified)' -and $message -notmatch 'fixture_(admin|app|backup)_only') {$message} elseif ($message) {'[unexpected diagnostic withheld]'} else {'[operation unexpectedly succeeded]'}
        throw "Expected diagnostic category $Expected; got $safe"
    }
}
foreach ($series in @('5.7','8.0','MariaDB')) {
    $flags=@(Get-MySqlDumpArguments 'option file.cnf' $series 'pd_fixture' 'dump file.sql')
    foreach ($required in @('--lock-tables','--routines','--events','--triggers','--databases','--result-file=dump file.sql')) {
        if ($required -notin $flags) {throw 'Required dump option missing.'}
    }
    if ($flags[0] -ne '--defaults-file=option file.cnf' -or ($flags -contains '--force') -or ($flags -contains '--single-transaction') -or ($flags -contains '--skip-lock-tables')) {throw 'Unsafe dump profile.'}
    if (($flags -contains '--set-gtid-purged=OFF') -ne ($series -ne 'MariaDB') -or
        ($flags -contains '--no-tablespaces') -ne ($series -ne 'MariaDB') -or
        ($flags -contains '--column-statistics=0') -ne ($series -eq '8.0')) {throw 'Dialect mismatch.'}
}
Assert-Rejected { Get-MySqlDumpArguments 'a' 'unknown' 'b' 'c' } 'No verified'
foreach ($case in @(
    @{Raw="mysqldump: Got error: 1142: LOCK TABLES command denied; FAKE_SECRET";Expected='LOCK TABLES'},
    @{Raw='mysqldump: insufficient privileges to SHOW CREATE PROCEDURE; FAKE_SECRET';Expected='Routine definitions'},
    @{Raw='mysqldump: unknown option FAKE_SECRET';Expected='supported options'},
    @{Raw='unclassified configuration password=FAKE_SECRET';Expected='Native output suppressed'})) {
    $msg=Get-MySqlNativeFailure @($case.Raw) 2 dump
    if ($msg -notmatch $case.Expected -or $msg -match 'FAKE_SECRET') {throw 'Native diagnostics not redacted.'}
}
$expected=@{Views=1;Triggers=1;Routines=1;Events=1}
$secure=ConvertTo-SecureString 'FAKE_SECRET' -AsPlainText -Force
$plan=[pscustomobject]@{Databases=@([pscustomobject]@{Engine='MySQL';Name='pd_fixture';User='app';Password='fixture-only';Host='127.0.0.1';Port=3306})}
Assert-Rejected { Set-MySqlBackupIdentity $plan ([pscredential]::new('root',$secure)) $expected $false } 'distinct non-root'
Assert-Rejected { Set-MySqlBackupIdentity $plan ([pscredential]::new('app',$secure)) $expected $false } 'distinct non-root'
Assert-Rejected { Set-MySqlBackupIdentity $plan ([pscredential]::new('pd_backup',$secure)) @{Views=1} $false } 'DBA-verified'
$c=[pscredential]::new('pd_backup',$secure)
Set-MySqlBackupIdentity $plan $c $expected $false
if ($plan.Databases[0].User -ne 'pd_backup' -or $plan.Databases[0].Name -ne 'pd_fixture') {throw 'Backup identity assignment changed the target.'}
Write-Host 'PASS: MySQL option profiles, omission guards, and safe diagnostics.'
if (-not $Integration) {return}
if (-not $env:PD_MYSQL_FIXTURE_DIR -or -not $env:PD_MYSQL_FIXTURE_MYSQL -or -not $env:PD_MYSQL_FIXTURE_DUMP) {
    throw 'Run this integration test through Test-MySqlBackupLab.sh.'
}
function Assert-FreeBytes($Path,$Minimum) {}
function Find-MySqlClient($OptionFile,$Database,$HostName,$Port) {
    [pscustomobject]@{Family='MySQL';Series='8.0';Version='8.0.41';Mysql=$env:PD_MYSQL_FIXTURE_MYSQL;Dump=$env:PD_MYSQL_FIXTURE_DUMP}
}
$Utf8=New-Object System.Text.UTF8Encoding($false)
$MinFreeSpaceGB=0
$dir=$env:PD_MYSQL_FIXTURE_DIR
$db=$plan.Databases[0]
$expected.Routines=2
$db.User='pd_app';$db.Password='fixture_app_only'
Assert-Rejected { New-MySqlDump $db $dir (Join-Path $dir 'must-not-write.sql') } 'non-InnoDB'
$db.BackupWritersQuiesced=$true
Assert-Rejected { New-MySqlDump $db $dir (Join-Path $dir 'must-not-write.sql') } 'count differs'
if (Test-Path -LiteralPath (Join-Path $dir 'must-not-write.sql')) {throw 'Rejected preflight created a dump.'}

# Confirm that the old native option profile fails when the app identity lacks LOCK TABLES.
$db.BackupExpectedObjects=$null
Assert-Rejected {New-MySqlDump $db $dir (Join-Path $dir 'restricted.sql')} 'LOCK TABLES'
$db.User='pd_no_body';$db.Password='fixture_no_body_only'
Assert-Rejected {New-MySqlDump $db $dir (Join-Path $dir 'no-body.partial.sql')} 'Routine definitions'
$db.BackupExpectedObjects=$expected
Assert-Rejected {New-MySqlDump $db $dir (Join-Path $dir 'must-not-write.sql')} 'Routines count differs'
if (Test-Path -LiteralPath (Join-Path $dir 'must-not-write.sql')) {throw 'Routine gate published a dump.'}
$db.User='pd_backup';$db.Password='fixture_backup_only'
$db.BackupExpectedObjects=$expected
$env:MYSQL_PWD='fixture-environment-only'
$env:MYSQL_TEST_LOGIN_FILE='fixture-login-path'
$dump=Join-Path $dir 'verified.sql'
$result=New-MySqlDump $db $dir $dump
if ($result.Engine -ne 'MySQL' -or -not (Test-Path -LiteralPath $dump)) {throw 'No complete fixture dump.'}
if ($env:MYSQL_PWD -ne 'fixture-environment-only' -or $env:MYSQL_TEST_LOGIN_FILE -ne 'fixture-login-path') {throw 'Ambient option settings were not restored.'}
if (@(Get-ChildItem -LiteralPath $dir -Filter '*.cnf').Count) {throw 'Temporary option file remained.'}
Write-Host 'PASS: restricted account fails safely; dedicated identity completed the mixed-engine dump.'

# Repeat using the explicitly privileged path, deriving metadata from the disposable server.
$db.User='pd_no_body';$db.Password='fixture_no_body_only';$db.BackupExpectedObjects=$null
$db | Add-Member NoteProperty ExplicitPrivilegedBackup $true -Force
$privilegedDump=Join-Path $dir 'verified-privileged.sql'
Assert-Rejected {New-MySqlDump $db $dir $privilegedDump} 'unrestricted MySQL metadata visibility'
if (Test-Path -LiteralPath $privilegedDump) {throw 'Restricted credential produced a privileged dump.'}
$db.User='root';$db.Password='fixture_admin_only'
$result=New-MySqlDump $db $dir $privilegedDump
if ($result.Engine -ne 'MySQL' -or -not (Test-Path -LiteralPath $privilegedDump)) {throw 'No complete privileged fixture dump.'}
if (@(Get-ChildItem -LiteralPath $dir -Filter '*.cnf').Count) {throw 'Temporary privileged option file remained.'}
