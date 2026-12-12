namespace PlaybookAgent;

/// <summary>Request body of POST /api/ask (contract in docs/architecture.md, section 4.5).</summary>
public sealed record AskRequest(string? Question, string? Index, bool Evaluation = false);

/// <summary>Response body of POST /api/ask.</summary>
public sealed record AskResponse(string Answer, bool Refused, IReadOnlyList<Citation> Citations);

/// <summary>A page and heading the answer is based on. Url is relative to the site root.</summary>
public sealed record Citation(string Page, string Heading, string Url);

/// <summary>One chunk of the search index (fields written by the F9a stage of the pipeline).</summary>
public sealed record PlaybookChunk(
    string Page,
    string Url,
    string Anchor,
    string Title,
    string Heading,
    string HeadingPath,
    int Part,
    string Content,
    string? PlaybookId,
    string? Category,
    string? Severity);
