using System.IO.Compression;
using System.Net;
using System.Security.Cryptography;

using AllSqlBackup.Core;
using Microsoft.Extensions.Configuration;

namespace AllSqlBackup.Infrastructure;

public sealed class Delivery(IConfiguration config)
{
    public string? RarExecutable
    {
        get
        {
            var configured = config["Tools:Rar"];
            if (!string.IsNullOrWhiteSpace(configured))
                return IsUsableTool(configured) ? configured : null;

            if (!OperatingSystem.IsWindows()) return null;

            foreach (var folder in new[] { Environment.SpecialFolder.ProgramFiles, Environment.SpecialFolder.ProgramFilesX86 })
            {
                var root = Environment.GetFolderPath(folder);
                if (string.IsNullOrEmpty(root)) continue;
                var candidate = Path.Combine(root, "WinRAR", "rar.exe");
                if (IsUsableTool(candidate)) return candidate;
            }
            return null;
        }
    }

    public void CheckAvailability(JobDraft draft)
    {
        if (draft.Compression == "rar" && RarExecutable is null)
            throw new ArgumentException("RAR requires an installed WinRAR or a valid Tools__Rar setting. ZIP is built in.");
        if (draft.Destination.Kind == "share" && Rules.ShareIdentity(draft.Destination) is not null
            && !OperatingSystem.IsWindows())
            throw new ArgumentException("Separate SMB credentials require the app to run on Windows.");
    }

    private static bool IsUsableTool(string path) => Path.IsPathFullyQualified(path)
        && (!OperatingSystem.IsWindows() || Path.GetExtension(path).Equals(".exe", StringComparison.OrdinalIgnoreCase))
        && File.Exists(path);

    public async Task PackAsync(string method, string archive, string input, CancellationToken token)
    {
        if (method == "zip")
        {
            await using var target = new FileStream(archive,FileMode.CreateNew);
            using var zip = new ZipArchive(target,ZipArchiveMode.Create);
            var entry = zip.CreateEntry(Path.GetFileName(input),CompressionLevel.Optimal);
            await using var output = entry.Open();
            await using var source = File.OpenRead(input);
            await source.CopyToAsync(output,token);
        }
        else
        {
            var rar = RarExecutable ?? throw new BackupInputException("RAR requires an installed WinRAR or a valid Tools__Rar setting.");
            await NativeTool.RunAsync(rar, ["a", "-ep", "-m5", archive, input],token);
            await NativeTool.RunAsync(rar, ["t", archive], token);
        }
    }

    public async Task SendAsync(Destination d, string archive, CancellationToken token)
    {
        if (d.Kind == "ftp")
        {
            await UploadFtpAsync(d, archive, token);
            return;
        }

        if (d.Kind == "share" && Rules.ShareIdentity(d) is { } identity)
        {
            if (!OperatingSystem.IsWindows())
                throw new BackupInputException("Separate SMB credentials require the app to run on Windows.");
            await WindowsShare.RunAsAsync(identity.User, identity.Domain, d.Password!, () => CopyAsync(d, archive, token));
            return;
        }

        await CopyAsync(d, archive, token);
    }

    private static async Task CopyAsync(Destination d, string archive, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        Directory.CreateDirectory(d.Path);
        var final = Path.Combine(d.Path,Path.GetFileName(archive));
        var part = final + ".partial";
        try
        {
            await using (var src = File.OpenRead(archive))
            await using (var output = new FileStream(part,FileMode.CreateNew,FileAccess.Write,FileShare.None))
            { await src.CopyToAsync(output,token); await output.FlushAsync(token); }
            await using (var src = File.OpenRead(archive))
            await using (var received = File.OpenRead(part))
            {
                var sourceHash = await SHA256.HashDataAsync(src,token);
                var receivedHash = await SHA256.HashDataAsync(received,token);
                if (!CryptographicOperations.FixedTimeEquals(sourceHash, receivedHash))
                    throw new IOException("Destination checksum mismatch.");
            }
            File.Move(part,final);
        }
        catch { TryDelete(part); throw; }
    }

    private static async Task UploadFtpAsync(Destination d, string archive, CancellationToken token)
    {
        var root = Rules.FtpTarget(d);
        var leaf = Path.GetFileName(archive);
        var temp = new Uri(root,Uri.EscapeDataString(leaf + ".partial"));
        var len = new FileInfo(archive).Length;
#pragma warning disable SYSLIB0014 // Built-in explicit FTPS and FTP; retain server certificate validation.
        FtpWebRequest Request(string method) => Create(method);
        FtpWebRequest Create(string method)
        {
            var req = (FtpWebRequest)WebRequest.Create(temp);
            req.Method = method;
            req.Credentials = new NetworkCredential(d.User,d.Password);
            req.EnableSsl = d.Path.StartsWith("ftps:",StringComparison.OrdinalIgnoreCase);
            req.UseBinary = true;
            req.KeepAlive = false;
            return req;
        }
#pragma warning restore SYSLIB0014
        var upload = Request(WebRequestMethods.Ftp.UploadFile);
        upload.ContentLength = len;
        using (token.Register(upload.Abort))
        {
            await using (var source = File.OpenRead(archive))
            await using (var output = await upload.GetRequestStreamAsync()) await source.CopyToAsync(output,token);
            using var uploaded = await upload.GetResponseAsync();
        }
        var download = Request(WebRequestMethods.Ftp.DownloadFile);
        byte[] sourceHash;
        await using (var source = File.OpenRead(archive)) sourceHash = await SHA256.HashDataAsync(source,token);
        using (token.Register(download.Abort))
        using (var downloaded = await download.GetResponseAsync())
        await using (var received = downloaded.GetResponseStream())
        {
            var receivedHash = await SHA256.HashDataAsync(received,token);
            if (!CryptographicOperations.FixedTimeEquals(sourceHash,receivedHash))
                throw new IOException("FTP destination checksum mismatch.");
        }
        var rename = Request(WebRequestMethods.Ftp.Rename);
        rename.RenameTo = leaf;
        using (token.Register(rename.Abort))
        using (await rename.GetResponseAsync()) { }
    }
    private static void TryDelete(string file) { try { File.Delete(file); } catch (IOException) { } catch (UnauthorizedAccessException) { } }
}
