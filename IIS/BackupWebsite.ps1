# PD Website Backup V4.9 - Windows PowerShell 5.1 (64-bit)
# Usage: .\BackupWebsite.ps1 'site1,site2/subfolder' 'D:\backup'
# No arguments: prompt for target sites, destination and backup mode.
# Run as Administrator or SYSTEM. No scheduled tasks are created by this file.
# -WhatIf and -Discover read IIS and configuration only; no database logins or writes.
# -TestSqlConnection opens discovered SQL Server connections without writing backups or reports.
# -LocalSqlWindowsAuth opts named targets into same-host default-instance SQL over Shared Memory.
# -ExcludeLocalSqlDatabase explicitly omits named SQL databases from one local site run; Full reports PARTIAL.
# Full and connection tests in local SQL mode can omit catalog-confirmed absent databases.
# -Status reads central V4 reports by mode. -FilesOnly includes files and IIS.
# -DatabaseOnly includes databases only; -IISOnly includes IIS configuration only.
# SQL Server: local service SID receives access only to its temporary DB directory.
# Standard literal CMS settings and explicit .NET ConnectionStrings are supported.
# This file never loads or executes PHP/.NET website code.
# V4 retention preserves all legacy V2/V3 archives. No IIS/DB configuration changes.
[CmdletBinding()]
param(
    [Parameter(Position=0)][string[]]$Sites = @(),
    [Parameter(Position=1)][string]$BackupBase = 'D:\backup',
    [switch]$Discover, [switch]$WhatIf, [switch]$FilesOnly,
    [switch]$DatabaseOnly, [switch]$IISOnly, [Alias('Status')][switch]$ShowStatus,
    [switch]$TestSqlConnection, [switch]$LocalSqlWindowsAuth,
    [string[]]$ExcludeLocalSqlDatabase = @()
)
$ErrorActionPreference = 'Stop'
$BackupMode = 'Full'
$InteractiveRun = ($PSBoundParameters.Count -eq 0)
$DailyRetention = 14
$WeeklyRetention = 8
$MonthlyRetention = 6
$MinFreeSpaceGB = 5
$RecoveryPercent = 3
$CompressionLevel = 5
$Utf8 = New-Object System.Text.UTF8Encoding($false)

function Assert-NoReparsePath([string]$Path) {
    $p = [IO.Path]::GetFullPath($Path)
    while ($p) {
        if (Test-Path -LiteralPath $p) {
            $item = Get-Item -LiteralPath $p -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Reparse point is not supported: $p"
            }
        }
        $parent = [IO.Directory]::GetParent($p)
        if ($null -eq $parent) { break }
        $p = $parent.FullName
    }
}

function Protect-NewDirectory([string]$Path) {
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sidText in @('S-1-5-18','S-1-5-32-544')) {
        $sid = New-Object Security.Principal.SecurityIdentifier($sidText)
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow')
        $acl.AddAccessRule($rule)
    }
    $acl.SetOwner((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')))
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Assert-ProtectedDirectory([string]$Path) {
    Assert-NoReparsePath $Path
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { throw "Not a directory: $Path" }
    $acl = Get-Acl -LiteralPath $Path
    $allowed = @('S-1-5-18','S-1-5-32-544')
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $allowed) {
        throw "Unexpected owner on backup directory: $Path"
    }
    foreach ($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -notin $allowed) {
            throw "Additional ACL entry on backup directory: $Path. Review permissions manually."
        }
    }
}

function Initialize-PrivateDirectory([string]$Path) {
    Assert-NoReparsePath $Path
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
        Protect-NewDirectory $Path
    } elseif (Test-Path -LiteralPath $Path -PathType Container) {
        if (@(Get-ChildItem -LiteralPath $Path -Force).Count -eq 0) {
            Protect-NewDirectory $Path
        }
    }
    Assert-ProtectedDirectory $Path
}

function Assert-NoReparseTree([string]$Path) {
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push($Path)
    while ($pending.Count -gt 0) {
        foreach ($item in (Get-ChildItem -LiteralPath ($pending.Pop()) -Force)) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Reparse point inside website: $($item.FullName). Review separately."
            }
            if ($item.PSIsContainer) { $pending.Push($item.FullName) }
        }
    }
}

function Resolve-IISWebsite([string]$Target, $Manager) {
    $parts = $Target.Trim().TrimEnd('/') -split '/'
    if ($parts.Count -eq 0 -or $parts[0] -notmatch '^[A-Za-z0-9][A-Za-z0-9._ -]*$') { throw 'Invalid IIS site name.' }
    foreach ($part in $parts) {
        if ($part -notmatch '^[A-Za-z0-9][A-Za-z0-9._ -]*$' -or $part.EndsWith('.') -or $part.EndsWith(' ') -or $part -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)') { throw 'Invalid website path segment.' }
    }
    $site = $Manager.Sites[$parts[0]]
    if ($null -eq $site) { throw "IIS site not found: $($parts[0])" }
    $sub = if ($parts.Count -gt 1) { ($parts[1..($parts.Count-1)] -join '/') } else { '' }
    $urlPath = '/' + $sub
    $maps = @(
        foreach ($app in $site.Applications) {
            foreach ($vd in $app.VirtualDirectories) {
                $path = ($app.Path.TrimEnd('/') + '/' + $vd.Path.Trim('/')).TrimEnd('/')
                if (-not $path) { $path = '/' }
                [pscustomobject]@{ Virtual=$path; Physical=$vd.PhysicalPath; Pool=$app.ApplicationPoolName }
            }
        }
    )
    $mapping = $maps | Where-Object {
        $_.Virtual -eq '/' -or $urlPath -eq $_.Virtual -or $urlPath.StartsWith($_.Virtual + '/', [StringComparison]::OrdinalIgnoreCase)
    } | Sort-Object @{Expression={$_.Virtual.Length};Descending=$true} | Select-Object -First 1
    if (-not $mapping) { throw 'No IIS physical mapping found.' }
    $physical = [Environment]::ExpandEnvironmentVariables($mapping.Physical)
    $tail = $urlPath.Substring($(if ($mapping.Virtual -eq '/') { 1 } else { $mapping.Virtual.Length })).Trim('/')
    if ($tail) { $physical = Join-Path $physical ($tail.Replace('/','\')) }
    if ($physical -notmatch '^[A-Za-z]:\\') { throw 'Only local drive paths are supported in V4.9.' }
    $physical = [IO.Path]::GetFullPath($physical)
    Assert-NoReparsePath $physical
    if (-not (Test-Path -LiteralPath $physical -PathType Container)) { throw "Website directory not found: $physical" }
    foreach ($nested in $maps) {
        if ($nested.Virtual -ne $urlPath -and $nested.Virtual.StartsWith($urlPath.TrimEnd('/') + '/', [StringComparison]::OrdinalIgnoreCase)) {
            if ($nested.Virtual -ne '/' -and -not ($Discover -or $WhatIf -or $TestSqlConnection)) { Write-Warning "Nested IIS mapping $($nested.Virtual): its independent database or external files require a separate target." }
        }
    }
    $phpHandlers = @()
    try {
        $handlers = $Manager.GetWebConfiguration($site.Name,$urlPath).GetSection('system.webServer/handlers').GetCollection()
        $phpHandlers = @($handlers | Where-Object { ([string]($_['path'])) -match 'php' -and ([string]($_['scriptProcessor'])) } | ForEach-Object { [Environment]::ExpandEnvironmentVariables((([string]($_['scriptProcessor'])) -split '\|')[0]) } | Select-Object -Unique)
    } catch { Write-Warning 'Effective IIS PHP handler could not be read; static CMS configuration parsing does not require PHP.' }
    [pscustomobject]@{ Site=$site.Name; SubPath=$sub; Physical=$physical; Pool=$mapping.Pool; PhpHandlers=$phpHandlers }
}

# Tokenize standard PHP settings without executing website code.
# Comments and quoted strings are consumed as single tokens.
function Get-PhpTokens([string]$Path) {
    $source = [IO.File]::ReadAllText($Path)
    $pattern = @'
(?s)\G(?:(?<skip>\s+|/\*.*?\*/|//[^\r\n]*|\#(?!\[)[^\r\n]*)|(?<token>'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|\$[A-Za-z_][A-Za-z0-9_]*|[A-Za-z_][A-Za-z0-9_]*|[0-9]+|.))
'@
    $regex = New-Object Text.RegularExpressions.Regex($pattern)
    $tokens = New-Object 'System.Collections.Generic.List[string]'
    $pos = 0
    while ($pos -lt $source.Length) {
        $m = $regex.Match($source,$pos)
        if (-not $m.Success -or $m.Index -ne $pos -or $m.Length -eq 0) { throw 'Unable to tokenize CMS configuration.' }
        if ($m.Groups['token'].Success) { $tokens.Add($m.Groups['token'].Value) }
        $pos += $m.Length
    }
    return ,($tokens.ToArray())
}

function Convert-PhpLiteral([string]$Token) {
    if ($Token.Length -lt 2) { throw 'CMS setting is not a quoted literal.' }
    $quote = $Token[0]
    if (($quote -ne [char]39 -and $quote -ne [char]34) -or $Token[$Token.Length-1] -ne $quote) { throw 'CMS setting is not a quoted literal.' }
    $inner = $Token.Substring(1,$Token.Length-2)
    $sb = New-Object Text.StringBuilder
    for ($i=0; $i -lt $inner.Length; $i++) {
        $ch = $inner[$i]
        if ($quote -eq [char]34 -and $ch -eq [char]36) { throw 'Interpolated PHP strings are not supported.' }
        if ($ch -ne [char]92) { [void]$sb.Append($ch); continue }
        if ($i+1 -ge $inner.Length) { throw 'Invalid PHP string escape.' }
        $next = $inner[$i+1]
        if ($quote -eq [char]39) {
            if ($next -eq [char]39 -or $next -eq [char]92) { [void]$sb.Append($next); $i++ }
            else { [void]$sb.Append($ch) }
        } else {
            if ($next -in @([char]34,[char]36,[char]92)) { [void]$sb.Append($next); $i++ }
            else { throw 'Complex double-quoted PHP escapes are not supported.' }
        }
    }
    return $sb.ToString()
}

function Get-CmsValue([string[]]$Tokens,[string]$Name,[string]$Platform,[switch]$Optional,[switch]$Numeric) {
    $values = New-Object 'System.Collections.Generic.List[string]'
    for ($i=0; $i -lt $Tokens.Length; $i++) {
        if ($Platform -eq 'WordPress') {
            if ($i+3 -ge $Tokens.Length -or $Tokens[$i] -ine 'define' -or $Tokens[$i+1] -ne '(') { continue }
            if ($Tokens[$i+2] -cne ("'"+$Name+"'") -and $Tokens[$i+2] -cne ('"'+$Name+'"')) { continue }
            if ($i+6 -ge $Tokens.Length -or $Tokens[$i+3] -ne ',' -or $Tokens[$i+5] -ne ')' -or $Tokens[$i+6] -ne ';') { throw "Dynamic or unsupported CMS setting: $Name" }
            $literal = $Tokens[$i+4]
        } else {
            if ($Tokens[$i] -cne ('$'+$Name)) { continue }
            if ($i -eq 0 -or $Tokens[$i-1] -notin @('public','var','protected','private')) { continue }
            if ($i+3 -ge $Tokens.Length -or $Tokens[$i+1] -ne '=' -or $Tokens[$i+3] -ne ';') { throw "Dynamic or unsupported CMS setting: $Name" }
            $literal = $Tokens[$i+2]
        }
        if ($Numeric -and $literal -match '^\d+$') { $values.Add($literal) }
        else { $values.Add((Convert-PhpLiteral $literal)) }
    }
    if ($values.Count -eq 0 -and $Optional) { return $null }
    if ($values.Count -ne 1) { throw "Expected exactly one literal CMS setting: $Name" }
    return $values[0]
}

# A bounded parser for PHP literal maps; never evaluates PHP, includes, or expressions.
function Read-PhpMap([string[]]$Tokens,[ref]$Cursor,[int]$Depth=0) {
    if ($Depth -ge 16 -or $Cursor.Value -ge $Tokens.Length) { throw 'PHP configuration array is too deeply nested or incomplete.' }
    $opening=$Tokens[$Cursor.Value]; $Cursor.Value++
    if ($opening -ceq '[') { $closing=']' }
    elseif ($opening -ieq 'array' -and $Tokens[$Cursor.Value] -ceq '(') { $Cursor.Value++; $closing=')' }
    else { throw 'Expected a literal PHP array.' }
    $map=New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    while ($Cursor.Value -lt $Tokens.Length -and $Tokens[$Cursor.Value] -cne $closing) {
        $keyToken=$Tokens[$Cursor.Value]; $Cursor.Value++
        if ($keyToken -match '^[0-9]+$') { $key=$keyToken } else { $key=Convert-PhpLiteral $keyToken }
        if ($Cursor.Value+2 -ge $Tokens.Length -or $Tokens[$Cursor.Value] -cne '=' -or $Tokens[$Cursor.Value+1] -cne '>') {
            throw 'Expected an explicit PHP configuration key and literal value.'
        }
        $Cursor.Value+=2
        $valueToken=$Tokens[$Cursor.Value]
        if ($valueToken -ieq 'array' -or $valueToken -ceq '[') { $value=Read-PhpMap $Tokens $Cursor ($Depth+1) }
        else {
            $Cursor.Value++
            switch -Regex ($valueToken) {
                '^0$|^[1-9][0-9]*$' {
                    $number=0L
                    if (-not [long]::TryParse($valueToken,[ref]$number)) { throw 'PHP configuration number is out of range.' }
                    $value=$number
                    break
                }
                '^true$' { $value=$true; break }
                '^false$' { $value=$false; break }
                '^null$' { $value=$null; break }
                default { $value=Convert-PhpLiteral $valueToken }
            }
        }
        if ($map.ContainsKey($key)) { throw 'Duplicate PHP configuration key; refusing to guess the active value.' }
        $map.Add($key,$value)
        if ($Tokens[$Cursor.Value] -ceq ',') { $Cursor.Value++ }
        elseif ($Tokens[$Cursor.Value] -cne $closing) { throw 'Expected a separator in PHP configuration array.' }
    }
    if ($Cursor.Value -ge $Tokens.Length) { throw 'Unterminated PHP configuration array.' }
    $Cursor.Value++
    return ,$map
}

function Get-CmsPhpConfig([string]$Path) {
    Assert-NoReparsePath $Path
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'CMS database configuration file is missing.' }
    if ((Get-Item -LiteralPath $Path).Length -gt 1MB) { throw 'CMS database configuration exceeds the 1 MiB inspection limit.' }
    # Suppress parser details from malformed PHP; tokens can include credentials.
    $tokens=Get-PhpTokens $Path
    if ($tokens.Length -lt 3 -or ($tokens[0..2] -join '') -ine '<?php' -or ($tokens -join ' ') -match '<\s+<\s+<') {
        throw 'Expected a standard PHP configuration file without heredoc or nowdoc.'
    }
    for ($i=3; $i -lt $tokens.Length; $i++) {
        if ($tokens[$i] -imatch '^(include|include_once|require|require_once|eval)$') { throw 'CMS configuration includes external or executable settings; review manually.' }
        if ($tokens[$i] -ceq '?' -and $tokens[$i+1] -ceq '>' -and $i -ne $tokens.Length-2) {
            throw 'Multiple PHP sections in CMS configuration require manual review.'
        }
    }
    return ,$tokens
}

function Get-CmsMapValue($Map,[string]$Key,[switch]$Optional,[switch]$Text) {
    if ($Map -isnot [System.Collections.IDictionary]) { throw 'Expected a nested CMS configuration array.' }
    if (-not $Map.ContainsKey($Key)) {
        if ($Optional) { return }
        throw "Expected a literal CMS configuration key: $Key"
    }
    $value=$Map[$Key]
    if ($Text -and $value -isnot [string]) { throw "Expected a quoted CMS configuration value: $Key" }
    return ,$value
}

function Assert-DefaultCmsTransport($Map,[string[]]$Keys) {
    foreach ($key in $Keys) {
        $v=Get-CmsMapValue $Map $key -Optional
        if ($v -is [System.Collections.IDictionary]) {
            if ($v.Count -ne 0) { throw 'Custom CMS database transport options require manual review.' }
        } elseif ($null -ne $v -and ($v -isnot [string] -or $v.Length -gt 0)) {
            throw 'Custom CMS database transport options require manual review.'
        }
    }
}

function Read-DrupalDatabase([string]$Root) {
    $sites=Join-Path $Root 'sites'
    Assert-NoReparsePath $sites
    if (-not (Test-Path -LiteralPath $sites -PathType Container)) { throw 'Drupal sites directory is missing.' }
    if (Test-Path -LiteralPath (Join-Path $sites 'sites.php')) { throw 'Drupal multisite alias file present; identify the active site configuration manually.' }
    $settings=@(Get-ChildItem -LiteralPath $sites -Directory -Force | ForEach-Object {
        Assert-NoReparsePath $_.FullName
        $f=Join-Path $_.FullName 'settings.php'
        if (Test-Path -LiteralPath $f -PathType Leaf) { $f }
    })
    $default=Join-Path (Join-Path $sites 'default') 'settings.php'
    if ($settings.Count -ne 1 -or $settings[0] -ine $default) { throw 'Drupal requires exactly one sites/default/settings.php; multisite or missing settings require manual review.' }
    $tokens=Get-CmsPhpConfig $default
    $connection=$null; $emptyInitialization=$false; $braceDepth=0
    for ($i=3; $i -lt $tokens.Length; $i++) {
        if ($tokens[$i] -ceq '{') { $braceDepth++ }
        if ($tokens[$i] -ceq '}') { $braceDepth-- }
        if ($tokens[$i] -imatch '^(endif|endfor|endforeach|endswitch|endwhile|goto)$') { throw 'Conditional Drupal settings require manual review.' }
        if ($tokens[$i] -cne '$databases') { continue }
        if ($braceDepth -ne 0 -or $tokens[$i-1] -notin @('php',';','}')) {
            throw 'Drupal database settings are conditional or overridden.'
        }
        $pos=$i+1
        if ($tokens[$pos] -ceq '[') {
            if ($tokens[$pos+2] -cne ']' -or (Convert-PhpLiteral $tokens[$pos+1]) -cne 'default' -or
                $tokens[$pos+3] -cne '[' -or $tokens[$pos+5] -cne ']') {
                throw 'Additional Drupal database connections or overrides require manual review.'
            }
            $target=Convert-PhpLiteral $tokens[$pos+4]
            $pos+=6
            if ($target -cin @('replica','slave') -and $tokens[$pos] -ceq '[' -and $tokens[$pos+1] -ceq ']') { $pos+=2 }
            if ($tokens[$pos] -cne '=') { throw 'Drupal database settings must be a literal assignment.' }
            $pos++
            $entry=Read-PhpMap $tokens ([ref]$pos)
            if ($target -ceq 'default' -and -not $connection) { $connection=$entry }
            elseif ($target -cnotin @('replica','slave')) { throw 'Duplicate primary or unsupported Drupal database target.' }
        } else {
            if ($connection -or $tokens[$pos] -cne '=') { throw 'Drupal database settings are duplicated or not a literal assignment.' }
            $pos++
            $dbs=Read-PhpMap $tokens ([ref]$pos)
            if ($dbs.Count -eq 0 -and -not $emptyInitialization) { $emptyInitialization=$true }
            else {
                if ($dbs.Count -ne 1) { throw 'Additional Drupal database connections require manual review.' }
                $targets=Get-CmsMapValue $dbs 'default'
                if ($targets -isnot [System.Collections.IDictionary]) { throw 'Expected literal Drupal database targets.' }
                foreach ($target in $targets.Keys) {
                    if ($target -cnotin @('default','replica','slave')) { throw 'Additional Drupal database targets require manual review.' }
                }
                $connection=Get-CmsMapValue $targets 'default'
            }
        }
        if ($tokens[$pos] -cne ';') { throw 'Dynamic Drupal database configuration requires manual review.' }
        $i=$pos
    }
    if (-not $connection) { throw 'Drupal primary database configuration could not be resolved.' }
    Assert-DefaultCmsTransport $connection @('unix_socket','pdo','ssl','ssl_key','ssl_cert','ssl_ca','dsn','url')
    $driver=Get-CmsMapValue $connection 'driver' -Text
    if ($driver -ieq 'pgsql') { throw 'Drupal PostgreSQL detected; this script does not have a PostgreSQL backup adapter.' }
    if ($driver -ieq 'sqlite') { throw 'Drupal SQLite detected; this CMS layout needs a separate file-based backup plan.' }
    return New-CmsMySqlDatabase 'Drupal' $driver (Get-CmsMapValue $connection 'database' -Text) (Get-CmsMapValue $connection 'username' -Text) (Get-CmsMapValue $connection 'password' -Text) (Get-CmsMapValue $connection 'host' -Text) (Get-CmsMapValue $connection 'port' -Optional)
}

function Read-OpenCartDatabase([string]$Path) {
    $tokens=Get-CmsPhpConfig $Path
    foreach ($token in $tokens) {
        if ($token -imatch '^(if|else|elseif|switch|match|function|eval|goto|for|foreach|while|define_constant)$') {
            throw 'Conditional OpenCart settings require manual review.'
        }
    }
    foreach ($key in @('DB_SSL_KEY','DB_SSL_CERT','DB_SSL_CA','DB_SSL_CAPATH','DB_SSL_CIPHER','DB_SOCKET')) {
        if (Get-CmsValue $tokens $key 'WordPress' -Optional) { throw 'Custom OpenCart database transport settings require manual review.' }
    }
    return New-CmsMySqlDatabase 'OpenCart' (Get-CmsValue $tokens 'DB_DRIVER' 'WordPress') (Get-CmsValue $tokens 'DB_DATABASE' 'WordPress') (Get-CmsValue $tokens 'DB_USERNAME' 'WordPress') (Get-CmsValue $tokens 'DB_PASSWORD' 'WordPress') (Get-CmsValue $tokens 'DB_HOSTNAME' 'WordPress') (Get-CmsValue $tokens 'DB_PORT' 'WordPress' -Optional -Numeric)
}

function Read-MagentoDatabase([string]$Root) {
    $scopes=@([EnvironmentVariableTarget]::Process)
    if ($env:OS -eq 'Windows_NT') { $scopes+=[EnvironmentVariableTarget]::Machine }
    foreach ($scope in $scopes) {
        foreach ($variableName in [Environment]::GetEnvironmentVariables($scope).Keys) {
            if ($variableName -match '^MAGENTO_DC_(?:_OVERRIDE$|DB(?:__|$))') {
                throw 'Magento database environment override detected; review the active deployment configuration.'
            }
        }
    }
    $tokens=Get-CmsPhpConfig (Join-Path $Root 'app/etc/env.php')
    if ($tokens[3] -ine 'return') { throw 'Magento env.php must directly return a literal configuration array.' }
    $pos=4; $config=Read-PhpMap $tokens ([ref]$pos)
    if ($tokens[$pos] -cne ';' -or ($pos+1 -ne $tokens.Length -and ($pos+3 -ne $tokens.Length -or $tokens[$pos+1] -cne '?' -or $tokens[$pos+2] -cne '>'))) {
        throw 'Additional Magento env.php code requires manual review.'
    }
    $db=Get-CmsMapValue $config 'db'
    $connections=Get-CmsMapValue $db 'connection'
    $null=Get-CmsMapValue $connections 'default'
    foreach ($entry in $connections.GetEnumerator()) {
        $connection=$entry.Value
        Assert-DefaultCmsTransport $connection @('unix_socket','pdo','ssl','ssl_key','ssl_cert','ssl_ca','driver_options','dsn','url')
        $model=Get-CmsMapValue $connection 'model' -Optional -Text
        if ($model -and $model -cnotin @('mysql4','mysql')) { throw 'Magento database model is not supported.' }
        $active=[string](Get-CmsMapValue $connection 'active' -Optional)
        if ($active -in @('0','false')) {
            if ($entry.Key -ceq 'default') { throw 'Magento default database is inactive; review connection routing.' }
            continue
        }
        if ($active -and $active -notin @('1','true')) { throw 'Magento database activation setting requires manual review.' }
        New-CmsMySqlDatabase 'Magento 2' 'mysql' (Get-CmsMapValue $connection 'dbname' -Text) (Get-CmsMapValue $connection 'username' -Text) (Get-CmsMapValue $connection 'password' -Text) (Get-CmsMapValue $connection 'host' -Text) (Get-CmsMapValue $connection 'port' -Optional)
    }
}

function Get-CmsPlatform([string]$Root) {
    $platforms=@(
        if ((Test-Path -LiteralPath (Join-Path $Root 'wp-config.php') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $Root 'wp-includes') -PathType Container)) { 'WordPress' }
        if ((Test-Path -LiteralPath (Join-Path $Root 'configuration.php') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $Root 'administrator') -PathType Container)) { 'Joomla' }
        if ((Test-Path -LiteralPath (Join-Path $Root 'core/lib/Drupal.php') -PathType Leaf) -or
            ((Test-Path -LiteralPath (Join-Path $Root 'includes/bootstrap.inc') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $Root 'modules/system/system.module') -PathType Leaf))) { 'Drupal' }
        if ((Test-Path -LiteralPath (Join-Path $Root 'system/startup.php') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $Root 'catalog/controller') -PathType Container)) { 'OpenCart' }
        if (Test-Path -LiteralPath (Join-Path $Root 'bin/magento') -PathType Leaf) { 'Magento 2' }
        if ((Split-Path $Root -Leaf) -ieq 'pub') {
            $parent=Split-Path $Root -Parent
            if ($parent -and (Test-Path -LiteralPath (Join-Path $parent 'bin/magento') -PathType Leaf)) { 'Magento public root' }
        }
    )
    if ($platforms.Count -gt 1) { throw 'Ambiguous CMS; multiple application markers exist.' }
    if ($platforms.Count) { return $platforms[0] }
}

