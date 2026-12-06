# Exercise the real planner and backup orchestration with sandboxed fixture outputs.
$ErrorActionPreference='Stop'
$parseErrors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'BackupWebsite.ps1'),[ref]$null,[ref]$parseErrors)
if ($parseErrors.Count) { throw 'BackupWebsite.ps1 has PowerShell parse errors.' }
$functions=@($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })
. ([scriptblock]::Create(($functions.Extent.Text -join "`n")))
# Replace only privileged/native operations. The manifest, file moves and hash sidecars are real.
function Initialize-PrivateDirectory($Path) { $null=New-Item -ItemType Directory -Path $Path -Force }
function Assert-FreeBytes($Path,$Minimum) {}
function Assert-ProtectedDirectory($Path) {}
function New-Rar($Archive,$Source,$Mask,[switch]$Recurse) {
    if ($script:FailArchive) {throw 'fixture archive failure'}
    [IO.File]::WriteAllText($Archive,'synthetic archive')
}
function Test-WebsiteArchive($Archive,$Resolved,$Plan,$Stage) {}
function Export-IISMetadata($Resolved,$Stage) {
    $metadata=Join-Path $Stage 'iis-fixture'
    $null=New-Item -ItemType Directory -Path $metadata
    return $metadata
}
function Invoke-Retention($Dest,$Mode) { $script:RetentionCalls++ }
function New-MySqlDump($Db,$Stage,$File) { throw 'fixture DB dump failure' }
function Assert-Rejected([scriptblock]$Operation,[string]$Expected) {
    $message=''
    try { $null=& $Operation } catch { $message=$_.Exception.Message }
    if ($message -notmatch $Expected) { throw "Expected a rejection matching: $Expected" }
}
$root=Join-Path ([IO.Path]::GetTempPath()) ('pd-full-test-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $root
$oldProgramData=$env:ProgramData
try {
    $script:Utf8=New-Object System.Text.UTF8Encoding($false)
    $script:BackupMode='Full'
    $script:BackupBase=$root
    $script:MinFreeSpaceGB=0
    $script:RecoveryPercent=3
    $script:DatabaseCache=@{}
    $script:RetentionCalls=0
    $site=Join-Path $root 'site'
    $null=New-Item -ItemType Directory -Path $site
    [IO.File]::WriteAllText((Join-Path $site 'index.php'),'<?php echo "fixture";')
    $resolved=[pscustomobject]@{Site='fixture.example';Physical=$site;SubPath='';Pool='fixture'}
    $manager=@{ApplicationPools=@{}}
    $plan=Get-SiteBackupPlan $resolved $manager 'Full'
    if ($plan.Databases.Count -ne 0 -or -not $plan.Issues) {throw 'Unknown dynamic site was not planned with a warning.'}
    if ((Get-SiteResultStatus 'Full' $plan -PlanOnly) -ne 'PLAN_WITH_WARNINGS') {throw 'Dry run hid the warning.'}
    Assert-Rejected { Get-SiteBackupPlan $resolved $manager 'DatabaseOnly' } 'database coverage'
    Assert-Rejected { Get-SiteBackupPlan $resolved $manager 'Full' -DiscoveryOnly } 'database coverage'
    $dest=Join-Path $root 'backup'
    Invoke-SiteBackup $resolved $plan $dest
    $status=Get-Content -LiteralPath (Join-Path $dest 'last-status.json') -Raw | ConvertFrom-Json
    $manifestPath=(Get-ChildItem -LiteralPath (Join-Path $dest 'Manifests') -Filter 'v4-*.json' -File).FullName
    $manifest=Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    if ($status.Status -ne 'PARTIAL' -or $manifest.Status -ne 'PARTIAL' -or $status.Mode -ne 'Full' -or
        $status.Reason -notmatch 'No database was resolved' -or $status.Retention -ne 'SKIPPED_PARTIAL' -or
        $script:RetentionCalls -ne 0 -or ($manifest.Archives.Folder -join ',') -ne 'Website,IIS') {throw 'Unexpected partial backup report or retention behavior.'}
    foreach ($archive in $manifest.Archives) {
        $path=Join-Path (Join-Path $dest $archive.Folder) $archive.Name
        if (-not (Test-Path -LiteralPath $path) -or -not (Test-Path -LiteralPath "$path.sha256")) {throw 'Missing committed archive or checksum.'}
    }
    $env:ProgramData=$root
    $row=[pscustomobject]@{Site=$resolved.Site;Mode='Full';Status='PARTIAL';Destination=$dest;Reason=$status.Reason}
    Write-CentralReport @($row) 0
    $reportPath=(Get-ChildItem -LiteralPath (Join-Path $root 'PDWebsiteBackup/Reports') -Filter 'run-*.json' -File).FullName
    $report=Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json
    if ($report.Failures -ne 0 -or $report.Partial -ne 1 -or $report.Sites[0].Status -ne 'PARTIAL') {throw 'Central report mishandled the warning.'}
    $shown=Show-CentralStatus | Out-String
    if ($shown -notmatch 'PARTIAL') {throw 'Status did not report the partial run.'}
    $archive=$manifest.Archives[0]
    Remove-Item -LiteralPath (Join-Path (Join-Path $dest $archive.Folder) $archive.Name)
    if ((Show-CentralStatus | Out-String) -notmatch 'MISSING ARCHIVE') {throw 'Status did not detect a missing partial archive.'}

    # Mixed .NET configuration keeps independent resolved jobs in Full, but is rejected in DatabaseOnly.
    $mixedSite=Join-Path $root 'mixed'
    $null=New-Item -ItemType Directory -Path $mixedSite
    [IO.File]::WriteAllText((Join-Path $mixedSite 'web.config'),'<configuration><system.web/><connectionStrings><add name="Good" providerName="System.Data.SqlClient" connectionString="Server=localhost;Initial Catalog=good;Integrated Security=true"/><add name="Bad" providerName="Npgsql" connectionString="Host=localhost;Database=bad;Username=fixture"/></connectionStrings></configuration>')
    $mixed=[pscustomobject]@{Site='mixed.example';Physical=$mixedSite;SubPath='';Pool='fixture'}
    $mixedPlan=Get-SiteBackupPlan $mixed $manager 'Full'
    if ($mixedPlan.Databases.Count -ne 1 -or $mixedPlan.Databases[0].Name -ne 'good' -or
        (Get-SiteResultStatus 'Full' $mixedPlan) -ne 'PARTIAL') {throw 'Mixed plan lost a known database or warning.'}
    Assert-Rejected { Get-SiteBackupPlan $mixed $manager 'DatabaseOnly' } 'Unsupported database provider'
    [IO.File]::WriteAllText((Join-Path $mixedSite 'web.config'),'<invalid-config>')
    $invalidPlan=Get-SiteBackupPlan $mixed $manager 'Full'
    if ((Get-SiteResultStatus 'Full' $invalidPlan) -ne 'PARTIAL' -or $invalidPlan.Databases.Count -ne 0) {throw 'Invalid config blocked the files-only fallback.'}

    # A discovered database that fails to dump is not classified as a discovery warning.
    $dbPlan=[pscustomobject]@{Platform='WordPress';Databases=@([pscustomobject]@{Engine='MySQL';Name='test';Key='fixture'})}
    $badDest=Join-Path $root 'db-failed'
    Assert-Rejected { Invoke-SiteBackup $resolved $dbPlan $badDest } 'fixture DB dump failure'
    $failed=Get-Content -LiteralPath (Join-Path $badDest 'last-status.json') -Raw | ConvertFrom-Json
    if ($failed.Status -ne 'FAILED') {throw 'A real DB dump failure was disguised as partial.'}
    $script:FailArchive=$true
    Assert-Rejected { Invoke-SiteBackup $resolved $plan (Join-Path $root 'archive-failed') } 'fixture archive failure'
    $script:FailArchive=$false

    # A known static site is complete without database coverage warnings.
    Remove-Item -LiteralPath (Join-Path $site 'index.php')
    [IO.File]::WriteAllText((Join-Path $site 'index.html'),'<p>Fixture</p>')
    $static=Get-SiteBackupPlan $resolved $manager 'Full'
    if ($static.Platform -ne 'Static' -or (Get-SiteResultStatus 'Full' $static) -ne 'SUCCESS') {throw 'Static site did not plan normally.'}
    Assert-Rejected { Get-SiteBackupPlan $resolved $manager 'DatabaseOnly' } 'No explicit database'
    Write-Host 'PASS: Full fallback, strict database-only/discovery, archive reporting, and hard failures.'
} finally {
    $env:ProgramData=$oldProgramData
    Remove-Item -LiteralPath $root -Recurse -Force
}
