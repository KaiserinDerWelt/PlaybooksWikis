using Azure.AI.OpenAI;
using Azure.Core;
using Azure.Search.Documents;
using Azure.Search.Documents.Models;
using Microsoft.Extensions.Options;
using OpenAI.Embeddings;

namespace PlaybookAgent;

/// <summary>Read access to a playbook search index built by the pipeline (F9a).</summary>
public interface IPlaybookSearch
{
    /// <summary>Hybrid search: keyword plus vector, merged by the service (same query shape as the F9b reference query).</summary>
    Task<IReadOnlyList<PlaybookChunk>> SearchAsync(string indexName, string query, string? category, int top, CancellationToken cancellationToken);

    /// <summary>All chunks of one page. Order is not guaranteed; Part orders the chunks of one section.</summary>
    Task<IReadOnlyList<PlaybookChunk>> GetPageAsync(string indexName, string page, CancellationToken cancellationToken);
}

public sealed class AzurePlaybookSearch(TokenCredential credential, AzureOpenAIClient openAI, IOptions<AgentOptions> options) : IPlaybookSearch
{
    private static readonly string[] Fields =
        ["page", "url", "anchor", "title", "heading", "headingPath", "part", "content", "playbookId", "category", "severity"];

    private readonly AgentOptions _options = options.Value;
    private readonly EmbeddingClient _embeddings = openAI.GetEmbeddingClient(options.Value.EmbeddingDeployment);

    public async Task<IReadOnlyList<PlaybookChunk>> SearchAsync(string indexName, string query, string? category, int top, CancellationToken cancellationToken)
    {
        OpenAIEmbedding embedding = (await _embeddings.GenerateEmbeddingAsync(query,
            new EmbeddingGenerationOptions { Dimensions = _options.EmbeddingDimensions }, cancellationToken)).Value;

        var searchOptions = new SearchOptions
        {
            Size = top,
            Filter = string.IsNullOrWhiteSpace(category) ? null : SearchFilter.Create($"category eq {category}"),
            VectorSearch = new VectorSearchOptions
            {
                Queries = { new VectorizedQuery(embedding.ToFloats()) { KNearestNeighborsCount = 50, Fields = { "contentVector" } } },
            },
        };
        foreach (var f in Fields) searchOptions.Select.Add(f);
        return await RunAsync(indexName, query, searchOptions, cancellationToken);
    }

    public async Task<IReadOnlyList<PlaybookChunk>> GetPageAsync(string indexName, string page, CancellationToken cancellationToken)
    {
        var searchOptions = new SearchOptions { Size = 100, Filter = SearchFilter.Create($"page eq {page}") };
        foreach (var f in Fields) searchOptions.Select.Add(f);
        return await RunAsync(indexName, "*", searchOptions, cancellationToken);
    }

    private async Task<IReadOnlyList<PlaybookChunk>> RunAsync(string indexName, string query, SearchOptions searchOptions, CancellationToken cancellationToken)
    {
        var client = new SearchClient(new Uri(_options.SearchEndpoint), indexName, credential);
        SearchResults<SearchDocument> results = await client.SearchAsync<SearchDocument>(query, searchOptions, cancellationToken);
        var chunks = new List<PlaybookChunk>();
        await foreach (SearchResult<SearchDocument> r in results.GetResultsAsync().WithCancellation(cancellationToken))
        {
            var d = r.Document;
            chunks.Add(new PlaybookChunk(
                Page: d.GetString("page"), Url: d.GetString("url"), Anchor: d.GetString("anchor") ?? "",
                Title: d.GetString("title"), Heading: d.GetString("heading"), HeadingPath: d.GetString("headingPath"),
                Part: d.GetInt32("part") ?? 1, Content: d.GetString("content"),
                PlaybookId: d.GetString("playbookId"), Category: d.GetString("category"), Severity: d.GetString("severity")));
        }
        return chunks;
    }
}
