[CmdletBinding()]
param(
    [string]$DotNet = 'dotnet.exe',
    [string]$HostDll
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion -lt [version]'7.4') {
    throw 'PowerShell 7.4 or later is required.'
}
$workspace = Split-Path $PSScriptRoot -Parent
$product = Join-Path (Split-Path $workspace -Parent) 'Epi-Info-Survey-API'
$dotnetCommand = Get-Command $DotNet -ErrorAction Stop
$dotnetPath = $dotnetCommand.Source
$windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not $PSBoundParameters.ContainsKey('HostDll')) {
    $HostDll = Join-Path $product 'modern\Epi.Web.SurveyAPI.Modern\bin\Release\net10.0\Epi.Web.SurveyAPI.Modern.dll'
}
if (-not [IO.Path]::IsPathFullyQualified($HostDll)) {
    throw 'HostDll must be an absolute path.'
}
if (-not (Test-Path -LiteralPath $hostDll -PathType Leaf)) {
    throw "Build the modern Survey API host in Release first: $hostDll"
}

$output = @(& $windowsPowerShell -NoProfile -NonInteractive -File (Join-Path $PSScriptRoot 'Invoke-SurveyApiDatabaseProbe.ps1') -KeepDatabase)
if ($LASTEXITCODE -ne 0) { throw "Synthetic database fixture failed: $($output -join "`n")" }
$match = [regex]::Match(($output -join "`n"), '(?m)^Synthetic database retained: (EpiSurveyApiSynthetic_([0-9a-f]{12})) on \(localdb\)\\(EpiSurveyApiTest_\2)\s*$')
if (-not $match.Success) { throw 'Synthetic fixture details were not returned.' }
$database = $match.Groups[1].Value
$id = $match.Groups[2].Value
$instance = $match.Groups[3].Value
$fixture = Join-Path $workspace "artifacts\tests\SurveyApiDatabase\$id"
$config = Join-Path $fixture 'SurveyApiDatabaseProbe.exe.config'
$pfx = Join-Path $fixture 'synthetic-host.pfx'
$process = $null
$rsa = $null
$certificate = $null
$previousKey = [Environment]::GetEnvironmentVariable('EPI_SURVEY_TEST_API_KEY', 'Process')
try {
    [xml]$settings = Get-Content -LiteralPath $config -Raw
    $key = ($settings.configuration.appSettings.add | Where-Object key -eq 'SurveyApiSharedKey').value
    if ($key -notmatch '^[0-9a-fA-F]{64}$') { throw 'Synthetic API key is invalid.' }
    $env:EPI_SURVEY_TEST_API_KEY = $key
    $connectionString = "Data Source=(localdb)\$instance;Initial Catalog=$database;Integrated Security=True"
    $connection = [System.Data.SqlClient.SqlConnection]::new($connectionString)
    try {
        $connection.Open()
        $command = $connection.CreateCommand()
        $command.CommandText = 'SELECT TOP (1) SurveyId FROM dbo.SurveyResponse'
        $survey = ([guid]$command.ExecuteScalar()).ToString()
    } finally { $connection.Dispose() }

    $rsa = [System.Security.Cryptography.RSA]::Create(2048)
    $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
        'CN=localhost', $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256,
        [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $certificate = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddMinutes(-1), [DateTimeOffset]::UtcNow.AddHours(1))
    $password = [guid]::NewGuid().ToString()
    [IO.File]::WriteAllBytes($pfx, $certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx, $password))
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    $childEnvironment = @{
        DOTNET_ROOT = Split-Path $dotnetPath
        ModernPostEnabled = 'true'
        LegacyDestination = 'https://localhost:44300/'
        LegacyConfigPath = $config
        ASPNETCORE_URLS = "https://127.0.0.1:$port"
        ASPNETCORE_Kestrel__Certificates__Default__Path = $pfx
        ASPNETCORE_Kestrel__Certificates__Default__Password = $password
    }
    $process = Start-Process -FilePath $dotnetPath -ArgumentList @("`"$hostDll`"") -PassThru -Environment $childEnvironment `
        -RedirectStandardOutput (Join-Path $fixture 'modern.stdout') -RedirectStandardError (Join-Path $fixture 'modern.stderr')
    $base = "https://127.0.0.1:$port"
    function Wait-Modern($hostProcess, [string]$outputLog, [string]$errorLog) {
        for ($i = 0; $i -lt 50; $i++) {
            if ($hostProcess.HasExited) {
                throw "Modern host exited: $(Get-Content -LiteralPath $outputLog -Raw) $(Get-Content -LiteralPath $errorLog -Raw)"
            }
            try {
                $response = Invoke-WebRequest "$base/api/SurveyResponse" -Method Post -Body '{}' -ContentType 'application/json' -Headers @{ Accept = 'application/json' } `
                    -SkipCertificateCheck -SkipHttpErrorCheck -TimeoutSec 2
                if ([int]$response.StatusCode -eq 401) { return }
            } catch [System.Net.Http.HttpRequestException] { Start-Sleep -Milliseconds 200 }
              catch [System.Threading.Tasks.TaskCanceledException] { Start-Sleep -Milliseconds 200 }
        }
        throw "Modern host did not become ready: $(Get-Content -LiteralPath $outputLog -Raw) $(Get-Content -LiteralPath $errorLog -Raw)"
    }
    Wait-Modern $process (Join-Path $fixture 'modern.stdout') (Join-Path $fixture 'modern.stderr')

    function Send-Modern([string]$body, [string]$apiKey, [string]$surveyId) {
        $headers = @{ Accept = 'application/json' }
        if ($apiKey) { $headers['X-Epi-Info-API-Key'] = $apiKey }
        if ($surveyId) { $headers['SurveyId'] = $surveyId }
        Invoke-WebRequest "$base/api/SurveyResponse" -Method Post -Headers $headers -Body $body -ContentType 'application/json' `
            -SkipCertificateCheck -SkipHttpErrorCheck
    }
    function Send-Legacy([string]$body, [string]$keyMode, [string]$surveyId) {
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($body))
        $value = if ($surveyId) { $surveyId } else { '-' }
        $line = & (Join-Path $fixture 'SurveyApiDatabaseProbe.exe') '--post-contract' $value $encoded $keyMode
        if ($LASTEXITCODE -ne 0) { throw "Legacy contract probe failed: $line" }
        $parts = $line.Split('|')
        if ($parts.Length -ne 3) { throw "Invalid legacy contract output: $line" }
        return [pscustomobject]@{
            Status = [int]$parts[0]
            Body = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[1]))
            Location = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[2]))
        }
    }
    $wrongKey = $(if ($key[0] -eq '0') { '1' } else { '0' }) + $key.Substring(1)
    foreach ($case in @(
        @{ Name='missing key'; Body='{}'; Mode='missing'; Key=''; Survey=$survey },
        @{ Name='wrong key'; Body='{}'; Mode='wrong'; Key=$wrongKey; Survey=$survey },
        @{ Name='missing survey'; Body='{}'; Mode='valid'; Key=$key; Survey='' },
        @{ Name='invalid survey'; Body='{}'; Mode='valid'; Key=$key; Survey='not-a-guid' },
        @{ Name='unknown survey'; Body='{}'; Mode='valid'; Key=$key; Survey=[guid]::NewGuid().ToString() },
        @{ Name='missing response ID'; Body='{"Question1":"x"}'; Mode='valid'; Key=$key; Survey=$survey },
        @{ Name='null response ID'; Body='{"responseid":null}'; Mode='valid'; Key=$key; Survey=$survey },
        @{ Name='array body'; Body='[]'; Mode='valid'; Key=$key; Survey=$survey },
        @{ Name='nested answer'; Body='{"responseid":{} }'; Mode='valid'; Key=$key; Survey=$survey },
        @{ Name='malformed JSON'; Body='{"responseid":'; Mode='valid'; Key=$key; Survey=$survey },
        @{ Name='invalid response ID'; Body='{"responseid":"not-a-guid"}'; Mode='valid'; Key=$key; Survey=$survey }
    )) {
        $legacy = Send-Legacy $case.Body $case.Mode $case.Survey
        $modern = Send-Modern $case.Body $case.Key $case.Survey
        if ($modern.StatusCode -ne $legacy.Status -or $modern.Content -ne $legacy.Body) {
            throw "$($case.Name): modern $($modern.StatusCode) $($modern.Content); legacy $($legacy.Status) $($legacy.Body)"
        }
    }
    Write-Output 'PASS: hosted POST error contracts match legacy Web API'

    $utf8 = [Text.UTF8Encoding]::new($true)
    $utf16 = [Text.UnicodeEncoding]::new($false, $true)
    $utf16be = [Text.UnicodeEncoding]::new($true, $true)
    $utf32 = [Text.UTF32Encoding]::new($false, $true)
    $answer = '{"Question1":"x"}'
    foreach ($case in @(
        @{ Name='UTF-8 BOM with charset'; Body=($utf8.GetPreamble() + $utf8.GetBytes($answer)); Charset='utf-8' },
        @{ Name='UTF-8 BOM without charset'; Body=($utf8.GetPreamble() + $utf8.GetBytes($answer)); Charset='-' },
        @{ Name='UTF-16 BOM without charset'; Body=($utf16.GetPreamble() + $utf16.GetBytes($answer)); Charset='-' },
        @{ Name='UTF-16 big-endian BOM without charset'; Body=($utf16be.GetPreamble() + $utf16be.GetBytes($answer)); Charset='-' },
        @{ Name='UTF-32 BOM without charset'; Body=($utf32.GetPreamble() + $utf32.GetBytes($answer)); Charset='-' }
    )) {
        $encoded = [Convert]::ToBase64String([byte[]]$case.Body)
        $line = & (Join-Path $fixture 'SurveyApiDatabaseProbe.exe') '--post-contract-bytes' $survey $encoded 'valid' $case.Charset
        if ($LASTEXITCODE -ne 0) { throw "Legacy byte contract probe failed: $line" }
        $parts = $line.Split('|')
        if ($parts.Length -ne 3) { throw "Invalid legacy byte contract output: $line" }
        $legacyStatus = [int]$parts[0]
        $legacyBody = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[1]))
        $contentType = if ($case.Charset -eq '-') { 'application/json' } else { "application/json; charset=$($case.Charset)" }
        $modern = Invoke-WebRequest "$base/api/SurveyResponse" -Method Post -Headers @{
            Accept = 'application/json'; 'X-Epi-Info-API-Key' = $key; SurveyId = $survey
        } -Body ([byte[]]$case.Body) -ContentType $contentType -SkipCertificateCheck -SkipHttpErrorCheck
        if ($modern.StatusCode -ne $legacyStatus -or $modern.Content -ne $legacyBody) {
            throw "$($case.Name): modern $($modern.StatusCode) $($modern.Content); legacy $legacyStatus $legacyBody"
        }
    }
    Write-Output 'PASS: hosted POST byte-order-mark contracts match legacy Web API'

    $unicodeAnswer = "caf$([char]0x00e9) $([char]0x6771) $([char]::ConvertFromUtf32(0x1f30d))`nsecond line"
    $unicodeBody = [ordered]@{ responseid='%ID%'; Question1=$unicodeAnswer } | ConvertTo-Json -Compress
    foreach ($case in @(
        @{ Name='basic answer'; Body='{"responseid":"%ID%","Question1":"modern hosted answer"}'; Expected='modern hosted answer' },
        @{ Name='Unicode and escaped controls'; Body=$unicodeBody; Expected=$unicodeAnswer },
        @{ Name='case-insensitive ID alias and numeric answer'; Body='{"ID":"%ID%","Question1":42}'; Expected='42' }
    )) {
        $legacyId = [guid]::NewGuid().ToString()
        $modernId = [guid]::NewGuid().ToString()
        $legacy = Send-Legacy ($case.Body.Replace('%ID%', $legacyId)) 'valid' $survey
        $modern = Send-Modern ($case.Body.Replace('%ID%', $modernId)) $key $survey
        $legacyJson = $legacy.Body | ConvertFrom-Json
        $modernJson = $modern.Content | ConvertFrom-Json
        if ($legacy.Status -ne 201 -or $modern.StatusCode -ne $legacy.Status -or
            $modernJson.Status -ne 'Success' -or $legacyJson.Status -ne $modernJson.Status -or $legacyJson.SurveyResponseID -ne $legacyId -or
            $modernJson.SurveyResponseID -ne $modernId -or
            $legacy.Location -ne "/api/SurveyResponse/$legacyId" -or
            ([uri]$modern.Headers.Location[0]).AbsolutePath -ne "/api/SurveyResponse/$modernId" -or
            $legacyJson.SurveyResponsePassCode.Length -ne $modernJson.SurveyResponsePassCode.Length -or
            (($legacyJson.PSObject.Properties.Name | Sort-Object) -join ',') -ne (($modernJson.PSObject.Properties.Name | Sort-Object) -join ',')) {
            throw "$($case.Name): modern $($modern.StatusCode), legacy $($legacy.Status)"
        }
        $connection = [System.Data.SqlClient.SqlConnection]::new($connectionString)
        try {
            $connection.Open()
            $command = $connection.CreateCommand()
            $command.CommandText = 'SELECT ResponseId, SurveyId, ResponseXML, StatusId, RecordSourceId FROM dbo.SurveyResponse WHERE ResponseId IN (@modern, @legacy)'
            [void]$command.Parameters.AddWithValue('@modern', [guid]$modernId)
            [void]$command.Parameters.AddWithValue('@legacy', [guid]$legacyId)
            $reader = $command.ExecuteReader()
            $rows = @{}
            try {
                while ($reader.Read()) {
                    $rows[$reader.GetGuid(0).ToString()] = [pscustomobject]@{
                        Survey = $reader.GetGuid(1).ToString()
                        Xml = $reader.GetString(2)
                        Status = $reader.GetInt32(3)
                        Source = $reader.GetInt32(4)
                    }
                }
            } finally { $reader.Dispose() }
            $legacyRow = $rows[$legacyId]
            $modernRow = $rows[$modernId]
            if (-not $legacyRow -or -not $modernRow -or $modernRow.Survey -ne $survey -or $legacyRow.Survey -ne $survey -or
                $legacyRow.Xml.Replace($legacyId, 'RESPONSE_ID') -ne $modernRow.Xml.Replace($modernId, 'RESPONSE_ID') -or
                $legacyRow.Status -ne $modernRow.Status -or $legacyRow.Source -ne $modernRow.Source) {
                throw "$($case.Name): modern and legacy database mutations differ."
            }
            $answerNode = ([xml]$modernRow.Xml).SelectSingleNode("//ResponseDetail[@QuestionName='Question1']")
            if (-not $answerNode -or $answerNode.InnerText -cne $case.Expected) {
                throw "$($case.Name): stored answer does not match the submitted value."
            }
        } finally { $connection.Dispose() }
    }
    Write-Output 'PASS: hosted POST success contracts and database mutations match legacy'

    Stop-Process -Id $process.Id
    $process.WaitForExit()
    $childEnvironment.LegacyConfigPath = Join-Path $fixture 'SurveyApiUnavailableProbe.exe.config'
    $process = Start-Process -FilePath $dotnetPath -ArgumentList @("`"$hostDll`"") -PassThru -Environment $childEnvironment `
        -RedirectStandardOutput (Join-Path $fixture 'unavailable.stdout') -RedirectStandardError (Join-Path $fixture 'unavailable.stderr')
    Wait-Modern $process (Join-Path $fixture 'unavailable.stdout') (Join-Path $fixture 'unavailable.stderr')
    $unavailable = Send-Modern '{"responseid":"00000000-0000-0000-0000-000000000001"}' $key $survey
    if ($unavailable.StatusCode -ne 500) {
        throw "Unavailable database returned $($unavailable.StatusCode), not HTTP 500."
    }
    Write-Output 'PASS: hosted POST surfaces an unavailable database as HTTP 500'
}
finally {
    try {
        if ($process -and -not $process.HasExited) { Stop-Process -Id $process.Id; $process.WaitForExit() }
    }
    finally {
        if ($certificate) { $certificate.Dispose() }
        if ($rsa) { $rsa.Dispose() }
        [Environment]::SetEnvironmentVariable('EPI_SURVEY_TEST_API_KEY', $previousKey, 'Process')
        [System.Data.SqlClient.SqlConnection]::ClearAllPools()
        try {
            $master = [System.Data.SqlClient.SqlConnection]::new("Data Source=(localdb)\$instance;Initial Catalog=master;Integrated Security=True")
            try { $master.Open(); $command = $master.CreateCommand(); $command.CommandText = "DROP DATABASE [$database]"; [void]$command.ExecuteNonQuery() }
            finally { $master.Dispose() }
        }
        finally {
            try {
                & SqlLocalDB.exe stop $instance
                if ($LASTEXITCODE -ne 0) { throw "Could not stop $instance." }
            }
            finally {
                try {
                    & SqlLocalDB.exe delete $instance
                    if ($LASTEXITCODE -ne 0) { throw "Could not delete $instance." }
                }
                finally {
                    if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
                }
            }
        }
    }
}