function Read-CmsDatabase([string]$Root) {
    $platform=Get-CmsPlatform $Root
    if (-not $platform) { return }
    $separatePort=$null; $driver='mysql'
    switch ($platform) {
        'Drupal' { return Read-DrupalDatabase $Root }
        'OpenCart' {
            Read-OpenCartDatabase (Join-Path $Root 'config.php')
            $admin=Join-Path $Root 'admin/config.php'
            if (Test-Path -LiteralPath $admin -PathType Leaf) { Read-OpenCartDatabase $admin }
            return
        }
        'Magento 2' { return Read-MagentoDatabase $Root }
        'Magento public root' { throw 'Magento IIS root is pub; the deployment configuration and application files are outside it. Use a dedicated backup plan for the Magento installation root.' }
        'WordPress' {
            $t=Get-PhpTokens (Join-Path $Root 'wp-config.php')
            $name=Get-CmsValue $t 'DB_NAME' $platform
            $user=Get-CmsValue $t 'DB_USER' $platform
            $password=Get-CmsValue $t 'DB_PASSWORD' $platform
            $dbHost=Get-CmsValue $t 'DB_HOST' $platform
        }
        'Joomla' {
            $t=Get-PhpTokens (Join-Path $Root 'configuration.php')
            $driver=Get-CmsValue $t 'dbtype' $platform
            if ($driver -notin @('mysql','mysqli','pdomysql')) { throw 'Joomla database driver is not supported.' }
            $name=Get-CmsValue $t 'db' $platform
            $user=Get-CmsValue $t 'user' $platform
            $password=Get-CmsValue $t 'password' $platform
            $dbHost=Get-CmsValue $t 'host' $platform
            $separatePort=Get-CmsValue $t 'port' $platform -Optional -Numeric
        }
        default { return }
    }
    New-CmsMySqlDatabase $platform $driver $name $user $password $dbHost $separatePort
}

function New-CmsMySqlDatabase([string]$Platform,[string]$Driver,[string]$Name,[string]$User,[string]$Password,[string]$DbHost,[string]$SeparatePort) {
    if ($Driver -notin @('mysql','mysqli','pdomysql','pdo_mysql','mariadb','pdo')) {
        throw "$Platform database driver is not supported; this CMS detector backs up MySQL/MariaDB only."
    }
    $port = 3306
    $explicitPort = $false
    if ($dbHost -match '^([A-Za-z0-9._-]+):([0-9]+)$') {
        $dbHost = $Matches[1]
        if (-not [int]::TryParse($Matches[2],[ref]$port)) { throw 'Invalid database port.' }
        $explicitPort = $true
    }
    if ($separatePort) {
        $parsedPort=0
        if ($separatePort -notmatch '^[0-9]+$' -or -not [int]::TryParse($separatePort,[ref]$parsedPort)) { throw 'Invalid database port.' }
        if ($explicitPort -and $parsedPort -ne $port) { throw 'Conflicting database ports.' }
        $port = $parsedPort
    }
    if ($dbHost -eq 'localhost') { $dbHost = '127.0.0.1' }
    if ($dbHost -notmatch '^[A-Za-z0-9._-]+$' -or $port -lt 1 -or $port -gt 65535 -or $name -notmatch '^[A-Za-z0-9_-]+$' -or -not $user) { throw 'Unsupported or invalid database connection settings.' }
    [pscustomobject]@{ Platform=$platform; Engine='MySQL'; Name=$name; User=$user; Password=$password; Host=$dbHost; Port=$port }
}

