using System;
using System.Collections.Generic;
using ConfigurationManager = System.Configuration.ConfigurationManager;
using System.Data.Common;
using System.Data.Entity;
using System.Data.Entity.SqlServer;
using System.Data.SqlClient;
using System.IO;
using System.Linq;
using System.Net.Http.Headers;
using System.Text;
using System.Threading.Tasks;
using Epi.Web.SurveyAPI.Models;
using Epi.Web.SurveyAPI.Repository;
using Epi.Web.SurveyAPI.Web.Common.Security;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Newtonsoft.Json;
using Yarp.ReverseProxy.Configuration;

var builder = WebApplication.CreateBuilder(args);
var enabled = builder.Configuration.GetValue<bool>("ModernPostEnabled");
var destination = builder.Configuration["LegacyDestination"];
if (!Uri.TryCreate(destination, UriKind.Absolute, out var legacyUri) ||
    legacyUri.Scheme != Uri.UriSchemeHttps ||
    !string.IsNullOrEmpty(legacyUri.UserInfo) ||
    !string.IsNullOrEmpty(legacyUri.Query) ||
    !string.IsNullOrEmpty(legacyUri.Fragment) ||
    !legacyUri.AbsolutePath.EndsWith("/", StringComparison.Ordinal))
{
    throw new InvalidOperationException("LegacyDestination must be an HTTPS URL ending in /, without credentials, query or fragment.");
}

if (enabled)
{
    var configPath = builder.Configuration["LegacyConfigPath"];
    if (string.IsNullOrWhiteSpace(configPath) || !Path.IsPathFullyQualified(configPath) || !File.Exists(configPath))
        throw new InvalidOperationException("LegacyConfigPath must identify an existing absolute configuration file.");
    AppDomain.CurrentDomain.SetData("APP_CONFIG_FILE", configPath);
    Cryptography.ValidateConfiguration();
    if (!SurveyApiAuthentication.IsValidKey(ConfigurationManager.AppSettings[SurveyApiAuthentication.SharedKeySetting]))
        throw new InvalidOperationException("SurveyApiSharedKey must be a 64-character hexadecimal key.");
    DbProviderFactories.RegisterFactory("System.Data.SqlClient", SqlClientFactory.Instance);
    DbConfiguration.SetConfiguration(new SqlConfiguration());
}

builder.Services.AddReverseProxy().LoadFromMemory(
    new[] { new RouteConfig { RouteId = "legacy", ClusterId = "legacy", Match = new RouteMatch { Path = "{**catch-all}" },
        Transforms = new[] { new Dictionary<string, string> { ["RequestHeaderOriginalHost"] = "true" } } } },
    new[] { new ClusterConfig { ClusterId = "legacy", Destinations = new Dictionary<string, DestinationConfig>
        { ["legacy"] = new DestinationConfig { Address = legacyUri.AbsoluteUri } } } });
builder.Services.AddScoped<ISurveyResponseRepository, SurveyResponseRepository>();

