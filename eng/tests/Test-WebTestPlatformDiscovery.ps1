[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$eng = Split-Path $PSScriptRoot -Parent
$workspace = Split-Path $eng -Parent
$root = Join-Path $workspace ("artifacts\tests\TestPlatform_" + [guid]::NewGuid().ToString('N'))
$created = $false
$priorInstances = [Environment]::GetEnvironmentVariable('EPI_TEST_VS_INSTANCES', 'Process')
$priorFailure = [Environment]::GetEnvironmentVariable('EPI_TEST_VS_FAILURE', 'Process')
try {
    New-Item -ItemType Directory -Path $root | Out-Null
    $created = $true
    $first = Join-Path $root 'incomplete'
    $second = Join-Path $root 'complete'
    foreach ($installation in @($first, $second)) {
        $msbuild = Join-Path $installation 'MSBuild\Current\Bin\MSBuild.exe'
        New-Item -ItemType Directory -Path (Split-Path $msbuild -Parent) -Force | Out-Null
        [IO.File]::WriteAllText($msbuild, '')
    }
    $vstest = Join-Path $second 'Common7\IDE\Extensions\TestPlatform\vstest.console.exe'
    New-Item -ItemType Directory -Path (Split-Path $vstest -Parent) -Force | Out-Null
    [IO.File]::WriteAllText($vstest, '')
    $fakeVsWhere = Join-Path $root 'vswhere.ps1'
    @'
if ($args -notcontains 'Microsoft.Component.MSBuild' -or
    $args -contains 'Microsoft.VisualStudio.Component.TestTools.BuildTools') {
    throw 'Unexpected component filter.'
}
if ($env:EPI_TEST_VS_FAILURE -eq '1') {
    $global:LASTEXITCODE = 1
} else {
    $global:LASTEXITCODE = 0
    $env:EPI_TEST_VS_INSTANCES -split [IO.Path]::PathSeparator
}
'@ | Set-Content -LiteralPath $fakeVsWhere
    $env:EPI_TEST_VS_INSTANCES = "$first$([IO.Path]::PathSeparator)$second"
    $env:EPI_TEST_VS_FAILURE = '0'
    $helper = Join-Path $eng 'Get-WebTestPlatform.ps1'
    $result = & $helper -VsWhere $fakeVsWhere
    if ($result.MSBuild -ne (Join-Path $second 'MSBuild\Current\Bin\MSBuild.exe') -or $result.VSTest -ne $vstest) {
        throw 'Discovery did not select the complete Visual Studio installation.'
    }
    Write-Output 'PASS: discovery selects a complete installation without the Build Tools-specific component'

    $result = & $helper -VsWhere (Join-Path $root 'missing-vswhere.exe') -InstallationPath $second
    if ($result.MSBuild -ne (Join-Path $second 'MSBuild\Current\Bin\MSBuild.exe') -or $result.VSTest -ne $vstest) {
        throw 'Explicit installation did not select its MSBuild and Test Platform.'
    }
    $failure = $null
    try { & $helper -InstallationPath $first } catch { $failure = $_ }
    if (-not $failure -or $failure.ToString() -notmatch 'requested Visual Studio installation lacks MSBuild or Test Platform') {
        throw "Incomplete explicit installation did not fail as expected: $failure"
    }
    Write-Output 'PASS: explicit installation bypasses discovery and rejects incomplete installations'

    Remove-Item -LiteralPath $vstest
    $failure = $null
    try { & $helper -VsWhere $fakeVsWhere } catch { $failure = $_ }
    if (-not $failure -or $failure.ToString() -notmatch 'with MSBuild and Test Platform was not found') {
        throw "Missing Test Platform did not fail as expected: $failure"
    }
    Write-Output 'PASS: discovery rejects installations without Test Platform'

    $env:EPI_TEST_VS_FAILURE = '1'
    $failure = $null
    try { & $helper -VsWhere $fakeVsWhere } catch { $failure = $_ }
    if (-not $failure -or $failure.ToString() -notmatch 'Could not discover Visual Studio installations') {
        throw "Failed vswhere did not fail as expected: $failure"
    }
    Write-Output 'PASS: discovery surfaces vswhere failure'
}
finally {
    [Environment]::SetEnvironmentVariable('EPI_TEST_VS_INSTANCES', $priorInstances, 'Process')
    [Environment]::SetEnvironmentVariable('EPI_TEST_VS_FAILURE', $priorFailure, 'Process')
    if ($created -and (Test-Path -LiteralPath $root)) { Remove-Item -LiteralPath $root -Recurse -Force }
}
