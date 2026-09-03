<#
.SYNOPSIS
Exports the managed solution from the dev environment and version-tracks it via audit.ps1.

.DESCRIPTION
CI/CD building block (pipeline YAML comes later). Steps:
  1. pac auth select -> dev profile
  2. Read the solution version from the environment
  3. pac solution export (managed) -> exports\<Name>_<version>_managed.zip
  4. audit.ps1 <zip> -Stage -Commit  -> unpack + stage + commit the source tree

Profile and solution default to the map config (solution-deploy-map.json:
srcProfile / activeSolution); pass -AuthProfile / -SolutionName to override.

One-time setup:
  pac auth create --name <srcProfile> --url <dev-env-url>

.EXAMPLE
.\export-solution.ps1
.\export-solution.ps1 -SolutionName SomeOtherSolution -SkipAudit
#>
param(
    [string]$AuthProfile,
    [string]$SolutionName,
    [string]$Version,
    [switch]$SkipAudit
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
. (Join-Path $PSScriptRoot '..\_deploy-common.ps1')

$cfg = Get-DeployConfig -SolutionName $SolutionName
if (-not $AuthProfile) { $AuthProfile = $cfg.SrcProfile }
$SolutionName = $cfg.SolutionName
$s = $cfg.Settings

pac auth select --name $AuthProfile
if ($LASTEXITCODE -ne 0) { throw "pac auth select failed for profile '$AuthProfile'. Run: pac auth create --name $AuthProfile --url <env-url>" }

# Guard before any irreversible write (publish-all / online-version bump): confirm the selected
# profile can reach the map's active-environment host. Fails safe if no url is resolved.
Assert-EnvGuard $cfg.Url

# Bind every org call to the mapped url. pac's active auth profile is global machine state, so
# without this a concurrent pac elsewhere can retarget individual calls mid-run - which is how a
# publish once landed in staging while the version bump went to dev.
$envArgs = Get-EnvArgs $cfg.Url

# Publish pending customizations in dev first so the export captures the latest state.
if ($s.ExportPublishBeforeExport)
{
    Write-Host "Publishing all customizations before export..."
    pac solution publish @envArgs
    if ($LASTEXITCODE -ne 0) { throw "pac solution publish failed." }
}

# Version from the environment -> zip named like the existing convention: <Name>_1_0_0_48_<type>.zip
$solutions = pac solution list @envArgs --json | ConvertFrom-Json
$solution = $solutions | Where-Object { $_.SolutionUniqueName -eq $SolutionName }
if (-not $solution) { throw "Solution '$SolutionName' not found in the environment." }
$current = $solution.VersionNumber

# Bump the online version first (config-driven), or use an explicit -Version override, so the
# export carries the new number. -Version wins over the versionBump setting.
if ($Version)
{
    if ($Version -notmatch '^\d+(\.\d+){1,3}$') { throw "-Version must look like a.b.c.d (e.g. 1.0.0.50). Got '$Version'." }
    $target = $Version
}
else
{
    $target = Get-NextSolutionVersion -Current $current -Bump $s.ExportVersionBump
}
if ($target -ne $current)
{
    Write-Host "Bumping solution version: $current -> $target"
    pac solution online-version @envArgs --solution-name $SolutionName --solution-version $target
    if ($LASTEXITCODE -ne 0) { throw "pac solution online-version failed." }
    $current = $target
}
$version = $current -replace '\.', '_'

$suffix = if ($s.ExportType -eq 'Managed') { 'managed' } else { 'unmanaged' }
if (-not (Test-Path $cfg.ExportsDir)) { New-Item -ItemType Directory $cfg.ExportsDir | Out-Null }
$zipPath = Join-Path $cfg.ExportsDir "$($SolutionName)_$($version)_$suffix.zip"

# A re-export of the same version would silently overwrite the zip already on disk, so keep
# the old one aside, stamped with its own creation time.
if (Test-Path $zipPath)
{
    $existing = Get-Item $zipPath
    $stamp = $existing.CreationTime.ToString('yyyyMMdd_HHmmss')
    $archived = Join-Path $cfg.ExportsDir "$([IO.Path]::GetFileNameWithoutExtension($zipPath))_$stamp.zip"
    Move-Item $zipPath $archived
    Write-Host "Existing export renamed: $archived"
}

$exportArgs = @('--name', $SolutionName, '--path', $zipPath) + $envArgs
if ($s.ExportType -eq 'Managed') { $exportArgs += '--managed' }
pac solution export @exportArgs
if ($LASTEXITCODE -ne 0) { throw "pac solution export failed." }
if (-not (Test-Path $zipPath)) { throw "Export reported success but zip not found: $zipPath" }
Write-Host "Exported: $zipPath"

if (-not $SkipAudit) {
    & (Join-Path $PSScriptRoot '..\audit\audit.ps1') -ZipPath $zipPath -SolutionName $SolutionName -PackType $s.ExportType -Stage:$s.ExportAutoCommit -Commit:$s.ExportAutoCommit
}
