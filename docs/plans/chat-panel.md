# Plan: chat panel on the playbook site

| | |
| --- | --- |
| Status | In progress: steps 2–8 implemented on the branch, pull request open; step 1 (spike) pending a test environment, so `chat.enabled` stays false |
| Branch | `feature/chat-panel` |
| Date | 2026-12-11 |
| Depends on | Agent API (`agent/`), F10 agent deployment; [bicep-infra.md](bicep-infra.md) for CORS, token store and login scope |
| Related | [f9-resource-checks.md](f9-resource-checks.md) (check numbering continues after it) |

## 1. Goal

Analysts reach the agent API from the playbook site: a panel on every page where they ask a question and
get an answer with links to the cited sections. This is the remaining part of deliverable 8. The agent
API, its authentication and its guardrails exist; nothing on the site calls it yet.

## 2. Current state

- The site is static HTML from Material for MkDocs, served by its own App Service app behind App Service
  authentication. The agent API is a second app with the same Entra app registration (architecture §4.2).
- The two apps have different origins, so a browser call from the site to the agent is cross-origin, and
  the site's session cookie is not sent to the agent.
- `web.config` sets `X-Frame-Options`, `nosniff` and `Referrer-Policy`, but no Content Security Policy.
- Playbook Markdown can contain raw HTML, including `<script>`, and MkDocs publishes it unchanged.
- The site works without internet egress from AVD (`font: false`); the panel must not load anything from a CDN.

## 3. Decisions

| # | Decision | Alternatives considered | Reason |
| --- | --- | --- | --- |
| D1 | The panel takes an access token for the agent's audience from the site's own `/.auth/me` (App Service token store) and calls the agent with `Authorization: Bearer`. The site's login requests the scope `api://<client id>/user_impersonation`. The agent app allows the site's origin in its CORS settings, without credentials. | A reverse proxy from the site to the agent; serving the site from the agent app; the agent's own session cookie. | A proxy needs IIS ARR, which App Service does not enable for apps. Serving the site from the agent app would merge content and code releases, which F10 keeps apart. A cookie on the agent's origin is a third-party cookie from the site and is blocked by current browsers. |
| D2 | Step 1 is a spike in a test environment that confirms (a) the agent's App Service authentication accepts the token from the site's token store, and (b) the CORS preflight `OPTIONS` request is answered before authentication rejects it. If (b) fails, stop and revisit D1; the fallback is serving the site's static files from the agent app, which would need its own decision. | Build first, test at the end. | Both behaviours are platform properties the code cannot work around. Everything else in this plan depends on them. |
| D3 | The token is kept in memory only; on a 401 the panel calls `/.auth/refresh` once and retries. | `sessionStorage`. | Nothing in browser storage outlives the page. |
| D4 | A token readable by page scripts makes script injection through playbook content a credential leak. Two controls: (a) F3 rejects active content in source pages: `<script>`, `<iframe>`, `<object>`, `<embed>`, inline event handler attributes (`on…=`) and `javascript:` URLs, outside code blocks; (b) `web.config` sends a Content Security Policy with `script-src 'self'` plus the SHA-256 hashes of the inline scripts Material generates, which F7 computes from the built HTML. | CSP only; content rule only. | The content rule fails the build with the page and line; CSP is the backstop for anything the rule misses. Material's own inline scripts need hashes, not `'unsafe-inline'`. |
| D5 | Plain JavaScript and CSS, no framework, no build step, no external requests. The files live in `src/PlaybookSite/assets/chat/`; F6 copies them into the site and registers them with `extra_javascript` and `extra_css`. | A framework with a bundler. | One small panel does not justify a JavaScript toolchain on the pipeline agent; nothing can be fetched from the internet on AVD. |
| D6 | Model output is rendered as text (`textContent`, `white-space: pre-wrap`), never as HTML or Markdown. Citations are rendered as links built from the response's `url`, resolved against the site root. | Render Markdown. | The answer cannot inject markup, whatever the model returns. The agent already restricts citations to sections it retrieved. |
| D7 | Single question and answer per request, as the API is. Questions and answers are not stored, and the panel sends no telemetry of its own. | Conversation history in storage. | The agent's telemetry is content-free by design; the panel must not reintroduce content on the client. |
| D8 | Configuration: `chat.enabled` (default false) and `chat.agentEndpoint`, the URL the browser uses (defaults to `evaluation.agentEndpoint`). F6 writes it to `assets/chat/config.js`. | Hard-coded endpoint. | Same build for any environment; offline builds keep working with chat disabled. |
| D9 | The logic that does not need a browser (request building, response parsing, citation links, error mapping) is a separate ES module tested with Node's built-in test runner (`node --test`), with no npm packages. Tests are skipped when Node is absent. | No JavaScript tests; a browser test framework. | Covers the logic with no dependencies. Browser behaviour is covered by a manual checklist on AVD. |

