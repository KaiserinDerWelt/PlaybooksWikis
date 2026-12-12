# Plan: Bicep templates for the SOC resource group

| | |
| --- | --- |
| Status | In progress: implemented on the branch, pull request open; not yet deployed |
| Branch | `feature/bicep-infra` |
| Date | 2026-12-11 |
| Depends on | Architecture §1, §2, §4.2, §4.6, §6; F9 checks (including [f9-resource-checks.md](f9-resource-checks.md)) |
| Related | [chat-panel.md](chat-panel.md) needs CORS and token store settings defined here |

## 1. Goal

Deliverable 3 of the task definition: infrastructure as code for everything in the SOC resource group, so
that an environment can be created, reviewed with *what-if* and rebuilt identically. Today the only
description of the target state is prose in the architecture document and the F9 checks that verify it.

The templates must produce an environment in which F9 passes all of its checks on the first run.

## 2. Current state

- No infrastructure code. Architecture §6 lists prerequisites by hand.
- F9 (checks 1–14, and 15–26 once the resource checks are merged) defines the required security settings.
- Ownership (task definition §12): the network team owns peering, the NSG and the DNS zone links; the SOC
  subscription owner approves IaC deployments; Entra changes go through the Entra administrators.
- The agent's `Agent__LiveIndexName` is written by F10 after every release.

## 3. Decisions

| # | Decision | Alternatives considered | Reason |
| --- | --- | --- | --- |
| D1 | Deploy at resource-group scope into an existing resource group. | Subscription scope, creating the group. | The subscription owner creates the group and sets its RBAC (R3b); the template needs no subscription-level rights. |
| D2 | Two templates: `infra/network.bicep` (subnets, NSG, DNS zone links; deployed by the network team) and `infra/main.bicep` (everything else; takes subnet and DNS zone IDs as parameters). | One template for all. | Matches ownership. The application deployment then needs no rights on the shared virtual network. |
| D3 | The Entra app registration, app role and assignments are **not** in Bicep. They are created by a script in the setup runbook (deliverable 5); the template takes the client ID as a parameter. | Microsoft Graph Bicep extension. | The extension needs Graph write permissions (`Application.ReadWrite.All`) on the deployment identity, a much larger privilege than the rest of the template needs. |
| D4 | App settings are a full replacement in ARM, so a redeployment would erase `Agent__LiveIndexName` set by F10. The infrastructure pipeline reads the current value (`Get-PlaybookAgentIndex`) and passes it as the `agentLiveIndexName` parameter; on a new environment it is `playbooks-none` until the first content release. | Let Bicep omit the setting; a `list()` call in the template. | Omitting erases it. `list()` fails on a first deployment, when the app does not exist. A parameter keeps the template deterministic and the value visible in what-if. |
| D5 | A separate service connection for infrastructure, with *Contributor* and *Role Based Access Control Administrator* on the resource group, the latter limited by a condition to the roles the template assigns. Deployments go through an Azure DevOps environment `soc-playbooks-infra` with the subscription owner as approver. | Reuse the content pipeline's identity. | The content pipeline must not be able to change network or identity settings. The condition prevents the infrastructure identity from granting itself or others *Owner*. |
| D6 | Azure Policy: assign built-in definitions for public network access and local authentication on App Service, AI Search and Azure OpenAI at resource-group scope, effect *Audit* by default (`policyEffect` parameter). | *Deny* from the start; no policy. | Policy is in the deliverable. *Audit* first avoids blocking the first deployment on an unexpected property default; switch to *Deny* after the first clean compliance scan. |
| D7 | Names derive from a `namePrefix` parameter (for example `soc-pb`) and a resource-type suffix; the parameters file reads identifiers from environment variables with `readEnvironmentVariable()`. | Names in the parameters file. | Consistent with the repository rule that committed files hold variable names, never identifiers. |
| D8 | Azure OpenAI is deployed to `openAiLocation` (default `centralus`), everything else to `location`. The Azure OpenAI private endpoint is in the virtual network's region. | One region for all. | The 2026-12-07 decision placed Azure OpenAI in Central US; cross-region private endpoints are supported. |
| D9 | Validation without Azure: `bicep build` and the Bicep linter on every pull request, and Pester tests that assert the security properties in the compiled ARM JSON. Deployment: *what-if* published as a pipeline artifact before the approval. | What-if only. | What-if needs an Azure connection and a reviewer; the compiled-template tests catch a removed setting on the pull request, offline. |
| D10 | Monitoring: one Log Analytics workspace and a workspace-based Application Insights resource for the agent's content-free telemetry. App Service HTTP logs are off by default (`enableHttpLogs`), pending open question 9 on per-user logging. | HTTP logs on. | HTTP logs record user names; whether that is wanted is an open decision. |

