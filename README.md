# Solution Deployment PowerShell Toolkit

PowerShell scripts that move a Dynamics 365 / Dataverse solution and its assets between environments with the Power Platform CLI (`pac`) - export a managed solution from dev, unpack it into version-controlled source, import it into staging, and push locally edited plugin assemblies and web resources back into dev.

The scripts themselves are generic. Everything environment-specific lives in one JSON file, so the toolkit drops into any repo that holds the actual solution code.

```
 local edits                        dev env                         staging env
 ───────────                        ───────                         ───────────
 push-plugins.ps1     ─build+push─▶ plugins
 push-webresources.ps1 ─round-trip─▶ web resources
                                      │
                    export-solution.ps1 ─export managed─▶ zip ─audit.ps1─▶ git
                                      │
                                      └────────── import-solution.ps1 ──────▶ imported
                    (deploy-solution.ps1 chains the last two, optionally the first two)
```

## Prerequisites

- [Power Platform CLI](https://learn.microsoft.com/power-platform/developer/cli/introduction) (`pac`) on `PATH`.
- Windows PowerShell 5.1 or PowerShell 7+.
- **Optional:** Node.js, to syntax-check `.js` web resources before a push.
- **For plugin builds only:** Visual Studio or Build Tools (MSBuild is located automatically via `vswhere`), with NuGet packages already restored - or set `pluginPush.restore` to `true` in the map.

## Installing into a repo

The toolkit expects a fixed shape: the scripts two levels down, the config at the repo root. `_deploy-common.ps1` reads the map as `..\..\solution-deploy-map.json`.

1. Copy `src/solutions/` into the host repo at `<host-repo>/src/solutions/`.
2. Copy `solution-deploy-map.json` and `plugin-ids.json` to `<host-repo>/` (the repo root).
3. Fill in the placeholders in `solution-deploy-map.json` - see [src/solutions/DEPLOYMENT.md](src/solutions/DEPLOYMENT.md) for what every key does:
   - `activeEnvironment`, `activeSolution`, `webresourceSolution`
   - `srcProfile` / `targetProfile` - `pac auth` profile names for dev and staging
   - `targetInstance` - the staging org's friendly name; the import refuses to run without it
   - `environments.<env>.url`, and the `plugins` / `webresources` asset lists
4. Delete the sample rows in `plugin-ids.json` (or the whole file) - `push-plugins.ps1` resolves and caches real assembly ids on first run.
5. Only if you obfuscate plugins: copy `src/Obfuscator.obproj` to `<host-repo>/src/`, then set `pluginPush.obfuscate` and `obfuscateOnly` in the map.
6. Create the two auth profiles once per machine:

   ```powershell
   pac auth create --name <srcProfile> --url <dev-env-url>
   pac auth create --name <targetProfile> --url <staging-env-url>
   ```

Paths inside the map (`.csproj` files, web-resource sources) are **relative to the map's own folder**, i.e. the host repo root - so they line up with wherever that repo keeps its plugin and script code. To put the toolkit somewhere else, pass `-MapPath <path>` per run.

## Scripts

All under `src/solutions/`. Each takes its defaults from the map; every identifier param overrides for one run.

| Script | Purpose |
|--------|---------|
| `deploy/deploy-solution.ps1` | Chains the whole flow: optional asset push → export → import. |
| `deploy/export-solution.ps1` | Bumps the online version, exports the managed solution from dev, then runs the audit unpack + commit. |
| `deploy/import-solution.ps1` | Imports a managed zip into staging (async, plugins activated), with a mandatory target-org guard and a parsed explanation of any failure. |
| `deploy/push-plugins.ps1` | MSBuilds each mapped plugin assembly and uploads it via `pac plugin push`. |
| `deploy/push-webresources.ps1` | Pushes mapped web-resource files into dev through a solution export/pack/import round-trip. |
| `deploy/check-js.ps1` | Syntax-checks `.js` files with node; called by the web-resource push. |
| `deploy/obfuscate-assembly.ps1` | Obfuscates and re-signs one plugin assembly; called by the plugin push when enabled. |
| `deploy/refresh-auth.ps1` | Re-creates expired `pac` auth profiles. Fill in its `$profiles` block first. |
| `audit/audit.ps1` | Unpacks an exported zip into a version-tracked source tree, optionally staging and committing it. |
| `misc/dump-webresources.ps1` | Standalone: lists a solution's web resources and can add them all to another solution. |
| `misc/cleanup-duplicate-entity.ps1` | Standalone: **deletes** duplicate records matching a query and sets a flag on the one left. Edit its config block first; needs `az`. |
| `_deploy-common.ps1` | Shared helpers (config loader, env guards, version bump, import-failure parsing, plugin-id cache). Dot-sourced, not run directly. |

## Safety

Both irreversible operations are guarded before anything is written:

- **Export** verifies the connected org's host matches the map's `url` before publishing or bumping the version.
- **Import** refuses to run unless `targetInstance` is set, and fails if the connected org's name does not match it. `import.mode` defaults to `upgrade`, which **deletes components removed since the last version** - a first import into an empty target needs `-Mode update`.

## Docs

- [src/solutions/DEPLOYMENT.md](src/solutions/DEPLOYMENT.md) - full reference: every map key, every setting, every script's params.
- [src/solutions/README.md](src/solutions/README.md) - the audit tool: why solution source is version-tracked and how to diff two releases.
