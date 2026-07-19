# Solution Version Tracker

`audit.ps1` is a **PowerShell script** that tracks changes to the **<SolutionName>** managed solution over time. It unpacks each exported solution `.zip` into source XML and commits it to git. Once each version is committed, you can `git diff` two versions to see exactly which entities, forms, views, ribbons, or web resources changed between releases.

## Why it was built

A Dynamics 365 / Power Platform solution is shipped as an opaque `.zip`. Comparing two exports by hand — or trusting the maker portal's change history — is slow and unreliable, and there is no built-in way to see a line-level diff of what a release actually changed. This script turns each export into plain source files under version control, so the solution gets the same auditable history as any other code in the repo.

## Benefits

- **Line-level diffs** — see precisely which fields, forms, views, or ribbons changed between any two versions with `git diff`.
- **Full version history** — one commit per export, named after the solution zip, so the timeline is self-documenting.
- **Review and blame** — changes are reviewable in pull requests and traceable with `git blame`, like any other source.
- **No manual steps** — one command unpacks, stages, and commits; no hand-comparing zips.
- **Clean, stable logs** — volatile CLI banner lines are stripped so re-runs don't produce noise diffs.

## Files

| File | Purpose |
|------|---------|
| `audit.ps1` | Unpacks a solution zip, writes a trimmed unpack log, optionally stages and commits the result. |
| `<SolutionName>/` | The unpacked solution source tree (`Entities/`, `FormXml/`, `SavedQueries/`, etc.). Overwritten on every run. |
| `output.log` | Trimmed output of the last `pac solution unpack` run. |

## Prerequisites

- [Power Platform CLI](https://learn.microsoft.com/power-platform/developer/cli/introduction) (`pac`) on `PATH`.
- Run from this directory (`src/solutions/`) — paths are relative.

## Usage

```powershell
.\audit.ps1 -ZipPath <solution.zip> [-Stage] [-Commit]
.\audit.ps1 -ZipPath <solution.zip> -sc      # -sc = -Stage -Commit
```

| Param | Effect |
|-------|--------|
| `-ZipPath` | Path to the exported **managed** solution zip (required). |
| `-SolutionName` | Unpacked folder name. Defaults to the solution this repo tracks. |
| `-PackType` | `Managed` / `Unmanaged`. |
| `-Stage` | Stage `output.log` and the unpacked folder (`git add`). |
| `-Commit` | Commit staged changes with message `solution: <zip name>`. |
| `-sc` | Shorthand for `-Stage -Commit`. |

## What it does

1. Unpacks the zip into a temp folder, checking `pac`'s exit code.
2. On success, swaps the temp folder into `<SolutionName>\` — a failed unpack never destroys the previous tree.
3. Strips the volatile CLI banner lines from the unpack output (they change every run) so `output.log` diffs cleanly between versions.
4. With `-Stage`, stages `output.log` and the unpacked folder.
5. With `-Commit`, commits as `solution: <zip name>` (zip filename without extension).

## Notes

- The commit message uses the zip filename, so name exports consistently (e.g. `..._<version>_managed.zip`) to keep history readable.
