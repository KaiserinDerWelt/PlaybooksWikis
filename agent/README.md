# Playbook agent API

ASP.NET Core minimal API (.NET 10) that answers analyst questions from the playbook search index and cites
the page and heading each answer is based on. It is the agent described in
[docs/architecture.md §4](../docs/architecture.md#4-question-answering-agent-phase-1).

Released by [`pipelines/agent-api.yml`](../pipelines/agent-api.yml), separately from the playbook content.
Not yet run against Azure.

## Layout

| Path | Description |
| --- | --- |
| `src/PlaybookAgent/Program.cs` | Host, endpoints, rate limiting, authentication check, telemetry |
| `src/PlaybookAgent/PlaybookAgentService.cs` | Tool loop, system prompt, cite-or-refuse validation |
| `src/PlaybookAgent/PlaybookTools.cs` | `search_playbooks`, `get_section`, `list_related`, `draft_incident_note` |
| `src/PlaybookAgent/PlaybookSearch.cs` | Azure AI Search access (hybrid query, page lookup) |
| `src/PlaybookAgent/ChatModel.cs` | Azure OpenAI chat adapter behind the `IChatModel` interface |
| `src/PlaybookAgent/Contracts.cs` | Request, response and index chunk types |
| `src/PlaybookAgent/AgentOptions.cs` | Configuration |
| `tests/PlaybookAgent.Tests/` | xUnit tests; Azure is replaced by fakes |

## Build and test

Requires the .NET 10 SDK.

```shell
dotnet test PlaybookAgent.sln
```

The tests need no Azure access. They run the real HTTP pipeline with a scripted model and an in-memory
search index, and cover authentication, index selection, rate limiting, cite-or-refuse, prompt-injection
handling and telemetry content.

## Endpoints

| Method and path | Description |
| --- | --- |
| `POST /api/ask` | Answers a question. Request and response format: [docs/architecture.md §4.5](../docs/architecture.md#45-agent-api-contract-used-by-f9b) |
| `GET /api/health` | Returns `{"status":"ok","index":"<LiveIndexName>"}`; the pipeline uses the index to confirm a restarted app answers from the expected index |

| Status | Meaning |
| --- | --- |
| 200 | Answer or refusal; check `refused` |
| 400 | Missing or oversized question, or invalid index name |
| 401 | No authenticated principal (App Service authentication not in front of the app) |
| 403 | An analyst tried to choose an index |
| 429 | Per-user rate limit reached |

## Configuration

App settings, all under the `Agent` section (`Agent__<Name>` as App Service settings). The app does not
start if a required setting is missing.

| Setting | Required | Default | Description |
| --- | --- | --- | --- |
| `SearchEndpoint` | Yes | | `https://<service>.search.windows.net` |
| `LiveIndexName` | Yes | | Index analysts are answered from. Written by the content pipeline (F10) after each release; must be a slot setting |
| `OpenAIEndpoint` | Yes | | `https://<resource>.openai.azure.com` (Central US) |
| `ChatDeployment` | Yes | | Chat model deployment name |
| `EmbeddingDeployment` | Yes | | Must be the deployment the pipeline indexes with |
| `EmbeddingDimensions` | | 1536 | Must match the pipeline's `openai.dimensions` |
| `PipelinePrincipalIds` | | none | Object IDs allowed to choose an index; exempt from the rate limit |
| `MaxToolRounds` | | 5 | Tool rounds per question before the agent refuses |
| `RequestsPerMinute` | | 20 | Per analyst, per app instance |
| `SearchResults` | | 8 | Excerpts returned by `search_playbooks` |
| `MaxQuestionLength` | | 2000 | Characters |

The chat deployment must support structured outputs (JSON schema response format) and tool calling.

## Identity and access

The app authenticates to Azure OpenAI and Azure AI Search with its system-assigned managed identity
(`DefaultAzureCredential`). It needs *Cognitive Services OpenAI User* on the Azure OpenAI resource and
*Search Index Data Reader* on the search service.

Callers are authenticated by App Service authentication with the same Entra app as the site. The app
reads the caller's object ID from the `X-MS-CLIENT-PRINCIPAL-ID` header that App Service authentication
sets, and rejects requests without it. Do not run the app without App Service authentication in front of
it. Setup for the pipeline identity is in [docs/architecture.md §4.6](../docs/architecture.md#46-pipeline-access-to-the-agent-api).

## Deployment

`pipelines/agent-api.yml` triggers on changes under `agent/`. It runs `dotnet test` on pull requests and on
`main`. From `main` it runs `dotnet publish -c Release`, zips the output and calls `Publish-PlaybookAgent`
from the `PlaybookSite` module:

```powershell
Publish-PlaybookAgent -ConfigPath ./config/playbooksite.config.json -PackagePath ./agent.zip
```

The function deploys the package to the agent app's staging slot (`agent.slot` in the configuration),
waits for `/api/health` on the slot, swaps the slot into production and checks production health.

`Agent__LiveIndexName` must be marked as a slot setting (deployment slot setting) on the agent app. The
swap then moves the code but not the index: production keeps the index the content pipeline set. The
content pipeline's F9 check 14 verifies this. Index switching after a content release, and switching back
on rollback, are described in
[docs/architecture.md §3.3](../docs/architecture.md#33-deployment-f10).

## Running locally

Running against Azure from a workstation needs network access to the private endpoints and an identity with
the roles above (`DefaultAzureCredential` picks up an Azure CLI or Visual Studio sign-in). Set the required
settings as environment variables, for example `Agent__SearchEndpoint`, then `dotnet run --project
src/PlaybookAgent`. Locally there is no App Service authentication, so send the principal header yourself;
never expose such an instance on a network.
