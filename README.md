**English** | [Deutsch](README.de.md)

# PlaybooksWikis

A pipeline that publishes Markdown incident-response playbooks as a private static site on Azure App
Service, restricted to members of a SOC group connecting from Azure Virtual Desktop. Phase 1 adds a
question-answering agent that answers analyst questions from the playbooks and cites the section it used.
Phase 2 (roadmap) suggests playbooks for Microsoft Sentinel incidents.

Two kinds of "agent" appear in this repository: the **pipeline agent** is the self-hosted Azure Pipelines
machine that runs the publishing module, and the **agent API** is the question-answering service.

This repository is a reference implementation. Nothing in it is deployed and no pipeline runs from it.
Content under `samples/` is fictional and must not be used as operational guidance.

![Target architecture](docs/images/target-architecture.png)

## Contents

| Path | Description |
| --- | --- |
| `src/PlaybookSite/` | PowerShell module. Exports `Publish-PlaybookSite`, `Invoke-PlaybookRollback`, `Publish-PlaybookAgent` and `ConvertTo-PlaybookSlug`. |
| `tests/PlaybookSite.Tests.ps1` | Pester 5 suite: unit tests for the pure functions, plus `Integration` tests that build the sample set offline and run the failing cases. |
| `config/playbooksite.config.json` | Sample configuration. Azure values are `${VAR}` placeholders resolved from the environment. |
| `config/negative-*.config.json` | Configurations for the failing test cases in `samples/negative/`. |
| `pipelines/publish-playbooks.yml` | Azure Pipelines definition for the content: offline validation on pull requests, deployment from `main`. Reference only. |
| `pipelines/agent-api.yml` | Azure Pipelines definition for the agent API: tests on pull requests, deployment from `main`. Triggers on `agent/` only. Reference only. |
| `agent/` | Agent API: ASP.NET Core on .NET 10 and its xUnit tests. See [agent/README.md](agent/README.md). |
| `samples/playbooks/` | 50 fictional playbooks in 10 categories, mapped to MITRE ATT&CK and structured on the NIST SP 800-61 lifecycle. |
| `samples/eval/` | Evaluation set for the agent: 60 questions in `golden-questions.jsonl`. |
| `samples/negative/` | Inputs that must stop a run: planted secrets and a name collision. |
| `docs/architecture.md` | Architecture, pipeline stages, agent design, operational requirements. |
| `docs/task-definition.md` | Requirements, acceptance criteria, risks and decision log. |
| `infra/` | Bicep templates for the SOC resource group and the network pieces. See [infra/README.md](infra/README.md). |
| `pipelines/infra.yml` | Azure Pipelines definition for the infrastructure: template tests on pull requests, what-if and approved deployment from `main`. Reference only. |
| `tests/Infra.Tests.ps1` | Pester tests over the compiled Bicep templates (tag `Infra`); skipped without the Bicep CLI. |
| `docs/plans/` | One plan per feature, written before the feature is built. |

## Pipeline overview

`Publish-PlaybookSite` runs a fixed sequence of stages. Each stage feeds the next, and any error stops
the run before deployment (fail-closed). A report is written on every run, including failed ones.

| Stage | Purpose |
| --- | --- |
| F1 Inventory | Enumerate and hash source files |
| F2 NormalizeNames | Map file and folder names to URL-safe slugs; reject collisions |
| F3 NormalizeContent | Convert to UTF-8/LF, validate front matter, add a missing H1; reject scripts and other active content |
| F4 LinksAndAssets | Rewrite relative links and images to site paths; reject unresolved targets |
| F5 SecretScan | Pattern-based detection of credentials, tokens, internal IPs and host names |
| F6 Navigation | Generate `mkdocs.yml`, navigation, home page and `web.config` |
| F7 Build | `mkdocs build --strict`, Content Security Policy, content manifest, zip package |
| F8 Diff | Compare the manifest with the one in production |
| F9 Preflight | Read-only verification of network, authentication and Entra assignment settings, and of the search and Azure OpenAI services the agent depends on |
| F9a Index | Chunk pages by heading, embed new or changed chunks, build the release's Azure AI Search index |
| F9b Evaluate | Run the evaluation set against the new index (and the agent API, once configured); fail below any threshold |
| F10 Deploy | Zip deploy to the staging slot, smoke test, slot swap, production smoke test; switch the agent API to the release's index; delete release indexes no longer needed |
| F11 Report | `report.json` and `report.md`; never contains page content or secret values |

Stage details and the checks performed by F9 are in [docs/architecture.md](docs/architecture.md).

## Requirements

- PowerShell 7.4 or later
- Pester 5.5 or later
- Python 3 with the packages in `requirements.txt` (MkDocs 1.6, Material for MkDocs 9.7)
- Node.js 22 or later, for the chat panel tests only (`node --test "tests/chat/*.test.mjs"`)
- For stages F8 to F10 only: Az.Accounts and Az.Websites, and an authenticated Azure context
- For F9a: an Azure AI Search service and an Azure OpenAI embedding deployment, reachable from the pipeline agent
- For the agent API: .NET 10 SDK
- For the infrastructure templates and their tests: Bicep CLI

## Usage

Run the tests:

```powershell
Invoke-Pester ./tests
```

Integration tests that need a site build are skipped if `python -m mkdocs` is unavailable.

Run the agent API tests:

```shell
dotnet test agent/PlaybookAgent.sln
```

Run stages F1 to F7 locally, without Azure access:

