# PD Website Backup (IIS) — V4.12 preview (experimental branch)

Standalone website and database backup utility for Windows IIS. It is separate from the allSQLbackup application and does not require building that application.

## Requirements

- 64-bit Windows PowerShell 5.1, running as Administrator or SYSTEM.
- IIS with Microsoft.Web.Administration available.
- WinRAR command-line executable (rar.exe) installed under Program Files.
- Compatible MySQL/MariaDB dump/client utilities or sqlite3.exe, where applicable.
- For SQL Server, sufficient database privileges to run BACKUP DATABASE and RESTORE VERIFYONLY. The SQL instance must run on the same Windows machine as the script.
- A local absolute backup path on NTFS with sufficient free space. The script checks paths and permissions and rejects reparse points.

## Quick start

**Preview only:** The 4.12 preview has passed Windows PowerShell 5.1 synthetic/native fixture tests and disposable Linux MySQL 8.0.41 restore. It has not passed full interactive ISE/IIS/WinRAR and real Windows MySQL recovery acceptance. Do not replace the operational script or run this preview against an existing backup tree. Use a disposable Windows host with a snapshot and a new, empty, protected local destination.

### First enrollment and subsequent managed backups

1. Run the preview **without arguments** in elevated 64-bit Windows PowerShell ISE on the disposable IIS host. Select one lab site, type a fresh explicit destination (do not press Enter to accept `D:\backup`), and choose **3 (DatabaseOnly)**.
2. Select `B` for a distinct dedicated backup account (recommended), or `DBA` only when intentionally testing an explicitly privileged account. Enter only lab credentials. Do not use root in mode B. For dedicated MySQL, supply independently DBA-verified schema object counts; do not guess. Confirm quiescence only if all writers and scheduled database work are actually paused. The encrypted per-site/per-endpoint credential is saved only after successful publication. Check both backup Status and CredentialEnrollmentStatus and independently restore the archive before relying on it.
3. After successful enrollment, run under the **same Windows user and machine**. An explicit managed command is shown below. Missing or incompatible vault records must fail without a password prompt or fallback. Dedicated MySQL jobs also require `-BackupMySqlObjectCounts` with independently verified per-schema counts. Enrollment does not save these counts. The command below alone is not sufficient for a dedicated MySQL job; use the [managed dedicated MySQL lab recipe](BACKUP-CREDENTIAL-STORE.md#managed-dedicated-mysql-scheduled-job-lab-recipe-not-yet-accepted). Only use `-MySqlWritersQuiesced` when writes really are paused.

```powershell
.\BackupWebsite.ps1 'example.test' 'D:\PD-Backup-Lab-Run01' -DatabaseOnly -ManagedBackupCredentials -NoPrune
```

**Important:** The positional legacy form `site path -DatabaseOnly` without a managed/explicit credential option uses the database login discovered in CMS configuration. It does not automatically read the enrolled managed vault and is not the recommended path for database backup. `-WhatIf` does discovery only; PLAN is not a backup. All interactive modes and managed runs preserve old archives; legacy runs must explicitly use `-NoPrune` to skip archive deletion.


Copy BackupWebsite.ps1 to an administrator-controlled directory, for example C:\ProgramData\PDWebsiteBackup. Do not allow ordinary users or IIS application pools to modify this script, especially if scheduled as SYSTEM.

### Interactive use (no arguments)

```powershell
.\BackupWebsite.ps1
```

The script lists IIS sites and discovered applications, prompts for comma-separated site names (or `*`), then the local backup path (Enter accepts `D:\backup`), and finally the backup mode: 1 = Full, 2 = FilesOnly, 3 = DatabaseOnly, 4 = IISOnly. It starts the selected backup after the last answer. Enter `Q` at a prompt to quit. This interactive mode is only enabled when no arguments are supplied. For unattended tasks always supply explicit site names and a backup path; do not use the interactive mode.

### Command-line use

Run discovery first:

```powershell
.\BackupWebsite.ps1 -Discover
.\BackupWebsite.ps1 'example.com,example.org/app' 'D:\backup' -WhatIf
```

Both modes inspect IIS and configuration without database logins or backup writes. `PLAN` means discovery succeeded, not that backup or restore has been tested. In a Full `-WhatIf`, `PLAN_WITH_WARNINGS` means files and IIS are planned but database coverage is incomplete. `-Discover` and `-DatabaseOnly -WhatIf` still report unresolved configurations as `UNRESOLVED`.

To check SQL Server connectivity without running a backup:

```powershell
.\BackupWebsite.ps1 'example.com' -TestSqlConnection
```

Run the check on the IIS server as the same Windows account that runs the failing backup. It opens each discovered SQL Server database for the named site and checks the instance and database identity with a read-only query. It does not probe MySQL/SQLite, require WinRAR, create archives, update reports or test backup/restore permissions. A database connection or identity failure returns a nonzero exit code; the output shows the database and available SQL/provider error numbers without printing credentials or raw provider messages. No encryption or certificate validation settings are relaxed.

For a backup running **on the same Windows computer as the default SQL Server instance**, you can explicitly opt in to Windows authentication over Shared Memory:

```powershell
.\BackupWebsite.ps1 'example.com' -TestSqlConnection -LocalSqlWindowsAuth
.\BackupWebsite.ps1 'example.com' 'D:\backup' -LocalSqlWindowsAuth
```

This opt-in accepts only supported local default-instance aliases already discovered in the site configuration (such as `.`), rejects configured failover partners, and builds a new `lpc:` connection without the website's SQL username or password. It verifies the local machine, default instance, database and Shared Memory before making the backup. It does not fall back to TCP, change the application's configuration, or alter the default SQL connection behavior. Run the test and backup as the intended Windows account; the test does not prove BACKUP or VERIFYONLY permissions. Remote SQL instances are not supported by this standalone script and should not use this flag.

Local Full runs can continue when the default-instance catalog, queried with sufficient metadata permissions, confirms a configured database does not exist. The remaining archives are published and the report is **PARTIAL**. An offline but present database, a failed login, or a name hidden from a restricted account is never treated as proof of absence. `-WhatIf` does not query SQL.

For a one-off local Full job, if you have independently confirmed a discovered database should not be included, name it explicitly with `-ExcludeLocalSqlDatabase`. A successful run with exclusions is always **PARTIAL**. The report lists the omitted names, retention is skipped, and failures backing up any remaining database still fail the run. Prefer a separate backup root to keep this PARTIAL result separate from the most recent complete backup. Do not copy exclusions into a recurring job without reviewing them.

```powershell
.\BackupWebsite.ps1 'example.com' -TestSqlConnection -LocalSqlWindowsAuth -ExcludeLocalSqlDatabase 'old-catalog,retired-catalog'
.\BackupWebsite.ps1 'example.com' 'D:\backup-one-off' -LocalSqlWindowsAuth -ExcludeLocalSqlDatabase 'old-catalog,retired-catalog'
```

Legacy CMS-account command examples (not the recommended preview test):

```powershell
.\BackupWebsite.ps1 'example.com' 'D:\backup'
.\BackupWebsite.ps1 'example.com,example.org/app' 'D:\backup'
```

The first argument accepts IIS site names and optional application/virtual-directory/subfolder paths. Quote comma-separated targets when invoking from Task Scheduler. The second argument is the backup root (default D:\backup).

## Backup modes

| Mode | Website files | Databases | IIS configuration |
|---|---|---|---|
| Default (Full) | Yes | Resolved databases; warning for unresolved coverage | Yes |
| `-FilesOnly` | Yes | No | Yes |
| `-DatabaseOnly` | No | Yes | No |
| `-IISOnly` | No | No | Yes |

Modes are mutually exclusive. Use `-WhatIf` with any mode to inspect the plan. DatabaseOnly requires at least one explicitly discovered database and rejects unresolved connections; no empty successful backup is created. IISOnly does not archive site contents or read database connection strings. FilesOnly does not require database discovery.

In Full mode, unresolved database discovery does not prevent publishing the verified website and IIS archives. Independently resolved databases are still included. The console, per-site manifest, central report, and `-Status` report `PARTIAL` and the reason, not a complete Full success. If database discovery finds no connection for a known static site, that is a normal Full success; for unrecognized dynamic sites, a missing connection is not proof of no database. An actual dump or archive failure is still `FAILED`.

Legacy mode examples (database modes use CMS credentials unless an explicit credential option is present). Use managed commands above for the preview and a separate destination; do not copy these old paths into a pilot.

```powershell
.\BackupWebsite.ps1 '*' 'D:\backup'
.\BackupWebsite.ps1 'example.com' 'D:\backup' -FilesOnly
.\BackupWebsite.ps1 'example.com,example.org/app' 'D:\backup' -DatabaseOnly
.\BackupWebsite.ps1 'example.com' 'D:\backup' -DatabaseOnly -WhatIf
.\BackupWebsite.ps1 'example.com' 'D:\backup' -IISOnly
.\BackupWebsite.ps1 -Status -DatabaseOnly
.\BackupWebsite.ps1 -Status
.\BackupWebsite.ps1 -Status -BackupBase 'D:\backup'
```

Use the wildcard only after reviewing discovery results. Explicitly schedule independently mapped child applications or directories as needed; the parent backup is not proof of child database coverage. FilesOnly deliberately omits database backups and is not equivalent to a full backup.

## Supported discovery and backup

- Joomla and WordPress: standard literal PHP configuration.
- [Drupal 7 and modern Drupal](https://www.drupal.org/docs/drupal-apis/database-api/database-configuration): single-site MySQL/MariaDB settings in `sites/default/settings.php`, including legacy `array(...)` and modern short arrays. Multiple site folders with settings, active `sites/sites.php`, unknown targets, and external includes are reported as unresolved; declared read replicas are not selected in place of the primary. Full mode does not capture Composer vendor files, private uploads, or config-sync directories outside the IIS physical root.
- [OpenCart](https://github.com/opencart/opencart/blob/master/upload/install/controller/startup/database.php): standard `DB_*` constants in `config.php` and, when present, `admin/config.php`. Identical database endpoints are backed up once. A renamed or separately deployed admin directory with its own database must be reviewed separately.
- [Magento 2 / Adobe Commerce](https://experienceleague.adobe.com/en/docs/commerce-operations/configuration-guide/files/config-reference-envphp#db): active, literal MySQL/MariaDB connections in `app/etc/env.php` when the resolved IIS physical path is the installation root. If IIS points at `pub`, discovery reports unresolved rather than treating a public-files-only archive as a complete installation backup. Do not change the IIS document root to make this detector work.
- ASP.NET Framework: explicit connection strings in configuration.
- ASP.NET Core: explicit JSON configuration and supported IIS environment overrides.
- SQL Server: native COPY_ONLY, CHECKSUM backups and RESTORE VERIFYONLY WITH CHECKSUM. The connected server's actual machine name is checked to determine whether it is local; an IP address is not automatically considered remote. A separate remote SQL host needs a different backup destination/agent strategy.
- MySQL/MariaDB: native dump tools for MySQL 5.7/8.0 and compatible MariaDB versions. Discovery of a connection does not validate its server version or credentials.
- SQLite: online backup using sqlite3.
- Recognized static sites and reverse proxies: local files and IIS configuration.
- Multiple explicit databases per application; repeated database dumps can be reused within a run.

The script reads configuration as data; it does not execute PHP or load app code. Custom CMS database transports (for example sockets or client certificates), dynamic settings, and unsupported CMS drivers such as Drupal PostgreSQL are not guessed. Independently confirm environment-specific overrides with the site operator; these detectors do not execute the website to discover its effective runtime configuration. Dynamic, encrypted or externally supplied connection strings may be unresolved. Do not assume an application has no database just because discovery finds none. Application database credentials must have the necessary backup permissions; Windows integrated authentication uses the account running the script.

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

Retention is independent for Full, FilesOnly, DatabaseOnly and IISOnly: 14 distinct daily, 8 weekly and 6 monthly successful backup periods, with overlapping periods retained only once. DatabaseOnly additionally retains every run within the 14 most recent successful backup days (useful for four-hour schedules); older weekly/monthly periods retain the newest run. Full and FilesOnly retain the existing V4 policy. Partial runs never apply retention, do not consume a successful Full retention slot, and are not automatically deleted by Full retention. Review partial runs before space accumulates. Each mode has a separate last-status file and central status row; use -Status with a mode flag to filter. The 30-hour stale indicator applies only to Full; check AgeHours for custom schedules. Older failed reports with no recorded mode are shown as LegacyUnknown. Legacy V2/V3 archives are preserved by V4 retention. Inspect the first successful backup and subsequent retention runs before relying on automatic cleanup.

## Windows Task Scheduler

**Managed preview:** Do not use the legacy Arguments below for a new managed job. For dedicated MySQL, first test the [PowerShell 5.1 wrapper and baseline file](BACKUP-CREDENTIAL-STORE.md#managed-dedicated-mysql-scheduled-job-lab-recipe-not-yet-accepted) on a disposable host, then test signed-out execution under the exact enrollment principal. Do not insert a textual hashtable into `-File` arguments or assume counts are stored. Do not enable a production schedule before these tests and an independent restore pass. The legacy instructions remain below for reference only.

Create a daily task with an account that can access IIS, the backup destination and all databases. SYSTEM with highest privileges is one option for a suitably configured local server; it does not automatically confer SQL Server permissions.

- Program: C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe
- Arguments: -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\ProgramData\PDWebsiteBackup\BackupWebsite.ps1" "example.com,example.org/app" "D:\backup"
- Start in: C:\ProgramData\PDWebsiteBackup
- Run whether user is logged on or not.
- Start when available.
- If already running: do not start a new instance.

For independent schedules, append -DatabaseOnly (e.g. every four hours), -FilesOnly (e.g. nightly), or -IISOnly (e.g. weekly) to the arguments. All modes share the same per-site mutex: stagger their start times; overlapping runs for the same site are rejected rather than queued. The script itself does not create scheduled tasks. Avoid overlapping legacy and new tasks for the same website. Keep the existing working schedule until the new backup has passed an actual test.

Exit code 0 indicates no reported failures; exit code 1 indicates at least one failure. Inspect last-status.json, the central report and the logs for details. Discovery exits with failure if any target remains unresolved.

## Security and recovery

Backups may contain credentials, application secrets and personal data. RAR archives are not encrypted by default. Keep the backup destination and script protected, and maintain independent encrypted/off-site copies. Never commit generated archives, configuration exports, database dumps, credentials or logs to GitHub.

IIS exports are not a complete server image: private SSL keys, all server-global settings and every individual file ACL are not guaranteed to be included. Online database and file backups are not an atomic snapshot. Test a complete restore in an isolated environment.

## Validation status

V4.6 tests Full fallback with synthetic filesystem outputs, including partial manifests, published archives and checksums, skipped retention, and strict DatabaseOnly. Real IIS export, RAR, database backup, and restore are still target-server checks.

V4.5 adds parser-only fixtures for Drupal 7/modern, OpenCart, Magento 2, rejected configurations, and WordPress, Joomla and .NET regressions. Run them with Windows PowerShell 5.1 using `.\Test-CmsDiscovery.ps1` from the IIS directory. They use synthetic configuration in temporary folders and do not start IIS, PHP, or a database client. On the target server, confirm `-DatabaseOnly -WhatIf` lists the expected database names and then test backup and restore before changing an existing schedule.

V4.3 corrected the PowerShell connection-string builder property binding problem. Discovery has been tested on real IIS installations for standard Joomla, WordPress, ASP.NET Framework and ASP.NET Core applications, including multiple SQL Server databases. V4.4 adds DatabaseOnly and IISOnly and independent mode-specific retention/status. Windows PowerShell runtime, real backups and restores for the new modes still require target-server testing. A previous V2.1 WordPress/MySQL backup passed archive integrity and SQL extraction checks; that does not constitute a V4.3 restore test.

### V4.10 · Dedicated MySQL backup identity (one explicit IIS target)

Existing schedules and discovery are unchanged when no new flags are provided. A web-runtime account is not a backup identity. Never grant additional rights to the website account or retry with root to make a dump succeed. Use a separate, local-only backup account on the verified instance and schema. In addition to reading data, check schema `SHOW VIEW`, `LOCK TABLES`, `TRIGGER` and `EVENT` against actual objects. Stored-routine definition visibility varies: on MySQL 8.0.20+ evaluate narrowly whether the backup identity can use `SHOW_ROUTINE`; it is a **global metadata privilege**, not schema-local. Older releases, MariaDB and some combinations have different requirements. If the required scope is not acceptable, stop and use an approved DBA backup path rather than omitting objects, elevating the application account, or automatically granting global SELECT. [MySQL mysqldump reference](https://dev.mysql.com/doc/refman/8.0/en/mysqldump.html) · [MySQL privilege reference](https://dev.mysql.com/doc/refman/8.0/en/privileges-provided.html).

1. Ask the DBA for the actual counts of views, triggers, routines (functions and procedures), and events in the exact schema under an independently authorized identity. Counts are metadata only. Don't substitute zero for an unknown count. The dedicated path compares the visible counts before and after the dump, and rejects absent readable routine/event definitions. It is not a restore or a substitute for one. The legacy implicit CMS-credential path cannot independently detect invisible metadata; use the explicit credential path for least-privilege jobs.
2. On the IIS server, create the credential with a trusted local prompt/vault under the Windows identity that will run the job. For scheduling, a Windows DPAPI-protected PSCredential export in an already ACL-restricted directory (outside web root) can be imported without prompts **only under the same Windows account and machine**. Don't put password literals in a script, argument, log, or repository. Keep the existing separate root/admin account untouched.
3. For non-InnoDB tables, coordinate a maintenance window: stop all writers, events and DDL affecting the schema for the entire dump. The flag is an operator assertion, not a way to stop writers. The script keeps one-schema table locking and does not fall back to `--single-transaction` or skip locks. Do not pass the flag unless writers really are quiesced; Oracle documents that `READ LOCAL` can still permit MyISAM append. The backup identity may only be used for one discovered DB/site per invocation. Other sites/modes continue to use their existing paths.

```powershell
# Illustrative placeholders: get real counts independently; don't copy these counts to production.
$expected = @{Views=1; Triggers=1; Routines=1; Events=1}
$credential = Import-Clixml -LiteralPath 'D:\RestrictedBackupSecrets\SiteBackup.credential.xml'
& 'D:\BackupWebsite.ps1' 'SITE-NAME' 'D:\backup' -DatabaseOnly `
    -MySqlBackupCredential $credential -MySqlExpectedObjects $expected
# Add -MySqlWritersQuiesced only for an actively held mixed-engine maintenance window.
```

Check exit status, report, archive hash and restore a disposable target with event execution disabled. Native dump failures emit a named phase, exit code, optional recognized database error number and a fixed hint, never raw native output. The known operator symptom (exit 2 with a runtime account) does not on its own establish which privilege was missing. Preserve the previous local script and its hash before deploying a reviewed commit; rollback replaces only the script, not database or Windows policy. Don't publish or treat a backup as verified until the production command and a recovery check have succeeded.

### Dedicated credential store pilot: enrollment and backup outcomes

For `-UseBackupCredentialStore`, site `Status` reports the backup itself; `CredentialEnrollmentStatus` separately reports `NOT_NEEDED`, `SAVED`, `PARTIAL`, `FAILED`, or `NOT_ATTEMPTED`. The latter means the site backup did not complete and therefore no pending credential was written. `CredentialsSaved` and `CredentialsFailed` count distinct endpoints for that site outcome. The run JSON reports backup `Failures` and site-level `EnrollmentFailures` separately. The process exits nonzero if either action failed. A successful backup with failed enrollment is already published; keep the artifact and investigate the vault before the next backup, rather than automatically retrying the published backup. Previously enrolled files are not replaced. Subsequent targets in the same run may use the in-memory credential, but a failed save is not retried automatically.

Before scheduling, test enrollment and decryption under the exact Windows task identity on the same host, then verify the task while signed out using its actual [Task Scheduler logon type](https://learn.microsoft.com/en-us/windows/win32/taskschd/principal-logontype) and resolved LocalApplicationData. Same username alone does not demonstrate that the real task can read the vault; don't use the interactive CI round-trip as proof of this.

For SQL Server, `db_backupoperator` can back up a database, but [RESTORE VERIFYONLY has separate permissions](https://learn.microsoft.com/en-us/sql/t-sql/statements/restore-statements-verifyonly-transact-sql#permissions). The SQL store path remains a pilot: prove the dedicated account's backup step first, then test verification under a separate approved identity in an isolated lab if necessary, followed by a real disposable restore. Do not grant server-wide permissions to an application or backup login just to pass verification.

For a dedicated `DatabaseOnly` pilot, use explicit named targets, `-NoPrune` and a new empty protected local NTFS `-BackupBase` outside any IIS mapping or established backup tree. The flag skips deletion of previous archive/checksum/manifest sets for that invocation; it does not suppress new logs, manifests, status or credential enrollment; in a reused destination it may still update the mode's last-status file. Normal invocations keep their existing retention policy. Monitor free space when routinely disabling pruning.
