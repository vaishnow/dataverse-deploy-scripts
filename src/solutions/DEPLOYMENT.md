# Deployment Toolkit

PowerShell scripts that move the **<SolutionName>** solution and its assets between environments using the Power Platform CLI (`pac`). Building blocks for a CI/CD pipeline (pipeline YAML comes later); today they are run by hand from their folders (`deploy\`, `audit\`).

Two directions of flow:

- **Push assets into dev** — get locally edited web resources (JS/HTML) and rebuilt plugin assemblies into the dev environment so they can be tested and then exported onward.
- **Promote dev → staging** — export the managed solution from dev, version-track its source, and import it into staging.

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
- **For plugin builds:** Visual Studio or Build Tools (MSBuild, located automatically via `vswhere`), and NuGet packages already restored (build each plugin solution once in Visual Studio — the scripts do not restore).
- Each script self-anchors: it locates its shared config and the `exports\` / `unpacked\` folders by its own path, so you can run it from anywhere. The examples below assume you're **inside the script's folder** (`deploy\` for the deployment scripts, `audit\` for the audit script).

### Layout

```
src/solutions/
  _deploy-common.ps1     shared config loader (reads ..\..\solution-deploy-map.json)
  audit/    audit.ps1        unpack an exported zip into version-tracked source
  deploy/   deploy-solution.ps1  export-solution.ps1  import-solution.ps1
            push-plugins.ps1  push-webresources.ps1  check-js.ps1
            obfuscate-assembly.ps1  refresh-auth.ps1
  misc/     cleanup-duplicate-entity.ps1  other standalone utilities
  unpacked/ <SolutionName>/  output.log  the git-tracked unpacked source trees (audit output)
  exports/  build output — zips, work folders, build logs (gitignored)
```

### One-time auth setup

Each script selects a named auth profile. Create them once per machine (you sign in at the Microsoft prompt yourself):

```powershell
pac auth create --name dev --url <dev-env-url>
pac auth create --name stg --url <staging-env-url>
```

When a sign-in expires (`AADSTS70043`; conditional access can cap the refresh token), re-create the profiles with `deploy\refresh-auth.ps1`. Fill in the profile names and urls in its `$profiles` block first; the names must match `srcProfile` / `targetProfile` in the map.

```powershell
.\refresh-auth.ps1                 # re-create staging, then dev; leaves dev selected
.\refresh-auth.ps1 -Target dev     # one profile only
.\refresh-auth.ps1 -DeviceCode     # print a device code instead of opening a browser
```

### Multi-instance duplicate cleanup

`misc/cleanup-duplicate-entity.ps1` is a standalone utility with no JSON configuration
dependency. Edit its config block with an array of entries containing the expected
instance `Name` and PAC `AuthProfile`, plus the Web API entity set, ID/update fields,
and one-line FetchXML query, then run it from the `misc\` folder:

```powershell
$Instances = @(
    @{ Name = '<DevEnvironmentName>';    AuthProfile = '<srcProfile>' },
    @{ Name = '<StagingInstanceName>'; AuthProfile = '<targetProfile>' }
)
```

These values mirror `srcProfile`, `targetProfile`, `activeEnvironment`, and
`targetInstance` in `solution-deploy-map.json`. The cleanup script intentionally keeps
its own editable array so it remains standalone and does not require JSON parsing.

```powershell
.\cleanup-duplicate-entity.ps1
```

The script preflight-validates every profile and confirms that `pac env who` contains the
configured instance name before it performs any data operation. It aborts before mutation
if any profile is missing or points at the wrong organization. It then processes each instance: one match is updated with
the configured field set to `true`; multiple matches cause the newest `createdon` record
to be deleted and the fetch/check cycle to restart. A per-instance deletion cap prevents
an accidental infinite loop. Updates and deletes use the Dataverse Web API, so `az` must
be installed and signed in (`az login`) in addition to `pac`.

## The mapping file

`solution-deploy-map.json` (repo root) is the single source of truth for every script — both the **switchable config** (which environment, solution, and auth profiles the toolkit targets) and the **asset lists** (which web resources and plugins are pushable):

```json
{
  "activeEnvironment": "<DevEnvironmentName>",
  "activeSolution": "<SolutionName>",
  "srcProfile": "dev",
  "targetProfile": "stg",
  "targetInstance": "<StagingInstanceName>",
  "environments": {
    "<DevEnvironmentName>": {
      "url": "<dev-env-url>",
      "solutions": {
        "<SolutionName>": {
          "plugins": {
            "<AssemblyName>": "<repo-relative path to .csproj>"
          },
          "webresources": {
            "<logical name>": "<repo-relative path to local file>"
          }
        }
      }
    }
  }
}
```

Top-level config keys (every script reads its defaults from these; params override per-run):

- **`activeEnvironment`** — must match a key under `environments`.
- **`activeSolution`** — the solution all scripts export/import/push by default.
- **`webresourceSolution`** — solution that `push-webresources.ps1` round-trips, when the web resources live in a different solution than `activeSolution`. Optional: `null`/absent = use `activeSolution`. Its `webresources` block must exist under `environments.<env>.solutions.<webresourceSolution>`. An explicit `push-webresources -SolutionName <name>` still overrides per run.
- **`srcProfile`** / **`targetProfile`** — the `pac auth` profile names for source (dev) and target (staging).
- **`targetInstance`** — expected friendly/instance name of the import target. **Required** (import is irreversible, so the guard is mandatory): `import-solution.ps1` throws if it is empty, and otherwise runs `pac org who` and fails if the connected org's name does not contain this string (guards against importing into the wrong environment). Get the exact value with `pac auth select --name <targetProfile>; pac org who`.

Asset keys:

- **`url`** — used by the env guard: each push verifies the active `pac` org's host matches this before doing anything.
- **`webresources`** — key is the Dynamics logical name (e.g. `<publisher_/path/to/script.js>`, extension optional), value is the local source file. Add a line per web resource you want pushable.
- **`plugins`** — key is the assembly name (must match both the built DLL name and the unpacked `PluginAssemblies\<name>-<guid>` folder), value is the `.csproj`. Add a line per plugin.

Only mapped assets are pushed. To push something new, add it here first.

### Switching target

To point the whole toolkit at a different solution, environment, or profile, edit the top-level config keys **here only** — no script changes. To switch solution, set `activeSolution` (and ensure a matching block exists under `environments.<env>.solutions`). To switch environment or profiles, set `activeEnvironment` / `srcProfile` / `targetProfile`. The shared loader `_deploy-common.ps1` (`Get-DeployConfig`) feeds these into every script.

### Settings

An optional top-level `settings` block tunes how the scripts operate. **Every key is optional** — an absent key (or an absent `settings` block entirely) uses the default, which reproduces the original hardcoded behavior.

```json
"settings": {
  "solutionExport": { "type": "Managed", "autoCommit": true, "versionBump": "revision", "publishBeforeExport": true },
  "import": {
    "mode": "upgrade",
    "maxAsyncWaitMinutes": 60,
    "activatePlugins": true,
    "publishChanges": false,
    "skipLowerVersion": false,
    "forceOverwrite": false,
    "requireConfirm": true
  },
  "webresourcePush": { "syntaxCheck": "block" },
  "pluginPush": {
    "configuration": "Debug",
    "msbuildVerbosity": "minimal",
    "restore": false,
    "obfuscate": false,
    "obfuscateOnly": ["<AssemblyName>"],
    "obfuscatorPath": "<path/to/co.exe>",
    "obprojTemplate": "src/Obfuscator.obproj"
  }
}
```

| Key | Default | Effect |
|-----|---------|--------|
| `solutionExport.type` | `Managed` | Export type. Drives `pac solution export --managed`, the zip suffix (`_managed`/`_unmanaged`), **and** the `audit` unpack `-p` — all in lockstep. |
| `solutionExport.autoCommit` | `true` | Whether `export-solution` runs the audit stage+commit. `false` = refresh the unpacked tree only, no git. |
| `solutionExport.versionBump` | `revision` | Bump the online solution version before export via `pac solution online-version`. `none` = no bump; `revision`/`build`/`minor`/`major` bump that segment (`major.minor.build.revision`) and zero the lower ones. `export-solution -Version a.b.c.d` overrides this with an explicit version for that run. |
| `solutionExport.publishBeforeExport` | `true` | Run `pac solution publish` (publish all customizations) in dev before exporting, so unpublished form/script changes are captured. `false` = skip. |
| `import.mode` | `upgrade` | `upgrade` (`--stage-and-upgrade`, **deletes components removed since the last version** - the correct default for keeping the target in sync), `update` (plain, additive - never deletes removed components), or `holding` (`--import-as-holding`). Override per run with `import-solution -Mode <m>` / `deploy-solution -Mode <m>`. **First-time import into a target with no existing managed solution must use `-Mode update`** (upgrade stages as holding, which needs a prior version). |
| `import.maxAsyncWaitMinutes` | `60` | `--max-async-wait-time` for the staging import and the webresource round-trip import. |
| `import.activatePlugins` | `true` | `--activate-plugins`. |
| `import.publishChanges` | `false` | `--publish-changes` on the staging import. |
| `import.skipLowerVersion` | `false` | `--skip-lower-version` (idempotent re-import). |
| `import.forceOverwrite` | `false` | `--force-overwrite` (overwrite unmanaged customizations). |
| `import.requireConfirm` | `true` | Show the y/N prompt before import. `-Force` always skips it regardless. |
| `webresourcePush.syntaxCheck` | `block` | `node --check` on every mapped `.js` source before the push. `block` = abort on a syntax error, `warn` = report and push anyway, `off` = skip. Skipped with a warning when `node` is not on `PATH`. |
| `pluginPush.configuration` | `Debug` | Build configuration for `push-plugins` / `deploy -PushAssets`. |
| `pluginPush.msbuildVerbosity` | `minimal` | MSBuild `/v:` level. |
| `pluginPush.restore` | `false` | Run MSBuild `/restore` before build (removes the "restore in Visual Studio first" prerequisite). |
| `pluginPush.obfuscate` | `false` | Obfuscate the assemblies listed in `obfuscateOnly` before pushing them. Needs a licensed Crypto Obfuscator install. |
| `pluginPush.obfuscateOnly` | (empty) | Assembly names to obfuscate. Every other plugin is pushed as built. |
| `pluginPush.obfuscatorPath` | (empty) | Path to `co.exe`. Falls back to `co.exe` on `PATH`. |
| `pluginPush.obprojTemplate` | `src/Obfuscator.obproj` | Crypto Obfuscator project used as the settings template, relative to the map's folder. |

The **webresource round-trip stays Unmanaged** regardless of `solutionExport.type` — it must be editable to overwrite content, so it is not a setting.

## Scripts

| Script | Purpose |
|--------|---------|
| `push-plugins.ps1` | Build mapped plugin assemblies (MSBuild) and upload each to dev via `pac plugin push`. |
| `push-webresources.ps1` | Push mapped web-resource files into dev via a solution round-trip. Optional publish. |
| `export-solution.ps1` | Export the managed solution from dev, then `audit.ps1` (unpack + commit source). |
| `import-solution.ps1` | Import a managed zip into staging (async, plugins activated). |
| `deploy-solution.ps1` | Chain: optional asset push → export → import. |
| `audit.ps1` | Unpack a solution zip into the version-tracked source tree, optionally stage + commit. |
| `check-js.ps1` | Syntax-check `.js` files with node. Called by `push-webresources.ps1`. |
| `obfuscate-assembly.ps1` | Obfuscate and re-sign one built assembly. Called by `push-plugins.ps1`. |
| `refresh-auth.ps1` | Re-create expired `pac` auth profiles. |
| `_deploy-common.ps1` | Shared helpers dot-sourced by the others: `Get-DeployConfig` (reads the map config), `Assert-EnvGuard`, and the plugin-id cache helpers. Not run directly. |
| `plugin-ids.json` | Generated, env-keyed cache of resolved plugin assembly ids (repo root). Written by `push-plugins.ps1` on a cache miss; committed so the team skips re-fetching. |

Every script's identifier params (`-AuthProfile`, `-SolutionName`, `-Environment`, `-SrcProfile`, `-TargetProfile`) default from the map config and are shown as **map config** in the tables below; pass the param to override for one run.

### push-plugins.ps1

```powershell
.\push-plugins.ps1                       # build all mapped plugins (Debug) and push to dev
.\push-plugins.ps1 -Configuration Release
.\push-plugins.ps1 -RefreshIds           # ignore the id cache and re-fetch every assembly id
```

Pushes **every** plugin in the active solution's `plugins` block. For each: verifies the `.csproj`, then (after the env guard) resolves its assembly id, MSBuilds it, and runs `pac plugin push --type Assembly --pluginId <guid> --pluginFile <dll>`.

**Assembly ids** come from the `plugin-ids.json` cache (repo root, env-keyed, committed). On a cache miss the id is resolved live via `pac org fetch` against the `pluginassembly` entity and written back — so only new plugins trigger a fetch. `-RefreshIds` re-fetches all (use after an assembly is deleted+recreated). Because the id is org-global, one run pushes plugins regardless of which solution they belong to.

Updates the **assembly binary only**, and the assembly **must already be registered** in the target org (push updates an existing assembly). Unregistered assemblies are reported and abort the run — register them via the Plugin Registration Tool or import their solution first.

| Param | Default | Notes |
|-------|---------|-------|
| `-AuthProfile` | map config (`srcProfile`) | pac auth profile. |
| `-Configuration` | `Debug` | `Debug` or `Release`. |
| `-RefreshIds` | (off) | Ignore the cache and re-fetch every assembly id. |
| `-SolutionName` | map config (`activeSolution`) | Which map solution's `plugins` block to read. |
| `-Environment` | map config (`activeEnvironment`) | Which map environment. |
| `-MapPath` | `..\..\solution-deploy-map.json` | Mapping file. |

**Obfuscation** (off by default) runs between build and push for the assemblies in `pluginPush.obfuscateOnly`. The result goes to `exports\obfuscated\`, so `bin\` keeps the clean build. The assembly is re-signed with the csproj's own key, and the run aborts if the public key token changes or no output is produced. Keep `ObfuscationDisposition="1"` in the template: it leaves public types unrenamed, and renaming a registered plugin class would silently stop its steps.

### push-webresources.ps1

```powershell
.\push-webresources.ps1                  # push to dev, publish pending
.\push-webresources.ps1 -Publish         # push and publish (changes go live)
```

`pac` has no web-resource write command, so this round-trips the containing solution: export unmanaged → unpack → overwrite each mapped content file from its local source → pack → import back into dev. Both the source-file check and the unpacked-target check fail *before* any copy, so a stale map never produces a partial push. `-Publish` adds `--publish-changes` so form/script changes are live immediately; without it, publish is still pending.

| Param | Default | Notes |
|-------|---------|-------|
| `-AuthProfile` | map config (`srcProfile`) | pac auth profile. |
| `-Publish` | (off) | Publish customizations on import. |
| `-SolutionName` | map config (`activeSolution`) | Which map solution's `webresources` block. |
| `-Environment` | map config (`activeEnvironment`) | Which map environment. |
| `-MapPath` | `..\..\solution-deploy-map.json` | Mapping file. |

### export-solution.ps1

```powershell
.\export-solution.ps1                     # export managed from dev + audit commit
.\export-solution.ps1 -SkipAudit          # export only, no source-tree commit
```

Reads the solution version from the environment, exports a managed zip to `exports\<Name>_<version>_managed.zip`, then (unless `-SkipAudit`) runs `audit.ps1 -Stage -Commit` to unpack and commit the source tree.

### import-solution.ps1

```powershell
.\import-solution.ps1                      # newest zip in exports\, confirm before import
.\import-solution.ps1 -ZipPath ..\exports\..._managed.zip
.\import-solution.ps1 -Mode update         # first-time import (no existing solution in target)
.\import-solution.ps1 -Force               # no confirmation (CI)
```

Imports a managed zip into staging with `--activate-plugins --async`, using `import.mode` (default `upgrade`). Prompts for confirmation (showing the target org + import mode) unless `-Force`. Pass `-Mode update|upgrade|holding` to override the configured mode for one run - use `-Mode update` for the first import into a fresh target.

### deploy-solution.ps1

```powershell
.\deploy-solution.ps1                       # export dev → import staging (confirm)
.\deploy-solution.ps1 -Force                # no confirmation (CI)
.\deploy-solution.ps1 -SkipAudit            # skip the source-tree commit
.\deploy-solution.ps1 -PushAssets           # build+push plugins and web resources into dev first
.\deploy-solution.ps1 -PushAssets -Configuration Release
```

With `-PushAssets`, runs Step 0a (plugins) and Step 0b (web resources, forced `-Publish`) into dev before the export. Web resources are force-published here because unpublished content is not reliably carried by a solution export — shipping a managed zip with stale script content to staging would fail silently.

| Param | Default | Notes |
|-------|---------|-------|
| `-SrcProfile` | map config (`srcProfile`) | Source (export) profile. |
| `-TargetProfile` | map config (`targetProfile`) | Target (import) profile. |
| `-SolutionName` | map config (`activeSolution`) | Solution to export. |
| `-PushAssets` | (off) | Run the plugin + web-resource push first. |
| `-Configuration` | `Debug` | Plugin build config when `-PushAssets`. |
| `-Version` | map config (`versionBump`) | Explicit `a.b.c.d` version for the export bump. |
| `-Mode` | map config (`import.mode`) | Import mode `update`/`upgrade`/`holding` for the staging import. |
| `-SkipAudit` | (off) | Skip the source-tree commit. |
| `-Force` | (off) | Skip the staging import confirmation. |

## Common workflows

**Edit a form script, test it in dev:**
```powershell
.\push-webresources.ps1 -Publish
```

**Rebuild a plugin, test it in dev:**
```powershell
.\push-plugins.ps1                          # or -Configuration Release
```

**Promote everything to staging in one shot:**
```powershell
.\deploy-solution.ps1 -PushAssets
```
Pushes plugins + web resources to dev (published), exports the managed solution, commits the source tree, then imports into staging (confirm at the prompt).

**Just re-export and version-track dev (no staging):**
```powershell
.\export-solution.ps1
```

## Safety

- **Env guard** — both push scripts verify the active `pac` org host matches the map `url` before touching anything, so a re-pointed profile can't push into the wrong environment.
- **Explicit target** - after the guard, every org call is bound to the resolved url with `--environment`, so another `pac` process switching the active profile mid-run cannot redirect it.
- **Dev only for pushes** — pushes target dev (the recoverable source env); they never write to staging.
- **Fail-fast, all-or-nothing** — missing local files, missing csproj, unresolved plugin ids, or web resources absent from the export all throw *before* any build/copy/upload.
- **Failure leaves evidence** — on failure the push work folder under `exports\` is kept for inspection (cleaned only on success). `exports\` is gitignored.
- **Same-version re-import** — pushing unmanaged content back into dev at the same version updates in place; no version bump needed.

## Verification

1. Parse-check: `[System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path .\<script>.ps1), [ref]$null, [ref]$null)`.
2. `pac auth select --name dev; pac org who` — confirm the dev URL (env guard will pass).
3. `pac solution list` — confirm `<SolutionName>` is present and unmanaged in dev.
4. No-op web-resource push (untouched files) proves the full round-trip without changing behavior.
5. Guard test: run a push with `-AuthProfile stg` — expect the env-mismatch throw, nothing exported.
6. Real test: add a comment marker to one JS, `.\push-webresources.ps1 -Publish`, verify on the form (Ctrl+F5); or `.\push-plugins.ps1` and trigger the plugin in dev.

## Related

- [README.md](README.md) — the `audit.ps1` solution version tracker (line-level `git diff` between exports).
