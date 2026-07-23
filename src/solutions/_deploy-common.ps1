<#
Shared helpers for the deployment scripts. Dot-source only (functions, no top-level code):
  . (Join-Path $PSScriptRoot '..\_deploy-common.ps1')   # from a script in audit\ or deploy\

Get-DeployConfig reads the switchable identifiers (active environment, active solution,
dev/staging profiles) from solution-deploy-map.json so switching the toolkit's
target is a one-place edit. Assert-EnvGuard is the shared "am I pointed at the right org"
check used by the push scripts.
#>

function Get-DeployConfig
{
    param([string]$Environment, [string]$SolutionName, [string]$MapPath)

    if (-not $MapPath) { $MapPath = Join-Path $PSScriptRoot '..\..\solution-deploy-map.json' }
    if (-not (Test-Path $MapPath)) { throw "Mapping file not found: $MapPath" }

    $mapFull = (Resolve-Path $MapPath).Path
    $repoRoot = Split-Path $mapFull
    $map = Get-Content $mapFull -Raw | ConvertFrom-Json

    if (-not $Environment) { $Environment = $map.activeEnvironment }
    if (-not $SolutionName) { $SolutionName = $map.activeSolution }

    # Resolve env/solution nodes non-fatally: export/import/audit need only the solution
    # string + profiles, so a missing env node must not throw for them. The push scripts
    # keep their own presence guards for precise messages.
    $envNode = if ($Environment) { $map.environments.$Environment } else { $null }
    $url = if ($envNode) { $envNode.url } else { $null }
    $solNode = if ($envNode) { $envNode.solutions.$SolutionName } else { $null }

    [pscustomobject]@{
        MapPath        = $MapPath
        MapFull        = $mapFull
        RepoRoot       = $repoRoot
        ExportsDir     = (Join-Path $PSScriptRoot 'exports')
        UnpackedDir    = (Join-Path $PSScriptRoot 'unpacked')
        Environment    = $Environment
        EnvNode        = $envNode
        Url            = $url
        SolutionName   = $SolutionName
        SolutionNode   = $solNode
        WebresourceSolution = $map.webresourceSolution
        SrcProfile     = $map.srcProfile
        TargetProfile  = $map.targetProfile
        TargetInstance = $map.targetInstance
        Settings       = (Resolve-DeploySettings $map.settings)
    }
}

function Get-OrDefault($obj, $name, $default)
{
    if ($obj -and $null -ne $obj.$name) { return $obj.$name }
    return $default
}

function Resolve-DeploySettings
{
    # Overlay the map's optional "settings" block on baked-in defaults, so an absent key
    # preserves the original hardcoded behavior.
    param($MapSettings)

    $exp = if ($MapSettings) { $MapSettings.solutionExport } else { $null }
    $imp = if ($MapSettings) { $MapSettings.import } else { $null }
    $plg = if ($MapSettings) { $MapSettings.pluginPush } else { $null }

    [pscustomobject]@{
        ExportType             = Get-OrDefault $exp 'type' 'Managed'
        ExportAutoCommit       = [bool](Get-OrDefault $exp 'autoCommit' $true)
        ExportVersionBump      = Get-OrDefault $exp 'versionBump' 'revision'
        ExportPublishBeforeExport = [bool](Get-OrDefault $exp 'publishBeforeExport' $true)
        ImportMode             = Get-OrDefault $imp 'mode' 'update'
        ImportMaxAsyncWaitMin  = [int](Get-OrDefault $imp 'maxAsyncWaitMinutes' 60)
        ImportActivatePlugins  = [bool](Get-OrDefault $imp 'activatePlugins' $true)
        ImportPublishChanges   = [bool](Get-OrDefault $imp 'publishChanges' $false)
        ImportSkipLowerVersion = [bool](Get-OrDefault $imp 'skipLowerVersion' $false)
        ImportForceOverwrite   = [bool](Get-OrDefault $imp 'forceOverwrite' $false)
        ImportRequireConfirm   = [bool](Get-OrDefault $imp 'requireConfirm' $true)
        PluginConfiguration    = Get-OrDefault $plg 'configuration' 'Debug'
        PluginMsbuildVerbosity = Get-OrDefault $plg 'msbuildVerbosity' 'minimal'
        PluginRestore          = [bool](Get-OrDefault $plg 'restore' $false)
    }
}

