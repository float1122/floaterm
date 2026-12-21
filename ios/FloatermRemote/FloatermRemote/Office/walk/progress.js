// Project progress on the office page: two bars under each current todo of an agent
// (「<project> NN%」 and 「이 일 NN%」) and the strip of a room's projects (only the
// projects of that room's sessions).
// App-only: scene.js fills projects and bars only for data from the FloaTerm app (host path); the
// public browser fetch path never draws project names or %.
// The data is untrusted (the app bridge already checks it; scene.js checks it again here): only
// known shapes pass, numbers are floored and clamped to 0…100, names lose control/format (bidi)
// characters and are cut, and every text goes into the page through textContent only.

export const MAX_PROJECTS = 30;  // projects kept (same cap as the app)
export const MAX_SESSIONS = 50;  // sessions per project (same cap as the app)
export const MAX_ROWS = 3;       // current todos shown per agent (as before)
export const MAX_SESSION = 100;  // session name length (app: OfficeBridge.maxSession), so room matching agrees
const MAX_NAME = 40;             // project name length (app: OfficeProgress.maxName)
// Same set as the app's RemoteCommand.isUnsafe: C0/C1 controls, bidi marks and isolates, zero-width
// and line/paragraph separators (U+2028/U+2029), word joiners, BOM, interlinear annotations, tags.
const UNSAFE = /[\u0000-\u001F\u007F-\u009F\u061C\u180E\u200B-\u200F\u2028-\u202E\u2060-\u206F\uFEFF\uFFF9-\uFFFB\u{E0000}-\u{E007F}]/gu;
// The app cuts by characters (grapheme clusters); code points only where Intl.Segmenter is missing.
const GRAPHEMES = typeof Intl !== 'undefined' && typeof Intl.Segmenter === 'function'
  ? new Intl.Segmenter(undefined, { granularity: 'grapheme' }) : null;

const isPlain = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);

function cut(s, max) {
  if (!GRAPHEMES) return Array.from(s).slice(0, max).join('');
  let out = '';
  let n = 0;
  for (const { segment } of GRAPHEMES.segment(s)) {
    if (n++ >= max) break;
    out += segment;
  }
  return out;
}

/** A string without the app's unsafe characters, trimmed, at most `max` characters; null when empty. */
export function cleanText(v, max) {
  if (typeof v !== 'string') return null;
  const s = v.replace(UNSAFE, '').trim();
  if (!s) return null;
  const c = cut(s, max).trim();
  return c || null;
}

/** A JSON number floored and clamped to 0…100; null for anything else (bools and strings included). */
export function percent(v) {
  if (typeof v !== 'number' || !Number.isFinite(v)) return null;
  return Math.min(100, Math.max(0, Math.floor(v)));
}

/** office.json `projects[]` -> [{ name, pct (null = unknown), sessions[] }], at most MAX_PROJECTS. */
export function sanitizeProjects(raw) {
  if (!Array.isArray(raw)) return [];
  const out = [];
  for (let i = 0; i < raw.length && out.length < MAX_PROJECTS; i++) {
    const p = raw[i];
    if (!isPlain(p)) continue;
    const name = cleanText(p.name, MAX_NAME);
    if (!name) continue;
    const list = Array.isArray(p.sessions) ? p.sessions : [];
    const sessions = [];
    for (let k = 0; k < list.length && sessions.length < MAX_SESSIONS; k++) {
      const s = cleanText(list[k], MAX_SESSION);
      if (s) sessions.push(s);
    }
    out.push({ name, pct: percent(p.pct), sessions });
  }
  return out;
}

// One taskProjects item -> its bars; a bar whose number is missing is left out on its own.
function taskBars(item) {
  if (!isPlain(item) || !isPlain(item.project)) return [];
  const name = cleanText(item.project.name, MAX_NAME);
  if (!name) return [];
  const bars = [];
  const pct = percent(item.project.pct);
  if (pct !== null) bars.push({ label: name + ' ' + pct + '%', pct });
  const share = percent(item.share);
  if (share !== null) bars.push({ label: '이 일 ' + share + '%', pct: share });
  return bars;
}

/**
 * An agent's current todos -> [{ title, bars }], at most MAX_ROWS. `taskProjects` is parallel to
 * `tasks` and used only when both are arrays of the same length; each todo is paired with its own
 * item before empty titles are dropped, so a bar always stays with its todo. Bars only when
 * `bars === true` (app path); otherwise every row has none.
 */
export function taskRows(a, titleOf, { bars = false } = {}) {
  const tasks = isPlain(a) && Array.isArray(a.tasks) ? a.tasks : [];
  const links = bars === true && isPlain(a) && Array.isArray(a.taskProjects) && a.taskProjects.length === tasks.length
    ? a.taskProjects : null;
  const rows = [];
  for (let i = 0; i < tasks.length && rows.length < MAX_ROWS; i++) {
    const title = titleOf(tasks[i]);
    if (!title) continue;
    rows.push({ title, bars: links ? taskBars(links[i]) : [] });
  }
  return rows;
}

/** The projects whose sessions include a session (agent) of the room. */
export function roomProjects(scene, roomId) {
  const room = scene.roomById.get(roomId);
  if (!room || !Array.isArray(scene.projects)) return [];
  const names = new Set();
  room.agentIds.forEach((id) => {
    const ag = scene.agents.get(id);
    if (ag && ag.session) names.add(ag.session);
  });
  return scene.projects.filter((p) => p.sessions.some((s) => names.has(s)));
}

// ---------- DOM (text only)
function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined && text !== null) e.textContent = String(text);
  return e;
}

function track(pct) {
  const t = el('span', 'pbar-track');
  const fill = el('i');
  fill.style.width = (percent(pct) ?? 0) + '%';
  t.appendChild(fill);
  return t;
}

/** 「지금 맡은 일」 list: each todo, and under it its bars (label + track). */
export function buildTaskList(rows) {
  const ul = el('ul', 'tasks');
  const list = Array.isArray(rows) ? rows.slice(0, MAX_ROWS) : [];
  if (!list.length) ul.appendChild(el('li', 'none', '등록된 할 일 없음'));
  list.forEach((r) => {
    const li = el('li');
    li.appendChild(el('span', 't-title', r.title));
    (Array.isArray(r.bars) ? r.bars : []).forEach((b) => {
      const row = el('div', 'pbar');
      row.appendChild(el('span', 'pbar-label', b.label));
      row.appendChild(track(b.pct));
      li.appendChild(row);
    });
    ul.appendChild(li);
  });
  return ul;
}

/** The room's project strip (name, track, pct); hidden when the room has none. */
export function fillProjectStrip(box, projects) {
  box.textContent = '';
  const list = Array.isArray(projects) ? projects.slice(0, MAX_PROJECTS) : [];
  box.hidden = list.length === 0;
  list.forEach((p) => {
    const c = el('div', 'proj');
    c.appendChild(el('span', 'proj-name', p.name));
    c.appendChild(track(p.pct));
    c.appendChild(el('span', 'proj-pct', p.pct === null ? '–' : p.pct + '%'));
    box.appendChild(c);
  });
}
