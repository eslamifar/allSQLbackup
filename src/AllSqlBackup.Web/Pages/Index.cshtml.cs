using AllSqlBackup.Core;
using AllSqlBackup.Infrastructure;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.RazorPages;

namespace AllSqlBackup.Web.Pages;

public sealed class IndexModel(JobStore store, BackupWorker worker) : PageModel
{
    public SafeJob[] Jobs { get; private set; } = [];

    public void OnGet() => Jobs = store.List().Select(SafeJob.From).ToArray();

    public IActionResult OnPostRun(Guid id)
    {
        if (store.Find(id) is null) return NotFound();
        TempData["Notice"] = worker.TryQueue(id)
            ? "Job queued. Refresh this page after it finishes."
            : "This job is running or already queued.";
        return RedirectToPage();
    }

    public IActionResult OnPostEnabled(Guid id, bool enabled)
    {
        if (store.Update(id, j => j with { Enabled = enabled }) is null) return NotFound();
        TempData["Notice"] = enabled ? "Schedule enabled." : "Schedule paused.";
        return RedirectToPage();
    }
}
