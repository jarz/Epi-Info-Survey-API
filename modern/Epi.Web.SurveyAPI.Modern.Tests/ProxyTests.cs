using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Security;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Threading;
using System.Threading.Tasks;
using System.Xml.Linq;
using Epi.Web.SurveyAPI.Models;
using Epi.Web.SurveyAPI.Repository;
using Epi.Web.SurveyAPI.Web.Common.BusinessObject;
using Epi.Web.SurveyAPI.Web.Common.Message;
using Epi.Web.SurveyAPI.Web.Common.Security;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Hosting.Server;
using Microsoft.AspNetCore.Hosting.Server.Features;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using NUnit.Framework;
using Yarp.ReverseProxy.Forwarder;

namespace Epi.Web.SurveyAPI.Modern.Tests;

[NonParallelizable]
public class ProxyTests
{
    private string previousDestination;
    private string previousEnabled;
    private string previousConfig;
    private string configFile;

    [SetUp]
    public void SetUp()
    {
        previousDestination = Environment.GetEnvironmentVariable("LegacyDestination");
        previousEnabled = Environment.GetEnvironmentVariable("ModernPostEnabled");
        previousConfig = Environment.GetEnvironmentVariable("LegacyConfigPath");
        Environment.SetEnvironmentVariable("LegacyDestination", "https://legacy.example.test/");
        Environment.SetEnvironmentVariable("ModernPostEnabled", "false");
    }

    [TearDown]
    public void TearDown()
    {
        Environment.SetEnvironmentVariable("LegacyDestination", previousDestination);
        Environment.SetEnvironmentVariable("ModernPostEnabled", previousEnabled);
        Environment.SetEnvironmentVariable("LegacyConfigPath", previousConfig);
        if (configFile != null) File.Delete(configFile);
    }

