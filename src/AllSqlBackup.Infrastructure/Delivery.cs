using System.IO.Compression;
using System.Net;
using System.Security.Cryptography;

using AllSqlBackup.Core;
using Microsoft.Extensions.Configuration;

namespace AllSqlBackup.Infrastructure;

public sealed class Delivery(IConfiguration config)
{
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
            var rar = config["Tools:Rar"] ?? throw new InvalidOperationException("Set Tools__Rar to the trusted rar.exe path.");
            await NativeTool.RunAsync(rar, ["a", "-ep", "-m5", archive, input],token);
            await NativeTool.RunAsync(rar, ["t", archive], token);
        }
    }

    public async Task SendAsync(Destination d, string archive, CancellationToken token)
    {
        if (d.Kind == "ftp") { await UploadFtpAsync(d,archive,token); return; }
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
