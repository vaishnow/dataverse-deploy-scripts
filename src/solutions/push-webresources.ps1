<#
.SYNOPSIS
Pushes local web-resource script files into the dev environment via a pac solution round-trip.

.DESCRIPTION
pac CLI has no web-resource write command, so this round-trips the containing solution:
  1. Load webresource-env-solution-map.json (logical name -> local path)
  2. Verify every local source file exists
  3. pac auth select -> dev profile; guard that the profile's org matches the map url
  4. pac solution export (unmanaged) -> unpack
  5. Overwrite each unpacked web-resource content file from its mapped local file
  6. pac solution pack -> import back into dev
  7. -Publish: publish customizations on import (form/script changes go live)

Runs against dev only (the source env, recoverable). On failure the work folder under
exports\ is left in place for inspection.

One-time setup:
  pac auth create --name dev --url <dev-env-url>

.EXAMPLE
.\push-webresources.ps1
.\push-webresources.ps1 -Publish
#>
param(
    [string]$AuthProfile = "dev",
    [string]$Environment = "<DevEnvironmentName>",
    [string]$SolutionName = "<SolutionName>",
    [string]$MapPath = "..\..\webresource-env-solution-map.json",
    [switch]$Publish
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

if (-not (Test-Path $MapPath)) { throw "Mapping file not found: $MapPath" }
$mapFull = (Resolve-Path $MapPath).Path
$repoRoot = Split-Path $mapFull
$map = Get-Content $mapFull -Raw | ConvertFrom-Json

$env = $map.environments.$Environment
if (-not $env) { throw "Environment '$Environment' not found in $MapPath." }
$solution = $env.solutions.$SolutionName
if (-not $solution -or -not $solution.webresources) { throw "Solution '$SolutionName' has no webresources in $MapPath." }
$webresources = $solution.webresources.PSObject.Properties

# 1. Verify every local source file exists before any pac call.
$missingLocal = @()
foreach ($wr in $webresources) {
    $local = Join-Path $repoRoot $wr.Value
    if (-not (Test-Path $local)) { $missingLocal += "$($wr.Value)  (for $($wr.Name))" }
}
if ($missingLocal.Count -gt 0) { throw "Local source file(s) missing:`n  $($missingLocal -join "`n  ")" }

# 2. Auth + env guard.
pac auth select --name $AuthProfile
if ($LASTEXITCODE -ne 0) { throw "pac auth select failed for profile '$AuthProfile'. Run: pac auth create --name $AuthProfile --url <env-url>" }

$expectedHost = ([Uri]$env.url).Host
$who = pac org who | Out-String
if ($LASTEXITCODE -ne 0) { throw "pac org who failed." }
if ($who -notmatch [Regex]::Escape($expectedHost)) {
    throw "Env guard: active org does not match map url host '$expectedHost'. Aborting to avoid pushing into the wrong environment.`n$who"
}

# 3. Work folder (under gitignored exports\).
$work = "exports\push-webresources"
if (Test-Path $work) { Remove-Item $work -Recurse -Force }
New-Item -ItemType Directory $work | Out-Null

# 4. Export unmanaged + unpack.
$zip = "$work\$SolutionName.zip"
pac solution export --name $SolutionName --path $zip
if ($LASTEXITCODE -ne 0) { throw "pac solution export failed for '$SolutionName'." }
if (-not (Test-Path $zip)) { throw "Export reported success but zip not found: $zip" }

$unpacked = "$work\$SolutionName"
pac solution unpack -z $zip -f $unpacked -p Unmanaged
if ($LASTEXITCODE -ne 0) { throw "pac solution unpack failed for $zip." }

# 5. Resolve unpacked targets; fail listing all missing before copying anything.
$wrRoot = Join-Path $unpacked "WebResources"
$targets = @{}
$missingTarget = @()
foreach ($wr in $webresources) {
    $rel = $wr.Name -replace '/', '\'
    $target = Join-Path $wrRoot $rel
    if (Test-Path $target) { $targets[$wr.Value] = $target }
    else { $missingTarget += "$($wr.Name)  ->  $target" }
}
if ($missingTarget.Count -gt 0) {
    throw "Web resource(s) not found in the exported solution (stale map or renamed in env):`n  $($missingTarget -join "`n  ")"
}

# 6. Copy local content over unpacked content.
foreach ($wr in $webresources) {
    $local = Join-Path $repoRoot $wr.Value
    Copy-Item $local $targets[$wr.Value] -Force
    Write-Host "  $($wr.Name) <- $($wr.Value)"
}

# 7. Pack to a new zip (keep the exported one for diagnosis) + import back into dev.
$pushZip = "$work\$($SolutionName)_push.zip"
pac solution pack -z $pushZip -f $unpacked -p Unmanaged
if ($LASTEXITCODE -ne 0) { throw "pac solution pack failed." }

if ($Publish) { pac solution import --path $pushZip --async --max-async-wait-time 60 --publish-changes }
else { pac solution import --path $pushZip --async --max-async-wait-time 60 }
if ($LASTEXITCODE -ne 0) { throw "pac solution import failed." }

Remove-Item $work -Recurse -Force
Write-Host "Pushed $($webresources.Count) web resource(s) into '$Environment'."
if (-not $Publish) { Write-Host "Publish pending: run with -Publish (or publish in the maker portal) before the changes show on forms." }
