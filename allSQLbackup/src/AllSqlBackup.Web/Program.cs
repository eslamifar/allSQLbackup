using System.Net;
using System.Security.Cryptography;
using System.Text;
using AllSqlBackup;
using Microsoft.AspNetCore.DataProtection;

var builder = WebApplication.CreateBuilder(new WebApplicationOptions
{
    Args = args, ContentRootPath = AppContext.BaseDirectory
});
var port = builder.Configuration.GetValue("ControlPort",5817);
builder.WebHost.ConfigureKestrel(k => k.Listen(IPAddress.Loopback,port));
builder.Services.AddWindowsService(o => o.ServiceName = "allSQLbackup");
var defaultRoot = OperatingSystem.IsWindows()
    ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),"allSQLbackup")
    : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"allSQLbackup");
var paths = new WorkPaths(builder.Configuration["DataRoot"] ?? defaultRoot);
using var instanceLock = new FileStream(Path.Combine(paths.Root,"instance.lock"),FileMode.OpenOrCreate,FileAccess.ReadWrite,FileShare.None);
foreach (var file in Directory.EnumerateFiles(paths.Secrets,"*.cnf"))
    if (Guid.TryParseExact(Path.GetFileNameWithoutExtension(file),"N",out _)) File.Delete(file);
var controlFile = Path.Combine(paths.Root,"control.token");
if (!File.Exists(controlFile))
{
    using var file = new FileStream(controlFile,FileMode.CreateNew,FileAccess.Write,FileShare.None);
    using var writer = new StreamWriter(file);
    writer.Write(Convert.ToHexString(RandomNumberGenerator.GetBytes(32)));
}
var expected = Encoding.ASCII.GetBytes(File.ReadAllText(controlFile).Trim());
if (expected.Length != 64) throw new InvalidDataException("Invalid control.token.");
var protection = builder.Services.AddDataProtection().SetApplicationName("allSQLbackup").PersistKeysToFileSystem(new DirectoryInfo(paths.Keys));
if (OperatingSystem.IsWindows()) protection.ProtectKeysWithDpapi(protectToLocalMachine:true);
builder.Services.AddSingleton(paths);
builder.Services.AddSingleton<JobStore>();
builder.Services.AddSingleton<SqlServerEngine>();
builder.Services.AddSingleton<MySqlEngine>();
builder.Services.AddSingleton<EngineSelector>();
builder.Services.AddSingleton<Delivery>();
builder.Services.AddSingleton<BackupWorker>();
builder.Services.AddHostedService<BackupWorker>(sp => sp.GetRequiredService<BackupWorker>());

var app = builder.Build();
app.Use(async (http,next) =>
{
    var host = http.Request.Host.Host;
    if (!host.Equals("localhost",StringComparison.OrdinalIgnoreCase) && host != "127.0.0.1")
    { http.Response.StatusCode = 400; return; }
    http.Response.Headers["Cache-Control"] = "no-store";
    http.Response.Headers["X-Content-Type-Options"] = "nosniff";
    http.Response.Headers["Content-Security-Policy"] = "default-src 'self'; frame-ancestors 'none'; form-action 'self'; base-uri 'none'";
    if (http.Request.Path.StartsWithSegments("/api"))
    {
        var received = http.Request.Headers["X-Backup-Key"].ToString();
        if (received.Length != 64 || !CryptographicOperations.FixedTimeEquals(Encoding.ASCII.GetBytes(received), expected))
        { http.Response.StatusCode = 401; return; }
    }
    await next();
});
app.UseDefaultFiles();
app.UseStaticFiles();
app.MapGet("/api/jobs", (JobStore store) => store.List().Select(SafeJob.From));
app.MapPost("/api/databases", async (Connection request, EngineSelector engines, CancellationToken token) =>
{
    try { Rules.Check(request); return Results.Ok(await engines.Pick(request).ListAsync(request,token)); }
    catch (ArgumentException e) { return Results.BadRequest(new { error = e.Message }); }
    catch (Microsoft.Data.SqlClient.SqlException e) { return Results.BadRequest(new { error = $"SQL Server connection failed (error {e.Number}). Check credentials, TLS and accessibility." }); }
    catch (MySqlConnector.MySqlException e) { return Results.BadRequest(new { error = $"MySQL connection failed (error {e.Number}). Check credentials, TLS and accessibility." }); }
});
app.MapPost("/api/jobs", (JobDraft draft, JobStore store) =>
{
    try { Rules.Check(draft); return Results.Ok(SafeJob.From(store.Add(draft))); }
    catch (ArgumentException e) { return Results.BadRequest(new { error = e.Message }); }
});
app.MapPost("/api/jobs/{id:guid}/enabled", (Guid id, SetEnabled request, JobStore store) =>
    store.Update(id, j => j with { Enabled = request.Enabled }) is {} updated ? Results.Ok(SafeJob.From(updated)) : Results.NotFound());
app.MapPost("/api/jobs/{id:guid}/run", (Guid id, JobStore store, BackupWorker worker) =>
{
    if (store.Find(id) is null) return Results.NotFound();
    return worker.TryQueue(id) ? Results.Accepted() : Results.Conflict(new {error = "This job is running or already queued."});
});
app.Run();
public sealed record SetEnabled(bool Enabled);
