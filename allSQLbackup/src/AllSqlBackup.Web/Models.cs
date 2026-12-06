using System.Text.RegularExpressions;

namespace AllSqlBackup;

public sealed record Connection(string Engine, string Host, int Port, string User, string? Password, bool Integrated, bool TrustServerCertificate);
public sealed record Destination(string Kind, string Path, string? User, string? Password, bool AllowPlainFtp);
public sealed record JobDraft(string Name, Connection Source, string[] Databases, string[] Times, string TimeZone, string Method, string Compression, Destination Destination, string? SqlServerStagingPath);
public sealed record RunResult(DateTimeOffset Started, DateTimeOffset Finished, bool Success, string Detail, string[] Delivered);
public sealed record Job(Guid Id, JobDraft Configuration, DateTimeOffset? LastScheduled = null, RunResult? LastRun = null, bool Enabled = false);
public sealed record SafeJob(Guid Id, string Name, string Engine, string[] Databases, string[] Times, string TimeZone, string Method, string Compression, string DestinationKind, RunResult? LastRun, bool Enabled)
{
    public static SafeJob From(Job j) => new(j.Id,j.Configuration.Name,j.Configuration.Source.Engine,j.Configuration.Databases,j.Configuration.Times,j.Configuration.TimeZone,j.Configuration.Method,j.Configuration.Compression,j.Configuration.Destination.Kind,j.LastRun,j.Enabled);
}

public sealed class BackupInputException(string message) : Exception(message);

public static class Rules
{
    public static void Check(Connection c)
    {
        if (c is null || c.User is null || c.Engine is not ("sqlserver" or "mysql") || string.IsNullOrWhiteSpace(c.Host) || c.Host.Any(char.IsControl) || c.Port is < 1 or > 65535) throw new ArgumentException("Engine, host and port are required.");
        if (c.Integrated && c.Engine != "sqlserver") throw new ArgumentException("Integrated authentication is for SQL Server only.");
        if (!c.Integrated && (string.IsNullOrWhiteSpace(c.User) || string.IsNullOrEmpty(c.Password))) throw new ArgumentException("Database user and password are required.");
        if (c.Password?.Any(char.IsControl) == true || c.User.Any(char.IsControl)) throw new ArgumentException("Credentials cannot contain control characters.");
    }
    public static void Check(JobDraft j)
    {
        if (j is null || j.Destination is null || j.Databases is null || j.Times is null || string.IsNullOrWhiteSpace(j.TimeZone))
            throw new ArgumentException("Connection, destination, database selection and schedule are required.");
        Check(j.Source);
        if (string.IsNullOrWhiteSpace(j.Name) || j.Name.Length > 90) throw new ArgumentException("Enter a job name (up to 90 characters).");
        if (j.Databases.Length == 0 || j.Databases.Length > 100 || j.Databases.Distinct(StringComparer.Ordinal).Count() != j.Databases.Length || j.Databases.Any(x => string.IsNullOrWhiteSpace(x) || x.Length > 128 || x.Any(char.IsControl) || (j.Source.Engine == "mysql" && x.StartsWith('-')))) throw new ArgumentException("Select distinct valid databases.");
        if (j.Times.Length == 0 || j.Times.Any(t => !TimeOnly.TryParseExact(t, "HH:mm", null, System.Globalization.DateTimeStyles.None, out _))) throw new ArgumentException("Specify one or more times as HH:mm.");
        try { _ = TimeZoneInfo.FindSystemTimeZoneById(j.TimeZone); } catch (Exception e) when (e is TimeZoneNotFoundException or InvalidTimeZoneException) { throw new ArgumentException("Unknown time zone."); }
        if (j.Method != "full" && !(j.Source.Engine == "sqlserver" && j.Method == "copy-only") && !(j.Source.Engine == "mysql" && j.Method == "mysql-locked")) throw new ArgumentException("Method is not available for this engine.");
        if (j.Compression is not ("zip" or "rar")) throw new ArgumentException("Choose ZIP or RAR.");
        if (j.Destination.Kind is "local" or "share")
        {
            if (string.IsNullOrWhiteSpace(j.Destination.Path) || !System.IO.Path.IsPathFullyQualified(j.Destination.Path) || (j.Destination.Kind == "share" && !j.Destination.Path.StartsWith(@"\\"))) throw new ArgumentException("Enter an absolute path, or a UNC path for a network share.");
        }
        else if (j.Destination.Kind == "ftp") _ = FtpTarget(j.Destination);
        else throw new ArgumentException("Choose Local, SMB share or FTP/FTPS.");
    }
    public static Uri FtpTarget(Destination d)
    {
        if (!Uri.TryCreate(d.Path, UriKind.Absolute, out var u) || u.Scheme is not ("ftp" or "ftps") || u.UserInfo.Length != 0 || u.Query.Length != 0 || u.Fragment.Length != 0 || d.User is null || d.Password is null) throw new ArgumentException("Enter ftp:// or ftps://host/directory/ and separate credentials.");
        if (u.Scheme == "ftp" && !d.AllowPlainFtp) throw new ArgumentException("Use FTPS, or explicitly allow unencrypted legacy FTP.");
        // FtpWebRequest uses the ftp:// scheme with EnableSsl for explicit FTPS.
        return new UriBuilder(u) { Scheme = "ftp", Port = u.Port <= 0 ? 21 : u.Port, Path = u.AbsolutePath.TrimEnd('/') + "/" }.Uri;
    }
    public static DateTimeOffset? Due(Job j, DateTimeOffset now)
    {
        if (!j.Enabled) return null;
        var tz = TimeZoneInfo.FindSystemTimeZoneById(j.Configuration.TimeZone);
        var candidate = new DateTimeOffset(now.UtcDateTime.Ticks - now.UtcDateTime.Ticks % TimeSpan.TicksPerMinute, TimeSpan.Zero);
        var local = TimeZoneInfo.ConvertTime(candidate, tz);
        if (!j.Configuration.Times.Contains(local.ToString("HH:mm",System.Globalization.CultureInfo.InvariantCulture))) return null;
        if (j.LastScheduled is {} last && (last >= candidate || TimeZoneInfo.ConvertTime(last,tz).DateTime == local.DateTime)) return null;
        return candidate;
    }
    public static string FileLabel(string value) => Regex.Replace(value, "[^a-zA-Z0-9_-]", "_").Trim('_') is { Length: >0 } v ? v[..Math.Min(v.Length,48)] : "db";
}
