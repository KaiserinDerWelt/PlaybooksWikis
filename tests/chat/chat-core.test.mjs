// node --test tests/chat
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  buildAskBody, parseAnswer, citationHref, citationLabel, errorMessage, tokenFromAuthMe,
} from '../../src/PlaybookSite/assets/chat/chat-core.js';

test('request body carries the trimmed question and never an index', () => {
  const r = buildAskBody('  MFA prompts  ');
  assert.equal(r.ok, true);
  assert.deepEqual(JSON.parse(r.body), { question: 'MFA prompts' });
});

test('empty and oversized questions are refused before sending', () => {
  assert.equal(buildAskBody('   ').ok, false);
  assert.equal(buildAskBody('x'.repeat(2001)).ok, false);
  assert.equal(buildAskBody('x'.repeat(2000)).ok, true);
});

test('answers and refusals parse; malformed bodies do not', () => {
  const a = parseAnswer({ answer: 'Reset the password.', refused: false, citations: [{ page: 'a/b.md', heading: 'Containment', url: 'a/b/#containment' }] });
  assert.deepEqual(a.citations, [{ page: 'a/b.md', heading: 'Containment', url: 'a/b/#containment' }]);
  assert.equal(parseAnswer({ answer: 'No playbook covers this.', refused: true }).citations.length, 0);
  assert.equal(parseAnswer(null), null);
  assert.equal(parseAnswer('text'), null);
  assert.equal(parseAnswer({ answer: 1, refused: false }), null);
  assert.equal(parseAnswer({ answer: 'x' }), null);
});

test('citation entries without page or heading are dropped', () => {
  const a = parseAnswer({ answer: 'x', refused: false, citations: [{ page: 'a.md' }, null, { page: 'b.md', heading: 'H', url: 5 }] });
  assert.deepEqual(a.citations, [{ page: 'b.md', heading: 'H', url: '' }]);
});

test('citation links resolve against the site root, including from nested pages', () => {
  const root = 'https://playbooks.example/';
  assert.equal(citationHref('account-compromise/mfa-fatigue/#containment', root), 'https://playbooks.example/account-compromise/mfa-fatigue/#containment');
  assert.equal(citationHref('ransomware/contenci%C3%B3n-inicial/#triage', 'https://playbooks.example/sub/'), 'https://playbooks.example/sub/ransomware/contenci%C3%B3n-inicial/#triage');
});

test('citation links outside the site are not produced', () => {
  const root = 'https://playbooks.example/sub/';
  for (const url of ['javascript:alert(1)', 'JAVASCRIPT:x', 'https://evil.example/', '//evil.example/x', '/elsewhere/', '../outside/', 'data:text/html,x', 'a\\b', '', null]) {
    assert.equal(citationHref(url, root), null, String(url));
  }
});

test('citation labels show page and heading', () => {
  assert.equal(citationLabel({ page: 'phishing/credential-phishing-link.md', heading: 'Containment' }), 'phishing/credential-phishing-link › Containment');
});

test('each failure status has a message, and unknown ones fall back', () => {
  assert.match(errorMessage(401), /session/);
  assert.match(errorMessage(403), /account/);
  assert.match(errorMessage(429), /Too many/);
  assert.match(errorMessage(0), /unavailable/);
  assert.match(errorMessage(502), /unavailable/);
});

test('the access token comes from the first token store entry', () => {
  assert.equal(tokenFromAuthMe([{ access_token: 'abc', provider_name: 'aad' }]), 'abc');
  assert.equal(tokenFromAuthMe([]), null);
  assert.equal(tokenFromAuthMe([{ id_token: 'x' }]), null);
  assert.equal(tokenFromAuthMe({}), null);
});
