# allSQLbackup

A local web console for scheduling and reviewing SQL Server and MySQL backups.
The application uses C#, ASP.NET Core Razor Pages, and .NET 10. Run it interactively
for development or as a Windows Service on a test VM.

> Development preview. Keep existing backup jobs running independently. A completed
> copy or a passed integrity check is not evidence that the backup can be restored.

## Open in Visual Studio 2026

1. In Visual Studio Installer, select **ASP.NET and web development** and confirm
   the .NET 10 SDK is available: `dotnet --list-sdks`.
2. In Visual Studio, choose **Clone a repository** and use
   `https://github.com/eslamifar/allSQLbackup.git`. Open `allSQLbackup.sln`
   at the repository root.
3. Set **AllSqlBackup.Web** as the startup project, select **allSQLbackup Local**,
   and press **F5**. Open [the local console](http://127.0.0.1:5817/).
4. Read `%LOCALAPPDATA%\allSQLbackup\control.token` on Windows and use it in the local console.
   You can override the interactive data directory using the `DataRoot` environment variable.
   Do not commit the token, data directory, or credentials.

The app listens on loopback. Do not expose the development preview through a
reverse proxy, firewall rule, VPN, or NAT.

## Build and check

In Visual Studio, use **Test > Test Explorer** to run the MSTest checks.

From the repository root:

```powershell
dotnet restore .\allSQLbackup.sln
dotnet build .\allSQLbackup.sln --no-restore
dotnet test .\allSQLbackup.sln --no-build
```

| Project | Owns |
| --- | --- |
| `src/AllSqlBackup.Core` | Backup models and application rules |
| `src/AllSqlBackup.Infrastructure` | Database clients, job storage, compression, and destinations |
| `src/AllSqlBackup.Web` | Razor Pages, local authorization, and Windows Service hosting |
| `tests/AllSqlBackup.Checks` | Automated checks using development fixtures |

For shared changes, see [Development workflow](docs/DEVELOPMENT.md).
Windows Service installation and a restore from a real destination must be
verified separately in a lab before replacing any existing job.

See the [Windows Service and restore lab guide](docs/WINDOWS-LAB.md) for a disposable database test, destination configuration and supported deployment boundaries.
