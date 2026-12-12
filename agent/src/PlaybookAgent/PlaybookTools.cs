using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace PlaybookAgent;

/// <summary>State of one request: which index to read, and which sections the tools actually returned.</summary>
public sealed class ToolContext(string indexName)
{
    public string IndexName { get; } = indexName;

    /// <summary>Sections returned to the model, keyed by page and heading. Only these may be cited.</summary>
    public Dictionary<(string Page, string Heading), Citation> Retrieved { get; } = new();

    public List<string> ToolCalls { get; } = [];

    internal void Remember(PlaybookChunk chunk)
    {
        var url = string.IsNullOrEmpty(chunk.Anchor) ? chunk.Url : $"{chunk.Url}#{chunk.Anchor}";
        Retrieved.TryAdd((chunk.Page, chunk.Heading), new Citation(chunk.Page, chunk.Heading, url));
    }
}

/// <summary>The four agent tools. All are read-only; draft_incident_note only formats text.</summary>
public sealed partial class PlaybookTools(IPlaybookSearch search, int searchResults)
{
    public static readonly IReadOnlyList<ToolDefinition> Definitions =
    [
        new("search_playbooks",
            "Search the incident-response playbooks. Returns excerpts with their page and heading.",
            """{"type":"object","properties":{"query":{"type":"string","description":"What to look for, in plain words."},"category":{"type":["string","null"],"description":"Optional category, for example Phishing or Ransomware."}},"required":["query","category"],"additionalProperties":false}"""),
        new("get_section",
            "Return the full text of one section of a playbook, to quote its steps exactly.",
            """{"type":"object","properties":{"page":{"type":"string"},"heading":{"type":"string"}},"required":["page","heading"],"additionalProperties":false}"""),
        new("list_related",
            "List the playbooks a page links to as related or escalation targets.",
            """{"type":"object","properties":{"page":{"type":"string"}},"required":["page"],"additionalProperties":false}"""),
        new("draft_incident_note",
            "Format a draft ticket note for the analyst to review. It is not submitted anywhere.",
            """{"type":"object","properties":{"summary":{"type":"string"},"page":{"type":"string"},"steps":{"type":"array","items":{"type":"string"}}},"required":["summary","page","steps"],"additionalProperties":false}"""),
    ];

    public async Task<string> ExecuteAsync(ToolCall call, ToolContext context, CancellationToken cancellationToken)
    {
        context.ToolCalls.Add(call.Name);
        JsonElement args;
        try { args = JsonDocument.Parse(call.ArgumentsJson).RootElement; }
        catch (JsonException) { return "Error: arguments are not valid JSON."; }

        return call.Name switch
        {
            "search_playbooks" => await SearchAsync(Str(args, "query"), Str(args, "category"), context, cancellationToken),
            "get_section" => await GetSectionAsync(Str(args, "page"), Str(args, "heading"), context, cancellationToken),
            "list_related" => await ListRelatedAsync(Str(args, "page"), context, cancellationToken),
            "draft_incident_note" => DraftNote(Str(args, "summary"), Str(args, "page"),
                args.TryGetProperty("steps", out var s) && s.ValueKind == JsonValueKind.Array ? s.EnumerateArray().Select(e => e.GetString() ?? "").ToArray() : []),
            _ => $"Error: unknown tool '{call.Name}'.",
        };
    }

