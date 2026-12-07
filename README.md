# Epi Info Survey API

See the [workspace build instructions](https://github.com/jarz/Epi-Info-Workspace/blob/main/BUILDING.md) for Windows prerequisites and local validation commands.

Restore packages explicitly before building using a current NuGet/MSBuild toolchain. Restored `packages` directories and the obsolete bundled NuGet executable/targets are not tracked. [NuGet.Config](NuGet.Config) declares the public feed and places `packages.config` restores in the ignored repository `packages` directory. PackageReference uses the global NuGet cache or `NUGET_PACKAGES` when set. Do not add package payloads to Git. Classic web projects retain `packages.config` during the incremental PackageReference migration.

The legacy API host restores EPPlus 4.0.5 from its declared package rather than
a checked-in `bin` copy. Generated `bin` and `obj` files are not tracked; CI
rejects them. The restored EPPlus DLL matches the previously tracked DLL, but
this is not an EPPlus upgrade.

The console client now uses PackageReference with [central versions](Directory.Packages.props) and a [lock file](ConsoleApplication1/packages.lock.json), retaining Newtonsoft.Json 13.0.4 and .NET Framework 4.8. CI restores that graph in locked mode; review central-version and lock-file updates together.
The [legacy test project](Epi.Web.SurveyAPI.Tests/Epi.Web.SurveyAPI.Tests.csproj) also uses locked PackageReference and retains Newtonsoft.Json 13.0.4.

The API-key validation source is shared by the legacy API and a
[portable netstandard2.0 library](portable/Epi.Web.SurveyAPI.Security/Epi.Web.SurveyAPI.Security.csproj).
The legacy project compiles the shared source into its existing assembly; it
does not yet reference the portable assembly. The library does not implement a
host or survey lookup and response mutation by itself.

To run its .NET 10 tests, install the SDK selected by
[global.json](portable/global.json), then run:

```powershell
Set-Location portable
dotnet restore .\Epi.Web.SurveyAPI.Security.Tests\Epi.Web.SurveyAPI.Security.Tests.csproj --locked-mode
dotnet test .\Epi.Web.SurveyAPI.Security.Tests\Epi.Web.SurveyAPI.Security.Tests.csproj --configuration Release --no-restore
```

## Experimental ASP.NET Core pilot

The separate [modern host](modern/Epi.Web.SurveyAPI.Modern/Epi.Web.SurveyAPI.Modern.csproj)
is an opt-in pilot, not a production-ready replacement. It forwards requests to
the legacy API using YARP. With `ModernPostEnabled=true`, only
`POST /api/SurveyResponse` with exactly `Accept: application/json`, JSON content
with no charset or an unquoted UTF-8 charset, and no content encoding is
handled by the modern code; other requests are forwarded. After successful authentication and
survey lookup, a JSON `null`, empty body, or byte sequence invalid for its
declared or detected encoding is also forwarded unchanged.
Candidate bodies are buffered and decoded twice to detect lossy decoding before
processing; malformed-body handling therefore depends on the legacy backend.
The pilot reuses the legacy survey and database sources and the portable API-key
assembly; other legacy routes and OAuth remain on the legacy host.

All incoming connections to this host must use HTTPS, even when the pilot is
disabled. Spoofed forwarded headers do not make an HTTP connection secure.
TLS termination without a separate HTTPS connection to the pilot is not
supported; trusted-forwarder configuration has not been designed. Configure
Kestrel with an appropriate trusted server certificate and ensure the legacy
destination's certificate is trusted by the host. Do not disable certificate
validation for deployments. Fallback preserves the incoming Host header; the
legacy certificate must match that host name as well as being trusted. Limit
accepted Host values at the ingress and configure the corresponding certificate
names and legacy host bindings.

Set `LegacyDestination` to the absolute HTTPS base URL of the legacy API,
ending in `/` and without credentials, query, or fragment. The switch
`ModernPostEnabled` defaults to false. When enabled, `LegacyConfigPath` must
be the absolute path to a protected .NET configuration file with the legacy
deployment's `SurveyApiSharedKey`, connection-string encryption settings, and
encrypted `SurveyAPIEntities` and `EIWSADO` connection strings. Include other
legacy application settings required by the deployed business logic. Protect
the file and key material; never commit them. To roll back the route, set
`ModernPostEnabled=false` and restart the host; inbound HTTPS is still required.

From `modern`, with the SDK selected by [global.json](modern/global.json):

```powershell
dotnet restore .\Epi.Web.SurveyAPI.Modern.Tests\Epi.Web.SurveyAPI.Modern.Tests.csproj --locked-mode
dotnet test .\Epi.Web.SurveyAPI.Modern.Tests\Epi.Web.SurveyAPI.Modern.Tests.csproj --configuration Release --no-restore
dotnet publish .\Epi.Web.SurveyAPI.Modern\Epi.Web.SurveyAPI.Modern.csproj --configuration Release --no-restore
```

The local synthetic HTTPS/LocalDB probe compares selected POST error responses
and a successful response and database mutation against legacy Web API; see the
[workspace instructions](https://github.com/jarz/Epi-Info-Workspace/blob/main/BUILDING.md).
It also compares byte-order-mark handling with and without a declared charset;
quoted charsets and malformed or conflicting byte sequences are forwarded to
legacy Web API without altering the body.
Tests send enabled- and disabled-pilot fallback traffic over loopback HTTPS
to a synthetic backend, including the authenticated JSON `null` fallback.
They check the path, query, host, headers, body and response, and pin a
temporary test certificate in the test client only. The default forwarder
rejects that untrusted certificate; the pinned test client still rejects a
certificate name mismatch.
An explicit integration test sends requests over loopback HTTPS to the modern
application on Kestrel, then forwards fallback traffic to a real IIS Express
legacy host over HTTPS. With test-only certificate pins, it compares enabled
and disabled `/Token` responses, checks the legacy HTTP 500 for authenticated
JSON `null`, and forwards a synthetic text/plain POST verified in LocalDB.
It also compares quoted charsets and malformed or mismatched encoded bodies
against direct legacy requests, including their database effects.
Incorrect backend pins and host names are rejected; an untrusted ingress
certificate fails, and HTTP ingress is rejected even with a spoofed forwarded
header. The workspace's optional `-IncludeModernProxySmoke` runs this test
against a disposable fixture; it does not change production TLS validation or
machine trust.
These checks do not establish complete contract parity, deployed behavior, or
production readiness. In particular, legacy DELETE remains forwarded and has a
known cross-survey mutation behavior documented in the workspace modernization
notes. The new pilot CI step has not yet been verified on a hosted runner.

The fork's [synthetic web workflow](.github/workflows/synthetic-web.yml) runs on pushes, pull requests and manual dispatch. It uses pinned workspace and database revisions to build and exercise unit, LocalDB, HTTPS/OAuth and browser checks on a disposable Windows runner. It does not deploy or validate production hosting.
