<#
.SYNOPSIS
Full deployment: export managed solution from dev, audit (unpack + commit source tree), import into staging.

.DESCRIPTION
Chains the individual building blocks (pipeline YAML comes later):
  0. -PushAssets: build + push plugins, then push web resources, into dev first
  1. export-solution.ps1  -> pac export from dev + audit.ps1 (unpack, stage, commit)
  2. import-solution.ps1  -> pac import of the freshly exported zip into staging

Any failing step stops the run ($ErrorActionPreference = Stop; each script throws on failure),
so a failed export or audit never reaches the import.

.EXAMPLE
.\deploy-solution.ps1                # interactive: confirms before import
.\deploy-solution.ps1 -Force         # no confirmation (CI)
.\deploy-solution.ps1 -SkipAudit     # export + import without source-tree commit
.\deploy-solution.ps1 -PushAssets    # build+push plugins and web resources into dev before exporting
#>
param(
    [string]$SrcProfile,
    [string]$TargetProfile,
    [string]$SolutionName,
    [string]$Version,
    [ValidateSet("update", "upgrade", "holding")][string]$Mode,
    [switch]$SkipAudit,
    [switch]$Force,
    [switch]$PushAssets,
    [ValidateSet("Debug", "Release")][string]$Configuration
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
. (Join-Path $PSScriptRoot '..\_deploy-common.ps1')

$cfg = Get-DeployConfig -SolutionName $SolutionName
if (-not $SrcProfile) { $SrcProfile = $cfg.SrcProfile }
if (-not $TargetProfile) { $TargetProfile = $cfg.TargetProfile }
if (-not $Configuration) { $Configuration = $cfg.Settings.PluginConfiguration }
if (-not $Mode) { $Mode = $cfg.Settings.ImportMode }
$SolutionName = $cfg.SolutionName

# Child scripts each Set-Location to their own dir (and export calls ..\audit\audit.ps1, which
# drifts the session cwd), so invoke them by $PSScriptRoot-anchored path, not a cwd-relative .\.
if ($PushAssets) {
    Write-Host "=== Step 0a: Build + push plugins into '$SrcProfile' ==="
    & (Join-Path $PSScriptRoot 'push-plugins.ps1') -AuthProfile $SrcProfile -Configuration $Configuration
    Write-Host "=== Step 0b: Push web resources into '$SrcProfile' ==="
    & (Join-Path $PSScriptRoot 'push-webresources.ps1') -AuthProfile $SrcProfile -Publish
}

Write-Host "=== Step 1/2: Export from '$SrcProfile' ==="
& (Join-Path $PSScriptRoot 'export-solution.ps1') -AuthProfile $SrcProfile -SolutionName $SolutionName -Version $Version -SkipAudit:$SkipAudit

Write-Host "=== Step 2/2: Import into '$TargetProfile' ==="
& (Join-Path $PSScriptRoot 'import-solution.ps1') -AuthProfile $TargetProfile -Mode $Mode -Force:$Force

Write-Host "Deployment completed."
