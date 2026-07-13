<#
.SYNOPSIS
Imports a managed solution zip into the staging environment.

.DESCRIPTION
CI/CD building block (pipeline YAML comes later). Steps:
  1. pac auth select -> staging profile
  2. Show the target environment + zip, confirm (skip with -Force, for pipelines)
  3. pac solution import (managed, async, plugins activated)

One-time setup:
  pac auth create --name stg --url <staging-env-url>

.EXAMPLE
.\import-solution.ps1                          # imports the newest zip in exports\
.\import-solution.ps1 -ZipPath exports\<SolutionName>_1_0_0_48_managed.zip
.\import-solution.ps1 -Force                   # no confirmation prompt (CI)
#>
param(
    [string]$AuthProfile = "stg",
    [string]$ZipPath,
    [switch]$Force
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

if (-not $ZipPath) {
    $latest = Get-ChildItem "exports\*_managed.zip" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $latest) { throw "No zip in exports\. Run export-solution.ps1 first or pass -ZipPath." }
    $ZipPath = $latest.FullName
}
if (-not (Test-Path $ZipPath)) { throw "Zip not found: $ZipPath" }

pac auth select --name $AuthProfile
if ($LASTEXITCODE -ne 0) { throw "pac auth select failed for profile '$AuthProfile'. Run: pac auth create --name $AuthProfile --url <staging-env-url>" }

Write-Host "Target profile : $AuthProfile"
pac org who
Write-Host "Solution zip   : $ZipPath"

if (-not $Force) {
    $answer = Read-Host "Import this solution into the environment above? (y/N)"
    if ($answer -ne "y") { Write-Host "Aborted."; exit 1 }
}

pac solution import --path $ZipPath --activate-plugins --async --max-async-wait-time 60
if ($LASTEXITCODE -ne 0) { throw "pac solution import failed." }
Write-Host "Import completed."
