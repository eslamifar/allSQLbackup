using AllSqlBackup.Core;

namespace AllSqlBackup.Infrastructure;

public sealed class WorkPaths
{
    public string Root { get; }
    public string Secrets { get; }
    public string Staging { get; }
    public string Keys { get; }
    public WorkPaths(string root)
    {
        Root = DirectoryAt(root);
        Secrets = DirectoryAt(Path.Combine(root,"transient-secrets"));
        Staging = DirectoryAt(Path.Combine(root,"staging"));
        Keys = DirectoryAt(Path.Combine(root,"keys"));
    }
    private static string DirectoryAt(string path)
    {
        if (!Path.IsPathFullyQualified(path)) throw new ArgumentException("Data root must be absolute.");
        if (OperatingSystem.IsWindows()) Directory.CreateDirectory(path);
        else Directory.CreateDirectory(path, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        return path;
    }
}
