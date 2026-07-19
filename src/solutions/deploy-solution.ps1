<#
.SYNOPSIS
Full deployment: export managed solution from dev, audit (unpack + commit source tree), import into staging.

.DESCRIPTION
Chains the individual building blocks (pipeline YAML comes later):
  1. export-solution.ps1  -> pac export from dev + audit.ps1 (unpack, stage, commit)
  2. import-solution.ps1  -> pac import of the freshly exported zip into staging

Any failing step stops the run ($ErrorActionPreference = Stop; each script throws on failure),
so a failed export or audit never reaches the import.

.EXAMPLE
.\deploy-solution.ps1                # interactive: confirms before import
.\deploy-solution.ps1 -Force         # no confirmation (CI)
.\deploy-solution.ps1 -SkipAudit     # export + import without source-tree commit
#>
param(
    [string]$DevProfile = "dev",
    [string]$StagingProfile = "stg",
    [string]$SolutionName = "<SolutionName>",
    [switch]$SkipAudit,
    [switch]$Force
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

Write-Host "=== Step 1/2: Export from '$DevProfile' ==="
.\export-solution.ps1 -AuthProfile $DevProfile -SolutionName $SolutionName -SkipAudit:$SkipAudit

Write-Host "=== Step 2/2: Import into '$StagingProfile' ==="
.\import-solution.ps1 -AuthProfile $StagingProfile -Force:$Force

Write-Host "Deployment completed."
