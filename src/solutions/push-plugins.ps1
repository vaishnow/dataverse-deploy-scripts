<#
.SYNOPSIS
Builds mapped plugin assemblies and pushes them into the dev environment via pac plugin push.

.DESCRIPTION
For each plugin listed in solution-deploy-map.json under the solution's "plugins" block:
  1. Resolve the plugin assembly id from the committed unpacked solution tree
     (PluginAssemblies\<AssemblyName>-<PluginAssemblyId>)
  2. pac auth select -> dev profile; guard that the profile's org matches the map url
  3. MSBuild the csproj (net462 classic project)
  4. pac plugin push --type Assembly -> upload the rebuilt DLL to the existing assembly

Updates the assembly binary only. Brand-new plugin types/steps still need registering
in dev via the Plugin Registration Tool first. NuGet packages must already be restored
(build the solution once in Visual Studio).

Profile, environment and solution default to the map config (solution-deploy-map.json:
srcProfile / activeEnvironment / activeSolution); pass the matching param to override.

One-time setup:
  pac auth create --name <srcProfile> --url <dev-env-url>

.EXAMPLE
.\push-plugins.ps1
.\push-plugins.ps1 -Configuration Release
#>
param(
    [string]$AuthProfile,
    [string]$Environment,
    [string]$SolutionName,
    [string]$MapPath,
    [ValidateSet("Debug", "Release")][string]$Configuration = "Debug"
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
. (Join-Path $PSScriptRoot '_deploy-common.ps1')

$cfg = Get-DeployConfig -Environment $Environment -SolutionName $SolutionName -MapPath $MapPath
if (-not $AuthProfile) { $AuthProfile = $cfg.SrcProfile }
$Environment = $cfg.Environment
$SolutionName = $cfg.SolutionName
$repoRoot = $cfg.RepoRoot

if (-not $cfg.EnvNode) { throw "Environment '$Environment' not found in $($cfg.MapPath)." }
$solution = $cfg.SolutionNode
if (-not $solution -or -not $solution.plugins) { throw "Solution '$SolutionName' has no plugins in $($cfg.MapPath)." }
$plugins = $solution.plugins.PSObject.Properties

# 1. Locate MSBuild.
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path $vswhere)) { throw "vswhere not found: $vswhere (install Visual Studio or Build Tools)." }
$msbuild = & $vswhere -latest -requires Microsoft.Component.MSBuild -find "MSBuild\**\Bin\MSBuild.exe" | Select-Object -First 1
if (-not $msbuild) { throw "MSBuild not found via vswhere." }

# 2. Verify csproj + resolve plugin id per assembly before building anything.
$pluginAsmRoot = Join-Path $SolutionName "PluginAssemblies"
$jobs = @()
$errors = @()
foreach ($p in $plugins) {
    $name = $p.Name
    $csproj = Join-Path $repoRoot $p.Value
    if (-not (Test-Path $csproj)) { $errors += "csproj missing: $($p.Value)  (for $name)"; continue }

    # SolutionPackager strips dots from PluginAssemblies folder names, so match the folder on
    # the dot-stripped assembly name; $name (dotted) still matches the built DLL (bin\...\$name.dll).
    $folderKey = $name -replace '\.', ''
    $folders = @(Get-ChildItem $pluginAsmRoot -Directory -Filter "$folderKey-*" -ErrorAction SilentlyContinue)
    if ($folders.Count -ne 1) { $errors += "Expected exactly one PluginAssemblies folder '$folderKey-*', found $($folders.Count)."; continue }
    $pluginId = $folders[0].Name -replace "^$([Regex]::Escape($folderKey))-", ''

    $jobs += [pscustomobject]@{ Name = $name; Csproj = $csproj; PluginId = $pluginId }
}
if ($errors.Count -gt 0) { throw "Cannot proceed:`n  $($errors -join "`n  ")" }

# 3. Auth + env guard.
pac auth select --name $AuthProfile
if ($LASTEXITCODE -ne 0) { throw "pac auth select failed for profile '$AuthProfile'. Run: pac auth create --name $AuthProfile --url <env-url>" }

Assert-EnvGuard $cfg.Url

# 4. Build + push each assembly.
foreach ($j in $jobs) {
    Write-Host "Building $($j.Name) ($Configuration)..."
    & $msbuild $j.Csproj /p:Configuration=$Configuration /v:minimal /nologo
    if ($LASTEXITCODE -ne 0) { throw "MSBuild failed for $($j.Name)." }

    $dll = Join-Path (Split-Path $j.Csproj) "bin\$Configuration\$($j.Name).dll"
    if (-not (Test-Path $dll)) { throw "Build succeeded but DLL not found: $dll" }

    pac plugin push --type Assembly --pluginId $j.PluginId --pluginFile $dll
    if ($LASTEXITCODE -ne 0) { throw "pac plugin push failed for $($j.Name)." }
    Write-Host "  pushed $($j.Name) -> $($j.PluginId)"
}

Write-Host "Pushed $($jobs.Count) plugin assembly(ies) into '$Environment'."
