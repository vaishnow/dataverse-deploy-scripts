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
    [switch]$SkipAudit
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
. (Join-Path $PSScriptRoot '_deploy-common.ps1')

$cfg = Get-DeployConfig -SolutionName $SolutionName
if (-not $AuthProfile) { $AuthProfile = $cfg.SrcProfile }
$SolutionName = $cfg.SolutionName
$s = $cfg.Settings

pac auth select --name $AuthProfile
if ($LASTEXITCODE -ne 0) { throw "pac auth select failed for profile '$AuthProfile'. Run: pac auth create --name $AuthProfile --url <env-url>" }

# Version from the environment -> zip named like the existing convention: <Name>_1_0_0_48_<type>.zip
$solutions = pac solution list --json | ConvertFrom-Json
$solution = $solutions | Where-Object { $_.SolutionUniqueName -eq $SolutionName }
if (-not $solution) { throw "Solution '$SolutionName' not found in the environment." }
$version = $solution.VersionNumber -replace '\.', '_'

$suffix = if ($s.ExportType -eq 'Managed') { 'managed' } else { 'unmanaged' }
if (-not (Test-Path "exports")) { New-Item -ItemType Directory "exports" | Out-Null }
$zipPath = "exports\$($SolutionName)_$($version)_$suffix.zip"

$exportArgs = @('--name', $SolutionName, '--path', $zipPath)
if ($s.ExportType -eq 'Managed') { $exportArgs += '--managed' }
pac solution export @exportArgs
if ($LASTEXITCODE -ne 0) { throw "pac solution export failed." }
if (-not (Test-Path $zipPath)) { throw "Export reported success but zip not found: $zipPath" }
Write-Host "Exported: $zipPath"

if (-not $SkipAudit) {
    .\audit.ps1 -ZipPath $zipPath -SolutionName $SolutionName -PackType $s.ExportType -Stage:$s.ExportAutoCommit -Commit:$s.ExportAutoCommit
}
