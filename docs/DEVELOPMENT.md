# Development workflow

## Clone once, then use branches

Visual Studio 2026's **Clone a repository** can clone directly from GitHub. The
terminal commands below do the same thing. Use your normal GitHub login; never
put an access token in the URL or in a repository file.

```powershell
git clone https://github.com/eslamifar/allSQLbackup.git
cd allSQLbackup
git switch main
git pull --ff-only
```

`main` is the shared baseline. Use one short branch per change, with one owner
editing that part of the code at a time. Create your branch from a clean working
tree and say which branch or pull request you want the other collaborator to
review.

```powershell
git status
git switch -c feature/short-description
# Make changes and run the checks in the README.
git diff
git add -- path/to/changed-file
git diff --cached
git commit -m "Describe the change"
git push -u origin feature/short-description
```

Open a pull request against `main`. State what you tested and note anything
that still needs a Windows VM or database. Review and merge only after the
checks pass. No force-pushes to shared branches.

## Pull another collaborator's work

To review new work before merging, open its pull request or fetch and check out
the stated branch. After a merge, return to your shared baseline:

```powershell
git status
git switch main
git pull --ff-only
```

If your feature branch needs updates from `main`, save your work on that branch,
run `git fetch origin`, then `git merge origin/main`. If there is a conflict,
resolve it in Visual Studio's merge editor, review the result, run the checks,
and commit it. If you need to back out before committing, use
`git merge --abort`. If a fast-forward pull fails on `main`, keep your commits and
inspect `git status` and the history before taking another action; don't reset
`main` or overwrite someone else's changes.

## Protect local and test data

- Keep credentials, `control.token`, job stores, keys, connection exports,
  local developer overrides, and database archives outside the clone.
- Keep the preview on localhost. Test destructive operations only against
  disposable databases and isolated destinations.
- Test backup creation, destination delivery, and restore independently.
  Running unit checks alone does not establish that production data is recoverable.
- Use `archive/legacy-batch` for the original Batch snapshot and
  `development/allsqlbackup-mvp` for the earlier preview. Do not develop new
  features on those branches. New PowerShell or Batch tooling can be added later
  from the current application conventions.
