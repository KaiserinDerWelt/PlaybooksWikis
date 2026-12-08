using System.Collections.Concurrent;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;

namespace PlaybookAgent.Tests;

public static class Samples
{
    public static PlaybookChunk Chunk(string page, string heading, string content, int part = 1, string anchor = "") =>
        new(page, page.Replace(".md", "/"), anchor == "" ? heading.ToLowerInvariant().Replace(' ', '-') : anchor,
            "Title of " + page, heading, heading, part, content, "PB-TST-001", "Phishing", "High");
}

/// <summary>Search fake: a fixed set of chunks; records which index each call used.</summary>
public sealed class FakeSearch(params PlaybookChunk[] chunks) : IPlaybookSearch
{
    public ConcurrentQueue<string> IndexesUsed { get; } = new();

    public Task<IReadOnlyList<PlaybookChunk>> SearchAsync(string indexName, string query, string? category, int top, CancellationToken cancellationToken)
    {
        IndexesUsed.Enqueue(indexName);
        return Task.FromResult<IReadOnlyList<PlaybookChunk>>(chunks.Where(c => category is null || c.Category == category).Take(top).ToList());
    }

    public Task<IReadOnlyList<PlaybookChunk>> GetPageAsync(string indexName, string page, CancellationToken cancellationToken)
    {
        IndexesUsed.Enqueue(indexName);
        return Task.FromResult<IReadOnlyList<PlaybookChunk>>(chunks.Where(c => c.Page == page).Reverse().ToList());
    }
}

/// <summary>Model fake: returns scripted turns in order (the last one repeats) and records what it was sent.</summary>
public sealed class ScriptedModel(params ModelTurn[] turns) : IChatModel
{
    private int _next;
    public List<IReadOnlyList<AgentMessage>> Requests { get; } = [];
    public List<int> ToolCountPerRequest { get; } = [];

    public Task<ModelTurn> CompleteAsync(IReadOnlyList<AgentMessage> messages, IReadOnlyList<ToolDefinition> tools,
        string finalAnswerJsonSchema, CancellationToken cancellationToken)
    {
        lock (Requests)
        {
            Requests.Add(messages.ToList());
            ToolCountPerRequest.Add(tools.Count);
            return Task.FromResult(turns[Math.Min(_next++, turns.Length - 1)]);
        }
    }

    public static ModelTurn Calls(params ToolCall[] calls) => new(calls, null, 100, 10);
    public static ModelTurn Final(string json) => new([], json, 200, 50);
}

public sealed class CapturingLoggerProvider : ILoggerProvider
{
    public ConcurrentQueue<string> Messages { get; } = new();
    public ILogger CreateLogger(string categoryName) => new Logger(Messages);
    public void Dispose() { }

    private sealed class Logger(ConcurrentQueue<string> sink) : ILogger
    {
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;
        public bool IsEnabled(LogLevel logLevel) => true;
        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter) =>
            sink.Enqueue(formatter(state, exception));
    }
}

/// <summary>The real app with Azure replaced by fakes.</summary>
public sealed class AgentFactory(IChatModel model, IPlaybookSearch search, int requestsPerMinute = 20) : WebApplicationFactory<Program>
{
    public const string PipelineId = "11111111-1111-1111-1111-111111111111";
    public const string AnalystId = "22222222-2222-2222-2222-222222222222";
    public CapturingLoggerProvider Logs { get; } = new();

    protected override void ConfigureWebHost(IWebHostBuilder builder)
    {
        builder.UseSetting("Agent:SearchEndpoint", "https://search.example");
        builder.UseSetting("Agent:LiveIndexName", "playbooks-live");
        builder.UseSetting("Agent:OpenAIEndpoint", "https://openai.example");
        builder.UseSetting("Agent:ChatDeployment", "chat");
        builder.UseSetting("Agent:EmbeddingDeployment", "embedding");
        builder.UseSetting("Agent:PipelinePrincipalIds:0", PipelineId);
        builder.UseSetting("Agent:RequestsPerMinute", requestsPerMinute.ToString());
        builder.ConfigureLogging(l => l.AddProvider(Logs));
        builder.ConfigureTestServices(services =>
        {
            services.AddSingleton(model);
            services.AddSingleton(search);
        });
    }

    public HttpClient ClientFor(string? principalId)
    {
        var client = CreateClient();
        if (principalId is not null) client.DefaultRequestHeaders.Add("X-MS-CLIENT-PRINCIPAL-ID", principalId);
        return client;
    }
}
