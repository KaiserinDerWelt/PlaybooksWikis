# Plan: F9 checks for Azure AI Search, Azure OpenAI and the agent's configuration

| | |
| --- | --- |
| Status | In progress: implemented on the branch, pull request open; not yet run against Azure |
| Branch | `feature/f9-resource-checks` |
| Date | 2026-12-11 |
| Depends on | F9 Preflight, F9a Index, F10 (agent checks 12–14) |
| Related | [bicep-infra.md](bicep-infra.md) creates the settings these checks verify |

## 1. Goal

F9 verifies the site and agent apps before anything changes, but not the two services that hold the
playbook text and the model: Azure AI Search and Azure OpenAI. Architecture §7 lists this as a known
limitation. A search service with public access or API keys enabled would expose the whole index,
which contains every playbook section, without any of the site's controls.

This feature adds read-only checks for both services, plus checks that the agent app is configured
consistently with the pipeline (same search service, same embedding deployment). A mismatch there makes
the agent query an index with vectors from a different model, which fails silently as poor answers.

## 2. Current state

- `Test-PlaybookPreflight` checks 1–14 cover the subscription, tenant, site app, slot, publishing,
  authentication, Entra assignment and, since F10, the agent app.
- The configuration holds service **endpoints** (`search.endpoint`, `openai.endpoint`), not resource IDs.
- All resources are in `azure.resourceGroup` (requirement R3b).
- The pipeline identity has *Reader* on the resource group, which allows reading resource properties and
  role assignments. It cannot read keys, and these checks do not need them.

## 3. Decisions

| # | Decision | Alternatives considered | Reason |
| --- | --- | --- | --- |
| D1 | Find the resources from the endpoints: list `Microsoft.Search/searchServices` and `Microsoft.CognitiveServices/accounts` in the resource group and match the endpoint host. | New `resourceId` settings. | No new configuration, and a mismatch between endpoint and resource group is itself worth failing on. Custom-subdomain names on Azure OpenAI can differ from the resource name, so matching on `properties.endpoint` is more reliable than deriving the name. |
| D2 | Every check is an error, like checks 1–14. | Warnings for some. | F9 is the gate before anything changes; a check that only warns is ignored in practice. |
| D3 | The checks run when `search.enabled` is true; the agent consistency checks also need `agent.appName`. | Always run. | Without search, neither service is used. |
| D4 | Verify role assignments by role definition ID at the resource scope, including inherited assignments from the resource group. | Check only direct assignments. | Bicep may assign at either scope; inherited assignments are valid. Role names are not stable identifiers. |
| D5 | Check the region of the Azure OpenAI account against a new `openai.location` setting (default `centralus`, per the 2026-12-07 decision). | Hard-code Central US. | The decision may change; the region is also needed by the Bicep templates. |
| D6 | Do not check model quota or availability. | Query the quota API. | Quota is a capacity question for the first deployment, not a security control, and the API needs extra permissions. Remains a known limitation. |

## 4. Design

### 4.1 New checks

Numbered after the existing 14. When `search.enabled` is true:

| # | Check | Source |
| --- | --- | --- |
| 15 | The search service for `search.endpoint` exists in the resource group | ARM list, match `https://<name>.search.windows.net` |
| 16 | Search: public network access disabled | `properties.publicNetworkAccess` |
| 17 | Search: key authentication disabled | `properties.disableLocalAuth` |
| 18 | Search: approved private endpoint | `properties.privateEndpointConnections` |
| 19 | The Azure OpenAI account for `openai.endpoint` exists in the resource group, in `openai.location` | ARM list, match `properties.endpoint`; `location` |
| 20 | Azure OpenAI: public network access disabled | `properties.publicNetworkAccess` |
| 21 | Azure OpenAI: key authentication disabled | `properties.disableLocalAuth` |
| 22 | Azure OpenAI: approved private endpoint | `properties.privateEndpointConnections` |
| 23 | The embedding deployment exists and runs `openai.embeddingModel` | `accounts/{name}/deployments/{openai.embeddingDeployment}`, `properties.model.name` |

When `agent.appName` is also set (agent settings read with the existing `Get-PlaybookAppSettings`):

| # | Check | Source |
| --- | --- | --- |
| 24 | The agent uses the same search service and embedding deployment as the pipeline | `Agent__SearchEndpoint`, `Agent__OpenAIEndpoint`, `Agent__EmbeddingDeployment`, `Agent__EmbeddingDimensions` (default 1536) against `search.endpoint`, `openai.endpoint`, `openai.embeddingDeployment`, `openai.dimensions` |
| 25 | The agent's chat deployment exists on the Azure OpenAI account | `Agent__ChatDeployment` |
| 26 | The agent's managed identity has *Search Index Data Reader* on the search service and *Cognitive Services OpenAI User* on the Azure OpenAI account | `Microsoft.Authorization/roleAssignments`, filtered by the identity's `principalId` |

