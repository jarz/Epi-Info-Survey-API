# Survey API CI

The [synthetic web workflow](../.github/workflows/synthetic-web.yml) runs on
pushes, pull requests, and manual dispatch. The Survey API workflow, build
runner, test baseline, browser smoke, and synthetic hosted probes live in this
repository; it does not check out or pin Epi-Info-Workspace. Database-Web is
checked out at a pinned revision as the schema input.

## Hosted validation

The workflow uses `windows-2022`, Visual Studio Build Tools with web and SQL
workloads, IIS Express, SQL Server LocalDB, Microsoft Edge, Node.js 22.23.5,
and .NET SDK 10.0.404. The guarded
`eng\Invoke-SurveyApiCiValidation.ps1` runner validates its prerequisites,
restores the legacy framework references, rebuilds Survey API and Database-Web
in Release, runs the 15-test legacy NUnit baseline and Edge browser smoke, and
executes the synthetic LocalDB, HTTPS/OAuth, hosted-path, and cleanup probes.
The workflow also runs the locked portable security tests and modern pilot
tests. All data and credentials used by the hosted probes are synthetic.

The workflow uses read-only repository permissions and does not upload
generated configurations, credentials, databases, hosted sites, or logs. It
does not validate production database compatibility, telemetry configuration,
deployment, or external services.

## Local checks

From the repository root in Windows PowerShell, with Visual Studio Build Tools,
LocalDB, SqlPackage, IIS Express, Edge, Node.js, and NuGet available:

```powershell
.\eng\Initialize-Build.ps1
.\eng\Invoke-Build.ps1 -Repository @('SurveyApi','Database') -Configuration Release -Rebuild
.\eng\Invoke-SurveyApiTestBaseline.ps1
Push-Location .\eng\browser-tests
npm ci --ignore-scripts
Pop-Location
.\eng\Invoke-SurveyApiValidation.ps1 -IncludeBrowserSmoke
```

The optional `WebSurvey` and `WebEnter` build targets resolve to
`Epi-Info-Web\WebSurvey` and `Epi-Info-Web\WebEnter` under `-Root` (by default,
the parent directory of the Survey API checkout).

`Invoke-SurveyApiValidation.ps1` uses the existing localhost HTTPS binding on
port 44300 by default; it does not create or alter machine-level bindings.
`eng\Invoke-SurveyApiCiValidation.ps1` is intentionally restricted to
GitHub-hosted Windows runners.

The optional modern-to-legacy proxy probe requires PowerShell 7.4 or later and
a Release build of the .NET 10 modern host:

```powershell
.\eng\Invoke-SurveyApiModernProbe.ps1 -DotNet 'C:\path\to\dotnet.exe'
```

This synthetic probe compares selected modern and legacy responses and
database effects; it is not production-readiness or full contract-parity
evidence.
