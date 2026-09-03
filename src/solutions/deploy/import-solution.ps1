<#
.SYNOPSIS
Imports a managed solution zip into the staging environment.

.DESCRIPTION
CI/CD building block (pipeline YAML comes later). Steps:
  1. pac auth select -> staging profile
  2. Show the target environment + zip, confirm (skip with -Force, for pipelines)
  3. pac solution import (managed, async, plugins activated)

Profile defaults to the map config (solution-deploy-map.json: targetProfile);
pass -AuthProfile to override.

One-time setup:
  pac auth create --name <targetProfile> --url <staging-env-url>

.EXAMPLE
.\import-solution.ps1                          # imports the newest zip in exports\
.\import-solution.ps1 -ZipPath ..\exports\<SolutionName>_1_0_0_48_managed.zip
.\import-solution.ps1 -Force                   # no confirmation prompt (CI)
#>
param(
    [string]$AuthProfile,
    [string]$ZipPath,
    [ValidateSet("update", "upgrade", "holding")][string]$Mode,
    [switch]$Force
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
. (Join-Path $PSScriptRoot '..\_deploy-common.ps1')

$cfg = Get-DeployConfig
if (-not $AuthProfile) { $AuthProfile = $cfg.TargetProfile }
$s = $cfg.Settings
if (-not $Mode) { $Mode = $s.ImportMode }

# Import is irreversible (upgrade deletes components; any import overwrites), so the target-instance
# guard is mandatory - refuse to import into an org we cannot verify by name.
if (-not $cfg.TargetInstance) { throw "targetInstance is not set in the map. Import requires it (mandatory instance guard). Set 'targetInstance' to the target org's friendly/unique name (pac auth select --name $AuthProfile; pac org who)." }

if (-not $ZipPath) {
    $suffix = if ($s.ExportType -eq 'Managed') { 'managed' } else { 'unmanaged' }
    $latest = Get-ChildItem (Join-Path $cfg.ExportsDir "*_$suffix.zip") -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $latest) { throw "No *_$suffix.zip in $($cfg.ExportsDir). Run export-solution.ps1 first or pass -ZipPath." }
    $ZipPath = $latest.FullName
}
if (-not (Test-Path $ZipPath)) { throw "Zip not found: $ZipPath" }

pac auth select --name $AuthProfile
if ($LASTEXITCODE -ne 0) { throw "pac auth select failed for profile '$AuthProfile'. Run: pac auth create --name $AuthProfile --url <staging-env-url>" }

Write-Host "Target profile : $AuthProfile"
# Read-only, and the only call that still leans on the active profile - it is what resolves the
# target url in the first place (the map holds no url for the staging instance, only its name).
$who = Assert-TargetInstance $cfg.TargetInstance
Write-Host $who

# Bind the import to that url. pac's active auth profile is global machine state: an import runs
# for minutes, and another pac process re-selecting a profile meanwhile would otherwise retarget it.
$m = [Regex]::Match($who, '(?im)^\s*Org URL:\s*(\S+)')
if (-not $m.Success) { throw "Could not read 'Org URL:' from pac org who - refusing to import without an explicit target.`n$who" }
$targetUrl = $m.Groups[1].Value
$envArgs = Get-EnvArgs $targetUrl

Write-Host "Solution zip   : $ZipPath"
Write-Host "Import mode    : $Mode"

if (-not $Force -and $s.ImportRequireConfirm) {
    Request-UserAttention
    $answer = Read-Host "Import this solution into the environment above? (y/N)"
    if ($answer -ne "y") { Write-Host "Aborted."; exit 1 }
}

$importArgs = @('--path', $ZipPath, '--async', '--max-async-wait-time', $s.ImportMaxAsyncWaitMin) + $envArgs
switch ($Mode) {
    'upgrade' { $importArgs += '--stage-and-upgrade' }
    'holding' { $importArgs += '--import-as-holding' }
}
if ($s.ImportActivatePlugins) { $importArgs += '--activate-plugins' }
if ($s.ImportPublishChanges) { $importArgs += '--publish-changes' }
if ($s.ImportSkipLowerVersion) { $importArgs += '--skip-lower-version' }
if ($s.ImportForceOverwrite) { $importArgs += '--force-overwrite' }
# Tee so the async progress still streams live (imports run for minutes) while the output is
# captured for failure parsing. 2>&1 turns pac's stderr into ErrorRecords, which under EAP=Stop
# can abort the pipeline before we get to explain the failure, so relax it for this call only.
$prevEap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
pac solution import @importArgs 2>&1 | Tee-Object -Variable importOut
$importExit = $LASTEXITCODE
$ErrorActionPreference = $prevEap

if ($importExit -ne 0) {
    Show-ImportFailure -Output ($importOut | Out-String) -LogPath (Join-Path $cfg.ExportsDir "import-failure.log") -Environment $targetUrl
    throw "pac solution import failed (exit $importExit). See the summary above."
}
Write-Host "Import completed."