var app = builder.Build();
app.Use(async (context, next) =>
{
    if (!context.Request.IsHttps)
    {
        await WriteJson(context, StatusCodes.Status400BadRequest, "HTTPS is required.");
        return;
    }

    if (!enabled || !HttpMethods.IsPost(context.Request.Method) ||
        !context.Request.Path.Equals("/api/SurveyResponse", StringComparison.OrdinalIgnoreCase) ||
        context.Request.Headers.Accept.Count != 1 ||
        !string.Equals(context.Request.Headers.Accept[0], "application/json", StringComparison.OrdinalIgnoreCase) ||
        !IsSupportedContentType(context.Request, out var detectByteOrderMark))
    {
        await next();
        return;
    }

    var key = context.Request.Headers[SurveyApiAuthentication.HeaderName];
    if (key.Count != 1 || !SurveyApiAuthentication.IsAuthorized(
        ConfigurationManager.AppSettings[SurveyApiAuthentication.SharedKeySetting], key[0], true))
    {
        await WriteJson(context, StatusCodes.Status401Unauthorized, "Authentication failed.");
        return;
    }
    var surveyHeader = context.Request.Headers["SurveyId"];
    if (surveyHeader.Count != 1 || !Guid.TryParse(surveyHeader[0], out var surveyId))
    {
        await WriteJson(context, StatusCodes.Status400BadRequest, "A valid SurveyId header is required.");
        return;
    }

    var repository = context.RequestServices.GetRequiredService<ISurveyResponseRepository>();
    repository.SurveyId = surveyId;
    var info = repository.GetSurveyInfoById(surveyHeader[0]);
    if (info == null)
    {
        await WriteJson(context, StatusCodes.Status401Unauthorized, "Authentication failed.");
        return;
    }

    context.Request.EnableBuffering();
    using var reader = new StreamReader(context.Request.Body, Encoding.UTF8, detectByteOrderMark,
        bufferSize: 1024, leaveOpen: true);
    var body = await reader.ReadToEndAsync(context.RequestAborted);
    context.Request.Body.Position = 0;
    var strictEncoding = Encoding.GetEncoding(reader.CurrentEncoding.CodePage,
        EncoderFallback.ExceptionFallback, DecoderFallback.ExceptionFallback);
    try
    {
        using var validator = new StreamReader(context.Request.Body, strictEncoding,
            detectEncodingFromByteOrderMarks: false, bufferSize: 1024, leaveOpen: true);
        var buffer = new char[1024];
        while (await validator.ReadAsync(buffer.AsMemory(), context.RequestAborted) != 0) { }
    }
    catch (DecoderFallbackException)
    {
        // Legacy and modern runtimes replace malformed byte sequences differently.
        app.Logger.LogDebug("Forwarding a request with an invalid body encoding to the legacy host.");
        context.Request.Body.Position = 0;
        await next();
        return;
    }
    Dictionary<string, string> answers;
    try
    {
        answers = JsonConvert.DeserializeObject<Dictionary<string, string>>(body, new JsonSerializerSettings
        {
            NullValueHandling = NullValueHandling.Ignore,
            MissingMemberHandling = MissingMemberHandling.Ignore
        });
    }
    catch (JsonException error)
    {
        await WriteJson(context, StatusCodes.Status415UnsupportedMediaType, error.Message);
        return;
    }

    if (answers == null)
    {
        context.Request.Body.Position = 0;
        await next();
        return;
    }

    var item = answers.FirstOrDefault(x => x.Key.ToLower() == "responseid" || x.Key.ToLower() == "id");
    if (item.Value == null)
    {
        await WriteJson(context, StatusCodes.Status415UnsupportedMediaType, "Response not generated");
        return;
    }
    var result = repository.SetSurveyAnswer(new SurveyAnswerModel
    {
        SurveyId = surveyId,
        OrgKey = info.OrganizationKey,
        PublisherKey = info.UserPublishKey,
        SurveyQuestionAnswerListField = answers
    });
    if (result.SurveyResponseID == null)
    {
        app.Logger.LogWarning("Survey response insertion returned no response ID.");
        await WriteJson(context, StatusCodes.Status403Forbidden, "Response not generated");
        return;
    }
    var request = context.Request;
    context.Response.Headers.Location = $"{request.Scheme}://{request.Host}{request.PathBase}{request.Path}/{Uri.EscapeDataString(result.SurveyResponseID)}";
    await WriteJson(context, StatusCodes.Status201Created, result);
});
app.MapReverseProxy();
app.Run();

static Task WriteJson(HttpContext context, int status, object value)
{
    context.Response.StatusCode = status;
    context.Response.ContentType = "application/json; charset=utf-8";
    return context.Response.WriteAsync(JsonConvert.SerializeObject(value), context.RequestAborted);
}

static bool IsSupportedContentType(HttpRequest request, out bool detectByteOrderMark)
{
    detectByteOrderMark = false;
    if (request.Headers.ContainsKey("Content-Encoding") ||
        !MediaTypeHeaderValue.TryParse(request.ContentType, out var contentType) ||
        !string.Equals(contentType.MediaType, "application/json", StringComparison.OrdinalIgnoreCase))
        return false;
    if (string.IsNullOrEmpty(contentType.CharSet))
    {
        // Legacy HttpContent detects a BOM only when no charset is declared.
        detectByteOrderMark = true;
        return true;
    }
    return string.Equals(contentType.CharSet, "utf-8", StringComparison.OrdinalIgnoreCase);
}

public sealed class SqlConfiguration : DbConfiguration
{
    public SqlConfiguration()
    {
        SetProviderServices("System.Data.SqlClient", SqlProviderServices.Instance);
        SetProviderFactory("System.Data.SqlClient", SqlClientFactory.Instance);
    }

    public partial class Program { }
}
