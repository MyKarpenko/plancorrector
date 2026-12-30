<#
.SYNOPSIS
    Builds PlanCorrector.Ssms.vsix, and optionally installs it into SSMS 22 or removes it.
.EXAMPLE
    ./ssms/build.ps1             # build
    ./ssms/build.ps1 -Install    # build and install (close SSMS first)
    ./ssms/build.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [switch] $Install,
    [switch] $Uninstall,
    [string] $SsmsIde = 'C:\Program Files\Microsoft SQL Server Management Studio 22\Release\Common7\IDE'
)
$ErrorActionPreference = 'Stop'
$id = 'PlanCorrector.Ssms.5B0E6D52-91C4-4E0F-8C39-2F6B7A1D4E83'
$installer = Join-Path $SsmsIde 'VSIXInstaller.exe'
if (-not (Test-Path $installer)) { throw "SSMS 22 not found in $SsmsIde. Pass -SsmsIde." }

function Invoke-Installer([string[]] $Arguments) {
    if (Get-Process ssms -ErrorAction SilentlyContinue) { throw 'Close SSMS first.' }
    $p = Start-Process $installer -ArgumentList $Arguments -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "VSIXInstaller failed ($($p.ExitCode)). Its log is in $env:TEMP." }
}
if ($Uninstall) { Invoke-Installer '/quiet', "/uninstall:$id"; 'Uninstalled.'; return }

# The version stands in three files. They must agree.
function Get-SourceVersion([string] $File, [string] $Pattern) {
    $found = [regex]::Matches((Get-Content (Join-Path $PSScriptRoot "src/$File") -Raw), $Pattern)
    if ($found.Count -ne 1) { throw "Expected one version in $File, found $($found.Count)." }
    $found[0].Groups[1].Value
}
$version = Get-SourceVersion 'source.extension.vsixmanifest' '<Identity\b[^>]*\bVersion="([^"]+)"'
$assembly = Get-SourceVersion 'AssemblyInfo.cs' 'AssemblyVersion\("([^"]+)"\)'
$product = Get-SourceVersion 'PlanCorrectorPackage.cs' 'InstalledProductRegistration\([^)]*"([^"]+)"\)'
if ($assembly -ne "$version.0" -or $product -ne $version) {
    throw "Versions differ: source.extension.vsixmanifest $version, AssemblyInfo.cs $assembly (expected $version.0), PlanCorrectorPackage.cs $product."
}

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$msbuild = & $vswhere -latest -products * -requires Microsoft.Component.MSBuild -find 'MSBuild\**\Bin\MSBuild.exe' | Select-Object -First 1
if (-not $msbuild) { throw 'MSBuild not found. Install Visual Studio 2022 or its Build Tools.' }
& $msbuild (Join-Path $PSScriptRoot 'src/PlanCorrector.Ssms.csproj') /restore /t:Rebuild /p:Configuration=Release "/p:SsmsIdeDir=$SsmsIde" /v:minimal /nologo
if ($LASTEXITCODE -ne 0) { throw 'Build failed.' }

$vsix = Join-Path $PSScriptRoot 'src/bin/Release/PlanCorrector.Ssms.vsix'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::OpenRead($vsix)
try {
    $reader = [IO.StreamReader]::new($zip.GetEntry('extension.vsixmanifest').Open())
    $packed = ([xml] $reader.ReadToEnd()).PackageManifest.Metadata.Identity.Version
    $reader.Dispose()
}
finally { $zip.Dispose() }
if ($packed -ne $version) { throw "The VSIX has version $packed, the source has $version." }
"Built $vsix, version $version"
if ($Install) {
    # A rebuild has the same version, which the installer would refuse. SSMS then has to forget the old folder.
    try { Invoke-Installer '/quiet', "/uninstall:$id" } catch { if (Get-Process ssms -ErrorAction SilentlyContinue) { throw } }
    Invoke-Installer '/quiet', "`"$vsix`""
    Start-Process (Join-Path $SsmsIde 'Ssms.exe') -ArgumentList '/updateconfiguration' -Wait
    'Installed. In SSMS: Tools > PlanCorrector Forced Plans.'
}
