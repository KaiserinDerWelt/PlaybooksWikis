using System.ComponentModel.DataAnnotations;

namespace PlaybookAgent;

/// <summary>App settings under the "Agent" section (App Service: Agent__SearchEndpoint, and so on).</summary>
public sealed class AgentOptions
{
    public const string Section = "Agent";

    /// <summary>https://&lt;service&gt;.search.windows.net</summary>
    [Required] public string SearchEndpoint { get; set; } = "";

    /// <summary>Index analysts are answered from. The pipeline's Deploy stage updates it after the site swap.</summary>
    [Required] public string LiveIndexName { get; set; } = "";

    /// <summary>https://&lt;resource&gt;.openai.azure.com (Central US).</summary>
    [Required] public string OpenAIEndpoint { get; set; } = "";

    [Required] public string ChatDeployment { get; set; } = "";

    /// <summary>Must be the same deployment the pipeline used to build the index.</summary>
    [Required] public string EmbeddingDeployment { get; set; } = "";

    [Range(1, 3072)] public int EmbeddingDimensions { get; set; } = 1536;

    /// <summary>
    /// Entra object IDs of the pipeline identity. Only these principals may choose an index (F9b evaluation)
    /// or mark a request as an evaluation; they are also exempt from the per-user rate limit.
    /// </summary>
    public string[] PipelinePrincipalIds { get; set; } = [];

    [Range(1, 10)] public int MaxToolRounds { get; set; } = 5;

    [Range(1, 1000)] public int RequestsPerMinute { get; set; } = 20;

    [Range(1, 20)] public int SearchResults { get; set; } = 8;

    [Range(1, 10000)] public int MaxQuestionLength { get; set; } = 2000;
}
