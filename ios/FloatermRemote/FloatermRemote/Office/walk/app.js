// FloaTerm Office — wiring: data polling, HUD, panels, toasts, frame loop.
// Security: data and typed text only via textContent / createTextNode / canvas fillText.

import { painter, personaFor, tokenColor, ST } from './pixel.js';
import { createScene, applyData, layout, update, agentAt, counts, questsFor, STATE_LABEL, BADGE_KEY,
  startErrand, createPlayer, placePlayer, roomBounds } from './scene.js';
import { createRenderer as createRenderer2d } from './render2d.js';
import { send, decideChoice } from './actions.js';
import { getHost, loadOffice } from './host.js';
import { filterMessages, newMessages, planWalks, bubbleText } from './chat.js';
import { joystickVector, stepPlayer } from './controls.js';
import { createView, toggleMode, goRoom } from './view.js';
import { buildTaskList, fillProjectStrip, roomProjects } from './progress.js';

const POLL_MS = 30000;
const $ = (id) => document.getElementById(id);
const STAGE = $('stage');
let CANVAS = $('world');
const PANEL = $('panel');
const QUESTS = $('quests');
const TOASTS = $('toasts');

const CHAT = $('chat');
const BUBBLES = $('bubbles');

const scene = createScene();
scene.player = createPlayer();
const renderer = await createWorldRenderer();

// 3D first; if WebGL2 or the module fails, fall back to the 2D pixel renderer.
async function createWorldRenderer() {
  try {
    const mod = await import('./render3d.js');
    return mod.createRenderer(CANVAS);
  } catch (err) {
    console.warn('3D view unavailable, using 2D');
    // a canvas that already tried WebGL may refuse a 2D context: swap in a fresh one
    const fresh = CANVAS.cloneNode(false);
    fresh.classList.remove('gl');
    CANVAS.replaceWith(fresh);
    CANVAS = fresh;
    return createRenderer2d(CANVAS);
  }
}
const mqReduce = window.matchMedia('(prefers-reduced-motion: reduce)');
scene.reducedMotion = mqReduce.matches;

let lastData = null;
let lastOK = null;
let firstData = true;
let inFlight = false;
let scale = 1;
const flags = { auth: false, net: null, schema: false };
const questState = new Map(); // quest id -> { choice, text, sending, done }
let seenQuestIds = new Set();
let seenAlertIds = new Set();

// ---------- tiny DOM helpers (text only)
function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined && text !== null) e.textContent = String(text);
  return e;
}
function button(cls, text, onClick) {
  const b = el('button', cls, text);
  b.type = 'button';
  b.addEventListener('click', onClick);
  return b;
}
function pixelCanvas(cssW, cssH, draw) {
  const c = document.createElement('canvas');
  const dpr = window.devicePixelRatio || 1;
  c.width = Math.round(cssW * dpr);
  c.height = Math.round(cssH * dpr);
  c.style.width = cssW + 'px';
  c.style.height = cssH + 'px';
  const g = c.getContext('2d');
  g.setTransform(dpr, 0, 0, dpr, 0, 0);
  draw(painter(g), g);
  return c;
}
function paintIcon(id, fn) {
  const c = $(id);
  const g = c.getContext('2d');
  g.clearRect(0, 0, c.width, c.height);
  fn(painter(g));
}

