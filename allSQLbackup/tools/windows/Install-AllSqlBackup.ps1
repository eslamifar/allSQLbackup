#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess=$true)]
param(
    [Parameter(Mandatory=$true)] [string] $PublishedDirectory,
    [Parameter(Mandatory=$true)] [PSCredential] $ServiceCredential,
    [string] $MySqlDump,
    [string] $Rar
)
$ErrorActionPreference = 'Stop'
$name = 'allSQLbackup'
$exe = Join-Path (Get-Item -LiteralPath $PublishedDirectory).FullName 'AllSqlBackup.Web.exe'
$root = Join-Path $env:ProgramData $name
if (Get-Service -Name $name -ErrorAction SilentlyContinue) { throw 'Service already exists. This script does not upgrade it.' }
if (Test-Path -LiteralPath $root) { throw 'Data directory already exists. Inspect it before reuse; this script never overwrites it.' }
function Get-TrustedExePath([string] $path) {
    $file = Get-Item -LiteralPath $path
    if ($file.PSIsContainer -or $file.FullName.Contains('"') -or $file.Extension -ine '.exe' -or
        ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Use an existing, trusted .exe in an administrator-controlled directory.'
    }
    $file.FullName
}
$exe = Get-TrustedExePath $exe
if (-not $exe.StartsWith($env:ProgramFiles.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Place the Windows publish output in an administrator-controlled folder under Program Files.'
}
$binary = '"{0}"' -f $exe
if ($MySqlDump) { $binary += ' --Tools:MySqlDump "{0}"' -f (Get-TrustedExePath $MySqlDump) }
if ($Rar) { $binary += ' --Tools:Rar "{0}"' -f (Get-TrustedExePath $Rar) }
if (!$PSCmdlet.ShouldProcess($name,'Create the protected data folder and Windows service')) { return }
$account = [Security.Principal.NTAccount]::new($ServiceCredential.UserName)
$sid = $account.Translate([Security.Principal.SecurityIdentifier])
$acl = [Security.AccessControl.DirectorySecurity]::new()
$acl.SetAccessRuleProtection($true,$false)
$ids = @($sid, [Security.Principal.SecurityIdentifier]::new('S-1-5-18'), [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
foreach ($id in $ids) {
    $rule = [Security.AccessControl.FileSystemAccessRule]::new($id,'FullControl','ContainerInherit,ObjectInherit','None','Allow')
    $acl.AddAccessRule($rule)
}
[IO.Directory]::CreateDirectory($root,$acl) | Out-Null
New-Service -Name $name -DisplayName 'allSQLbackup' -BinaryPathName $binary -Credential $ServiceCredential -StartupType Automatic | Out-Null
Start-Service -Name $name
Get-Service -Name $name | Format-Table Status,Name
Write-Host "Local panel: http://127.0.0.1:5817/ | Control key file: $root\control.token"
