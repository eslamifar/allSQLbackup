using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.Principal;
using AllSqlBackup.Core;
using Microsoft.Win32.SafeHandles;

namespace AllSqlBackup.Infrastructure;

[SupportedOSPlatform("windows")]
internal static class WindowsShare
{
    private const int LogonNewCredentials = 9;
    private const int ProviderWinNt50 = 3;

    public static async Task RunAsAsync(string user, string? domain, string password, Func<Task> copy)
    {
        // Keep the process identity for local files; scope alternate credentials to outbound SMB.
        // Windows checks the credentials when the copy connects, not when it creates this token.
        if (!LogonUser(user, domain, password, LogonNewCredentials, ProviderWinNt50, out var token))
        {
            var code = Marshal.GetLastPInvokeError();
            token.Dispose();
            throw new BackupInputException($"Could not start SMB authentication (Windows error {code}).");
        }

        using (token)
            await WindowsIdentity.RunImpersonatedAsync(token, copy);
    }

    [DllImport("advapi32.dll", EntryPoint = "LogonUserW", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LogonUser(string user, string? domain, string password, int logonType, int provider,
        out SafeAccessTokenHandle token);
}
