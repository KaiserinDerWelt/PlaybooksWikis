using System.Net;
using System.Net.Http.Json;

namespace PlaybookAgent.Tests;

public class ApiTests
{
    private const string Question = "A user is getting MFA prompts they did not request. What should we do?";

    private static readonly PlaybookChunk Containment =
        Samples.Chunk("account-compromise/mfa-fatigue.md", "Containment", "1. Reset the password and revoke sessions.");

    private static ScriptedModel AnsweringModel() => new(
        ScriptedModel.Calls(new ToolCall("c1", "search_playbooks", """{"query":"mfa","category":null}""")),
        ScriptedModel.Final("""{"answer":"Reset the password and revoke sessions.","refused":false,"citations":[{"page":"account-compromise/mfa-fatigue.md","heading":"Containment"}]}"""));

    [Fact]
    public async Task Health_reports_the_live_index()
    {
        using var factory = new AgentFactory(AnsweringModel(), new FakeSearch(Containment));
        var body = await factory.ClientFor(AgentFactory.PipelineId).GetStringAsync("/api/health");
        Assert.Equal("""{"status":"ok","index":"playbooks-live"}""", body);
    }

    [Fact]
    public async Task Request_without_an_authenticated_principal_is_rejected()
    {
        using var factory = new AgentFactory(AnsweringModel(), new FakeSearch(Containment));
        var response = await factory.ClientFor(null).PostAsJsonAsync("/api/ask", new { question = Question });
        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
    }

    [Fact]
    public async Task Analyst_gets_an_answer_from_the_live_index_in_the_contract_shape()
    {
        var search = new FakeSearch(Containment);
        using var factory = new AgentFactory(AnsweringModel(), search);
        var response = await factory.ClientFor(AgentFactory.AnalystId).PostAsJsonAsync("/api/ask", new { question = Question });

        response.EnsureSuccessStatusCode();
        var body = await response.Content.ReadAsStringAsync();
        Assert.Contains("\"refused\":false", body);
        Assert.Contains("\"citations\":[{\"page\":\"account-compromise/mfa-fatigue.md\",\"heading\":\"Containment\",\"url\":\"account-compromise/mfa-fatigue/#containment\"}]", body);
        Assert.All(search.IndexesUsed, i => Assert.Equal("playbooks-live", i));
    }

    [Fact]
    public async Task Analyst_cannot_choose_an_index()
    {
        using var factory = new AgentFactory(AnsweringModel(), new FakeSearch(Containment));
        var response = await factory.ClientFor(AgentFactory.AnalystId).PostAsJsonAsync("/api/ask", new { question = Question, index = "playbooks-other" });
        Assert.Equal(HttpStatusCode.Forbidden, response.StatusCode);
    }

    [Fact]
    public async Task Pipeline_identity_can_evaluate_a_staging_index()
    {
        var search = new FakeSearch(Containment);
        using var factory = new AgentFactory(AnsweringModel(), search);
        var response = await factory.ClientFor(AgentFactory.PipelineId).PostAsJsonAsync("/api/ask",
            new { question = Question, index = "playbooks-1a2b3c4d5e6f", evaluation = true });
        response.EnsureSuccessStatusCode();
        Assert.All(search.IndexesUsed, i => Assert.Equal("playbooks-1a2b3c4d5e6f", i));
    }

    [Theory]
    [InlineData("Playbooks-Upper")]
    [InlineData("../other")]
    public async Task Invalid_index_names_are_rejected(string index)
    {
        using var factory = new AgentFactory(AnsweringModel(), new FakeSearch(Containment));
        var response = await factory.ClientFor(AgentFactory.PipelineId).PostAsJsonAsync("/api/ask", new { question = Question, index });
        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
    }

    [Fact]
    public async Task Empty_or_oversized_questions_are_rejected()
    {
        using var factory = new AgentFactory(AnsweringModel(), new FakeSearch(Containment));
        var client = factory.ClientFor(AgentFactory.AnalystId);
        Assert.Equal(HttpStatusCode.BadRequest, (await client.PostAsJsonAsync("/api/ask", new { question = "" })).StatusCode);
        Assert.Equal(HttpStatusCode.BadRequest, (await client.PostAsJsonAsync("/api/ask", new { question = new string('x', 2001) })).StatusCode);
    }

    [Fact]
    public async Task Analysts_are_rate_limited_but_the_pipeline_is_not()
    {
        using var factory = new AgentFactory(AnsweringModel(), new FakeSearch(Containment), requestsPerMinute: 2);
        var analyst = factory.ClientFor(AgentFactory.AnalystId);
        var codes = new List<HttpStatusCode>();
        for (int i = 0; i < 3; i++) codes.Add((await analyst.PostAsJsonAsync("/api/ask", new { question = Question })).StatusCode);
        Assert.Equal([HttpStatusCode.OK, HttpStatusCode.OK, HttpStatusCode.TooManyRequests], codes);

        var pipeline = factory.ClientFor(AgentFactory.PipelineId);
        for (int i = 0; i < 5; i++) (await pipeline.PostAsJsonAsync("/api/ask", new { question = Question, evaluation = true })).EnsureSuccessStatusCode();
    }

    [Fact]
    public async Task Telemetry_never_contains_question_or_answer_text_and_skips_pipeline_evaluations()
    {
        using var factory = new AgentFactory(AnsweringModel(), new FakeSearch(Containment));
        (await factory.ClientFor(AgentFactory.AnalystId).PostAsJsonAsync("/api/ask", new { question = Question })).EnsureSuccessStatusCode();
        (await factory.ClientFor(AgentFactory.PipelineId).PostAsJsonAsync("/api/ask", new { question = Question, evaluation = true })).EnsureSuccessStatusCode();

        var asks = factory.Logs.Messages.Where(m => m.StartsWith("Ask ", StringComparison.Ordinal)).ToList();
        var entry = Assert.Single(asks);
        Assert.Contains("pages=account-compromise/mfa-fatigue.md", entry);
        Assert.Contains("tools=search_playbooks", entry);
        Assert.All(factory.Logs.Messages, m =>
        {
            Assert.DoesNotContain("MFA prompts", m);
            Assert.DoesNotContain("Reset the password", m);
            Assert.DoesNotContain(AgentFactory.AnalystId, m);
        });
    }
}
