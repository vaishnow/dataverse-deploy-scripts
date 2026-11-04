<#
.SYNOPSIS
Builds mapped plugin assemblies and pushes them into the dev environment via pac plugin push.

.DESCRIPTION
For each plugin listed in solution-deploy-map.json under the solution's "plugins" block:
  1. Verify the csproj exists, then locate MSBuild
  2. pac auth select -> dev profile; guard that the profile's org matches the map url
  3. Resolve each assembly id from the plugin-ids.json cache; live pac org fetch only on a miss
     (id is org-global). -RefreshIds forces a re-fetch of all.
  4. MSBuild every csproj (net462 classic project). A build failure is non-fatal: it is
     warned in red, collected, and skipped so the remaining plugins still push.
  5. Obfuscate the assemblies opted in via settings.pluginPush (obfuscate + obfuscateOnly),
     writing the result under exports\obfuscated\ so bin\ keeps the clean build
  6. pac plugin push --type Assembly -> upload each rebuilt DLL to its existing assembly

Updates the assembly binary only. The assembly must already be registered in the target org
(push updates an existing assembly); brand-new plugin types/steps still need registering via
the Plugin Registration Tool first. NuGet packages must already be restored (build the
solution once in Visual Studio).

Profile, environment and solution default to the map config (solution-deploy-map.json:
srcProfile / activeEnvironment / activeSolution); pass the matching param to override.

One-time setup:
  pac auth create --name <srcProfile> --url <dev-env-url>