// ---------- time (Asia/Seoul)
const fmt = new Intl.DateTimeFormat('ko-KR', { timeZone: 'Asia/Seoul', month: 'numeric', day: 'numeric', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' });
function kst(d) {
  const o = {};
  fmt.formatToParts(d).forEach((p) => { o[p.type] = p.value; });
  return { mo: Number(o.month), d: Number(o.day), h: Number(o.hour), m: Number(o.minute) };
}
const pad2 = (n) => String(n).padStart(2, '0');
const hm = (d) => { const k = kst(d); return pad2(k.h) + ':' + pad2(k.m); };
const mdhm = (d) => { const k = kst(d); return k.mo + '/' + k.d + ' ' + pad2(k.h) + ':' + pad2(k.m); };

let clockKey = '';
function tickClock() {
  const now = new Date();
  const k = kst(now);
  const key = k.h + ':' + k.m;
  if (key !== clockKey) {
    clockKey = key;
    $('clock').textContent = pad2(k.h) + ':' + pad2(k.m);
    const day = k.h >= 6 && k.h < 19;
    paintIcon('icoClock', (P) => (day ? P.sunIco(16, 16) : P.moonIco(16, 16)));
  }
  renderFresh();
}
function renderFresh() {
  const f = $('fresh');
  const gd = lastData && lastData.generatedAt ? new Date(lastData.generatedAt) : null;
  if (!gd || isNaN(gd.getTime())) { f.textContent = lastData ? '기준 시각 모름' : '불러오는 중'; f.className = 'stale'; return; }
  const ago = Math.floor((Date.now() - gd.getTime()) / 60000);
  f.textContent = ago > 5 ? '데이터 ' + ago + '분 전' : '데이터 ' + hm(gd);
  f.className = ago > 5 ? 'stale' : '';
}

// ---------- HUD
function renderHud(data) {
  const c = counts(scene);
  $('people').textContent = c.busy + '/' + c.total;
  const tokens = $('tokens');
  tokens.textContent = '';
  const list = data && data.tokens && Array.isArray(data.tokens.claude) ? data.tokens.claude : [];
  list.slice(0, 8).forEach((t) => {
    if (!t) return;
    // Usable share is capped by whichever window is lower (5h or weekly).
    const r5 = typeof t.remaining5h === 'number' && isFinite(t.remaining5h) ? t.remaining5h : null;
    const r7 = typeof t.remaining7d === 'number' && isFinite(t.remaining7d) ? t.remaining7d : null;
    const eff = r5 === null ? r7 : (r7 === null ? r5 : Math.min(r5, r7));
    const pct = eff === null ? null : Math.max(0, Math.min(100, Math.round(eff)));
    const col = tokenColor(pct);
    const chip = el('div', 'chip tok');
    const name = String(t.id === null || t.id === undefined ? '계정' : t.id);
    const wk = r7 === null ? '' : ' · 주간 ' + Math.round(r7) + '%';
    chip.title = '토큰 · ' + name + ' · 5시간 ' + (r5 === null ? '?' : Math.round(r5) + '%') + wk + (t.note ? ' · ' + String(t.note) : '');
    const row = el('div', 'row');
    row.appendChild(pixelCanvas(14, 14, (P) => P.coinIco(7, 7)));
    row.appendChild(el('span', 'name', name)); // coin icon already says "token"; full text is in the title
    const p = el('span', 'pct', pct === null ? '?' : pct + '%');
    p.style.color = col;
    row.appendChild(p);
    chip.appendChild(row);
    const bar = el('div', 'bar');
    const on = pct === null ? 0 : Math.round(pct / 10);
    for (let i = 0; i < 10; i++) {
      const seg = el('i');
      if (i < on) seg.style.background = col;
      bar.appendChild(seg);
    }
    chip.appendChild(bar);
    tokens.appendChild(chip);
  });
  const td = data && data.todos;
  const bs = td && td.byStatus ? td.byStatus : null;
  const n = (v) => (typeof v === 'number' && isFinite(v) ? v : 0);
  const plus = td && td.truncated ? '+' : '';
  $('tOpen').textContent = bs ? n(bs.todo) + n(bs.assigned) + plus : '-';
  $('tProg').textContent = bs ? String(n(bs.in_progress)) : '-';
  $('tBlock').textContent = bs ? String(n(bs.blocked)) : '-';
  const qn = scene.quests.length;
  const urgent = scene.quests.some((q) => q.urgent);
  $('questCount').textContent = String(qn);
  const qb = $('questBtn');
  qb.classList.toggle('has', qn > 0 && !urgent);
  qb.classList.toggle('urgent', urgent);
  qb.setAttribute('aria-label', '결정 대기 ' + qn + '개' + (urgent ? ', 긴급 있음' : ''));
  const errs = data && Array.isArray(data.errors) ? data.errors.slice(0, 6).map(String) : [];
  $('errors').textContent = errs.length ? '수집 알림: ' + errs.join(' · ') : '';
}

function renderAlert() {
  const msgs = [];
  if (flags.auth) msgs.push('다시 로그인해 줘');
  else if (flags.net) msgs.push(flags.net);
  if (flags.schema) msgs.push('데이터 형식 바뀜');
  $('alert').textContent = msgs.join(' · ');
  $('alert').hidden = msgs.length === 0;
}

function renderLegend() {
  const lg = $('legend');
  lg.textContent = '';
  ['work', 'idle', 'rest', 'block', 'alert', 'unk'].forEach((k) => {
    const s = el('span');
    s.appendChild(pixelCanvas(20, 20, (P) => P.badge(10, 9, k, false)));
    s.appendChild(document.createTextNode(ST[k][1]));
    lg.appendChild(s);
  });
  const s = el('span');
  s.appendChild(pixelCanvas(20, 20, (P) => P.scroll(10, 10, 1)));
  s.appendChild(document.createTextNode('결정 대기 있음'));
  lg.appendChild(s);
}

// ---------- toasts
function toast(text, kind, onClick) {
  const t = el('div', 'toast' + (kind ? ' ' + kind : ''), text);
  if (onClick) { t.addEventListener('click', onClick); t.setAttribute('role', 'button'); }
  TOASTS.appendChild(t);
  while (TOASTS.children.length > 4) TOASTS.removeChild(TOASTS.firstChild);
  setTimeout(() => { if (t.parentNode) t.parentNode.removeChild(t); }, 4500);
}
const ACT_ERROR_TEXT = {
  denied: '권한이 없어', invalid: '받는 쪽이 거절했어', not_found: '그 칸을 못 찾았어 (닫혔거나 바뀜)',
  rate_limited: '너무 자주 보냈어', offline: '맥이랑 연결이 끊겼어', failed: '보내기 실패',
};
function actionToast(res) {
  if (res.status === 'sent' && res.held) toast('세션이 꺼져 있어서 할 일로 남겼어', '');
  else if (res.status === 'sent') toast('보냈어', '');
  else if (res.status === 'cancelled') toast('취소했어', '');
  else if (res.status === 'recorded' && res.error) toast((ACT_ERROR_TEXT[res.error] || '보내기 실패') + ' — 기록만 했어', 'warn');
  else if (res.status === 'recorded') {
    toast(res.notConnected ? '운영 연결 전이야 — 기록만 했어' : '보내기 실패 (HTTP ' + res.http + ') — 기록만 했어', 'warn');
  } else if (res.reason === 'control') toast('줄바꿈이나 특수 제어 문자는 못 보내 — 한 줄로 적어 줘', 'warn');
  else toast('내용을 적어 줘', 'warn');
}

// ---------- character panel
let panelAgentId = null;
let panelInfo = null;

function openPanel(ag) {
  closeQuests();
  scene.selectedId = ag.id;
  if (panelAgentId !== ag.id) {
    panelAgentId = ag.id;
    PANEL.textContent = '';
    PANEL.appendChild(button('close', '×', closePanel));
    PANEL.lastElementChild.setAttribute('aria-label', '닫기');
    panelInfo = el('div');
    PANEL.appendChild(panelInfo);
    PANEL.appendChild(buildActions(ag));
  }
  fillPanelInfo(ag);
  PANEL.hidden = false;
}
function closePanel() {
  PANEL.hidden = true;
  PANEL.textContent = '';
  panelAgentId = null;
  panelInfo = null;
  scene.selectedId = null;
}

function fillPanelInfo(ag) {
  panelInfo.textContent = '';
  const head = el('div', 'p-head');
  head.appendChild(pixelCanvas(96, 120, (P) => {
    P.R(0, 0, 96, 120, '#d9a86c');
    for (let y = 15; y < 120; y += 16) P.R(0, y, 96, 1, '#c08f55');
    P.R(0, 96, 96, 24, '#c08f55');
    P.sprite(32, 40, personaFor(ag.id, ag.controller), 'front', 'stand');
  }));
  head.lastChild.className = 'portrait';
  const tt = el('div', 'p-title');
  tt.appendChild(el('h2', '', ag.name));
  const st = el('span', 'pill');
  const dot = el('i');
  dot.style.background = ST[BADGE_KEY[ag.state]][0];
  st.appendChild(dot);
  st.appendChild(document.createTextNode(STATE_LABEL[ag.state] || '확인 불가'));
  tt.appendChild(st);
  if (ag.controller) tt.appendChild(el('span', 'pill crown', '컨트롤러'));
  const room = scene.roomById.get(ag.roomId);
  tt.appendChild(el('div', 'p-meta', (room ? room.name : '') + (ag.account ? ' · 계정 ' + ag.account : '')));
  tt.appendChild(el('div', 'p-meta', '서브에이전트 ' + (ag.subagents === null ? '모름' : ag.subagents + '명')));
  head.appendChild(tt);
  panelInfo.appendChild(head);

  const s1 = el('div', 'sec');
  s1.appendChild(el('h3', '', '할 일'));
  const stats = el('div', 'stats');
  [['열림', ag.todo.open], ['진행', ag.todo.inProgress], ['막힘', ag.todo.blocked]].forEach((p) => {
    const b = el('div', 'stat');
    b.appendChild(el('b', '', p[1] === null ? '-' : p[1]));
    b.appendChild(el('small', '', p[0]));
    stats.appendChild(b);
  });
  s1.appendChild(stats);
  panelInfo.appendChild(s1);

  const s2 = el('div', 'sec');
  s2.appendChild(el('h3', '', '지금 맡은 일'));
  // each todo with its project bars under it (app path only)
  s2.appendChild(buildTaskList(ag.taskRows));
  panelInfo.appendChild(s2);

  const qn = questsFor(scene, ag);
  if (qn) {
    const s3 = el('div', 'sec');
    s3.appendChild(button('btn gold', '결정 대기 ' + qn + '개 보기', () => openQuests(ag.name)));
    panelInfo.appendChild(s3);
  }
}

function buildActions(ag) {
  const sec = el('div', 'sec');
  sec.appendChild(el('h3', '', '명령'));
  const acts = el('div', 'acts');
  const form = el('div', 'form');
  form.hidden = true;
  let kind = null;
  const hint = el('div', 'hint');
  const ta = el('textarea');
  ta.maxLength = 500;
  const sendBtn = button('btn', '보내기', async () => {
    const text = ta.value.trim();
    if (!text) { toast('내용을 적어 줘', 'warn'); return; }
    sendBtn.disabled = true;
    const target = scene.agents.get(ag.id) || ag;
    const res = await send(kind, { agentId: ag.id, session: target.name, text });
    sendBtn.disabled = false;
    actionToast(res);
    // cancelled (Face ID declined) keeps the text so it can be sent again
    if (res.status === 'sent' || res.status === 'recorded') { ta.value = ''; form.hidden = true; }
  });
  const cancel = button('btn ghost', '취소', () => { ta.value = ''; form.hidden = true; });
  const row = el('div', 'row');
  row.appendChild(cancel);
  row.appendChild(sendBtn);
  form.appendChild(hint);
  form.appendChild(ta);
  form.appendChild(row);
  const openForm = (k) => {
    kind = k;
    ta.maxLength = k === 'todo' ? 200 : 500;
    hint.textContent = k === 'todo' ? '이 세션의 할 일 목록에 새 일로 올려' : '이 세션 창에 지시 한 줄을 보내';
    ta.placeholder = k === 'todo' ? '할 일 제목' : '지시 내용';
    sendBtn.textContent = k === 'todo' ? '할 일 주기' : '지시 보내기';
    form.hidden = false;
    ta.focus();
  };
  acts.appendChild(button('btn', '할 일 주기', () => openForm('todo')));
  acts.appendChild(button('btn blue', '지시 보내기', () => openForm('order')));
  sec.appendChild(acts);
  sec.appendChild(form);
  sec.appendChild(el('div', 'note', '보내기를 눌러야만 전송돼. 자동으로 보내는 건 없어'));
  return sec;
}

// ---------- quest log
let questFilter = null;
let questSig = '';

function openQuests(filter) {
  if (!PANEL.hidden) closePanel();
  questFilter = typeof filter === 'string' ? filter : null;
  questSig = '';
  renderQuests();
  QUESTS.hidden = false;
  $('questBtn').setAttribute('aria-expanded', 'true');
}
function closeQuests() {
  QUESTS.hidden = true;
  QUESTS.textContent = '';
  questSig = '';
  $('questBtn').setAttribute('aria-expanded', 'false');
}

// 막힘 items from office.json `blocked[]`; 진행 중 from todos.recent (status in_progress).
function cut(v, max) {
  if (typeof v !== 'string') return '';
  const s = v.trim();
  return s.length > max ? s.slice(0, max) : s;
}
function blockedItems(data) {
  const raw = data && Array.isArray(data.blocked) ? data.blocked : [];
  return raw.filter((b) => b && typeof b === 'object' && typeof b.id === 'string' && b.id).slice(0, 50).map((b) => ({
    id: b.id.trim().slice(0, 40), title: cut(b.title, 80) || '제목 없음', who: cut(b.who, 40), since: cut(b.since, 40), detail: cut(b.detail, 600),
  }));
}
function progressItems(data) {
  const raw = data && data.todos && Array.isArray(data.todos.recent) ? data.todos.recent : [];
  return raw.filter((t) => t && typeof t === 'object' && t.status === 'in_progress').slice(0, 20).map((t, i) => ({
    key: i + '|' + cut(t.title, 60), title: cut(t.title, 60) || '제목 없음', who: cut(t.who, 40), since: cut(t.at, 40),
  }));
}
const bySession = (who) => !questFilter || who.toLowerCase() === questFilter.toLowerCase();

function renderQuests() {
  const list = scene.quests.filter((q) => bySession(q.session));
  const blocked = blockedItems(lastData).filter((b) => bySession(b.who));
  const prog = progressItems(lastData).filter((p) => bySession(p.who));
  const sig = (questFilter || '') + '|' + list.map((q) => q.id).join(',') + '|' + blocked.map((b) => b.id + b.title + b.detail).join(',')
    + '|' + prog.map((p) => p.key + p.who).join(',');
  if (sig === questSig) return; // keep typing / selection intact between polls
  questSig = sig;
  QUESTS.textContent = '';
  QUESTS.appendChild(button('close', '×', closeQuests));
  QUESTS.lastElementChild.setAttribute('aria-label', '닫기');
  const head = el('div', 'q-head');
  head.appendChild(pixelCanvas(28, 28, (P) => P.scroll(14, 14, 1.6)));
  head.appendChild(el('h2', '', '퀘스트'));
  QUESTS.appendChild(head);
  if (questFilter) QUESTS.appendChild(button('qs', questFilter + ' 것만 보는 중 · 전체 보기', () => openQuests(null)));
  QUESTS.appendChild(el('h3', 'q-sec', '결정 대기 ' + list.length));
  if (!list.length) QUESTS.appendChild(el('div', 'empty', '지금 결정 대기 없어'));
  list.forEach((q) => QUESTS.appendChild(questCard(q)));
  QUESTS.appendChild(el('h3', 'q-sec', '막힘 ' + blocked.length));
  if (!blocked.length) QUESTS.appendChild(el('div', 'empty', '막힌 일 없어'));
  blocked.forEach((b) => QUESTS.appendChild(blockedCard(b)));
  QUESTS.appendChild(el('h3', 'q-sec', '진행 중 ' + prog.length));
  if (!prog.length) QUESTS.appendChild(el('div', 'empty', '진행 중인 일 없어'));
  prog.forEach((p) => QUESTS.appendChild(progressCard(p)));
}

// Tap the title to open the details (kept open across polls).
const openItems = new Set();
function expandable(cls, key, title, fill) {
  const card = el('div', 'quest ' + cls);
  const body = el('div', 'qbody');
  body.hidden = !openItems.has(key);
  const head = button('qhead', title, () => {
    body.hidden = !body.hidden;
    if (body.hidden) openItems.delete(key); else openItems.add(key);
    head.setAttribute('aria-expanded', String(!body.hidden));
  });
  head.setAttribute('aria-expanded', String(!body.hidden));
  card.appendChild(head);
  fill(body);
  card.appendChild(body);
  return card;
}
function itemMeta(who, since) {
  const meta = el('div', 'qm');
  if (who) {
    const ag = findAgentByName(who);
    if (ag) meta.appendChild(button('qs', who, () => openPanel(ag)));
    else meta.appendChild(el('span', '', who));
  }
  const d = since ? new Date(since) : null;
  if (d && !isNaN(d.getTime())) meta.appendChild(el('span', '', mdhm(d) + '부터'));
  return meta;
}

// A poll may redraw a card while its send is awaited: the drawn card then shows the
// locked state, so redraw once more when the send settles to show its outcome.
function redrawIfReplaced(btn) {
  if (btn.isConnected || QUESTS.hidden) return;
  questSig = '';
  renderQuests();
}

const blockedState = new Map(); // blocked id -> { text, sending, done, doneText }
function blockedCard(b) {
  const s = blockedState.get(b.id) || { text: '', sending: false, done: false, doneText: '' };
  blockedState.set(b.id, s);
  return expandable('blocked', 'b|' + b.id, b.title, (body) => {
    body.appendChild(itemMeta(b.who, b.since));
    if (b.detail) body.appendChild(el('div', 'qd', b.detail));
    // Opinion box: same one-reply locking as the decision-card note.
    const form = el('div', 'form');
    const ta = el('textarea');
    ta.maxLength = 500;
    ta.placeholder = '의견 적기';
    ta.setAttribute('aria-label', '의견');
    ta.value = s.text;
    ta.addEventListener('input', () => { s.text = ta.value; });
    form.appendChild(ta);
    const doneLine = el('div', 'done');
    doneLine.hidden = !s.done;
    doneLine.textContent = s.doneText || '';
    const sendBtn = button('btn', '보내기', async () => {
      const text = s.text.trim();
      if (!text) { toast('의견을 적어 줘', 'warn'); return; }
      if (s.sending || s.done) return;
      // Kept in the id-keyed state so a redraw during the send keeps the button locked.
      s.sending = true;
      sendBtn.disabled = true;
      let res;
      try { res = await send('blocked_note', { id: b.id, text }); } finally { s.sending = false; }
      actionToast(res);
      if (res.status === 'sent' || res.status === 'recorded') {
        s.done = true;
        const head = res.status !== 'sent' ? '기록만 함 · ' : res.held ? '세션 꺼짐 · 할 일로 남김 · ' : '';
        s.doneText = head + '의견 보냄: ' + text;
        doneLine.textContent = s.doneText;
        doneLine.hidden = false;
      }
      sendBtn.disabled = s.done;
      redrawIfReplaced(sendBtn);
    });
    sendBtn.disabled = s.done || s.sending;
    const row = el('div', 'row');
    row.appendChild(sendBtn);
    form.appendChild(row);
    body.appendChild(form);
    body.appendChild(doneLine);
  });
}
function progressCard(p) {
  return expandable('prog', 'p|' + p.key, p.title, (body) => {
    body.appendChild(itemMeta(p.who, p.since));
    body.appendChild(el('div', 'qd', p.title));
  });
}

function questCard(q) {
  const s = questState.get(q.id) || { choice: '', idx: -1, text: '', sending: false, done: false };
  questState.set(q.id, s);
  // A refresh may reorder or change options: drop a pick that no longer points at the same label.
  if (s.idx >= 0 && q.options[s.idx] !== s.choice) { s.idx = -1; s.choice = ''; }
  const card = el('div', 'quest' + (q.urgent ? ' urgent' : ''));
  card.appendChild(el('div', 'qt', q.title));
  const meta = el('div', 'qm');
  if (q.urgent) meta.appendChild(el('span', 'tag-urgent', '긴급'));
  if (q.session) {
    const ag = findAgentByName(q.session);
    if (ag) meta.appendChild(button('qs', q.session, () => openPanel(ag)));
    else meta.appendChild(el('span', '', q.session));
  }
  const cd = q.createdAt ? new Date(q.createdAt) : null;
  if (cd && !isNaN(cd.getTime())) meta.appendChild(el('span', '', mdhm(cd)));
  card.appendChild(meta);

  const doneLine = el('div', 'done');
  doneLine.hidden = true;
  // One reply per card: approve, opinion or cancel. Buttons stay off while one is in flight.
  const actBtns = [];
  async function act(kind, payload, label) {
    if (s.sending || s.done) return;
    // Kept in the id-keyed state so a redraw during the send keeps the buttons locked.
    s.sending = true;
    actBtns.forEach((b) => { b.disabled = true; });
    let res;
    try { res = await send(kind, payload); } finally { s.sending = false; }
    actionToast(res);
    if (res.status === 'sent' || res.status === 'recorded') {
      s.done = true;
      const head = res.status !== 'sent' ? '기록만 함 · ' : res.held ? '세션 꺼짐 · 할 일로 남김 · ' : '';
      s.doneText = head + label;
      doneLine.textContent = s.doneText;
      doneLine.hidden = false;
    }
    // A card gets one reply: once done, its buttons stay off.
    actBtns.forEach((b) => { b.disabled = s.done; });
    if (actBtns.length) redrawIfReplaced(actBtns[0]);
  }

  const approve = button('btn gold', '승인', async () => {
    if (!s.choice) { toast('먼저 선택지를 골라 줘', 'warn'); return; }
    // Use the picked position, not indexOf: two options may share the same (cut) label.
    const sent = decideChoice(q, s.idx);
    if (!sent) { toast('이 선택지는 여기서 못 보내 — 결정 목록에서 답해 줘', 'warn'); return; }
    await act('decide', { id: q.id, choice: sent }, '승인 보냄: ' + s.choice);
  });
  const noteBtn = button('btn', '의견 보내기', async () => {
    const text = s.text.trim();
    if (!text) { toast('의견을 적어 줘', 'warn'); return; }
    await act('note', { id: q.id, text }, '의견 보냄: ' + text);
  });
  const cancelBtn = button('btn', '취소', async () => {
    await act('withdraw', { id: q.id }, '취소 보냄');
  });

  if (q.options.length) {
    const opts = el('div', 'opts');
    const recIdx = q.recommend ? q.options.findIndex((o) => o === q.recommend || o.startsWith(q.recommend) || q.recommend.startsWith(o)) : -1;
    const btns = [];
    q.options.forEach((o, i) => {
      const b = button('opt' + (i === recIdx ? ' rec' : ''), null, () => {
        s.choice = o;
        s.idx = i;
        btns.forEach((x) => x.setAttribute('aria-pressed', String(x === b)));
        approve.textContent = '「' + o + '」(으)로 승인';
      });
      b.appendChild(el('span', '', o));
      if (i === recIdx) b.appendChild(el('em', '', '추천'));
      b.setAttribute('aria-pressed', String(s.idx === i));
      btns.push(b);
      opts.appendChild(b);
    });
    card.appendChild(opts);
    if (q.recommend && recIdx === -1) card.appendChild(el('div', 'recline', '추천: ' + q.recommend));
    if (s.choice) approve.textContent = '「' + s.choice + '」(으)로 승인';
  } else if (q.recommend) {
    card.appendChild(el('div', 'recline', '추천: ' + q.recommend));
  }
  // Opinion box: the owner's own words go to the session that asked (BRIDGE.md `note`).
  const form = el('div', 'form');
  const ta = el('textarea');
  ta.maxLength = 500;
  ta.placeholder = '의견 적기';
  ta.setAttribute('aria-label', '의견');
  ta.value = s.text;
  ta.addEventListener('input', () => { s.text = ta.value; });
  form.appendChild(ta);
  card.appendChild(form);
  const row = el('div', 'form');
  if (q.options.length) { row.appendChild(approve); actBtns.push(approve); }
  const sub = el('div', 'row');
  sub.appendChild(noteBtn);
  sub.appendChild(cancelBtn);
  row.appendChild(sub);
  actBtns.push(noteBtn, cancelBtn);
  if (s.done || s.sending) actBtns.forEach((b) => { b.disabled = true; });
  if (s.done) {
    doneLine.textContent = s.doneText || '';
    doneLine.hidden = false;
  }
  card.appendChild(row);
  card.appendChild(doneLine);
  return card;
}

function findAgentByName(name) {
  const k = name.trim().toLowerCase();
  let hit = null;
  scene.agents.forEach((ag) => { if (!hit && !ag.removing && ag.name.toLowerCase() === k) hit = ag; });
  return hit;
}

// ---------- news between polls
function announce() {
  const qIds = new Set(scene.quests.map((q) => q.id));
  const alerts = new Set();
  scene.agents.forEach((ag) => { if (!ag.removing && ag.state === 'alert') alerts.add(ag.id); });
  if (!firstData) {
    scene.quests.forEach((q) => {
      if (!seenQuestIds.has(q.id)) toast('새 퀘스트 — ' + q.title, 'quest', () => openQuests(null));
    });
    alerts.forEach((id) => {
      if (!seenAlertIds.has(id)) {
        const ag = scene.agents.get(id);
        toast('경고 — ' + ag.name, 'alert', () => openPanel(ag));
      }
    });
  }
  seenQuestIds = qIds;
  seenAlertIds = alerts;
}

// ---------- chat (left panel): messages between sessions, filtered by picked sessions
let chatPicked = null; // Set of agent ids, null = everyone
const endId = (end) => (end && typeof end === 'object' && typeof end.agentId === 'string' ? end.agentId : '');
const endName = (end) => {
  if (!end || typeof end !== 'object') return '?';
  const ag = scene.agents.get(endId(end));
  return cut(typeof end.name === 'string' ? end.name : '', 40) || (ag ? ag.name : '?');
};

function openChat(open) {
  CHAT.hidden = !open;
  $('chatBtn').setAttribute('aria-expanded', String(open));
  if (open) renderChat();
}
function renderChat() {
  if (CHAT.hidden) return;
  const chips = $('chatChips');
  chips.textContent = '';
  const pick = (b, on) => b.setAttribute('aria-pressed', String(on));
  const all = button('', '전체', () => { chatPicked = null; renderChat(); });
  pick(all, chatPicked === null);
  chips.appendChild(all);
  const people = [];
  scene.agents.forEach((ag) => { if (!ag.removing) people.push(ag); });
  people.sort((a, b) => a.name.localeCompare(b.name, 'ko'));
  people.forEach((ag) => {
    const b = button('', ag.name, () => {
      const next = new Set(chatPicked || []);
      if (next.has(ag.id)) next.delete(ag.id); else next.add(ag.id);
      chatPicked = next.size ? next : null;
      renderChat();
    });
    pick(b, !!(chatPicked && chatPicked.has(ag.id)));
    chips.appendChild(b);
  });
  const list = $('chatList');
  const stick = list.scrollHeight - list.scrollTop - list.clientHeight < 40;
  list.textContent = '';
  const msgs = filterMessages(lastData && lastData.messages, chatPicked).slice(-200);
  if (!msgs.length) list.appendChild(el('div', 'empty', '주고받은 메시지 없어'));
  msgs.forEach((m) => {
    const row = el('div', 'msg');
    const d = new Date(m.at);
    row.appendChild(el('div', 'mh', (isNaN(d.getTime()) ? '' : hm(d) + ' · ') + endName(m.from) + ' → ' + endName(m.to)));
    row.appendChild(el('div', 'mt', typeof m.text === 'string' ? m.text.slice(0, 2000) : ''));
    list.appendChild(row);
  });
  if (stick) list.scrollTop = list.scrollHeight;
}

// ---------- speech bubbles (DOM text over the canvas) and message walks
const bubbles = new Map(); // agentId -> { node, until }
function showBubble(agentId, text, until) {
  if (!agentId || !scene.agents.has(agentId)) return;
  let b = bubbles.get(agentId);
  if (!b) {
    b = { node: el('div', 'bubble'), until: 0 };
    BUBBLES.appendChild(b.node);
    bubbles.set(agentId, b);
  }
  b.node.textContent = bubbleText(text);
  b.until = until;
}
function placeBubbles(now) {
  if (!bubbles.size) return;
  const cr = CANVAS.getBoundingClientRect();
  const sr = STAGE.getBoundingClientRect();
  bubbles.forEach((b, id) => {
    const ag = scene.agents.get(id);
    if (!ag || ag.removing || now > b.until) { b.node.remove(); bubbles.delete(id); return; }
    const p = renderer.screenPos ? renderer.screenPos(ag) : null;
    b.node.hidden = !p;
    if (!p) return;
    const x = Math.round(cr.left - sr.left + p.x - b.node.offsetWidth / 2);
    const y = Math.round(cr.top - sr.top + p.y - b.node.offsetHeight);
    b.node.style.transform = 'translate(' + x + 'px,' + y + 'px)';
  });
}

let seenMsgIds = null;  // null until the first data: old messages do not animate
let walkQueue = [];
const walking = new Map(); // msgId -> { from, to }
const BUBBLE_MS = 8000;
const AFTER_WALK_MS = 3000;
const WALK_QUEUE_MAX = 50; // waiting walks beyond this drop the oldest

function walkerIds() {
  const ids = new Set();
  scene.agents.forEach((ag, id) => {
    const r = scene.roomById.get(ag.roomId);
    if (!ag.removing && r && r.work) ids.add(id);
  });
  return ids;
}
function runWalks(fresh) {
  const pool = new Map([...walkQueue, ...fresh].map((m) => [m.id, m]));
  const busy = new Set([...walking.values()].map((w) => w.from));
  const plan = planWalks(walkQueue, fresh, walkerIds(), busy, 3);
  walkQueue = plan.queue.slice(-WALK_QUEUE_MAX);
  plan.start.forEach((w) => {
    if (!startErrand(scene, w.from, w.to)) return;
    walking.set(w.msgId, w);
    const m = pool.get(w.msgId);
    showBubble(w.from, m ? m.text : '', Infinity); // stays up until the walk is over
  });
}
function onMessages(data) {
  const msgs = data && Array.isArray(data.messages) ? data.messages : [];
  if (seenMsgIds === null) {
    seenMsgIds = new Set(msgs.filter((m) => m && typeof m.id === 'string').map((m) => m.id));
  } else {
    const fresh = newMessages(seenMsgIds, msgs);
    const now = performance.now();
    fresh.forEach((m) => { seenMsgIds.add(m.id); showBubble(endId(m.from), m.text, now + BUBBLE_MS); });
    if (fresh.length || walkQueue.length) runWalks(fresh);
    // Forget ids that left messages[]: the collector keeps the latest ones in time order,
    // so a dropped id never comes back as new.
    const live = new Set(msgs.map((m) => m && m.id));
    seenMsgIds.forEach((id) => { if (!live.has(id)) seenMsgIds.delete(id); });
  }
  renderChat();
}
function tickWalks(now) {
  let done = false;
  walking.forEach((w, id) => {
    const ag = scene.agents.get(w.from);
    if (ag && ag.errand && !ag.removing) return;
    // Walk over, or the walker is leaving / gone: clear its errand so it is not left busy.
    if (ag) ag.errand = null;
    walking.delete(id);
    const b = bubbles.get(w.from);
    if (b && b.until === Infinity) b.until = now + AFTER_WALK_MS;
    done = true;
  });
  if (done && walkQueue.length) runWalks([]);
}

// ---------- the owner's 「나」: joystick / keys, first or third person, office tabs
let view = createView([]);
const PLAYER_SPEED = 150; // world px/s
const keys = new Set();
let joyVec = { x: 0, y: 0 };

function renderTabs() {
  const tabs = $('tabs');
  const sig = scene.rooms.map((r) => r.id + ':' + r.name).join('|') + '|' + view.room;
  if (tabs.dataset.sig === sig) return;
  tabs.dataset.sig = sig;
  tabs.textContent = '';
  scene.rooms.forEach((r) => {
    const b = button('tab', r.name, () => switchRoom(r.id));
    b.setAttribute('role', 'tab');
    b.setAttribute('aria-selected', String(view.room === r.id));
    tabs.appendChild(b);
  });
}
// the picked room's projects only: those of its own sessions (empty on the public path)
function renderRoomProjects() {
  const box = $('roomProjects');
  const wasHidden = box.hidden;
  fillProjectStrip(box, roomProjects(scene, view.room));
  // the strip's row moves the 3D canvas: refit its height to the window
  if (box.hidden !== wasHidden && renderer.setViewport && lastW) renderer.setViewport(lastW, lastNarrow);
}
function switchRoom(id) {
  view = goRoom(view, id, scene.rooms);
  if (placePlayer(scene, scene.player, view.room)) showRoom(true);
  else if (renderer.frameRoom) renderer.frameRoom(view.room);
  renderTabs();
  renderRoomProjects();
}
// 3D: the camera glides to frame the whole picked room (name plate included), not just the
// player at the door; 2D: scroll the page to it
function showRoom(jump) {
  if (renderer.frameRoom) renderer.frameRoom(view.room);
  else focusPlayer(jump);
}
function focusPlayer(jump) {
  const me = scene.player;
  if (renderer.follow) { renderer.follow(me.pos.x, me.pos.y); return; }
  if (!jump) return;
  // 2D: scroll the page so the room is in view
  const r = scene.roomById.get(me.roomId);
  if (!r || r.y === undefined) return;
  const top = CANVAS.getBoundingClientRect().top + window.scrollY + r.y * scale - 70;
  window.scrollTo({ top: Math.max(0, top), behavior: scene.reducedMotion ? 'auto' : 'smooth' });
}
function syncView() {
  // first data (or the picked room is gone): start in the busiest room
  const fresh = !scene.rooms.some((r) => r.id === view.room);
  if (fresh) view = { ...createView(scene.rooms), mode: view.mode };
  const me = scene.player;
  const moved = me.roomId !== view.room && placePlayer(scene, me, view.room);
  if (moved || (fresh && view.room)) showRoom(false);
  renderTabs();
  renderRoomProjects();
}
function setViewMode(next) {
  view = next;
  const fp = view.mode === 'first';
  renderer.setFirstPerson(fp);
  if (!fp) focusPlayer(false);
  $('viewBtn').textContent = fp ? '3인칭' : '1인칭';
  $('viewBtn').setAttribute('aria-pressed', String(fp));
}

const KEY_DIR = {
  KeyW: [0, -1], ArrowUp: [0, -1], KeyS: [0, 1], ArrowDown: [0, 1],
  KeyA: [-1, 0], ArrowLeft: [-1, 0], KeyD: [1, 0], ArrowRight: [1, 0],
};
function typing(e) {
  const t = e.target;
  return t && (t.tagName === 'TEXTAREA' || t.tagName === 'INPUT' || t.isContentEditable);
}
function movePlayer(dt) {
  const me = scene.player;
  const r = scene.roomById.get(me.roomId);
  let v = joyVec;
  if (!v.x && !v.y && keys.size) {
    let x = 0;
    let y = 0;
    keys.forEach((k) => { x += KEY_DIR[k][0]; y += KEY_DIR[k][1]; });
    const len = Math.hypot(x, y);
    v = len ? { x: x / len, y: y / len } : { x: 0, y: 0 };
  }
  if (!r || r.x === undefined || (!v.x && !v.y)) { me.mode = 'stand'; return; }
  // stick up = away from the camera; yaw 0 (2D) maps straight onto the map
  const yaw = renderer.yaw ? renderer.yaw() : 0;
  const c = Math.cos(yaw);
  const s = Math.sin(yaw);
  const w = { x: v.x * c + v.y * s, y: -v.x * s + v.y * c };
  me.pos = stepPlayer(me.pos, w, dt, PLAYER_SPEED, roomBounds(r));
  me.mode = 'walk';
  me.walkPhase += dt * 8;
  me.faceBack = w.y < 0 && Math.abs(w.y) > Math.abs(w.x);
  focusPlayer(false);
}

// ---------- data
function dataURL() {
  return new URLSearchParams(location.search).get('sample') === '1' ? '../front/office.sample.json' : '../front/office.json';
}

// Drop card state for ids no longer in the data, so the maps do not grow forever.
// A card with a send in flight keeps its state until the send settles.
function pruneCardState(data) {
  const qIds = new Set(scene.quests.map((q) => q.id));
  questState.forEach((s, id) => { if (!qIds.has(id) && !s.sending) questState.delete(id); });
  const bIds = new Set(blockedItems(data).map((b) => b.id));
  blockedState.forEach((s, id) => { if (!bIds.has(id) && !s.sending) blockedState.delete(id); });
  const keys = new Set([...bIds].map((id) => 'b|' + id));
  progressItems(data).forEach((p) => keys.add('p|' + p.key));
  openItems.forEach((k) => { if (!keys.has(k)) openItems.delete(k); });
}

// numbers = true only when the data came from the FloaTerm host (resource numbers stay app-only).
function onData(data, numbers = false) {
  lastData = data;
  lastOK = new Date();
  flags.net = null;
  flags.auth = false;
  flags.schema = !data || data.schema !== 1;
  const changed = applyData(scene, data || {}, { numbers });
  if (changed) resize(true);
  pruneCardState(data);
  syncView();
  onMessages(data);
  renderHud(data);
  renderAlert();
  renderFresh();
  announce();
  firstData = false;
  if (panelAgentId) {
    const ag = scene.agents.get(panelAgentId);
    if (ag && !ag.removing) fillPanelInfo(ag); else closePanel();
  }
  if (!QUESTS.hidden) renderQuests();
}

const OFFICE_ERROR_TEXT = { offline: '맥이랑 연결 끊김', denied: '권한 없음', too_large: '데이터가 너무 큼', failed: '데이터 못 받음' };

const FETCH_TIMEOUT_MS = 15000;

function fetchData() {
  if (inFlight) return;
  inFlight = true;
  const host = getHost();
  if (host) {
    // A host call that never settles must not stop polling: give up after FETCH_TIMEOUT_MS.
    let timer = 0;
    const timeout = new Promise((_, reject) => { timer = setTimeout(() => reject(new Error('timeout')), FETCH_TIMEOUT_MS); });
    Promise.race([loadOffice(host), timeout])
      .then((r) => {
        if (r.ok) { onData(r.data, true); return; }
        if (r.error === 'denied') { flags.auth = true; renderAlert(); return; }
        flags.net = OFFICE_ERROR_TEXT[r.error] + ' · 마지막 ' + (lastOK ? hm(lastOK) : '--:--');
        renderAlert();
      })
      .catch(() => {
        flags.net = OFFICE_ERROR_TEXT.failed + ' · 마지막 ' + (lastOK ? hm(lastOK) : '--:--');
        renderAlert();
      })
      .finally(() => { clearTimeout(timer); inFlight = false; });
    return;
  }
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), FETCH_TIMEOUT_MS);
  fetch(dataURL() + '?t=' + Date.now(), { cache: 'no-store', credentials: 'same-origin', signal: ctrl.signal })
    .then((resp) => {
      if (resp.status === 401 || resp.status === 403) { flags.auth = true; renderAlert(); return null; }
      if (!resp.ok) throw new Error('http ' + resp.status);
      return resp.json().then(onData);
    })
    .catch(() => {
      flags.net = '연결 끊김 · 마지막 ' + (lastOK ? hm(lastOK) : '--:--');
      renderAlert();
    })
    .finally(() => { clearTimeout(timer); inFlight = false; });
}

