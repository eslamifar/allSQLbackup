using System.IO.Compression;
using AllSqlBackup.Infrastructure;
using Microsoft.AspNetCore.DataProtection;
using Microsoft.Extensions.Configuration;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace AllSqlBackup.Checks;

[TestClass]
public sealed class BackupStorageTests
{
    [TestMethod]
    public void JobStartsPausedAndStoredCredentialsAreProtected()
    {
        var root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"));
        var paths = new WorkPaths(root);
        try
        {
            var protector = DataProtectionProvider.Create(new DirectoryInfo(paths.Keys));
            var store = new JobStore(paths, protector);
            var job = store.Add(BackupRulesTests.Example(root));
            Assert.IsFalse(job.Enabled);
            Assert.IsFalse(File.ReadAllText(Path.Combine(root, "jobs.protected")).Contains("synthetic-secret", StringComparison.Ordinal));
            Assert.AreEqual(job.Id, store.List().Single().Id);
        }
        finally
        {
            Directory.Delete(root, true);
        }
    }

    [TestMethod]
    public async Task ZipAndVerifiedDestinationCopyPreserveUnicodeData()
    {
        var root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"));
        var paths = new WorkPaths(root);
        try
        {
            var destination = BackupRulesTests.Example(Path.Combine(root, "destination")).Destination;
            var delivery = new Delivery(new ConfigurationBuilder().Build());
            var source = Path.Combine(paths.Staging, "sample.bak");
            const string fixture = "Restore fixture: \u03a9";
            await File.WriteAllTextAsync(source, fixture);
            var zip = Path.Combine(paths.Staging, "sample.zip");
            await delivery.PackAsync("zip", zip, source, CancellationToken.None);
            await delivery.SendAsync(destination, zip, CancellationToken.None);
            using var archive = ZipFile.OpenRead(Path.Combine(destination.Path, "sample.zip"));
            using var reader = new StreamReader(archive.GetEntry("sample.bak")!.Open());
            Assert.AreEqual(fixture, await reader.ReadToEndAsync());
            Assert.IsEmpty(Directory.GetFiles(destination.Path, "*.partial"));
        }
        finally
        {
            Directory.Delete(root, true);
        }
    }
}
