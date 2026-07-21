<#
Shared helpers for the deployment scripts. Dot-source only (functions, no top-level code):
  . (Join-Path $PSScriptRoot '_deploy-common.ps1')

Get-DeployConfig reads the switchable identifiers (active environment, active solution,
dev/staging profiles) from webresource-env-solution-map.json so switching the toolkit's
target is a one-place edit. Assert-EnvGuard is the shared "am I pointed at the right org"
check used by the push scripts.
#>

function Get-DeployConfig
{
    param([string]$Environment, [string]$SolutionName, [string]$MapPath)

    if (-not $MapPath) { $MapPath = Join-Path $PSScriptRoot '..\..\webresource-env-solution-map.json' }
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
        Environment    = $Environment
        EnvNode        = $envNode
        Url            = $url
        SolutionName   = $SolutionName
        SolutionNode   = $solNode
        SrcProfile     = $map.srcProfile
        TargetProfile  = $map.targetProfile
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