function Quote-MySqlOption([string]$Value) {
    if ($Value -match '[\x00-\x08\x0B\x0C\x0E-\x1F]') { throw 'Unsupported control character in MySQL option.' }
    return '"' + $Value.Replace('\','\\').Replace('"','\"').Replace("`r",'\r').Replace("`n",'\n').Replace("`t",'\t') + '"'
}

function Find-MySqlClient([string]$OptionFile,[string]$Database,[string]$HostName,[int]$Port) {
    $clients = @(
        foreach ($folder in $ProgramFolders) {
            $mysqlDir = Join-Path $folder 'MySQL'
            if (Test-Path -LiteralPath $mysqlDir -PathType Container) {
                foreach ($dir in (Get-ChildItem -LiteralPath $mysqlDir -Directory -Filter 'MySQL Server *')) {
                    $mysql = Join-Path $dir.FullName 'bin\mysql.exe'
                    $dump = Join-Path $dir.FullName 'bin\mysqldump.exe'
                    if ((Test-Path -LiteralPath $mysql -PathType Leaf) -and (Test-Path -LiteralPath $dump -PathType Leaf)) {
                        [pscustomobject]@{ Mysql=$mysql; Dump=$dump; Family='MySQL' }
                    }
                }
            }
            foreach ($dir in (Get-ChildItem -LiteralPath $folder -Directory -Filter 'MariaDB*' -ErrorAction SilentlyContinue)) {
                $mysql=@('mariadb.exe','mysql.exe') | ForEach-Object {Join-Path $dir.FullName ('bin\'+$_)} | Where-Object {Test-Path -LiteralPath $_ -PathType Leaf} | Select-Object -First 1
                $dump=@('mariadb-dump.exe','mysqldump.exe') | ForEach-Object {Join-Path $dir.FullName ('bin\'+$_)} | Where-Object {Test-Path -LiteralPath $_ -PathType Leaf} | Select-Object -First 1
                if ($mysql -and $dump) {[pscustomobject]@{Mysql=$mysql;Dump=$dump;Family='MariaDB'}}
            }
        }
    ) | Sort-Object Mysql -Unique
    if (-not $clients) { throw 'No MySQL client and mysqldump pair found in Program Files.' }
    $serverVersion = $null
    foreach ($client in $clients) {
        $old = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $out = @(& $client.Mysql "--defaults-file=$OptionFile" '--protocol=TCP' "--host=$HostName" "--port=$Port" "--database=$Database" '--connect-timeout=8' '--batch' '--skip-column-names' '--raw' '--execute=SELECT VERSION()' 2>&1)
            $rc = $LASTEXITCODE
        } finally { $ErrorActionPreference = $old }
        if ($rc -eq 0) {
            $serverVersion = ($out | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^\d+\.\d+\.\d+' } | Select-Object -First 1)
            if ($serverVersion) { break }
        }
    }
    if (-not $serverVersion) { throw 'Database version probe failed. Check CMS credentials, connection and MySQL permissions.' }
    if ($serverVersion -match 'MariaDB') {
        $maria=@($clients | Where-Object {$_.Family -eq 'MariaDB'})
        if (-not $maria.Count) {throw 'MariaDB server detected but no MariaDB client/dump installed.'}
        foreach ($client in $maria) {
            $version=(& $client.Dump --version | Out-String)
            if ($LASTEXITCODE -eq 0 -and $version -match 'MariaDB') {return [pscustomobject]@{Version=$serverVersion;Series='MariaDB';Dump=$client.Dump;Mysql=$client.Mysql}}
        }
        throw 'No working MariaDB dump client.'
    }
    $seriesMatch = [regex]::Match($serverVersion,'^(5\.7|8\.0)\.\d+')
    if (-not $seriesMatch.Success) { throw "Unsupported database server version: $serverVersion" }
    $series = $seriesMatch.Groups[1].Value
    foreach ($client in ($clients | Where-Object {$_.Family -eq 'MySQL'})) {
        $version = (& $client.Dump --version | Out-String)
        if ($LASTEXITCODE -eq 0 -and $version -match ('\b(?:Ver|Distrib)\s+'+[regex]::Escape($series)+'\.\d+')) {
            return [pscustomobject]@{ Version=$serverVersion; Series=$series; Dump=$client.Dump; Mysql=$client.Mysql }
        }
    }
    throw "No matching mysqldump for MySQL $series."
}

# V4: application-specific database discovery, no execution of website code.
function Read-XmlSafe([string]$Path) {
    $settings = New-Object System.Xml.XmlReaderSettings
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $reader = [Xml.XmlReader]::Create($Path,$settings)
    try { $doc = New-Object Xml.XmlDocument; $doc.XmlResolver=$null; $doc.Load($reader); return ,$doc } catch {throw 'Invalid or unsupported XML configuration (redacted).'} finally { $reader.Dispose() }
}
function Read-Connection([string]$Value,[string]$Provider,[string]$Root) {
    if ([string]::IsNullOrWhiteSpace($Value)) {throw 'Missing connection string.'}
    $b = New-Object System.Data.Common.DbConnectionStringBuilder
    try { [System.Data.Common.DbConnectionStringBuilder].GetProperty('ConnectionString').SetValue($b,$Value,$null) } catch { throw 'Invalid connection string (redacted).' }
    if ($b.ContainsKey('ConnectionString')) {throw 'Unexpected nested ConnectionString key; explicit connection properties required.'}
    if ($Provider -match 'EntityClient' -or $b.ContainsKey('provider connection string')) {
        if (-not $b.ContainsKey('provider') -or -not $b.ContainsKey('provider connection string')) {throw 'Incomplete Entity Framework connection string.'}
        $innerProvider=[string]$b['provider'];if ($innerProvider -match 'EntityClient') {throw 'Nested EntityClient configuration unsupported.'}
        return Read-Connection ([string]$b['provider connection string']) $innerProvider $Root
    }
    # Inspect parsed values, not the entire string: a literal password can contain % or braces.
    foreach ($key in @($b.psbase.Keys)) {
        $v=[string]$b[$key]
        if ([string]$key -match '^(password|pwd)$') {
            if ($v -match '^(\$\{[^}]+\}|%[A-Za-z_][A-Za-z0-9_]*%|@Microsoft\.KeyVault.*)$') {throw 'Password is an unresolved whole-value placeholder (redacted).'}
            continue
        }
        if ($v -match '\|DataDirectory\|') {throw 'DataDirectory file-based connection requires explicit runtime path resolution.'}
        if ($v -match '\$\{|%[A-Za-z_][A-Za-z0-9_]*%|@Microsoft\.KeyVault') {throw 'Dynamic non-password connection value detected (redacted).'}
    }
    if (-not $Provider) {
        if ($b.ContainsKey('Data Source') -and [string]$b['Data Source'] -match '\.(sqlite3?|db|db3)$') {$Provider='SQLite'}
        elseif ($b.ContainsKey('Port') -or $b.ContainsKey('SslMode') -or $b.ContainsKey('AllowPublicKeyRetrieval')) {$Provider='MySql'}
        elseif ($b.ContainsKey('Integrated Security') -or $b.ContainsKey('Trusted_Connection') -or $b.ContainsKey('Initial Catalog') -or $b.ContainsKey('TrustServerCertificate') -or $b.ContainsKey('MultipleActiveResultSets') -or $b.ContainsKey('Encrypt')) {$Provider='SqlClient'}
        else {$Provider=Get-ProviderHint $Root;if (-not $Provider) {throw 'Ambiguous provider for .NET connection string; no unique provider could be inferred.'}}
    }
    if ($Provider -match 'sqlite') {
        $file = [string]$b['Data Source']; if ($file -match '\|DataDirectory\|') {throw 'SQLite DataDirectory runtime path requires explicit resolution.'}; if (-not $file -or $file -eq ':memory:' -or $file -match '^file:' -or ($b.ContainsKey('Mode') -and [string]$b['Mode'] -eq 'Memory')) { throw 'SQLite requires an explicit on-disk database path.' }
        if (-not [IO.Path]::IsPathRooted($file)) { $file=Join-Path $Root $file }
        $file=[IO.Path]::GetFullPath($file); Assert-NoReparsePath $file
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw 'SQLite file missing.' }
        return [pscustomobject]@{Engine='SQLite';Name=[IO.Path]::GetFileNameWithoutExtension($file);File=$file;Key=('sqlite|'+$file.ToLowerInvariant())}
    }
    if ($Provider -match 'mysql|maria') {
        if ($Provider -and $Provider -notmatch 'mysql|maria') { throw 'Unsupported database provider.' }
        $hostName=''; foreach ($k in @('Server','Host','Data Source')) { if ($b.ContainsKey($k)) {$hostName=[string]$b[$k];break} }
        $name=''; foreach ($k in @('Database','Initial Catalog')) { if ($b.ContainsKey($k)) {$name=[string]$b[$k];break} }
        $user=''; foreach ($k in @('User ID','Uid','User','Username')) { if ($b.ContainsKey($k)) {$user=[string]$b[$k];break} }
        $pass=''; foreach ($k in @('Password','Pwd')) { if ($b.ContainsKey($k)) {$pass=[string]$b[$k];break} }
        $port=3306; if ($b.ContainsKey('Port')) {if (-not [int]::TryParse([string]$b['Port'],[ref]$port)) {throw 'Invalid MySQL port (redacted).'}}
        if ($hostName -eq 'localhost') {$hostName='127.0.0.1'}
        if ($hostName -notmatch '^[A-Za-z0-9._-]+$' -or $name -notmatch '^[A-Za-z0-9_-]+$' -or -not $user -or $port -lt 1 -or $port -gt 65535) {throw 'Unsupported MySQL connection settings.'}
        # Do not silently drop custom TLS requirements.
        foreach ($k in $b.psbase.Keys) { if ([string]$k -match 'ssl|tls|certificate') { throw 'Custom MySQL TLS settings require a dedicated backup configuration.' } }
        return [pscustomobject]@{Engine='MySQL';Name=$name;Host=$hostName;Port=$port;User=$user;Password=$pass;Key=('mysql|'+$hostName.ToLowerInvariant()+'|'+$port+'|'+$name)}
    }
    if ($Provider -notmatch 'SqlClient') { throw 'Unsupported database provider.' }
    # Windows PowerShell uses System.Data.SqlClient. Translate only equivalent settings.
    # Never load DLLs from the website or discard authentication/TLS requirements.
    if ($b.ContainsKey('Encrypt')) {
        switch -Regex ([string]$b['Encrypt']) {
            '^Mandatory$' {$b['Encrypt']='True';break}
            '^Optional$' {$b['Encrypt']='False';break}
            '^Strict$' {throw 'Encrypt=Strict requires a trusted modern SQL client; no downgrade performed.'}
        }
    }
    if (-not $b.ContainsKey('Encrypt')) { $b['Encrypt']='True' }
    if ($b.ContainsKey('Command Timeout')) {
        # Backup commands set their own CommandTimeout explicitly.
        $null=$b.Remove('Command Timeout')
    }
    if ($b.ContainsKey('AttachDBFilename') -or $b.ContainsKey('AttachDBFileName')) {throw 'Attached SQL database files (including DataDirectory/LocalDB) require a separate backup strategy.'}
    try { $sql = New-Object System.Data.SqlClient.SqlConnectionStringBuilder; [System.Data.SqlClient.SqlConnectionStringBuilder].GetProperty('ConnectionString').SetValue($sql,$b.psbase.ConnectionString,$null) } catch {
        $badKeys=@(foreach ($key in $b.psbase.Keys) {
            try {
                $probe=New-Object System.Data.SqlClient.SqlConnectionStringBuilder
                $keyword=[string]$key; $probe[$keyword]=$b[$key]
            } catch {
                # Only expose recognized keyword names; malformed keys may contain secrets.
                if ([string]$key -match '^(Authentication|Encrypt|TrustServerCertificate|HostNameInCertificate|ServerCertificate|ApplicationIntent|Application Name|Connect Timeout|Connection Timeout|ConnectRetryCount|ConnectRetryInterval|MultipleActiveResultSets|MultiSubnetFailover|Pooling|Pool Blocking Period|Column Encryption Setting|Command Timeout|Data Source|Server|Initial Catalog|Database|User ID|Password|Pwd|Integrated Security|Trusted_Connection|Persist Security Info|Network Library|Packet Size|Workstation ID|Failover Partner|Context Connection|Enlist|Max Pool Size|Min Pool Size|Load Balance Timeout|TransparentNetworkIPResolution|IPAddressPreference|Server SPN|Failover Partner SPN|ApplicationIntent|Transaction Binding|Type System Version|Current Language|Replication|User Instance|UID|Addr|Address|Network Address|Timeout|Connection Lifetime)$') { [string]$key } else {'[unrecognized keyword]'}
            }
        })
        if ($badKeys.Count) {throw ('SQL client rejected option(s): '+(($badKeys | Sort-Object -Unique) -join ', ')+' (values redacted).')}
        throw 'SQL Server connection string options are incompatible in combination (redacted).'
    }
    if (-not $sql.psbase.DataSource -or -not $sql.psbase.InitialCatalog -or $sql.psbase.AttachDBFilename -or $sql.psbase.UserInstance) { throw 'SQL Server requires explicit server and database; attached files are unsupported.' }
    if ($sql.psbase.DataSource -match '^\(localdb\)' -or $sql.psbase.DataSource -match '^np:') {throw 'LocalDB and explicit named-pipe targets are unsupported.'}
    if ($sql.psbase.InitialCatalog -match '[\x00-\x1f]') {throw 'Invalid SQL database name.'}
    if ($sql.psbase.InitialCatalog -in @('master','model','msdb','tempdb')) { throw 'System database is not a website backup target.' }
    $sql['Persist Security Info']=$false; $sql['Connect Timeout']=15
    return [pscustomobject]@{Engine='SQLServer';Name=$sql.psbase.InitialCatalog;Server=$sql.psbase.DataSource;IntegratedSecurity=$sql.psbase.IntegratedSecurity;RequiresLocalSharedMemory=$false;Connection=$sql.psbase.ConnectionString;Key=('sqlserver|'+$sql.psbase.DataSource.ToLowerInvariant()+'|'+$sql.psbase.InitialCatalog)}
}
function Get-ProviderHint([string]$Root) {
    $hints=New-Object 'System.Collections.Generic.List[string]'
    foreach ($dir in @($Root,(Join-Path $Root 'bin'))) {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {continue}
        $names=@(Get-ChildItem -LiteralPath $dir -File -Force | Select-Object -ExpandProperty Name)
        $text=$names -join "`n"
        foreach ($deps in (Get-ChildItem -LiteralPath $dir -Filter '*.deps.json' -File -ErrorAction SilentlyContinue)) {if ($deps.Length -lt 20MB) {$text+="`n"+[IO.File]::ReadAllText($deps.FullName)}}
        if ($text -match 'Microsoft\.Data\.SqlClient\.dll|System\.Data\.SqlClient\.dll|EntityFrameworkCore\.SqlServer\.dll|EntityFramework\.SqlServer\.dll') {$hints.Add('SqlClient')}
        if ($text -match 'MySqlConnector\.dll|MySql\.Data\.dll|Pomelo\.EntityFrameworkCore\.MySql\.dll') {$hints.Add('MySql')}
        if ($text -match 'Microsoft\.Data\.Sqlite\.dll|System\.Data\.SQLite\.dll|EntityFrameworkCore\.Sqlite\.dll') {$hints.Add('SQLite')}
    }
    $unique=@($hints | Sort-Object -Unique);if ($unique.Count -eq 1) {return $unique[0]}
}
function Get-ApplicationPlan($Resolved,$Manager) {
    $root=$Resolved.Physical
    $cms=@(Read-CmsDatabase $root)
    if ($cms.Count) {
        $unique=New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
        foreach ($db in $cms) {
            $key='mysql|'+$db.Host.ToLowerInvariant()+'|'+$db.Port+'|'+$db.Name
            if (-not $unique.ContainsKey($key)) { $db | Add-Member NoteProperty Key $key; $unique.Add($key,$db) }
        }
        return [pscustomobject]@{Platform=$cms[0].Platform;Databases=@($unique.Values | Sort-Object Name)}
    }
    $web=Join-Path $root 'web.config'; $json=Join-Path $root 'appsettings.json'
    $connections=@{}; $webOverrides=@{}; $platform='Unknown'; $environment='Production'; $doc=$null
    if (Test-Path -LiteralPath $web -PathType Leaf) {
        $doc=Read-XmlSafe $web
        $core=$doc.SelectSingleNode('//aspNetCore')
        if ($core) {
            $platform='ASP.NET Core'
            foreach ($v in $core.SelectNodes('./environmentVariables/environmentVariable')) {
                $vn=$v.GetAttribute('name');$vv=$v.GetAttribute('value')
                if ($vn -in @('ASPNETCORE_ENVIRONMENT','DOTNET_ENVIRONMENT')) { $environment=$vv }
                if ($vn -match '^(ConnectionStrings__|ConnectionStrings:|SQLCONNSTR_|SQLAZURECONNSTR_|MYSQLCONNSTR_|CUSTOMCONNSTR_)(.+)$') {
                    $prefix=$Matches[1];$key=$Matches[2]
                    if ($key -match '__|:' -or -not $key) {throw 'Nested environment connection string key requires review.'}
                    $hint=switch -Regex ($prefix) {'^SQL' {'SqlClient';break} '^MYSQL' {'MySql';break} default {''}}
                    if ($webOverrides.ContainsKey($key)) {throw 'Multiple web.config environment overrides for one connection name.'}
                    $webOverrides[$key]=@{Value=$vv;Provider=$hint}
                }
            }
        } elseif ($doc.SelectSingleNode('/configuration/system.web')) { $platform='ASP.NET Framework' }
        if ($doc.SelectSingleNode('/configuration/location/connectionStrings')) {throw 'Location-scoped connectionStrings require manual review.'}
        $section=$doc.SelectSingleNode('/configuration/connectionStrings')
        if ($section) {
            if ($platform -eq 'Unknown') {$platform='ASP.NET Framework'}
            if ($section.GetAttribute('configProtectionProvider') -or $section.SelectSingleNode('./EncryptedData')) {throw 'Encrypted connection strings require explicit configuration.'}
            if ($section.GetAttribute('configSource')) {
                $external=[IO.Path]::GetFullPath((Join-Path $root ($section.GetAttribute('configSource'))))
                if (-not $external.StartsWith($root.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase)) {throw 'External connection string file outside website.'}
                Assert-NoReparsePath $external; $externalDoc=Read-XmlSafe $external; $section=$externalDoc.DocumentElement
                if ($section.LocalName -ne 'connectionStrings' -or $section.GetAttribute('configProtectionProvider') -or $section.SelectSingleNode('./EncryptedData')) {throw 'Unsupported external connectionStrings configuration.'}
            }
            foreach ($node in $section.ChildNodes) {
                if ($node.NodeType -ne 'Element') {continue}
                switch ($node.LocalName) {
                    'clear' {$connections.Clear()}
                    'remove' {$connections.Remove([string]$node.name)}
                    'add' {
                        $provider=$node.GetAttribute('providerName')
                        if (-not $provider -and $platform -eq 'ASP.NET Framework') {$provider=Get-ProviderHint $root;if (-not $provider) {$provider='System.Data.SqlClient'}}
                        $connectionName=$node.GetAttribute('name')
                        if (-not $connectionName) {throw 'Connection string name missing.'}
                        $connections[$connectionName]=@{Value=$node.GetAttribute('connectionString');Provider=$provider}
                    }
                    default {throw 'Unsupported connectionStrings configuration.'}
                }
            }
        }
    }
    if ((Test-Path -LiteralPath $json) -or $platform -eq 'ASP.NET Core') {
        $platform='ASP.NET Core'
        if ($environment -notmatch '^[A-Za-z0-9_-]+$') {throw 'Invalid ASP.NET environment name.'}
        $pool=$Manager.ApplicationPools[$Resolved.Pool]
        if ($pool) {
            try { $vars=$pool.GetCollection('environmentVariables') } catch { $vars=@() }
            foreach ($v in $vars) {
                $n=[string]$v['name']; if ($n -match '^(ConnectionStrings__|ConnectionStrings:|SQLCONNSTR_|SQLAZURECONNSTR_|MYSQLCONNSTR_|CUSTOMCONNSTR_|ASPNETCORE_ENVIRONMENT|DOTNET_ENVIRONMENT)') {throw 'Application pool environment override detected.'}
            }
        }
        foreach ($n in [Environment]::GetEnvironmentVariables('Machine').Keys) { if ([string]$n -match '^(ConnectionStrings__|ConnectionStrings:|SQLCONNSTR_|SQLAZURECONNSTR_|MYSQLCONNSTR_|CUSTOMCONNSTR_|ASPNETCORE_ENVIRONMENT|DOTNET_ENVIRONMENT)') {throw 'Machine environment override detected; review application configuration.'} }
        foreach ($f in @($json,(Join-Path $root "appsettings.$environment.json"))) {
            if (Test-Path -LiteralPath $f -PathType Leaf) {
                try {$j=Get-Content -LiteralPath $f -Raw | ConvertFrom-Json} catch {throw 'Invalid or unsupported appsettings JSON (redacted).'}
                if ($j.ConnectionStrings) {foreach ($prop in $j.ConnectionStrings.PSObject.Properties) {$connections[$prop.Name]=@{Value=[string]$prop.Value;Provider=''}}}
            }
        }
    }
    foreach ($key in $webOverrides.Keys) {$connections[$key]=$webOverrides[$key]}
    $issues=New-Object 'System.Collections.Generic.List[string]'
    $dbs=@(foreach ($entry in ($connections.GetEnumerator() | Sort-Object Key)) {
        $safeName=([string]$entry.Key -replace '[^a-zA-Z0-9._-]','_')
        try {Read-Connection $entry.Value.Value $entry.Value.Provider $root}
        catch {$issues.Add("Connection '$safeName': $($_.Exception.Message)")}
    })
    $unique=New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    foreach ($db in $dbs) {if (-not $unique.ContainsKey($db.Key)) {$unique.Add($db.Key,$db)}}
    $dbs=@($unique.Values | Sort-Object Engine,Name)
    if ($issues.Count) {return [pscustomobject]@{Platform=$platform;Databases=$dbs;Issues=@($issues.ToArray())}}
    if ($dbs.Count) {return [pscustomobject]@{Platform=$platform;Databases=$dbs}}
    if ($platform -ne 'Unknown') {
        return [pscustomobject]@{Platform=$platform;Databases=@();Issues=@('No explicit database connection found in the .NET configuration.')}
    }
    $dynamic=@(Get-ChildItem -LiteralPath $root -Recurse -File -Force | Where-Object {$_.Extension -in @('.php','.aspx','.ashx','.asmx','.asp','.dll','.cshtml','.db','.sqlite','.sqlite3','.mdf','.accdb','.mdb')} | Select-Object -First 1)
    if ($dynamic.Count) {
        return [pscustomobject]@{Platform='Unknown';Databases=@();Issues=@('Unrecognized dynamic application; database coverage cannot be inferred.')}
    }
    $isProxy=$false
    if ($doc) {foreach ($a in $doc.SelectNodes('//rewrite/rules/rule/action[@type="Rewrite"]')) {if ($a.GetAttribute('url') -match '^https?://') {$isProxy=$true}}}
    if (-not $isProxy) {
        try {
            $urlPath='/'+$Resolved.SubPath
            $rules=$Manager.GetWebConfiguration($Resolved.Site,$urlPath).GetSection('system.webServer/rewrite/rules').GetCollection()
            foreach ($rule in $rules) {if ([string](($rule.GetChildElement('action'))['url']) -match '^https?://') {$isProxy=$true}}
        } catch { }
    }
    if ($isProxy) {return [pscustomobject]@{Platform='ReverseProxy';Databases=@()}}
    return [pscustomobject]@{Platform='Static';Databases=@()}

}
function Get-SiteBackupPlan($Resolved,$Manager,[string]$Mode,[switch]$DiscoveryOnly) {
    if ($Mode -eq 'IISOnly') { return [pscustomobject]@{Platform='Explicit IIS only';Databases=@()} }
    if ($Mode -eq 'FilesOnly') {
        # The explicit files-only mode must not read database configuration.
        $root=$Resolved.Physical
        $platform=if ((Test-Path -LiteralPath (Join-Path $root 'wp-config.php')) -and (Test-Path -LiteralPath (Join-Path $root 'wp-includes') -PathType Container)) {'WordPress'}
            elseif ((Test-Path -LiteralPath (Join-Path $root 'configuration.php')) -and (Test-Path -LiteralPath (Join-Path $root 'administrator') -PathType Container)) {'Joomla'}
            else {'Explicit files only'}
        return [pscustomobject]@{Platform=$platform;Databases=@()}
    }
    try { $plan=Get-ApplicationPlan $Resolved $Manager }
    catch {
        if ($Mode -ne 'Full' -or $DiscoveryOnly) { throw }
        # Catch discovery errors only. Do not mask failures reading/archiving source files,
        # exporting IIS, dumping a resolved database, or publishing the backup.
        # Avoid putting unexpected parser/file errors (which may contain secrets) in reports.
        $plan=[pscustomobject]@{Platform='Unresolved';Databases=@();Issues=@('Database configuration could not be resolved. Run -Discover for details.')}
    }
    if ($plan.Issues -and ($Mode -ne 'Full' -or $DiscoveryOnly)) { throw ($plan.Issues -join ' | ') }
    if ($Mode -eq 'DatabaseOnly' -and -not @($plan.Databases).Count) { throw 'No explicit database found for DatabaseOnly mode.' }
    return $plan
}

