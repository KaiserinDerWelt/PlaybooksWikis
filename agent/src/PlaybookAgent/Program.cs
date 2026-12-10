using System.Text.RegularExpressions;
using System.Threading.RateLimiting;
using Azure.AI.OpenAI;
using Azure.Core;
using Azure.Identity;
using Microsoft.Extensions.Options;
using PlaybookAgent;

var builder = WebApplication.CreateBuilder(args);

builder.Services.AddOptions<AgentOptions>().Bind(builder.Configuration.GetSection(AgentOptions.Section)).ValidateDataAnnotations().ValidateOnStart();

// Azure clients use the app's managed identity; key authentication is disabled on both services.
builder.Services.AddSingleton<TokenCredential>(_ => new DefaultAzureCredential());
builder.Services.AddSingleton(sp => new AzureOpenAIClient(
    new Uri(sp.GetRequiredService<IOptions<AgentOptions>>().Value.OpenAIEndpoint), sp.GetRequiredService<TokenCredential>()));
builder.Services.AddSingleton<IChatModel, AzureOpenAIChatModel>();
builder.Services.AddSingleton<IPlaybookSearch, AzurePlaybookSearch>();
builder.Services.AddSingleton<PlaybookAgentService>();

builder.Services.AddRateLimiter(limiter =>
{
    limiter.RejectionStatusCode = StatusCodes.Status429TooManyRequests;
    limiter.AddPolicy("per-user", http =>
    {
        var options = http.RequestServices.GetRequiredService<IOptions<AgentOptions>>().Value;
        var principal = EasyAuth.PrincipalId(http.Request) ?? "anonymous";
        if (options.PipelinePrincipalIds.Contains(principal, StringComparer.OrdinalIgnoreCase))
        {
            return RateLimitPartition.GetNoLimiter(principal);
        }
        return RateLimitPartition.GetFixedWindowLimiter(principal, _ => new FixedWindowRateLimiterOptions
        {
            PermitLimit = options.RequestsPerMinute,
            Window = TimeSpan.FromMinutes(1),
            QueueLimit = 0,
        });
    });
});

var app = builder.Build();
app.UseRateLimiter();

// The pipeline polls this after it changes Agent__LiveIndexName (F10) to confirm the restarted app serves the new index.
app.MapGet("/api/health", (IOptions<AgentOptions> options) => Results.Ok(new { status = "ok", index = options.Value.LiveIndexName }));

app.MapPost("/api/ask", async (AskRequest request, HttpRequest http, PlaybookAgentService agent, IOptions<AgentOptions> options,
    ILogger<PlaybookAgentService> logger, CancellationToken cancellationToken) =>
{
    var settings = options.Value;

    // App Service authentication validates the token and sets this header; it removes any client-supplied copy.
    var principal = EasyAuth.PrincipalId(http);
    if (principal is null) return Results.Unauthorized();
    var isPipeline = settings.PipelinePrincipalIds.Contains(principal, StringComparer.OrdinalIgnoreCase);

    if (string.IsNullOrWhiteSpace(request.Question) || request.Question.Length > settings.MaxQuestionLength)
    {
        return Results.BadRequest(new { error = $"question is required and must be at most {settings.MaxQuestionLength} characters." });
    }
    if (request.Index is not null)
    {
        if (!isPipeline) return Results.Problem("Only the pipeline identity may choose an index.", statusCode: StatusCodes.Status403Forbidden);
        if (!EasyAuth.IsValidIndexName(request.Index)) return Results.BadRequest(new { error = "index is not a valid index name." });
    }

    var (response, telemetry) = await agent.AskAsync(request.Question, request.Index ?? settings.LiveIndexName, cancellationToken);

    // Content-free telemetry: never the question or answer text, never the user. Pipeline evaluations are excluded.
    if (!(isPipeline && request.Evaluation))
    {
        logger.LogInformation(
            "Ask {Outcome}: refused={Refused} citations={Citations} tools={ToolCalls} pages={RetrievedPages} tokensIn={InputTokens} tokensOut={OutputTokens} latencyMs={LatencyMs}",
            telemetry.Outcome, telemetry.Refused, telemetry.Citations, string.Join(',', telemetry.ToolCalls),
            string.Join(',', telemetry.RetrievedPages), telemetry.InputTokens, telemetry.OutputTokens, telemetry.LatencyMs);
    }
    return Results.Ok(response);
}).RequireRateLimiting("per-user");

app.Run();

/// <summary>Reads the identity App Service authentication (Easy Auth) attaches to the request.</summary>
public static partial class EasyAuth
{
    public static string? PrincipalId(HttpRequest request)
    {
        var value = request.Headers["X-MS-CLIENT-PRINCIPAL-ID"].ToString();
        return string.IsNullOrWhiteSpace(value) ? null : value;
    }

    public static bool IsValidIndexName(string name) => IndexName().IsMatch(name);

    [GeneratedRegex("^[a-z0-9][a-z0-9-]{0,127}$")]
    private static partial Regex IndexName();
}

public partial class Program;
