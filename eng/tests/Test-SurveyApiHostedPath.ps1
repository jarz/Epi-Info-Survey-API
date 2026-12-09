[CmdletBinding()]
param(
    [ValidateRange(1024, 65535)]
    [int]$HttpsPort = 44300
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Run this test with Windows PowerShell.' }
$eng = Split-Path $PSScriptRoot -Parent
$workspace = Split-Path $eng -Parent
$repositoryRoot = Split-Path $workspace -Parent
$root = Join-Path $workspace ("scratch\Path " + [guid]::NewGuid().ToString('N').Substring(0, 12))
$testWorkspace = Join-Path $root 'Epi-Info-Survey-API'
$testEng = Join-Path $testWorkspace 'eng'
$bin = Join-Path $testWorkspace 'artifacts\bin\SurveyApi\Release'
$dac = Join-Path $testWorkspace 'artifacts\bin\Database\Release'
$api = Join-Path $root 'Epi-Info-Survey-API\Epi.Web.SurveyAPI'
$created = $false
$instance = $null
$server = $null
$database = $null
try {
    New-Item -ItemType Directory -Path $root | Out-Null
    $created = $true
    foreach ($directory in @($testEng, $bin, $dac, $api)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    foreach ($file in @('Invoke-SurveyApiDatabaseProbe.ps1', 'Invoke-SurveyApiHostedOAuthProbe.ps1', 'SurveyApiDatabaseProbe.cs')) {
        Copy-Item -LiteralPath (Join-Path $eng $file) -Destination $testEng
    }
    Copy-Item -Path (Join-Path $workspace 'artifacts\bin\SurveyApi\Release\*.dll') -Destination $bin
    $roslyn = Join-Path $bin '_PublishedWebsites\Epi.Web.SurveyAPI\bin\roslyn'
    New-Item -ItemType Directory -Path (Split-Path $roslyn -Parent) -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $workspace 'artifacts\bin\SurveyApi\Release\_PublishedWebsites\Epi.Web.SurveyAPI\bin\roslyn') -Destination $roslyn -Recurse
    Copy-Item -LiteralPath (Join-Path $workspace 'artifacts\bin\Database\Release\EpiInfo.Database.EIWeb.dacpac') -Destination $dac
    $apiSource = Join-Path $repositoryRoot 'Epi-Info-Survey-API\Epi.Web.SurveyAPI'
    foreach ($item in @('Global.asax', 'Web.config', 'Scripts', 'Content')) {
        Copy-Item -LiteralPath (Join-Path $apiSource $item) -Destination $api -Recurse
    }
    New-Item -ItemType Directory -Path (Join-Path $api 'App_Data') | Out-Null
    Copy-Item -LiteralPath (Join-Path $apiSource 'App_Data\XMLDocument.xml') -Destination (Join-Path $api 'App_Data')

    $binding = @(& netsh.exe http show sslcert "ipport=0.0.0.0:$HttpsPort" 2>&1)
    if ($LASTEXITCODE -ne 0) { throw 'The pre-existing HTTPS binding is unavailable.' }
    $thumb = [regex]::Match(($binding -join "`n"), 'Certificate Hash\s*:\s*([0-9a-fA-F]{40})').Groups[1].Value
    if (-not $thumb) { throw 'The HTTPS certificate thumbprint was not found.' }

    $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& $powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $testEng 'Invoke-SurveyApiDatabaseProbe.ps1') -KeepDatabase 2>&1)
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = 'Stop' }
    if ($code -ne 0) { $output; throw "Database fixture failed: $code" }
    $match = [regex]::Match(($output -join "`n"),
        'Synthetic database retained: (EpiSurveyApiSynthetic_([0-9a-f]{12})) on \(localdb\)\\(EpiSurveyApiTest_\2)')
    if (-not $match.Success) { throw 'Database fixture did not report its instance.' }
    $database = $match.Groups[1].Value
    $instance = $match.Groups[3].Value
    $server = "(localdb)\$instance"
    $config = Join-Path $testWorkspace "artifacts\tests\SurveyApiDatabase\$($match.Groups[2].Value)\SurveyApiDatabaseProbe.exe.config"

    try {
        $ErrorActionPreference = 'Continue'
        $hostOutput = @(& $powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $testEng 'Invoke-SurveyApiHostedOAuthProbe.ps1') -Server $server -Database $database -ProbeConfigPath $config -CertificateThumbprint $thumb -HttpsPort $HttpsPort 2>&1)
        $hostCode = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = 'Stop' }
    $hostOutput | ForEach-Object { Write-Output $_ }
    if ($hostCode -ne 0) { throw "Hosted path-with-spaces validation failed: $hostCode" }
    Write-Output 'PASS: Survey API hosted validation runs from a path containing spaces'
}
finally {
    try {
        if ($instance) {
            [System.Data.SqlClient.SqlConnection]::ClearAllPools()
            try {
                $connection = New-Object System.Data.SqlClient.SqlConnection "Data Source=$server;Initial Catalog=master;Integrated Security=True;Connect Timeout=10"
                try {
                    $connection.Open()
                    $command = $connection.CreateCommand()
                    $command.CommandText = "IF DB_ID(@name) IS NOT NULL BEGIN ALTER DATABASE [$database] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$database]; END"
                    [void]$command.Parameters.AddWithValue('@name', $database)
                    [void]$command.ExecuteNonQuery()
                }
                finally { $connection.Dispose() }
            }
            finally {
                try {
                    & SqlLocalDB.exe stop $instance
                    if ($LASTEXITCODE -ne 0) { throw 'Could not stop the test LocalDB instance.' }
                }
                finally {
                    & SqlLocalDB.exe delete $instance
                    if ($LASTEXITCODE -ne 0) { throw 'Could not delete the test LocalDB instance.' }
                }
            }
        }
    }
    finally {
        if ($created -and (Test-Path -LiteralPath $root)) {
            for ($attempt = 1; $attempt -le 15; $attempt++) {
                try {
                    Remove-Item -LiteralPath $root -Recurse -Force
                    break
                }
                catch [UnauthorizedAccessException], [IO.IOException] {
                    if ($attempt -eq 15) { throw }
                    Write-Warning "Retrying temporary fixture cleanup after a file access error (attempt $attempt): $($_.Exception.Message)"
                    Start-Sleep -Seconds 1
                }
            }
        }
    }
}
