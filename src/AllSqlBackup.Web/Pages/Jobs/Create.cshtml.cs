using AllSqlBackup.Core;
using AllSqlBackup.Infrastructure;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.RazorPages;
using Microsoft.Data.SqlClient;
using MySqlConnector;

namespace AllSqlBackup.Web.Pages;

public sealed class CreateJobModel(EngineSelector engines, JobStore store, Delivery delivery) : PageModel
{
    [BindProperty]
    public BackupForm Form { get; set; } = new();

    public bool RarAvailable => delivery.RarExecutable is not null;

    public string[] DatabaseOptions { get; private set; } = [];

    public async Task<IActionResult> OnPostDiscoverAsync(CancellationToken token)
    {
        await DiscoverAsync(token);
        return Page();
    }

    public async Task<IActionResult> OnPostAsync(CancellationToken token)
    {
        var draft = Form.ToDraft();
        if (!ModelState.IsValid)
        {
            DatabaseOptions = Form.Databases;
            return Page();
        }

        try
        {
            Rules.Check(draft);
            delivery.CheckAvailability(draft);
            var allowed = await engines.Pick(draft.Source).ListAsync(draft.Source, token);
            DatabaseOptions = allowed;
            if (draft.Databases.Except(allowed, StringComparer.Ordinal).Any())
                throw new ArgumentException("One or more selected databases are no longer available.");
            store.Add(draft);
            TempData["Notice"] = "Job saved and paused.";
            return RedirectToPage("/Index");
        }
        catch (Exception e) when (e is ArgumentException or SqlException or MySqlException)
        {
            if (DatabaseOptions.Length == 0) DatabaseOptions = Form.Databases;
            ShowError(e);
            return Page();
        }
    }

    private async Task DiscoverAsync(CancellationToken token)
    {
        try
        {
            var source = Form.ToConnection();
            Rules.Check(source);
            DatabaseOptions = await engines.Pick(source).ListAsync(source, token);
            if (DatabaseOptions.Length == 0)
                ModelState.AddModelError(string.Empty, "The connection succeeded, but no user databases are visible.");
        }
        catch (Exception e) when (e is ArgumentException or SqlException or MySqlException)
        {
            ShowError(e);
        }
    }

    private void ShowError(Exception error)
    {
        var message = error switch
        {
            SqlException e => $"SQL Server connection failed (error {e.Number}). Check access, authentication and TLS.",
            MySqlException e => $"MySQL connection failed (error {e.Number}). Check access, authentication and TLS.",
            _ => error.Message
        };
        ModelState.AddModelError(string.Empty, message);
    }
}