function Set-ExplicitLocalSqlExclusions($Plan,[string[]]$ExcludedNames,[switch]$CatalogConfirmed) {
    $names=if ($CatalogConfirmed) { @($ExcludedNames) } else { @($ExcludedNames | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() }) }
    if (-not @($names).Count -or (-not $CatalogConfirmed -and @($names | Where-Object {$_ -notmatch '^[A-Za-z0-9][A-Za-z0-9._ -]{0,127}
        throw 'Supply exact, nonempty database names without wildcards for -ExcludeLocalSqlDatabase.'
    }
    $excluded=New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($name in $names) {
        $matches=@($Plan.Databases | Where-Object { $_.Engine -eq 'SQLServer' -and $_.RequiresLocalSharedMemory -and $_.Name -ceq $name })
        if (($matches.Count -eq 0 -or (-not $CatalogConfirmed -and $matches.Count -ne 1)) -or -not $excluded.Add($name)) {
            throw 'Each excluded name must uniquely match one discovered local SQL Server database.'
        }
    }
    $remaining=@($Plan.Databases | Where-Object {
        $_.Engine -ne 'SQLServer' -or -not $_.RequiresLocalSharedMemory -or -not $excluded.Contains($_.Name)
    })
    if (-not @($remaining | Where-Object {$_.Engine -eq 'SQLServer' -and $_.RequiresLocalSharedMemory}).Count) {
        throw 'At least one discovered local SQL Server database must remain.'
    }
    $Plan.Databases=$remaining
    $prefix=if ($CatalogConfirmed) {'Not present in the local SQL Server catalog: '} else {'Explicitly excluded SQL Server databases for this run: '}
    $warning=$prefix+($names -join ', ')+'.'
    $issues=@($Plan.Issues | Where-Object {$_}) + @($warning)
    $Plan | Add-Member -NotePropertyName Issues -NotePropertyValue $issues -Force
}

function Get-DatabaseCoverageWarning($Plan) {
    if (-not $Plan.Issues) { return }
    $coverage=if (@($Plan.Databases).Count) {'Only the resolved databases are included.'}
        else {'No database was resolved; only website files and IIS configuration are included.'}
    return ($coverage+' '+($Plan.Issues -join ' | '))
}

function Get-SiteResultStatus([string]$Mode,$Plan,[switch]$PlanOnly) {
    $partial=$Mode -eq 'Full' -and [bool]$Plan.Issues
    if ($PlanOnly) {
        if ($partial) { return 'PLAN_WITH_WARNINGS' }
        return 'PLAN'
    }
    if ($partial) { return 'PARTIAL' }
    return Get-ModeStatus $Mode
}

function Invoke-Checked([string]$Exe,[string[]]$Arguments) {
    $old=$ErrorActionPreference
    try {$ErrorActionPreference='Continue'; $output=@(& $Exe @Arguments 2>&1); $rc=$LASTEXITCODE} finally {$ErrorActionPreference=$old}
    if ($rc -ne 0) {
        $safeCode=[regex]::Match(($output -join "`n"),'(?i)(?:Got error:|ERROR)\s+(\d{3,5})')
        $detail=if ($safeCode.Success) {'; database error '+$safeCode.Groups[1].Value} else {''}
        throw "Native command failed: $([IO.Path]::GetFileName($Exe)) (exit $rc)$detail; output suppressed to protect credentials."
    }
    return ,$output
}
function New-MySqlDump($Db,[string]$Stage,[string]$File) {
    $opt=Join-Path $Stage ([guid]::NewGuid().ToString('N')+'.cnf')
    $text="[client]`nprotocol=tcp`n"+'host='+(Quote-MySqlOption $Db.Host)+"`nport=$($Db.Port)`n"+'user='+(Quote-MySqlOption $Db.User)+"`n"+'password='+(Quote-MySqlOption $Db.Password)+"`n"
    [IO.File]::WriteAllText($opt,$text,$Utf8);$text=$null
    try {
        $client=Find-MySqlClient $opt $Db.Name $Db.Host $Db.Port
        $args=@("--defaults-file=$opt",'--protocol=TCP','--default-character-set=utf8mb4','--lock-tables','--quick','--hex-blob','--triggers','--routines','--events','--comments','--dump-date')
        if ($client.Series -ne 'MariaDB') {$args+=@('--no-tablespaces','--set-gtid-purged=OFF');if ($client.Series -eq '8.0') {$args+='--column-statistics=0'}}
        $size=Invoke-Checked $client.Mysql @("--defaults-file=$opt",'--protocol=TCP',"--database=$($Db.Name)",'--batch','--skip-column-names','--raw','--execute=SELECT COALESCE(SUM(DATA_LENGTH+INDEX_LENGTH),0) FROM information_schema.TABLES WHERE TABLE_SCHEMA=DATABASE()')
        $estimate=@($size | ForEach-Object {[string]$_} | Where-Object {$_ -match '^\d+$'}) | Select-Object -First 1
        if (-not $estimate) {throw 'Database size probe failed.'}
        Assert-FreeBytes $Stage (($MinFreeSpaceGB * 1GB)+5*[long]$estimate)
        Write-Host "Database server: $($client.Version) | dump: $($client.Dump)"

        $args+=@('--databases',$Db.Name,"--result-file=$File")
        $null=Invoke-Checked $client.Dump $args
        if (-not ((Get-Content -LiteralPath $File -Tail 10) -match 'Dump completed on')) {throw 'Database dump completion marker missing.'}
        $engine=if ($client.Series -eq 'MariaDB') {'MariaDB'} else {'MySQL'}
        return [pscustomobject]@{Engine=$engine;Version=$client.Version}
    } finally {Remove-Item -LiteralPath $opt -Force -ErrorAction SilentlyContinue}
}
function Set-LocalSqlWindowsAuth($Plan,[string]$ComputerName) {
    if ($ComputerName -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,62}$') { throw 'Local computer name is invalid.' }
    $targets=@($Plan.Databases | Where-Object {$_.Engine -eq 'SQLServer'})
    if (-not $targets.Count) { throw 'No SQL Server database was discovered for -LocalSqlWindowsAuth.' }

    # Validate every target before changing any connection. The explicit local mode never redirects a remote or named instance.
    foreach ($db in $targets) {
        if ($db.Server -notin @('.','(local)','localhost',$ComputerName)) {
            throw "Database [$($db.Name)]: -LocalSqlWindowsAuth supports only discovered local default-instance aliases."
        }
        $original=New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        [System.Data.SqlClient.SqlConnectionStringBuilder].GetProperty('ConnectionString').SetValue($original,$db.Connection,$null)
        if ($original.psbase.FailoverPartner) {
            throw "Database [$($db.Name)]: -LocalSqlWindowsAuth does not support a configured SQL failover partner."
        }
    }

    foreach ($db in $targets) {
        # Construct a new connection without copying the site's SQL login, password, failover or client protocol options.
        $builder=New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $builder['Data Source']='lpc:'+$ComputerName
        $builder['Initial Catalog']=$db.Name
        $builder['Integrated Security']=$true
        $builder['Encrypt']=$false # This connection is forced to local IPC; no TCP fallback.
        $builder['TrustServerCertificate']=$false
        $builder['Persist Security Info']=$false
        $builder['Connect Timeout']=15
        $db.Server=$builder.psbase.DataSource
        $db.Connection=$builder.psbase.ConnectionString
        $db.IntegratedSecurity=$true
        $db.Key='sqlserver-local-windows|'+$ComputerName.ToLowerInvariant()+'|'+$db.Name
        $db.RequiresLocalSharedMemory=$true
    }
}

function Get-SqlConnectionFailure([Exception]$Exception) {
    # Never emit the provider message, login name, or connection string.
    $codes = New-Object 'System.Collections.Generic.List[int]'
    for ($cause=$Exception; $null -ne $cause; $cause=$cause.InnerException) {
        if ($cause -is [System.Data.SqlClient.SqlException]) {
            foreach ($errorItem in $cause.Errors) { $codes.Add($errorItem.Number) }
        } elseif ($cause -is [System.ComponentModel.Win32Exception]) {
            $codes.Add($cause.NativeErrorCode)
        }
    }
    $numbers = @($codes | Select-Object -Unique)
    $knownTls = @(-2146893019,-2146893022,-2146762487,-2146762481,-2146762495)
    $hint = if (@($numbers | Where-Object {$_ -in $knownTls}).Count) {
        'TLS certificate validation failed; check the SQL certificate trust chain and the server name in the connection settings.'
    } elseif (4060 -in $numbers -or 4064 -in $numbers -or 916 -in $numbers) {
        'Database unavailable or inaccessible to this login; check database state and user mapping.'
    } elseif (18456 -in $numbers -or 18452 -in $numbers -or 18470 -in $numbers) {
        'Login rejected; check the configured SQL login or the Windows account running the script.'
    } elseif (-2 -in $numbers) {
        'Connection timed out; check the configured SQL instance and service.'
    } elseif (@($numbers | Where-Object {$_ -in @(2,26,40,53,67,10060,10061,11001)}).Count) {
        'SQL instance could not be reached; check the instance name and SQL Server service.'
    } else {
        'Check the SQL Server error log for this connection attempt.'
    }
    $detail = if ($numbers.Count) { ' [code(s): ' + ($numbers -join ', ') + ']' } else { '' }
    return "SQL Server connection failed$detail. $hint"
}

function Open-SqlBackupConnection($Db) {
    $cn=New-Object System.Data.SqlClient.SqlConnection
    try {
        $cn.ConnectionString=$Db.Connection
        try { $cn.Open() } catch {
            $mode = if ($Db.IntegratedSecurity) {'Windows authentication'} else {'SQL authentication'}
            $problem = Get-SqlConnectionFailure $_.Exception
            throw "Database [$($Db.Name)] ($mode): $problem"
        }
        return $cn
    } catch { $cn.Dispose(); throw }
}

function Get-SqlBackupConnectionIdentity($Connection,$Db) {
    $query=$Connection.CreateCommand()
    try {
        $query.CommandTimeout=30
        $query.CommandText="SELECT CAST(SERVERPROPERTY('MachineName') AS nvarchar(128)), DB_NAME(), COALESCE(CAST(SERVERPROPERTY('InstanceName') AS nvarchar(128)), ''), CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128)), COALESCE(CAST(CONNECTIONPROPERTY('net_transport') AS nvarchar(40)), '')"
        $reader=$query.ExecuteReader()
        try {
            if (-not $reader.Read()) {throw 'SQL Server identity unavailable.'}
            $machine=$reader.GetString(0);$actual=$reader.GetString(1);$instance=$reader.GetString(2);$version=$reader.GetString(3);$transport=$reader.GetString(4)
        } finally {$reader.Dispose()}
    } catch {throw "Database [$($Db.Name)]: SQL Server identity query failed (redacted)."}
    finally {$query.Dispose()}
    if ($machine -ine $env:COMPUTERNAME -or $actual -ne $Db.Name) {throw 'Only local SQL Server instances with matching database are supported; remote SQL backup needs a server-side destination.'}
    if ($Db.RequiresLocalSharedMemory -and ($transport -ne 'Shared memory' -or $instance)) {
        throw 'Local mode requires Shared Memory on the default instance; backup refused.'
    }
    return [pscustomobject]@{Instance=$instance;Version=$version}
}

function Get-AuthoritativeLocalSqlCatalog($Target) {
    $b=New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    [System.Data.SqlClient.SqlConnectionStringBuilder].GetProperty('ConnectionString').SetValue($b,$Target.Connection,$null)
    $b['Initial Catalog']='master'
    $db=[pscustomobject]@{Name='master';Connection=$b.psbase.ConnectionString;IntegratedSecurity=$true;RequiresLocalSharedMemory=$true}
    $connection=Open-SqlBackupConnection $db
    try {
        $null=Get-SqlBackupConnectionIdentity $connection $db
        $query=$connection.CreateCommand()
        try {
            # Offline catalogs can be invisible without a permission that guarantees visibility.
            $query.CommandText="SELECT CASE WHEN IS_SRVROLEMEMBER(N'sysadmin')=1 OR HAS_PERMS_BY_NAME(NULL,NULL,'ALTER ANY DATABASE')=1 OR HAS_PERMS_BY_NAME(DB_NAME(),'DATABASE','CREATE DATABASE')=1 THEN 1 ELSE 0 END"
            if ([int]$query.ExecuteScalar() -ne 1) { return }
            $query.CommandText='SELECT name FROM sys.databases'
            $reader=$query.ExecuteReader()
            try {
                $names=New-Object 'System.Collections.Generic.List[string]'
                while ($reader.Read()) { $names.Add($reader.GetString(0)) }
            } finally { $reader.Dispose() }
            return [pscustomobject]@{Names=$names.ToArray()}
        } finally { $query.Dispose() }
    } finally { $connection.Dispose() }
}

function Set-LocalSqlCatalogCoverage($Plan) {
    $targets=@($Plan.Databases | Where-Object {$_.Engine -eq 'SQLServer' -and $_.RequiresLocalSharedMemory})
    if (-not $targets.Count) { return }
    # Keep normal backup/login diagnostics if master cannot be consulted. Never infer absence from an open failure.
    try { $catalog=Get-AuthoritativeLocalSqlCatalog $targets[0] } catch { return }
    if ($null -eq $catalog) { return }
    $missing=@($targets | Where-Object {$_.Name -notin $catalog.Names} | Select-Object -ExpandProperty Name -Unique)
    if (-not $missing.Count) { return }
    if ($missing.Count -eq $targets.Count) {
        # Full can still save website files and IIS when all discovered local SQL catalogs are absent.
        $Plan.Databases=@($Plan.Databases | Where-Object {$_.Engine -ne 'SQLServer' -or -not $_.RequiresLocalSharedMemory})
        $issues=@($Plan.Issues | Where-Object {$_}) + @('Not present in the local SQL Server catalog: '+($missing -join ', ')+'.')
        $Plan | Add-Member -NotePropertyName Issues -NotePropertyValue $issues -Force
        return
    }
    Set-ExplicitLocalSqlExclusions $Plan $missing -CatalogConfirmed
}

function Test-SiteSqlConnections($Plan) {
    $targets=@($Plan.Databases | Where-Object {$_.Engine -eq 'SQLServer'})
    if (-not $targets.Count) {throw 'No SQL Server database was discovered for this target.'}
    foreach ($db in $targets) {
        try {
            $connection=Open-SqlBackupConnection $db
            try { $null=Get-SqlBackupConnectionIdentity $connection $db }
            finally {$connection.Dispose()}
            [pscustomobject]@{Database=$db.Name;Status='CONNECTED';Reason=''}
        } catch {
            [pscustomobject]@{Database=$db.Name;Status='FAILED';Reason=$_.Exception.Message}
        }
    }
}

function New-SqlServerBackup($Db,[string]$File) {
    $cn=Open-SqlBackupConnection $Db
    try {
        $identity=Get-SqlBackupConnectionIdentity $cn $Db
        $instance=$identity.Instance; $version=$identity.Version
        $cmd=$cn.CreateCommand()
        $serviceName=if ($instance) {'MSSQL$'+$instance} else {'MSSQLSERVER'}
        $service=Get-Service -Name $serviceName -ErrorAction Stop
        if ($service.Status -ne 'Running') {throw 'Local SQL Server service is not running.'}
        # Grant only the SQL service SID on the private, new, per-database directory.
        $sqlDir=Split-Path $File -Parent
        $sid=(New-Object Security.Principal.NTAccount('NT SERVICE',$serviceName)).Translate([Security.Principal.SecurityIdentifier])
        $acl=Get-Acl -LiteralPath $sqlDir
        $rule=New-Object Security.AccessControl.FileSystemAccessRule($sid,'Modify','ContainerInherit,ObjectInherit','None','Allow')
        $acl.AddAccessRule($rule);Set-Acl -LiteralPath $sqlDir -AclObject $acl
        $cmd.CommandText='SELECT CAST(SUM(CAST(size AS bigint)) AS bigint)*8192 FROM sys.database_files'
        $allocated=[long]$cmd.ExecuteScalar();Assert-FreeBytes $sqlDir (($MinFreeSpaceGB * 1GB)+3*$allocated)
        if (Test-Path -LiteralPath $File) {throw 'SQL backup target already exists.'}
        $quoted='['+$Db.Name.Replace(']',']]')+']'
        $cmd.CommandTimeout=7200
        $cmd.CommandText="BACKUP DATABASE $quoted TO DISK = @path WITH COPY_ONLY, CHECKSUM"
        $null=$cmd.Parameters.Add('@path',[Data.SqlDbType]::NVarChar,4000);$cmd.Parameters['@path'].Value=$File
        try {$null=$cmd.ExecuteNonQuery()} catch {throw "Database [$($Db.Name)]: SQL BACKUP failed (redacted). SQL Server login or service SID permissions may be insufficient."}
        $cmd.CommandText='RESTORE VERIFYONLY FROM DISK = @path WITH CHECKSUM'
        try {$null=$cmd.ExecuteNonQuery()} catch {throw "Database [$($Db.Name)]: SQL RESTORE VERIFYONLY failed (redacted); review SQL permissions and backup integrity."}
        return [pscustomobject]@{Engine='SQLServer';Version=$version}
    } finally {$cn.Dispose()}
}
function New-SqliteBackup($Db,[string]$File) {
    $sqlite=@(foreach ($folder in $ProgramFolders) {foreach ($sub in @('SQLite','sqlite-tools','SQLite3')) {$candidate=Join-Path $folder ($sub+'\sqlite3.exe');if (Test-Path -LiteralPath $candidate -PathType Leaf) {$candidate}}}) | Select-Object -First 1
    if (-not $sqlite) {throw 'sqlite3.exe not found in standard Program Files SQLite folders.'}
    Assert-FreeBytes $File (($MinFreeSpaceGB * 1GB)+3*(Get-Item -LiteralPath $Db.File).Length)
    $path=$File.Replace('\','/')
    if ($path.Contains("'") -or $path.Contains('"')) {throw 'Invalid SQLite destination.'}
    $null=Invoke-Checked $sqlite @('-batch','-readonly','-cmd','.timeout 10000',$Db.File,(".backup '"+$path+"'"))
    $out=Invoke-Checked $sqlite @('-batch','-readonly',$File,'PRAGMA integrity_check;')
    if (($out -join "`n").Trim() -ne 'ok') {throw 'SQLite integrity check failed.'}
    return [pscustomobject]@{Engine='SQLite';Version=''}
}
function Assert-FreeBytes([string]$Path,[long]$Minimum) {
    $device=[IO.Path]::GetPathRoot($Path).Substring(0,2)
    $drive=Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='"+$device+"'")
    if (-not $drive -or $drive.FreeSpace -lt $Minimum) {throw 'Insufficient free space on backup drive.'}
}
function Get-CmsFileCoverageNote([string]$Platform) {
    switch ($Platform) {
        'Drupal' { 'Drupal: files are limited to the resolved IIS physical root. Back up any external Composer vendor files, private uploads, and config-sync directory separately.' }
        'OpenCart' { 'OpenCart: files are limited to the resolved IIS physical root. Back up any external storage or separately mapped admin files separately.' }
    }
}
function Test-WebsiteArchive([string]$Archive,$Resolved,$Plan,[string]$Stage) {
    $required=@(switch ($Plan.Platform) {'WordPress' {'wp-config.php';'wp-includes\version.php'} 'Joomla' {'configuration.php';'administrator\index.php'} 'Drupal' {'sites\default\settings.php'} 'OpenCart' {
        'config.php'; if (Test-Path -LiteralPath (Join-Path $Resolved.Physical 'admin/config.php') -PathType Leaf) {'admin\config.php'}
    } 'Magento 2' {'app\etc\env.php'}})
    foreach ($name in @('web.config','.htaccess','.user.ini','appsettings.json','appsettings.Production.json')) {if (Test-Path -LiteralPath (Join-Path $Resolved.Physical $name) -PathType Leaf) {$required+=$name}}
    if ($required.Count) {
        $folder=Join-Path $Stage 'website-verify';New-Item -ItemType Directory -Path $folder | Out-Null
        foreach ($name in ($required | Select-Object -Unique)) {
            Push-Location -LiteralPath $folder
            try {$null=Invoke-Checked $rar @('x','-cfg-','-p-','-y','-idq',$Archive,$name)} finally {Pop-Location}
            $extracted=Join-Path $folder $name;$source=Join-Path $Resolved.Physical $name
            if (-not (Test-Path -LiteralPath $extracted -PathType Leaf)) {throw "Required archive file missing: $name"}
            if ((Get-FileHash -LiteralPath $extracted).Hash -ne (Get-FileHash -LiteralPath $source).Hash) {throw "Required file changed during backup: $name"}
        }
        Remove-Item -LiteralPath $folder -Recurse -Force
    }
}
function New-Rar([string]$Archive,[string]$Source,[string]$Mask,[switch]$Recurse) {
    $args=@('a','-cfg-','-ma5',"-m$CompressionLevel","-rr${RecoveryPercent}p",'-ep1','-p-','-y','-idq')
    if ($Recurse) {$args+='-r'}
    Push-Location -LiteralPath $Source
    try {$null=Invoke-Checked $rar ($args+@($Archive,$Mask))} finally {Pop-Location}
    $null=Invoke-Checked $rar @('t','-cfg-','-p-','-y','-idq',$Archive)
}
function Export-IISMetadata($Resolved,[string]$Stage) {
    $appcmd=Join-Path $env:windir 'System32\inetsrv\appcmd.exe'
    $dir=Join-Path $Stage 'IIS';New-Item -ItemType Directory -Path $dir | Out-Null
    $siteXml=Invoke-Checked $appcmd @('list','site',$Resolved.Site,'/config','/xml')
    [IO.File]::WriteAllLines((Join-Path $dir 'site.xml'),[string[]]$siteXml,$Utf8)
    $poolXml=Invoke-Checked $appcmd @('list','apppool',$Resolved.Pool,'/config','/xml')
    [IO.File]::WriteAllLines((Join-Path $dir 'apppool.xml'),[string[]]$poolXml,$Utf8)
    # Effective rewrite rules can contain secrets; archive remains private.
    $path=$Resolved.Site+'/'+$Resolved.SubPath
    $unavailable=New-Object 'System.Collections.Generic.List[string]'
    foreach ($section in @('system.webServer/rewrite/rules','system.webServer/handlers','system.webServer/security/ipSecurity','system.webServer/security/requestFiltering','system.webServer/security/access','system.webServer/security/authentication/anonymousAuthentication','system.webServer/security/authentication/windowsAuthentication','system.webServer/httpErrors','system.webServer/httpProtocol','system.webServer/defaultDocument')) {
        try {$out=Invoke-Checked $appcmd @('list','config',$path,"/section:$section",'/xml');[IO.File]::WriteAllLines((Join-Path $dir (($section -replace '/','-')+'.xml')),[string[]]$out,$Utf8)} catch {$unavailable.Add($section);Write-Warning "Optional IIS section unavailable: $section"}
    }
    $iisSite=$manager.Sites[$Resolved.Site]
    $bindings=@(foreach ($b in $iisSite.Bindings) {
        $thumb=$null;$store=$null;$flags=$null
        if ($b.Protocol -eq 'https') {try {if ($b.CertificateHash) {$thumb=[BitConverter]::ToString($b.CertificateHash).Replace('-','')};$store=$b.CertificateStoreName;$flags=[string]$b.SslFlags} catch {}}
        [pscustomobject]@{Protocol=$b.Protocol;BindingInformation=$b.BindingInformation;CertificateHash=$thumb;CertificateStore=$store;SslFlags=$flags}
    })
    $meta=@{Site=$Resolved.Site;SubPath=$Resolved.SubPath;PhysicalPath=$Resolved.Physical;ApplicationPool=$Resolved.Pool;Bindings=$bindings;UnavailableOptionalSections=@($unavailable.ToArray());RootSDDL=(Get-Acl -LiteralPath $Resolved.Physical).Sddl}
    [IO.File]::WriteAllText((Join-Path $dir 'metadata.json'),($meta | ConvertTo-Json -Depth 6),$Utf8)
    return $dir
}
function Invoke-Retention([string]$Dest,[string]$Mode) {
    # V4 manages only its own validated manifests. V2/V3 are never removed.
    $items=@(foreach ($mf in (Get-ChildItem -LiteralPath (Join-Path $Dest 'Manifests') -Filter 'v4-*.json' -File | Sort-Object Name -Descending)) {
        if ($mf.Name -notmatch '^v4-(\d{8}-\d{6}-\d{3})\.json$') {continue}
        $stamp=$Matches[1];Assert-NoReparsePath $mf.FullName
        $m=Get-Content -LiteralPath $mf.FullName -Raw | ConvertFrom-Json
        if ($m.Status -ne $Mode -or $m.Timestamp -ne $stamp) {continue}
        # Legacy V4 Full and FilesOnly statuses remain compatible. New modes have separate statuses.
        if ($m.Mode -and (Get-ModeStatus ([string]$m.Mode)) -ne $Mode) {throw 'Backup mode/status mismatch; retention suspended.'}
        $date=[datetime]::ParseExact($stamp,'yyyyMMdd-HHmmss-fff',[Globalization.CultureInfo]::InvariantCulture)
        $paths=@(foreach ($a in $m.Archives) {
            if ($a.Folder -notin @('Database','Website','IIS') -or $a.Name -notmatch ('^[A-Za-z0-9._-]+-'+[regex]::Escape($stamp)+'\.rar$')) {throw 'Unexpected retention archive name.'}
            if (($Mode -eq 'DATABASE_ONLY' -and $a.Folder -ne 'Database') -or ($Mode -eq 'IIS_ONLY' -and $a.Folder -ne 'IIS') -or ($Mode -eq 'FILES_ONLY' -and $a.Folder -eq 'Database')) {throw 'Unexpected archive category; retention suspended.'}
            $path=Join-Path (Join-Path $Dest $a.Folder) $a.Name
            Assert-NoReparsePath $path;Assert-NoReparsePath "$path.sha256"
            if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or -not (Test-Path -LiteralPath "$path.sha256" -PathType Leaf)) {throw 'Incomplete older backup; retention suspended.'}
            $path
        })
        if ($paths.Count -eq 0) {continue}
        [pscustomobject]@{Manifest=$mf.FullName;Paths=$paths;Day=$date.ToString('yyyyMMdd');Week=$date.Date.AddDays(-(([int]$date.DayOfWeek+6)%7)).ToString('yyyyMMdd');Month=$date.ToString('yyyyMM')}
    })
    $keep=@{}
    foreach ($policy in @(@{K='Day';N=$DailyRetention},@{K='Week';N=$WeeklyRetention},@{K='Month';N=$MonthlyRetention})) {
        foreach ($g in ($items | Group-Object -Property $policy.K | Sort-Object Name -Descending | Select-Object -First $policy.N)) {
            # Keep all intraday database-only runs during the daily retention window.
            if ($Mode -eq 'DATABASE_ONLY' -and $policy.K -eq 'Day') {foreach ($entry in $g.Group) {$keep[$entry.Manifest]=$true}}
            else {$keep[$g.Group[0].Manifest]=$true}
        }
    }
    foreach ($item in $items) {
        if (-not $keep.ContainsKey($item.Manifest)) {
            foreach ($f in $item.Paths) {Remove-Item -LiteralPath $f,"$f.sha256" -Force}
            Remove-Item -LiteralPath $item.Manifest -Force
        }
    }
}
function Write-StatusFile([string]$Path,[string]$Json) {
    Assert-NoReparsePath $Path
    $temp=Join-Path (Split-Path $Path -Parent) ('status-'+[guid]::NewGuid().ToString('N')+'.tmp')
    try {
        [IO.File]::WriteAllText($temp,$Json,$Utf8)
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            $old=$temp+'.old';[IO.File]::Replace($temp,$Path,$old);Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue
        }
        elseif (Test-Path -LiteralPath $Path) {throw 'Status destination is not a file.'}
        else {[IO.File]::Move($temp,$Path)}
    } finally {if (Test-Path -LiteralPath $temp) {Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue}}
}
function Get-ModeStatus([string]$Mode) {
    switch ($Mode) {
        'Full' {'SUCCESS'}
        'FilesOnly' {'FILES_ONLY'}
        'DatabaseOnly' {'DATABASE_ONLY'}
        'IISOnly' {'IIS_ONLY'}
        default {throw 'Invalid backup mode.'}
    }
}
function Get-ModeStatusName([string]$Mode) {
    switch ($Mode) {
        'Full' {'last-status.json'}
        'FilesOnly' {'last-files-only-status.json'}
        'DatabaseOnly' {'last-database-only-status.json'}
        'IISOnly' {'last-iis-only-status.json'}
        default {throw 'Invalid backup mode.'}
    }
}
function Invoke-SiteBackup($Resolved,$Plan,[string]$Dest) {
    $taskName='PD-Backup-'+$Resolved.Site;if ($Resolved.SubPath) {$taskName+='-'+$Resolved.SubPath.Replace('/','-')}
    $mutex=New-Object Threading.Mutex($false,('Global\PDWebsiteBackup-'+($taskName.ToLowerInvariant() -replace '[^a-zA-Z0-9_-]','_')))
    $locked=$false;$stage=$null;$stageCreated=$false;$committed=$false;$created=New-Object 'System.Collections.Generic.List[string]';$stamp=Get-Date -Format 'yyyyMMdd-HHmmss-fff';$log=$null;$statusFile=$null;$logReady=$false;$statusSafe=$false
    function Log([string]$Message) { $line="$(Get-Date -Format o) $Message";Add-Content -LiteralPath $log -Value $line -Encoding UTF8;Write-Host $line }
    try {
        try {$locked=$mutex.WaitOne(0)} catch [Threading.AbandonedMutexException] {$locked=$true}
        if (-not $locked) {throw 'Backup already running.'}
        Initialize-PrivateDirectory $Dest
        foreach ($f in @('Database','Website','IIS','Logs','Work','Manifests')) {Initialize-PrivateDirectory (Join-Path $Dest $f)}
        $log=Join-Path $Dest "Logs\v4-$stamp.log"
        $statusName=Get-ModeStatusName $BackupMode
        $statusFile=Join-Path $Dest $statusName;Assert-NoReparsePath $statusFile;$statusSafe=$true
        if (Test-Path -LiteralPath $log) {throw 'Log path collision.'}
        $logReady=$true
        Log "BACKUP STARTED ($BackupMode)"
        $stage=Join-Path (Join-Path $Dest 'Work') $stamp;Assert-NoReparsePath $stage;New-Item -ItemType Directory -Path $stage | Out-Null;$stageCreated=$true
        Assert-FreeBytes $Dest ($MinFreeSpaceGB * 1GB)
        if ($BackupMode -in @('Full','FilesOnly')) {
            $bytes=(Get-ChildItem -LiteralPath $Resolved.Physical -Recurse -File -Force | Measure-Object Length -Sum).Sum
            Assert-FreeBytes $Dest (($MinFreeSpaceGB * 1GB)+2*$bytes)
        }
        $archives=New-Object 'System.Collections.Generic.List[object]'
        $cachePending=New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
        $idx=0
        foreach ($db in $Plan.Databases) {
            $idx++;$safe=($db.Name -replace '[^A-Za-z0-9._-]','_');if (-not $safe) {$safe='database'}
            $safe=$safe.Substring(0,[Math]::Min(70,$safe.Length))
            $name="db-$idx-$safe-$stamp.rar";$arc=Join-Path $stage $name
            $reuse=$null;$dbInfo=$null
            if ($script:DatabaseCache.ContainsKey($db.Key)) {
                $old=$script:DatabaseCache[$db.Key]
                if ((Test-Path -LiteralPath $old.Path -PathType Leaf) -and (Get-FileHash -LiteralPath $old.Path).Hash -eq $old.Hash) {
                    Copy-Item -LiteralPath $old.Path -Destination $arc
                    $null=Invoke-Checked $rar @('t','-cfg-','-p-','-y','-idq',$arc)
                    $reuse=$old.Site;$dbInfo=$old.Info;Log "Reused verified shared database archive: $($db.Name)"
                }
            }
            if (-not $reuse) {
                $ext=switch ($db.Engine) {'SQLServer' {'bak'} 'SQLite' {'sqlite'} default {'sql'}}
                $dbStage=Join-Path $stage "db-$idx";New-Item -ItemType Directory -Path $dbStage | Out-Null
                $raw=Join-Path $dbStage ("database.$ext")
                Assert-FreeBytes $Dest ($MinFreeSpaceGB * 1GB)
                Log "Starting $($db.Engine) database $($db.Name)"
                $dbInfo=switch ($db.Engine) {'MySQL' {New-MySqlDump $db $dbStage $raw} 'SQLServer' {New-SqlServerBackup $db $raw} 'SQLite' {New-SqliteBackup $db $raw} default {throw 'Unsupported engine.'}}
                if (-not $dbInfo) {throw 'Database backup result unavailable.'}
                if (-not (Test-Path -LiteralPath $raw -PathType Leaf) -or (Get-Item -LiteralPath $raw).Length -eq 0) {throw 'Database backup missing or empty.'}
                Assert-FreeBytes $Dest (($MinFreeSpaceGB * 1GB)+2*(Get-Item -LiteralPath $raw).Length)
                New-Rar $arc $dbStage ([IO.Path]::GetFileName($raw))
                $verify=Join-Path $stage "verify-$idx";New-Item -ItemType Directory -Path $verify | Out-Null
                Push-Location -LiteralPath $verify
                try {$null=Invoke-Checked $rar @('e','-cfg-','-p-','-y','-idq',$arc)} finally {Pop-Location}
                if ((Get-FileHash -LiteralPath $raw).Hash -ne (Get-FileHash -LiteralPath (Join-Path $verify ([IO.Path]::GetFileName($raw)))).Hash) {throw 'Database extraction checksum mismatch.'}
                Remove-Item -LiteralPath $dbStage -Recurse -Force;Remove-Item -LiteralPath $verify -Recurse -Force
            }
            $hash=(Get-FileHash -LiteralPath $arc).Hash
            $archives.Add([pscustomobject]@{Folder='Database';Name=$name;Database=$db.Name;Engine=$dbInfo.Engine;ServerVersion=$dbInfo.Version;Bytes=(Get-Item -LiteralPath $arc).Length;SHA256=$hash;ReusedFrom=$reuse})
            $cachePending[$db.Key]=@{Path=(Join-Path (Join-Path $Dest 'Database') $name);Hash=$hash;Site=($Resolved.Site+'/'+$Resolved.SubPath);Info=$dbInfo}
        }
        if ($BackupMode -in @('Full','FilesOnly')) {
            $name="website-files-$stamp.rar";$arc=Join-Path $stage $name
            Log 'Creating website archive';New-Rar $arc $Resolved.Physical '*' -Recurse
            Test-WebsiteArchive $arc $Resolved $Plan $stage
            $archives.Add([pscustomobject]@{Folder='Website';Name=$name;Bytes=(Get-Item -LiteralPath $arc).Length;SHA256=(Get-FileHash -LiteralPath $arc).Hash})
        }
        if ($BackupMode -ne 'DatabaseOnly') {
            $iis=Export-IISMetadata $Resolved $stage;$name="iis-config-$stamp.rar";$arc=Join-Path $stage $name
            New-Rar $arc $iis '*' -Recurse
            $archives.Add([pscustomobject]@{Folder='IIS';Name=$name;Bytes=(Get-Item -LiteralPath $arc).Length;SHA256=(Get-FileHash -LiteralPath $arc).Hash})
        }
        if ($archives.Count -eq 0) {throw 'No archives produced for the requested mode.'}
        foreach ($a in $archives) {
            $file=Join-Path (Join-Path $Dest $a.Folder) $a.Name
            if ((Test-Path -LiteralPath $file) -or (Test-Path -LiteralPath "$file.sha256")) {throw 'Archive collision.'}
            Move-Item -LiteralPath (Join-Path $stage $a.Name) -Destination $file;$created.Add($file)
            $created.Add("$file.sha256");Set-Content -LiteralPath "$file.sha256" -Value ($a.SHA256+'  '+$a.Name) -Encoding ASCII
        }
        $resultStatus=Get-SiteResultStatus $BackupMode $Plan
        $reason=Get-DatabaseCoverageWarning $Plan
        $coverage=if ($DatabaseOnly) {'Discovered databases only; no website files or IIS export.'} elseif ($IISOnly) {'IIS configuration only; no website archive or database backups.'} elseif ($FilesOnly) {'Explicit local files and IIS only; databases not requested.'} elseif ($Plan.Platform -eq 'ReverseProxy') {'Local files and IIS only; upstream application excluded.'} elseif ($Plan.Platform -eq 'Static') {'Local static files and IIS only.'} else {'Local files, IIS and discovered databases; no cross-system snapshot.'}
        if ($reason) { $coverage='Website files and IIS configuration; database coverage is incomplete. '+$reason }
        if ($BackupMode -in @('Full','FilesOnly')) {
            $cmsCoverage=Get-CmsFileCoverageNote $Plan.Platform
            if ($cmsCoverage) { $coverage+=' '+$cmsCoverage }
        }
        $manifest=[ordered]@{Version='4.9';Mode=$BackupMode;Status=$resultStatus;Timestamp=$stamp;BackupDate=(Get-Date).ToString('o');Site=$Resolved.Site;ApplicationPath=$Resolved.SubPath;Platform=$Plan.Platform;Coverage=$coverage;Compression='RAR5 Best';RecoveryPercent=$RecoveryPercent;ArchiveTest='PASS';Archives=@($archives.ToArray());Log=$log}
        if ($reason) {
            $manifest['Reason']=$reason
            $manifest['Retention']='SKIPPED_PARTIAL'
        }
        $mf=Join-Path (Join-Path $Dest 'Manifests') "v4-$stamp.json";if (Test-Path -LiteralPath $mf) {throw 'Manifest collision.'};$created.Add($mf)
        [IO.File]::WriteAllText($mf,($manifest | ConvertTo-Json -Depth 8),$Utf8);$committed=$true
        foreach ($key in $cachePending.Keys) {$script:DatabaseCache[$key]=$cachePending[$key]}
        if ($resultStatus -eq 'PARTIAL') { Log $reason }
        else { try {Invoke-Retention $Dest $resultStatus;$manifest['Retention']='PASS'} catch {$manifest['Retention']='WARNING';Log 'Retention suspended or failed; backup preserved.'} }
        Write-StatusFile $statusFile ($manifest | ConvertTo-Json -Depth 8)
        Log "BACKUP $resultStatus"
    } catch {
        if (-not $committed) {foreach ($f in $created) {Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue}}
        $failure=$_.Exception.Message
        if ($logReady) {try {Log ('BACKUP FAILED: '+$failure)} catch {}}
        if ($statusSafe) {try {Write-StatusFile $statusFile (@{Version='4.9';Mode=$BackupMode;Status='FAILED';Timestamp=$stamp;Log=$log;Error=$failure}|ConvertTo-Json)} catch {}}
        throw
    } finally {if ($stageCreated -and $stage -and (Test-Path -LiteralPath $stage)) {Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue};if ($locked) {$mutex.ReleaseMutex()};$mutex.Dispose()}
}
function Get-IISDiscoveryTargets($Manager) {
    $found=New-Object 'System.Collections.Generic.List[string]'
    foreach ($site in $Manager.Sites) {
        foreach ($app in $site.Applications) {
            $target=if ($app.Path -eq '/') {$site.Name} else {$site.Name+$app.Path};$found.Add($target)
            foreach ($vd in $app.VirtualDirectories) {if ($vd.Path -ne '/') {$found.Add($site.Name+$app.Path.TrimEnd('/')+$vd.Path)}}
        }
    }
    $initial=@($found.ToArray() | Sort-Object -Unique)
    foreach ($target in $initial) {
        try {
            $r=Resolve-IISWebsite $target $Manager
            if ((Test-Path -LiteralPath (Join-Path $r.Physical 'wp-config.php')) -or (Test-Path -LiteralPath (Join-Path $r.Physical 'configuration.php'))) {continue}
            $front=@([pscustomobject]@{Path=$r.Physical;Target=$target;Depth=0})
            while ($front.Count) {
                $node=$front[0];$front=@($front | Select-Object -Skip 1)
                if ($node.Depth -ge 2) {continue}
                foreach ($d in (Get-ChildItem -LiteralPath $node.Path -Directory -Force -ErrorAction Stop)) {
                    if ($d.Attributes -band [IO.FileAttributes]::ReparsePoint -or $d.Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._ -]*$') {continue}
                    $child=$node.Target+'/'+$d.Name
                    if ((Test-Path -LiteralPath (Join-Path $d.FullName 'wp-config.php')) -or (Test-Path -LiteralPath (Join-Path $d.FullName 'configuration.php'))) {$found.Add($child)}
                    elseif ($d.Name -notin @('bin','App_Data','node_modules','images','uploads','assets','logs','cache','wp-content','wp-admin','wp-includes')) {$front+= [pscustomobject]@{Path=$d.FullName;Target=$child;Depth=($node.Depth+1)}}
                }
            }
        } catch {Write-Warning "Discovery of child folders incomplete for $target."}
    }
    return @($found.ToArray() | Sort-Object -Unique)
}
function Write-CentralReport($Summary,[int]$Failures) {
    $root=Join-Path $env:ProgramData 'PDWebsiteBackup'
    Initialize-PrivateDirectory $root
    $reports=Join-Path $root 'Reports';Initialize-PrivateDirectory $reports
    $name='run-'+(Get-Date -Format 'yyyyMMdd-HHmmss-fff')+'-'+[guid]::NewGuid().ToString('N').Substring(0,8)+'.json'
    $report=Join-Path $reports $name
    $partialCount=@($Summary | Where-Object {$_.Status -eq 'PARTIAL'}).Count
    [IO.File]::WriteAllText($report,(@{Version='4.9';Mode=$BackupMode;Partial=$partialCount;Date=(Get-Date).ToString('o');BackupBase=$BackupBase;Failures=$Failures;Sites=@($Summary)} | ConvertTo-Json -Depth 8),$Utf8)
    Write-Host "Central report: $report"
}
function Show-CentralStatus {
    $reports=Join-Path $env:ProgramData 'PDWebsiteBackup\Reports'
    if (-not (Test-Path -LiteralPath $reports -PathType Container)) {Write-Host 'No V4 backup reports yet. Discovery and WhatIf do not create reports; legacy V2 reports are separate.';return}
    Assert-ProtectedDirectory $reports
    $latest=@{}
    foreach ($f in (Get-ChildItem -LiteralPath $reports -Filter 'run-*.json' -File | Sort-Object Name -Descending)) {
        Assert-NoReparsePath $f.FullName
        try {$report=Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json} catch {Write-Warning 'Unreadable central report.';continue}
        if ($report.BackupBase -ine $BackupBase) {continue}
        foreach ($r in $report.Sites) {
            $mode=if ($r.Mode) {[string]$r.Mode} elseif ($report.Mode) {[string]$report.Mode} elseif ($r.Status -eq 'FILES_ONLY') {'FilesOnly'} elseif ($r.Status -eq 'SUCCESS') {'Full'} else {'LegacyUnknown'}
            if ($mode -notin @('Full','FilesOnly','DatabaseOnly','IISOnly','LegacyUnknown')) {continue}
            if (($FilesOnly -or $DatabaseOnly -or $IISOnly) -and $mode -ne $BackupMode) {continue}
            $reportKey=$r.Site+'|'+$mode
            if (-not $latest.ContainsKey($reportKey)) {
                $health=$r.Status;$age=[math]::Round(((Get-Date)-([datetimeoffset]::Parse([string]$report.Date).LocalDateTime)).TotalHours,1)
                if ($mode -ne 'LegacyUnknown' -and $r.Destination -and
                    ($health -eq (Get-ModeStatus $mode) -or ($mode -eq 'Full' -and $health -eq 'PARTIAL'))) {
                    $expected=$health
                    $sf=Join-Path $r.Destination (Get-ModeStatusName $mode)
                    try {
                        Assert-NoReparsePath $sf
                        $m=Get-Content -LiteralPath $sf -Raw | ConvertFrom-Json
                        if ($m.Status -ne $expected -or ($m.Mode -and $m.Mode -ne $mode)) {$health='LATEST SITE RUN FAILED'}
                        elseif ($m.Archives) {
                            foreach ($a in $m.Archives) {
                                if ($a.Folder -notin @('Database','Website','IIS') -or $a.Name -notmatch '^[A-Za-z0-9._-]+\.rar$') {$health='INVALID MANIFEST';break}
                                $path=Join-Path (Join-Path $r.Destination $a.Folder) $a.Name
                                if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or -not (Test-Path -LiteralPath "$path.sha256" -PathType Leaf)) {$health='MISSING ARCHIVE';break}
                            }
                        } else {$health='NON-V4 STATUS'}
                    } catch {$health='STATUS UNAVAILABLE'}
                    if ($health -eq 'SUCCESS' -and $mode -eq 'Full' -and $age -gt 30) {$health='STALE'}
                }
                $latest[$reportKey]=[pscustomobject]@{Site=$r.Site;Mode=$mode;Status=$health;LastReport=$report.Date;AgeHours=$age;Destination=$r.Destination;Reason=$r.Reason}
            }
        }
    }
    $latest.Values | Sort-Object Site,Mode | Format-Table -AutoSize -Wrap
}
# Main
try {
    if (-not [Environment]::Is64BitProcess) {throw 'Use 64-bit Windows PowerShell.'}
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
    $principal=New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {throw 'Run as Administrator or SYSTEM.'}
    if ($InteractiveRun) {
        Write-Host "`n===== PD WEBSITE BACKUP V4.9 =====" -ForegroundColor Cyan
        Add-Type -Path (Join-Path $env:windir 'System32\inetsrv\Microsoft.Web.Administration.dll')
        $promptManager=New-Object Microsoft.Web.Administration.ServerManager
        try {
            Write-Host 'Available IIS sites and discovered applications:'
            Get-IISDiscoveryTargets $promptManager | ForEach-Object {Write-Host "  $_"}
        } finally {$promptManager.Dispose()}
        do {
            $answer=Read-Host 'Enter IIS site(s) or site/app, comma separated (* for all; Q to quit)'
            if ($answer -eq 'Q') {exit 0}
            $Sites=@($answer -split ',' | ForEach-Object {$_.Trim()} | Where-Object {$_})
            if (-not $Sites.Count) {Write-Warning 'Enter at least one target.'}
        } until ($Sites.Count)
        do {
            $answer=Read-Host 'Enter local backup path [D:\backup] (Q to quit)'
            if ($answer -eq 'Q') {exit 0}
            $BackupBase=if ([string]::IsNullOrWhiteSpace($answer)) {'D:\backup'} else {$answer.Trim()}
            $validPath=$BackupBase -match '^[A-Za-z]:\\'
            if ($validPath) {
                try {$BackupBase=[IO.Path]::GetFullPath($BackupBase);Assert-NoReparsePath $BackupBase} catch {$validPath=$false}
            }
            if (-not $validPath) {Write-Warning 'Enter a valid absolute local path without reparse points.'}
        } until ($validPath)
        Write-Host "`n1. Full: website files + IIS + databases when resolved"
        Write-Host '2. FilesOnly: website files + IIS'
        Write-Host '3. DatabaseOnly: databases only'
        Write-Host '4. IISOnly: IIS configuration only'
        do {
            $choice=Read-Host 'Choose backup mode (1-4; Q to quit)'
            if ($choice -eq 'Q') {exit 0}
            if ($choice -notin @('1','2','3','4')) {Write-Warning 'Choose 1, 2, 3 or 4.'}
        } until ($choice -in @('1','2','3','4'))
        $FilesOnly=($choice -eq '2')
        $DatabaseOnly=($choice -eq '3')
        $IISOnly=($choice -eq '4')
    }
    if (@(@($FilesOnly,$DatabaseOnly,$IISOnly) | Where-Object {$_}).Count -gt 1) {throw 'Choose only one of -FilesOnly, -DatabaseOnly or -IISOnly.'}
    if ($TestSqlConnection -and ($Discover -or $WhatIf -or $FilesOnly -or $DatabaseOnly -or $IISOnly -or $ShowStatus)) {
        throw 'Use -TestSqlConnection by itself with explicit IIS site names.'
    }
    if (($TestSqlConnection -or $LocalSqlWindowsAuth) -and (-not $Sites.Count -or (($Sites -join ',') -split ',' | ForEach-Object {$_.Trim()}) -contains '*')) {
        throw 'Specify explicit IIS site names for SQL testing or local SQL mode; wildcard is not supported.'
    }
    if ($LocalSqlWindowsAuth -and ($FilesOnly -or $IISOnly -or $ShowStatus)) {
        throw '-LocalSqlWindowsAuth requires a mode that uses SQL Server.'
    }
    if ($PSBoundParameters.ContainsKey('ExcludeLocalSqlDatabase')) {
        $explicitSites=@($Sites | ForEach-Object {$_ -split ','} | ForEach-Object {$_.Trim()} | Where-Object {$_})
        if (-not $LocalSqlWindowsAuth -or $explicitSites.Count -ne 1 -or $explicitSites[0] -eq '*' -or $DatabaseOnly -or $Discover) {
            throw '-ExcludeLocalSqlDatabase requires -LocalSqlWindowsAuth, one explicit site, and Full, -WhatIf, or -TestSqlConnection.'
        }
        if (-not @($ExcludeLocalSqlDatabase | Where-Object {$_}).Count) { throw 'At least one explicit SQL database name is required.' }
    }
    $BackupMode=if ($FilesOnly) {'FilesOnly'} elseif ($DatabaseOnly) {'DatabaseOnly'} elseif ($IISOnly) {'IISOnly'} else {'Full'}
    if ($BackupBase -notmatch '^[A-Za-z]:\\') {throw 'BackupBase must be an absolute local path.'}
    $BackupBase=[IO.Path]::GetFullPath($BackupBase);Assert-NoReparsePath $BackupBase
    if ($ShowStatus) {Show-CentralStatus;exit 0}
    $ProgramFolders=@($env:ProgramW6432,$env:ProgramFiles,${env:ProgramFiles(x86)}) | Where-Object {$_} | Sort-Object -Unique
    $rar=$ProgramFolders | ForEach-Object {Join-Path $_ 'WinRAR\rar.exe'} | Where-Object {Test-Path -LiteralPath $_ -PathType Leaf} | Select-Object -First 1
    if (-not $rar -and -not ($Discover -or $WhatIf -or $TestSqlConnection)) {
        foreach ($folder in $ProgramFolders) {
            $candidate=Get-ChildItem -LiteralPath $folder -Filter 'rar.exe' -Recurse -File -ErrorAction SilentlyContinue | Where-Object {$_.VersionInfo.ProductName -match 'WinRAR'} | Select-Object -First 1
            if ($candidate) {$rar=$candidate.FullName;break}
        }
    }
    if (-not $rar -and -not ($Discover -or $WhatIf -or $TestSqlConnection)) {throw 'rar.exe not found in Program Files\WinRAR.'}
    Add-Type -AssemblyName System.Data
    Add-Type -Path (Join-Path $env:windir 'System32\inetsrv\Microsoft.Web.Administration.dll')
    $manager=New-Object Microsoft.Web.Administration.ServerManager
    $failed=0;$summary=@();$script:DatabaseCache=New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    try {
        $targets=@($Sites | ForEach-Object {$_ -split ','} | ForEach-Object {$_.Trim()} | Where-Object {$_} | Select-Object -Unique)
        if ($targets -contains '*' -or ($Discover -and -not $targets.Count)) {
            $targets=@(Get-IISDiscoveryTargets $manager)
        }
        if (-not $targets.Count) {throw 'Specify site names or -Discover.'}
        foreach ($target in $targets) {
            $r=$null;$dest='';$plan=$null;$names=''
            try {
                $r=Resolve-IISWebsite $target $manager
                if ($TestSqlConnection) {
                    $plan=Get-SiteBackupPlan $r $manager 'DatabaseOnly'
                    if ($LocalSqlWindowsAuth) { Set-LocalSqlWindowsAuth $plan $env:COMPUTERNAME }
                    if ($ExcludeLocalSqlDatabase.Count) {
                        Set-ExplicitLocalSqlExclusions $plan $ExcludeLocalSqlDatabase
                    }
                    if ($LocalSqlWindowsAuth) {
                        Set-LocalSqlCatalogCoverage $plan
                        $coverageWarning=Get-DatabaseCoverageWarning $plan
                        if ($coverageWarning) { Write-Warning $coverageWarning }
                    }
                    $checks=@(Test-SiteSqlConnections $plan)
                    Write-Host "${target}: SQL connection test only; no backup was created."
                    $checks | Format-Table Database,Status,Reason -AutoSize -Wrap
                    if (@($checks | Where-Object {$_.Status -eq 'FAILED'}).Count) { $failed++ }
                    continue
                }
                $dest=Join-Path $BackupBase $r.Site;if ($r.SubPath) {$dest=Join-Path $dest ($r.SubPath.Replace('/','\'))}
                $dest=[IO.Path]::GetFullPath($dest);$src=$r.Physical.TrimEnd('\')+'\';$dst=$dest.TrimEnd('\')+'\'
                if ($src.StartsWith($dst,[StringComparison]::OrdinalIgnoreCase) -or $dst.StartsWith($src,[StringComparison]::OrdinalIgnoreCase)) {throw 'Source and backup paths overlap.'}
                Assert-NoReparsePath $dest
                if ($BackupMode -ne 'IISOnly') {Assert-NoReparseTree $r.Physical}
                $plan=Get-SiteBackupPlan $r $manager $BackupMode -DiscoveryOnly:$Discover
                if ($LocalSqlWindowsAuth) { Set-LocalSqlWindowsAuth $plan $env:COMPUTERNAME }
                if ($ExcludeLocalSqlDatabase.Count) { Set-ExplicitLocalSqlExclusions $plan $ExcludeLocalSqlDatabase }
                if ($LocalSqlWindowsAuth -and $BackupMode -eq 'Full' -and -not ($Discover -or $WhatIf)) { Set-LocalSqlCatalogCoverage $plan }
                $names=(@($plan.Databases | ForEach-Object {
                    if ($_.Engine -eq 'MySQL') {"MySQL/MariaDB:$($_.Name)@$($_.Host):$($_.Port)"}
                    elseif ($_.Engine -eq 'SQLServer') {"SQLServer:$($_.Name)@$($_.Server)"}
                    else {"$($_.Engine):$($_.Name)"}
                }) -join ', ')
                Write-Host "`n$target | $($r.Physical) | $($plan.Platform) | $names" -ForegroundColor Cyan
                Write-Host "IIS application pool: $($r.Pool)"
                if ($BackupMode -in @('Full','FilesOnly')) {
                    $cmsCoverage=Get-CmsFileCoverageNote $plan.Platform
                    if ($cmsCoverage) { Write-Warning $cmsCoverage }
                }
                if ($r.PhpHandlers.Count) {Write-Host "PHP handler candidates (IIS order): $($r.PhpHandlers.Count); first: $($r.PhpHandlers[0])"}
                $reason=Get-DatabaseCoverageWarning $plan
                if ($reason) { Write-Warning $reason }
                if (-not ($Discover -or $WhatIf -or $TestSqlConnection)) { Invoke-SiteBackup $r $plan $dest }
                $resultStatus=Get-SiteResultStatus $BackupMode $plan -PlanOnly:($Discover -or $WhatIf -or $TestSqlConnection)
                $summary+=[pscustomobject]@{Site=$target;Mode=$BackupMode;Platform=$plan.Platform;Databases=$names;Status=$resultStatus;Destination=$dest;Reason=$reason}
            } catch {$failed++;Write-Warning "$target : $($_.Exception.Message)";$summary+=[pscustomobject]@{Site=$target;Mode=$BackupMode;Platform=if ($plan) {$plan.Platform} else {'Unresolved'};Databases=if ($plan) {$names} else {''};Status=if ($Discover -or $WhatIf -or $TestSqlConnection) {'UNRESOLVED'} else {'FAILED'};Destination=$dest;Reason=$_.Exception.Message}}
        }
    } finally {$manager.Dispose()}
    $summary | Format-Table -AutoSize -Wrap
    if (-not ($Discover -or $WhatIf -or $TestSqlConnection)) {try {Write-CentralReport $summary $failed} catch {Write-Warning 'Central report write failed; review ProgramData permissions.';$failed++}}
    if ($failed) {exit 1};exit 0
} catch {Write-Warning $_.Exception.Message;exit 1}
}).Count)) {
        throw 'Supply exact, nonempty database names without wildcards for -ExcludeLocalSqlDatabase.'
    }
    $excluded=New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($name in $names) {
        $matches=@($Plan.Databases | Where-Object { $_.Engine -eq 'SQLServer' -and $_.RequiresLocalSharedMemory -and $_.Name -ceq $name })
        if (($matches.Count -eq 0 -or (-not $CatalogConfirmed -and $matches.Count -ne 1)) -or -not $excluded.Add($name)) {
            throw 'Each excluded name must uniquely match one discovered local SQL Server database.'
        }
    }
    $remaining=@($Plan.Databases | Where-Object {
        $_.Engine -ne 'SQLServer' -or -not $_.RequiresLocalSharedMemory -or -not $excluded.Contains($_.Name)
    })
    if (-not @($remaining | Where-Object {$_.Engine -eq 'SQLServer' -and $_.RequiresLocalSharedMemory}).Count) {
        throw 'At least one discovered local SQL Server database must remain.'
    }
    $Plan.Databases=$remaining
    $prefix=if ($CatalogConfirmed) {'Not present in the local SQL Server catalog: '} else {'Explicitly excluded SQL Server databases for this run: '}
    $warning=$prefix+($names -join ', ')+'.'
    $issues=@($Plan.Issues | Where-Object {$_}) + @($warning)
    $Plan | Add-Member -NotePropertyName Issues -NotePropertyValue $issues -Force
}