function Assert-EnvGuard
{
    param([string]$Url)

    if (-not $Url) { throw "Env guard: no url resolved for the active environment (check the map)." }

    $expectedHost = ([Uri]$Url).Host
    $who = pac org who | Out-String
    if ($LASTEXITCODE -ne 0) { throw "pac org who failed." }
    if ($who -notmatch [Regex]::Escape($expectedHost))
    {
        throw "Env guard: active org does not match map url host '$expectedHost'. Aborting to avoid pushing into the wrong environment.`n$who"
    }
}

function Get-NextSolutionVersion
{
    # Compute the next 4-part version (major.minor.build.revision) by bumping one segment and
    # zeroing the lower ones. $Bump: none|major|minor|build|revision. 'none' returns $Current as-is.
    param([Parameter(Mandatory)][string]$Current, [string]$Bump)

    if (-not $Bump -or $Bump -eq 'none') { return $Current }

    $parts = @($Current -split '\.') + @('0', '0', '0', '0')
    $v = @([int]$parts[0], [int]$parts[1], [int]$parts[2], [int]$parts[3])
    switch ($Bump)
    {
        'major'    { $v[0]++; $v[1] = 0; $v[2] = 0; $v[3] = 0 }
        'minor'    { $v[1]++; $v[2] = 0; $v[3] = 0 }
        'build'    { $v[2]++; $v[3] = 0 }
        'revision' { $v[3]++ }
        default    { throw "Unknown versionBump '$Bump' (expected none|major|minor|build|revision)." }
    }
    return "$($v[0]).$($v[1]).$($v[2]).$($v[3])"
}

function Assert-TargetInstance
{
    # Fail if the connected org's friendly/instance name doesn't contain the expected name.
    # Returns the "pac org who" output so the caller can also display it. When $ExpectedInstance
    # is empty the check is skipped (guard opt-in), preserving the prior display-only behavior.
    param([string]$ExpectedInstance)

    $who = pac org who | Out-String
    if ($LASTEXITCODE -ne 0) { throw "pac org who failed." }
    if ($ExpectedInstance -and ($who -notmatch [Regex]::Escape($ExpectedInstance)))
    {
        throw "Target guard: connected org does not match expected instance '$ExpectedInstance'. Aborting to avoid importing into the wrong environment.`n$who"
    }
    return $who
}

function Get-PluginAssemblyId
{
    # Live-resolve a plugin assembly's id via a single filtered FetchXML query. Returns $null when
    # the assembly isn't registered in the active org. Called only on a plugin-id cache miss.
    param([Parameter(Mandatory)][string]$Name)

    $xml = "<fetch no-lock='true'><entity name='pluginassembly'><attribute name='pluginassemblyid' /><filter><condition attribute='name' operator='eq' value='$Name' /></filter></entity></fetch>"
    $out = pac org fetch --xml $xml 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "pac org fetch failed for pluginassembly '$Name'.`n$out" }
    $m = [Regex]::Match($out, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')
    if ($m.Success) { return $m.Value } else { return $null }
}

function Get-PluginIdCache
{
    # Returns a hashtable (assembly name -> id) for $Environment, empty when the file/section is absent.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Environment)

    $cache = @{}
    if (Test-Path $Path)
    {
        $json = Get-Content $Path -Raw | ConvertFrom-Json
        if ($json.$Environment) { $json.$Environment.PSObject.Properties | ForEach-Object { $cache[$_.Name] = $_.Value } }
    }
    return $cache
}

function Save-PluginIdCache
{
    # Merge $Ids into the $Environment section (other envs preserved) and write back pretty JSON.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Environment, [Parameter(Mandatory)][hashtable]$Ids)

    $root = if (Test-Path $Path) { Get-Content $Path -Raw | ConvertFrom-Json } else { [pscustomobject]@{} }
    $section = [ordered]@{}
    foreach ($k in ($Ids.Keys | Sort-Object)) { $section[$k] = $Ids[$k] }
    $root | Add-Member -NotePropertyName $Environment -NotePropertyValue ([pscustomobject]$section) -Force
    $root | ConvertTo-Json -Depth 6 | Set-Content $Path
}