## 4. Design

### 4.1 Panel behaviour

- A button fixed at the bottom right of every page opens the panel; `Esc` closes it and returns focus.
- A question field (2,000-character limit with a counter, as the API enforces), *Ask* button,
  `Ctrl+Enter` to send.
- While waiting: the button is disabled and a status line reads "Searching the playbooks…".
- Answer: text, followed by the citations as links (`page › heading`). The answer area is an
  `aria-live="polite"` region.
- Refusal: the agent's refusal text, shown as a notice with the escalation instruction.
- A fixed line under every answer: "Advisory. Check the cited section before acting."
- Errors: 401 after a refresh attempt → "Your session has expired. Reload the page."; 403 → "Your account
  cannot use the assistant."; 429 → "Too many questions in the last minute. Try again shortly."; network
  error or 5xx → "The assistant is unavailable. Use the site search."
- Uses Material's CSS variables, so it follows the light and dark palette.

### 4.2 Files

| Path | Content |
| --- | --- |
| `src/PlaybookSite/assets/chat/chat-core.js` | Pure functions: build request, parse response, citation URL, map status to message |
| `src/PlaybookSite/assets/chat/chat.js` | Panel DOM, token retrieval and refresh, fetch |
| `src/PlaybookSite/assets/chat/chat.css` | Panel styles |
| `tests/chat/chat-core.test.mjs` | `node --test` tests for `chat-core.js` |

### 4.3 Module changes

| Stage | Change |
| --- | --- |
| Configuration | `chat.enabled`, `chat.agentEndpoint`; F6 fails when chat is enabled and no endpoint resolves |
| F3 NormalizeContent | Active-content rule (D4a), an error per occurrence with page and line; code fences and inline code are ignored |
| F6 Navigation | Copy chat assets, write `config.js`, add `extra_javascript` and `extra_css` to `mkdocs.yml` when chat is enabled |
| F7 Build | Collect SHA-256 hashes of inline `<script>` blocks in the built HTML; write the CSP into `site/web.config` (`default-src 'self'; script-src 'self' <hashes>; connect-src 'self' <agent origin>; img-src 'self' data:; object-src 'none'; base-uri 'self'; frame-ancestors 'none'`) |
| F9 Preflight | When chat is enabled: the site has the token store enabled and its login parameters include the agent scope; the agent app's CORS allows exactly the site's origin and does not allow credentials or `*` |

The CSP is written whether or not chat is enabled; only `connect-src` depends on it.

### 4.4 Entra and infrastructure prerequisites

- App registration: expose a delegated scope `user_impersonation` under `api://<client id>` (setup runbook).
- Site app: token store on; login parameter `scope=openid profile offline_access api://<client id>/user_impersonation`.
- Agent app: CORS allowed origin `https://<site host>`; allowed token audiences include `api://<client id>`.

These are template settings in the Bicep plan (§4.2 there).

## 5. Work breakdown

1. Spike (D2) in a test environment; record the result in this plan before continuing.
2. Active-content rule in F3, with tests (useful on its own; can merge before the panel).
3. CSP generation in F7, with tests.
4. Chat assets, `chat-core.js` tests.
5. F6 integration and configuration.
6. F9 checks.
7. Pipeline: run `node --test tests/chat` in the Validate stage of `publish-playbooks.yml`.
8. Documentation (section 7) and the manual test checklist.

## 6. Tests

- Pester: the active-content rule flags each construct, ignores them inside code fences and inline code,
  and the sample set still builds with no errors (no sample page contains any of these constructs; the
  injection test page uses plain text).
