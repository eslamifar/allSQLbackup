# IIS dedicated backup credentials (V4.12 preview)

Draft only. Builds on PR #9. Do not copy this branch to a production IIS host or save a production credential until the Windows SQL/MySQL test matrix and independent restores pass. Main and automatic updating are unaffected.

- **Managed 4.12 preview:** run without arguments to enroll a backup identity for a selected IIS site and normalized endpoint, or use `-ManagedBackupCredentials` with explicit site names and destination for unattended execution. Interactive mode B enrolls a distinct dedicated identity; DBA is a separate explicit privileged test path, not the recommended scheduled identity. A missing record fails without fallback or prompting. MySQL ports stay separate. SQL Server Windows authentication stays unchanged.
- **Older endpoint-only pilot:** `-UseBackupCredentialStore` with `-EnrollBackupCredential` is a separate legacy opt-in path. Its records use the endpoint alone, not the managed site/endpoint key; do not assume records are interchangeable.
- Encrypted credential record is tied to endpoint and Windows DPAPI CurrentUser. Defaults to a protected subdirectory in LocalApplicationData. A different fixed local NTFS directory is allowed only beneath an already protected parent. The vault must not overlap any selected site or its backup destination. Never place it in a repo, web root or share. Do not persist root or sa for routine dedicated backups. The managed preview's explicit DBA lab mode is separate from the dedicated pilot. A credential is saved after the site backup succeeds; a failed write cannot replace an existing record. No application-login fallback.
- Interactive enrollment prompts for counts but does not persist them. `-BackupMySqlObjectCounts` takes four independent DBA-verified counts (Views, Triggers, Routines, Events) per key such as `mysql|127.0.0.1|3307|schema_name`. Do not guess missing counts. A true writer pause is required by the existing mixed-engine gate; the switch does not create one. Review per-instance routine visibility and retain the independent restore gate.
- SQL uses local transport or explicit local TCP, preserves configured TLS options, and requires a distinct non-sysadmin login. Existing COPY_ONLY, CHECKSUM and RESTORE VERIFYONLY are unchanged. Microsoft's verification permission can exceed a database backup role: do not add server/database creation rights just to pass this preview; prove backup and verification permissions in the lab and separate verifier identity if needed. No directory privilege changes outside the existing SQL service staging path.
- Before release: prove at least two MySQL endpoints with different passwords, a true routine-visibility failure and isolated restore, SQL default/named and Windows-auth restores, ISE prompt behavior, DPAPI wrong user and cross-endpoint tests, repeat runs without prompts, corrupt file and rotation behavior, no plaintext on disk outside isolated transient MySQL staging, and no leaks to logs/reports/archives. Rotate by approved re-enrollment; no automatic overwrite or production switching is implemented in this draft.


### Windows MySQL client charset regression

The preview pins the query client charset to utf8mb4 for both discovery and metadata. A known two-line cp720 fallback may be removed only from native stderr after exit 0; nonzero exits and unexpected diagnostics fail closed. The dump remains strict. Interactive runs preserve existing archives in every menu mode. Test only on a disposable IIS/Windows host, with a new protected local destination. Actual MySQL 5.7/8.0 Windows host behavior remains separate from the synthetic Windows native fixture and Linux MySQL restore.

### Managed dedicated MySQL: scheduled-job lab recipe (not yet accepted)

Windows PowerShell 5.1's [powershell.exe -File interface](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_powershell_exe?view=powershell-5.1) accepts command-line strings, not a constructed nested hashtable. Supply the baseline within a PowerShell script, never as textual `@{...}` in Task Scheduler's Arguments field. Store the nonsecret metadata in an administrator-controlled data file, outside IIS roots and backup outputs. [Import-PowerShellDataFile](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/import-powershelldatafile?view=powershell-5.1) loads constant data as a hashtable instead of executing script code.

Example files for a *disposable* IIS/Windows test host only. Protect the scripts, data and their entire parent directory against writes by ordinary users and IIS pools, and use a separate protected, empty NTFS backup destination. Replace the illustrative site, schema, endpoint and placeholders with independently DBA-verified lab values; do not infer counts using the restricted identity itself.

`MySqlObjectCounts.psd1`:

```powershell
@{
    'mysql|127.0.0.1|3307|lab_schema' = @{
        Views    = 'REPLACE_WITH_VERIFIED_COUNT'
        Triggers = 'REPLACE_WITH_VERIFIED_COUNT'
        Routines = 'REPLACE_WITH_VERIFIED_COUNT'
        Events   = 'REPLACE_WITH_VERIFIED_COUNT'
    }
}
```

`Run-ManagedBackupLab.ps1` (wrapper template; Windows PowerShell 5.1; **not yet tested under Task Scheduler**):

```powershell
$ErrorActionPreference = 'Stop'
try {
    $scriptPath = Join-Path $PSScriptRoot 'BackupWebsite.ps1'
    $baselinePath = Join-Path $PSScriptRoot 'MySqlObjectCounts.psd1'
    $counts = Import-PowerShellDataFile -LiteralPath $baselinePath
    if ($counts -isnot [hashtable] -or $counts.Count -eq 0) {
        throw 'Missing schema baseline.'
    }
    foreach ($key in $counts.Keys) {
        $row = $counts[$key]
        if ($row -isnot [hashtable] -or $row.Count -ne 4) {
            throw 'Invalid schema baseline.'
        }
        foreach ($label in @('Views','Triggers','Routines','Events')) {
            if (-not $row.ContainsKey($label) -or
                [string]$row[$label] -notmatch '^\d{1,9}$') {
                throw 'Missing or unverified object count.'
            }
        }
    }

    & $scriptPath -Sites 'example.test' -BackupBase 'D:\PD-Backup-Lab-Run01' `
        -DatabaseOnly -ManagedBackupCredentials -NoPrune `
        -BackupMySqlObjectCounts $counts
    exit $LASTEXITCODE
} catch {
    Write-Warning 'Managed backup lab wrapper failed; review the protected local inputs.'
    exit 1
}
```

This deliberately omits `-MySqlWritersQuiesced`. A database containing nontransactional tables must fail unless an actual maintenance window has stopped every writer, scheduled DB operation and relevant DDL for the entire dump; only then may the operator explicitly add the switch. A recurring Task Scheduler job does not itself create such a window.

After successful **B-mode** enrollment on that disposable host, configure a *lab* task with the same Windows principal and LocalApplicationData as enrollment: 64-bit Windows PowerShell 5.1, `-NoProfile -NonInteractive -File "C:\ProgramData\PDWebsiteBackup\Run-ManagedBackupLab.ps1"`, and an administrator-controlled Start in directory. Verify the actual logon type and signed-out identity; do not change operational tasks. Use separate test runs for correct, missing and stale object baselines, and missing/corrupt credentials. Check the task's exit code, absence of prompts or credential fallback, preservation of old backup sets, archive/checksum status, and independent restore with events disabled. The baseline key is schema-specific, not the vault's site/endpoint key. Equal counts are a coverage check, not proof that definitions are unchanged, so review the baseline when schema objects change. A successful explicit DBA job does not qualify the dedicated job. This recipe is a pending test, not evidence of signed-out acceptance.