The check details show the property values; none of them are secrets. Endpoint comparison ignores case
and a trailing slash.

### 4.2 Module changes

| Function | Purpose |
| --- | --- |
| `Find-PlaybookAzureResource` | Lists resources of one type in the resource group and returns the one whose endpoint matches, or `$null`. |
| `Test-PlaybookServiceNetwork` | Shared checks for a service resource: public access, local authentication, approved private endpoint. Used for both services. |
| `Test-PlaybookRoleAssignment` | Returns whether a principal holds a role definition ID at a scope or above. |
| `Test-PlaybookSearchAndModelPreflight` | Checks 15–26; called by `Test-PlaybookPreflight`. |

`Read-PlaybookConfig` gains `openai.location` (default `centralus`), and `Get-PlaybookValue` handles the
ARM responses as for the existing checks.

API versions: `Microsoft.Search/searchServices` 2023-11-01 (GA) and `Microsoft.CognitiveServices/accounts`
2024-10-01, both of which return `publicNetworkAccess`, `disableLocalAuth` and the private endpoint
connections; `Microsoft.Authorization/roleAssignments` 2022-04-01. Role definition IDs are constants in the
module, verified against the built-in role list during implementation.

## 5. Work breakdown

1. `openai.location` default and validation.
2. Helper functions in 4.2, with unit tests.
3. Checks 15–26 wired into `Test-PlaybookPreflight`.
4. Documentation (section 7).

## 6. Tests

Pester, ARM mocked by path, in the style of the existing agent preflight tests:

- All checks pass for a correctly configured pair of services.
- Each security property fails its own check: public access enabled, local authentication enabled, no
  approved private endpoint (pending only), wrong region.
- An endpoint with no matching resource fails 15 or 19 and skips the dependent checks without errors.
- The embedding deployment is missing; it runs a different model.
- Agent settings differ from the pipeline in each of the four compared values; a trailing slash or a case
  difference in an endpoint is not a mismatch.
- Role assignment inherited from the resource group counts; an assignment to another principal or of
  another role does not.
- No checks 15–26 when `search.enabled` is false; no 24–26 when `agent.appName` is empty.

## 7. Documentation

- `docs/architecture.md`: §3.2 checks 15–26; §6 prerequisites (no new permissions beyond *Reader*; state
  that); §7 remove the limitation "F9 does not yet check the search and Azure OpenAI resources", keep quota.
- `docs/task-definition.md`: status line; risk table entry for exposure of the index through the search
  service, mitigated by checks 16–18; NFR line on configuration consistency.
- `README.md` and `README.de.md`: F9 row in the stage table; status table.
- `config/playbooksite.config.json`: `openai.location`.
- This plan and the plans index.

## 8. Acceptance criteria

1. A run against a search service with public access or key authentication enabled stops at F9, before
   F9a writes anything.
2. The same for Azure OpenAI.
3. A run where the agent's embedding deployment differs from the pipeline's stops at F9.
4. A run where the agent's identity lacks either data-plane role stops at F9.
5. All existing tests still pass; the offline build is unchanged.

## 9. Out of scope

- Model quota and regional availability (D6).
- Network rules on the search service or Azure OpenAI beyond public access (IP rules are irrelevant with
  public access disabled).
- Checks on the private DNS zones; their absence makes F9a fail with a clear connection error.

## 10. Implementation notes

Changes from the plan made during implementation (2026-12-11):

- **Check 19** is reported as two lines (account exists; account is in `openai.location`) and **check 26**
  as two lines (one per role), so a failure names the exact problem. A fully configured environment reports
  14 lines for checks 15–26.
- A role assigned *below* the resource (on a child scope) does not count; at the resource or any parent scope
  it does.
- Role definition IDs: *Search Index Data Reader* `1407120a-92aa-4202-b7e9-c0e197c71c8f`, *Cognitive Services
  OpenAI User* `5e0bd9bd-7b93-4f28-af87-19fc36ad61bd`.
- `Invoke-PlaybookArmGet` gained a `-Query` parameter for the role assignment filter.

Tests: Pester 95 → 106.

## 11. Risks

| Risk | Mitigation |
| --- | --- |
| A resource property name changes between API versions | API versions are pinned; tests use recorded response shapes. |
| Role assignment listing is slow in large subscriptions | Query is scoped to the resource and filtered by principal ID. |
| A legitimate custom role grants the needed permissions but fails check 26 | Document the built-in roles as the requirement; a custom role needs a code change and review, which is intended. |
