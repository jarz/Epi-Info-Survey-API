[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Run this test with Windows PowerShell.' }
$eng = Split-Path $PSScriptRoot -Parent
$wrapper = Join-Path $eng 'Invoke-GitHubHostedWebValidation.ps1'
$names = @('GITHUB_ACTIONS', 'RUNNER_ENVIRONMENT', 'RUNNER_OS')
$previous = @{}
$previousState = Microsoft.PowerShell.Utility\Get-Variable -Name epiHostedSimulation -Scope Global -ErrorAction SilentlyContinue
foreach ($name in $names) { $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }

function Invoke-Simulations {
    $global:epiHostedSimulation = @{
        Created = 0; Removed = 0; Added = 0; Deleted = 0
        Existing = $false; Mismatch = $false; AddFailure = $false; Validation = 0; CertPresent = $false
    }
    function New-SelfSignedCertificate {
        param($DnsName, $CertStoreLocation, $KeyExportPolicy, $NotAfter)
        $global:epiHostedSimulation.Created++
        $global:epiHostedSimulation.CertPresent = $true
        return [pscustomobject]@{ Thumbprint = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' }
    }
    function Remove-Item {
        param($LiteralPath, [switch]$DeleteKey)
        if ($LiteralPath -ne 'Cert:\LocalMachine\My\AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' -or -not $DeleteKey) {
            throw 'Unexpected certificate cleanup.'
        }
        $global:epiHostedSimulation.Removed++
        $global:epiHostedSimulation.CertPresent = $false
    }
    function Get-Item {
        param($LiteralPath)
        if ($LiteralPath -ne 'Cert:\LocalMachine\My\AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' -or
            -not $global:epiHostedSimulation.CertPresent) {
            throw 'Unexpected certificate lookup.'
        }
        return [pscustomobject]@{ HasPrivateKey = $true }
    }
    function Test-Path {
        param($LiteralPath)
        if ($LiteralPath -ne 'Cert:\LocalMachine\My\AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA') {
            throw 'Unexpected certificate path check.'
        }
        return $global:epiHostedSimulation.CertPresent
    }
    function netsh.exe {
        $global:LASTEXITCODE = 0
        $command = $args -join ' '
        if ($command -eq 'http show sslcert') {
            Write-Output 'SSL Certificate bindings:'
            if ($global:epiHostedSimulation.Existing) { Write-Output "    IP:port : 0.0.0.0:$port" }
        } elseif ($command -like 'http add sslcert*') {
            $global:epiHostedSimulation.Added++
            if ($global:epiHostedSimulation.AddFailure) {
                $global:LASTEXITCODE = 1
                Write-Output 'Simulated binding failure.'
                return
            }
            $app = $args | Where-Object { $_ -like 'appid=*' }
            $global:epiHostedSimulation.AppId = $app.Substring(7).TrimEnd('}')
        } elseif ($command -like 'http show sslcert ipport=*') {
            $hash = if ($global:epiHostedSimulation.Mismatch) { 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB' } else { 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' }
            Write-Output "Certificate Hash : $hash"
            Write-Output "Application ID : {$($global:epiHostedSimulation.AppId)}"
        } elseif ($command -like 'http delete sslcert*') {
            $global:epiHostedSimulation.Deleted++
        } else {
            throw "Unexpected netsh command: $command"
        }
    }
    foreach ($name in @('New-SelfSignedCertificate', 'Remove-Item', 'Get-Item', 'Test-Path', 'netsh.exe')) {
        if (-not (Get-Command $name -CommandType Function -ErrorAction SilentlyContinue)) {
            throw "Safety mock is unavailable: $name"
        }
    }

    $listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback), 0
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $listener.Stop()
    $env:GITHUB_ACTIONS = 'false'
    $failure = $null
    try { & $wrapper -HttpsPort $port -Validation {} } catch { $failure = $_ }
    if (-not $failure -or $failure.ToString() -notmatch 'restricted to GitHub-hosted' -or $global:epiHostedSimulation.Created) {
        throw 'The shared-machine guard did not reject execution.'
    }
    $env:GITHUB_ACTIONS = 'true'
    $env:RUNNER_ENVIRONMENT = 'github-hosted'
    $env:RUNNER_OS = 'Windows'

    $listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback), $port
    $listener.Start()
    $failure = $null
    try { & $wrapper -HttpsPort $port -Validation {} } catch { $failure = $_ }
    finally { $listener.Stop() }
    if (-not $failure -or $failure.ToString() -notmatch 'already listening' -or $global:epiHostedSimulation.Created) {
        throw 'An occupied port was not rejected before certificate creation.'
    }

    & $wrapper -HttpsPort $port -Validation { param($boundPort) if ($boundPort -ne $port) { throw 'Wrong port.' }; $global:epiHostedSimulation.Validation++ }
    if ($global:epiHostedSimulation.Created -ne 1 -or $global:epiHostedSimulation.Added -ne 1 -or
        $global:epiHostedSimulation.Deleted -ne 1 -or $global:epiHostedSimulation.Removed -ne 1 -or $global:epiHostedSimulation.Validation -ne 1) {
        throw 'Successful validation did not clean up its owned resources.'
    }
    Write-Output 'PASS: shared-machine guard and successful owned-resource cleanup'

    $failure = $null
    try { & $wrapper -HttpsPort $port -Validation { throw 'Synthetic validation failure.' } } catch { $failure = $_ }
    if (-not $failure -or $failure.ToString() -notmatch 'Synthetic validation failure' -or
        $global:epiHostedSimulation.Deleted -ne 2 -or $global:epiHostedSimulation.Removed -ne 2) {
        throw 'Validation failure did not propagate and clean up its owned resources.'
    }
    Write-Output 'PASS: validation failure propagates and cleans up'

    $failure = $null
    try { & $wrapper -HttpsPort $port -Validation { & $env:ComSpec /c 'exit 23' } } catch { $failure = $_ }
    if (-not $failure -or $failure.ToString() -notmatch 'Hosted web validation failed' -or
        $global:epiHostedSimulation.Deleted -ne 3 -or $global:epiHostedSimulation.Removed -ne 3) {
        throw 'A failed native validation command did not fail and clean up.'
    }
    Write-Output 'PASS: failed native validation command fails and cleans up'

    $global:epiHostedSimulation.Existing = $true
    $failure = $null
    try { & $wrapper -HttpsPort $port -Validation {} } catch { $failure = $_ }
    if (-not $failure -or $failure.ToString() -notmatch 'binding already exists' -or $global:epiHostedSimulation.Created -ne 3) {
        throw 'Existing binding was not rejected before certificate creation.'
    }
    $global:epiHostedSimulation.Existing = $false
    $global:epiHostedSimulation.Mismatch = $true
    $failure = $null
    try { & $wrapper -HttpsPort $port -Validation {} } catch { $failure = $_ }
    if (-not $failure -or $failure.ToString() -notmatch 'not owned by this run' -or
        $global:epiHostedSimulation.Deleted -ne 3 -or $global:epiHostedSimulation.Removed -ne 4) {
        throw 'Changed binding was not preserved during cleanup.'
    }
    Write-Output 'PASS: conflicting and changed bindings are never deleted'

    $global:epiHostedSimulation.Mismatch = $false
    $global:epiHostedSimulation.AddFailure = $true
    $failure = $null
    try { & $wrapper -HttpsPort $port -Validation {} } catch { $failure = $_ }
    if (-not $failure -or $failure.ToString() -notmatch 'Could not create the synthetic HTTPS binding' -or
        $global:epiHostedSimulation.Deleted -ne 3 -or $global:epiHostedSimulation.Removed -ne 5) {
        throw 'Binding creation failure did not preserve existing bindings and remove the certificate.'
    }
    Write-Output 'PASS: binding creation failure cleans its certificate without deleting a binding'

    $global:epiHostedSimulation.AddFailure = $false
    & (Join-Path $PSScriptRoot 'Test-GitHubHostedWebCleanup.ps1') -HttpsPort $port
    if ($global:epiHostedSimulation.Deleted -ne 4 -or $global:epiHostedSimulation.Removed -ne 6) {
        throw 'Hosted-runner cleanup check did not exercise the certificate lifecycle.'
    }
    Write-Output 'PASS: hosted-runner failure cleanup check is wired correctly'
}

try { Invoke-Simulations }
finally {
    foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process') }
    if ($previousState) {
        Microsoft.PowerShell.Utility\Set-Variable -Name epiHostedSimulation -Scope Global -Value $previousState.Value
    } else {
        Microsoft.PowerShell.Utility\Remove-Variable -Name epiHostedSimulation -Scope Global -ErrorAction SilentlyContinue
    }
}
