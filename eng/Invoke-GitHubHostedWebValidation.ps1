[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [scriptblock]$Validation,

    [ValidateRange(1024, 65535)]
    [int]$HttpsPort = 44500
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop' -or
    $env:GITHUB_ACTIONS -ne 'true' -or
    $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:RUNNER_OS -ne 'Windows') {
    throw 'This certificate setup is restricted to GitHub-hosted Windows runners using Windows PowerShell.'
}

$listeners = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
if (@($listeners | Where-Object Port -eq $HttpsPort).Count) {
    throw "HTTPS port $HttpsPort is already listening."
}
$bindings = @(& netsh.exe http show sslcert 2>&1)
if ($LASTEXITCODE -ne 0 -or ($bindings -join "`n") -notmatch 'SSL Certificate bindings:') {
    throw 'Could not enumerate HTTP.sys certificate bindings.'
}
if (($bindings -join "`n") -match "(?m)^\s*(?:IP:port|Hostname:port)\s*:\s*.+:$HttpsPort\s*$") {
    throw "An HTTP.sys certificate binding already exists on port $HttpsPort."
}

$certificate = $null
$bindingCreated = $false
$applicationId = [guid]::NewGuid().ToString()
$address = "0.0.0.0:$HttpsPort"
try {
    $certificate = New-SelfSignedCertificate -DnsName 'localhost' -CertStoreLocation 'Cert:\LocalMachine\My' `
        -KeyExportPolicy NonExportable -NotAfter (Get-Date).AddDays(1)
    if (-not $certificate -or $certificate.Thumbprint -notmatch '^[0-9A-Fa-f]{40}$') {
        throw 'Creating the synthetic localhost certificate failed.'
    }
    $result = @(& netsh.exe http add sslcert "ipport=$address" "certhash=$($certificate.Thumbprint)" `
        "appid={$applicationId}" 'certstorename=MY' 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "Could not create the synthetic HTTPS binding: $($result -join ' ')" }
    $bindingCreated = $true
    Write-Output "Created synthetic HTTPS binding on port $HttpsPort."

    $global:LASTEXITCODE = 0
    & $Validation $HttpsPort
    $validationSucceeded = $?
    $validationExitCode = $global:LASTEXITCODE
    if (-not $validationSucceeded -or $validationExitCode -ne 0) {
        throw "Hosted web validation failed (native exit code $validationExitCode)."
    }
}
finally {
    try {
        if ($bindingCreated) {
            $current = @(& netsh.exe http show sslcert "ipport=$address" 2>&1)
            $text = $current -join "`n"
            $hash = [regex]::Match($text, '(?im)^\s*Certificate Hash\s*:\s*([0-9a-f]{40})\s*$')
            $app = [regex]::Match($text, '(?im)^\s*Application ID\s*:\s*\{([0-9a-f-]{36})\}\s*$')
            if ($LASTEXITCODE -ne 0 -or -not $hash.Success -or -not $app.Success -or
                $hash.Groups[1].Value -ne $certificate.Thumbprint -or $app.Groups[1].Value -ne $applicationId) {
                throw "Refusing to remove an HTTPS binding on port $HttpsPort that is not owned by this run."
            }
            $result = @(& netsh.exe http delete sslcert "ipport=$address" 2>&1)
            if ($LASTEXITCODE -ne 0) { throw "Could not remove the synthetic HTTPS binding: $($result -join ' ')" }
            Write-Output "Removed synthetic HTTPS binding on port $HttpsPort."
        }
    }
    finally {
        if ($certificate) {
            Remove-Item -LiteralPath "Cert:\LocalMachine\My\$($certificate.Thumbprint)" -DeleteKey
            Write-Output 'Removed synthetic localhost certificate and private key.'
        }
    }
}
