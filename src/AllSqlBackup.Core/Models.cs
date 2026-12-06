namespace AllSqlBackup.Core;

public sealed record Connection(string Engine, string Host, int Port, string User, string? Password, bool Integrated, bool TrustServerCertificate);
public sealed record Destination(string Kind, string Path, string? User, string? Password, bool AllowPlainFtp);
public sealed record JobDraft(string Name, Connection Source, string[] Databases, string[] Times, string TimeZone, string Method, string Compression, Destination Destination, string? SqlServerStagingPath);
public sealed record RunResult(DateTimeOffset Started, DateTimeOffset Finished, bool Success, string Detail, string[] Delivered);
public sealed record Job(Guid Id, JobDraft Configuration, DateTimeOffset? LastScheduled = null, RunResult? LastRun = null, bool Enabled = false);
public sealed record SafeJob(Guid Id, string Name, string Engine, string[] Databases, string[] Times, string TimeZone, string Method, string Compression, string DestinationKind, RunResult? LastRun, bool Enabled)
{
    public static SafeJob From(Job j) => new(j.Id,j.Configuration.Name,j.Configuration.Source.Engine,j.Configuration.Databases,j.Configuration.Times,j.Configuration.TimeZone,j.Configuration.Method,j.Configuration.Compression,j.Configuration.Destination.Kind,j.LastRun,j.Enabled);
}