    private async Task<string> SearchAsync(string? query, string? category, ToolContext context, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(query)) return "Error: query is required.";
        var chunks = await search.SearchAsync(context.IndexName, query, string.IsNullOrWhiteSpace(category) ? null : category, searchResults, ct);
        if (chunks.Count == 0) return "No playbook excerpts matched.";
        var sb = new StringBuilder();
        foreach (var c in chunks)
        {
            context.Remember(c);
            sb.Append(Excerpt(c, c.Content));
        }
        return sb.ToString();
    }

    private async Task<string> GetSectionAsync(string? page, string? heading, ToolContext context, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(page) || string.IsNullOrWhiteSpace(heading)) return "Error: page and heading are required.";
        var parts = (await search.GetPageAsync(context.IndexName, page, ct))
            .Where(c => string.Equals(c.Heading, heading, StringComparison.OrdinalIgnoreCase))
            .OrderBy(c => c.Part)
            .ToList();
        if (parts.Count == 0) return $"No section '{heading}' found on page '{page}'.";
        context.Remember(parts[0]);
        return Excerpt(parts[0], JoinParts(parts.Select(p => p.Content).ToList()));
    }

    private async Task<string> ListRelatedAsync(string? page, ToolContext context, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(page)) return "Error: page is required.";
        var chunks = await search.GetPageAsync(context.IndexName, page, ct);
        var related = chunks
            .Where(c => c.Heading.Equals("Related playbooks", StringComparison.OrdinalIgnoreCase))
            .SelectMany(c => MarkdownLink().Matches(c.Content))
            .Select(m => (Title: m.Groups["text"].Value, Page: ResolvePage(page, m.Groups["href"].Value)))
            .Where(r => r.Page is not null)
            .DistinctBy(r => r.Page)
            .ToList();
        if (related.Count == 0) return $"Page '{page}' lists no related playbooks.";
        return string.Join('\n', related.Select(r => $"- {r.Page}: {r.Title}"));
    }

    private static string DraftNote(string? summary, string? page, string[] steps)
    {
        var sb = new StringBuilder("DRAFT incident note (not submitted)\n");
        sb.Append("Summary: ").Append(summary).Append('\n');
        sb.Append("Playbook: ").Append(page).Append('\n');
        sb.Append("Steps taken:\n");
        foreach (var step in steps) sb.Append("- ").Append(step).Append('\n');
        return sb.ToString();
    }

    /// <summary>Wraps playbook text as quoted data. A closing tag inside the content is neutralised.</summary>
    internal static string Excerpt(PlaybookChunk c, string content)
    {
        var safe = content.Replace("</playbook_excerpt", "&lt;/playbook_excerpt", StringComparison.OrdinalIgnoreCase);
        return $"<playbook_excerpt page=\"{c.Page}\" heading=\"{c.Heading}\" title=\"{c.Title}\" playbook_id=\"{c.PlaybookId}\" severity=\"{c.Severity}\">\n{safe}\n</playbook_excerpt>\n";
    }

    /// <summary>Joins the parts of a long section, removing the paragraph each continuation repeats for overlap.</summary>
    internal static string JoinParts(IReadOnlyList<string> parts)
    {
        var sb = new StringBuilder(parts[0]);
        for (int i = 1; i < parts.Count; i++)
        {
            var previousLast = parts[i - 1].Split("\n\n")[^1];
            var current = parts[i];
            if (current.StartsWith(previousLast + "\n\n", StringComparison.Ordinal)) current = current[(previousLast.Length + 2)..];
            sb.Append("\n\n").Append(current);
        }
        return sb.ToString();
    }

    /// <summary>Resolves a relative Markdown link on a page to a site page path, or null for external or non-page links.</summary>
    internal static string? ResolvePage(string fromPage, string href)
    {
        if (href.Contains("://", StringComparison.Ordinal) || href.StartsWith('#')) return null;
        var path = href.Split('#')[0];
        if (!path.EndsWith(".md", StringComparison.OrdinalIgnoreCase)) return null;
        var segments = new List<string>(fromPage.Split('/')[..^1]);
        foreach (var part in Uri.UnescapeDataString(path).Split('/'))
        {
            if (part is "" or ".") continue;
            if (part == "..") { if (segments.Count == 0) return null; segments.RemoveAt(segments.Count - 1); }
            else segments.Add(part);
        }
        return string.Join('/', segments);
    }

    private static string? Str(JsonElement args, string name) =>
        args.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

    [GeneratedRegex(@"\[(?<text>[^\]]+)\]\((?<href>[^)\s]+)\)")]
    private static partial Regex MarkdownLink();
}