    [Test]
    public async Task DisabledPilotForwardsRequestsAndReplacesSpoofedForwardingHeaders()
    {
        using var factory = new WebApplicationFactory<Program>().WithWebHostBuilder(builder =>
        {
            builder.ConfigureTestServices(services =>
                services.AddSingleton<IForwarderHttpClientFactory, FakeForwarderFactory>());
        });
        using var client = factory.CreateClient(new WebApplicationFactoryClientOptions
        {
            BaseAddress = new Uri("https://client.example.test"),
            AllowAutoRedirect = false
        });
        using var request = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("{\"responseid\":\"synthetic\"}")
        };
        request.Headers.Accept.ParseAdd("application/json");
        request.Headers.TryAddWithoutValidation("X-Forwarded-Proto", "http");
        using var response = await client.SendAsync(request);
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));
        Assert.That(await response.Content.ReadAsStringAsync(),
            Is.EqualTo("POST /api/SurveyResponse https client.example.test"));
    }

    [Test]
    public async Task DisabledPilotForwardsOverHttpsAndReturnsLegacyResponse()
    {
        var (server, serverCertificate) = await StartLegacyBackend();
        using var certificate = serverCertificate;
        await using var legacy = server;
        using (var untrustedFactory = new WebApplicationFactory<Program>())
        using (var untrustedClient = untrustedFactory.CreateClient(new WebApplicationFactoryClientOptions
        {
            BaseAddress = new Uri("https://127.0.0.1"),
            AllowAutoRedirect = false
        }))
        using (var untrustedResponse = await untrustedClient.GetAsync("/Token"))
        {
            Assert.That(untrustedResponse.StatusCode, Is.EqualTo(HttpStatusCode.BadGateway));
        }
        using var factory = new WebApplicationFactory<Program>().WithWebHostBuilder(host =>
            host.ConfigureTestServices(services =>
                services.AddSingleton<IForwarderHttpClientFactory>(new LocalHttpsForwarderFactory(certificate))));
        using var client = factory.CreateClient(new WebApplicationFactoryClientOptions
        {
            BaseAddress = new Uri("https://client.example.test"),
            AllowAutoRedirect = false
        });
        using var request = new HttpRequestMessage(HttpMethod.Post, "/Token?item=a%2Fb")
        {
            Content = new StringContent("synthetic-body")
        };
        request.Headers.TryAddWithoutValidation("X-Forwarded-Proto", "http");
        request.Headers.Add("X-Test-Header", "synthetic-header");
        using var response = await client.SendAsync(request);
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));
        Assert.That(response.Headers.GetValues("X-Legacy-Response"), Is.EquivalentTo(new[] { "received" }));
        Assert.That(await response.Content.ReadAsStringAsync(),
            Is.EqualTo("POST|/legacy/Token|?item=a%2Fb|client.example.test|https|synthetic-header|synthetic-body"));
        using var mismatch = new HttpRequestMessage(HttpMethod.Get, "/Token");
        mismatch.Headers.Host = "other.example.test";
        using var mismatchResponse = await client.SendAsync(mismatch);
        Assert.That(mismatchResponse.StatusCode, Is.EqualTo(HttpStatusCode.BadGateway));
    }

    [Test]
    public async Task EnabledPilotForwardsOtherMethodsAndContentNegotiation()
    {
        var keys = KeyMaterial.Generate();
        configFile = Path.GetTempFileName();
        File.WriteAllText(configFile,
            "<configuration><appSettings>" +
            $"<add key=\"KeyForConnectionStringPassphrase\" value=\"{keys.Passphrase}\" />" +
            $"<add key=\"KeyForConnectionStringSalt\" value=\"{keys.Salt}\" />" +
            $"<add key=\"KeyForConnectionStringVector\" value=\"{keys.Vector}\" />" +
            $"<add key=\"SurveyApiSharedKey\" value=\"{new string('A', 64)}\" />" +
            "</appSettings></configuration>");
        Environment.SetEnvironmentVariable("LegacyConfigPath", configFile);
        Environment.SetEnvironmentVariable("ModernPostEnabled", "true");
        var (server, serverCertificate) = await StartLegacyBackend();
        using var certificate = serverCertificate;
        await using var legacy = server;
        using var factory = new WebApplicationFactory<Program>().WithWebHostBuilder(builder =>
            builder.ConfigureTestServices(services =>
            {
                services.AddSingleton<IForwarderHttpClientFactory>(new LocalHttpsForwarderFactory(certificate));
                services.AddScoped<ISurveyResponseRepository, FakeRepository>();
            }));
        using var client = factory.CreateClient(new WebApplicationFactoryClientOptions
        {
            BaseAddress = new Uri("https://client.example.test"),
            AllowAutoRedirect = false
        });
        using var xml = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse");
        xml.Headers.Accept.ParseAdd("application/xml");
        using var xmlResponse = await client.SendAsync(xml);
        Assert.That(xmlResponse.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));
        using var delete = new HttpRequestMessage(HttpMethod.Delete, "/api/SurveyResponse");
        delete.Headers.Accept.ParseAdd("application/json");
        using var deleteResponse = await client.SendAsync(delete);
        Assert.That(deleteResponse.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));
        using var encoded = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("{}", System.Text.Encoding.Unicode, "application/json")
        };
        encoded.Headers.Accept.ParseAdd("application/json");
        using var encodedResponse = await client.SendAsync(encoded);
        Assert.That(encodedResponse.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));
        using var quotedCharset = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("{}", System.Text.Encoding.UTF8, "application/json")
        };
        quotedCharset.Content.Headers.ContentType.CharSet = "\"utf-8\"";
        quotedCharset.Headers.Accept.ParseAdd("application/json");
        using var quotedCharsetResponse = await client.SendAsync(quotedCharset);
        Assert.That(quotedCharsetResponse.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));
        Assert.That(await quotedCharsetResponse.Content.ReadAsStringAsync(), Does.EndWith("|{}"));
        using var compressed = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("{}", System.Text.Encoding.UTF8, "application/json")
        };
        compressed.Content.Headers.ContentEncoding.Add("gzip");
        compressed.Headers.Accept.ParseAdd("application/json");
        using var compressedResponse = await client.SendAsync(compressed);
        Assert.That(compressedResponse.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));
        using var multipleAccept = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("{}", System.Text.Encoding.UTF8, "application/json")
        };
        multipleAccept.Headers.Accept.ParseAdd("application/json, application/xml");
        using var multipleAcceptResponse = await client.SendAsync(multipleAccept);
        Assert.That(multipleAcceptResponse.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));
        using var otherPath = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse/extra")
        {
            Content = new StringContent("{}", System.Text.Encoding.UTF8, "application/json")
        };
        otherPath.Headers.Accept.ParseAdd("application/json");
        using var otherPathResponse = await client.SendAsync(otherPath);
        Assert.That(otherPathResponse.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));
        using var duplicateKey = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("{}", System.Text.Encoding.UTF8, "application/json")
        };
        duplicateKey.Headers.Accept.ParseAdd("application/json");
        duplicateKey.Headers.TryAddWithoutValidation(SurveyApiAuthentication.HeaderName, new[] { new string('A', 64), new string('A', 64) });
        duplicateKey.Headers.Add("SurveyId", Guid.NewGuid().ToString());
        using var duplicateKeyResponse = await client.SendAsync(duplicateKey);
        Assert.That(duplicateKeyResponse.StatusCode, Is.EqualTo(HttpStatusCode.Unauthorized));
        using var duplicateSurvey = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("{}", System.Text.Encoding.UTF8, "application/json")
        };
        duplicateSurvey.Headers.Accept.ParseAdd("application/json");
        duplicateSurvey.Headers.Add(SurveyApiAuthentication.HeaderName, new string('A', 64));
        duplicateSurvey.Headers.TryAddWithoutValidation("SurveyId", new[] { Guid.NewGuid().ToString(), Guid.NewGuid().ToString() });
        using var duplicateSurveyResponse = await client.SendAsync(duplicateSurvey);
        Assert.That(duplicateSurveyResponse.StatusCode, Is.EqualTo(HttpStatusCode.BadRequest));
        using var nullBody = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("null", System.Text.Encoding.UTF8, "application/json")
        };
        nullBody.Headers.Accept.ParseAdd("application/json");
        nullBody.Headers.Add(SurveyApiAuthentication.HeaderName, new string('A', 64));
        nullBody.Headers.Add("SurveyId", Guid.NewGuid().ToString());
        using var nullResponse = await client.SendAsync(nullBody);
        Assert.That(nullResponse.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));
        Assert.That(nullResponse.Headers.GetValues("X-Test-Body"), Is.EquivalentTo(new[] { "null" }));
        using var emptyBody = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("", System.Text.Encoding.UTF8, "application/json")
        };
        emptyBody.Headers.Accept.ParseAdd("application/json");
        emptyBody.Headers.Add(SurveyApiAuthentication.HeaderName, new string('A', 64));
        emptyBody.Headers.Add("SurveyId", Guid.NewGuid().ToString());
        using var emptyResponse = await client.SendAsync(emptyBody);
        Assert.That(emptyResponse.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));

        var utf16 = System.Text.Encoding.Unicode;
        var mislabeledBytes = utf16.GetPreamble().Concat(
            utf16.GetBytes("{\"responseid\":\"00000000-0000-0000-0000-000000000001\"}")).ToArray();
        using var mislabeled = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new ByteArrayContent(mislabeledBytes)
        };
        mislabeled.Content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("application/json")
        {
            CharSet = "utf-8"
        };
        mislabeled.Headers.Accept.ParseAdd("application/json");
        mislabeled.Headers.Add(SurveyApiAuthentication.HeaderName, new string('A', 64));
        mislabeled.Headers.Add("SurveyId", Guid.NewGuid().ToString());
        using var mislabeledResponse = await client.SendAsync(mislabeled);
        Assert.That(mislabeledResponse.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));
        Assert.That(mislabeledResponse.Headers.GetValues("X-Test-Bytes"),
            Is.EquivalentTo(new[] { Convert.ToBase64String(mislabeledBytes) }));

        var malformedBytes = System.Text.Encoding.UTF8.GetBytes("{\"Question1\":\"")
            .Concat(new byte[] { 0xed, 0xa0, 0x80 })
            .Concat(System.Text.Encoding.UTF8.GetBytes("\"}")).ToArray();
        using var malformed = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new ByteArrayContent(malformedBytes)
        };
        malformed.Content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("application/json")
        {
            CharSet = "utf-8"
        };
        malformed.Headers.Accept.ParseAdd("application/json");
        malformed.Headers.Add(SurveyApiAuthentication.HeaderName, new string('A', 64));
        malformed.Headers.Add("SurveyId", Guid.NewGuid().ToString());
        using var malformedResponse = await client.SendAsync(malformed);
        Assert.That(malformedResponse.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));
        Assert.That(malformedResponse.Headers.GetValues("X-Test-Bytes"),
            Is.EquivalentTo(new[] { Convert.ToBase64String(malformedBytes) }));

        var malformedUtf16Bytes = utf16.GetPreamble().Concat(utf16.GetBytes("{\"Question1\":\""))
            .Concat(new byte[] { 0x00, 0xd8 }).Concat(utf16.GetBytes("\"}")).ToArray();
        using var malformedUtf16 = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new ByteArrayContent(malformedUtf16Bytes)
        };
        malformedUtf16.Content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("application/json");
        malformedUtf16.Headers.Accept.ParseAdd("application/json");
        malformedUtf16.Headers.Add(SurveyApiAuthentication.HeaderName, new string('A', 64));
        malformedUtf16.Headers.Add("SurveyId", Guid.NewGuid().ToString());
        using var malformedUtf16Response = await client.SendAsync(malformedUtf16);
        Assert.That(malformedUtf16Response.StatusCode, Is.EqualTo(HttpStatusCode.Accepted));
        Assert.That(malformedUtf16Response.Headers.GetValues("X-Test-Bytes"),
            Is.EquivalentTo(new[] { Convert.ToBase64String(malformedUtf16Bytes) }));

        using var replacementCharacter = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("{\"Question1\":\"\uFFFD\"}", System.Text.Encoding.UTF8, "application/json")
        };
        replacementCharacter.Headers.Accept.ParseAdd("application/json");
        replacementCharacter.Headers.Add(SurveyApiAuthentication.HeaderName, new string('A', 64));
        replacementCharacter.Headers.Add("SurveyId", Guid.NewGuid().ToString());
        using var replacementResponse = await client.SendAsync(replacementCharacter);
        Assert.That(replacementResponse.StatusCode, Is.EqualTo(HttpStatusCode.UnsupportedMediaType));
        Assert.That(await replacementResponse.Content.ReadAsStringAsync(), Is.EqualTo("\"Response not generated\""));

        using var detected = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new ByteArrayContent(utf16.GetPreamble().Concat(utf16.GetBytes("{}")).ToArray())
        };
        detected.Content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("application/json");
        detected.Headers.Accept.ParseAdd("application/json");
        detected.Headers.Add(SurveyApiAuthentication.HeaderName, new string('A', 64));
        detected.Headers.Add("SurveyId", Guid.NewGuid().ToString());
        using var detectedResponse = await client.SendAsync(detected);
        Assert.That(detectedResponse.StatusCode, Is.EqualTo(HttpStatusCode.UnsupportedMediaType));
        Assert.That(await detectedResponse.Content.ReadAsStringAsync(), Is.EqualTo("\"Response not generated\""));
    }

    [Test]
    public async Task InsecureRequestsAreRejectedBeforeFallback()
    {
        using var factory = new WebApplicationFactory<Program>().WithWebHostBuilder(builder =>
        {
            builder.ConfigureTestServices(services =>
                services.AddSingleton<IForwarderHttpClientFactory, FakeForwarderFactory>());
        });
        using var client = factory.CreateClient(new WebApplicationFactoryClientOptions
        {
            BaseAddress = new Uri("http://client.example.test"),
            AllowAutoRedirect = false
        });
        using var request = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse");
        request.Headers.TryAddWithoutValidation("X-Forwarded-Proto", "https");
        using var response = await client.SendAsync(request);
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.BadRequest));
        Assert.That(await response.Content.ReadAsStringAsync(), Is.EqualTo("\"HTTPS is required.\""));
        using var token = new HttpRequestMessage(HttpMethod.Post, "/Token");
        using var tokenResponse = await client.SendAsync(token);
        Assert.That(tokenResponse.StatusCode, Is.EqualTo(HttpStatusCode.BadRequest));
    }

    [Test, Category("LegacyIisIntegration"), Explicit("Requires the synthetic IIS Express and LocalDB fixture.")]
    public async Task FallbackReachesRealLegacyIisOverPinnedHttps()
    {
        var destination = Environment.GetEnvironmentVariable("EPI_MODERN_TEST_LEGACY_DESTINATION");
        var thumbprint = Environment.GetEnvironmentVariable("EPI_MODERN_TEST_CERTIFICATE_THUMBPRINT");
        var probeConfig = Environment.GetEnvironmentVariable("EPI_MODERN_TEST_CONFIG");
        var surveyValue = Environment.GetEnvironmentVariable("EPI_MODERN_TEST_SURVEY");
        var responseValue = Environment.GetEnvironmentVariable("EPI_MODERN_TEST_RESPONSE");
        var malformedLegacyValue = Environment.GetEnvironmentVariable("EPI_MODERN_TEST_MALFORMED_LEGACY");
        var malformedProxyValue = Environment.GetEnvironmentVariable("EPI_MODERN_TEST_MALFORMED_PROXY");
        var mislabeledValue = Environment.GetEnvironmentVariable("EPI_MODERN_TEST_MISLABELED");
        Assert.That(Uri.TryCreate(destination, UriKind.Absolute, out var legacyUri), Is.True);
        Assert.That(legacyUri.Scheme, Is.EqualTo(Uri.UriSchemeHttps));
        Assert.That(legacyUri.Host, Is.EqualTo("localhost"));
        Assert.That(legacyUri.AbsolutePath, Is.EqualTo("/"));
        Assert.That(thumbprint, Does.Match("^[a-fA-F0-9]{40}$"));
        Assert.That(Path.IsPathFullyQualified(probeConfig) && File.Exists(probeConfig), Is.True);
        Assert.That(Guid.TryParse(surveyValue, out _), Is.True);
        Assert.That(Guid.TryParse(responseValue, out _), Is.True);
        Assert.That(Guid.TryParse(malformedLegacyValue, out _), Is.True);
        Assert.That(Guid.TryParse(malformedProxyValue, out _), Is.True);
        Assert.That(Guid.TryParse(mislabeledValue, out _), Is.True);
        var key = XDocument.Load(probeConfig).Root
            .Element("appSettings").Elements("add")
            .Single(element => (string)element.Attribute("key") == SurveyApiAuthentication.SharedKeySetting)
            .Attribute("value").Value;
        Assert.That(SurveyApiAuthentication.IsValidKey(key), Is.True);
        Environment.SetEnvironmentVariable("LegacyDestination", legacyUri.AbsoluteUri);

        using var ingressKey = RSA.Create(2048);
        var ingressRequest = new CertificateRequest("CN=localhost", ingressKey, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        var ingressNames = new SubjectAlternativeNameBuilder();
        ingressNames.AddIpAddress(IPAddress.Loopback);
        ingressNames.AddDnsName("localhost");
        ingressNames.AddDnsName("other.example.test");
        ingressRequest.CertificateExtensions.Add(ingressNames.Build());
        using var generatedIngress = ingressRequest.CreateSelfSigned(DateTimeOffset.UtcNow.AddMinutes(-1), DateTimeOffset.UtcNow.AddHours(1));
        using var ingressCertificate = X509CertificateLoader.LoadPkcs12(generatedIngress.Export(X509ContentType.Pfx), null);

        using var direct = new HttpClient(new HttpClientHandler
        {
            UseProxy = false,
            AllowAutoRedirect = false,
            ServerCertificateCustomValidationCallback = (_, peer, _, errors) =>
                IsPinnedCertificate(peer, errors, thumbprint)
        }) { BaseAddress = legacyUri };

        async Task CompareToken(HttpClient proxy)
        {
            using var directBody = new StringContent("grant_type=client_credentials", System.Text.Encoding.UTF8, "application/x-www-form-urlencoded");
            using var proxyBody = new StringContent("grant_type=client_credentials", System.Text.Encoding.UTF8, "application/x-www-form-urlencoded");
            using var expected = await direct.PostAsync("/Token?fixture=1", directBody);
            using var actual = await proxy.PostAsync("/Token?fixture=1", proxyBody);
            Assert.That(expected.StatusCode, Is.EqualTo(HttpStatusCode.BadRequest));
            Assert.That(actual.StatusCode, Is.EqualTo(expected.StatusCode));
            Assert.That(await actual.Content.ReadAsStringAsync(), Is.EqualTo(await expected.Content.ReadAsStringAsync()));
            using var mismatch = new HttpRequestMessage(HttpMethod.Get, "/Token");
            mismatch.Headers.Host = "other.example.test";
            using var mismatchResponse = await proxy.SendAsync(mismatch);
            Assert.That(mismatchResponse.StatusCode, Is.EqualTo(HttpStatusCode.BadGateway));
        }

        using (var disabled = new WebApplicationFactory<Program>().WithWebHostBuilder(builder =>
            builder.ConfigureTestServices(services =>
                services.AddSingleton<IForwarderHttpClientFactory>(new IisHttpsForwarderFactory(thumbprint)))))
        using (var disabledClient = StartKestrelClient(disabled, ingressCertificate, legacyUri, out var insecureAddress))
        {
            using var untrusted = new HttpClient(new HttpClientHandler { UseProxy = false }) { BaseAddress = disabledClient.BaseAddress };
            await Assert.ThrowsAsync<HttpRequestException>(async () => await untrusted.GetAsync("/Token"));
            using var insecure = new HttpClient(new HttpClientHandler { UseProxy = false }) { BaseAddress = insecureAddress };
            using var insecureRequest = new HttpRequestMessage(HttpMethod.Get, "/Token");
            insecureRequest.Headers.TryAddWithoutValidation("X-Forwarded-Proto", "https");
            using var insecureResponse = await insecure.SendAsync(insecureRequest);
            Assert.That(insecureResponse.StatusCode, Is.EqualTo(HttpStatusCode.BadRequest));
            await CompareToken(disabledClient);
        }
        var wrongThumbprint = (thumbprint[0] == '0' ? "1" : "0") + thumbprint.Substring(1);
        using (var wrongPin = new WebApplicationFactory<Program>().WithWebHostBuilder(builder =>
            builder.ConfigureTestServices(services =>
                services.AddSingleton<IForwarderHttpClientFactory>(new IisHttpsForwarderFactory(wrongThumbprint)))))
        using (var wrongPinClient = StartKestrelClient(wrongPin, ingressCertificate, legacyUri, out _))
        using (var wrongPinResponse = await wrongPinClient.GetAsync("/Token"))
        {
            Assert.That(wrongPinResponse.StatusCode, Is.EqualTo(HttpStatusCode.BadGateway));
        }

        Environment.SetEnvironmentVariable("ModernPostEnabled", "true");
        Environment.SetEnvironmentVariable("LegacyConfigPath", probeConfig);
        using var enabled = new WebApplicationFactory<Program>().WithWebHostBuilder(builder =>
            builder.ConfigureTestServices(services =>
                services.AddSingleton<IForwarderHttpClientFactory>(new IisHttpsForwarderFactory(thumbprint))));
        using var modern = StartKestrelClient(enabled, ingressCertificate, legacyUri, out _);
        await CompareToken(modern);
        using var legacyNull = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("null", System.Text.Encoding.UTF8, "application/json")
        };
        using var modernNull = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("null", System.Text.Encoding.UTF8, "application/json")
        };
        foreach (var request in new[] { legacyNull, modernNull })
        {
            request.Headers.Accept.ParseAdd("application/json");
            request.Headers.Add(SurveyApiAuthentication.HeaderName, key);
            request.Headers.Add("SurveyId", surveyValue);
        }
        using var legacyResponse = await direct.SendAsync(legacyNull);
        using var modernResponse = await modern.SendAsync(modernNull);
        Assert.That(legacyResponse.StatusCode, Is.EqualTo(HttpStatusCode.InternalServerError));
        Assert.That(modernResponse.StatusCode, Is.EqualTo(legacyResponse.StatusCode));
        Assert.That(await modernResponse.Content.ReadAsStringAsync(), Is.EqualTo(await legacyResponse.Content.ReadAsStringAsync()));
        using var legacyQuoted = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("{}", System.Text.Encoding.UTF8, "application/json")
        };
        using var modernQuoted = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent("{}", System.Text.Encoding.UTF8, "application/json")
        };
        foreach (var request in new[] { legacyQuoted, modernQuoted })
        {
            request.Content.Headers.ContentType.CharSet = "\"utf-8\"";
            request.Headers.Accept.ParseAdd("application/json");
            request.Headers.Add(SurveyApiAuthentication.HeaderName, key);
            request.Headers.Add("SurveyId", surveyValue);
        }
        using var legacyQuotedResponse = await direct.SendAsync(legacyQuoted);
        using var modernQuotedResponse = await modern.SendAsync(modernQuoted);
        Assert.That(legacyQuotedResponse.StatusCode, Is.EqualTo(HttpStatusCode.InternalServerError));
        Assert.That(modernQuotedResponse.StatusCode, Is.EqualTo(legacyQuotedResponse.StatusCode));
        Assert.That(await modernQuotedResponse.Content.ReadAsStringAsync(),
            Is.EqualTo(await legacyQuotedResponse.Content.ReadAsStringAsync()));

        HttpRequestMessage JsonBytes(byte[] bytes)
        {
            var request = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
            {
                Content = new ByteArrayContent(bytes)
            };
            request.Content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("application/json")
            {
                CharSet = "utf-8"
            };
            request.Headers.Accept.ParseAdd("application/json");
            request.Headers.Add(SurveyApiAuthentication.HeaderName, key);
            request.Headers.Add("SurveyId", surveyValue);
            return request;
        }

        var utf16 = System.Text.Encoding.Unicode;
        var mislabeledBytes = utf16.GetPreamble().Concat(
            utf16.GetBytes($"{{\"responseid\":\"{mislabeledValue}\",\"Question1\":\"x\"}}")).ToArray();
        using var legacyMislabeled = JsonBytes(mislabeledBytes);
        using var modernMislabeled = JsonBytes(mislabeledBytes);
        using var legacyMislabeledResponse = await direct.SendAsync(legacyMislabeled);
        using var modernMislabeledResponse = await modern.SendAsync(modernMislabeled);
        Assert.That(legacyMislabeledResponse.StatusCode, Is.EqualTo(HttpStatusCode.UnsupportedMediaType));
        Assert.That(modernMislabeledResponse.StatusCode, Is.EqualTo(legacyMislabeledResponse.StatusCode));
        Assert.That(await modernMislabeledResponse.Content.ReadAsStringAsync(),
            Is.EqualTo(await legacyMislabeledResponse.Content.ReadAsStringAsync()));

        byte[] MalformedAnswer(string responseId) =>
            System.Text.Encoding.UTF8.GetBytes($"{{\"responseid\":\"{responseId}\",\"Question1\":\"")
                .Concat(new byte[] { 0xed, 0xa0, 0x80 })
                .Concat(System.Text.Encoding.UTF8.GetBytes("\"}")).ToArray();
        using var legacyMalformed = JsonBytes(MalformedAnswer(malformedLegacyValue));
        using var modernMalformed = JsonBytes(MalformedAnswer(malformedProxyValue));
        using var legacyMalformedResponse = await direct.SendAsync(legacyMalformed);
        using var modernMalformedResponse = await modern.SendAsync(modernMalformed);
        Assert.That(legacyMalformedResponse.StatusCode, Is.EqualTo(HttpStatusCode.Created));
        Assert.That(modernMalformedResponse.StatusCode, Is.EqualTo(legacyMalformedResponse.StatusCode));
        var legacyMalformedAnswer = Newtonsoft.Json.Linq.JObject.Parse(await legacyMalformedResponse.Content.ReadAsStringAsync());
        var modernMalformedAnswer = Newtonsoft.Json.Linq.JObject.Parse(await modernMalformedResponse.Content.ReadAsStringAsync());
        Assert.That((string)legacyMalformedAnswer["SurveyResponseID"], Is.EqualTo(malformedLegacyValue));
        Assert.That((string)modernMalformedAnswer["SurveyResponseID"], Is.EqualTo(malformedProxyValue));

        using var fallbackPost = new HttpRequestMessage(HttpMethod.Post, "/api/SurveyResponse")
        {
            Content = new StringContent(
                $"{{\"responseid\":\"{responseValue}\",\"Question1\":\"proxied hosted answer\"}}",
                System.Text.Encoding.UTF8, "text/plain")
        };
        fallbackPost.Headers.Accept.ParseAdd("application/json");
        fallbackPost.Headers.Add(SurveyApiAuthentication.HeaderName, key);
        fallbackPost.Headers.Add("SurveyId", surveyValue);
        using var fallbackResponse = await modern.SendAsync(fallbackPost);
        Assert.That(fallbackResponse.StatusCode, Is.EqualTo(HttpStatusCode.Created));
        var answer = Newtonsoft.Json.Linq.JObject.Parse(await fallbackResponse.Content.ReadAsStringAsync());
        Assert.That((string)answer["Status"], Is.EqualTo("Success"));
        Assert.That((string)answer["SurveyResponseID"], Is.EqualTo(responseValue));
        Assert.That(fallbackResponse.Headers.Location.AbsolutePath, Is.EqualTo($"/api/SurveyResponse/{responseValue}"));
    }

    private static HttpClient StartKestrelClient(WebApplicationFactory<Program> factory, X509Certificate2 certificate, Uri legacyUri, out Uri insecureAddress)
    {
        factory.UseKestrel(options =>
        {
            options.Listen(IPAddress.Loopback, 0, listen => listen.UseHttps(certificate));
            options.Listen(IPAddress.Loopback, 0);
        });
        factory.StartServer();
        var addresses = factory.Services.GetRequiredService<IServer>().Features.Get<IServerAddressesFeature>()
            .Addresses.Select(address => new Uri(address)).ToArray();
        var secureAddress = addresses.Single(address => address.Scheme == Uri.UriSchemeHttps);
        insecureAddress = addresses.Single(address => address.Scheme == Uri.UriSchemeHttp);
        var client = new HttpClient(new HttpClientHandler
        {
            UseProxy = false,
            AllowAutoRedirect = false,
            ServerCertificateCustomValidationCallback = (_, peer, _, errors) =>
                IsPinnedCertificate(peer, errors, certificate.GetCertHashString())
        }) { BaseAddress = secureAddress };
        client.DefaultRequestHeaders.Host = legacyUri.Authority;
        return client;
    }

    private static bool IsPinnedCertificate(X509Certificate2 certificate, SslPolicyErrors errors, string thumbprint) =>
        certificate != null && (errors & ~SslPolicyErrors.RemoteCertificateChainErrors) == SslPolicyErrors.None &&
        string.Equals(certificate.GetCertHashString(), thumbprint, StringComparison.OrdinalIgnoreCase);

    private sealed class IisHttpsForwarderFactory(string thumbprint) : IForwarderHttpClientFactory
    {
        public HttpMessageInvoker CreateClient(ForwarderHttpClientContext context) => new(new SocketsHttpHandler
        {
            AllowAutoRedirect = false,
            UseCookies = false,
            UseProxy = false,
            SslOptions = { RemoteCertificateValidationCallback = (_, peer, _, errors) =>
                peer != null && (errors & ~SslPolicyErrors.RemoteCertificateChainErrors) == SslPolicyErrors.None &&
                string.Equals(peer.GetCertHashString(), thumbprint, StringComparison.OrdinalIgnoreCase) }
        });
    }

    private sealed class FakeForwarderFactory : IForwarderHttpClientFactory
    {
        public HttpMessageInvoker CreateClient(ForwarderHttpClientContext context) => new(new FakeHandler());
    }

    private static async Task<(WebApplication Server, X509Certificate2 Certificate)> StartLegacyBackend()
    {
        using var key = RSA.Create(2048);
        var request = new CertificateRequest("CN=localhost", key, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        var names = new SubjectAlternativeNameBuilder();
        names.AddIpAddress(IPAddress.Loopback);
        names.AddDnsName("client.example.test");
        request.CertificateExtensions.Add(names.Build());
        using var generated = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddMinutes(-1), DateTimeOffset.UtcNow.AddDays(1));
        var certificate = X509CertificateLoader.LoadPkcs12(generated.Export(X509ContentType.Pfx), null);
        var builder = WebApplication.CreateBuilder();
        builder.WebHost.ConfigureKestrel(options => options.Listen(IPAddress.Loopback, 0, listen => listen.UseHttps(certificate)));
        var server = builder.Build();
        server.Run(async context =>
        {
            using var bytes = new MemoryStream();
            await context.Request.Body.CopyToAsync(bytes);
            context.Response.Headers["X-Test-Bytes"] = Convert.ToBase64String(bytes.ToArray());
            bytes.Position = 0;
            using var reader = new StreamReader(bytes);
            var body = await reader.ReadToEndAsync();
            context.Response.StatusCode = StatusCodes.Status202Accepted;
            context.Response.Headers["X-Legacy-Response"] = "received";
            if (body == "null") context.Response.Headers["X-Test-Body"] = body;
            await context.Response.WriteAsync($"{context.Request.Method}|{context.Request.Path}|{context.Request.QueryString}|{context.Request.Host}|{context.Request.Headers["X-Forwarded-Proto"]}|{context.Request.Headers["X-Test-Header"]}|{body}");
        });
        try
        {
            await server.StartAsync();
            var addresses = server.Services.GetRequiredService<IServer>().Features.Get<IServerAddressesFeature>();
            Environment.SetEnvironmentVariable("LegacyDestination", new Uri(new Uri(addresses.Addresses.Single()), "/legacy/").AbsoluteUri);
            return (server, certificate);
        }
        catch
        {
            await server.DisposeAsync();
            certificate.Dispose();
            throw;
        }
    }

    private sealed class LocalHttpsForwarderFactory(X509Certificate2 certificate) : IForwarderHttpClientFactory
    {
        public HttpMessageInvoker CreateClient(ForwarderHttpClientContext context) => new(new SocketsHttpHandler
        {
            AllowAutoRedirect = false,
            UseCookies = false,
            SslOptions = { RemoteCertificateValidationCallback = (_, peer, _, errors) =>
                peer != null && (errors & SslPolicyErrors.RemoteCertificateNameMismatch) == 0 &&
                peer.GetCertHashString(HashAlgorithmName.SHA256) == certificate.GetCertHashString(HashAlgorithmName.SHA256) }
        });
    }

    private sealed class FakeHandler : HttpMessageHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var proto = request.Headers.GetValues("X-Forwarded-Proto");
            var host = request.Headers.Host;
            var response = new HttpResponseMessage(HttpStatusCode.Accepted)
            {
                Content = new StringContent($"{request.Method} {request.RequestUri.AbsolutePath} {string.Join(",", proto)} {host}")
            };
            if (request.Content != null)
                response.Headers.Add("X-Test-Body", await request.Content.ReadAsStringAsync(cancellationToken));
            return response;
        }
    }

    private sealed class FakeRepository : ISurveyResponseRepository
    {
        public Guid SurveyId { get; set; }
        public Guid OrgKey { get; set; }
        public Guid PublisherKey { get; set; }
        public SurveyInfoBO GetSurveyInfoById(string id) => new();
        public PreFilledAnswerResponse SetSurveyAnswer(SurveyAnswerModel item) => throw new NotSupportedException();
        public void Remove(string id) => throw new NotSupportedException();
        public PreFilledAnswerResponse Update(SurveyAnswerModel item, string id) => throw new NotSupportedException();
    }
}
