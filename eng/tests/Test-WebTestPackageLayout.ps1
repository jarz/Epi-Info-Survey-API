[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$helper = Join-Path (Split-Path $PSScriptRoot -Parent) 'Get-WebTestPackageLayout.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) ("epi-web-test-layout-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
try {
    $project = Join-Path $root 'Tests.csproj'
    $config = Join-Path $root 'packages.config'
    $lock = Join-Path $root 'packages.lock.json'
    $packages = Join-Path $root 'packages'
    $output = Join-Path $root 'output'
    $arguments = @{ Project = $project; PackageDirectory = $packages; BinaryDirectory = $output }

    Set-Content -LiteralPath $project -Value '<Project xmlns="http://schemas.microsoft.com/developer/msbuild/2003" />'
    Set-Content -LiteralPath $config -Value '<packages />'
    $layout = & $helper @arguments
    if ($layout.PackageReference -or $layout.RestorePath -ne $config -or
        $layout.AdapterPath -ne (Join-Path $packages 'NUnit3TestAdapter.6.3.1\build\net462')) {
        throw 'Legacy package layout was not selected.'
    }

    Set-Content -LiteralPath $project -Value '<Project xmlns="http://schemas.microsoft.com/developer/msbuild/2003"><ItemGroup><PackageReference Include="NUnit3TestAdapter" /></ItemGroup></Project>'
    Set-Content -LiteralPath $lock -Value '{}'
    $failure = $null
    try { & $helper @arguments } catch { $failure = $_ }
    if (-not $failure -or $failure.ToString() -notmatch 'exactly one package-management layout') {
        throw 'A mixed package layout was not rejected.'
    }
    Remove-Item -LiteralPath $config
    $layout = & $helper @arguments
    if (-not $layout.PackageReference -or $layout.RestorePath -ne $project -or $layout.AdapterPath -ne $output) {
        throw 'PackageReference layout was not selected.'
    }
    Remove-Item -LiteralPath $lock
    $failure = $null
    try { & $helper @arguments } catch { $failure = $_ }
    if (-not $failure -or $failure.ToString() -notmatch 'lock file not found') {
        throw 'A missing PackageReference lock file was not rejected.'
    }
    Set-Content -LiteralPath $project -Value '<Project />'
    $failure = $null
    try { & $helper @arguments } catch { $failure = $_ }
    if (-not $failure -or $failure.ToString() -notmatch 'neither NUnit adapter') {
        throw 'A missing package layout was not rejected.'
    }
    Write-Output 'PASS: legacy and PackageReference layouts and invalid layouts'
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
