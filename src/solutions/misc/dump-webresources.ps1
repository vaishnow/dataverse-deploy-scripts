<#
.SYNOPSIS
Standalone dump of all web resources in a Dataverse solution (name, type, id).

.DESCRIPTION
Self-contained, no external dependencies: edit the config block below and run from anywhere.
Does NOT read solution-deploy-map.json or dot-source the toolkit. Read-only against the env
(the only writes are local output files).

Steps:
  1. (optional) pac auth select the configured profile
  2. resolve the solution id by unique name
  3. list its web-resource components (solutioncomponent, componenttype 61), joined to the
     webresource table for name / display name / type
  4. print a table + total, optionally write JSON, and (if TargetSolution is set) add every
     web resource to that solution via `pac solution add-solution-component` - a LIVE write

pac org fetch prints a whitespace-aligned text table (not XML), so Invoke-Fetch parses that
table by column offsets and returns one object per row (properties named by the column headers,
e.g. 'wr.name', 'objectid').

Requires: Power Platform CLI (pac) on PATH and an existing auth profile for the target env.
#>

# ---- config (edit these; everything the script needs lives here) ----
$AuthProfile    = '<srcProfile>'                        # pac auth profile to select; '' = use current selection
$SolutionName   = '<SolutionName>'  # source solution unique name
$OutFile        = 'webresources-dump.json'         # local JSON output; '' to skip
$TargetSolution = '<WebResourceSolutionName>'                               # if set, LIVE-add every web resource to this solution (add-solution-component)
# ---------------------------------------------------------------------

$ErrorActionPreference = 'Stop'

function Invoke-Fetch
{
    param([Parameter(Mandatory)][string]$Xml)

    $raw = pac org fetch --xml $Xml 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "pac org fetch failed:`n$raw" }
    # pac can crash on the query yet still exit 0, printing a stack-trace banner instead of a table.
    if ($raw -match 'non recoverable error|Exception Type:\s') { throw "pac org fetch errored:`n$raw" }

    $lines = $raw -split "`r?`n"

    # Skip the pac banner / CLI-version noise; the result table starts at the first real line.
    $skip = '^(Connected (as|to)|Microsoft PowerPlatform CLI|Version:|Online documentation:|Feedback,|\s*$)'
    $idx = 0
    while ($idx -lt $lines.Count -and $lines[$idx] -match $skip) { $idx++ }
    if ($idx -ge $lines.Count) { return @() }   # no rows returned

    # Header row defines the column names and their start offsets (columns are space-padded, so
    # slice each data row by these offsets rather than splitting on whitespace - display names
    # can contain spaces).
    $header = $lines[$idx]
    $cols = [regex]::Matches($header, '\S+')
    if ($cols.Count -eq 0) { return @() }
    $headerNames = @($cols | ForEach-Object { $_.Value })

    $rows = @()
    for ($i = $idx + 1; $i -lt $lines.Count; $i++)
    {
        $line = $lines[$i]
        if ($line.Trim() -eq '') { continue }

        $obj = [ordered]@{}
        for ($c = 0; $c -lt $cols.Count; $c++)
        {
            $start = $cols[$c].Index
            $end = if ($c + 1 -lt $cols.Count) { $cols[$c + 1].Index } else { $line.Length }
            if ($start -ge $line.Length) { $obj[$headerNames[$c]] = ''; continue }
            if ($end -gt $line.Length) { $end = $line.Length }
            $obj[$headerNames[$c]] = $line.Substring($start, $end - $start).Trim()
        }

        # Defensive: skip a stray repeated header row (paging) if one ever appears.
        if ($obj[$headerNames[0]] -eq $headerNames[0]) { continue }
        $rows += [pscustomobject]$obj
    }
    return ,$rows
}

# 1. auth
if ($AuthProfile)
{
    pac auth select --name $AuthProfile | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "pac auth select failed for profile '$AuthProfile'." }
}
Write-Host "Connected org:"
pac org who

# 2. solution id
$solRows = Invoke-Fetch "<fetch><entity name='solution'><attribute name='solutionid'/><filter><condition attribute='uniquename' operator='eq' value='$SolutionName'/></filter></entity></fetch>"
$solId = if ($solRows.Count -gt 0) { $solRows[0].solutionid } else { $null }
if (-not $solId) { throw "Solution '$SolutionName' not found in the connected org." }

# 3. web-resource components + names.
# NOTE: keep the FetchXML on ONE line - pac org fetch throws XmlException on pretty-printed
# (multi-line/indented) query strings.
$compXml = "<fetch><entity name='solutioncomponent'><attribute name='objectid'/><filter><condition attribute='solutionid' operator='eq' value='$solId'/><condition attribute='componenttype' operator='eq' value='61'/></filter><link-entity name='webresource' from='webresourceid' to='objectid' alias='wr'><attribute name='name'/><attribute name='displayname'/><attribute name='webresourcetype'/></link-entity></entity></fetch>"
$comp = Invoke-Fetch $compXml

$rows = @()
foreach ($r in $comp)
{
    $rows += [pscustomobject]@{
        Name        = "$($r.'wr.name')"
        DisplayName = "$($r.'wr.displayname')"
        Type        = "$($r.'wr.webresourcetype')"
        Id          = "$($r.objectid)"
    }
}
$rows = @($rows | Sort-Object Name)

# 4. output
$rows | Format-Table -AutoSize
Write-Host "Total: $($rows.Count) web resource(s) in '$SolutionName'."

if ($OutFile)
{
    $rows | ConvertTo-Json -Depth 4 | Set-Content $OutFile
    Write-Host "Wrote $OutFile"
}

if ($TargetSolution)
{
    Write-Host "Adding $($rows.Count) web resource(s) to '$TargetSolution' (live)..."
    foreach ($r in $rows)
    {
        pac solution add-solution-component --solutionUniqueName $TargetSolution --component $r.Id --componentType 61
        if ($LASTEXITCODE -ne 0) { throw "add-solution-component failed for $($r.Name) ($($r.Id))." }
        Write-Host "  + $($r.Name)"
    }
    Write-Host "Added $($rows.Count) component(s) to '$TargetSolution'."
}
