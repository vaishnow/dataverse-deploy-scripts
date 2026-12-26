<#
.SYNOPSIS
Syntax-checks JavaScript files with node before they are pushed.

.DESCRIPTION
A web-resource push imports the whole solution, so a file with a syntax error goes live and
breaks every form that loads it - and the only signal is a runtime console error after the
import. node --check parses each file and reports the error with its line, before any pac call.

Only .js files are checked (HTML/CSS/image resources are passed through). Skips silently when
node is not installed, so the push still works on a machine without it.

-Mode comes from solution-deploy-map.json (settings.webresourcePush.syntaxCheck):
  block  report and abort the push (default)
  warn   report but let the push continue with the broken file
  off    do not check at all

.EXAMPLE
.\check-js.ps1 -Files a.js,b.js
.\check-js.ps1 -Files a.js -Mode warn
#>
param(
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Files,
    [string]$RepoRoot,
    [ValidateSet('block', 'warn', 'off')][string]$Mode = 'block'
)

if ($Mode -eq 'off') { return }

# Windows PowerShell 5.1 turns node's stderr into a terminating error under the caller's EAP=Stop.
$ErrorActionPreference = 'Continue'

$js = @($Files | Where-Object { $_ -like '*.js' })
if ($js.Count -eq 0) { return }

if (-not (Get-Command node -ErrorAction SilentlyContinue))
{
    Write-Warning "node not found on PATH - skipping the JavaScript syntax check."
    return
}

$failed = @()
foreach ($f in $js)
{
    # Each stderr line arrives as its own ErrorRecord; join them so node's caret-and-message
    # block keeps its line breaks instead of collapsing into one run-on line.
    $out = (& node --check $f 2>&1 | ForEach-Object { $_.ToString() }) -join "`r`n"
    if ($LASTEXITCODE -ne 0) { $failed += [pscustomobject]@{ File = $f; Output = $out.Trim() } }
}

if ($failed.Count -gt 0)
{
    # Printed rather than thrown: a throw renders the whole block inside PowerShell's exception
    # banner, which flattens node's line breaks and buries the caret under the Line/~~~~ frame.
    Write-Host ''
    Write-Host "JavaScript syntax check FAILED - $($failed.Count) of $($js.Count) file(s)" -ForegroundColor Red
    foreach ($f in $failed)
    {
        Write-Host ''
        $name = if ($RepoRoot -and $f.File.StartsWith($RepoRoot)) { $f.File.Substring($RepoRoot.Length).TrimStart('\') } else { $f.File }
        Write-Host "  $name" -ForegroundColor Red
        foreach ($line in ($f.Output -split "`r?`n")) { Write-Host "    $line" -ForegroundColor DarkRed }
    }
    Write-Host ''
    if ($Mode -eq 'warn')
    {
        Write-Warning "Syntax check is set to 'warn' - continuing, and the broken file(s) above will be pushed as-is."
        return
    }
    throw "JavaScript syntax check failed - see the errors above. Nothing was pushed."
}

Write-Host "JavaScript syntax check passed ($($js.Count) file(s))." -ForegroundColor Green
