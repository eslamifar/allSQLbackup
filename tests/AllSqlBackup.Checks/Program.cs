using AllSqlBackup.Core;
using AllSqlBackup.Infrastructure;
using System.IO.Compression;
using Microsoft.AspNetCore.DataProtection;
using Microsoft.Extensions.Configuration;

var root = Path.Combine(Path.GetTempPath(),Guid.NewGuid().ToString("N"));
var paths = new WorkPaths(root);
static void Assert(bool value,string label)
{
    if (!value) throw new Exception("FAIL: "+label);
    Console.WriteLine("PASS: "+label);
}
try
{
    var c = new Connection("sqlserver","localhost",1433,"backup","synthetic-secret",false,false);
    var d = new Destination("local",Path.Combine(root,"destination"),null,null,false);
    var draft = new JobDraft("sample",c,["example"],["02:00"],"UTC","copy-only","zip",d,null);
    Rules.Check(draft);
    var store = new JobStore(paths,DataProtectionProvider.Create(new DirectoryInfo(paths.Keys)));
    var j = store.Add(draft);
    Assert(!j.Enabled,"new jobs are paused");
    Assert(!File.ReadAllText(Path.Combine(root,"jobs.protected")).Contains("synthetic-secret"),"job secrets not persisted in plaintext");
    var now = DateTimeOffset.Parse("2026-12-06T02:00:15Z");
    Assert(Rules.Due(j,now) is null,"paused schedule");
    j = store.Update(j.Id,x=>x with{Enabled=true})!;
    var slot = Rules.Due(j,now);
    Assert(slot?.Minute == 0 && slot?.Second == 0,"daily slot");
    Assert(Rules.Due(j with{LastScheduled=slot},now) is null,"same minute dedupe");
    Assert(Rules.Due(j,now.AddMinutes(1)) is null,"no unscheduled run");
    Assert(Rules.FtpTarget(new Destination("ftp","ftps://example.invalid:2121/folder", "user","pw",false)).Port == 2121,"explicit FTPS port");
    try { _ = Rules.FtpTarget(new Destination("ftp","ftp://example.invalid/folder","user","pw",false)); throw new Exception("Accepted plaintext FTP."); }
    catch (ArgumentException) { Console.WriteLine("PASS: plaintext FTP requires opt-in"); }
    var delivery = new Delivery(new ConfigurationBuilder().Build());
    var source = Path.Combine(paths.Staging,"sample.bak");
    const string fixture = "Restore fixture: \u03a9";
    await File.WriteAllTextAsync(source,fixture);
    var zip = Path.Combine(paths.Staging,"sample.zip");
    await delivery.PackAsync("zip",zip,source,default);
    await delivery.SendAsync(d,zip,default);
    using var archive = ZipFile.OpenRead(Path.Combine(d.Path,"sample.zip"));
    using var reader = new StreamReader(archive.GetEntry("sample.bak")!.Open());
    Assert(await reader.ReadToEndAsync() == fixture,"ZIP and verified destination copy preserve bytes");
    Assert(!Directory.GetFiles(d.Path,"*.partial").Any(),"no partial file on success");
}
finally { Directory.Delete(root,true); }
