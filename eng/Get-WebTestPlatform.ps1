[CmdletBinding()]
param(
    [string]$VsWhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe",
    [string]$InstallationPath
)

$ErrorActionPreference = 'Stop'
if ($PSBoundParameters.ContainsKey('InstallationPath')) {
    if ([string]::IsNullOrWhiteSpace($InstallationPath) -or
        -not (Test-Path -LiteralPath (Join-Path $InstallationPath 'MSBuild\Current\Bin\MSBuild.exe') -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $InstallationPath 'Common7\IDE\Extensions\TestPlatform\vstest.console.exe') -PathType Leaf)) {
        throw "The requested Visual Studio installation lacks MSBuild or Test Platform: $InstallationPath"
    }
} else {
    if (-not (Test-Path -LiteralPath $VsWhere)) {
        throw 'Install Visual Studio with MSBuild and the Test Platform first.'
    }
    $installations = @(& $VsWhere -products '*' -requires Microsoft.Component.MSBuild -property installationPath)
    if ($LASTEXITCODE -ne 0) { throw 'Could not discover Visual Studio installations.' }
    $InstallationPath = $installations | Where-Object {
        (Test-Path -LiteralPath (Join-Path $_ 'MSBuild\Current\Bin\MSBuild.exe') -PathType Leaf) -and
        (Test-Path -LiteralPath (Join-Path $_ 'Common7\IDE\Extensions\TestPlatform\vstest.console.exe') -PathType Leaf)
    } | Select-Object -First 1
    if (-not $InstallationPath) { throw 'A Visual Studio installation with MSBuild and Test Platform was not found.' }
}

[pscustomobject]@{
    MSBuild = Join-Path $InstallationPath 'MSBuild\Current\Bin\MSBuild.exe'
    VSTest = Join-Path $InstallationPath 'Common7\IDE\Extensions\TestPlatform\vstest.console.exe'
}
