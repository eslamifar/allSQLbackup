using System.Text.Json;
using Microsoft.AspNetCore.DataProtection;

using AllSqlBackup.Core;

namespace AllSqlBackup.Infrastructure;

public sealed class JobStore(WorkPaths paths, IDataProtectionProvider protector)
{
    private readonly object gate = new();
    private readonly string file = Path.Combine(paths.Root,"jobs.protected");
    private readonly IDataProtector crypto = protector.CreateProtector("allSQLbackup.jobs.v1");
    private List<Job> Read() => File.Exists(file) ? JsonSerializer.Deserialize<List<Job>>(crypto.Unprotect(File.ReadAllText(file))) ?? throw new InvalidDataException("Invalid job store.") : [];
    private void Write(List<Job> jobs)
    {
        var tmp = file + ".new";
        File.WriteAllText(tmp, crypto.Protect(JsonSerializer.Serialize(jobs)));
        File.Move(tmp,file,overwrite:true);
    }
    public Job[] List() { lock (gate) return Read().ToArray(); }
    public Job Add(JobDraft draft)
    {
        lock (gate)
        {
            var j = new Job(Guid.NewGuid(),draft);
            var list = Read(); list.Add(j); Write(list); return j;
        }
    }
    public Job? Find(Guid id) { lock (gate) return Read().Find(j => j.Id == id); }
    public Job? Update(Guid id, Func<Job,Job> change)
    {
        lock (gate)
        {
            var list = Read(); var i = list.FindIndex(x => x.Id == id);
            if (i < 0) return null;
            list[i] = change(list[i]); Write(list); return list[i];
        }
    }
}
