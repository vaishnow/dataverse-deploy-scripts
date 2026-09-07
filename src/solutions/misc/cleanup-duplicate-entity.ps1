<#
.SYNOPSIS
Runs the same Dataverse duplicate cleanup against several configured instances.

.DESCRIPTION
Edit the configuration block and run this script from anywhere. The script:
  1. preflight-validates every PAC auth profile and organization;
  2. fetches the configured records in each organization;
  3. updates the only record when exactly one exists; or
  4. deletes the newest record when duplicates exist, then starts the check again.

The FetchXML must return the configured ID and created-on attributes. JSON is not used for
configuration or fetch parsing. Azure CLI is used only to obtain a bearer token for Web API
updates/deletes.

Requires: pac and az on PATH, with each PAC profile already authenticated.
#>

# ---- config (edit these; values mirror ..\..\..\..\solution-deploy-map.json) ----
# The deployment map defines the available profiles and expected instance names.
# Keep this standalone array synchronized with its srcProfile/targetProfile entries.
$Instances = @(
    @{ Name = '<DevEnvironmentName>';     AuthProfile = '<srcProfile>' }
    # @{ Name = '<StagingInstanceName>';  AuthProfile = '<targetProfile>' },
    # @{ Name = '<QaInstanceName>';  AuthProfile = '<qaProfile>' }
)
$EntitySetName = '<entitysetname>'                 # Web API entity set, usually plural
$EntityIdField = '<entityidfield>'
$UpdateField = '<updatefield>'
$FetchXml = "<fetch>
                <entity name='<entitylogicalname>'>
                    <attribute name='$EntityIdField' />
                    <attribute name='$UpdateField' />
                    <attribute name='createdon' />
                    <filter>
                        <condition attribute='<filterfield>' operator='eq' value='<filtervalue>' />
                    </filter>
                </entity>
            </fetch>" -replace '\r?\n', ' ' -replace ' {2,}', ' '
$MaxDuplicateDeletes = 20                   # safety cap per instance
# -------------------------------------------------------------------------

$ErrorActionPreference = 'Stop'

function Invoke-CheckedPac
{
    param([Parameter(Mandatory)][string[]]$Arguments)
    $output = & pac @Arguments 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "pac $($Arguments -join ' ') failed:`n$output" }
    return $output
}

function Get-OrgUrl
{
    param(
        [Parameter(Mandatory)][string]$AuthProfile,
        [Parameter(Mandatory)][string]$ExpectedInstanceName
    )
    Invoke-CheckedPac @('auth', 'select', '--name', $AuthProfile) | Out-Null
    $who = Invoke-CheckedPac @('env', 'who')
    if ($who -notmatch [Regex]::Escape($ExpectedInstanceName)) {
        throw "Instance validation failed: PAC profile '$AuthProfile' is not connected to '$ExpectedInstanceName'.`n$who"
    }
    $match = [Regex]::Match($who, '(?im)^\s*Org URL:\s*(\S+)')
    if (-not $match.Success) { throw "Could not resolve an organization URL for PAC profile '$AuthProfile'." }
    return $match.Groups[1].Value.TrimEnd('/')
}

function Get-FetchRows
{
    param([Parameter(Mandatory)][string]$OrgUrl)
    $raw = Invoke-CheckedPac @('env', 'fetch', '--xml', $FetchXml, '--environment', $OrgUrl)
    $lines = $raw -split "`r?`n"
    $skip = '^(Connected (as|to)|Microsoft PowerPlatform CLI|Version:|Online documentation:|Feedback,|\s*$)'
    $index = 0
    while ($index -lt $lines.Count -and $lines[$index] -match $skip) { $index++ }
    if ($index -ge $lines.Count -or $lines[$index] -match 'No results returned') { return @() }

    $columns = [regex]::Matches($lines[$index], '\S+')
    if ($columns.Count -eq 0) { throw "Fetch returned no column headers for '$EntitySetName'." }
    $names = @($columns | ForEach-Object { $_.Value })
    $rows = @()
    for ($i = $index + 1; $i -lt $lines.Count; $i++)
    {
        if ($lines[$i].Trim() -eq '') { continue }
        $row = [ordered]@{}
        for ($column = 0; $column -lt $columns.Count; $column++)
        {
            $start = $columns[$column].Index    
            $end = if ($column + 1 -lt $columns.Count) { $columns[$column + 1].Index } else { $lines[$i].Length }
            $row[$names[$column]] = if ($start -lt $lines[$i].Length) {
                $length = [Math]::Min($end, $lines[$i].Length) - $start
                $lines[$i].Substring($start, $length).Trim()
            } else { '' }
        }
        if ($row[$names[0]] -ne $names[0]) { $rows += [pscustomobject]$row }
    }
    return ,$rows
}

