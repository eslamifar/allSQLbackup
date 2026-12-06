using AllSqlBackup.Core;
using AllSqlBackup.Infrastructure;
namespace AllSqlBackup.Web;

public static class BackupApi
{
    public static void MapBackupApi(this WebApplication app)
    {
        app.MapGet("/api/jobs", (JobStore store) => store.List().Select(SafeJob.From));
        app.MapPost("/api/databases", async (Connection request, EngineSelector engines, CancellationToken token) =>
        {
            try { Rules.Check(request); return Results.Ok(await engines.Pick(request).ListAsync(request,token)); }
            catch (ArgumentException e) { return Results.BadRequest(new { error = e.Message }); }
            catch (Microsoft.Data.SqlClient.SqlException e) { return Results.BadRequest(new { error = $"SQL Server connection failed (error {e.Number}). Check credentials, TLS and accessibility." }); }
            catch (MySqlConnector.MySqlException e) { return Results.BadRequest(new { error = $"MySQL connection failed (error {e.Number}). Check credentials, TLS and accessibility." }); }
        });
        app.MapPost("/api/jobs", (JobDraft draft, JobStore store, Delivery delivery) =>
        {
            try { Rules.Check(draft); delivery.CheckAvailability(draft); return Results.Ok(SafeJob.From(store.Add(draft))); }
            catch (ArgumentException e) { return Results.BadRequest(new { error = e.Message }); }
        });
        app.MapPost("/api/jobs/{id:guid}/enabled", (Guid id, SetEnabled request, JobStore store) =>
            store.Update(id, j => j with { Enabled = request.Enabled }) is {} updated ? Results.Ok(SafeJob.From(updated)) : Results.NotFound());
        app.MapPost("/api/jobs/{id:guid}/run", (Guid id, JobStore store, BackupWorker worker) =>
        {
            if (store.Find(id) is null) return Results.NotFound();
            return worker.TryQueue(id) ? Results.Accepted() : Results.Conflict(new {error = "This job is running or already queued."});
        });
    }

    private sealed record SetEnabled(bool Enabled);
}
