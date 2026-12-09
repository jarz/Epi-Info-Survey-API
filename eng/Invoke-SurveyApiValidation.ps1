[CmdletBinding()]
param(
    [switch]$SkipBuild,

    [switch]$IncludeBrowserSmoke,

    [switch]$IncludeModernProxySmoke,

    [ValidateRange(1024, 65535)]
    [int]$HttpsPort = 44300
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') {
    throw 'Run this script with Windows PowerShell (powershell.exe), not PowerShell Core.'
}

$workspace = Split-Path $PSScriptRoot -Parent
$buildScript = Join-Path $PSScriptRoot 'Invoke-Build.ps1'
$testBaseline = Join-Path $PSScriptRoot 'Invoke-SurveyApiTestBaseline.ps1'
$databaseProbe = Join-Path $PSScriptRoot 'Invoke-SurveyApiDatabaseProbe.ps1'
$hostedProbe = Join-Path $PSScriptRoot 'Invoke-SurveyApiHostedOAuthProbe.ps1'
$windowsPowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$localDb = Get-Command SqlLocalDB.exe -ErrorAction SilentlyContinue
if (-not $localDb) { throw 'SQL Server LocalDB is required.' }
if (-not (Test-Path -LiteralPath $windowsPowerShell)) { throw 'Windows PowerShell was not found.' }

if (-not $SkipBuild) {
    & $buildScript -Repository @('SurveyApi', 'Database') -Configuration Release
}
& $testBaseline

$sslBinding = & netsh.exe http show sslcert "ipport=0.0.0.0:$HttpsPort" 2>&1
if ($LASTEXITCODE -ne 0) { throw "Could not read the existing HTTP.sys HTTPS binding on port $HttpsPort." }
$thumbprintMatch = [regex]::Match(($sslBinding -join "`n"), 'Certificate Hash\s*:\s*([0-9a-fA-F]{40})')
if (-not $thumbprintMatch.Success) {
    throw "No certificate hash was found on the existing HTTP.sys binding 0.0.0.0:$HttpsPort."
}
$thumbprint = $thumbprintMatch.Groups[1].Value.ToUpperInvariant()
$certificate = Get-ChildItem Cert:\LocalMachine\My, Cert:\CurrentUser\My -ErrorAction SilentlyContinue |
    Where-Object Thumbprint -eq $thumbprint |
    Select-Object -First 1
if (-not $certificate) {
    throw "The certificate bound to HTTPS port $HttpsPort is not available in the LocalMachine\My or CurrentUser\My store."
}

$databaseOutput = @()
$instance = $null
$database = $null
$server = $null
$fixtureDirectory = $null
$completed = $false

try {
    $databaseOutput = @(& $windowsPowerShell -NoLogo -NoProfile -ExecutionPolicy Bypass -File $databaseProbe -KeepDatabase 2>&1)
    if ($LASTEXITCODE -ne 0) {
        $databaseOutput | ForEach-Object { Write-Output $_ }
        throw "Survey API database probe failed with exit code $LASTEXITCODE."
    }
    $databaseOutput | ForEach-Object { Write-Output $_ }

    $instanceMatch = [regex]::Match(
        ($databaseOutput -join "`n"),
        '(?m)^Synthetic database retained: (EpiSurveyApiSynthetic_([0-9a-fA-F]{12})) on \((localdb)\)\\(EpiSurveyApiTest_\2)\s*$'
    )
    $configMatch = [regex]::Match(
        ($databaseOutput -join "`n"),
        '(?m)^Synthetic probe configuration and deployment log: (.+?)\s*$'
    )
    if (-not $instanceMatch.Success -or -not $configMatch.Success) {
        throw 'Database probe did not report the expected isolated database and configuration paths.'
    }

    $database = $instanceMatch.Groups[1].Value
    $instance = $instanceMatch.Groups[4].Value
    $server = "(localdb)\$instance"
    $reportedFixtureDirectory = $configMatch.Groups[1].Value
    $testId = $instanceMatch.Groups[2].Value
    $expectedFixtureDirectory = Join-Path $workspace "artifacts\tests\SurveyApiDatabase\$testId"
    if (-not [string]::Equals(
        [IO.Path]::GetFullPath($reportedFixtureDirectory),
        [IO.Path]::GetFullPath($expectedFixtureDirectory),
        [StringComparison]::OrdinalIgnoreCase
    )) {
        throw 'Database probe returned a configuration path outside its expected test-artifact directory.'
    }
    $fixtureDirectory = $expectedFixtureDirectory

    & $hostedProbe `
        -Server $server `
        -Database $database `
        -ProbeConfigPath (Join-Path $fixtureDirectory 'SurveyApiDatabaseProbe.exe.config') `
        -CertificateThumbprint $thumbprint `
        -HttpsPort $HttpsPort `
        -IncludeBrowserSmoke:$IncludeBrowserSmoke `
        -IncludeModernProxySmoke:$IncludeModernProxySmoke
    $completed = $true
}
finally {
    if ($instance) {
        [System.Data.SqlClient.SqlConnection]::ClearAllPools()
        try {
            $masterConnection = New-Object System.Data.SqlClient.SqlConnection "Data Source=$server;Initial Catalog=master;Integrated Security=True;Connect Timeout=10"
            try {
                $masterConnection.Open()
                $command = $masterConnection.CreateCommand()
                $command.CommandText = @'
IF DB_ID(@database) IS NOT NULL
BEGIN
    DECLARE @sql nvarchar(max) =
        N'ALTER DATABASE ' + QUOTENAME(@database) +
        N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE ' +
        QUOTENAME(@database) + N';';
    EXEC sys.sp_executesql @sql;
END
'@
                [void]$command.Parameters.AddWithValue('@database', $database)
                [void]$command.ExecuteNonQuery()
            }
            finally {
                $masterConnection.Dispose()
            }
        }
        finally {
            try {
                & $localDb.Source stop $instance
                if ($LASTEXITCODE -ne 0) { throw "Could not stop the isolated LocalDB instance $instance." }
            }
            finally {
                try {
                    & $localDb.Source delete $instance
                    if ($LASTEXITCODE -ne 0) { throw "Could not delete the isolated LocalDB instance $instance." }
                }
                finally {
                    if ($fixtureDirectory -and (Test-Path -LiteralPath $fixtureDirectory)) {
                        Remove-Item -LiteralPath $fixtureDirectory -Recurse -Force
                        Write-Output "Removed generated fixture $fixtureDirectory."
                    }
                }
            }
        }
        Write-Output "Removed isolated database and LocalDB instance $instance."
    }
}

if (-not $completed) { throw 'Survey API validation did not complete successfully.' }
if ($IncludeBrowserSmoke) { Write-Output 'Survey API browser smoke passed.' }
if ($IncludeModernProxySmoke) { Write-Output 'Modern-to-legacy proxy smoke passed.' }
if ($SkipBuild) {
    Write-Output 'Survey API unit tests, database probe, hosted submission, and OAuth validation passed; build skipped.'
} else {
    Write-Output 'Survey API build, unit tests, database probe, hosted submission, and OAuth validation passed.'
}
