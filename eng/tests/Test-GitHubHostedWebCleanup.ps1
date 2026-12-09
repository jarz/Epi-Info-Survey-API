[CmdletBinding()]
param(
    [ValidateRange(1024, 65535)]
    [int]$HttpsPort = 44500
)

$ErrorActionPreference = 'Stop'
$eng = Split-Path $PSScriptRoot -Parent
$wrapper = Join-Path $eng 'Invoke-GitHubHostedWebValidation.ps1'
$expected = 'Intentional hosted-runner cleanup test failure.'
$fixture = @{ Thumbprint = $null }
$failure = $null
try {
    & $wrapper -HttpsPort $HttpsPort -Validation {
        param($port)
        $binding = @(& netsh.exe http show sslcert "ipport=0.0.0.0:$port" 2>&1)
        if ($LASTEXITCODE -ne 0) { throw 'Synthetic HTTPS binding was not found.' }
        $match = [regex]::Match(($binding -join "`n"), 'Certificate Hash\s*:\s*([0-9a-fA-F]{40})')
        if (-not $match.Success) { throw 'Synthetic HTTPS binding has no certificate hash.' }
        $fixture.Thumbprint = $match.Groups[1].Value
        $certificate = Get-Item -LiteralPath "Cert:\LocalMachine\My\$($fixture.Thumbprint)"
        if (-not $certificate.HasPrivateKey) { throw 'Synthetic certificate has no private key.' }
        throw $expected
    }
}
catch { $failure = $_ }
if (-not $failure -or $failure.Exception.Message -ne $expected -or -not $fixture.Thumbprint) {
    throw "Hosted-runner cleanup test did not reach its intended failure: $failure"
}

$bindings = @(& netsh.exe http show sslcert 2>&1)
if ($LASTEXITCODE -ne 0 -or ($bindings -join "`n") -notmatch 'SSL Certificate bindings:') {
    throw 'Could not enumerate HTTPS bindings after the cleanup test.'
}
if (($bindings -join "`n") -match "(?m)^\s*(?:IP:port|Hostname:port)\s*:\s*.+:$HttpsPort\s*$") {
    throw "The synthetic HTTPS binding on port $HttpsPort remains after failure."
}
if (Test-Path -LiteralPath "Cert:\LocalMachine\My\$($fixture.Thumbprint)") {
    throw 'The synthetic certificate remains after failure.'
}
Write-Output 'PASS: intentional hosted-runner failure removes its HTTPS binding and certificate'
