// Chat panel for the playbook site (docs/plans/chat-panel.md). Plain ES module, no dependencies, no
// requests other than to this site (/.auth/*) and the agent API. Nothing is stored in the browser.
import { config } from './config.js';
import {
  buildAskBody, parseAnswer, citationHref, citationLabel, errorMessage, tokenFromAuthMe, REFUSAL_NOTE,
} from './chat-core.js';

const ADVISORY = 'Advisory. Check the cited section before acting.';
let token = null; // in memory only

function siteRoot() {
  // Material writes {"base": "<relative path to the site root>", ...} into #__config on every page.
  try {
    const base = JSON.parse(document.getElementById('__config').textContent).base || '.';
    return new URL(base.endsWith('/') ? base : `${base}/`, window.location.href).href;
  } catch {
    return new URL('/', window.location.href).href;
  }
}

async function loadToken(refresh) {
  if (refresh) await fetch('/.auth/refresh', { credentials: 'same-origin' });
  const response = await fetch('/.auth/me', { credentials: 'same-origin' });
  token = response.ok ? tokenFromAuthMe(await response.json()) : null;
  return token;
}

async function ask(body) {
  const send = () => fetch(`${config.agentEndpoint}/api/ask`, {
    method: 'POST',
    mode: 'cors',
    credentials: 'omit',
    headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
    body,
  });
  if (!token && !(await loadToken(false))) return { status: 401 };
  let response = await send();
  if (response.status === 401 && (await loadToken(true))) response = await send();
  if (!response.ok) return { status: response.status };
  return { status: 200, answer: parseAnswer(await response.json().catch(() => null)) };
}

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function build() {
  const toggle = element('button', 'pb-chat-toggle', 'Ask the playbooks');
  toggle.type = 'button';
  toggle.setAttribute('aria-expanded', 'false');
  toggle.setAttribute('aria-controls', 'pb-chat-panel');

  const panel = element('section', 'pb-chat-panel');
  panel.id = 'pb-chat-panel';
  panel.hidden = true;
  panel.setAttribute('aria-label', 'Playbook assistant');

  const form = element('form', 'pb-chat-form');
  const label = element('label', 'pb-chat-label', 'Question');
  label.htmlFor = 'pb-chat-question';
  const input = element('textarea', 'pb-chat-input');
  input.id = 'pb-chat-question';
  input.rows = 3;
  input.maxLength = config.maxQuestionLength;
  const counter = element('span', 'pb-chat-counter', `0 / ${config.maxQuestionLength}`);
  const submit = element('button', 'pb-chat-submit', 'Ask');
  submit.type = 'submit';
  const status = element('p', 'pb-chat-status');
  const output = element('div', 'pb-chat-output');
  output.setAttribute('aria-live', 'polite');
  form.append(label, input, counter, submit);
  panel.append(form, status, output);
  document.body.append(toggle, panel);

  const setOpen = (open) => {
    panel.hidden = !open;
    toggle.setAttribute('aria-expanded', String(open));
    (open ? input : toggle).focus();
  };
  toggle.addEventListener('click', () => setOpen(panel.hidden));
  panel.addEventListener('keydown', (e) => { if (e.key === 'Escape') setOpen(false); });
  input.addEventListener('input', () => { counter.textContent = `${input.value.length} / ${config.maxQuestionLength}`; });
  input.addEventListener('keydown', (e) => { if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) form.requestSubmit(); });

  form.addEventListener('submit', async (e) => {
    e.preventDefault();
    const request = buildAskBody(input.value, config.maxQuestionLength);
    output.replaceChildren();
    if (!request.ok) { status.textContent = request.error; return; }
    submit.disabled = true;
    status.textContent = 'Searching the playbooks…';
    let result;
    try {
      result = await ask(request.body);
    } catch {
      result = { status: 0 };
    }
    submit.disabled = false;
    status.textContent = '';
    if (result.status !== 200 || !result.answer) {
      output.append(element('p', 'pb-chat-error', errorMessage(result.status)));
      return;
    }
    render(output, result.answer);
  });
}

function render(output, answer) {
  if (answer.refused) {
    const notice = element('div', 'pb-chat-refusal');
    notice.append(element('p', '', answer.answer || REFUSAL_NOTE));
    output.append(notice);
    return;
  }
  output.append(element('p', 'pb-chat-answer', answer.answer));
  if (answer.citations.length > 0) {
    const list = element('ul', 'pb-chat-citations');
    const root = siteRoot();
    for (const citation of answer.citations) {
      const item = element('li');
      const href = citationHref(citation.url, root);
      if (href) {
        const link = element('a', '', citationLabel(citation));
        link.href = href;
        item.append(link);
      } else {
        item.textContent = citationLabel(citation);
      }
      list.append(item);
    }
    output.append(list);
  }
  output.append(element('p', 'pb-chat-advisory', ADVISORY));
}

build();