## 4. Design

### 4.1 Files

| Path | Content |
| --- | --- |
| `infra/network.bicep` | Endpoint subnet and app-integration subnet in an existing VNet, NSG on the endpoint subnet (inbound only from the AVD session-host prefix and the pipeline agent subnet, HTTPS), links for the three private DNS zones |
| `infra/main.bicep` | Composes the modules below; outputs endpoints, names and principal IDs for the pipeline configuration |
| `infra/modules/plan.bicep` | Windows App Service plan, Standard S1 (`planSku` parameter) |
| `infra/modules/site.bicep` | Site app and `staging` slot |
| `infra/modules/agent.bicep` | Agent app and `staging` slot |
| `infra/modules/search.bicep` | Azure AI Search, Basic |
| `infra/modules/openai.bicep` | Azure OpenAI account, embedding and chat deployments |
| `infra/modules/private-endpoint.bicep` | Reusable private endpoint with DNS zone group |
| `infra/modules/roles.bicep` | Role assignments |
| `infra/modules/monitoring.bicep` | Log Analytics, Application Insights |
| `infra/modules/policy.bicep` | Policy assignments (D6) |
| `infra/main.bicepparam` | Parameters, identifiers from environment variables |
| `infra/README.md` | Deployment order, parameters, what each module sets, and which F9 check verifies it |

### 4.2 Settings, mapped to the checks that verify them

| Resource | Settings | F9 checks |
| --- | --- | --- |
| Site app and slot | `httpsOnly`; `publicNetworkAccess: Disabled`; `ftpsState: Disabled`; `minTlsVersion: 1.2`; basic publishing credentials off for SCM and FTP; `authsettingsV2` with the Entra provider, single-tenant issuer, `requireAuthentication`, redirect to login; token store on (needed by the chat panel) | 2–9 |
| Agent app and slot | As the site, with `Return401` for unauthenticated requests; allowed audiences `api://<client id>`; system-assigned identity; VNet integration for outbound calls; .NET 10 stack; app settings from parameters including `Agent__LiveIndexName` (D4); slot setting `Agent__LiveIndexName`; CORS allowed origin = the site's host (chat panel) | 12–14, 24–25 |
| Private endpoints | Site, agent (inbound), search, Azure OpenAI; each with a DNS zone group | 4, 18, 22 |
| Azure AI Search | Basic; `publicNetworkAccess: disabled`; `disableLocalAuth: true`; one replica, one partition (parameters) | 15–17 |
| Azure OpenAI | `publicNetworkAccess: Disabled`; `disableLocalAuth: true`; custom subdomain; embedding deployment (`text-embedding-3-small`); chat deployment (model name and version are required parameters, no default, until the model is chosen and its Central US availability verified) | 19–23, 25 |
| Role assignments | Agent identity: *Search Index Data Reader* (search), *Cognitive Services OpenAI User* (Azure OpenAI). Pipeline identity (parameter `pipelinePrincipalId`): *Website Contributor* (site, agent), *Search Service Contributor* and *Search Index Data Contributor* (search), *Cognitive Services OpenAI User* (Azure OpenAI) | 26 |

*Reader* on the resource group for the pipeline identity, and the Graph permission for check 10, are
granted by the subscription owner and the Entra administrators, not by this template.

### 4.3 Pipeline: `pipelines/infra.yml`

| Stage | Runs on | Steps |
| --- | --- | --- |
| Validate | Pull requests changing `infra/*` | `bicep build`, `bicep lint` (warnings as errors), `Invoke-Pester -Tag Infra` |
| Plan | `main` | Read `Agent__LiveIndexName` (D4); `az deployment group what-if`; publish the result |
| Deploy | `main`, after approval on `soc-playbooks-infra` | `az deployment group create` with the same parameters; then `Publish-PlaybookSite -WhatIf` to run F9 against the result |

## 5. Work breakdown

1. Modules and `main.bicep`; `network.bicep`.
2. Parameters file and `infra/README.md`.
3. Pester tests over the compiled templates (`tests/Infra.Tests.ps1`, tag `Infra`; skipped when the Bicep
   CLI is not installed).
4. `pipelines/infra.yml`.
5. Setup runbook section for the Entra app (D3), as a script outline; the full runbook remains deliverable 5.
6. Documentation (section 7).

## 6. Tests

Offline, over `bicep build` output:

