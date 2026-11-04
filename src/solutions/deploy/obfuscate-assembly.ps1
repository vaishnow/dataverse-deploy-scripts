<#
.SYNOPSIS
Obfuscates one built plugin assembly with Crypto Obfuscator and re-signs it with the project's key.

.DESCRIPTION
co.exe cannot be driven by command-line switches alone - it needs an .obproj project file. This
script takes the shared template (authored in the Crypto Obfuscator GUI), copies it per assembly,
keeps its first <Assembly> entry as the prototype and drops the rest, then repoints that entry at
the DLL being pushed. The template owns every obfuscation setting.

Two of those settings carry the whole design:
  ObfuscationDisposition="1"  renames non-public types only, so the public classes that Dataverse
                              plugintype records name by full type name survive. pac plugin push
                              replaces the binary without touching those records, so renaming a
                              registered type would leave the push reporting success while every
                              step on the assembly silently stopped firing.
  EncryptStrings="False"      strings stay readable, per the project's decision.

The key comes from the csproj's own AssemblyOriginatorKeyFile - obfuscation invalidates the strong
name, and re-signing with a different key would change the public key token.

The obfuscated DLL is written to -OutDir, never over bin\<Configuration>\, so Visual Studio and
local debugging keep the clean build. Writes the output path to the pipeline on success; throws on
any failure.

.EXAMPLE
.\obfuscate-assembly.ps1 -Dll ..\..\plugins\X\bin\Debug\X.dll -Csproj ..\..\plugins\X\X.csproj -OutDir .\out
#>
param(
    [Parameter(Mandatory)][string]$Dll,
    [Parameter(Mandatory)][string]$Csproj,
    [Parameter(Mandatory)][string]$OutDir,
    [string]$ObprojTemplate,
    [string]$ObfuscatorPath
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $Dll)) { throw "Assembly to obfuscate not found: $Dll" }
if (-not (Test-Path $Csproj)) { throw "csproj not found: $Csproj" }

# 1. Resolve co.exe: the configured path first, then PATH.
if ($ObfuscatorPath -and (Test-Path $ObfuscatorPath)) { $co = $ObfuscatorPath }
else
{
    $onPath = Get-Command 'co.exe' -ErrorAction SilentlyContinue
    if (-not $onPath)
    {
        $configured = if ($ObfuscatorPath) { "'$ObfuscatorPath' (not found)" } else { "(not configured)" }
        throw "Crypto Obfuscator not found. settings.pluginPush.obfuscatorPath = $configured, and co.exe is not on PATH."
    }
    $co = $onPath.Source
}

# 2. Resolve the template.
if (-not $ObprojTemplate) { throw "No .obproj template configured (settings.pluginPush.obprojTemplate)." }
if (-not (Test-Path $ObprojTemplate))
{
    throw "Crypto Obfuscator template not found: $ObprojTemplate`nAuthor it once in the Crypto Obfuscator GUI and commit it."
}

# 3. Resolve the signing key from the csproj. An unsigned output would change the assembly's
#    public key token, so a missing key is fatal rather than something to push without.
$csprojXml = [xml](Get-Content $Csproj -Raw)
$keyNode = $csprojXml.SelectNodes('//*[local-name()="AssemblyOriginatorKeyFile"]') | Select-Object -First 1
if (-not $keyNode) { throw "No <AssemblyOriginatorKeyFile> in $Csproj - cannot re-sign the obfuscated assembly." }
$snk = Join-Path (Split-Path $Csproj) $keyNode.InnerText
if (-not (Test-Path $snk)) { throw "Signing key referenced by the csproj is missing: $snk" }

$Dll = (Resolve-Path $Dll).Path
$snk = (Resolve-Path $snk).Path
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory $OutDir -Force | Out-Null }
$OutDir = (Resolve-Path $OutDir).Path
$outDll = Join-Path $OutDir ([IO.Path]::GetFileName($Dll))

# 4. Build the per-assembly .obproj from the template.
$obproj = [xml](Get-Content $ObprojTemplate -Raw)
$project = $obproj.DocumentElement

# The template may list several assemblies; this run obfuscates exactly one, so keep the first
# entry as the prototype (it carries the per-assembly ObfuscationSettings) and drop the others.
$assemblies = @($project.SelectNodes('*[local-name()="Assembly"]'))
if ($assemblies.Count -eq 0) { throw "No <Assembly> entry in the template: $ObprojTemplate" }
$assembly = $assemblies[0]
foreach ($extra in $assemblies | Select-Object -Skip 1) { [void]$project.RemoveChild($extra) }

$assembly.SetAttribute('Path', $Dll)
$assembly.SetAttribute('KeyFilePath', $snk)

$outputSettings = $project.SelectSingleNode('*[local-name()="OutputSettings"]')
if (-not $outputSettings) { throw "No <OutputSettings> element in the template: $ObprojTemplate" }
$outputSettings.SetAttribute('OutputPath', $OutDir)

# The template stores paths relative to itself; the ones written above are absolute.
$project.SetAttribute('UseRelativePaths', 'False')

$tmpObproj = Join-Path $OutDir "$([IO.Path]::GetFileNameWithoutExtension($Dll)).obproj"
$obproj.Save($tmpObproj)

# 5. Run it. Delete any previous output first so a stale DLL cannot be mistaken for a fresh one.
Remove-Item $outDll -Force -ErrorAction SilentlyContinue
$out = (& $co "projectfile=$tmpObproj" 2>&1 | ForEach-Object { $_.ToString() }) -join "`r`n"

# co.exe's exit code is not a reliable success signal on its own, so the output file decides.
if (-not (Test-Path $outDll))
{
    throw "Crypto Obfuscator produced no output for $([IO.Path]::GetFileName($Dll)).`n  project: $tmpObproj`n  exit:    $LASTEXITCODE`n  output:`n$out"
}
if ((Get-Item $outDll).Length -eq 0)
{
    throw "Crypto Obfuscator wrote an empty assembly: $outDll`n$out"
}

# 6. The public key token must survive, or pac plugin push updates an assembly the org no longer
#    recognises as the same strong name.
$beforeToken = [Reflection.AssemblyName]::GetAssemblyName($Dll).GetPublicKeyToken() -join ''
$afterToken = [Reflection.AssemblyName]::GetAssemblyName($outDll).GetPublicKeyToken() -join ''
if (-not $afterToken) { throw "Obfuscated assembly is not strong-named: $outDll`nCheck that the key file is set in $ObprojTemplate." }
if ($beforeToken -ne $afterToken)
{
    throw "Public key token changed during obfuscation ($beforeToken -> $afterToken) for $outDll.`nThe template is signing with a different key than the csproj's $([IO.Path]::GetFileName($snk))."
}

$outDll
