using AllSqlBackup.Core;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace AllSqlBackup.Checks;

[TestClass]
public sealed class BackupRulesTests
{
    internal static JobDraft Example(string root) => new(
        "Example",
        new Connection("sqlserver", "localhost", 1433, "backup", "synthetic-secret", false, false),
        ["example"], ["02:00"], "UTC", "copy-only", "zip",
        new Destination("local", root, null, null, false),
        null);

    [TestMethod]
    public void PausedJobsNeverRunAndEnabledSlotsAreDeduplicated()
    {
        var draft = Example(Path.GetTempPath());
        Rules.Check(draft);
        var job = new Job(Guid.NewGuid(), draft);
        var now = DateTimeOffset.Parse("2026-12-06T02:00:15Z");

        Assert.IsNull(Rules.Due(job, now));
        job = job with { Enabled = true };
        var slot = Rules.Due(job, now);
        Assert.AreEqual(now.AddSeconds(-15), slot);
        Assert.IsNull(Rules.Due(job with { LastScheduled = slot }, now));
        Assert.IsNull(Rules.Due(job, now.AddMinutes(1)));
    }

    [TestMethod]
    public void ExplicitFtpsKeepsPortAndPlainFtpRequiresConsent()
    {
        var secure = new Destination("ftp", "ftps://example.invalid:2121/folder", "user", "password", false);
        var plain = secure with { Path = "ftp://example.invalid/folder" };
        Assert.AreEqual(2121, Rules.FtpTarget(secure).Port);
        Assert.ThrowsExactly<ArgumentException>(() => Rules.FtpTarget(plain));
    }
}
