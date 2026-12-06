using System.Data;
using System.Diagnostics;
using Microsoft.Data.SqlClient;
using MySqlConnector;

using AllSqlBackup.Core;
using Microsoft.Extensions.Configuration;

namespace AllSqlBackup.Infrastructure;

public interface IBackupEngine
{
    Task<string[]> ListAsync(Connection source, CancellationToken token);
    Task BackupAsync(JobDraft job, string database, string target, CancellationToken token);
}
public sealed class SqlServerEngine : IBackupEngine
{
    private static SqlConnection Connect(Connection c, string db)
    {
        var b = new SqlConnectionStringBuilder { DataSource = $"tcp:{c.Host},{c.Port}", InitialCatalog = db,
            IntegratedSecurity = c.Integrated, TrustServerCertificate = c.TrustServerCertificate,
            ConnectTimeout = 12, ApplicationName = "allSQLbackup" };
        b["Encrypt"] = "True";
        if (!c.Integrated) { b.UserID = c.User; b.Password = c.Password; }
        return new SqlConnection(b.ConnectionString);
    }
    public async Task<string[]> ListAsync(Connection c, CancellationToken token)
    {
        await using var cn = Connect(c,"master");
        await cn.OpenAsync(token);
        await using var cmd = new SqlCommand("SELECT name FROM sys.databases WHERE database_id > 4 AND state = 0 AND HAS_DBACCESS(name)=1 ORDER BY name",cn);
        await using var reader = await cmd.ExecuteReaderAsync(token);
        var names = new List<string>();
        while (await reader.ReadAsync(token)) names.Add(reader.GetString(0));
        return names.ToArray();
    }
    public async Task BackupAsync(JobDraft j, string db, string target, CancellationToken token)
    {
        await using var cn = Connect(j.Source,db);
        await cn.OpenAsync(token);
        var options = j.Method == "copy-only" ? "COPY_ONLY, CHECKSUM" : "CHECKSUM";
        await using (var cmd = new SqlCommand($"BACKUP DATABASE @db TO DISK = @path WITH {options}",cn) { CommandTimeout = 7200 })
        {
            cmd.Parameters.Add("@db",SqlDbType.NVarChar,128).Value = db;
            cmd.Parameters.Add("@path",SqlDbType.NVarChar,4000).Value = target;
            await cmd.ExecuteNonQueryAsync(token);
        }
        await using var verify = new SqlCommand("RESTORE VERIFYONLY FROM DISK = @path WITH CHECKSUM",cn) { CommandTimeout = 7200 };
        verify.Parameters.Add("@path",SqlDbType.NVarChar,4000).Value = target;
        await verify.ExecuteNonQueryAsync(token);
    }
}
public sealed class MySqlEngine(WorkPaths paths, IConfiguration config) : IBackupEngine
{
    private static MySqlConnection Connect(Connection c)
    {
        var b = new MySqlConnectionStringBuilder { Server = c.Host, Port = (uint)c.Port, UserID = c.User,
            Password = c.Password, SslMode = c.TrustServerCertificate ? MySqlSslMode.Required : MySqlSslMode.VerifyFull, ConnectionTimeout = 12 };
        return new MySqlConnection(b.ConnectionString);
    }
    public async Task<string[]> ListAsync(Connection c, CancellationToken token)
    {
        await using var cn = Connect(c);
        await cn.OpenAsync(token);
        await using var cmd = new MySqlCommand("SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE SCHEMA_NAME NOT IN ('mysql','sys','information_schema','performance_schema') ORDER BY SCHEMA_NAME",cn);
        await using var reader = await cmd.ExecuteReaderAsync(token);
        var names = new List<string>();
        while (await reader.ReadAsync(token)) names.Add(reader.GetString(0));
        return names.ToArray();
    }
    public async Task BackupAsync(JobDraft j, string db, string target, CancellationToken token)
    {
        var src = j.Source;
        if (db.StartsWith('-')) throw new ArgumentException("Database names starting with a dash are not supported.");
        if (j.Method == "full")
        {
            await using var cn = Connect(src);
            await cn.OpenAsync(token);
            await using var check = new MySqlCommand("SELECT COUNT(*) FROM information_schema.tables WHERE table_schema=@schema AND table_type='BASE TABLE' AND (engine IS NULL OR engine <> 'InnoDB')",cn);
            check.Parameters.AddWithValue("@schema",db);
            if (Convert.ToInt64(await check.ExecuteScalarAsync(token)) != 0)
                throw new BackupInputException("Non-InnoDB tables found. Test a read-lock backup in a maintenance window.");
        }
        var exe = config["Tools:MySqlDump"] ?? throw new InvalidOperationException("Set Tools__MySqlDump to the trusted mysqldump.exe path.");
        var auth = Path.Combine(paths.Secrets, Guid.NewGuid().ToString("N") + ".cnf");
        static string E(string x) => "\"" + x.Replace("\\","\\\\").Replace("\"","\\\"") + "\"";
        try
        {
            await File.WriteAllTextAsync(auth, "[client]\nuser=" + E(src.User) + "\npassword=" + E(src.Password!) + "\n", token);
            var flags = new[] { "--defaults-file=" + auth, "--protocol=TCP", "--host=" + src.Host,
                "--port=" + src.Port, "--ssl-mode=" + (src.TrustServerCertificate ? "REQUIRED" : "VERIFY_IDENTITY"),
                j.Method == "mysql-locked" ? "--lock-all-tables" : "--single-transaction","--quick","--no-tablespaces","--routines","--events","--triggers","--result-file=" + target,
                "--databases", db };
            await NativeTool.RunAsync(exe, flags, token);
        }
        finally { File.Delete(auth); }
    }
}
public static class NativeTool
{
    public static async Task RunAsync(string exe, IEnumerable<string> args, CancellationToken token)
    {
        if (!Path.IsPathFullyQualified(exe) || !File.Exists(exe) || (OperatingSystem.IsWindows() && !Path.GetExtension(exe).Equals(".exe",StringComparison.OrdinalIgnoreCase)))
            throw new InvalidOperationException("Native tool must be configured as a trusted absolute executable path.");
        var info = new ProcessStartInfo(exe) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var a in args) info.ArgumentList.Add(a);
        using var p = Process.Start(info) ?? throw new InvalidOperationException("Could not start native tool.");
        var stdout = p.StandardOutput.BaseStream.CopyToAsync(Stream.Null,token);
        var stderr = p.StandardError.BaseStream.CopyToAsync(Stream.Null,token);
        try { await p.WaitForExitAsync(token); await Task.WhenAll(stdout, stderr); }
        catch (OperationCanceledException) { if (!p.HasExited) { p.Kill(entireProcessTree:true); await p.WaitForExitAsync(); } throw; }
        if (p.ExitCode != 0) throw new InvalidOperationException($"Native tool exited with code {p.ExitCode}.");
    }
}
