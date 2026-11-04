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
    $wrp = if ($MapSettings) { $MapSettings.webresourcePush } else { $null }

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
        WebresourceSyntaxCheck = Get-OrDefault $wrp 'syntaxCheck' 'block'
        PluginConfiguration    = Get-OrDefault $plg 'configuration' 'Debug'
        PluginMsbuildVerbosity = Get-OrDefault $plg 'msbuildVerbosity' 'minimal'
        PluginRestore          = [bool](Get-OrDefault $plg 'restore' $false)
        PluginObfuscate        = [bool](Get-OrDefault $plg 'obfuscate' $false)
        PluginObfuscateOnly    = @(Get-OrDefault $plg 'obfuscateOnly' @())
        PluginObfuscatorPath   = Get-OrDefault $plg 'obfuscatorPath' ''
        PluginObprojTemplate   = Get-OrDefault $plg 'obprojTemplate' 'src/Obfuscator.obproj'
    }
}

function Get-EnvArgs
{
    # pac's active auth profile is global machine state - any other pac process (another terminal,
    # a concurrent deploy script) can retarget it between two calls of the same run. Every
    # org-touching call therefore carries an explicit --environment so a profile flip mid-run
    # cannot move the target.
    param([string]$Environment)

    if ($Environment) { return @('--environment', $Environment) }
    return @()
}

function Assert-EnvGuard
{
    param([string]$Url)

    if (-not $Url) { throw "Env guard: no url resolved for the active environment (check the map)." }

    $expectedHost = ([Uri]$Url).Host
    # Bound to the mapped url, so this proves the selected profile can actually reach that org
    # (auth still valid, access granted) rather than reporting wherever the profile happens to point.
    $who = pac org who --environment $Url 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Env guard: cannot reach '$Url' with the selected auth profile.`n$who" }
    # pac can fail to connect yet still exit 0 (expired refresh token prints AADSTS and exits 0),
    # and on failure it never prints the org block - so require the Org URL line rather than a
    # substring match anywhere in the output.
    $m = [Regex]::Match($who, '(?im)^\s*Org URL:\s*(\S+)')
    if (-not $m.Success) { throw "Env guard: no 'Org URL:' in pac org who output - not connected.`n$who" }
    if (([Uri]$m.Groups[1].Value).Host -ne $expectedHost)
    {
        throw "Env guard: connected org '$($m.Groups[1].Value)' does not match map url host '$expectedHost'. Aborting to avoid pushing into the wrong environment.`n$who"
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
    param([string]$ExpectedInstance, [string]$Environment)

    $who = pac org who @(Get-EnvArgs $Environment) | Out-String
    if ($LASTEXITCODE -ne 0) { throw "pac org who failed." }
    if ($ExpectedInstance -and ($who -notmatch [Regex]::Escape($ExpectedInstance)))
    {
        throw "Target guard: connected org does not match expected instance '$ExpectedInstance'. Aborting to avoid importing into the wrong environment.`n$who"
    }
    return $who
}

function Get-ComponentTypeName
{
    # Solution component type -> readable name (the types that turn up in import dependencies).
    param([string]$Type)

    $names = @{
        '1' = 'Entity'; '2' = 'Attribute'; '3' = 'Relationship'; '9' = 'Option Set'
        '10' = 'Entity Relationship'; '20' = 'Security Role'; '22' = 'Display String'
        '24' = 'Form'; '26' = 'View (SavedQuery)'; '29' = 'Process / Workflow'
        '31' = 'Report'; '48' = 'Ribbon Command'; '50' = 'Ribbon Customization'
        '59' = 'Chart'; '60' = 'System Form'; '61' = 'Web Resource'; '62' = 'Site Map'
        '63' = 'Connection Role'; '70' = 'Field Security Profile'; '71' = 'Field Permission'
        '80' = 'Model-driven App'; '90' = 'Plugin Type'; '91' = 'Plugin Assembly'
        '92' = 'SDK Message Processing Step'; '93' = 'SDK Step Image'; '95' = 'Service Endpoint'
        '150' = 'Custom Control (PCF)'; '300' = 'Canvas App'; '371' = 'Connector'
        '380' = 'Environment Variable (definition)'; '381' = 'Environment Variable (value)'
    }
    if ($names.ContainsKey($Type)) { return $names[$Type] }
    return "Component type $Type"
}

function Request-UserAttention
{
    # A deployment can sit for minutes before it needs a y/N, by which point the window is buried.
    # Beep and flash the console's taskbar button so the wait is noticed. Windows only lets the
    # foreground process call SetForegroundWindow, so that is a best-effort extra on top of the
    # flash, which always works. Entirely cosmetic: never let it break a deployment.
    try
    {
        if (-not [Environment]::UserInteractive) { return }

        if (-not ('Deploy.Win' -as [type]))
        {
            Add-Type -Namespace Deploy -Name Win -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)]
public struct FLASHWINFO
{
    public uint cbSize;
    public IntPtr hwnd;
    public uint dwFlags;
    public uint uCount;
    public uint dwTimeout;
}
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern bool FlashWindowEx(ref FLASHWINFO pwfi);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
'@
        }

        $hwnd = [Deploy.Win]::GetConsoleWindow()
        if ($hwnd -eq [IntPtr]::Zero) { return }

        $fi = New-Object Deploy.Win+FLASHWINFO
        $fi.cbSize = [Runtime.InteropServices.Marshal]::SizeOf($fi)
        $fi.hwnd = $hwnd
        $fi.dwFlags = 0x0F   # FLASHW_ALL | FLASHW_TIMERNOFG: flash until the window is focused
        $fi.uCount = 5
        $fi.dwTimeout = 0
        [void][Deploy.Win]::FlashWindowEx([ref]$fi)
        [void][Deploy.Win]::SetForegroundWindow($hwnd)
        [Console]::Beep(880, 200)
    }
    catch { }
}