function Get-DatabaseCoverageWarning($Plan) {
    if (-not $Plan.Issues) { return }
    $coverage=if (@($Plan.Databases).Count) {'Only the resolved databases are included.'}
        else {'No database was resolved; only website files and IIS configuration are included.'}
    return ($coverage+' '+($Plan.Issues -join ' | '))
}

function Get-SiteResultStatus([string]$Mode,$Plan,[switch]$PlanOnly) {
    $partial=$Mode -eq 'Full' -and [bool]$Plan.Issues
    if ($PlanOnly) {
        if ($partial) { return 'PLAN_WITH_WARNINGS' }
        return 'PLAN'
    }
    if ($partial) { return 'PARTIAL' }
    return Get-ModeStatus $Mode
}

function Invoke-Checked([string]$Exe,[string[]]$Arguments) {
    $old=$ErrorActionPreference
    try {$ErrorActionPreference='Continue'; $output=@(& $Exe @Arguments 2>&1); $rc=$LASTEXITCODE} finally {$ErrorActionPreference=$old}
    if ($rc -ne 0) {
        $safeCode=[regex]::Match(($output -join "`n"),'(?i)(?:Got error:|ERROR)\s+(\d{3,5})')
        $detail=if ($safeCode.Success) {'; database error '+$safeCode.Groups[1].Value} else {''}
        throw "Native command failed: $([IO.Path]::GetFileName($Exe)) (exit $rc)$detail; output suppressed to protect credentials."
    }
    return ,$output
}
function New-MySqlDump($Db,[string]$Stage,[string]$File) {
    $opt=Join-Path $Stage ([guid]::NewGuid().ToString('N')+'.cnf')
    $text="[client]`nprotocol=tcp`n"+'host='+(Quote-MySqlOption $Db.Host)+"`nport=$($Db.Port)`n"+'user='+(Quote-MySqlOption $Db.User)+"`n"+'password='+(Quote-MySqlOption $Db.Password)+"`n"
    [IO.File]::WriteAllText($opt,$text,$Utf8);$text=$null
    try {
        $client=Find-MySqlClient $opt $Db.Name $Db.Host $Db.Port
        $args=@("--defaults-file=$opt",'--protocol=TCP','--default-character-set=utf8mb4','--lock-tables','--quick','--hex-blob','--triggers','--routines','--events','--comments','--dump-date')
        if ($client.Series -ne 'MariaDB') {$args+=@('--no-tablespaces','--set-gtid-purged=OFF');if ($client.Series -eq '8.0') {$args+='--column-statistics=0'}}
        $size=Invoke-Checked $client.Mysql @("--defaults-file=$opt",'--protocol=TCP',"--database=$($Db.Name)",'--batch','--skip-column-names','--raw','--execute=SELECT COALESCE(SUM(DATA_LENGTH+INDEX_LENGTH),0) FROM information_schema.TABLES WHERE TABLE_SCHEMA=DATABASE()')
        $estimate=@($size | ForEach-Object {[string]$_} | Where-Object {$_ -match '^\d+$'}) | Select-Object -First 1
        if (-not $estimate) {throw 'Database size probe failed.'}
        Assert-FreeBytes $Stage (($MinFreeSpaceGB * 1GB)+5*[long]$estimate)
        Write-Host "Database server: $($client.Version) | dump: $($client.Dump)"

        $args+=@('--databases',$Db.Name,"--result-file=$File")
        $null=Invoke-Checked $client.Dump $args
        if (-not ((Get-Content -LiteralPath $File -Tail 10) -match 'Dump completed on')) {throw 'Database dump completion marker missing.'}
        $engine=if ($client.Series -eq 'MariaDB') {'MariaDB'} else {'MySQL'}
        return [pscustomobject]@{Engine=$engine;Version=$client.Version}
    } finally {Remove-Item -LiteralPath $opt -Force -ErrorAction SilentlyContinue}
}
function Set-LocalSqlWindowsAuth($Plan,[string]$ComputerName) {
    if ($ComputerName -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,62}$') { throw 'Local computer name is invalid.' }
    $targets=@($Plan.Databases | Where-Object {$_.Engine -eq 'SQLServer'})
    if (-not $targets.Count) { throw 'No SQL Server database was discovered for -LocalSqlWindowsAuth.' }

    # Validate every target before changing any connection. The explicit local mode never redirects a remote or named instance.
    foreach ($db in $targets) {
        if ($db.Server -notin @('.','(local)','localhost',$ComputerName)) {
            throw "Database [$($db.Name)]: -LocalSqlWindowsAuth supports only discovered local default-instance aliases."
        }
        $original=New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        [System.Data.SqlClient.SqlConnectionStringBuilder].GetProperty('ConnectionString').SetValue($original,$db.Connection,$null)
        if ($original.psbase.FailoverPartner) {
            throw "Database [$($db.Name)]: -LocalSqlWindowsAuth does not support a configured SQL failover partner."
        }
    }

    foreach ($db in $targets) {
        # Construct a new connection without copying the site's SQL login, password, failover or client protocol options.
        $builder=New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $builder['Data Source']='lpc:'+$ComputerName
        $builder['Initial Catalog']=$db.Name
        $builder['Integrated Security']=$true
        $builder['Encrypt']=$false # This connection is forced to local IPC; no TCP fallback.
        $builder['TrustServerCertificate']=$false
        $builder['Persist Security Info']=$false
        $builder['Connect Timeout']=15
        $db.Server=$builder.psbase.DataSource
        $db.Connection=$builder.psbase.ConnectionString
        $db.IntegratedSecurity=$true
        $db.Key='sqlserver-local-windows|'+$ComputerName.ToLowerInvariant()+'|'+$db.Name
        $db.RequiresLocalSharedMemory=$true
    }
}