- Every web app and slot: `httpsOnly`, public access disabled, FTP disabled, TLS 1.2, basic publishing off.
- Authentication on every app and slot: required, single-tenant issuer built from the tenant parameter.
- Agent app: `Agent__LiveIndexName` in `slotConfigNames`; value taken from the parameter; identity enabled.
- Search and Azure OpenAI: public access disabled and local authentication disabled.
- Every role assignment uses a built-in role definition ID from an allow-list, and no assignment grants
  *Owner*, *Contributor* or *User Access Administrator*.
- No literal GUIDs, subscription IDs or host names in `infra/` (secret-scan style test).
- The linter reports no warnings.

Manual, against a test subscription (recorded as evidence for acceptance criterion 1): deployment into an
empty resource group, followed by a `-WhatIf` run of the pipeline module.

## 7. Documentation

- `docs/architecture.md`: §2 and §6 point to `infra/`; new subsection on infrastructure deployment
  (identity, approval, D4).
- `docs/task-definition.md`: deliverable 3 state; decision log entries for D2–D5; status line.
- `README.md` and `README.de.md`: contents row for `infra/` and `pipelines/infra.yml`; status table.
- `infra/README.md` (new).
- This plan and the plans index.

## 8. Acceptance criteria

1. A deployment into an empty resource group, followed by the network template, produces an environment in
   which F9 passes every check (manual, test subscription).
2. Redeploying the template does not change `Agent__LiveIndexName` (what-if shows no change to that value).
3. The compiled-template tests fail if any setting in 4.2 is removed.
4. No identifier is committed in `infra/`.

## 9. Out of scope

- The self-hosted pipeline agent (open question 3 is undecided).
- VNet peering to AVD and the AVD host pool (network team, existing).
- The Entra app registration itself (D3); the template only references it.
- Model quota requests.

## 10. Implementation notes

Changes from the plan made during implementation (2026-12-11):

- **Modules.** One shared `webapp.bicep` for the site and the agent (both get the same security settings),
  and a `role.bicep` that assigns a role on a search service, Azure OpenAI account or web app by resource ID.
  Settings are literal values in the module, not `union()` results, so the compiled template shows them and
  the tests can assert them.
- **Policy.** Only two built-in definitions are assigned: *Azure AI Search services should have local
  authentication methods disabled* (`6300012e-e9a4-4649-b41f-a85f5c43be91`) and *Azure AI Services resources
  should have key access disabled* (`71ef260a-8f18-47b7-abcb-62d0673d94dc`), both with Audit, Deny and Disabled
  effects. The public-network-access definitions were not added: their IDs could not be confirmed, and the
  App Service one supports only `AuditIfNotExists`. F9 enforces public access on every run.
- **Slots.** Each app's staging slot has its own private endpoint (`sites-staging`), so the pipeline reaches
  the slot's SCM site with public access disabled.
- **NSG.** The endpoint subnet also admits the agent's integration subnet, which calls search and Azure
  OpenAI through their private endpoints. All three client groups can reach all endpoints; narrowing by
  destination (application security groups) is left for later.
- **Monitoring.** The agent sends telemetry through the Application Insights agent
  (`ApplicationInsightsAgent_EXTENSION_VERSION`), with `Logging__ApplicationInsights__LogLevel__PlaybookAgent`
  at Information so the per-request entries are kept. Unverified until the first deployment.
- **Credential parameter.** `authCredentialSettingName` names the app setting that holds the site's Entra client
  credential (needed for the token store); the value is never in the template.
- **Pipeline check after deployment** runs `Publish-PlaybookSite -StopAfter Preflight` with the content
  pipeline's connection, so F9 runs with the identity it normally uses.

Tests: 10 template tests (`tests/Infra.Tests.ps1`); the module suite is unchanged on this branch (95).

## 11. Risks

| Risk | Mitigation |
| --- | --- |
| The .NET 10 stack identifier for Windows App Service differs from what the template sets | Verify on the first test deployment; the agent's health check in `Publish-PlaybookAgent` fails clearly if the runtime is missing. |
| A redeployment erases app settings set outside Bicep | D4 for the index; all other agent settings are template parameters, and the README states that manual changes are overwritten. |
| Policy in *Deny* blocks a legitimate change | *Audit* by default (D6); *Deny* only after a clean compliance scan. |
| Chat model not available in Central US | The chat deployment parameters have no default; the choice and its availability check are recorded in the decision log before the first deployment. |
| Private DNS zones are owned centrally (hub) rather than by the SOC | `main.bicep` takes zone IDs as parameters and never creates zones. |