.EXAMPLE
.\push-plugins.ps1
.\push-plugins.ps1 -Configuration Release
.\push-plugins.ps1 -RefreshIds          # ignore the cache and re-fetch every assembly id
#>
param(
    [string]$AuthProfile,
    [string]$Environment,
    [string]$SolutionName,
    [string]$MapPath,
    [ValidateSet("Debug", "Release")][string]$Configuration,
    [switch]$RefreshIds
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
. (Join-Path $PSScriptRoot '..\_deploy-common.ps1')

$cfg = Get-DeployConfig -Environment $Environment -SolutionName $SolutionName -MapPath $MapPath
if (-not $AuthProfile) { $AuthProfile = $cfg.SrcProfile }
if (-not $Configuration) { $Configuration = $cfg.Settings.PluginConfiguration }
$Environment = $cfg.Environment
$SolutionName = $cfg.SolutionName
$repoRoot = $cfg.RepoRoot

if (-not $cfg.EnvNode) { throw "Environment '$Environment' not found in $($cfg.MapPath)." }
$solution = $cfg.SolutionNode
if (-not $solution -or -not $solution.plugins) { throw "Solution '$SolutionName' has no plugins in $($cfg.MapPath)." }
$plugins = $solution.plugins.PSObject.Properties

# 1. Verify every csproj exists (offline fail-fast), then locate MSBuild.
$missingCsproj = @()
foreach ($p in $plugins) {
    if (-not (Test-Path (Join-Path $repoRoot $p.Value))) { $missingCsproj += "$($p.Value)  (for $($p.Name))" }
}
if ($missingCsproj.Count -gt 0) { throw "csproj missing:`n  $($missingCsproj -join "`n  ")" }

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path $vswhere)) { throw "vswhere not found: $vswhere (install Visual Studio or Build Tools)." }
$msbuild = & $vswhere -latest -requires Microsoft.Component.MSBuild -find "MSBuild\**\Bin\MSBuild.exe" | Select-Object -First 1
if (-not $msbuild) { throw "MSBuild not found via vswhere." }

# 2. Auth + env guard (id resolution below needs the env).
pac auth select --name $AuthProfile
if ($LASTEXITCODE -ne 0) { throw "pac auth select failed for profile '$AuthProfile'. Run: pac auth create --name $AuthProfile --url <env-url>" }

Assert-EnvGuard $cfg.Url

# Bind every org call to the mapped url - pac's active auth profile is global machine state and
# another pac process can retarget it between the id lookups and the pushes below.
$envArgs = Get-EnvArgs $cfg.Url

# 3. Resolve assembly ids cache-first; live-fetch only on a miss, then persist the cache.
$cachePath = Join-Path $repoRoot 'plugin-ids.json'
$cache = if ($RefreshIds) { @{} } else { Get-PluginIdCache -Path $cachePath -Environment $Environment }
$jobs = @()
$missing = @()
$dirty = $false
foreach ($p in $plugins) {
    $id = $cache[$p.Name]
    if (-not $id) {
        $id = Get-PluginAssemblyId $p.Name -Environment $cfg.Url
        if ($id) { $cache[$p.Name] = $id; $dirty = $true }
    }
    if (-not $id) { $missing += $p.Name; continue }
    $jobs += [pscustomobject]@{ Name = $p.Name; Csproj = (Join-Path $repoRoot $p.Value); PluginId = $id }
}
if ($dirty) { Save-PluginIdCache -Path $cachePath -Environment $Environment -Ids $cache }
if ($missing.Count -gt 0) { throw "Not registered in '$Environment' (register via PRT / import their solution first):`n  $($missing -join "`n  ")" }

# 4. Build every assembly. MSBuild output goes to a log (gitignored) to keep the console clean.
#    A build failure is NOT fatal: warn in red, collect it, and carry on so one bad plugin
#    does not block pushing the rest.
if (-not (Test-Path $cfg.ExportsDir)) { New-Item -ItemType Directory $cfg.ExportsDir | Out-Null }
$buildLog = Join-Path $cfg.ExportsDir "push-plugins-build.log"
Remove-Item $buildLog -ErrorAction SilentlyContinue

$verbosity = $cfg.Settings.PluginMsbuildVerbosity
$failedBuilds = @()
$built = @()
$obfuscated = @()
if ($cfg.Settings.PluginObfuscate -and $cfg.Settings.PluginObfuscateOnly.Count -eq 0) {
    Write-Warning "settings.pluginPush.obfuscate is true but obfuscateOnly is empty - every assembly will be pushed unobfuscated."
}
foreach ($j in $jobs) {
    Write-Host "Building $($j.Name) ($Configuration)..."
    "===== $($j.Name) ($Configuration) =====" | Add-Content $buildLog
    $buildArgs = @($j.Csproj)
    if ($cfg.Settings.PluginRestore) { $buildArgs += '/restore' }
    $buildArgs += @("/p:Configuration=$Configuration", "/v:$verbosity", '/nologo')
    & $msbuild @buildArgs *>> $buildLog
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  build FAILED: $($j.Name) (MSBuild exit $LASTEXITCODE, see $buildLog)" -ForegroundColor Red
        $failedBuilds += "$($j.Name)  (MSBuild exit $LASTEXITCODE)"
        continue
    }

    $dll = Join-Path (Split-Path $j.Csproj) "bin\$Configuration\$($j.Name).dll"
    if (-not (Test-Path $dll)) {
        Write-Host "  build FAILED: $($j.Name) (build OK but DLL not found: $dll)" -ForegroundColor Red
        $failedBuilds += "$($j.Name)  (DLL not found: $dll)"
        continue
    }

    # Obfuscate before the push when this plugin is opted in. Unlike a build failure this is
    # fatal: pushing the clean DLL after the config asked for an obfuscated one would quietly
    # defeat the whole point.
    if ($cfg.Settings.PluginObfuscate -and $cfg.Settings.PluginObfuscateOnly -contains $j.Name) {
        $dll = & (Join-Path $PSScriptRoot 'obfuscate-assembly.ps1') -Dll $dll -Csproj $j.Csproj `
            -OutDir (Join-Path $cfg.ExportsDir 'obfuscated') `
            -ObprojTemplate (Join-Path $repoRoot $cfg.Settings.PluginObprojTemplate) `
            -ObfuscatorPath $cfg.Settings.PluginObfuscatorPath
        Write-Host "  obfuscated -> $dll" -ForegroundColor Yellow
        $obfuscated += $j.Name
    }

    $built += [pscustomobject]@{ Name = $j.Name; PluginId = $j.PluginId; Dll = $dll }
}

# 5. Push the successfully-built assemblies (a push failure IS fatal).
if ($built.Count -eq 0) { throw "All plugin builds failed; nothing to push (see $buildLog)." }
foreach ($b in $built) {
    pac plugin push @envArgs --type Assembly --pluginId $b.PluginId --pluginFile $b.Dll
    if ($LASTEXITCODE -ne 0) { throw "pac plugin push failed for $($b.Name)." }
    # Green for the push, with a yellow obfuscated marker on the same line so a scan of the output
    # shows at a glance which assemblies went up protected.
    Write-Host "  pushed $($b.Name) -> $($b.PluginId)" -ForegroundColor Green -NoNewline
    if ($obfuscated -contains $b.Name) { Write-Host "  [obfuscated]" -ForegroundColor Yellow -NoNewline }
    Write-Host ""
}

Write-Host "Pushed $($built.Count) of $($jobs.Count) plugin assembly(ies) into '$Environment'" -ForegroundColor Green -NoNewline
if ($obfuscated.Count -gt 0) { Write-Host " ($($obfuscated.Count) obfuscated)" -ForegroundColor Yellow -NoNewline }
Write-Host ""

# Final red summary of any builds that were skipped.
if ($failedBuilds.Count -gt 0) {
    Write-Host ""
    Write-Host "Build FAILED for $($failedBuilds.Count) plugin(s) - NOT pushed (see $buildLog):" -ForegroundColor Red
    foreach ($f in $failedBuilds) { Write-Host "  $f" -ForegroundColor Red }
}
