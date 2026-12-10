# Plan: F10 agent index switch, index clean-up and agent API deployment

| | |
| --- | --- |
| Status | In progress: implemented on the branch, not yet merged or run against Azure |
| Branch | `feature/f10-deploy` |
| Date | 2026-12-09 |
| Depends on | F9a Index, F9b Evaluate, agent API (`agent/`) |

## 1. Goal

F10 currently deploys the site to the staging slot, swaps it into production and verifies both. Three
pieces are missing before the agent can go live:

1. **Index switch.** After the site swap, the agent API must answer from the release's search index
   (`Agent__LiveIndexName`). Today nothing updates it.
2. **Index clean-up.** F9a creates one index per release and never deletes one, so indexes accumulate.
3. **Agent deployment.** No pipeline builds, tests or deploys the agent API.

`Invoke-PlaybookRollback` must also switch the agent back, or a rollback leaves the site and the agent on
different releases.

## 2. Current state

- `Publish-PlaybookSite` Deploy stage: zip deploy to slot, slot checks, swap, production checks.
- The production `_manifest.json` names the live index (`searchIndex`); after a swap, the staging slot's
  manifest names the previous release's index, the rollback index.
- The agent reads `Agent__LiveIndexName` once at start-up. It can only be changed through app settings,
  which restarts the app.
- `/api/health` returns `{"status":"ok"}` and nothing about the index.
- `pipelines/publish-playbooks.yml` runs Pester and the module; it ignores `agent/`.

## 3. Decisions

| # | Decision | Alternatives considered | Reason |
| --- | --- | --- | --- |
| D1 | The pipeline writes `Agent__LiveIndexName` on the agent app through ARM (read all settings, change one, write all back). | Azure AI Search index aliases; the agent reading the site's manifest; Azure App Configuration. | Aliases are only in preview API versions. Reading the manifest would give the agent a dependency on the site's private SCM endpoint. App Configuration adds a resource for one value. An app-setting change restarts the agent; the health poll in D3 covers that. |
| D2 | Switch the agent **after** the site's production checks pass. If they fail, the agent is not touched. | Switch the agent first. | A failed site release is rolled back by swapping the slot; if the agent stays on the old index there is nothing extra to undo. |
| D3 | Verify the switch: poll `/api/health` until it reports the expected index, then ask one covered question from the evaluation set with the pipeline's token and require a cited, non-refused answer. | Health check only. | The question proves that the new index, the managed identity and the model work together in production, at the cost of one model call per release. |
| D4 | The switch is a reconciliation: it compares the agent's index with the production manifest's `searchIndex` and runs whenever they differ, including runs where the site content is unchanged. | Switch only as part of a deployment. | If a run fails after the swap but before the switch, the next run reports `NoChanges` for the site and would otherwise never repair the agent. |
| D5 | Clean-up keeps the live index, the rollback index (staging slot manifest) and the index the agent currently uses; it deletes other indexes whose names match `^<indexPrefix>-[0-9a-f]{12}$`. It runs after a successful switch, and a failure is a warning, not an error. | Keep the last *n* indexes; delete in a separate scheduled job. | Live and rollback are the only indexes a release can return to. Production is already correct when clean-up runs, so a failed deletion must not fail the run. The name pattern keeps hand-made indexes out of reach. |
| D6 | Pipeline runs are serialised (exclusive lock on the `soc-playbooks-prod` environment). | Skip indexes created recently. | The search REST API does not return an index's creation time, so clean-up could delete an index that a concurrent run is still evaluating. |
| D7 | `Agent__LiveIndexName` is a slot setting on the agent app. | | Code deployments of the agent swap its slots; a sticky setting keeps the index with production instead of travelling with the code. |
| D8 | The agent API has its own pipeline, `pipelines/agent-api.yml`: tests on pull requests, then publish, zip deploy to the agent's staging slot, health check, swap. It triggers on `agent/*` only. | Build the agent in the content pipeline. | Code and content release on different schedules; a playbook edit should not redeploy the agent, and an agent change should not rebuild the index. |
| D9 | Agent deployment reuses the module's Kudu deployment (`Invoke-PlaybookZipDeploy`) through a new exported function, `Publish-PlaybookAgent`. | `AzureWebApp@1` task. | The module's deployment already uses an Entra token with basic-auth publishing disabled, the setting F9 enforces, and it is tested. |

## 4. Design

### 4.1 Configuration

New `agent` section in `config/playbooksite.config.json`. An empty `appName` means no agent is deployed:
F10 skips the switch with a warning and still cleans up.

