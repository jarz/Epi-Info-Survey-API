[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') {
    throw 'Run this test with Windows PowerShell (powershell.exe).'
}

$eng = Split-Path $PSScriptRoot -Parent
$workspace = Split-Path $eng -Parent
$root = Join-Path $workspace ("artifacts\tests\DatabaseCleanup_" + [guid]::NewGuid().ToString('N'))
$testWorkspace = Join-Path $root 'Epi-Info-Survey-API'
$testEng = Join-Path $testWorkspace 'eng'
$testBin = Join-Path $testWorkspace 'artifacts\bin\SurveyApi\Release'
$testDatabase = Join-Path $testWorkspace 'artifacts\bin\Database\Release'
$testApi = Join-Path $root 'Epi-Info-Survey-API\Epi.Web.SurveyAPI'
$fixtureRoot = Join-Path $testWorkspace 'artifacts\tests\SurveyApiDatabase'
$probe = Join-Path $testEng 'Invoke-SurveyApiDatabaseProbe.ps1'
$source = Join-Path $testEng 'SurveyApiDatabaseProbe.cs'
$windowsPowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$created = $false

try {
    New-Item -ItemType Directory -Path $root | Out-Null
    $created = $true
    foreach ($directory in @($testEng, $testBin, $testDatabase, $testApi)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    Copy-Item -LiteralPath (Join-Path $eng 'Invoke-SurveyApiDatabaseProbe.ps1') -Destination $testEng
    Copy-Item -Path (Join-Path $workspace 'artifacts\bin\SurveyApi\Release\*.dll') -Destination $testBin
    Set-Content -LiteralPath (Join-Path $testDatabase 'EpiInfo.Database.EIWeb.dacpac') -Value 'not a DACPAC'
    Set-Content -LiteralPath (Join-Path $testApi 'Web.config') -Value '<configuration><runtime/></configuration>'

    foreach ($failure in @('compiler', 'deployment')) {
        if ($failure -eq 'compiler') {
            Set-Content -LiteralPath $source -Value 'invalid C#'
            $expected = 'Could not compile the database probe'
        } else {
            Copy-Item -LiteralPath (Join-Path $eng 'SurveyApiDatabaseProbe.cs') -Destination $source -Force
            $expected = 'Synthetic schema deployment failed'
        }
        $encodedPath = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($probe))
        $child = @'
$ErrorActionPreference = 'Stop'
$probe = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('__PATH__'))
$env:EPI_SURVEY_TEST_API_KEY = 'existing-test-value'
$caught = $null
try { & $probe -KeepDatabase } catch { $caught = $_ }
if (-not $caught -or $caught.ToString() -notlike '*__EXPECTED__*') {
    throw "Unexpected test result: $caught"
}
if ($env:EPI_SURVEY_TEST_API_KEY -ne 'existing-test-value') {
    throw 'The previous environment value was not restored.'
}
Write-Output 'Expected failure and environment restoration verified.'
'@.Replace('__PATH__', $encodedPath).Replace('__EXPECTED__', $expected)
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($child))
        try {
            $ErrorActionPreference = 'Continue'
            $output = @(& $windowsPowerShell -NoProfile -EncodedCommand $encoded 2>&1)
            $exitCode = $LASTEXITCODE
        }
        finally { $ErrorActionPreference = 'Stop' }
        if ($exitCode -ne 0) {
            $output | ForEach-Object { Write-Output $_ }
            throw "$failure cleanup test failed ($exitCode)."
        }
        if ((Test-Path -LiteralPath $fixtureRoot) -and @(Get-ChildItem -LiteralPath $fixtureRoot -Force).Count) {
            throw "$failure failure left a fixture directory."
        }
        $instance = [regex]::Match(($output -join "`n"), 'EpiSurveyApiTest_[0-9a-f]{12}').Value
        if ($failure -eq 'deployment' -and -not $instance) { throw 'Deployment test did not create an instance.' }
        if ($instance -and @(& SqlLocalDB.exe info) -contains $instance) {
            throw "$failure failure left LocalDB instance $instance."
        }
        Write-Output "PASS: $failure failure cleans its fixture and instance and restores the environment"
    }
}
finally {
    if ($created -and (Test-Path -LiteralPath $root)) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
