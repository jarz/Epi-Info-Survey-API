[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$PackageDirectory,
    [Parameter(Mandatory)][string]$BinaryDirectory
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $Project -PathType Leaf)) { throw "Test project not found: $Project" }
[xml]$xml = Get-Content -LiteralPath $Project -Raw
$projectDirectory = Split-Path -Path $Project -Parent
$packagesConfig = Join-Path $projectDirectory 'packages.config'
$lockFile = Join-Path $projectDirectory 'packages.lock.json'
$adapterReferences = @($xml.SelectNodes("//*[local-name()='PackageReference' and @Include='NUnit3TestAdapter']"))
$hasPackagesConfig = Test-Path -LiteralPath $packagesConfig -PathType Leaf
if ($adapterReferences.Count -gt 1 -or ($adapterReferences.Count -eq 1 -and $hasPackagesConfig)) {
    throw "Test project must have exactly one package-management layout: $Project"
}
if ($adapterReferences.Count -eq 1) {
    if (-not (Test-Path -LiteralPath $lockFile -PathType Leaf)) { throw "Test project lock file not found: $lockFile" }
    return [pscustomobject]@{ RestorePath = $Project; AdapterPath = $BinaryDirectory; PackageReference = $true }
}
if (-not $hasPackagesConfig) { throw "Test project has neither NUnit adapter PackageReference nor packages.config: $Project" }
return [pscustomobject]@{
    RestorePath = $packagesConfig
    AdapterPath = (Join-Path $PackageDirectory 'NUnit3TestAdapter.6.3.1\build\net462')
    PackageReference = $false
}