// ---------- canvas sizing
let lastW = 0;
let lastNarrow = null;
function resize(force) {
  const cssW = Math.max(200, Math.floor(STAGE.clientWidth - parseFloat(getComputedStyle(STAGE).paddingLeft) * 2));
  const narrow = cssW <= 620;
  if (!force && cssW === lastW && narrow === lastNarrow) return;
  if (force || narrow !== lastNarrow || !scene.W) layout(scene, narrow);
  lastW = cssW;
  lastNarrow = narrow;
  if (renderer.setViewport) { renderer.setViewport(cssW, narrow); return; }
  scale = Math.min(cssW / scene.W, 1.4);
  const dpr = window.devicePixelRatio || 1;
  CANVAS.style.width = Math.round(scene.W * scale) + 'px';
  CANVAS.style.height = Math.round(scene.H * scale) + 'px';
  CANVAS.width = Math.round(scene.W * scale * dpr);
  CANVAS.height = Math.round(scene.H * scale * dpr);
  renderer.invalidate();
}

// ---------- events
CANVAS.addEventListener('click', (e) => {
  let ag;
  if (renderer.pick) {
    if (renderer.wasDrag()) return; // a camera drag is not a click
    ag = renderer.pick(scene, e.clientX, e.clientY);
  } else {
    const rect = CANVAS.getBoundingClientRect();
    ag = agentAt(scene, (e.clientX - rect.left) / scale, (e.clientY - rect.top) / scale);
  }
  if (ag && !ag.isPlayer) openPanel(ag);
  else if (!PANEL.hidden) closePanel();
});
$('questBtn').addEventListener('click', () => { if (QUESTS.hidden) openQuests(null); else closeQuests(); });
$('chatBtn').addEventListener('click', () => openChat(CHAT.hidden));
$('chatClose').addEventListener('click', () => openChat(false));
if (renderer.setFirstPerson) $('viewBtn').addEventListener('click', () => setViewMode(toggleMode(view)));
else $('viewBtn').hidden = true; // the 2D map has no first-person view
document.addEventListener('keydown', (e) => {
  if (KEY_DIR[e.code] && !typing(e) && !e.metaKey && !e.ctrlKey && !e.altKey) {
    keys.add(e.code);
    e.preventDefault(); // arrows would scroll the page
    return;
  }
  if (e.key !== 'Escape') return;
  if (!PANEL.hidden) closePanel();
  if (!QUESTS.hidden) closeQuests();
  if (!CHAT.hidden) openChat(false);
});
document.addEventListener('keyup', (e) => { keys.delete(e.code); });
window.addEventListener('blur', () => { keys.clear(); });

