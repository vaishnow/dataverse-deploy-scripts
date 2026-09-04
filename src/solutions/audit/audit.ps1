<#
.SYNOPSIS
Unpacks a solution zip into the version-tracked source tree, optionally staging and committing it.

.DESCRIPTION
PowerShell port of the original batch script, fixing its known problems:
  - The original batch script deleted the existing tree BEFORE unpacking, so a failed unpack (with -s -c)
    committed the deletion. Here we unpack to a temp folder and swap only on success.
  - It piped pac through powershell, swallowing pac's exit code. Here we check it.

Steps:
  1. pac solution unpack -> temp folder, exit code checked
  2. Swap temp folder into <SolutionName>\ (the unpacked source tree)
  3. Write <SolutionName>_output.log (pac output minus the version/timestamp banner lines, to keep git diffs quiet)
  4. -Stage: git add the log + tree; -Commit: git commit -m "solution: <zip name>"

The unpacked folder name defaults to the map config (activeSolution); pass -SolutionName
to override.

.EXAMPLE
.\audit.ps1 -ZipPath ..\exports\<SolutionName>_1_0_0_48_managed.zip -Stage -Commit
.\audit.ps1 -ZipPath ..\exports\<SolutionName>_1_0_0_48_managed.zip -sc
#>
param(
    [Parameter(Mandatory)][string]$ZipPath,
    [string]$SolutionName,
    [ValidateSet("Managed", "Unmanaged")][string]$PackType,
    [switch]$Stage,
    [switch]$Commit,
    [switch]$sc    # shorthand for -Stage -Commit
)

if ($sc) { $Stage = $true; $Commit = $true }

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
. (Join-Path $PSScriptRoot '..\_deploy-common.ps1')

if (-not (Test-Path $ZipPath)) { throw "Zip not found: $ZipPath" }

$cfg = Get-DeployConfig
if (-not $SolutionName) { $SolutionName = $cfg.SolutionName }
if (-not $PackType) { $PackType = $cfg.Settings.ExportType }

# Unpacked source trees + log live under the shared unpacked\ folder (git-tracked).
if (-not (Test-Path $cfg.UnpackedDir)) { New-Item -ItemType Directory $cfg.UnpackedDir | Out-Null }
$folder = Join-Path $cfg.UnpackedDir $SolutionName
$log = Join-Path $cfg.UnpackedDir "$($SolutionName)_output.log"
$temp = "$folder.unpacking"
$old = "$folder.old"
if (Test-Path $temp) { Remove-Item $temp -Recurse -Force }
if (Test-Path $old) { Remove-Item $old -Recurse -Force }

$output = pac solution unpack -z $ZipPath -f $temp -p $PackType
if ($LASTEXITCODE -ne 0) {
    try { Remove-Item $temp -Recurse -Force -ErrorAction Stop } catch {}
    throw "pac solution unpack failed for $ZipPath"
}

# Swap the new tree in without destroying the old one first. Deleting $folder and then renaming
# meant a failed rename left the source tree deleted and the new content stranded in $temp - the
# rename can fail transiently on a just-written 900-file tree (AV scan or a file watcher holding a
# handle). Move the old tree aside, retry the swap, and put the old tree back if it cannot complete.
if (Test-Path $folder) { Rename-Item $folder $old }
for ($attempt = 1; ; $attempt++)
{
    try { Rename-Item $temp $folder; break }
    catch
    {
        if ($attempt -ge 3)
        {
            if (Test-Path $old) { Rename-Item $old $folder }
            throw "Could not swap the unpacked tree into place after $attempt attempts: $($_.Exception.Message)`nThe previous tree was restored; the new content is still in $temp."
        }
        Start-Sleep -Seconds 2
    }
}
if (Test-Path $old) { Remove-Item $old -Recurse -Force }

# Same banner strip as the original batch script: drop output lines 4-5 (pac version/timestamp, changes every run)
$filtered = for ($i = 0; $i -lt $output.Count; $i++) {
    if ($i -lt 3 -or $i -gt 4) { $output[$i] }
}
Set-Content $log $filtered

if ($Stage -or $Commit) {
    # The log is un-ignored via a .gitignore negation (!src/solutions/unpacked/*_output.log),
    # so a plain add tracks it - no -f needed.
    git add $log $folder
    if ($LASTEXITCODE -ne 0) { throw "git add failed" }
}
if ($Commit) {
    git commit -m "solution: $([IO.Path]::GetFileNameWithoutExtension($ZipPath))"
    if ($LASTEXITCODE -ne 0) { throw "git commit failed (nothing to commit, or hook failure)" }
}
Write-Host "Audit completed: $folder refreshed from $ZipPath"