```json
"agent": {
  "appName": "${PLAYBOOK_AGENT_APP_NAME}",
  "slot": "staging",
  "healthTimeoutSeconds": 180,
  "smokeQuestionId": "Q001"
}
```

The agent app is in `azure.resourceGroup`. Its base URL is read from ARM (`enabledHostNames`), as for the
site. `evaluation.agentEndpoint` and `evaluation.agentAudience` stay as they are; the switch uses the same
audience for its token.

### 4.2 Deploy stage, new sequence

| Step | Runs when | On failure |
| --- | --- | --- |
| 1. Zip deploy site to slot, slot checks | Content or index changed, or `-Force` | Error; production untouched (unchanged) |
| 2. Swap, production checks | As step 1 | Error; rollback advised (unchanged) |
| 3. Switch agent index (D1–D4) | `agent.appName` set and the agent's index differs from the production manifest | Error: "Site is on release *x*, agent on index *y*. Re-run the pipeline to retry the switch, or run `Invoke-PlaybookRollback`." |
| 4. Clean up indexes (D5) | `search.enabled` and step 3 succeeded or was not needed | Warning per index not deleted |

`Result` stays `NoChanges` when steps 1–2 are skipped, even if step 3 repaired the agent; the report
records the switch.

### 4.3 New module functions

| Function | Purpose |
| --- | --- |
| `Get-PlaybookAgentIndex` | Reads `Agent__LiveIndexName` from the agent app's settings (ARM `config/appsettings/list`). |
| `Set-PlaybookAgentIndex` | Writes the setting, keeping all other settings (ARM `PUT config/appsettings`); supports `-WhatIf`. |
| `Wait-PlaybookAgentIndex` | Polls `/api/health` with the pipeline's token until it reports the expected index or times out. |
| `Test-PlaybookAgentSmoke` | Asks the configured question; passes if the answer is not refused and cites the expected page. Reuses `Invoke-PlaybookAgentQuestion` and `Test-PlaybookAgentAnswer`. |
| `Switch-PlaybookAgentIndex` | Steps 3a–3d: compare, set, wait, smoke test. Returns a result object for the report. |
| `Get-PlaybookIndexesToDelete` | Pure function: index names, prefix and keep set in, names to delete out. |
| `Remove-PlaybookStaleIndexes` | Lists indexes (`GET /indexes?$select=name`), deletes the selection; supports `-WhatIf`. |
| `Publish-PlaybookAgent` (exported) | Zip deploys a `dotnet publish` package to the agent's staging slot, waits for health, swaps, checks production health. |

`Invoke-PlaybookRollback` gains step 3 for the restored release, after its production checks pass.
It refuses to switch if the restored manifest's index no longer exists, and reports that instead.

### 4.4 Preflight additions (F9)

When `agent.appName` is set:

12. Agent app exists, HTTPS only, App Service authentication enabled and required, same Entra app as the site.
13. Agent app has a system-assigned managed identity.
14. `Agent__LiveIndexName` is listed in the agent app's slot settings (`config/slotConfigNames`).

### 4.5 Agent API change

`/api/health` returns `{"status":"ok","index":"<LiveIndexName>"}`. The index name is a hash, not
sensitive, and the endpoint is behind App Service authentication.

### 4.6 Pipelines

- `publish-playbooks.yml`: no new steps; the Deploy stage now includes the switch and clean-up. Add the
  exclusive lock (D6) to the environment, documented as a manual setting since checks are not defined in YAML.
- `agent-api.yml` (new): *Validate* runs `dotnet test` on pull requests and on `main`; *Deploy*, from `main`
  only, runs `dotnet publish -c Release`, zips the output and calls `Publish-PlaybookAgent`. Same agent
  pool and service connection as the content pipeline.

### 4.7 Permissions

The pipeline identity additionally needs *Website Contributor* on the agent app (deploy, read and write
app settings). *Search Service Contributor*, already granted for F9a, covers listing and deleting indexes.

## 5. Work breakdown

1. Config defaults and validation for `agent`; `Assert-PlaybookAzureConfig` resolves `${PLAYBOOK_AGENT_APP_NAME}` only when set.
2. Agent API: health endpoint reports the index; xUnit test.
3. Module: functions in 4.3, Deploy stage sequence in 4.2, rollback change, report sections (`agentSwitch`, `indexCleanup`).
4. Preflight checks 12–14.
5. `pipelines/agent-api.yml`; trigger path note in `publish-playbooks.yml`.
6. Tests (section 6).
7. Documentation (section 7).

## 6. Tests

