using System.Threading.Channels;
using System.Collections.Concurrent;

using AllSqlBackup.Core;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace AllSqlBackup.Infrastructure;

public sealed class EngineSelector(SqlServerEngine sql, MySqlEngine mysql)
{
    public IBackupEngine Pick(Connection c) => c.Engine == "sqlserver" ? sql : mysql;
}

public sealed class BackupWorker(JobStore store, EngineSelector engines, Delivery delivery, WorkPaths paths, ILogger<BackupWorker> log) : BackgroundService
{
    private readonly ConcurrentDictionary<Guid,byte> outstanding = new();
    private readonly Channel<Guid> queue = Channel.CreateUnbounded<Guid>(new() { SingleReader = true, SingleWriter = false });

    public bool TryQueue(Guid id)
    {
        if (!outstanding.TryAdd(id,0)) return false;
        if (queue.Writer.TryWrite(id)) return true;
        outstanding.TryRemove(id,out _); return false;
    }

    protected override Task ExecuteAsync(CancellationToken stoppingToken) => Task.WhenAll(TickAsync(stoppingToken), DrainAsync(stoppingToken));
    private async Task TickAsync(CancellationToken token)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(10));
        do
        {
            try
            {
                foreach (var j in store.List())
                    if (Rules.Due(j,DateTimeOffset.UtcNow) is {} slot)
                    {
                        // Persist attempted slots; a crashed attempt is visible as missed/unfinished rather than silently successful.
                        store.Update(j.Id, x => x with { LastScheduled = slot });
                        if (!TryQueue(j.Id)) log.LogWarning("Scheduled slot skipped: job {JobId} is already queued or running.",j.Id);
                    }
            }
            catch (Exception e) { log.LogError("Scheduler check failed ({ErrorType}).", e.GetType().Name); }
        } while (await timer.WaitForNextTickAsync(token));
    }
    private async Task DrainAsync(CancellationToken token)
    {
        await foreach (var id in queue.Reader.ReadAllAsync(token))
        {
            try
            {
                if (store.Find(id) is not {} j) continue;
                var result = await ExecuteJobAsync(j,token);
                store.Update(id, old => old with { LastRun = result });
            }
            catch (Exception e) when (!token.IsCancellationRequested)
            { log.LogError("Could not run or record {JobId} ({ErrorType}).",id,e.GetType().Name); }
            finally { outstanding.TryRemove(id,out _); }
        }
    }

    private async Task<RunResult> ExecuteJobAsync(Job j, CancellationToken stoppingToken)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(stoppingToken);
        deadline.CancelAfter(TimeSpan.FromHours(4));
        var token = deadline.Token;
        var started = DateTimeOffset.UtcNow;
        var c = j.Configuration;
        var run = $"{started:yyyyMMddTHHmmssZ}-{Guid.NewGuid():N}";
        var work = Path.Combine(paths.Staging, run);
        var remoteWork = work;
        var delivered = new List<string>();
        var phase = "staging";
        try
        {
            Directory.CreateDirectory(work);
            // Both the SQL Server service and the runner must be able to access this exact UNC path.
            if (c.Source.Engine == "sqlserver" && !string.IsNullOrWhiteSpace(c.SqlServerStagingPath))
            {
                if (!c.SqlServerStagingPath.StartsWith(@"\\") || !Path.IsPathFullyQualified(c.SqlServerStagingPath))
                    throw new ArgumentException("SQL Server staging override must be a UNC share.");
                remoteWork = Path.Combine(c.SqlServerStagingPath,run);
                Directory.CreateDirectory(remoteWork);
            }
            for (var i = 0; i < c.Databases.Length; i++)
            {
                var db = c.Databases[i];
                var stem = $"{Rules.FileLabel(c.Name)}-{Rules.FileLabel(db)}-{i+1}-{run}";
                var raw = Path.Combine(remoteWork,stem + (c.Source.Engine == "sqlserver" ? ".bak" : ".sql"));
                var archive = Path.Combine(work,stem + "." + c.Compression);
                phase = $"database {i+1}: create/verify";
                await engines.Pick(c.Source).BackupAsync(c,db,raw,token);
                if (!File.Exists(raw) || new FileInfo(raw).Length == 0) throw new IOException("Backup file not visible to the runner or empty.");
                phase = $"database {i+1}: compression";
                await delivery.PackAsync(c.Compression,archive,raw,token);
                phase = $"database {i+1}: destination";
                await delivery.SendAsync(c.Destination,archive,token);
                delivered.Add(Path.GetFileName(archive));
            }
        }
        catch (Exception e) when (!stoppingToken.IsCancellationRequested)
        {
            string failure = e switch
            {
                Microsoft.Data.SqlClient.SqlException sql => $"SQL Server error {sql.Number}",
                MySqlConnector.MySqlException my => $"MySQL error {my.Number}",
                System.Net.WebException nw => $"FTP connection or server response ({nw.Status})",
                OperationCanceledException => "backup deadline exceeded",
                BackupInputException input => input.Message,
                _ => e.GetType().Name
            };
            log.LogWarning("Job {JobId} failed at {Phase}: {Failure}; staging ID {RunId}.",j.Id,phase,failure,run);
            return new(started,DateTimeOffset.UtcNow,false,$"{phase}: {failure}. Staging retained: {run}",delivered.ToArray());
        }
        var detail = "Destination checks passed. Restore not tested.";
        try
        {
            if (remoteWork != work) Directory.Delete(remoteWork,recursive:true);
            Directory.Delete(work,recursive:true);
        }
        catch (IOException) { detail += $" Staging cleanup required: {run}."; }
        catch (UnauthorizedAccessException) { detail += $" Staging cleanup required: {run}."; }
        return new(started,DateTimeOffset.UtcNow,true,detail,delivered.ToArray());
    }
}
