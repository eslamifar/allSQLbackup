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
# Exercise the actual native wrapper on Windows PowerShell 5.1, rather than a mock of its returned rows.
if ($PSVersionTable.PSVersion.Major -eq 5 -and $env:OS -eq 'Windows_NT') {
    $nativeDir=Join-Path $env:TEMP ('pd-mysql-native-test-'+[guid]::NewGuid().ToString('N'))
    $oldCase=$env:PD_MYSQL_NATIVE_FIXTURE_CASE
    $oldSeries=$env:PD_MYSQL_NATIVE_SERVER_SERIES
    try {
        $null=New-Item -ItemType Directory -Path $nativeDir
        $native=Join-Path $nativeDir 'mysql-fixture.exe'
        $source=@'
using System;
using System.IO;
class NativeFixture {
    public static int Main(string[] args) {
        string mode = Environment.GetEnvironmentVariable("PD_MYSQL_NATIVE_FIXTURE_CASE") ?? "clean";
        string series = Environment.GetEnvironmentVariable("PD_MYSQL_NATIVE_SERVER_SERIES") ?? "8.0";
        if (Array.IndexOf(args, "--version") >= 0) {
            string path = Environment.GetCommandLineArgs()[0];
            Console.WriteLine("mysqldump Ver " + (path.Contains("5.7") ? "5.7.44" : "8.0.41"));
            return 0;
        }
        if (Array.IndexOf(args, "--default-character-set=utf8mb4") < 0) {
            Console.Error.WriteLine("ERROR 1064 fixture expected explicit utf8mb4");
            return 2;
        }
        if (mode == "auth") {
            Console.Error.WriteLine("ERROR 1045 (28000): Access denied; FAKE_SECRET");
            return 1;
        }
        string unknown = "mysql: Unknown OS character set 'cp720'.";
        string fallback = "mysql: Switching to the default character set 'utf8mb4'.";
        if (mode == "locale" || mode == "extraError") {
            Console.Error.WriteLine(unknown);
            Console.Error.WriteLine(fallback);
        }
        if (mode == "extraError") Console.Error.WriteLine("unexpected fixture diagnostics");
        if (mode == "stdoutLocale") {
            Console.WriteLine(unknown);
            Console.WriteLine(fallback);
        }
        if (Array.IndexOf(args, "--execute=SELECT VERSION()") >= 0) {
            Console.WriteLine(series == "5.7" ? "5.7.44" : "8.0.41");
        } else if (Array.IndexOf(args, "--execute=SHOW GRANTS FOR CURRENT_USER") >= 0) {
            if (mode == "missing") Console.WriteLine("GRANT SELECT ON *.* TO root");
            else Console.WriteLine("GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES ON *.* TO root");
            if (mode == "revoke") Console.WriteLine("REVOKE SELECT ON fixture.* FROM root");
        } else if (Array.IndexOf(args, "--execute=SELECT CURRENT_USER()") >= 0) {
            if (mode == "extraStdout") Console.WriteLine("unexpected fixture row");
            Console.WriteLine(mode == "account" ? "other@localhost" : "root@localhost");
        } else {
            Console.WriteLine("1\t1\t1\t1");
        }
        return 0;
    }
}
'@
        Add-Type -TypeDefinition $source -Language CSharp -OutputAssembly $native -OutputType ConsoleApplication
        $fixtureClient=[pscustomobject]@{Mysql=$native}
        $argsBase=@(Get-MySqlProbeArguments 'fixture.cnf' 'pd_fixture' '127.0.0.1' 3307)
        if ($argsBase[0] -ne '--defaults-file=fixture.cnf' -or '--default-character-set=utf8mb4' -notin $argsBase) {throw 'Probe options were not pinned.'}
        foreach ($case in @('clean','locale')) {
            $env:PD_MYSQL_NATIVE_FIXTURE_CASE=$case
            $counts=Get-PrivilegedMySqlBackupBaseline $fixtureClient $argsBase
            if ($counts.Count -ne 4 -or $counts.Routines -ne 1) {throw 'Valid native rows were rejected.'}
        }
        foreach ($entry in @(
            @{Case='extraError';Expected='unexpected native diagnostics'},
            @{Case='stdoutLocale';Expected='unrestricted MySQL metadata visibility'},
            @{Case='extraStdout';Expected='unrestricted MySQL metadata visibility'},
            @{Case='account';Expected='unrestricted MySQL metadata visibility'},
            @{Case='missing';Expected='unrestricted MySQL metadata visibility'},
            @{Case='revoke';Expected='unrestricted MySQL metadata visibility'},
            @{Case='auth';Expected='1045'})) {
            $env:PD_MYSQL_NATIVE_FIXTURE_CASE=$entry.Case
            Assert-Rejected {Get-PrivilegedMySqlBackupBaseline $fixtureClient $argsBase} $entry.Expected
        }
        $env:PD_MYSQL_NATIVE_FIXTURE_CASE='locale'
        Assert-Rejected {Invoke-MySqlNative $native $argsBase 'dump'} 'dump failed'
        # Discovery must send the charset option and still choose the matching dump binary.
        $ProgramFolders=@($nativeDir)
        foreach ($series in @('5.7','8.0')) {
            $bin=Join-Path $nativeDir ("MySQL\MySQL Server $series\bin")
            $null=New-Item -ItemType Directory -Path $bin -Force
            Copy-Item -LiteralPath $native -Destination (Join-Path $bin 'mysql.exe')
            Copy-Item -LiteralPath $native -Destination (Join-Path $bin 'mysqldump.exe')
        }
        $env:PD_MYSQL_NATIVE_FIXTURE_CASE='clean'
        foreach ($series in @('5.7','8.0')) {
            $env:PD_MYSQL_NATIVE_SERVER_SERIES=$series
            $matched=Find-MySqlClient 'fixture.cnf' 'pd_fixture' '127.0.0.1' 3307
            if ($matched.Series -ne $series -or $matched.Dump -notlike "*MySQL Server $series\*") {throw 'Discovery selected the wrong client pair.'}
        }
        $env:PD_MYSQL_NATIVE_FIXTURE_CASE='auth'
        Assert-Rejected {Find-MySqlClient 'fixture.cnf' 'pd_fixture' '127.0.0.1' 3307} '1045'
        Write-Host 'PASS: Windows native charset warnings, exact stdout, authentication and matching 5.7/8.0 client fixtures.'
    } finally {
        $env:PD_MYSQL_NATIVE_FIXTURE_CASE=$oldCase
        $env:PD_MYSQL_NATIVE_SERVER_SERIES=$oldSeries
        if (Test-Path -LiteralPath $nativeDir) {Remove-Item -LiteralPath $nativeDir -Recurse -Force}
    }
}
# The final negative native case intentionally returns nonzero; assertions already passed.
if (-not $Integration) {$global:LASTEXITCODE=0;return}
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
