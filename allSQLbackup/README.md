# allSQLbackup | preview

A small ASP.NET Core/.NET 10 web panel and background worker in one process, installable as a Windows Service. The original Basic and Pro scripts remain in the parent directory. This is a development preview, **not an approved production backup or replacement for any active scheduled task**.

| First preview | Deliberately deferred |
| --- | --- |
| Connect and discover databases; SQL Server full/copy-only and MySQL logical full | SQL differential/log chains, point-in-time recovery, other engines |
| Select databases, daily local times and time zone; test manually; jobs save paused | Persistence of queued jobs across shutdown, missed-run catch-up, multi-user access |
| Native ZIP or installed licensed RAR; local folder, SMB/UNC (QNAP), FTP/explicit FTPS | SFTP, backup encryption at the archive layer, automatic retention/deletion |
| SQL checksum/VERIFYONLY, SMB/local destination SHA-256, FTP round-trip SHA-256 before rename, last run | Isolated restore automation, email and ongoing monitoring |

Reference: [SQLBackupAndFTP schedule](https://sqlbackupandftp.com/docs/docs/job-settings/backup-job/scheduler/) and [supported storage](https://sqlbackupandftp.com/support). This project is independent, not a clone.

## Preview

From this directory, with .NET 10 SDK:
```powershell
dotnet build .\allSQLbackup.sln
dotnet run --project .\tests\AllSqlBackup.Checks --no-build
$env:DataRoot = Join-Path $env:LOCALAPPDATA 'allSQLbackup-Test'
# Optional; set absolute paths to trusted locally installed clients:
# $env:Tools__MySqlDump = 'C:\path\to\MySQL 8.0\bin\mysqldump.exe'
# $env:Tools__Rar = 'C:\Program Files\WinRAR\rar.exe'
dotnet run --project .\src\AllSqlBackup.Web --no-build
```
Open http://127.0.0.1:5817/ on the same host and enter the token in the private data directory (control.token). The API and UI must remain loopback-only; do not expose this preview through a proxy, NAT, VPN, or firewall rule. Use a private test data directory with administrators and the runner only. Neither option files nor keys belong on a share.

## Windows Service preview

Publish with `dotnet publish .\src\AllSqlBackup.Web -c Release -r win-x64 --self-contained false`. Use a supported Windows test VM with current .NET 10 ASP.NET Core runtime, and copy published files to an admin-controlled folder under Program Files. From elevated Windows PowerShell 5.1 use the companion `tools/windows/Install-AllSqlBackup.ps1` with that directory and the credential of a preprovisioned, dedicated service account granted Log on as a service. Do not run it as a domain admin. It creates a private ProgramData directory and starts the service. Check SCM and Application event log if the first start fails. Existing data or service registration is never overwritten by the script.

On Windows the encrypted job store's keys are protected with machine DPAPI; keep the directory ACL narrow. On non-Windows, only use dev fixtures: persistent keys rely on directory permissions. FTP does not send plaintext credentials unless legacy FTP is explicitly enabled; prefer FTPS on port 21, or SMB under the service identity. Do not put credentials in the share path. Local and SMB destinations are read back for SHA-256 before publication. For FTP/FTPS, the client streams the uploaded temporary file back for the same check, so the destination account needs upload, read and rename permissions. Correct destination ACLs and archive encryption are external requirements in this preview.

## First lab job

1. Use a disposable database and separate destination (no retention/deletion). For native SQL Server backup the *SQL Server service* must be able to write to the staging path, the runner must be able to read it, and SQL credentials must allow BACKUP and VERIFYONLY. For remote SQL Server configure a dedicated private UNC staging share accessible to both identities. For local SQL, explicitly grant the SQL service access only to staging or use the private UNC option; do not grant it access to keys or the whole data directory. Use copy-only when maintaining an existing differential base.
2. For MySQL set an exact 8.0 client path and verify the host and TCP port. It uses native `--result-file` rather than PowerShell redirection. Transactional mode rejects visible non-InnoDB base tables; use the global-read-lock method only after planning for write blocking in a maintenance window. Validate the dump privileges needed for application objects; do not change production privileges for the preview.
3. Save a paused job, Run manually, inspect the destination copy, extract and restore on an isolated database, compare known data, then test one scheduled run. Retry with an unavailable destination and confirm failure is shown and staging is retained. A backup verification or matching hash is not a successful restore.
4. Repeat on Windows with both engines and the actual SMB/explicit FTPS server before approval. The scheduler evaluates the current minute only; a downtime window can miss a slot, so keep the old jobs until monitored cutover. No archive is deleted by a retention policy.

Lab credentials are never placed on the MySQL command line. The MySQL client uses a short-lived plaintext options file in the protected data directory, deleted after the run and after a process restart. Do not reuse the preview as a general network-management service.

## Test scope

The Windows/Linux workflow builds the branch and runs synthetic checks, including access control and a refused database connection. A separate local plain FTP fixture exercised upload, read-back and rename. This does not install the Windows Service or connect to a real SQL Server, MySQL, QNAP or FTPS deployment. Treat those paths as pending VM acceptance.
