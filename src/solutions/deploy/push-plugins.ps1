<#
.SYNOPSIS
Builds mapped plugin assemblies and pushes them into the dev environment via pac plugin push.

.DESCRIPTION
For each plugin listed in solution-deploy-map.json under the solution's "plugins" block:
  1. Verify the csproj exists, then locate MSBuild
  2. pac auth select -> dev profile; guard that the profile's org matches the map url
  3. Resolve each assembly id from the plugin-ids.json cache; live pac org fetch only on a miss
     (id is org-global). -RefreshIds forces a re-fetch of all.
  4. MSBuild the csproj (net462 classic project)
  5. pac plugin push --type Assembly -> upload the rebuilt DLL to the existing assembly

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

# 3. Resolve assembly ids cache-first; live-fetch only on a miss, then persist the cache.
$cachePath = Join-Path $repoRoot 'plugin-ids.json'
$cache = if ($RefreshIds) { @{} } else { Get-PluginIdCache -Path $cachePath -Environment $Environment }
$jobs = @()
$missing = @()
$dirty = $false
foreach ($p in $plugins) {
    $id = $cache[$p.Name]
    if (-not $id) {
        $id = Get-PluginAssemblyId $p.Name
        if ($id) { $cache[$p.Name] = $id; $dirty = $true }
    }
    if (-not $id) { $missing += $p.Name; continue }
    $jobs += [pscustomobject]@{ Name = $p.Name; Csproj = (Join-Path $repoRoot $p.Value); PluginId = $id }
}
if ($dirty) { Save-PluginIdCache -Path $cachePath -Environment $Environment -Ids $cache }
if ($missing.Count -gt 0) { throw "Not registered in '$Environment' (register via PRT / import their solution first):`n  $($missing -join "`n  ")" }

# 4. Build + push each assembly. MSBuild output goes to a log (gitignored) to keep the console clean.
if (-not (Test-Path $cfg.ExportsDir)) { New-Item -ItemType Directory $cfg.ExportsDir | Out-Null }
$buildLog = Join-Path $cfg.ExportsDir "push-plugins-build.log"
Remove-Item $buildLog -ErrorAction SilentlyContinue

$verbosity = $cfg.Settings.PluginMsbuildVerbosity
foreach ($j in $jobs) {
    Write-Host "Building $($j.Name) ($Configuration)..."
    "===== $($j.Name) ($Configuration) =====" | Add-Content $buildLog
    $buildArgs = @($j.Csproj)
    if ($cfg.Settings.PluginRestore) { $buildArgs += '/restore' }
    $buildArgs += @("/p:Configuration=$Configuration", "/v:$verbosity", '/nologo')
    & $msbuild @buildArgs *>> $buildLog
    if ($LASTEXITCODE -ne 0) { throw "MSBuild failed for $($j.Name). See $buildLog" }

    $dll = Join-Path (Split-Path $j.Csproj) "bin\$Configuration\$($j.Name).dll"
    if (-not (Test-Path $dll)) { throw "Build succeeded but DLL not found: $dll" }

    pac plugin push --type Assembly --pluginId $j.PluginId --pluginFile $dll
    if ($LASTEXITCODE -ne 0) { throw "pac plugin push failed for $($j.Name)." }
    Write-Host "  pushed $($j.Name) -> $($j.PluginId)"
}

Write-Host "Pushed $($jobs.Count) plugin assembly(ies) into '$Environment'."
