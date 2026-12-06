using AllSqlBackup.Core;

namespace AllSqlBackup.Web.Pages;

public sealed class BackupForm
{
    public string? Name { get; set; }
    public string Engine { get; set; } = "sqlserver";
    public string Host { get; set; } = "localhost";
    public int Port { get; set; } = 1433;
    public string? User { get; set; }
    public string? Password { get; set; }
    public bool Integrated { get; set; }
    public bool TrustServerCertificate { get; set; }
    public string[] Databases { get; set; } = [];
    public string Times { get; set; } = "02:00";
    public string TimeZone { get; set; } = "Asia/Tehran";
    public string Method { get; set; } = "full";
    public string Compression { get; set; } = "zip";
    public string DestinationKind { get; set; } = "local";
    public string? DestinationPath { get; set; }
    public string? DestinationUser { get; set; }
    public string? DestinationPassword { get; set; }
    public bool AllowPlainFtp { get; set; }
    public string? SqlServerStagingPath { get; set; }

    public Connection ToConnection() => new(Engine, Host, Port, User ?? "", Password, Integrated, TrustServerCertificate);

    public JobDraft ToDraft() => new(Name?.Trim() ?? "", ToConnection(), Databases,
        Times.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries),
        TimeZone, Method, Compression,
        new Destination(DestinationKind, DestinationPath?.Trim() ?? "",
            DestinationKind == "ftp" ? DestinationUser : null,
            DestinationKind == "ftp" ? DestinationPassword : null,
            DestinationKind == "ftp" && AllowPlainFtp),
        Engine == "sqlserver" ? SqlServerStagingPath?.Trim() : null);
}