function Get-SqlConnectionFailure([Exception]$Exception) {
    # Never emit the provider message, login name, or connection string.
    $codes = New-Object 'System.Collections.Generic.List[int]'
    for ($cause=$Exception; $null -ne $cause; $cause=$cause.InnerException) {
        if ($cause -is [System.Data.SqlClient.SqlException]) {
            foreach ($errorItem in $cause.Errors) { $codes.Add($errorItem.Number) }
        } elseif ($cause -is [System.ComponentModel.Win32Exception]) {
            $codes.Add($cause.NativeErrorCode)
        }
    }
    $numbers = @($codes | Select-Object -Unique)
    $knownTls = @(-2146893019,-2146893022,-2146762487,-2146762481,-2146762495)
    $hint = if (@($numbers | Where-Object {$_ -in $knownTls}).Count) {
        'TLS certificate validation failed; check the SQL certificate trust chain and the server name in the connection settings.'
    } elseif (4060 -in $numbers -or 4064 -in $numbers -or 916 -in $numbers) {
        'Database unavailable or inaccessible to this login; check database state and user mapping.'
    } elseif (18456 -in $numbers -or 18452 -in $numbers -or 18470 -in $numbers) {
        'Login rejected; check the configured SQL login or the Windows account running the script.'
    } elseif (-2 -in $numbers) {
        'Connection timed out; check the configured SQL instance and service.'
    } elseif (@($numbers | Where-Object {$_ -in @(2,26,40,53,67,10060,10061,11001)}).Count) {
        'SQL instance could not be reached; check the instance name and SQL Server service.'
    } else {
        'Check the SQL Server error log for this connection attempt.'
    }
    $detail = if ($numbers.Count) { ' [code(s): ' + ($numbers -join ', ') + ']' } else { '' }
    return "SQL Server connection failed$detail. $hint"
}

function Open-SqlBackupConnection($Db) {
    $cn=New-Object System.Data.SqlClient.SqlConnection
    try {
        $cn.ConnectionString=$Db.Connection
        try { $cn.Open() } catch {
            $mode = if ($Db.IntegratedSecurity) {'Windows authentication'} else {'SQL authentication'}
            $problem = Get-SqlConnectionFailure $_.Exception
            throw "Database [$($Db.Name)] ($mode): $problem"
        }
        return $cn
    } catch { $cn.Dispose(); throw }
}

function Get-SqlBackupConnectionIdentity($Connection,$Db) {
    $query=$Connection.CreateCommand()
    try {
        $query.CommandTimeout=30
        $query.CommandText="SELECT CAST(SERVERPROPERTY('MachineName') AS nvarchar(128)), DB_NAME(), COALESCE(CAST(SERVERPROPERTY('InstanceName') AS nvarchar(128)), ''), CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128)), COALESCE(CAST(CONNECTIONPROPERTY('net_transport') AS nvarchar(40)), '')"
        $reader=$query.ExecuteReader()
        try {
            if (-not $reader.Read()) {throw 'SQL Server identity unavailable.'}
            $machine=$reader.GetString(0);$actual=$reader.GetString(1);$instance=$reader.GetString(2);$version=$reader.GetString(3);$transport=$reader.GetString(4)
        } finally {$reader.Dispose()}
    } catch {throw "Database [$($Db.Name)]: SQL Server identity query failed (redacted)."}
    finally {$query.Dispose()}
    if ($machine -ine $env:COMPUTERNAME -or $actual -ne $Db.Name) {throw 'Only local SQL Server instances with matching database are supported; remote SQL backup needs a server-side destination.'}
    if ($Db.RequiresLocalSharedMemory -and ($transport -ne 'Shared memory' -or $instance)) {
        throw 'Local mode requires Shared Memory on the default instance; backup refused.'
    }
    return [pscustomobject]@{Instance=$instance;Version=$version}
}

function Get-AuthoritativeLocalSqlCatalog($Target) {
    $b=New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    [System.Data.SqlClient.SqlConnectionStringBuilder].GetProperty('ConnectionString').SetValue($b,$Target.Connection,$null)
    $b['Initial Catalog']='master'
    $db=[pscustomobject]@{Name='master';Connection=$b.psbase.ConnectionString;IntegratedSecurity=$true;RequiresLocalSharedMemory=$true}
    $connection=Open-SqlBackupConnection $db
    try {
        $null=Get-SqlBackupConnectionIdentity $connection $db
        $query=$connection.CreateCommand()
        try {
            # Offline catalogs can be invisible without a permission that guarantees visibility.
            $query.CommandText="SELECT CASE WHEN IS_SRVROLEMEMBER(N'sysadmin')=1 OR HAS_PERMS_BY_NAME(NULL,NULL,'ALTER ANY DATABASE')=1 OR HAS_PERMS_BY_NAME(DB_NAME(),'DATABASE','CREATE DATABASE')=1 THEN 1 ELSE 0 END"
            if ([int]$query.ExecuteScalar() -ne 1) { return }
            $query.CommandText='SELECT name FROM sys.databases'
            $reader=$query.ExecuteReader()
            try {
                $names=New-Object 'System.Collections.Generic.List[string]'
                while ($reader.Read()) { $names.Add($reader.GetString(0)) }
            } finally { $reader.Dispose() }
            return [pscustomobject]@{Names=$names.ToArray()}
        } finally { $query.Dispose() }
    } finally { $connection.Dispose() }
}

function Set-LocalSqlCatalogCoverage($Plan) {
    $targets=@($Plan.Databases | Where-Object {$_.Engine -eq 'SQLServer' -and $_.RequiresLocalSharedMemory})
    if (-not $targets.Count) { return }
    # Keep normal backup/login diagnostics if master cannot be consulted. Never infer absence from an open failure.
    try { $catalog=Get-AuthoritativeLocalSqlCatalog $targets[0] } catch { return }
    if ($null -eq $catalog) { return }
    $missing=@($targets | Where-Object {$_.Name -notin $catalog.Names} | Select-Object -ExpandProperty Name -Unique)
    if (-not $missing.Count) { return }
    if ($missing.Count -eq $targets.Count) {
        # Full can still save website files and IIS when all discovered local SQL catalogs are absent.
        $Plan.Databases=@($Plan.Databases | Where-Object {$_.Engine -ne 'SQLServer' -or -not $_.RequiresLocalSharedMemory})
        $issues=@($Plan.Issues | Where-Object {$_}) + @('Not present in the local SQL Server catalog: '+($missing -join ', ')+'.')
        $Plan | Add-Member -NotePropertyName Issues -NotePropertyValue $issues -Force
        return
    }
    Set-ExplicitLocalSqlExclusions $Plan $missing -CatalogConfirmed
}

function Test-SiteSqlConnections($Plan) {
    $targets=@($Plan.Databases | Where-Object {$_.Engine -eq 'SQLServer'})
    if (-not $targets.Count) {throw 'No SQL Server database was discovered for this target.'}
    foreach ($db in $targets) {
        try {
            $connection=Open-SqlBackupConnection $db
            try { $null=Get-SqlBackupConnectionIdentity $connection $db }
            finally {$connection.Dispose()}
            [pscustomobject]@{Database=$db.Name;Status='CONNECTED';Reason=''}
        } catch {
            [pscustomobject]@{Database=$db.Name;Status='FAILED';Reason=$_.Exception.Message}
        }
    }
}