```powershell
Import-Module ./src/PlaybookSite/PlaybookSite.psd1
Publish-PlaybookSite -ConfigPath ./config/playbooksite.config.json -Offline
```

Output is written under `workPath` (`.work/` with the sample configuration): the built site in
`.work/site`, the package in `.work/site.zip` and the report in `.work/report`. The work folder is
cleared at the start of each run and must not overlap `sourcePath`.

Other run modes:

| Command | Behaviour |
| --- | --- |
| `Publish-PlaybookSite -ConfigPath <path> -WhatIf` | Runs F1 to F8 and reports what would be deployed |
| `Publish-PlaybookSite -ConfigPath <path> -StopAfter <stage>` | Stops after the named stage |
| `Publish-PlaybookSite -ConfigPath <path>` | Full run, including indexing and evaluation; skips them and deployment if content and index settings match production |
| `Publish-PlaybookSite -ConfigPath <path> -Force` | Full run; deploys even if the content is unchanged |
| `Invoke-PlaybookRollback -ConfigPath <path>` | Swaps the staging slot (previous release) back into production and switches the agent API back to that release's index |
| `Publish-PlaybookAgent -ConfigPath <path> -PackagePath <zip>` | Deploys an agent API package to the agent's staging slot, checks health, swaps it into production |

`-ReportPath` overrides the report location. The function returns an object with `Result`,
`ContentHash`, `Errors`, `Warnings` and `ReportPath`; `Result` is one of `ValidatedOffline`, `WhatIf`,
`NoChanges`, `Deployed`, `StoppedAfter<Stage>` or `Failed`.

## Configuration

Relative paths in the configuration file are resolved against the file's own folder. Strings of the
form `${NAME}` are replaced with the value of the environment variable `NAME`. Unresolved placeholders
are allowed for offline runs; the Azure stages refuse to start while any remain.

| Variable | Used for |
| --- | --- |
| `AZURE_SUBSCRIPTION_ID` | Subscription that hosts the site |
| `AZURE_TENANT_ID` | Entra tenant ID |
| `AZURE_RESOURCE_GROUP` | Resource group of the web app |
| `PLAYBOOK_SITE_APP_NAME` | App Service app name |
| `PLAYBOOK_SITE_AUTH_CLIENT_ID` | Client ID of the Entra app registration used by App Service authentication |
| `PLAYBOOK_SOC_GROUP_OBJECT_ID` | Object ID of the only group permitted on that app |
| `PLAYBOOK_SEARCH_ENDPOINT` | Azure AI Search endpoint, `https://<service>.search.windows.net` |
| `PLAYBOOK_OPENAI_ENDPOINT` | Azure OpenAI endpoint (Central US, checked against `openai.location`), `https://<resource>.openai.azure.com` |
| `PLAYBOOK_EMBEDDING_DEPLOYMENT` | Name of the embedding model deployment |
| `PLAYBOOK_AGENT_APP_NAME` | App Service app name of the agent API (see the `agent` section below) |

`AZURE_CLIENT_ID` is not used for the App Service authentication app because Azure Identity libraries
interpret it as the identity of the calling process.

The `evaluation` section sets the evaluation set path, the agent API endpoint (empty until the agent API is
deployed), the token audience for calls to the agent (`api://<client id>` of the site's Entra app), and the
gate thresholds.

The `agent` section names the agent API app and its staging slot, how long F10 waits for the agent to
report the new index (`healthTimeoutSeconds`), and the evaluation question F10 asks to confirm the switch
(`smokeQuestionId`). Before the agent API is deployed, set `appName` to an empty string: F10 then skips the
switch with a warning. An unset `PLAYBOOK_AGENT_APP_NAME` stops remote runs, like any other placeholder.

Pipeline runs must not overlap: set an exclusive lock on the `soc-playbooks-prod` environment, so index
clean-up cannot delete an index that another run is still evaluating.

The `chat` section turns on the chat panel (`enabled`, default false) and sets the agent URL the browser
calls (`agentEndpoint`, default `evaluation.agentEndpoint`). Keep it disabled until the token and CORS
behaviour is confirmed in a test environment; see [docs/architecture.md §4.10](docs/architecture.md#410-chat-panel).

Secret-scan findings can be suppressed individually by adding their fingerprint (shown in the report)
to `secretScan.allowlist`, after review confirms a false positive.

## Status

| Item | State |
| --- | --- |
| Module, stages F1 to F11 | Implemented; not yet run against Azure |
| Pester tests | Implemented; 106 tests passing |
| Agent API | Implemented; 33 xUnit tests passing; not yet deployed |
| Agent API pipeline (`agent-api.yml`) | Written (reference only) |
| Agent index switch and index clean-up (F10) | Implemented; not yet run against Azure |
| Site chat panel | Built, with 9 Node tests; disabled until its authentication is confirmed in a test environment |
| Architecture and task definition | Written |
| Sample playbooks (50) and evaluation set (60 questions) | Complete; the sample set builds offline with no errors |
| Search indexing (F9a) | Implemented; not yet run against Azure |
| Evaluation gate (F9b) | Implemented; gates retrieval only until `evaluation.agentEndpoint` is set; not yet run against Azure |
| Bicep templates for the resource group | Written, with pipeline and 10 template tests; not yet deployed |
| Microsoft Sentinel triage (phase 2) | Not started |

## Security

Do not commit real playbooks, tenant or subscription identifiers, or credentials. Keep GitHub secret
scanning and push protection enabled. Test fixtures for the secret scanner use fabricated values.

## License

No license has been granted. All rights reserved.