function Invoke-PacFetch
{
    # Run a FetchXML query and parse pac's whitespace-aligned table output into objects, one per
    # row, with properties named after the column headers (the requested attribute names).
    # Keep $Xml on ONE line: pac throws XmlException on pretty-printed (indented) FetchXML.
    param([Parameter(Mandatory)][string]$Xml, [string]$Environment)

    $raw = pac org fetch --xml $Xml @(Get-EnvArgs $Environment) 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "pac org fetch failed:`n$raw" }
    # pac can crash on the query yet still exit 0, printing a stack-trace banner instead of a table.
    if ($raw -match 'non recoverable error|Exception Type:\s') { throw "pac org fetch errored:`n$raw" }
    if ($raw -match '(?m)^\s*No results returned\.') { return @() }

    $lines = $raw -split "`r?`n"
    $skip = '^(Connected (as|to)|Microsoft PowerPlatform CLI|Version:|Online documentation:|Feedback,|\s*$)'
    $idx = 0
    while ($idx -lt $lines.Count -and $lines[$idx] -match $skip) { $idx++ }
    if ($idx -ge $lines.Count) { return @() }

    $cols = [regex]::Matches($lines[$idx], '\S+')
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
        if ($obj[$headerNames[0]] -eq $headerNames[0]) { continue }
        $rows += [pscustomobject]$obj
    }
    return ,$rows
}

function Get-ComponentLabel
{
    # Best available human label for a dependency node: display name, else schema name, else id.
    # Parent is appended when present (an attribute or form only makes sense with its entity).
    param($Node)

    if (-not $Node) { return '(unknown)' }
    $label = if ($Node.displayName) { $Node.displayName } elseif ($Node.schemaName) { $Node.schemaName } else { "id $($Node.id)" }
    $parent = if ($Node.parentDisplayName) { $Node.parentDisplayName } elseif ($Node.parentSchemaName) { $Node.parentSchemaName } else { $null }
    if ($parent) { return "$label (on $parent)" }
    return $label
}