Pester, all Azure calls mocked:

- `Get-PlaybookIndexesToDelete`: keeps live, rollback and agent indexes; ignores names that do not match
  the pattern or prefix; returns nothing when the keep set does not contain the live index.
- `Set-PlaybookAgentIndex` writes back every existing setting unchanged plus the new value.
- Deploy: production check failure means no switch and no clean-up.
- Deploy: unchanged content with an agent on an old index runs the switch and reports `NoChanges`.
- Deploy: switch failure is an error naming both releases; clean-up does not run.
- Deploy: clean-up failure is a warning; result is `Deployed`.
- Deploy: empty `agent.appName` gives one warning and clean-up still runs.
- Rollback switches the agent to the restored manifest's index; refuses if that index is gone.
- Preflight 12–14 pass and fail cases.

xUnit: `/api/health` reports the configured index.

## 7. Documentation

- `docs/architecture.md`: 3.1 stage table, 3.3 deployment checks, 3.2 checks 12–14, 4.4 (switch timing),
  4.7 (health response, slot setting), 6 prerequisites (agent app, slot, role), 7 limitations (remove the
  three F10 items; keep "not atomic" with the measured window described).
- **Correction found while planning:** architecture §2 and task-definition §11 say *Basic or higher*.
  Deployment slots need *Standard* or higher, so both the site and the agent app need Standard (S1) or
  Premium. Fix in this branch.
- `docs/task-definition.md`: F10 row, status line, NFR permissions, deliverables 2 and 8, risk "Agent
  answers from a different release than the site" with D2/D4 as mitigation.
- `README.md` and `README.de.md`: status table, configuration variables (`PLAYBOOK_AGENT_APP_NAME`),
  contents row for `pipelines/agent-api.yml`.
- `agent/README.md`: health response, deployment section.
- This plan: status to *Done* with any decisions that changed.

## 8. Acceptance criteria

1. After a deployment, `/api/health` on the production agent reports the production manifest's `searchIndex`.
2. After a run, the search service holds at most three indexes with the release name pattern: live, rollback,
   and none other unless clean-up reported a warning.
3. A run that fails between the swap and the switch is repaired by the next run without `-Force`.
4. `Invoke-PlaybookRollback` leaves the site and the agent on the same release.
5. Production is not modified when the site's production check fails (existing behaviour, retested).
6. All Pester and xUnit tests pass; the offline build of the sample set is unchanged.

## 9. Out of scope

- Site chat panel (separate plan).
- Bicep for the agent app and slot (covered by the infrastructure deliverable).
- Making the site swap and the agent switch atomic; the window is a restart of the agent app, typically
  under a minute, during which the agent answers from the previous release.
- Search and Azure OpenAI resource checks in F9 (separate limitation).

## 10. Implementation notes

Changes from the plan made during implementation (2026-12-09):

- **Unset agent variable.** The plan let remote runs ignore an unset `PLAYBOOK_AGENT_APP_NAME`. Instead, an
  unresolved placeholder stops remote runs like any other, so a missing variable cannot silently skip the
  switch. To run without an agent, set `agent.appName` to an empty string.
- **Token audience.** The sample configuration sets `evaluation.agentAudience` to
  `api://${PLAYBOOK_SITE_AUTH_CLIENT_ID}`, the application ID URI from architecture §4.6, so no new variable
  is needed. Remote runs require it whenever `agent.appName` is set.
- **Preflight check 12** is reported as three lines (exists, HTTPS only, authentication), so a failure names
  the exact setting.
- **Steps 3 and 4** are in one function, `Invoke-PlaybookAgentRelease`, so they can be tested without a site
  build.
- **Clean-up guard.** If the live index is not on the search service, clean-up deletes nothing and reports a
  warning.
- **Rollback.** When the restored release's index is gone, the site rollback has already completed; the
  command ends with an error naming the index.

Tests: Pester 71 → 95, xUnit 32 → 33.

## 11. Risks

| Risk | Mitigation |
| --- | --- |
| App-setting write races a manual change in the portal and overwrites it | Read and write in one step; the report lists the keys written; manual changes to the agent app go through the pipeline. |
| Agent restart drops in-flight analyst requests | Switch runs once per release; the client shows a retry message on 5xx (chat panel plan). |
| Clean-up deletes an index still needed | Keep set includes live, rollback and the agent's current index; name pattern; exclusive lock (D6); `-WhatIf` lists deletions. |
| Smoke question regresses on a content change and blocks the switch | The question is covered by F9b already, so a regression fails earlier, before the swap. |
