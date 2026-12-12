# Infrastructure (Bicep)

Templates for the SOC resource group described in [docs/architecture.md](../docs/architecture.md). Design
decisions are in [docs/plans/bicep-infra.md](../docs/plans/bicep-infra.md). Not yet deployed.

## Templates

| File | Deployed by | Content |
| --- | --- | --- |
| `network.bicep` | Network team, into the resource group of the existing virtual network | Endpoint subnet with NSG, integration subnet delegated to App Service, links for the three private DNS zones |
| `main.bicep` | `pipelines/infra.yml`, into the SOC resource group | App Service plan, site and agent apps with staging slots, Azure AI Search, Azure OpenAI with two deployments, six private endpoints, role assignments, Log Analytics and Application Insights, Azure Policy assignments |
| `main.bicepparam` | | Parameters; identifiers come from environment variables |

Not covered: the Entra app registration (see below), the self-hosted pipeline agent (open question 3),
VNet peering to AVD, and the private DNS zones themselves (`main.bicep` only references them).

## Deployment order

1. Entra administrators create the app registration (below).
2. The network team deploys `network.bicep` and passes on the subnet and DNS zone IDs.
3. The subscription owner creates the resource group, grants the infrastructure service connection its
   roles, and the content pipeline identity *Reader* on the group and Graph *Application.Read.All*.
4. `pipelines/infra.yml` deploys `main.bicep` after approval, then runs the content pipeline's preflight
   (F9) against the result.
5. Fill `config/playbooksite.config.json` and the pipeline variables from the template outputs.

## Parameters (environment variables)

| Variable | Parameter |
| --- | --- |
| `PLAYBOOK_NAME_PREFIX` | `namePrefix`; app and search names derived from it must be globally unique |
| `PLAYBOOK_SITE_AUTH_CLIENT_ID` | `authClientId` |
| `PLAYBOOK_PIPELINE_PRINCIPAL_ID` | `pipelinePrincipalId` (object ID of the content pipeline's service principal) |
| `PLAYBOOK_ENDPOINT_SUBNET_ID`, `PLAYBOOK_INTEGRATION_SUBNET_ID` | Outputs of `network.bicep` |
| `PLAYBOOK_WEB_DNS_ZONE_ID`, `PLAYBOOK_SEARCH_DNS_ZONE_ID`, `PLAYBOOK_OPENAI_DNS_ZONE_ID` | Private DNS zones for App Service, AI Search and Azure OpenAI |
| `PLAYBOOK_CHAT_MODEL_NAME`, `PLAYBOOK_CHAT_MODEL_VERSION` | Chat model. No default: choose it and verify Central US availability first |
| `PLAYBOOK_AGENT_LIVE_INDEX` | Set by the pipeline from the agent's current setting (see below) |

Other parameters have defaults in `main.bicep`: `planSku` (S1), `searchSku` (basic), embedding model
`text-embedding-3-small` version 1 at 1,536 dimensions, `openAiLocation` (centralus), `policyEffect` (Audit),
`enableHttpLogs` (false).

## Settings and the checks that verify them

| Resource | Settings | F9 checks |
| --- | --- | --- |
| Site and agent apps, both slots | HTTPS only, public network access disabled, FTP disabled, TLS 1.2, basic-auth publishing off for SCM and FTP | 2–7, 12 |
| App Service authentication, both apps and slots | Required, Entra provider with the configured client ID, single-tenant issuer; site redirects to sign-in, agent returns 401; site keeps tokens in the token store | 8, 9, 12 |
| Agent app | System-assigned identity; VNet integration; .NET 10; app settings from parameters; `Agent__LiveIndexName` as a slot setting; CORS for the site's origin only | 13, 14, 24, 25 |
| Private endpoints | Site, site slot, agent, agent slot, search, Azure OpenAI | 4, 18, 22 |
| Azure AI Search | Public network access disabled, key authentication disabled | 15–17 |
| Azure OpenAI | Public network access disabled, key authentication disabled, network ACL default deny, embedding and chat deployments | 19–23, 25 |
| Role assignments | Agent: *Search Index Data Reader*, *Cognitive Services OpenAI User*. Pipeline: *Website Contributor* on both apps, *Search Service Contributor*, *Search Index Data Contributor*, *Cognitive Services OpenAI User* | 26 |

`tests/Infra.Tests.ps1` asserts these settings in the compiled templates (`Invoke-Pester -Tag Infra`; needs
the Bicep CLI).

## The agent's live index

ARM replaces an app's settings as a whole, so a redeployment would erase `Agent__LiveIndexName`, which
F10 sets after each content release. The pipeline therefore reads the current value and passes it in
`PLAYBOOK_AGENT_LIVE_INDEX`; on a new environment it is `playbooks-none` until the first release. Any other
change made to the agent's settings outside Bicep is overwritten by the next deployment.

## Azure Policy

Two built-in definitions are assigned on the resource group with effect `Audit`: *Azure AI Search services
should have local authentication methods disabled* and *Azure AI Services resources should have key access
disabled*. Set `policyEffect` to `Deny` after the first clean compliance scan. Public network access is
verified by F9 on every run; add the corresponding built-in definitions to `policy.bicep` once their IDs and
supported effects are confirmed in the tenant (the App Service one supports only `AuditIfNotExists`).

## Entra app registration (setup runbook outline)

Created by the Entra administrators, not by Bicep (Graph write permissions are not given to the deployment).

1. App registration, *Accounts in this organizational directory only*; redirect URIs
   `https://<site>/.auth/login/aad/callback` and the same for the slot.
2. Application ID URI `api://<client id>`; delegated scope `user_impersonation` (chat panel); app role
   `PlaybookAgent.Evaluate` for applications (F9b, architecture §4.6).
3. Enterprise application: *Assignment required*; assign the SOC group, and the app role to the pipeline's
   service principal.
4. For the site's token store (chat panel): a client credential stored as an app setting whose name is passed
   in `authCredentialSettingName`; the value is set outside the template.
