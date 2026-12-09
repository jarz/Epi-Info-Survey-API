$ErrorActionPreference = 'Stop'
$workspace = Split-Path $PSScriptRoot -Parent
$versionFile = Join-Path $PSScriptRoot 'LegacyFrameworkReferenceVersion.props'
if (-not (Test-Path -LiteralPath $versionFile -PathType Leaf)) {
    throw "Legacy framework reference version file is missing: $versionFile"
}
[xml]$versionDocument = Get-Content -LiteralPath $versionFile -Raw
$version = [string]$versionDocument.Project.PropertyGroup.LegacyFrameworkReferenceVersion
if ($version -notmatch '^\d+\.\d+\.\d+$') {
    throw "Invalid legacy framework reference package version in $versionFile."
}
foreach ($framework in @('net40', 'net45', 'net451', 'net452', 'net46', 'net461')) {
    $package = "microsoft.netframework.referenceassemblies.$framework"
    $target = Join-Path $workspace "scratch\framework-packages\$package\$version\build\Microsoft.NETFramework.ReferenceAssemblies.$framework.targets"
    if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
        throw "Legacy framework reference target not found: $target. Run eng\Initialize-Build.ps1 first."
    }
}
