# Parser/planning tests only: no IIS, PHP execution, database connection, or archive writes.
$ErrorActionPreference = 'Stop'
$parseErrors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'BackupWebsite.ps1'),[ref]$null,[ref]$parseErrors)
if ($parseErrors.Count) { throw 'BackupWebsite.ps1 has PowerShell parse errors.' }
# Import only the top-level functions, not the IIS/backup entry point.
$functions=@($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })
. ([scriptblock]::Create(($functions.Extent.Text -join "`n")))
function Write-Fixture($Root,[string]$Path,[string]$Contents='fixture') {
    $file=Join-Path $Root $Path
    $null=New-Item -ItemType Directory -Path (Split-Path $file -Parent) -Force
    [IO.File]::WriteAllText($file,$Contents)
}
function New-Fixture([string]$Name) {
    $path=Join-Path $Base $Name
    $null=New-Item -ItemType Directory -Path $path
    return $path
}
function Test-Plan($Root,[string]$Platform,[string[]]$Names,[int]$Port=3306) {
    $plan=Get-ApplicationPlan ([pscustomobject]@{Physical=$Root;Pool='fixture'}) @{ApplicationPools=@{}}
    if ($plan.Platform -ne $Platform -or (@($plan.Databases | ForEach-Object {$_.Name} | Sort-Object) -join ',') -cne (($Names | Sort-Object) -join ',')) {
        throw "Unexpected platform/database plan for $Platform."
    }
    if ($Port -and $plan.Databases[0].Port -ne $Port) {throw "Unexpected port for $Platform."}
    return $plan
}
function Assert-Unresolved($Root,[string]$Expected) {
    $message=''
    try { $null=Get-ApplicationPlan ([pscustomobject]@{Physical=$Root;Pool='fixture'}) @{ApplicationPools=@{}} }
    catch { $message=$_.Exception.Message }
    if ($message -notmatch $Expected -or $message.Contains('synthetic-secret')) { throw 'Expected a redacted unresolved result.' }
}
$Base=Join-Path ([IO.Path]::GetTempPath()) ('pd-cms-fixtures-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $Base
try {
    $r=New-Fixture 'drupal-modern'
    Write-Fixture $r 'core/lib/Drupal.php'
    $drupal=@'
<?php
$databases = [];
// $databases['default']['default'] = 'ignored';
$settings['hash_salt'] = 'synthetic';
$databases['default']['default'] = [
  'driver' => 'mysql', 'database' => 'drupal_new', 'username' => 'fixture',
  'password' => 'synthetic-secret', 'host' => 'localhost', 'port' => 3307,
  'prefix' => '', 'autoload' => 'core/modules/mysql/src/Driver/Database/mysql',
];
'@
    Write-Fixture $r 'sites/default/settings.php' $drupal
    $p=Test-Plan $r 'Drupal' 'drupal_new' 3307
    if ($p.Databases[0].Host -ne '127.0.0.1') {throw 'Drupal host was not normalized.'}
    Write-Fixture $r 'sites/default/settings.php' ($drupal + "`n" + @'
$databases['default']['replica'][] = ['database' => 'replica_not_a_backup_target'];
'@)
    $null=Test-Plan $r 'Drupal' 'drupal_new' 3307
    Write-Fixture $r 'sites/default/settings.php' ($drupal.Replace("'synthetic-secret'","getenv('SYNTHETIC_SECRET')"))
    Assert-Unresolved $r 'literal'
    Write-Fixture $r 'sites/default/settings.php' ($drupal + "`n" + 'include "settings.local.php";')
    Assert-Unresolved $r 'external or executable'
    Write-Fixture $r 'sites/default/settings.php' ($drupal.Replace("'mysql'","'pgsql'"))
    Assert-Unresolved $r 'PostgreSQL detected'
    Write-Fixture $r 'sites/default/settings.php' $drupal
    Write-Fixture $r 'sites/example.test/settings.php' ($drupal.Replace("'drupal_new'","'aliased_database'"))
    Write-Fixture $r 'sites/sites.php' @'
<?php
$sites['8080.example.test.subsite'] = 'example.test';
'@
    Assert-Unresolved $r 'multisite alias'
    Remove-Item -LiteralPath (Join-Path $r 'sites/sites.php')
    Assert-Unresolved $r 'multisite'
    if ((Get-CmsFileCoverageNote 'Drupal') -notmatch 'private uploads') {throw 'Drupal file coverage note missing.'}
    $r=New-Fixture 'drupal-7'
    Write-Fixture $r 'includes/bootstrap.inc'
    Write-Fixture $r 'modules/system/system.module'
    Write-Fixture $r 'sites/default/settings.php' @'
<?php
$databases = array(
  'default' => array('default' => array('database' => 'drupal_old', 'driver' => 'mysql',
    'username' => 'fixture', 'password' => 'synthetic-secret', 'host' => 'localhost', 'port' => '',),),
);
'@
    $null=Test-Plan $r 'Drupal' 'drupal_old'
    $r=New-Fixture 'opencart'
    Write-Fixture $r 'system/startup.php'
    Write-Fixture $r 'catalog/controller/common/home.php'
    $oc=@'
<?php
define('DB_DRIVER','mysqli');
define('DB_DATABASE','shop');
define('DB_USERNAME','fixture');
define('DB_PASSWORD','synthetic-secret');
define('DB_HOSTNAME','db.example.test');
define('DB_PORT','3308');
define('DB_SSL_CA','');
'@
    Write-Fixture $r 'config.php' $oc
    Write-Fixture $r 'admin/config.php' $oc
    $null=Test-Plan $r 'OpenCart' 'shop' 3308
    Write-Fixture $r 'admin/config.php' ($oc.Replace("'shop'","'shop_admin'"))
    $null=Test-Plan $r 'OpenCart' @('shop','shop_admin') 3308
    Write-Fixture $r 'admin/config.php' ($oc.Replace("'DB_SSL_CA',''","'DB_SSL_CA','private-ca.pem'"))
    Assert-Unresolved $r 'transport'
    $r=New-Fixture 'magento'
    Write-Fixture $r 'bin/magento'
    $magento=@'
<?php
return [
  'db' => ['connection' => [
    'default' => ['host' => 'db.example.test:3309', 'dbname' => 'magento', 'username' => 'fixture', 'password' => 'synthetic-secret', 'model' => 'mysql4','active' => '1'],
    'sales' => ['host' => 'db.example.test:3309', 'dbname' => 'sales', 'username' => 'fixture', 'password' => 'synthetic-secret', 'active' => 1]
  ]]
];
'@
    Write-Fixture $r 'app/etc/env.php' $magento
    $null=Test-Plan $r 'Magento 2' @('magento','sales') 3309
    Write-Fixture $r 'pub/index.php'
    Assert-Unresolved (Join-Path $r 'pub') 'outside it'
    Write-Fixture $r 'app/etc/env.php' ($magento.Replace("'synthetic-secret'","getenv('SYNTHETIC_SECRET')"))
    Assert-Unresolved $r 'literal'
    $r=New-Fixture 'wordpress'
    Write-Fixture $r 'wp-includes/version.php'
    Write-Fixture $r 'wp-config.php' @'
<?php
define('DB_NAME','wordpress'); define('DB_USER','fixture');
define('DB_PASSWORD','synthetic-secret'); define('DB_HOST','localhost');
require_once ABSPATH . 'wp-settings.php';
'@
    $null=Test-Plan $r 'WordPress' 'wordpress'
    $r=New-Fixture 'joomla'
    Write-Fixture $r 'administrator/index.php'
    Write-Fixture $r 'configuration.php' @'
<?php
class JConfig {
  public $dbtype='mysqli';
  public $db='joomla';
  public $user='fixture';
  public $password='synthetic-secret';
  public $host='localhost';
}
'@
    $null=Test-Plan $r 'Joomla' 'joomla'
    $r=New-Fixture 'dotnet-framework'
    Write-Fixture $r 'web.config' '<configuration><system.web/><connectionStrings><add name="Fixture" providerName="System.Data.SqlClient" connectionString="Server=localhost;Initial Catalog=framework_fixture;Integrated Security=true"/></connectionStrings></configuration>'
    $null=Test-Plan $r 'ASP.NET Framework' 'framework_fixture' 0
    $r=New-Fixture 'dotnet-core'
    Write-Fixture $r 'appsettings.json' '{"ConnectionStrings":{"Fixture":"Server=localhost;Initial Catalog=core_fixture;Integrated Security=true"}}'
    $null=Test-Plan $r 'ASP.NET Core' 'core_fixture' 0
    Write-Host 'PASS: Drupal 7 and modern, OpenCart, Magento 2, negative cases, WordPress, Joomla, and .NET.'
} finally {
    Remove-Item -LiteralPath $Base -Recurse -Force
}
