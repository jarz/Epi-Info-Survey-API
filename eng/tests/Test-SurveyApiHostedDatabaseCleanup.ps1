[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('SurveyApi')]
    [string]$Product,

    [ValidateRange(1024, 65535)]
    [int]$HttpsPort = 44300
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Run this test with Windows PowerShell.' }
$eng = Split-Path $PSScriptRoot -Parent
$workspace = Split-Path $eng -Parent
$localDb = Get-Command SqlLocalDB.exe -ErrorAction Stop
$expected = 'Synthetic failure after dropping the test database.'

function Test-CleanupAfterDatabaseError {
    $state = @{ Instance = $null; Calls = 0 }

    function New-Object {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory, Position = 0)][string]$TypeName,
            [Parameter(Position = 1)][object[]]$ArgumentList
        )

        if ($TypeName -eq 'System.Data.SqlClient.SqlConnection' -and $ArgumentList.Count -eq 1 -and
            $ArgumentList[0] -match '^Data Source=\(localdb\)\\(EpiSurveyApiTest_[0-9a-f]{12});Initial Catalog=master;Integrated Security=True;Connect Timeout=10$') {
            $state.Instance = $Matches[1]
            $state.Calls++
            $real = Microsoft.PowerShell.Utility\New-Object @PSBoundParameters
            $connection = [pscustomobject]@{ Real = $real }
            $connection | Add-Member ScriptMethod Open { $this.Real.Open() }
            $connection | Add-Member ScriptMethod Dispose { $this.Real.Dispose() }
            $connection | Add-Member ScriptMethod CreateCommand {
                $realCommand = $this.Real.CreateCommand()
                $command = [pscustomobject]@{
                    Real = $realCommand
                    Parameters = $realCommand.Parameters
                    CommandText = ''
                }
                $command | Add-Member ScriptMethod ExecuteNonQuery {
                    $this.Real.CommandText = $this.CommandText
                    [void]$this.Real.ExecuteNonQuery()
                    throw 'Synthetic failure after dropping the test database.'
                }
                return $command
            }
            return $connection
        }
        Microsoft.PowerShell.Utility\New-Object @PSBoundParameters
    }

    $failure = $null
    try {
        & (Join-Path $eng 'Invoke-SurveyApiValidation.ps1') -SkipBuild -HttpsPort $HttpsPort
    }
    catch { $failure = $_ }
    if (-not $failure -or $failure.Exception.Message -notlike "*$expected*" -or $state.Calls -ne 1) {
        throw "The $Product cleanup test did not reach its intended failure: $failure"
    }
    $instances = @(& $localDb.Source info)
    if ($LASTEXITCODE -ne 0) { throw 'Could not enumerate LocalDB instances after the cleanup test.' }
    if ($instances -contains $state.Instance) { throw "The test LocalDB instance $($state.Instance) remains." }
    $id = $state.Instance.Substring('EpiSurveyApiTest_'.Length)
    if (Test-Path -LiteralPath (Join-Path $workspace "artifacts\tests\SurveyApiDatabase\$id")) {
        throw 'The generated database fixture remains after the cleanup failure.'
    }
    Write-Output "PASS: $Product database cleanup error propagates and removes its owned instance and fixture"
}

Test-CleanupAfterDatabaseError
