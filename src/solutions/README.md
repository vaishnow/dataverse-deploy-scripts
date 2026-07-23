# Solution Tooling

Two related toolsets for the **<SolutionName>** (and other mapped) Dynamics 365 / Power Platform solutions, driven by the Power Platform CLI (`pac`).

## Layout

```
src/solutions/
  _deploy-common.ps1     shared config loader (reads ..\..\solution-deploy-map.json)
  DEPLOYMENT.md          full deployment-toolkit docs
  audit/                 solution version tracker (this README's original tool)
  deploy/                the deployment pipeline (push / export / import / deploy)
  unpacked/              git-tracked unpacked source trees + output.log (audit output)
  exports/               build output — zips, work folders, logs (gitignored)
```

- **`deploy/`** — moves solutions and assets between environments (push plugins/web resources into dev, export managed from dev, import into staging). See [DEPLOYMENT.md](DEPLOYMENT.md).
- **`audit/`** — turns each exported solution zip into version-controlled source so you can `git diff` two releases. Described below.

---

## Audit — Solution Version Tracker

`audit/audit.ps1` unpacks an exported solution `.zip` into source XML under `unpacked/<SolutionName>/` and commits it to git. Once each version is committed, `git diff` between two versions shows exactly which entities, forms, views, ribbons, or web resources changed.

### Why

A solution ships as an opaque `.zip`. Comparing two exports by hand — or trusting the maker portal's change history — is slow and unreliable, and there is no built-in line-level diff of what a release changed. This turns each export into plain source files under version control, giving the solution the same auditable history as any other code in the repo.

### Benefits

- **Line-level diffs** — see precisely which fields, forms, views, or ribbons changed between any two versions with `git diff`.
- **Full version history** — one commit per export, named after the solution zip, so the timeline is self-documenting.
- **Review and blame** — changes are reviewable in pull requests and traceable with `git blame`.
- **Clean, stable logs** — volatile CLI banner lines are stripped so re-runs don't produce noise diffs.

### Usage

Run from `audit/`:

```powershell
.\audit.ps1 -ZipPath <solution.zip> [-Stage] [-Commit]
.\audit.ps1 -ZipPath <solution.zip> -sc      # -sc = -Stage -Commit
```

| Param | Effect |
|-------|--------|
| `-ZipPath` | Path to the exported solution zip (required). |
| `-SolutionName` | Unpacked folder name under `unpacked\`. Defaults to the map's `activeSolution`. |
| `-PackType` | `Managed` / `Unmanaged`. Defaults to the map's `solutionExport.type`. |
| `-Stage` | `git add` the unpacked tree + `output.log`. |
| `-Commit` | `git commit` with message `solution: <zip name>`. |
| `-sc` | Shorthand for `-Stage -Commit`. |

`export-solution.ps1` calls this automatically (unless `-SkipAudit`), so you rarely run it directly.

### What it does

1. Unpacks the zip into a temp folder under `unpacked\`, checking `pac`'s exit code.
2. On success, swaps the temp folder into `unpacked\<SolutionName>\` (a failed unpack never destroys the previous tree — a bug in the original batch script this was ported from).
3. Strips the volatile CLI banner lines from the unpack output and writes `unpacked\output.log` so it diffs cleanly between versions.
4. With `-Stage` / `-Commit`, stages and commits the unpacked tree + log.

### Notes

- The commit message uses the zip filename, so name exports consistently (e.g. `..._<version>_managed.zip`) to keep history readable.