function Get-AccessToken
{
    param([Parameter(Mandatory)][string]$OrgUrl)
    $token = & az account get-access-token --resource $OrgUrl --query accessToken --output tsv 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
        throw "Could not obtain an Azure access token for '$OrgUrl'. Sign in with 'az login'."
    }
    return $token.Trim()
}

function Invoke-EntityMutation
{
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$OrgUrl,
        [Parameter(Mandatory)][string]$RecordId,
        [string]$Body
    )
    if ($RecordId -notmatch '^[0-9a-fA-F-]{36}$') { throw "Invalid record id '$RecordId'." }
    $headers = @{ Authorization = "Bearer $(Get-AccessToken $OrgUrl)"; 'OData-MaxVersion' = '4.0'; 'OData-Version' = '4.0' }
    $uri = "$OrgUrl/api/data/v9.2/$EntitySetName($RecordId)"
    $params = @{ Method = $Method; Uri = $uri; Headers = $headers; ErrorAction = 'Stop' }
    if ($Body) { $params.ContentType = 'application/json'; $params.Body = $Body }
    Invoke-RestMethod @params | Out-Null
}

function Invoke-InstanceCleanup
{
    param([Parameter(Mandatory)][string]$InstanceName, [Parameter(Mandatory)][string]$OrgUrl)
    $deleted = 0
    while ($true)
    {
        $rows = @(Get-FetchRows $OrgUrl)
        if ($rows.Count -eq 0) { throw "No matching '$EntitySetName' record found in '$InstanceName'." }
        if ($rows.Count -eq 1)
        {
            $id = "$($rows[0].$EntityIdField)"
            $body = @{ $UpdateField = $true } | ConvertTo-Json -Compress
            Invoke-EntityMutation 'PATCH' $OrgUrl $id $body
            Write-Host "[$InstanceName] Updated $id ($UpdateField = true)."
            return
        }
        if ($deleted -ge $MaxDuplicateDeletes) { throw "[$InstanceName] Duplicate deletion limit ($MaxDuplicateDeletes) reached." }
        $recent = $rows | Sort-Object { [DateTime]$_.createdon } -Descending | Select-Object -First 1
        $id = "$($recent.$EntityIdField)"
        Invoke-EntityMutation 'DELETE' $OrgUrl $id
        $deleted++
        Write-Host "[$InstanceName] Deleted newest duplicate $id; retrying."
    }
}

function Invoke-Main
{
    if ($Instances.Count -eq 0) { throw 'Instances must contain at least one PAC auth profile name.' }
    foreach ($value in @($EntitySetName, $EntityIdField, $UpdateField))
    {
        if ($value -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw "Invalid Dataverse identifier '$value'." }
    }

    $validated = @{}
    foreach ($instanceConfig in $Instances)
    {
        if (-not $instanceConfig.Name -or -not $instanceConfig.AuthProfile) {
            throw 'Each Instances entry must define both Name and AuthProfile.'
        }
        if ($validated.ContainsKey($instanceConfig.Name)) { throw "Duplicate instance name '$($instanceConfig.Name)'." }
        $validated[$instanceConfig.Name] = Get-OrgUrl $instanceConfig.AuthProfile $instanceConfig.Name
        Write-Host "Validated [$($instanceConfig.Name)] -> $($validated[$instanceConfig.Name])"
    }

    foreach ($instanceConfig in $Instances) {
        Invoke-InstanceCleanup $instanceConfig.Name $validated[$instanceConfig.Name]
    }
}

Invoke-Main
