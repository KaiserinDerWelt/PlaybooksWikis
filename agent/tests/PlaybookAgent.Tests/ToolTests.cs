namespace PlaybookAgent.Tests;

public class ToolTests
{
    [Fact]
    public void Joined_parts_drop_the_paragraph_repeated_for_overlap()
    {
        var joined = PlaybookTools.JoinParts(["A\n\nB", "B\n\nC", "C\n\nD"]);
        Assert.Equal("A\n\nB\n\nC\n\nD", joined);
    }

    [Theory]
    [InlineData("phishing/credential-phishing-link.md", "../account-compromise/mfa-fatigue.md", "account-compromise/mfa-fatigue.md")]
    [InlineData("phishing/a.md", "b.md#triage", "phishing/b.md")]
    [InlineData("phishing/a.md", "../ransomware/contenci%C3%B3n.md", "ransomware/contención.md")]
    [InlineData("phishing/a.md", "https://attack.mitre.org/techniques/T1566/", null)]
    [InlineData("phishing/a.md", "#containment", null)]
    [InlineData("phishing/a.md", "../../outside.md", null)]
    public void Related_links_resolve_to_site_pages(string from, string href, string? expected) =>
        Assert.Equal(expected, PlaybookTools.ResolvePage(from, href));

    [Fact]
    public async Task List_related_returns_linked_pages_but_does_not_make_them_citable()
    {
        var related = Samples.Chunk("phishing/a.md", "Related playbooks",
            "- [MFA fatigue](../account-compromise/mfa-fatigue.md)\n- [ATT&CK](https://attack.mitre.org/)\n- [MFA fatigue](../account-compromise/mfa-fatigue.md)");
        var tools = new PlaybookTools(new FakeSearch(related), 8);
        var context = new ToolContext("idx");
        var result = await tools.ExecuteAsync(new ToolCall("1", "list_related", """{"page":"phishing/a.md"}"""), context, default);
        Assert.Equal("- account-compromise/mfa-fatigue.md: MFA fatigue", result);
        Assert.Empty(context.Retrieved);
    }

    [Fact]
    public async Task Get_section_joins_parts_in_order_and_makes_the_section_citable()
    {
        var search = new FakeSearch(
            Samples.Chunk("p.md", "Triage", "Second\n\nThird", part: 2),
            Samples.Chunk("p.md", "Triage", "First\n\nSecond", part: 1),
            Samples.Chunk("p.md", "Detection", "Other"));
        var context = new ToolContext("idx");
        var result = await new PlaybookTools(search, 8).ExecuteAsync(new ToolCall("1", "get_section", """{"page":"p.md","heading":"triage"}"""), context, default);
        Assert.Contains("First\n\nSecond\n\nThird", result);
        Assert.DoesNotContain("Other", result);
        Assert.True(context.Retrieved.ContainsKey(("p.md", "Triage")));
    }

    [Fact]
    public async Task Draft_note_only_formats_text()
    {
        var result = await new PlaybookTools(new FakeSearch(), 8).ExecuteAsync(
            new ToolCall("1", "draft_incident_note", """{"summary":"MFA fatigue","page":"account-compromise/mfa-fatigue.md","steps":["Reset password","Revoke sessions"]}"""),
            new ToolContext("idx"), default);
        Assert.StartsWith("DRAFT incident note (not submitted)", result);
        Assert.Contains("- Revoke sessions", result);
    }

    [Theory]
    [InlineData("unknown_tool", "{}", "Error: unknown tool")]
    [InlineData("search_playbooks", "not json", "Error: arguments are not valid JSON")]
    [InlineData("get_section", """{"page":"p.md"}""", "Error: page and heading are required")]
    public async Task Bad_tool_calls_return_errors_to_the_model(string name, string args, string expected)
    {
        var result = await new PlaybookTools(new FakeSearch(), 8).ExecuteAsync(new ToolCall("1", name, args), new ToolContext("idx"), default);
        Assert.StartsWith(expected, result);
    }
}
