<#
.SYNOPSIS
Syntax-checks JavaScript files with node before they are pushed.

.DESCRIPTION
A web-resource push imports the whole solution, so a file with a syntax error goes live and
breaks every form that loads it - and the only signal is a runtime console error after the
import. node --check parses each file and reports the error with its line, before any pac call.

Only .js files are checked (HTML/CSS/image resources are passed through). Skips silently when
node is not installed, so the push still works on a machine without it.

.EXAMPLE
.\check-js.ps1 -Files a.js,b.js
#>
param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Files)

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
    $out = & node --check $f 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { $failed += "$f`n$($out.Trim())" }
}

if ($failed.Count -gt 0)
{
    throw "JavaScript syntax check failed for $($failed.Count) of $($js.Count) file(s):`n`n$($failed -join "`n`n")"
}

Write-Host "JavaScript syntax check passed ($($js.Count) file(s))."