function New-SqlServerBackup($Db,[string]$File) {
    $cn=Open-SqlBackupConnection $Db
    try {
        $identity=Get-SqlBackupConnectionIdentity $cn $Db
        $instance=$identity.Instance; $version=$identity.Version
        $cmd=$cn.CreateCommand()
        $serviceName=if ($instance) {'MSSQL$'+$instance} else {'MSSQLSERVER'}
        $service=Get-Service -Name $serviceName -ErrorAction Stop
        if ($service.Status -ne 'Running') {throw 'Local SQL Server service is not running.'}
        # Grant only the SQL service SID on the private, new, per-database directory.
        $sqlDir=Split-Path $File -Parent
        $sid=(New-Object Security.Principal.NTAccount('NT SERVICE',$serviceName)).Translate([Security.Principal.SecurityIdentifier])
        $acl=Get-Acl -LiteralPath $sqlDir
        $rule=New-Object Security.AccessControl.FileSystemAccessRule($sid,'Modify','ContainerInherit,ObjectInherit','None','Allow')
        $acl.AddAccessRule($rule);Set-Acl -LiteralPath $sqlDir -AclObject $acl
        $cmd.CommandText='SELECT CAST(SUM(CAST(size AS bigint)) AS bigint)*8192 FROM sys.database_files'
        $allocated=[long]$cmd.ExecuteScalar();Assert-FreeBytes $sqlDir (($MinFreeSpaceGB * 1GB)+3*$allocated)
        if (Test-Path -LiteralPath $File) {throw 'SQL backup target already exists.'}
        $quoted='['+$Db.Name.Replace(']',']]')+']'
        $cmd.CommandTimeout=7200
        $cmd.CommandText="BACKUP DATABASE $quoted TO DISK = @path WITH COPY_ONLY, CHECKSUM"
        $null=$cmd.Parameters.Add('@path',[Data.SqlDbType]::NVarChar,4000);$cmd.Parameters['@path'].Value=$File
        try {$null=$cmd.ExecuteNonQuery()} catch {throw "Database [$($Db.Name)]: SQL BACKUP failed (redacted). SQL Server login or service SID permissions may be insufficient."}
        $cmd.CommandText='RESTORE VERIFYONLY FROM DISK = @path WITH CHECKSUM'
        try {$null=$cmd.ExecuteNonQuery()} catch {throw "Database [$($Db.Name)]: SQL RESTORE VERIFYONLY failed (redacted); review SQL permissions and backup integrity."}
        return [pscustomobject]@{Engine='SQLServer';Version=$version}
    } finally {$cn.Dispose()}
}
function New-SqliteBackup($Db,[string]$File) {
    $sqlite=@(foreach ($folder in $ProgramFolders) {foreach ($sub in @('SQLite','sqlite-tools','SQLite3')) {$candidate=Join-Path $folder ($sub+'\sqlite3.exe');if (Test-Path -LiteralPath $candidate -PathType Leaf) {$candidate}}}) | Select-Object -First 1
    if (-not $sqlite) {throw 'sqlite3.exe not found in standard Program Files SQLite folders.'}
    Assert-FreeBytes $File (($MinFreeSpaceGB * 1GB)+3*(Get-Item -LiteralPath $Db.File).Length)
    $path=$File.Replace('\','/')
    if ($path.Contains("'") -or $path.Contains('"')) {throw 'Invalid SQLite destination.'}
    $null=Invoke-Checked $sqlite @('-batch','-readonly','-cmd','.timeout 10000',$Db.File,(".backup '"+$path+"'"))
    $out=Invoke-Checked $sqlite @('-batch','-readonly',$File,'PRAGMA integrity_check;')
    if (($out -join "`n").Trim() -ne 'ok') {throw 'SQLite integrity check failed.'}
    return [pscustomobject]@{Engine='SQLite';Version=''}
}
function Assert-FreeBytes([string]$Path,[long]$Minimum) {
    $device=[IO.Path]::GetPathRoot($Path).Substring(0,2)
    $drive=Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='"+$device+"'")
    if (-not $drive -or $drive.FreeSpace -lt $Minimum) {throw 'Insufficient free space on backup drive.'}
}
function Get-CmsFileCoverageNote([string]$Platform) {
    switch ($Platform) {
        'Drupal' { 'Drupal: files are limited to the resolved IIS physical root. Back up any external Composer vendor files, private uploads, and config-sync directory separately.' }
        'OpenCart' { 'OpenCart: files are limited to the resolved IIS physical root. Back up any external storage or separately mapped admin files separately.' }
    }
}
function Test-WebsiteArchive([string]$Archive,$Resolved,$Plan,[string]$Stage) {
    $required=@(switch ($Plan.Platform) {'WordPress' {'wp-config.php';'wp-includes\version.php'} 'Joomla' {'configuration.php';'administrator\index.php'} 'Drupal' {'sites\default\settings.php'} 'OpenCart' {
        'config.php'; if (Test-Path -LiteralPath (Join-Path $Resolved.Physical 'admin/config.php') -PathType Leaf) {'admin\config.php'}
    } 'Magento 2' {'app\etc\env.php'}})
    foreach ($name in @('web.config','.htaccess','.user.ini','appsettings.json','appsettings.Production.json')) {if (Test-Path -LiteralPath (Join-Path $Resolved.Physical $name) -PathType Leaf) {$required+=$name}}
    if ($required.Count) {
        $folder=Join-Path $Stage 'website-verify';New-Item -ItemType Directory -Path $folder | Out-Null
        foreach ($name in ($required | Select-Object -Unique)) {
            Push-Location -LiteralPath $folder
            try {$null=Invoke-Checked $rar @('x','-cfg-','-p-','-y','-idq',$Archive,$name)} finally {Pop-Location}
            $extracted=Join-Path $folder $name;$source=Join-Path $Resolved.Physical $name
            if (-not (Test-Path -LiteralPath $extracted -PathType Leaf)) {throw "Required archive file missing: $name"}
            if ((Get-FileHash -LiteralPath $extracted).Hash -ne (Get-FileHash -LiteralPath $source).Hash) {throw "Required file changed during backup: $name"}
        }
        Remove-Item -LiteralPath $folder -Recurse -Force
    }
}
function New-Rar([string]$Archive,[string]$Source,[string]$Mask,[switch]$Recurse) {
    $args=@('a','-cfg-','-ma5',"-m$CompressionLevel","-rr${RecoveryPercent}p",'-ep1','-p-','-y','-idq')
    if ($Recurse) {$args+='-r'}
    Push-Location -LiteralPath $Source
    try {$null=Invoke-Checked $rar ($args+@($Archive,$Mask))} finally {Pop-Location}
    $null=Invoke-Checked $rar @('t','-cfg-','-p-','-y','-idq',$Archive)
}
function Export-IISMetadata($Resolved,[string]$Stage) {
    $appcmd=Join-Path $env:windir 'System32\inetsrv\appcmd.exe'
    $dir=Join-Path $Stage 'IIS';New-Item -ItemType Directory -Path $dir | Out-Null
    $siteXml=Invoke-Checked $appcmd @('list','site',$Resolved.Site,'/config','/xml')
    [IO.File]::WriteAllLines((Join-Path $dir 'site.xml'),[string[]]$siteXml,$Utf8)
    $poolXml=Invoke-Checked $appcmd @('list','apppool',$Resolved.Pool,'/config','/xml')
    [IO.File]::WriteAllLines((Join-Path $dir 'apppool.xml'),[string[]]$poolXml,$Utf8)
    # Effective rewrite rules can contain secrets; archive remains private.
    $path=$Resolved.Site+'/'+$Resolved.SubPath
    $unavailable=New-Object 'System.Collections.Generic.List[string]'
    foreach ($section in @('system.webServer/rewrite/rules','system.webServer/handlers','system.webServer/security/ipSecurity','system.webServer/security/requestFiltering','system.webServer/security/access','system.webServer/security/authentication/anonymousAuthentication','system.webServer/security/authentication/windowsAuthentication','system.webServer/httpErrors','system.webServer/httpProtocol','system.webServer/defaultDocument')) {
        try {$out=Invoke-Checked $appcmd @('list','config',$path,"/section:$section",'/xml');[IO.File]::WriteAllLines((Join-Path $dir (($section -replace '/','-')+'.xml')),[string[]]$out,$Utf8)} catch {$unavailable.Add($section);Write-Warning "Optional IIS section unavailable: $section"}
    }
    $iisSite=$manager.Sites[$Resolved.Site]
    $bindings=@(foreach ($b in $iisSite.Bindings) {
        $thumb=$null;$store=$null;$flags=$null
        if ($b.Protocol -eq 'https') {try {if ($b.CertificateHash) {$thumb=[BitConverter]::ToString($b.CertificateHash).Replace('-','')};$store=$b.CertificateStoreName;$flags=[string]$b.SslFlags} catch {}}
        [pscustomobject]@{Protocol=$b.Protocol;BindingInformation=$b.BindingInformation;CertificateHash=$thumb;CertificateStore=$store;SslFlags=$flags}
    })
    $meta=@{Site=$Resolved.Site;SubPath=$Resolved.SubPath;PhysicalPath=$Resolved.Physical;ApplicationPool=$Resolved.Pool;Bindings=$bindings;UnavailableOptionalSections=@($unavailable.ToArray());RootSDDL=(Get-Acl -LiteralPath $Resolved.Physical).Sddl}
    [IO.File]::WriteAllText((Join-Path $dir 'metadata.json'),($meta | ConvertTo-Json -Depth 6),$Utf8)
    return $dir
}
function Invoke-Retention([string]$Dest,[string]$Mode) {
    # V4 manages only its own validated manifests. V2/V3 are never removed.
    $items=@(foreach ($mf in (Get-ChildItem -LiteralPath (Join-Path $Dest 'Manifests') -Filter 'v4-*.json' -File | Sort-Object Name -Descending)) {
        if ($mf.Name -notmatch '^v4-(\d{8}-\d{6}-\d{3})\.json$') {continue}
        $stamp=$Matches[1];Assert-NoReparsePath $mf.FullName
        $m=Get-Content -LiteralPath $mf.FullName -Raw | ConvertFrom-Json
        if ($m.Status -ne $Mode -or $m.Timestamp -ne $stamp) {continue}
        # Legacy V4 Full and FilesOnly statuses remain compatible. New modes have separate statuses.
        if ($m.Mode -and (Get-ModeStatus ([string]$m.Mode)) -ne $Mode) {throw 'Backup mode/status mismatch; retention suspended.'}
        $date=[datetime]::ParseExact($stamp,'yyyyMMdd-HHmmss-fff',[Globalization.CultureInfo]::InvariantCulture)
        $paths=@(foreach ($a in $m.Archives) {
            if ($a.Folder -notin @('Database','Website','IIS') -or $a.Name -notmatch ('^[A-Za-z0-9._-]+-'+[regex]::Escape($stamp)+'\.rar$')) {throw 'Unexpected retention archive name.'}
            if (($Mode -eq 'DATABASE_ONLY' -and $a.Folder -ne 'Database') -or ($Mode -eq 'IIS_ONLY' -and $a.Folder -ne 'IIS') -or ($Mode -eq 'FILES_ONLY' -and $a.Folder -eq 'Database')) {throw 'Unexpected archive category; retention suspended.'}
            $path=Join-Path (Join-Path $Dest $a.Folder) $a.Name
            Assert-NoReparsePath $path;Assert-NoReparsePath "$path.sha256"
            if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or -not (Test-Path -LiteralPath "$path.sha256" -PathType Leaf)) {throw 'Incomplete older backup; retention suspended.'}
            $path
        })
        if ($paths.Count -eq 0) {continue}
        [pscustomobject]@{Manifest=$mf.FullName;Paths=$paths;Day=$date.ToString('yyyyMMdd');Week=$date.Date.AddDays(-(([int]$date.DayOfWeek+6)%7)).ToString('yyyyMMdd');Month=$date.ToString('yyyyMM')}
    })
    $keep=@{}
    foreach ($policy in @(@{K='Day';N=$DailyRetention},@{K='Week';N=$WeeklyRetention},@{K='Month';N=$MonthlyRetention})) {
        foreach ($g in ($items | Group-Object -Property $policy.K | Sort-Object Name -Descending | Select-Object -First $policy.N)) {
            # Keep all intraday database-only runs during the daily retention window.
            if ($Mode -eq 'DATABASE_ONLY' -and $policy.K -eq 'Day') {foreach ($entry in $g.Group) {$keep[$entry.Manifest]=$true}}
            else {$keep[$g.Group[0].Manifest]=$true}
        }
    }
    foreach ($item in $items) {
        if (-not $keep.ContainsKey($item.Manifest)) {
            foreach ($f in $item.Paths) {Remove-Item -LiteralPath $f,"$f.sha256" -Force}
            Remove-Item -LiteralPath $item.Manifest -Force
        }
    }
}
function Write-StatusFile([string]$Path,[string]$Json) {
    Assert-NoReparsePath $Path
    $temp=Join-Path (Split-Path $Path -Parent) ('status-'+[guid]::NewGuid().ToString('N')+'.tmp')
    try {
        [IO.File]::WriteAllText($temp,$Json,$Utf8)
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            $old=$temp+'.old';[IO.File]::Replace($temp,$Path,$old);Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue
        }
        elseif (Test-Path -LiteralPath $Path) {throw 'Status destination is not a file.'}
        else {[IO.File]::Move($temp,$Path)}
    } finally {if (Test-Path -LiteralPath $temp) {Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue}}
}
function Get-ModeStatus([string]$Mode) {
    switch ($Mode) {
        'Full' {'SUCCESS'}
        'FilesOnly' {'FILES_ONLY'}
        'DatabaseOnly' {'DATABASE_ONLY'}
        'IISOnly' {'IIS_ONLY'}
        default {throw 'Invalid backup mode.'}
    }
}
function Get-ModeStatusName([string]$Mode) {
    switch ($Mode) {
        'Full' {'last-status.json'}
        'FilesOnly' {'last-files-only-status.json'}
        'DatabaseOnly' {'last-database-only-status.json'}
        'IISOnly' {'last-iis-only-status.json'}
        default {throw 'Invalid backup mode.'}
    }
}
function Invoke-SiteBackup($Resolved,$Plan,[string]$Dest) {
    $taskName='PD-Backup-'+$Resolved.Site;if ($Resolved.SubPath) {$taskName+='-'+$Resolved.SubPath.Replace('/','-')}
    $mutex=New-Object Threading.Mutex($false,('Global\PDWebsiteBackup-'+($taskName.ToLowerInvariant() -replace '[^a-zA-Z0-9_-]','_')))
    $locked=$false;$stage=$null;$stageCreated=$false;$committed=$false;$created=New-Object 'System.Collections.Generic.List[string]';$stamp=Get-Date -Format 'yyyyMMdd-HHmmss-fff';$log=$null;$statusFile=$null;$logReady=$false;$statusSafe=$false
    function Log([string]$Message) { $line="$(Get-Date -Format o) $Message";Add-Content -LiteralPath $log -Value $line -Encoding UTF8;Write-Host $line }
    try {
        try {$locked=$mutex.WaitOne(0)} catch [Threading.AbandonedMutexException] {$locked=$true}
        if (-not $locked) {throw 'Backup already running.'}
        Initialize-PrivateDirectory $Dest
        foreach ($f in @('Database','Website','IIS','Logs','Work','Manifests')) {Initialize-PrivateDirectory (Join-Path $Dest $f)}
        $log=Join-Path $Dest "Logs\v4-$stamp.log"
        $statusName=Get-ModeStatusName $BackupMode
        $statusFile=Join-Path $Dest $statusName;Assert-NoReparsePath $statusFile;$statusSafe=$true
        if (Test-Path -LiteralPath $log) {throw 'Log path collision.'}
        $logReady=$true
        Log "BACKUP STARTED ($BackupMode)"
        $stage=Join-Path (Join-Path $Dest 'Work') $stamp;Assert-NoReparsePath $stage;New-Item -ItemType Directory -Path $stage | Out-Null;$stageCreated=$true
        Assert-FreeBytes $Dest ($MinFreeSpaceGB * 1GB)
        if ($BackupMode -in @('Full','FilesOnly')) {
            $bytes=(Get-ChildItem -LiteralPath $Resolved.Physical -Recurse -File -Force | Measure-Object Length -Sum).Sum
            Assert-FreeBytes $Dest (($MinFreeSpaceGB * 1GB)+2*$bytes)
        }
        $archives=New-Object 'System.Collections.Generic.List[object]'
        $cachePending=New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
        $idx=0
        foreach ($db in $Plan.Databases) {
            $idx++;$safe=($db.Name -replace '[^A-Za-z0-9._-]','_');if (-not $safe) {$safe='database'}
            $safe=$safe.Substring(0,[Math]::Min(70,$safe.Length))
            $name="db-$idx-$safe-$stamp.rar";$arc=Join-Path $stage $name
            $reuse=$null;$dbInfo=$null
            if ($script:DatabaseCache.ContainsKey($db.Key)) {
                $old=$script:DatabaseCache[$db.Key]
                if ((Test-Path -LiteralPath $old.Path -PathType Leaf) -and (Get-FileHash -LiteralPath $old.Path).Hash -eq $old.Hash) {
                    Copy-Item -LiteralPath $old.Path -Destination $arc
                    $null=Invoke-Checked $rar @('t','-cfg-','-p-','-y','-idq',$arc)
                    $reuse=$old.Site;$dbInfo=$old.Info;Log "Reused verified shared database archive: $($db.Name)"
                }
            }
            if (-not $reuse) {
                $ext=switch ($db.Engine) {'SQLServer' {'bak'} 'SQLite' {'sqlite'} default {'sql'}}
                $dbStage=Join-Path $stage "db-$idx";New-Item -ItemType Directory -Path $dbStage | Out-Null
                $raw=Join-Path $dbStage ("database.$ext")
                Assert-FreeBytes $Dest ($MinFreeSpaceGB * 1GB)
                Log "Starting $($db.Engine) database $($db.Name)"
                $dbInfo=switch ($db.Engine) {'MySQL' {New-MySqlDump $db $dbStage $raw} 'SQLServer' {New-SqlServerBackup $db $raw} 'SQLite' {New-SqliteBackup $db $raw} default {throw 'Unsupported engine.'}}
                if (-not $dbInfo) {throw 'Database backup result unavailable.'}
                if (-not (Test-Path -LiteralPath $raw -PathType Leaf) -or (Get-Item -LiteralPath $raw).Length -eq 0) {throw 'Database backup missing or empty.'}
                Assert-FreeBytes $Dest (($MinFreeSpaceGB * 1GB)+2*(Get-Item -LiteralPath $raw).Length)
                New-Rar $arc $dbStage ([IO.Path]::GetFileName($raw))
                $verify=Join-Path $stage "verify-$idx";New-Item -ItemType Directory -Path $verify | Out-Null
                Push-Location -LiteralPath $verify
                try {$null=Invoke-Checked $rar @('e','-cfg-','-p-','-y','-idq',$arc)} finally {Pop-Location}
                if ((Get-FileHash -LiteralPath $raw).Hash -ne (Get-FileHash -LiteralPath (Join-Path $verify ([IO.Path]::GetFileName($raw)))).Hash) {throw 'Database extraction checksum mismatch.'}
                Remove-Item -LiteralPath $dbStage -Recurse -Force;Remove-Item -LiteralPath $verify -Recurse -Force
            }
            $hash=(Get-FileHash -LiteralPath $arc).Hash
            $archives.Add([pscustomobject]@{Folder='Database';Name=$name;Database=$db.Name;Engine=$dbInfo.Engine;ServerVersion=$dbInfo.Version;Bytes=(Get-Item -LiteralPath $arc).Length;SHA256=$hash;ReusedFrom=$reuse})
            $cachePending[$db.Key]=@{Path=(Join-Path (Join-Path $Dest 'Database') $name);Hash=$hash;Site=($Resolved.Site+'/'+$Resolved.SubPath);Info=$dbInfo}
        }
        if ($BackupMode -in @('Full','FilesOnly')) {
            $name="website-files-$stamp.rar";$arc=Join-Path $stage $name
            Log 'Creating website archive';New-Rar $arc $Resolved.Physical '*' -Recurse
            Test-WebsiteArchive $arc $Resolved $Plan $stage
            $archives.Add([pscustomobject]@{Folder='Website';Name=$name;Bytes=(Get-Item -LiteralPath $arc).Length;SHA256=(Get-FileHash -LiteralPath $arc).Hash})
        }
        if ($BackupMode -ne 'DatabaseOnly') {
            $iis=Export-IISMetadata $Resolved $stage;$name="iis-config-$stamp.rar";$arc=Join-Path $stage $name
            New-Rar $arc $iis '*' -Recurse
            $archives.Add([pscustomobject]@{Folder='IIS';Name=$name;Bytes=(Get-Item -LiteralPath $arc).Length;SHA256=(Get-FileHash -LiteralPath $arc).Hash})
        }
        if ($archives.Count -eq 0) {throw 'No archives produced for the requested mode.'}
        foreach ($a in $archives) {
            $file=Join-Path (Join-Path $Dest $a.Folder) $a.Name
            if ((Test-Path -LiteralPath $file) -or (Test-Path -LiteralPath "$file.sha256")) {throw 'Archive collision.'}
            Move-Item -LiteralPath (Join-Path $stage $a.Name) -Destination $file;$created.Add($file)
            $created.Add("$file.sha256");Set-Content -LiteralPath "$file.sha256" -Value ($a.SHA256+'  '+$a.Name) -Encoding ASCII
        }
        $resultStatus=Get-SiteResultStatus $BackupMode $Plan
        $reason=Get-DatabaseCoverageWarning $Plan
        $coverage=if ($DatabaseOnly) {'Discovered databases only; no website files or IIS export.'} elseif ($IISOnly) {'IIS configuration only; no website archive or database backups.'} elseif ($FilesOnly) {'Explicit local files and IIS only; databases not requested.'} elseif ($Plan.Platform -eq 'ReverseProxy') {'Local files and IIS only; upstream application excluded.'} elseif ($Plan.Platform -eq 'Static') {'Local static files and IIS only.'} else {'Local files, IIS and discovered databases; no cross-system snapshot.'}
        if ($reason) { $coverage='Website files and IIS configuration; database coverage is incomplete. '+$reason }
        if ($BackupMode -in @('Full','FilesOnly')) {
            $cmsCoverage=Get-CmsFileCoverageNote $Plan.Platform
            if ($cmsCoverage) { $coverage+=' '+$cmsCoverage }
        }
        $manifest=[ordered]@{Version='4.9';Mode=$BackupMode;Status=$resultStatus;Timestamp=$stamp;BackupDate=(Get-Date).ToString('o');Site=$Resolved.Site;ApplicationPath=$Resolved.SubPath;Platform=$Plan.Platform;Coverage=$coverage;Compression='RAR5 Best';RecoveryPercent=$RecoveryPercent;ArchiveTest='PASS';Archives=@($archives.ToArray());Log=$log}
        if ($reason) {
            $manifest['Reason']=$reason
            $manifest['Retention']='SKIPPED_PARTIAL'
        }
        $mf=Join-Path (Join-Path $Dest 'Manifests') "v4-$stamp.json";if (Test-Path -LiteralPath $mf) {throw 'Manifest collision.'};$created.Add($mf)
        [IO.File]::WriteAllText($mf,($manifest | ConvertTo-Json -Depth 8),$Utf8);$committed=$true
        foreach ($key in $cachePending.Keys) {$script:DatabaseCache[$key]=$cachePending[$key]}
        if ($resultStatus -eq 'PARTIAL') { Log $reason }
        else { try {Invoke-Retention $Dest $resultStatus;$manifest['Retention']='PASS'} catch {$manifest['Retention']='WARNING';Log 'Retention suspended or failed; backup preserved.'} }
        Write-StatusFile $statusFile ($manifest | ConvertTo-Json -Depth 8)
        Log "BACKUP $resultStatus"
    } catch {
        if (-not $committed) {foreach ($f in $created) {Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue}}
        $failure=$_.Exception.Message
        if ($logReady) {try {Log ('BACKUP FAILED: '+$failure)} catch {}}
        if ($statusSafe) {try {Write-StatusFile $statusFile (@{Version='4.9';Mode=$BackupMode;Status='FAILED';Timestamp=$stamp;Log=$log;Error=$failure}|ConvertTo-Json)} catch {}}
        throw
    } finally {if ($stageCreated -and $stage -and (Test-Path -LiteralPath $stage)) {Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue};if ($locked) {$mutex.ReleaseMutex()};$mutex.Dispose()}
}
function Get-IISDiscoveryTargets($Manager) {
    $found=New-Object 'System.Collections.Generic.List[string]'
    foreach ($site in $Manager.Sites) {
        foreach ($app in $site.Applications) {
            $target=if ($app.Path -eq '/') {$site.Name} else {$site.Name+$app.Path};$found.Add($target)
            foreach ($vd in $app.VirtualDirectories) {if ($vd.Path -ne '/') {$found.Add($site.Name+$app.Path.TrimEnd('/')+$vd.Path)}}
        }
    }
    $initial=@($found.ToArray() | Sort-Object -Unique)
    foreach ($target in $initial) {
        try {
            $r=Resolve-IISWebsite $target $Manager
            if ((Test-Path -LiteralPath (Join-Path $r.Physical 'wp-config.php')) -or (Test-Path -LiteralPath (Join-Path $r.Physical 'configuration.php'))) {continue}
            $front=@([pscustomobject]@{Path=$r.Physical;Target=$target;Depth=0})
            while ($front.Count) {
                $node=$front[0];$front=@($front | Select-Object -Skip 1)
                if ($node.Depth -ge 2) {continue}
                foreach ($d in (Get-ChildItem -LiteralPath $node.Path -Directory -Force -ErrorAction Stop)) {
                    if ($d.Attributes -band [IO.FileAttributes]::ReparsePoint -or $d.Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._ -]*$') {continue}
                    $child=$node.Target+'/'+$d.Name
                    if ((Test-Path -LiteralPath (Join-Path $d.FullName 'wp-config.php')) -or (Test-Path -LiteralPath (Join-Path $d.FullName 'configuration.php'))) {$found.Add($child)}
                    elseif ($d.Name -notin @('bin','App_Data','node_modules','images','uploads','assets','logs','cache','wp-content','wp-admin','wp-includes')) {$front+= [pscustomobject]@{Path=$d.FullName;Target=$child;Depth=($node.Depth+1)}}
                }
            }
        } catch {Write-Warning "Discovery of child folders incomplete for $target."}
    }
    return @($found.ToArray() | Sort-Object -Unique)
}
function Write-CentralReport($Summary,[int]$Failures) {
    $root=Join-Path $env:ProgramData 'PDWebsiteBackup'
    Initialize-PrivateDirectory $root
    $reports=Join-Path $root 'Reports';Initialize-PrivateDirectory $reports
    $name='run-'+(Get-Date -Format 'yyyyMMdd-HHmmss-fff')+'-'+[guid]::NewGuid().ToString('N').Substring(0,8)+'.json'
    $report=Join-Path $reports $name
    $partialCount=@($Summary | Where-Object {$_.Status -eq 'PARTIAL'}).Count
    [IO.File]::WriteAllText($report,(@{Version='4.9';Mode=$BackupMode;Partial=$partialCount;Date=(Get-Date).ToString('o');BackupBase=$BackupBase;Failures=$Failures;Sites=@($Summary)} | ConvertTo-Json -Depth 8),$Utf8)
    Write-Host "Central report: $report"
}
function Show-CentralStatus {
    $reports=Join-Path $env:ProgramData 'PDWebsiteBackup\Reports'
    if (-not (Test-Path -LiteralPath $reports -PathType Container)) {Write-Host 'No V4 backup reports yet. Discovery and WhatIf do not create reports; legacy V2 reports are separate.';return}
    Assert-ProtectedDirectory $reports
    $latest=@{}
    foreach ($f in (Get-ChildItem -LiteralPath $reports -Filter 'run-*.json' -File | Sort-Object Name -Descending)) {
        Assert-NoReparsePath $f.FullName
        try {$report=Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json} catch {Write-Warning 'Unreadable central report.';continue}
        if ($report.BackupBase -ine $BackupBase) {continue}
        foreach ($r in $report.Sites) {
            $mode=if ($r.Mode) {[string]$r.Mode} elseif ($report.Mode) {[string]$report.Mode} elseif ($r.Status -eq 'FILES_ONLY') {'FilesOnly'} elseif ($r.Status -eq 'SUCCESS') {'Full'} else {'LegacyUnknown'}
            if ($mode -notin @('Full','FilesOnly','DatabaseOnly','IISOnly','LegacyUnknown')) {continue}
            if (($FilesOnly -or $DatabaseOnly -or $IISOnly) -and $mode -ne $BackupMode) {continue}
            $reportKey=$r.Site+'|'+$mode
            if (-not $latest.ContainsKey($reportKey)) {
                $health=$r.Status;$age=[math]::Round(((Get-Date)-([datetimeoffset]::Parse([string]$report.Date).LocalDateTime)).TotalHours,1)
                if ($mode -ne 'LegacyUnknown' -and $r.Destination -and
                    ($health -eq (Get-ModeStatus $mode) -or ($mode -eq 'Full' -and $health -eq 'PARTIAL'))) {
                    $expected=$health
                    $sf=Join-Path $r.Destination (Get-ModeStatusName $mode)
                    try {
                        Assert-NoReparsePath $sf
                        $m=Get-Content -LiteralPath $sf -Raw | ConvertFrom-Json
                        if ($m.Status -ne $expected -or ($m.Mode -and $m.Mode -ne $mode)) {$health='LATEST SITE RUN FAILED'}
                        elseif ($m.Archives) {
                            foreach ($a in $m.Archives) {
                                if ($a.Folder -notin @('Database','Website','IIS') -or $a.Name -notmatch '^[A-Za-z0-9._-]+\.rar$') {$health='INVALID MANIFEST';break}
                                $path=Join-Path (Join-Path $r.Destination $a.Folder) $a.Name
                                if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or -not (Test-Path -LiteralPath "$path.sha256" -PathType Leaf)) {$health='MISSING ARCHIVE';break}
                            }
                        } else {$health='NON-V4 STATUS'}
                    } catch {$health='STATUS UNAVAILABLE'}
                    if ($health -eq 'SUCCESS' -and $mode -eq 'Full' -and $age -gt 30) {$health='STALE'}
                }
                $latest[$reportKey]=[pscustomobject]@{Site=$r.Site;Mode=$mode;Status=$health;LastReport=$report.Date;AgeHours=$age;Destination=$r.Destination;Reason=$r.Reason}
            }
        }
    }
    $latest.Values | Sort-Object Site,Mode | Format-Table -AutoSize -Wrap
}
# Main
try {
    if (-not [Environment]::Is64BitProcess) {throw 'Use 64-bit Windows PowerShell.'}
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
    $principal=New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {throw 'Run as Administrator or SYSTEM.'}
    if ($InteractiveRun) {
        Write-Host "`n===== PD WEBSITE BACKUP V4.9 =====" -ForegroundColor Cyan
        Add-Type -Path (Join-Path $env:windir 'System32\inetsrv\Microsoft.Web.Administration.dll')
        $promptManager=New-Object Microsoft.Web.Administration.ServerManager
        try {
            Write-Host 'Available IIS sites and discovered applications:'
            Get-IISDiscoveryTargets $promptManager | ForEach-Object {Write-Host "  $_"}
        } finally {$promptManager.Dispose()}
        do {
            $answer=Read-Host 'Enter IIS site(s) or site/app, comma separated (* for all; Q to quit)'
            if ($answer -eq 'Q') {exit 0}
            $Sites=@($answer -split ',' | ForEach-Object {$_.Trim()} | Where-Object {$_})
            if (-not $Sites.Count) {Write-Warning 'Enter at least one target.'}
        } until ($Sites.Count)
        do {
            $answer=Read-Host 'Enter local backup path [D:\backup] (Q to quit)'
            if ($answer -eq 'Q') {exit 0}
            $BackupBase=if ([string]::IsNullOrWhiteSpace($answer)) {'D:\backup'} else {$answer.Trim()}
            $validPath=$BackupBase -match '^[A-Za-z]:\\'
            if ($validPath) {
                try {$BackupBase=[IO.Path]::GetFullPath($BackupBase);Assert-NoReparsePath $BackupBase} catch {$validPath=$false}
            }
            if (-not $validPath) {Write-Warning 'Enter a valid absolute local path without reparse points.'}
        } until ($validPath)
        Write-Host "`n1. Full: website files + IIS + databases when resolved"
        Write-Host '2. FilesOnly: website files + IIS'
        Write-Host '3. DatabaseOnly: databases only'
        Write-Host '4. IISOnly: IIS configuration only'
        do {
            $choice=Read-Host 'Choose backup mode (1-4; Q to quit)'
            if ($choice -eq 'Q') {exit 0}
            if ($choice -notin @('1','2','3','4')) {Write-Warning 'Choose 1, 2, 3 or 4.'}
        } until ($choice -in @('1','2','3','4'))
        $FilesOnly=($choice -eq '2')
        $DatabaseOnly=($choice -eq '3')
        $IISOnly=($choice -eq '4')
    }
    if (@(@($FilesOnly,$DatabaseOnly,$IISOnly) | Where-Object {$_}).Count -gt 1) {throw 'Choose only one of -FilesOnly, -DatabaseOnly or -IISOnly.'}
    if ($TestSqlConnection -and ($Discover -or $WhatIf -or $FilesOnly -or $DatabaseOnly -or $IISOnly -or $ShowStatus)) {
        throw 'Use -TestSqlConnection by itself with explicit IIS site names.'
    }
    if (($TestSqlConnection -or $LocalSqlWindowsAuth) -and (-not $Sites.Count -or (($Sites -join ',') -split ',' | ForEach-Object {$_.Trim()}) -contains '*')) {
        throw 'Specify explicit IIS site names for SQL testing or local SQL mode; wildcard is not supported.'
    }
    if ($LocalSqlWindowsAuth -and ($FilesOnly -or $IISOnly -or $ShowStatus)) {
        throw '-LocalSqlWindowsAuth requires a mode that uses SQL Server.'
    }
    if ($PSBoundParameters.ContainsKey('ExcludeLocalSqlDatabase')) {
        $explicitSites=@($Sites | ForEach-Object {$_ -split ','} | ForEach-Object {$_.Trim()} | Where-Object {$_})
        if (-not $LocalSqlWindowsAuth -or $explicitSites.Count -ne 1 -or $explicitSites[0] -eq '*' -or $DatabaseOnly -or $Discover) {
            throw '-ExcludeLocalSqlDatabase requires -LocalSqlWindowsAuth, one explicit site, and Full, -WhatIf, or -TestSqlConnection.'
        }
        if (-not @($ExcludeLocalSqlDatabase | Where-Object {$_}).Count) { throw 'At least one explicit SQL database name is required.' }
    }
    $BackupMode=if ($FilesOnly) {'FilesOnly'} elseif ($DatabaseOnly) {'DatabaseOnly'} elseif ($IISOnly) {'IISOnly'} else {'Full'}
    if ($BackupBase -notmatch '^[A-Za-z]:\\') {throw 'BackupBase must be an absolute local path.'}
    $BackupBase=[IO.Path]::GetFullPath($BackupBase);Assert-NoReparsePath $BackupBase
    if ($ShowStatus) {Show-CentralStatus;exit 0}
    $ProgramFolders=@($env:ProgramW6432,$env:ProgramFiles,${env:ProgramFiles(x86)}) | Where-Object {$_} | Sort-Object -Unique
    $rar=$ProgramFolders | ForEach-Object {Join-Path $_ 'WinRAR\rar.exe'} | Where-Object {Test-Path -LiteralPath $_ -PathType Leaf} | Select-Object -First 1
    if (-not $rar -and -not ($Discover -or $WhatIf -or $TestSqlConnection)) {
        foreach ($folder in $ProgramFolders) {
            $candidate=Get-ChildItem -LiteralPath $folder -Filter 'rar.exe' -Recurse -File -ErrorAction SilentlyContinue | Where-Object {$_.VersionInfo.ProductName -match 'WinRAR'} | Select-Object -First 1
            if ($candidate) {$rar=$candidate.FullName;break}
        }
    }
    if (-not $rar -and -not ($Discover -or $WhatIf -or $TestSqlConnection)) {throw 'rar.exe not found in Program Files\WinRAR.'}
    Add-Type -AssemblyName System.Data
    Add-Type -Path (Join-Path $env:windir 'System32\inetsrv\Microsoft.Web.Administration.dll')
    $manager=New-Object Microsoft.Web.Administration.ServerManager
    $failed=0;$summary=@();$script:DatabaseCache=New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    try {
        $targets=@($Sites | ForEach-Object {$_ -split ','} | ForEach-Object {$_.Trim()} | Where-Object {$_} | Select-Object -Unique)
        if ($targets -contains '*' -or ($Discover -and -not $targets.Count)) {
            $targets=@(Get-IISDiscoveryTargets $manager)
        }
        if (-not $targets.Count) {throw 'Specify site names or -Discover.'}
        foreach ($target in $targets) {
            $r=$null;$dest='';$plan=$null;$names=''
            try {
                $r=Resolve-IISWebsite $target $manager
                if ($TestSqlConnection) {
                    $plan=Get-SiteBackupPlan $r $manager 'DatabaseOnly'
                    if ($LocalSqlWindowsAuth) { Set-LocalSqlWindowsAuth $plan $env:COMPUTERNAME }
                    if ($ExcludeLocalSqlDatabase.Count) {
                        Set-ExplicitLocalSqlExclusions $plan $ExcludeLocalSqlDatabase
                    }
                    if ($LocalSqlWindowsAuth) {
                        Set-LocalSqlCatalogCoverage $plan
                        $coverageWarning=Get-DatabaseCoverageWarning $plan
                        if ($coverageWarning) { Write-Warning $coverageWarning }
                    }
                    $checks=@(Test-SiteSqlConnections $plan)
                    Write-Host "${target}: SQL connection test only; no backup was created."
                    $checks | Format-Table Database,Status,Reason -AutoSize -Wrap
                    if (@($checks | Where-Object {$_.Status -eq 'FAILED'}).Count) { $failed++ }
                    continue
                }
                $dest=Join-Path $BackupBase $r.Site;if ($r.SubPath) {$dest=Join-Path $dest ($r.SubPath.Replace('/','\'))}
                $dest=[IO.Path]::GetFullPath($dest);$src=$r.Physical.TrimEnd('\')+'\';$dst=$dest.TrimEnd('\')+'\'
                if ($src.StartsWith($dst,[StringComparison]::OrdinalIgnoreCase) -or $dst.StartsWith($src,[StringComparison]::OrdinalIgnoreCase)) {throw 'Source and backup paths overlap.'}
                Assert-NoReparsePath $dest
                if ($BackupMode -ne 'IISOnly') {Assert-NoReparseTree $r.Physical}
                $plan=Get-SiteBackupPlan $r $manager $BackupMode -DiscoveryOnly:$Discover
                if ($LocalSqlWindowsAuth) { Set-LocalSqlWindowsAuth $plan $env:COMPUTERNAME }
                if ($ExcludeLocalSqlDatabase.Count) { Set-ExplicitLocalSqlExclusions $plan $ExcludeLocalSqlDatabase }
                if ($LocalSqlWindowsAuth -and $BackupMode -eq 'Full' -and -not ($Discover -or $WhatIf)) { Set-LocalSqlCatalogCoverage $plan }
                $names=(@($plan.Databases | ForEach-Object {
                    if ($_.Engine -eq 'MySQL') {"MySQL/MariaDB:$($_.Name)@$($_.Host):$($_.Port)"}
                    elseif ($_.Engine -eq 'SQLServer') {"SQLServer:$($_.Name)@$($_.Server)"}
                    else {"$($_.Engine):$($_.Name)"}
                }) -join ', ')
                Write-Host "`n$target | $($r.Physical) | $($plan.Platform) | $names" -ForegroundColor Cyan
                Write-Host "IIS application pool: $($r.Pool)"
                if ($BackupMode -in @('Full','FilesOnly')) {
                    $cmsCoverage=Get-CmsFileCoverageNote $plan.Platform
                    if ($cmsCoverage) { Write-Warning $cmsCoverage }
                }
                if ($r.PhpHandlers.Count) {Write-Host "PHP handler candidates (IIS order): $($r.PhpHandlers.Count); first: $($r.PhpHandlers[0])"}
                $reason=Get-DatabaseCoverageWarning $plan
                if ($reason) { Write-Warning $reason }
                if (-not ($Discover -or $WhatIf -or $TestSqlConnection)) { Invoke-SiteBackup $r $plan $dest }
                $resultStatus=Get-SiteResultStatus $BackupMode $plan -PlanOnly:($Discover -or $WhatIf -or $TestSqlConnection)
                $summary+=[pscustomobject]@{Site=$target;Mode=$BackupMode;Platform=$plan.Platform;Databases=$names;Status=$resultStatus;Destination=$dest;Reason=$reason}
            } catch {$failed++;Write-Warning "$target : $($_.Exception.Message)";$summary+=[pscustomobject]@{Site=$target;Mode=$BackupMode;Platform=if ($plan) {$plan.Platform} else {'Unresolved'};Databases=if ($plan) {$names} else {''};Status=if ($Discover -or $WhatIf -or $TestSqlConnection) {'UNRESOLVED'} else {'FAILED'};Destination=$dest;Reason=$_.Exception.Message}}
        }
    } finally {$manager.Dispose()}
    $summary | Format-Table -AutoSize -Wrap
    if (-not ($Discover -or $WhatIf -or $TestSqlConnection)) {try {Write-CentralReport $summary $failed} catch {Write-Warning 'Central report write failed; review ProgramData permissions.';$failed++}}
    if ($failed) {exit 1};exit 0
} catch {Write-Warning $_.Exception.Message;exit 1}
