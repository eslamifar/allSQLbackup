using System.Net;
using AllSqlBackup.Infrastructure;
using AllSqlBackup.Web;
using Microsoft.AspNetCore.Authentication.Cookies;
using Microsoft.AspNetCore.DataProtection;
using Microsoft.Extensions.Hosting.WindowsServices;

var builder = WebApplication.CreateBuilder(new WebApplicationOptions
{
    Args = args,
    ContentRootPath = AppContext.BaseDirectory
});
var port = builder.Configuration.GetValue("ControlPort", 5817);
builder.WebHost.ConfigureKestrel(server =>
{
    server.Limits.MaxRequestBodySize = 64 * 1024;
    server.Listen(IPAddress.Loopback, port);
});
builder.Services.AddWindowsService(options => options.ServiceName = "allSQLbackup");
builder.Services.AddRazorPages(options =>
{
    options.Conventions.AuthorizeFolder("/");
    options.Conventions.AllowAnonymousToPage("/Login");
});
builder.Services.AddAuthentication(CookieAuthenticationDefaults.AuthenticationScheme).AddCookie(options =>
{
    options.LoginPath = "/Login";
    options.Cookie.Name = "allSQLbackup.session";
    options.Cookie.HttpOnly = true;
    options.Cookie.SameSite = SameSiteMode.Strict;
    options.ExpireTimeSpan = TimeSpan.FromMinutes(45);
    options.SlidingExpiration = false;
});
builder.Services.AddAuthorization();

var defaultRoot = OperatingSystem.IsWindows() && WindowsServiceHelpers.IsWindowsService()
    ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "allSQLbackup")
    : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "allSQLbackup");
var paths = new WorkPaths(builder.Configuration["DataRoot"] ?? defaultRoot);
using var instanceLock = new FileStream(Path.Combine(paths.Root, "instance.lock"), FileMode.OpenOrCreate,
    FileAccess.ReadWrite, FileShare.None);
foreach (var file in Directory.EnumerateFiles(paths.Secrets, "*.cnf"))
    if (Guid.TryParseExact(Path.GetFileNameWithoutExtension(file), "N", out _)) File.Delete(file);

var key = new ControlKey(paths.Root);
var protection = builder.Services.AddDataProtection().SetApplicationName("allSQLbackup")
    .PersistKeysToFileSystem(new DirectoryInfo(paths.Keys));
if (OperatingSystem.IsWindows()) protection.ProtectKeysWithDpapi(protectToLocalMachine: true);
builder.Services.AddSingleton(key);
builder.Services.AddSingleton(paths);
builder.Services.AddSingleton<JobStore>();
builder.Services.AddSingleton<SqlServerEngine>();
builder.Services.AddSingleton<MySqlEngine>();
builder.Services.AddSingleton<EngineSelector>();
builder.Services.AddSingleton<Delivery>();
builder.Services.AddSingleton<BackupWorker>();
builder.Services.AddHostedService<BackupWorker>(services => services.GetRequiredService<BackupWorker>());

var app = builder.Build();
app.Use(async (http, next) =>
{
    var host = http.Request.Host.Host;
    if (!host.Equals("localhost", StringComparison.OrdinalIgnoreCase) && host != "127.0.0.1")
    {
        http.Response.StatusCode = StatusCodes.Status400BadRequest;
        return;
    }
    http.Response.Headers["Cache-Control"] = "no-store";
    http.Response.Headers["X-Content-Type-Options"] = "nosniff";
    http.Response.Headers["Content-Security-Policy"] =
        "default-src 'self'; frame-ancestors 'none'; form-action 'self'; base-uri 'none'";
    if (http.Request.Path.StartsWithSegments("/api") && !key.Matches(http.Request.Headers["X-Backup-Key"].ToString()))
    {
        http.Response.StatusCode = StatusCodes.Status401Unauthorized;
        return;
    }
    await next();
});
app.UseStaticFiles();
app.UseRouting();
app.UseAuthentication();
app.UseAuthorization();
app.MapRazorPages();
app.MapBackupApi();
app.Run();