// joystick: the knob follows the thumb inside the pad
const JOY = $('joy');
const KNOB = JOY.firstElementChild;
let joyId = null;
function joyMove(e) {
  const rc = JOY.getBoundingClientRect();
  const rad = rc.width / 2;
  const dx = e.clientX - (rc.left + rad);
  const dy = e.clientY - (rc.top + rad);
  joyVec = joystickVector(dx, dy, rad);
  const len = Math.hypot(dx, dy);
  const k = len > rad ? rad / len : 1;
  KNOB.style.transform = 'translate(' + Math.round(dx * k) + 'px,' + Math.round(dy * k) + 'px)';
}
function joyEnd(e) {
  if (e.pointerId !== joyId) return;
  joyId = null;
  joyVec = { x: 0, y: 0 };
  KNOB.style.transform = '';
}
JOY.addEventListener('pointerdown', (e) => {
  joyId = e.pointerId;
  try { JOY.setPointerCapture(e.pointerId); } catch (err) { /* capture is optional */ }
  joyMove(e);
  e.preventDefault();
});
JOY.addEventListener('pointermove', (e) => { if (e.pointerId === joyId) joyMove(e); });
JOY.addEventListener('pointerup', joyEnd);
JOY.addEventListener('pointercancel', joyEnd);

// no page zoom: iOS Safari ignores user-scalable=no, so cancel its pinch gesture events
['gesturestart', 'gesturechange'].forEach((t) => document.addEventListener(t, (e) => e.preventDefault(), { passive: false }));
mqReduce.addEventListener('change', () => { scene.reducedMotion = mqReduce.matches; });
if (typeof ResizeObserver === 'function') new ResizeObserver(() => resize(false)).observe(STAGE);
else window.addEventListener('resize', () => resize(false));

// ---------- loop
let lastTs = performance.now();
function frame(now) {
  const dt = Math.min(0.1, Math.max(0, (now - lastTs) / 1000));
  lastTs = now;
  movePlayer(dt);
  update(scene, dt);
  tickWalks(now);
  renderer.draw(scene, scale, window.devicePixelRatio || 1);
  placeBubbles(now);
  window.requestAnimationFrame(frame);
}

paintIcon('icoPeople', (P) => P.personIco(16, 18, '#8fe39a'));
paintIcon('icoOpen', (P) => P.todoIco(16, 16, 'open'));
paintIcon('icoProg', (P) => P.todoIco(16, 16, 'prog'));
paintIcon('icoBlock', (P) => P.todoIco(16, 16, 'stop'));
paintIcon('icoQuest', (P) => P.scroll(16, 16, 1.6));
renderLegend();
tickClock();
setInterval(tickClock, 1000);
resize(true);
fetchData();
setInterval(fetchData, POLL_MS);
window.requestAnimationFrame(frame);
