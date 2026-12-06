# PD Website Backup (IIS) — V4.3

Standalone website and database backup utility for Windows IIS. It is separate from the allSQLbackup application and does not require building that application.

## Requirements

- 64-bit Windows PowerShell 5.1, running as Administrator or SYSTEM.
- IIS with Microsoft.Web.Administration available.
- WinRAR command-line executable (rar.exe) installed under Program Files.
- Compatible MySQL/MariaDB dump/client utilities or sqlite3.exe, where applicable.
- For SQL Server, sufficient database privileges to run BACKUP DATABASE and RESTORE VERIFYONLY. The SQL instance must run on the same Windows machine as the script.
- A local absolute backup path on NTFS with sufficient free space. The script checks paths and permissions and rejects reparse points.

## Quick start

Copy BackupWebsite.ps1 to an administrator-controlled directory, for example C:\ProgramData\PDWebsiteBackup. Do not allow ordinary users or IIS application pools to modify this script, especially if scheduled as SYSTEM.

Run discovery first:

```powershell
.\BackupWebsite.ps1 -Discover
.\BackupWebsite.ps1 'example.com,example.org/app' 'D:\backup' -WhatIf
```

Both modes inspect IIS and configuration without database logins or backup writes. PLAN means discovery succeeded, not that backup or restore has been tested. UNRESOLVED requires investigation.

Run an actual backup:

```powershell
.\BackupWebsite.ps1 'example.com' 'D:\backup'
.\BackupWebsite.ps1 'example.com,example.org/app' 'D:\backup'
```

The first argument accepts IIS site names and optional application/virtual-directory/subfolder paths. Quote comma-separated targets when invoking from Task Scheduler. The second argument is the backup root (default D:\backup).

Other modes:

```powershell
.\BackupWebsite.ps1 '*' 'D:\backup'
.\BackupWebsite.ps1 'example.com' 'D:\backup' -FilesOnly
.\BackupWebsite.ps1 -Status
.\BackupWebsite.ps1 -Status -BackupBase 'D:\backup'
```

Use the wildcard only after reviewing discovery results. Explicitly schedule independently mapped child applications or directories as needed; the parent backup is not proof of child database coverage. FilesOnly deliberately omits database backups and is not equivalent to a full backup.

## Supported discovery and backup

- Joomla and WordPress: standard literal PHP configuration, without executing website PHP code.
- ASP.NET Framework: explicit connection strings in configuration.
- ASP.NET Core: explicit JSON configuration and supported IIS environment overrides.
- SQL Server: native COPY_ONLY, CHECKSUM backups and RESTORE VERIFYONLY WITH CHECKSUM. The connected server's actual machine name is checked to determine whether it is local; an IP address is not automatically considered remote. A separate remote SQL host needs a different backup destination/agent strategy.
- MySQL/MariaDB: compatible native dump tools.
- SQLite: online backup using sqlite3.
- Recognized static sites and reverse proxies: local files and IIS configuration.
- Multiple explicit databases per application; repeated database dumps can be reused within a run.

Dynamic, encrypted or externally supplied connection strings may be unresolved. Do not assume an application has no database just because discovery finds none. Application database credentials must have the necessary backup permissions; Windows integrated authentication uses the account running the script.

## Output and retention

Each target has a separate destination, for example:

```text
D:\backup\example.org\app\
    Database\
    Website\
    IIS\
    Logs\
    Manifests\
    Work\
    last-status.json
```

Archives are separate RAR files (RAR5 Best, recovery record 3%) with SHA256 sidecars. The script tests archives and records results in manifests and logs. Central V4 reports are under %ProgramData%\PDWebsiteBackup\Reports.

Retention is 14 daily, 8 weekly and 6 monthly successful backup periods, with overlapping periods retained only once. Legacy V2/V3 archives are preserved by V4 retention. Inspect the first successful backup and subsequent retention runs before relying on automatic cleanup.

## Windows Task Scheduler

Create a daily task with an account that can access IIS, the backup destination and all databases. SYSTEM with highest privileges is one option for a suitably configured local server; it does not automatically confer SQL Server permissions.

- Program: C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe
- Arguments: -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\ProgramData\PDWebsiteBackup\BackupWebsite.ps1" "example.com,example.org/app" "D:\backup"
- Start in: C:\ProgramData\PDWebsiteBackup
- Run whether user is logged on or not.
- Start when available.
- If already running: do not start a new instance.

The script itself does not create scheduled tasks. Avoid overlapping legacy and new tasks for the same website. Keep the existing working schedule until the new backup has passed an actual test.

Exit code 0 indicates no reported failures; exit code 1 indicates at least one failure. Inspect last-status.json, the central report and the logs for details. Discovery exits with failure if any target remains unresolved.

## Security and recovery

Backups may contain credentials, application secrets and personal data. RAR archives are not encrypted by default. Keep the backup destination and script protected, and maintain independent encrypted/off-site copies. Never commit generated archives, configuration exports, database dumps, credentials or logs to GitHub.

IIS exports are not a complete server image: private SSL keys, all server-global settings and every individual file ACL are not guaranteed to be included. Online database and file backups are not an atomic snapshot. Test a complete restore in an isolated environment.

## Validation status

V4.3 corrects the PowerShell connection-string builder property binding problem. Discovery has been tested on real IIS installations for standard Joomla, WordPress, ASP.NET Framework and ASP.NET Core applications, including multiple SQL Server databases. Actual V4.3 backup/restore operations still require end-to-end testing on the target server. A previous V2.1 WordPress/MySQL backup passed archive integrity and SQL extraction checks; that does not constitute a V4.3 restore test.