function Show-ImportFailure
{
    # Explain a failed "pac solution import". Always writes the raw output to $LogPath, then prints
    # a human-readable summary in yellow: missing-dependency failures are parsed into a list grouped
    # by the solution that owns the missing component; anything else falls back to the platform's
    # "reason given" line. If nothing parses, it points at the raw output (already on screen and in
    # the log) so no detail is ever hidden.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Output, [Parameter(Mandatory)][string]$LogPath, [string]$Environment)

    Set-Content $LogPath $Output
    Write-Host ""
    Write-Host "Full pac output saved to: $LogPath" -ForegroundColor Yellow

    try
    {
        # 1. Wait timeout: pac stopped waiting, but the platform job normally keeps running.
        #    Treated first because it is not a platform failure and must not be re-run blindly.
        if ($Output -match '(?i)(timed out|timeout (exceeded|reached)|did not complete within|exceeded the (maximum |allotted )?wait)')
        {
            Write-Host "Import wait TIMED OUT - pac stopped waiting, but the import is probably STILL RUNNING in the target org." -ForegroundColor Yellow
            $op = [Regex]::Match($Output, '(?i)asynchronous operation\s+([0-9a-f-]{36})')
            if ($op.Success)
            {
                $id = $op.Groups[1].Value
                Write-Host "  Async operation id: $id" -ForegroundColor Yellow
                Write-Host "  Check it finished before re-running (a second import can collide):" -ForegroundColor Yellow
                Write-Host "    pac org fetch --xml `"<fetch><entity name='asyncoperation'><attribute name='statuscode'/><attribute name='message'/><filter><condition attribute='asyncoperationid' operator='eq' value='$id'/></filter></entity></fetch>`"" -ForegroundColor Yellow
            }
            else
            {
                Write-Host "  Check Solutions > History in the maker portal before re-running." -ForegroundColor Yellow
            }
            Write-Host "  Raise import.maxAsyncWaitMinutes in the map to give long imports more room." -ForegroundColor Yellow
            return
        }

        # 2. Missing dependencies: the target lacks components this solution references.
        $m = [Regex]::Match($Output, '<MissingDependencies.*?</MissingDependencies>', 'Singleline')
        if ($m.Success)
        {
            $deps = @(([xml]$m.Value).MissingDependencies.MissingDependency)
            Write-Host "Import failed: $($deps.Count) missing dependency(ies) in the target org." -ForegroundColor Yellow
            foreach ($g in ($deps | Group-Object { $_.Required.solution }))
            {
                Write-Host ""
                Write-Host "  Required from solution '$($g.Name)':" -ForegroundColor Yellow
                foreach ($d in $g.Group)
                {
                    $r = $d.Required
                    Write-Host "    - [$(Get-ComponentTypeName $r.type)] $(Get-ComponentLabel $r)" -ForegroundColor Yellow
                    $dep = $d.Dependent
                    if ($dep -and $dep.id -ne $r.id)
                    {
                        Write-Host "        needed by [$(Get-ComponentTypeName $dep.type)] $(Get-ComponentLabel $dep)" -ForegroundColor Yellow
                    }
                }
            }
            Write-Host ""
            Write-Host "  Fix: install or upgrade the solutions listed above in the target first." -ForegroundColor Yellow
            Write-Host "  Anything listed under 'Active' is unmanaged in the source org and was never packaged:" -ForegroundColor Yellow
            Write-Host "  add it to a solution and ship that first, or drop the reference in the source." -ForegroundColor Yellow
            return
        }

        # 3. Upgrade delete phase: components dropped from the solution cannot be removed because
        #    something else in the target still references them.
        $dm = [Regex]::Match($Output, '<Dependencies[ >].*?</Dependencies>', 'Singleline')
        if ($dm.Success)
        {
            $items = @(([xml]$dm.Value).Dependencies.Dependency)
            Write-Host "Import failed: $($items.Count) component(s) cannot be removed - still referenced in the target." -ForegroundColor Yellow
            foreach ($i in $items)
            {
                $req = $i.RequiredComponent
                $dep = $i.DependentComponent
                Write-Host ""
                Write-Host "  Cannot remove  [$(Get-ComponentTypeName $req.type)] $(Get-ComponentLabel $req)" -ForegroundColor Yellow
                Write-Host "    still used by [$(Get-ComponentTypeName $dep.type)] $(Get-ComponentLabel $dep)" -ForegroundColor Yellow
            }
            Write-Host ""
            Write-Host "  This is the upgrade delete phase: these components were dropped from the solution," -ForegroundColor Yellow
            Write-Host "  but the target still uses them. Remove the references shown above in the target, or" -ForegroundColor Yellow
            Write-Host "  import with -Mode update (keeps removed components instead of deleting them)." -ForegroundColor Yellow
            return
        }

        # 4. Another solution operation holds the per-environment lock. Nothing was applied and the
        #    import is retryable, so query which job is actually blocking instead of guessing.
        if ($Output -match '(?i)previous \[Import\] running|another solution at the same time')
        {
            Write-Host "Import rejected: another solution operation is already running in the target org." -ForegroundColor Yellow
            Write-Host "Nothing was applied - retry once the job below finishes." -ForegroundColor Yellow
            try
            {
                $jobs = @(Invoke-PacFetch "<fetch><entity name='importjob'><attribute name='solutionname'/><attribute name='progress'/><attribute name='startedon'/><order attribute='startedon' descending='true'/><filter><condition attribute='completedon' operator='null'/></filter></entity></fetch>" -Environment $Environment)
                if ($jobs.Count -gt 0)
                {
                    Write-Host ""
                    Write-Host "  In-flight import(s) holding the lock:" -ForegroundColor Yellow
                    foreach ($j in $jobs)
                    {
                        Write-Host "    - $($j.solutionname)   progress $($j.progress)%   started $($j.startedon)" -ForegroundColor Yellow
                    }
                }
                else
                {
                    Write-Host "  No in-flight import found - the lock has probably cleared. Retry now." -ForegroundColor Yellow
                }
            }
            catch
            {
                Write-Host "  Could not query in-flight imports: $($_.Exception.Message)" -ForegroundColor Yellow
                Write-Host "  Check Solutions > History in the maker portal." -ForegroundColor Yellow
            }
            return
        }

        # 5. Anything else: surface the platform's own reason line.
        $reason = [Regex]::Match($Output, '(?m)^.*The reason given was:\s*(?<msg>.+)$')
        if ($reason.Success)
        {
            Write-Host "Import failed. Reason reported by the platform:" -ForegroundColor Yellow
            Write-Host "  $($reason.Groups['msg'].Value.Trim())" -ForegroundColor Yellow
            return
        }
    }
    catch
    {
        Write-Host "Could not parse the failure: $($_.Exception.Message)" -ForegroundColor Yellow
    }

    Write-Host "No known failure pattern matched - see the raw pac output above and in $LogPath." -ForegroundColor Yellow
}

function Get-PluginAssemblyId
{
    # Live-resolve a plugin assembly's id via a single filtered FetchXML query. Returns $null when
    # the assembly isn't registered in the active org. Called only on a plugin-id cache miss.
    param([Parameter(Mandatory)][string]$Name, [string]$Environment)

    $xml = "<fetch no-lock='true'><entity name='pluginassembly'><attribute name='pluginassemblyid' /><filter><condition attribute='name' operator='eq' value='$Name' /></filter></entity></fetch>"
    $out = pac org fetch --xml $xml @(Get-EnvArgs $Environment) 2>&1 | Out-String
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
