$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Data
$parseErrors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'BackupWebsite.ps1'),[ref]$null,[ref]$parseErrors)
if ($parseErrors.Count) { throw ('PowerShell parse errors: ' + ($parseErrors.Message -join '; ')) }
$functions=@($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })
. ([scriptblock]::Create(($functions.Extent.Text -join [Environment]::NewLine)))

$secret='fixture-secret-do-not-print'
$cases=@(
    @{Code=-2146893019;Expected='TLS certificate validation failed'}
    @{Code=-2146893022;Expected='TLS certificate validation failed'}
    @{Code=18456;Expected='Login rejected'}
    @{Code=4060;Expected='Database unavailable or inaccessible'}
    @{Code=10061;Expected='SQL instance could not be reached'}
    @{Code=-2;Expected='Connection timed out'}
    @{Code=123456;Expected='Check the SQL Server error log'}
)
foreach ($case in $cases) {
    $inner=[ComponentModel.Win32Exception]::new($case.Code,"Password=$secret")
    $wrapped=[Exception]::new("Login and connection details: $secret",$inner)
    $diagnostic=Get-SqlConnectionFailure $wrapped
    if ($diagnostic -notlike "*$($case.Expected)*" -or $diagnostic -notlike "*$($case.Code)*" -or $diagnostic.Contains($secret)) {
        throw 'Incorrect or unsafe SQL connection diagnostic.'
    }
}
if ((Get-SqlConnectionFailure ([Exception]::new("Password=$secret"))).Contains($secret)) { throw 'Unexpected provider message leak.' }

# The probe should continue after a failed database and dispose successful connections.
$script:Disposed=0
function Open-SqlBackupConnection($Db) {
    if ($Db.Name -eq 'bad') { throw 'Fixture connection error' }
    $fake=[pscustomobject]@{}
    $fake | Add-Member ScriptMethod Dispose { $script:Disposed++ }
    return $fake
}
function Get-SqlBackupConnectionIdentity($Connection,$Db) {
    if ($Db.Name -eq 'wrong-server') { throw 'Fixture server mismatch' }
}
$plan=[pscustomobject]@{Databases=@(
    [pscustomobject]@{Engine='SQLServer';Name='bad'}
    [pscustomobject]@{Engine='MySQL';Name='skip'}
    [pscustomobject]@{Engine='SQLServer';Name='ok'}
    [pscustomobject]@{Engine='SQLServer';Name='wrong-server'}
)}
$results=@(Test-SiteSqlConnections $plan)
if (($results.Database -join ',') -ne 'bad,ok,wrong-server' -or
    ($results.Status -join ',') -ne 'FAILED,CONNECTED,FAILED' -or
    $results[0].Reason -ne 'Fixture connection error' -or
    $results[2].Reason -ne 'Fixture server mismatch' -or $script:Disposed -ne 2) {
    throw 'SQL probe did not isolate failures or dispose all opened connections.'
}

function New-LocalSqlFixture([string]$Server,[string]$Extra='') {
    [pscustomobject]@{Engine='SQLServer';Name='fixture';Server=$Server;IntegratedSecurity=$false;RequiresLocalSharedMemory=$false;Key='original';
        Connection="Server=$Server;Database=fixture;User ID=fixture-user;Password=fixture-secret;Encrypt=True;$Extra"}
}

$original=New-LocalSqlFixture '.'
$sourceConnection=$original.Connection
$plan=[pscustomobject]@{Databases=@($original)}
Set-LocalSqlWindowsAuth $plan 'WEBHOST'
$b=New-Object System.Data.SqlClient.SqlConnectionStringBuilder
[System.Data.SqlClient.SqlConnectionStringBuilder].GetProperty('ConnectionString').SetValue($b,$original.Connection,$null)
if ($b.psbase.DataSource -ne 'lpc:WEBHOST' -or $b.psbase.InitialCatalog -ne 'fixture' -or
    -not $b.psbase.IntegratedSecurity -or $b.psbase.TrustServerCertificate -or $b.psbase.Encrypt -or
    $b.psbase.UserID -or $b.psbase.Password -or -not $original.RequiresLocalSharedMemory -or
    -not $original.IntegratedSecurity -or $original.Key -eq 'original') {
    throw 'Unsafe or incorrect local Windows-authentication connection.'
}

foreach ($unsupported in @('remote.example','tcp:localhost','.\SQLEXPRESS','localhost,1433')) {
    $good=New-LocalSqlFixture '.'
    $bad=New-LocalSqlFixture $unsupported
    $rejected=$false
    try { Set-LocalSqlWindowsAuth ([pscustomobject]@{Databases=@($good,$bad)}) 'WEBHOST' } catch {
        if ($_.Exception.Message -notlike '*local default-instance aliases*') { throw }
        $rejected=$true
    }
    if (-not $rejected -or $good.Connection -ne $sourceConnection) { throw 'A remote or named target was not rejected atomically.' }
}
$failover=New-LocalSqlFixture '.' 'Failover Partner=other;'
try {
    Set-LocalSqlWindowsAuth ([pscustomobject]@{Databases=@($failover)}) 'WEBHOST'
    throw 'Expected failover configuration rejection.'
} catch { if ($_.Exception.Message -notlike '*does not support a configured SQL failover partner*') { throw } }

Write-Host 'SQL connection and local Windows authentication fixtures passed.'
