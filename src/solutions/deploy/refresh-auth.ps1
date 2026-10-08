<#
.SYNOPSIS
Re-creates the pac auth profiles for Dev and staging when their sign-in has expired.

.DESCRIPTION
Run this when any pac command fails with:
  AADSTS70043: The refresh token has expired or is invalid due to sign-in frequency checks
  by conditional access ... maximum allowed lifetime ... 2592000
Conditional access caps the pac refresh token at 30 days, so every profile stops working about a
month after it was created and has to be signed in again. `pac auth select` / `pac auth update`
do NOT renew the token; the profile has to be deleted and created again.

Steps, for each -Target (default: stg then dev):
  1. Delete the existing profile, if there is one
  2. pac auth create with the same name and environment url (interactive browser sign-in)
  3. Re-select the -Select profile (default stg) as the active one
  4. pac org who against each re-created environment, to prove the new sign-in works

Profile names must match srcProfile / targetProfile in solution-deploy-map.json (the other deploy
scripts look the profiles up by name):
  stg  <targetProfile>  <staging-env-url>
  dev  <srcProfile>  <dev-env-url>
  qa   <qaProfile>   <qa-env-url>   (not refreshed unless asked for)

The sign-in itself cannot be scripted. A browser window opens for each profile, one after the
other; sign in as the deployment account and stay with the window until the last one
finishes.

If no browser can be opened (remote or headless shell), pass -DeviceCode. The script then prints a
code for each profile instead:
  1. Open https://login.microsoft.com/device
  2. Enter the code the script prints
  3. Sign in as the deployment account

Profile indexes change after a refresh (a re-created profile is appended). Always pass
--environment explicitly to pac and do not rely on an index.

.EXAMPLE
.\refresh-auth.ps1                       # refresh staging then Dev (browser sign-in), leave staging selected
.\refresh-auth.ps1 -Target dev           # refresh Dev only
.\refresh-auth.ps1 -Target qa -Select qa # refresh QA and make it the active profile
.\refresh-auth.ps1 -DeviceCode           # print a device code instead of opening a browser
#>
param(
    [ValidateSet("stg", "dev", "qa")][string[]]$Target = @("stg", "dev"),
    [ValidateSet("stg", "dev", "qa")][string]$Select = "dev",
    [switch]$DeviceCode
)

$ErrorActionPreference = "Stop"

$pac = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerAppsCLI\pac.cmd'
if (-not (Test-Path $pac)) { throw "pac CLI not found at $pac. Install the Power Platform CLI first." }

$profiles = @{
    stg = @{ Name = "<targetProfile>"; Url = "<staging-env-url>" }
    dev = @{ Name = "<srcProfile>"; Url = "<dev-env-url>" }
    qa  = @{ Name = "<qaProfile>";  Url = "<qa-env-url>" }
}

foreach ($key in $Target) {
    $p = $profiles[$key]

    # pac auth delete fails on a missing profile, so only delete one that is listed
    $listed = (& $pac auth list | Out-String) -match "\b$($p.Name)\b"
    if ($listed) {
        Write-Host "Deleting $($p.Name)" -ForegroundColor Yellow
        & $pac auth delete --name $p.Name
        if ($LASTEXITCODE -ne 0) { throw "pac auth delete failed for $($p.Name)." }
    }

    Write-Host "Creating $($p.Name) -> $($p.Url)" -ForegroundColor Cyan
    $createArgs = @('auth', 'create', '--name', $p.Name, '--environment', $p.Url)
    if ($DeviceCode) { $createArgs += '--deviceCode' }
    & $pac @createArgs
    if ($LASTEXITCODE -ne 0) { throw "pac auth create failed for $($p.Name). Re-run: .\refresh-auth.ps1 -Target $key" }
}

& $pac auth select --name $profiles[$Select].Name
if ($LASTEXITCODE -ne 0) { throw "pac auth select failed for $($profiles[$Select].Name). The profile may not exist; run with -Target $Select." }

foreach ($key in $Target) {
    Write-Host "Verifying $($profiles[$key].Name)" -ForegroundColor Cyan
    & $pac org who --environment $profiles[$key].Url
    if ($LASTEXITCODE -ne 0) { throw "Could not connect to $($profiles[$key].Url) with the new sign-in." }
}

& $pac auth list
