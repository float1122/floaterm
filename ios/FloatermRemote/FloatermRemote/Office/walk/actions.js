// The only place that sends operating actions. In the FloaTerm app (window.__floatHost, see
// BRIDGE.md) they go through host.act and fetch is never used; otherwise a same-origin JSON POST
// to /act/*. No backend exists yet for the web path: 404/405/501 or a network failure keeps the
// draft in memory (never localStorage) and reports "recorded". Nothing is ever sent automatically.

import { getHost, hostAct } from './host.js';

const ENDPOINT = {
  todo: '/act/todo', order: '/act/order', decide: '/act/decide', withdraw: '/act/withdraw', note: '/act/note',
  blocked_note: '/act/blocked_note',
};
// Full todo id: uppercase UUID, exactly 36 characters (no prefix matching).
const TODO_ID = /^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$/;
const MAX_TEXT = 500;
const NOT_CONNECTED = [404, 405, 501];
// Text goes into a session's input: a newline would be Enter, ESC could drive the terminal.
const CONTROL = /[\u0000-\u001f\u007f-\u009f]/u;

const drafts = []; // in-memory only, lost on reload by design

function clean(v, max) {
  return typeof v === 'string' ? v.trim().slice(0, max || MAX_TEXT) : '';
}

function body(kind, p) {
  if (kind === 'todo') return { agentId: clean(p.agentId, 40), session: clean(p.session, 60), title: clean(p.text, 200) };
  if (kind === 'order') return { agentId: clean(p.agentId, 40), session: clean(p.session, 60), text: clean(p.text) };
  if (kind === 'withdraw') return { id: clean(p.id, 16) };
  if (kind === 'note') return { id: clean(p.id, 16), text: clean(p.text) };
  if (kind === 'blocked_note') {
    return { id: typeof p.id === 'string' && TODO_ID.test(p.id) ? p.id : '', text: clean(p.text) };
  }
  return { id: clean(p.id, 16), choice: clean(p.choice, 200) };
}

// Required non-empty fields per kind; todo/order need one of title/text.
function complete(kind, data) {
  if (kind === 'decide') return Boolean(data.id && data.choice);
  if (kind === 'withdraw') return Boolean(data.id);
  if (kind === 'note' || kind === 'blocked_note') return Boolean(data.id && data.text);
  return Boolean(data.title || data.text);
}

// -> Promise<{ status: 'sent' | 'recorded' | 'cancelled' | 'invalid', http?: number, error?: string }>
export async function send(kind, payload) {
  if (!Object.prototype.hasOwnProperty.call(ENDPOINT, kind)) return { status: 'invalid' };
  const data = body(kind, payload || {});
  if (!complete(kind, data)) return { status: 'invalid' };
  if (Object.values(data).some((v) => CONTROL.test(v))) return { status: 'invalid', reason: 'control' };
  const host = getHost();
  if (host) {
    const r = await hostAct(host, kind, data);
    if (r.ok) return r.held ? { status: 'sent', held: true } : { status: 'sent' };
    if (r.error === 'cancelled') return { status: 'cancelled' };
    drafts.push({ kind, data, at: Date.now(), error: r.error });
    return { status: 'recorded', error: r.error };
  }
  let http = 0;
  try {
    const resp = await fetch(ENDPOINT[kind], {
      method: 'POST',
      credentials: 'same-origin',
      cache: 'no-store',
      headers: { 'Content-Type': 'application/json', 'X-Sim-Action': '1' },
      body: JSON.stringify(data),
    });
    http = resp.status;
    if (resp.ok) return { status: 'sent', http };
  } catch (e) {
    http = 0;
  }
  drafts.push({ kind, data, at: Date.now(), http });
  return { status: 'recorded', http, notConnected: http === 0 || NOT_CONNECTED.includes(http) };
}

export function draftCount() { return drafts.length; }

/**
 * What decide sends for the option at position i ('' = nothing to send; send() then returns invalid).
 * The option id (a-z = position in the decision record) when the data has a valid one. In the app
 * nothing else: a shown position can differ from the record's position, and a label can be ambiguous.
 * In the web mode only, an id-less option falls back to its label unless the label is shown twice.
 */
export function decideChoice(q, i) {
  const options = Array.isArray(q && q.options) ? q.options : [];
  if (!Number.isInteger(i) || i < 0 || i >= options.length) return '';
  const id = Array.isArray(q.optionIds) ? q.optionIds[i] : undefined;
  if (typeof id === 'string' && /^[a-z]$/.test(id)) return id;
  if (getHost()) return '';
  const label = String(options[i]);
  return options.filter((o) => String(o) === label).length > 1 ? '' : label;
}
