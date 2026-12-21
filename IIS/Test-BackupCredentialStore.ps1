$ErrorActionPreference='Stop'
if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -ne 1) {throw 'Use Windows PowerShell 5.1.'}
Add-Type -AssemblyName System.Security
Add-Type -AssemblyName System.Data
$tokens=$null;$errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'BackupWebsite.ps1'),[ref]$tokens,[ref]$errors)
if ($errors.Count) {throw ($errors | Out-String)}
$siteDef=$ast.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-SiteBackup'},$false)
$gate=$siteDef.Find({param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Complete-BackupRetention'},$true)
if (-not $gate -or $gate.Extent.Text -ne 'Complete-BackupRetention $Dest $resultStatus ([bool]$NoPrune)' -or $siteDef.Extent.Text.IndexOf('$committed=$true') -gt $siteDef.Extent.Text.IndexOf($gate.Extent.Text)) {throw 'Production publication is not wired to the NoPrune gate.'}
$names=@('Assert-NoReparsePath','Protect-NewDirectory','Assert-ProtectedDirectory','Initialize-PrivateDirectory','Get-CredentialTarget','Get-CredentialRecord','Assert-CredentialRecordFile','Read-CredentialRecord','Save-CredentialRecord','Set-StoredBackupIdentities','Get-ModeStatus','Get-SiteResultStatus','Invoke-Retention','Complete-BackupRetention','Invoke-SiteBackupWithEnrollment','Write-CentralReport')
foreach ($n in $names) {
    $def=$ast.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $n},$false)
    if (-not $def) {throw "Missing function $n"}
    . ([scriptblock]::Create($def.Extent.Text))
}
function Assert-Test([bool]$Pass,[string]$Message) {if (-not $Pass) {throw $Message}}
function Assert-Throws([scriptblock]$Run,[string]$Message) {
    $caught=$false
    try {& $Run} catch {$caught=$true}
    Assert-Test $caught $Message
}
$dir=Join-Path $env:TEMP ('pd-vault-test-'+[guid]::NewGuid().ToString('N'))
try {
    Initialize-PrivateDirectory $dir
    $fake='Synthetic-Fixture-Password-Not-A-Secret-6a6f'
    $cred=[pscredential]::new('backup_fixture',(ConvertTo-SecureString $fake -AsPlainText -Force))
    $a=Get-CredentialRecord $dir 'mysql|127.0.0.1|3306'
    $b=Get-CredentialRecord $dir 'mysql|127.0.0.1|3307'
    Assert-Test ($a.Path -ne $b.Path) 'Ports share a credential record.'
    Save-CredentialRecord $b $cred
    Assert-Test ((Read-CredentialRecord $b).GetNetworkCredential().Password -ceq $fake) 'DPAPI same-user round-trip failed.'
    Assert-Test (-not ([Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($b.Path)).Contains($fake))) 'Plaintext fixture in store.'
    Copy-Item -LiteralPath $b.Path -Destination $a.Path
    Assert-Throws {Read-CredentialRecord $a} 'A record copied to another endpoint opened.'
    Assert-Throws {Save-CredentialRecord $b $cred} 'Existing credential was overwritten.'
    $bad=[pscustomobject]@{Engine='MySQL';Host='example.invalid';Port=3307}
    Assert-Throws {Get-CredentialTarget $bad} 'Remote MySQL endpoint accepted.'
    $sql=[pscustomobject]@{Engine='SQLServer';IntegratedSecurity=$false;Server='localhost\SQLEXPRESS';Name='fixture';Connection='Data Source=localhost\SQLEXPRESS;Initial Catalog=fixture;User ID=web_fixture;Password=fake;Encrypt=True'}
    $sqlKey=Get-CredentialTarget $sql
    Assert-Test ($sqlKey -eq 'sqlserver|lpc:.\sqlexpress') 'Named instance did not bind locally.'
    $remote=$sql.PSObject.Copy();$remote.Server='untrusted.invalid,1433'
    Assert-Throws {Get-CredentialTarget $remote} 'Remote SQL endpoint accepted.'
    $windows=$sql.PSObject.Copy();$windows.IntegratedSecurity=$true
    Assert-Test (-not (Get-CredentialTarget $windows)) 'Windows authentication was overridden.'
    $script:BackupCredentialSession=@{}
    $script:BackupCredentialSession[$sqlKey]=[pscustomobject]@{Credential=$cred;Pending=$false}
    Set-StoredBackupIdentities ([pscustomobject]@{Databases=@($sql)}) $dir $null $false $false
    Assert-Test ($sql.StoredSqlCredential.UserId -eq 'backup_fixture' -and $sql.Connection -notmatch 'fake|backup_fixture') 'SQL credential was not isolated from connection string.'
    $db=[pscustomobject]@{Engine='MySQL';Host='localhost';Port=3307;Name='cms_a';User='app_a';Password='fake'}
    $counts=@{'mysql|127.0.0.1|3307|cms_a'=@{Views=0;Triggers=0;Routines=1;Events=0}}
    Assert-Throws {Set-StoredBackupIdentities ([pscustomobject]@{Databases=@($db)}) $dir $null $false $false} 'MySQL baseline was not required.'
    Set-StoredBackupIdentities ([pscustomobject]@{Databases=@($db)}) $dir $counts $false $true
    Assert-Test ($db.User -eq 'backup_fixture' -and $db.BackupExpectedObjects.Routines -eq 1 -and $db.BackupWritersQuiesced) 'Stored MySQL account did not preserve backup gates.'
    $script:BackupCredentialSession['mysql|127.0.0.1|3307'].Credential=[pscredential]::new('root',$cred.Password)
    Assert-Throws {Set-StoredBackupIdentities ([pscustomobject]@{Databases=@($db)}) $dir $counts $false $true} 'Root login accepted.'
    # Same MySQL endpoint, two site-scoped identities. A saved record is used without prompting.
    $sa=Get-CredentialRecord $dir 'managed|site-a/|mysql|127.0.0.1|3307'
    $sb=Get-CredentialRecord $dir 'managed|site-b/|mysql|127.0.0.1|3307'
    Assert-Test ($sa.Path -ne $sb.Path) 'Managed sites shared a credential record.'
    $rootFixture=[pscredential]::new('root',$cred.Password)
    Save-CredentialRecord $sa $rootFixture
    Save-CredentialRecord $sb $cred
    function Get-Credential {throw 'Unexpected credential prompt for a saved record.'}
    $left=[pscustomobject]@{Engine='MySQL';Host='localhost';Port=3307;Name='cms_a';User='app_a';Password='fake';Key='fixture'}
    $right=$left.PSObject.Copy()
    Set-StoredBackupIdentities ([pscustomobject]@{Databases=@($left)}) $dir $null $true $true 'site-a/' $true $false
    Set-StoredBackupIdentities ([pscustomobject]@{Databases=@($right)}) $dir $counts $true $true 'site-b/' $true $false
    Assert-Test ($left.User -eq 'root' -and $left.ExplicitPrivilegedBackup -and -not $left.BackupExpectedObjects) 'Explicit privileged record demanded manual counts.'
    Assert-Test ($right.User -eq 'backup_fixture' -and -not $right.ExplicitPrivilegedBackup -and $left.Key -ne $right.Key) 'Managed site scope or account choice was lost.'
    $missing=$right.PSObject.Copy()
    Assert-Throws {Set-StoredBackupIdentities ([pscustomobject]@{Databases=@($missing)}) $dir $counts $false $true 'site-missing/' $false $false} 'Unattended managed backup used fallback.'
    $oldScopeHash=(Get-FileHash -LiteralPath $sa.Path).Hash
    Assert-Throws {Save-CredentialRecord $sa $cred} 'Existing managed record overwritten without explicit replacement.'
    Assert-Test ((Get-FileHash -LiteralPath $sa.Path).Hash -eq $oldScopeHash) 'Rejected update changed valid record.'
    Assert-Throws {Save-CredentialRecord $sa $cred -Replace -ExpectedHash ('0'*64)} 'Re-enrollment raced over a record that had changed.'
    Save-CredentialRecord $sa $cred -Replace -ExpectedHash $oldScopeHash
    Assert-Test ((Read-CredentialRecord $sa).UserName -eq 'backup_fixture') 'Explicit replacement did not persist.'
    # Synthetic publication boundary: the production orchestration is exact; only database/archive I/O is stubbed.
    $retentionRoot=Join-Path $dir 'retention'
    $dbDir=Join-Path $retentionRoot 'Database';$manifestDir=Join-Path $retentionRoot 'Manifests'
    $null=New-Item -ItemType Directory -Path $dbDir,$manifestDir -Force
    function Add-RetentionFixture([string]$Stamp) {
        $file=Join-Path $dbDir "site-$Stamp.rar"
        $mf=Join-Path $manifestDir "v4-$Stamp.json"
        [IO.File]::WriteAllText($file,"synthetic archive $Stamp")
        [IO.File]::WriteAllText("$file.sha256",(Get-FileHash -LiteralPath $file).Hash)
        [IO.File]::WriteAllText($mf,(@{Status='DATABASE_ONLY';Mode='DatabaseOnly';Timestamp=$Stamp;Archives=@(@{Folder='Database';Name=(Split-Path $file -Leaf)})}|ConvertTo-Json -Depth 4))
        @($file,"$file.sha256",$mf)
    }
    $prior=@(Add-RetentionFixture '20250101-010000-000')
    $priorHashes=@(foreach ($old in $prior) {(Get-FileHash -LiteralPath $old).Hash})
    $DailyRetention=1;$WeeklyRetention=1;$MonthlyRetention=1
    $script:publicationCount=0
    function Invoke-SiteBackup($Resolved,$Plan,[string]$Destination) {
        if ($Resolved.FailBeforePublish) {throw 'Injected pre-publication backup failure'}
        $script:publicationCount++
        [IO.File]::WriteAllText($Destination,'SYNTHETIC PUBLISHED ARTIFACT')
        if ($script:publicationCount -eq 1) {
            $null=Add-RetentionFixture '20260202-020000-000'
            $script:retentionOutcome=Complete-BackupRetention $retentionRoot 'DATABASE_ONLY' $true
        }
    }
    $newRecord=Get-CredentialRecord $dir 'mysql|127.0.0.1|3308'
    $collision=[pscustomobject]@{Record=$b;Credential=$cred;Pending=$true;SaveFailed=$false}
    $unsaved=[pscustomobject]@{Record=$newRecord;Credential=$cred;Pending=$true;SaveFailed=$false}
    $plan=[pscustomobject]@{Issues=@();Databases=@(
        [pscustomobject]@{BackupVaultEntry=$collision}
        [pscustomobject]@{BackupVaultEntry=$collision}
        [pscustomobject]@{BackupVaultEntry=$unsaved}
    )}
    $artifact=Join-Path $dir 'published.fixture'
    $before=(Get-FileHash -LiteralPath $b.Path).Hash
    Assert-Throws {Invoke-SiteBackupWithEnrollment @{FailBeforePublish=$true} $plan $artifact 'DatabaseOnly' $true} 'Backup failure was swallowed.'
    Assert-Test (-not (Test-Path -LiteralPath $newRecord.Path) -and -not (Test-Path -LiteralPath $artifact) -and $unsaved.Pending) 'Enrollment ran before publication.'
    $outcome=Invoke-SiteBackupWithEnrollment @{FailBeforePublish=$false} $plan $artifact 'DatabaseOnly' $true
    Assert-Test ($outcome.BackupStatus -eq 'DATABASE_ONLY' -and $outcome.CredentialEnrollmentStatus -eq 'PARTIAL') 'Published backup was not separated from enrollment failure.'
    Assert-Test ($outcome.CredentialsFailed -eq 1 -and $outcome.CredentialsSaved -eq 1 -and $script:publicationCount -eq 1) 'Duplicate endpoint counted, good endpoint skipped, or backup retried.'
    Assert-Test ((Get-Content -LiteralPath $artifact -Raw) -eq 'SYNTHETIC PUBLISHED ARTIFACT' -and (Get-FileHash -LiteralPath $b.Path).Hash -eq $before) 'Published backup or pre-existing record changed.'
    Assert-Test ($collision.SaveFailed -and $collision.Pending -and -not $unsaved.Pending -and (Read-CredentialRecord $newRecord).UserName -eq $cred.UserName) 'Unexpected enrollment state after mixed outcome.'
    $onlyFailed=[pscustomobject]@{Issues=@();Databases=@([pscustomobject]@{BackupVaultEntry=$collision})}
    $another=Invoke-SiteBackupWithEnrollment @{FailBeforePublish=$false} $onlyFailed (Join-Path $dir 'other-site.fixture') 'DatabaseOnly' $true
    Assert-Test ($another.BackupStatus -eq 'DATABASE_ONLY' -and $another.CredentialEnrollmentStatus -eq 'FAILED' -and $another.CredentialsFailed -eq 1) 'Pending failure was not visible on the next site.'
    Assert-Test ($script:retentionOutcome -eq 'SKIPPED_NO_PRUNE' -and (@(foreach ($old in $prior) {(Get-FileHash -LiteralPath $old).Hash}) -join ',') -eq ($priorHashes -join ',')) 'NoPrune mutated a pre-existing archive, checksum or manifest during publication and failed enrollment.'
    Assert-Test ((Complete-BackupRetention $retentionRoot 'PARTIAL' $false) -eq 'SKIPPED_PARTIAL' -and (Test-Path -LiteralPath $prior[0])) 'Partial retention behavior changed.'
    Assert-Test ((Complete-BackupRetention $retentionRoot 'DATABASE_ONLY' $false) -eq 'PASS') 'Default retention was not applied.'
    foreach ($old in $prior) {Assert-Test (-not (Test-Path -LiteralPath $old)) 'Default retention did not remove eligible historical fixture.'}
    Assert-Test ((Get-ChildItem -LiteralPath $dbDir -Filter '*.rar').Count -eq 1) 'Default retention removed the current archive.'
    $programData=$env:ProgramData
    try {
        $env:ProgramData=$dir
        $Utf8=[Text.UTF8Encoding]::new($false)
        $BackupMode='DatabaseOnly';$BackupBase=$dir
        $centralRow=[pscustomobject]@{Status=$outcome.BackupStatus;CredentialEnrollmentStatus=$outcome.CredentialEnrollmentStatus}
        Write-CentralReport @($centralRow) 0 1
        $report=Get-ChildItem -LiteralPath (Join-Path $dir 'PDWebsiteBackup\Reports') -Filter 'run-*.json' | Get-Content -Raw | ConvertFrom-Json
        Assert-Test ($report.Failures -eq 0 -and $report.EnrollmentFailures -eq 1 -and $report.Sites[0].Status -eq 'DATABASE_ONLY' -and $report.Sites[0].CredentialEnrollmentStatus -eq 'PARTIAL') 'Central JSON conflated outcomes.'
    } finally {$env:ProgramData=$programData}
    Write-Host 'Windows PowerShell 5.1 parser, endpoint, DPAPI and post-publication enrollment tests passed.'
} finally {if (Test-Path -LiteralPath $dir) {Remove-Item -LiteralPath $dir -Recurse -Force}}
