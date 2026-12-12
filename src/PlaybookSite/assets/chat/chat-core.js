// Chat panel logic that does not need a browser. Tested with node --test (tests/chat).
// The panel never renders model output as HTML: every value here ends up in textContent or an href.

export const REFUSAL_NOTE = 'No playbook covers this question. Escalate to level 2.';

/** Request body for POST /api/ask (docs/architecture.md 4.5). Analysts never choose an index. */
export function buildAskBody(question, maxLength = 2000) {
  const text = String(question ?? '').trim();
  if (text.length === 0) return { ok: false, error: 'Enter a question.' };
  if (text.length > maxLength) return { ok: false, error: `Questions are limited to ${maxLength} characters.` };
  return { ok: true, body: JSON.stringify({ question: text }) };
}

/**
 * Validates a response body. Returns { answer, refused, citations[] } with strings only, or null when the
 * body does not match the contract.
 */
export function parseAnswer(body) {
  if (body === null || typeof body !== 'object') return null;
  if (typeof body.answer !== 'string' || typeof body.refused !== 'boolean') return null;
  const citations = Array.isArray(body.citations) ? body.citations : [];
  return {
    answer: body.answer,
    refused: body.refused,
    citations: citations
      .filter((c) => c && typeof c.page === 'string' && typeof c.heading === 'string')
      .map((c) => ({ page: c.page, heading: c.heading, url: typeof c.url === 'string' ? c.url : '' })),
  };
}

/**
 * Link for a citation: the response's relative url resolved against the site root. Anything that is not a
 * relative path inside the site (absolute URLs, other schemes, paths escaping the root) yields null.
 */
export function citationHref(url, siteRoot) {
  if (typeof url !== 'string' || url.length === 0) return null;
  if (/^[a-z][a-z0-9+.-]*:/i.test(url) || url.startsWith('//') || url.startsWith('/') || url.includes('\\')) return null;
  let root;
  let resolved;
  try {
    root = new URL(siteRoot);
    resolved = new URL(url, root);
  } catch {
    return null;
  }
  if (resolved.origin !== root.origin || !resolved.pathname.startsWith(root.pathname)) return null;
  return resolved.href;
}

/** Citation label shown to the analyst. */
export function citationLabel(citation) {
  return `${citation.page.replace(/\.md$/, '')} › ${citation.heading}`;
}

/** Message for a failed request; status 0 means the request did not complete (network error). */
export function errorMessage(status) {
  switch (status) {
    case 401: return 'Your session has expired. Reload the page.';
    case 403: return 'Your account cannot use the assistant.';
    case 429: return 'Too many questions in the last minute. Try again shortly.';
    case 400: return 'The question could not be sent. Shorten it and try again.';
    default: return 'The assistant is unavailable. Use the site search.';
  }
}

/** Access token from the App Service token store response (GET /.auth/me), or null. */
export function tokenFromAuthMe(body) {
  if (!Array.isArray(body) || body.length === 0) return null;
  const token = body[0] && body[0].access_token;
  return typeof token === 'string' && token.length > 0 ? token : null;
}
