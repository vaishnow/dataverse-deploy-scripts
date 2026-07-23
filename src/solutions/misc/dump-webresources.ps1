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
  4. print a table + total, optionally write JSON, and optionally emit a reviewable list of
     `pac solution add-solution-component` lines (NOT executed) to seed a web-resource-only solution

Requires: Power Platform CLI (pac) on PATH and an existing auth profile for the target env.
Not verified against a live org - validate the fetch output parsing on first run.
#>

# ---- config (edit these; everything the script needs lives here) ----
$AuthProfile    = '<srcProfile>'                        # pac auth profile to select; '' = use current selection
$SolutionName   = '<SolutionName>'  # source solution unique name
$OutFile        = 'webresources-dump.json'         # local JSON output; '' to skip
$TargetSolution = '<WebResourceSolutionName>'                               # if set, LIVE-add every web resource to this solution (add-solution-component)
# ---------------------------------------------------------------------

$ErrorActionPreference = 'Stop'

# webresourcetype option-set values -> readable names
$wrTypeName = @{
    '1' = 'HTML'; '2' = 'CSS'; '3' = 'JScript'; '4' = 'XML'; '5' = 'PNG'; '6' = 'JPG'
    '7' = 'GIF'; '8' = 'XAP'; '9' = 'XSL'; '10' = 'ICO'; '11' = 'SVG'; '12' = 'RESX'
}

function Invoke-Fetch
{
    param([Parameter(Mandatory)][string]$Xml)

    $raw = pac org fetch --xml $Xml 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "pac org fetch failed:`n$raw" }

    # pac may print status lines around the XML result; trim to the outer element.
    $start = $raw.IndexOf('<')
    $end = $raw.LastIndexOf('>')
    if ($start -lt 0 -or $end -le $start) { throw "No XML found in fetch output:`n$raw" }
    $xmlText = $raw.Substring($start, $end - $start + 1)
    try { return [xml]$xmlText }
    catch { throw "Could not parse fetch XML:`n$xmlText" }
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
$solDoc = Invoke-Fetch "<fetch><entity name='solution'><attribute name='solutionid'/><filter><condition attribute='uniquename' operator='eq' value='$SolutionName'/></filter></entity></fetch>"
$solId = $solDoc.resultset.result.solutionid
if (-not $solId) { throw "Solution '$SolutionName' not found in the connected org." }

# 3. web-resource components + names
$compXml = @"
<fetch>
  <entity name='solutioncomponent'>
    <attribute name='objectid'/>
    <filter>
      <condition attribute='solutionid' operator='eq' value='$solId'/>
      <condition attribute='componenttype' operator='eq' value='61'/>
    </filter>
    <link-entity name='webresource' from='webresourceid' to='objectid' alias='wr'>
      <attribute name='name'/>
      <attribute name='displayname'/>
      <attribute name='webresourcetype'/>
    </link-entity>
  </entity>
</fetch>
"@
$doc = Invoke-Fetch $compXml

$rows = @()
foreach ($r in $doc.resultset.result)
{
    $t = "$($r.'wr.webresourcetype')"
    $rows += [pscustomobject]@{
        Name        = "$($r.'wr.name')"
        DisplayName = "$($r.'wr.displayname')"
        Type        = if ($wrTypeName.ContainsKey($t)) { $wrTypeName[$t] } else { $t }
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
    $addFile = "$OutFile.add.ps1"
    $lines = $rows | ForEach-Object { "pac solution add-solution-component --solutionUniqueName $TargetSolution --component $($_.Id) --componentType 61" }
    Set-Content $addFile $lines
    Write-Host "Wrote $addFile ($($lines.Count) add-solution-component lines) - review, then run to seed '$TargetSolution'."
}