- Pester: the CSP in the built `web.config` contains a hash for every inline script in the built HTML, and
  no `'unsafe-inline'`; `connect-src` contains the agent origin only when chat is enabled.
- Pester: with chat enabled, the build contains the assets and `config.js`, and `mkdocs.yml` references them;
  with chat disabled, it contains none of them.
- Pester: F9 chat checks pass and fail (token store off, missing scope, CORS wildcard, credentials allowed).
- `node --test`: request body shape; response parsing for answer, refusal and malformed bodies; citation URL
  resolution for nested pages and anchors; status-to-message mapping; no HTML is produced from answer text.
- Manual on AVD: sign-in, question with citations, link targets open the right heading, refusal, rate limit,
  expired session, keyboard-only use, screen reader announcement, dark palette.

## 7. Documentation

- `docs/architecture.md`: new §4.9 *Chat panel* (authentication flow, CSP, content rule); §3.1 F3 and F7 rows;
  §3.2 new checks; §4.6 the delegated scope; §6 Node.js on the pipeline agent; §7 remove "The site's chat
  panel is not built".
- `docs/task-definition.md`: deliverable 8; decision log for D1 and D4; risk "Token theft through injected
  script" with D4 as mitigation; status line.
- `README.md` and `README.de.md`: configuration (`chat` section), requirements (Node.js for the tests),
  status table.
- This plan and the plans index.

## 8. Acceptance criteria

1. On AVD, a signed-in SOC analyst asks a covered question and gets an answer whose citations open the
   cited headings on the site.
2. An out-of-scope question shows the refusal and escalation notice.
3. A playbook containing a `<script>` element fails the build at F3, naming the page and line.
4. A script injected into a built page (test only) is blocked by the CSP.
5. Nothing about the question or answer is written to browser storage.
6. Offline builds with chat disabled are unchanged except for the CSP header.

## 9. Out of scope

- Multi-turn conversations (the API answers single questions).
- Streaming answers.
- Showing `draft_incident_note` output in a dedicated form; it appears as answer text.
- Feedback buttons (would need a new API and telemetry decision).

## 10. Implementation notes

Changes from the plan made during implementation (2026-12-11):

- **Spike not run.** Step 1 needs a deployed environment, which does not exist yet. Steps 2–8 were built so
  that review can proceed; the panel is off by default and must stay off until the spike passes. If the spike
  fails, the token and fetch code in `chat.js` changes; the content rule, CSP and tests stand on their own.
- **CSP.** `style-src` allows `'unsafe-inline'` because Material sets inline style attributes; styles cannot
  read the token. `font-src` and `img-src` allow `data:`. The CSP is written into `site/web.config` after the
  build, before the manifest, so the content hash covers it.
- **ES modules.** `chat.js` is loaded with `type: module` (MkDocs `extra_javascript`) and imports
  `config.js` (generated by F6) and `chat-core.js`. A `package.json` with `"type": "module"` next to the
  assets lets Node import `chat-core.js`; it is not copied to the site.
- **Citation links** are resolved against the site root that Material publishes in `#__config`, and anything
  that is not a relative path inside the site is shown as plain text.
- **F9 checks** are two lines: token store with the agent scope; agent CORS allows exactly the site origin,
  without credentials (fails if `agent.appName` is empty).
- **Node test command:** `node --test "tests/chat/*.test.mjs"` (a directory argument is not accepted by
  Node 24).

Tests: Pester 95 → 115 on this branch (20 new), Node 9.

## 11. Risks

| Risk | Mitigation |
| --- | --- |
| App Service authentication rejects the CORS preflight | Spike first (D2), with a recorded fallback that needs a new decision. |
| A Material update changes its inline scripts and the CSP blocks them | Hashes are computed from each build, not stored; a Pester test fails if any inline script lacks a hash. |
| The active-content rule rejects existing real playbooks | Reported per page and line; the content owners decide between rewriting and an allowlist entry, as for secret findings. |
| Token expiry during a long session | Refresh on 401 (D3); a clear reload message if refresh fails. |
| The agent is slow and analysts resend questions | Button disabled while waiting; rate limit already enforced by the API. |
