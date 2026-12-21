// Scene model: rooms, desks, lounge spots and people, in renderer-independent world
// coordinates (px of the pixel-art world). render2d.js draws it; a 3D renderer can
// reuse the same model later.

import { personaFor } from './pixel.js';
import { sanitizeResources } from './resources.js';
import { cleanText, sanitizeProjects, taskRows, MAX_SESSION } from './progress.js';

export const STATE_LABEL = { busy: '일하는 중', idle: '쉬는 중', blocked: '막힘', alert: '경고', unknown: '확인 불가' };
// data state -> badge key in pixel.ST
export const BADGE_KEY = { busy: 'work', idle: 'idle', blocked: 'block', alert: 'alert', unknown: 'unk' };

// win right after mini: the Windows office sits next to the Mac mini office
const ROOM_ORDER = ['mini', 'win', 'mac', 'server'];
const MARGIN = 20;
const GAP = 22;
const BIG_W = 980;      // work room, desktop (desks left, lounge right)
const NARROW_W = 400;   // work room, phone (desks top, lounge below)
const SMALL_W = 400;    // room without people
const SMALL_H = 238;
const DESK_X0 = 24;
const DESK_SP = 118;
const ROW_H = 176;
const FIRST_ROW = 108;
const LOUNGE_X = 632;
const MIN_WIDE_H = 690;
const NARROW_LOUNGE_H = 430;
const SPEED = 72;       // walking speed, world px/s
const MAX_NAME = 40;
const MAX_TASK = 60;   // display cut for space; the data cap is Swift OfficeProgress.maxTitle (200)

// ---------- helpers
function str(v, fallback, max) {
  if (v === null || v === undefined) return fallback;
  const s = String(v).trim();
  if (!s) return fallback;
  return max && s.length > max ? s.slice(0, max) : s;
}
function intOrNull(v) { return Number.isInteger(v) && v >= 0 ? v : null; }
function approach(v, target, step) {
  if (v < target) return Math.min(target, v + step);
  if (v > target) return Math.max(target, v - step);
  return v;
}
function orderIdx(id) {
  const i = ROOM_ORDER.indexOf(id);
  return i === -1 ? ROOM_ORDER.length : i;
}
function pick(list) { return list[Math.floor(Math.random() * list.length)]; }
function norm(s) { return typeof s === 'string' ? s.trim().toLowerCase() : ''; }

export function sanitizeQuests(raw) {
  if (!Array.isArray(raw)) return [];
  const out = [];
  raw.forEach((q) => {
    if (!q || typeof q !== 'object') return;
    const id = str(q.id, '', 16);
    if (!id) return;
    // Labels and ids are filtered as pairs, so optionIds[i] stays the id of options[i].
    // A missing or malformed id becomes '' (decideChoice then sends nothing in the app).
    const ids = Array.isArray(q.optionIds) ? q.optionIds : [];
    const pairs = Array.isArray(q.options)
      ? q.options.map((o, i) => [str(o, '', 30), typeof ids[i] === 'string' && /^[a-z]$/.test(ids[i]) ? ids[i] : ''])
        .filter(([o]) => o).slice(0, 4) : [];
    out.push({
      id,
      session: str(q.session, '', MAX_NAME),
      title: str(q.title, '제목 없음', 60),
      options: pairs.map(([o]) => o),
      optionIds: Array.isArray(q.optionIds) ? pairs.map(([, k]) => k) : [],
      recommend: str(q.recommend, '', 40),
      urgent: q.urgent === true,
      createdAt: typeof q.createdAt === 'string' ? q.createdAt : null,
    });
  });
  return out.slice(0, 50);
}

// ---------- scene
export function createScene() {
  return {
    W: 0,
    H: 0,
    narrow: false,
    rooms: [],
    roomById: new Map(),
    agents: new Map(),
    quests: [],
    questBySession: new Map(),
    time: 0,
    reducedMotion: false,
    selectedId: null,
    sig: '',
    layoutVersion: 0,
    placedOnce: false,
    player: null,          // the owner's 「나」 character (createPlayer), set by the page
    resources: new Map(),  // office id -> resource status from the Mac
    projects: [],          // project progress, app path only, checked by progress.js
  };
}

// Apply one office.json. Returns true when the room/desk structure changed (needs relayout).
// opts.numbers === true only for data from the FloaTerm app (host path): resource numbers, project
// names and % stay app-only; the public fetch path gets levels and plain todos.
export function applyData(scene, data, opts = {}) {
  const app = !!opts && opts.numbers === true;
  const offices = Array.isArray(data && data.offices) ? data.offices.slice() : [];
  offices.sort((a, b) => orderIdx(a && a.id) - orderIdx(b && b.id));
  const seen = new Set();
  const rooms = [];
  offices.forEach((o) => {
    if (!o || o.id === null || o.id === undefined) return;
    const rid = String(o.id);
    if (rooms.some((r) => r.id === rid)) return;
    const room = scene.roomById.get(rid) || { id: rid };
    room.name = str(o.name, rid, MAX_NAME);
    room.kind = ['mac', 'windows', 'linux'].includes(o.kind) ? o.kind : 'mac';
    room.online = o.online !== false;
    room.error = str(o.error, null, 40);
    room.agentIds = [];
    (Array.isArray(o.agents) ? o.agents : []).forEach((a) => {
      if (!a || a.id === null || a.id === undefined) return;
      const id = String(a.id);
      if (seen.has(id)) return;
      seen.add(id);
      room.agentIds.push(id);
      upsertAgent(scene, room, a, id, app);
    });
    rooms.push(room);
  });
  scene.rooms = rooms;
  scene.roomById = new Map(rooms.map((r) => [r.id, r]));
  scene.agents.forEach((ag, id) => { if (!seen.has(id)) ag.removing = true; });
  if (scene.selectedId && !seen.has(scene.selectedId)) scene.selectedId = null;

  scene.resources = sanitizeResources(data && data.resources, { numbers: app });
  scene.projects = app ? sanitizeProjects(data && data.projects) : [];
  scene.quests = sanitizeQuests(data && data.quests);
  scene.questBySession = new Map();
  scene.quests.forEach((q) => {
    const k = norm(q.session);
    if (k) scene.questBySession.set(k, (scene.questBySession.get(k) || 0) + 1);
  });

  const sig = rooms.map((r) => [r.id, r.kind, r.online, r.name, r.agentIds.map((id) => {
    const ag = scene.agents.get(id);
    return id + (ag.controller ? '*' : '');
  }).join(',')].join(':')).join('|');
  const changed = sig !== scene.sig;
  scene.sig = sig;
  return changed;
}

function upsertAgent(scene, room, a, id, app) {
  let ag = scene.agents.get(id);
  if (!ag) {
    ag = {
      id,
      roomId: room.id,
      persona: null,
      mode: 'new',
      pos: { x: 0, y: 0 },
      path: [],
      after: null,
      timer: 0,
      seat: null,
      desk: null,
      alpha: 0,
      removing: false,
      faceBack: false,
      walkPhase: Math.random() * 10,
      tagOff: 0,
      hit: [],
      drawIdx: -1,
    };
    scene.agents.set(id, ag);
  }
  if (ag.roomId !== room.id) { ag.roomId = room.id; ag.mode = 'new'; }
  ag.removing = false;
  ag.state = Object.prototype.hasOwnProperty.call(STATE_LABEL, a.state) ? a.state : 'unknown';
  ag.name = str(a.name, '이름 없음', MAX_NAME);
  ag.account = str(a.account, '', MAX_NAME);
  const ctl = a.controller === true;
  if (ag.controller !== ctl || !ag.persona) ag.persona = personaFor(id, ctl);
  ag.controller = ctl;
  ag.subagents = intOrNull(a.subagents);
  const t = a.todo && typeof a.todo === 'object' ? a.todo : {};
  ag.todo = { open: intOrNull(t.open), inProgress: intOrNull(t.inProgress), blocked: intOrNull(t.blocked) };
  // session name as project sessions[] carry it (room project strip), cut like the app's
  ag.session = cleanText(a.name, MAX_SESSION) || '';
  // current todos (empty ones dropped, at most 3), each paired with its own project bars (app path only)
  ag.taskRows = taskRows(a, (s) => str(s, '', MAX_TASK), { bars: app });
  ag.tasks = ag.taskRows.map((r) => r.title);
}

export function questsFor(scene, ag) {
  return scene.questBySession.get(norm(ag.name)) || 0;
}

// ---------- layout
export function layout(scene, narrow) {
  scene.narrow = narrow;
  const work = scene.rooms.filter((r) => r.agentIds.length > 0);
  const small = scene.rooms.filter((r) => r.agentIds.length === 0);
  const placeCol = (list, x, build) => {
    let y = MARGIN + 6;
    list.forEach((r) => { build(r, x, y); y += r.h + GAP; });
    return list.length ? y - GAP : MARGIN;
  };
  if (narrow) {
    let y = MARGIN + 6;
    // phone: one column in ROOM_ORDER, so the Windows office comes right below the Mac mini
    scene.rooms.forEach((r) => {
      if (r.agentIds.length > 0) buildWork(scene, r, MARGIN, y, true);
      else buildSmall(r, MARGIN, y);
      y += r.h + GAP;
    });
    scene.W = MARGIN * 2 + NARROW_W;
    scene.H = y - GAP + MARGIN;
  } else if (work.length && small.length) {
    const h1 = placeCol(work, MARGIN, (r, x, y) => buildWork(scene, r, x, y, false));
    const h2 = placeCol(small, MARGIN + BIG_W + GAP, buildSmall);
    scene.W = MARGIN * 2 + BIG_W + GAP + SMALL_W;
    scene.H = Math.max(h1, h2) + MARGIN;
  } else if (work.length) {
    scene.W = MARGIN * 2 + BIG_W;
    scene.H = placeCol(work, MARGIN, (r, x, y) => buildWork(scene, r, x, y, false)) + MARGIN;
  } else {
    scene.W = MARGIN * 2 + SMALL_W;
    scene.H = Math.max(placeCol(small, MARGIN, buildSmall), 200) + MARGIN;
  }
  scene.layoutVersion++;
  // put everyone where they belong after a relayout (no walking across a rebuilt map)
  scene.agents.forEach((ag) => {
    const r = scene.roomById.get(ag.roomId);
    if (!r || !r.work) return;
    ag.desk = r.desks.find((d) => d.agentId === ag.id) || null;
    placeDirect(scene, ag, r);
  });
  scene.placedOnce = true;
  // the rebuilt map moved the rooms: put the player back into its room
  const pl = scene.player;
  if (pl && !placePlayer(scene, pl, pl.roomId) && scene.rooms.length) placePlayer(scene, pl, scene.rooms[0].id);
}

function buildSmall(r, x, y) {
  r.work = false;
  r.x = x; r.y = y; r.w = SMALL_W; r.h = SMALL_H;
  r.desks = [];
  r.lounge = null;
}

function buildWork(scene, r, x, y, narrow) {
  r.work = true;
  r.narrow = narrow;
  r.x = x; r.y = y;
  r.w = narrow ? NARROW_W : BIG_W;
  const cols = narrow ? 3 : 5;
  const ids = r.agentIds.slice();
  const bossId = ids.find((id) => scene.agents.get(id).controller) || null;
  const rest = ids.filter((id) => id !== bossId);
  const rows = Math.max(1, Math.ceil(rest.length / cols));
  r.desks = rest.map((id, i) => makeDesk(x + DESK_X0 + (i % cols) * DESK_SP, y + FIRST_ROW + Math.floor(i / cols) * ROW_H, id, false));
  let yEnd = FIRST_ROW + rows * ROW_H - 70;
  r.rug = null;
  if (bossId) {
    const bdx = narrow ? x + DESK_X0 + DESK_SP : x + 260;
    const bdy = y + yEnd + 60;
    r.desks.push(makeDesk(bdx, bdy, bossId, true));
    r.rug = { x: bdx - 60, y: bdy - 18, w: 208, h: 118 };
    yEnd = bdy - y + 120;
  }
  const y0 = y + yEnd + 16;
  r.bottom = { y: y0 };
  const deskZoneH = yEnd + 16 + 150;
  if (narrow) {
    r.h = deskZoneH + NARROW_LOUNGE_H;
    const lx = x;
    const ly = y + deskZoneH;
    r.lounge = { x: lx, y: ly, w: NARROW_W, h: NARROW_LOUNGE_H };
    r.aisleX = x + 370;
    r.doorPts = [];
    r.doorIn = { x: x + 370, y: ly + 34 };
    r.furn = {
      counter: { x: lx + 20, y: ly + 60, w: 160 },
      cooler: { x: lx + 196, y: ly + 44 },
      sofa: { x: lx + 40, y: ly + 170 },
      table: { x: lx + 76, y: ly + 256 },
      arcade: { x: lx + 320, y: ly + 250 },
      beanbags: [{ x: lx + 240, y: ly + 352, c: '#f2c14e' }, { x: lx + 290, y: ly + 384, c: '#ff8c69' }],
      plants: [{ x: lx + 380, y: ly + 420, s: 0.9 }],
    };
    r.pois = [
      { x: lx + 64, y: ly + 132 }, { x: lx + 130, y: ly + 134 }, { x: lx + 209, y: ly + 128 },
      { x: lx + 344, y: ly + 380 }, { x: lx + 222, y: ly + 300 }, { x: lx + 150, y: ly + 404 },
      { x: lx + 330, y: ly + 180 }, { x: lx + 60, y: ly + 404 },
    ];
  } else {
    r.h = Math.max(deskZoneH, MIN_WIDE_H);
    const lx = x + LOUNGE_X;
    const ly = y + 48;
    const lh = r.h - 48;
    r.lounge = { x: lx, y: ly, w: BIG_W - LOUNGE_X, h: lh };
    r.aisleX = x + 606;
    r.doorY = y + FIRST_ROW + 112;
    r.doorPts = [{ x: x + 606, y: r.doorY }];
    r.doorIn = { x: lx + 34, y: r.doorY };
    const arcY = ly + lh - 216;
    r.furn = {
      counter: { x: lx + 16, y: ly + 52, w: 160 },
      cooler: { x: lx + 296, y: ly + 36 },
      sofa: { x: lx + 72, y: ly + 212 },
      table: { x: lx + 108, y: ly + 296 },
      arcade: { x: lx + 264, y: arcY },
      beanbags: [{ x: lx + 72, y: ly + lh - 132, c: '#f2c14e' }, { x: lx + 132, y: ly + lh - 108, c: '#ff8c69' }],
      plants: [{ x: lx + 330, y: ly + lh - 10, s: 1 }, { x: lx + 40, y: ly + 200, s: 0.8 }],
    };
    r.pois = [
      { x: lx + 64, y: ly + 122 }, { x: lx + 132, y: ly + 124 }, { x: lx + 309, y: ly + 128 },
      { x: lx + 80, y: ly + 334 }, { x: lx + 244, y: ly + 334 }, { x: lx + 288, y: arcY + 128 },
      { x: lx + 210, y: ly + lh - 70 }, { x: lx + 170, y: Math.min(arcY - 10, ly + 410) },
    ];
  }
  const s = r.furn.sofa;
  r.seats = [0, 1, 2].map((k) => ({ x: s.x + 28 + k * 56, y: s.y + 32, by: null }));
}

function makeDesk(dx, dy, agentId, boss) {
  return { dx, dy, chairX: dx + 44, chairY: dy + 66, cy: dy + 112, agentId, boss, seed: Math.floor(dx * 7 + dy * 13) };
}

// ---------- behaviour
function freeSeat(r) {
  const free = r.seats.filter((s) => !s.by);
  return free.length ? pick(free) : null;
}
function releaseSeat(scene, ag) {
  if (ag.seat) { if (ag.seat.by === ag.id) ag.seat.by = null; ag.seat = null; }
}

function placeDirect(scene, ag, r) {
  releaseSeat(scene, ag);
  ag.path = [];
  ag.errand = null;
  if (ag.state !== 'idle' && ag.desk) {
    ag.mode = 'desk';
    ag.pos = { x: ag.desk.chairX, y: ag.desk.chairY };
    return;
  }
  // idle: about a third rest on the sofa, the rest stand around the lounge
  const seat = Math.random() < 0.4 ? freeSeat(r) : null;
  if (seat) {
    seat.by = ag.id;
    ag.seat = seat;
    ag.mode = 'sofa';
    ag.pos = { x: seat.x, y: seat.y };
    ag.timer = 6 + Math.random() * 16;
  } else {
    const p = pick(r.pois);
    ag.mode = 'loiter';
    ag.pos = { x: p.x + (Math.random() * 16 - 8), y: p.y };
    ag.timer = 1 + Math.random() * 5;
  }
}

function walkTo(scene, ag, pts, after) {
  ag.path = pts.map((p) => ({ x: p.x, y: p.y }));
  ag.after = after;
  ag.mode = 'walk';
  if (scene.reducedMotion) {
    const last = ag.path[ag.path.length - 1];
    ag.pos = { x: last.x, y: last.y };
    ag.path = [];
    arrive(ag);
  }
}

function exitRoute(r, desk) {
  return [{ x: desk.chairX, y: desk.cy }, { x: r.aisleX, y: desk.cy }].concat(r.doorPts, [r.doorIn]);
}

function goLounge(scene, ag, r, fromDesk) {
  const pts = fromDesk && ag.desk ? exitRoute(r, ag.desk) : [];
  if (ag.mode === 'sofa') pts.push({ x: ag.pos.x, y: ag.pos.y + 26 }); // stand up first
  releaseSeat(scene, ag);
  let dest;
  let after = 'loiter';
  const seat = Math.random() < 0.35 ? freeSeat(r) : null;
  if (seat) {
    seat.by = ag.id;
    ag.seat = seat;
    dest = { x: seat.x, y: seat.y };
    after = 'sofa';
    pts.push({ x: dest.x, y: dest.y + 26 }); // approach the sofa from the front
  } else {
    const p = pick(r.pois);
    dest = { x: p.x + (Math.random() * 16 - 8), y: p.y };
  }
  pts.push(dest);
  walkTo(scene, ag, pts, after);
}

function goDesk(scene, ag, r) {
  const fromSofa = ag.mode === 'sofa';
  releaseSeat(scene, ag);
  const pts = [];
  if (fromSofa) pts.push({ x: ag.pos.x, y: ag.pos.y + 26 });
  pts.push(...exitRoute(r, ag.desk).reverse());
  pts.push({ x: ag.desk.chairX, y: ag.desk.chairY });
  walkTo(scene, ag, pts, 'desk');
}

function arrive(ag) {
  ag.mode = ag.after || 'loiter';
  ag.after = null;
  if (ag.mode === 'loiter') ag.timer = 2 + Math.random() * 6;
  else if (ag.mode === 'sofa') ag.timer = 10 + Math.random() * 20;
}

export function update(scene, dt) {
  scene.time += dt;
  scene.agents.forEach((ag, id) => {
    ag.alpha = approach(ag.alpha, ag.removing ? 0 : 1, dt * 2);
    if (ag.removing) {
      if (ag.alpha <= 0.01) {
        releaseSeat(scene, ag);
        scene.agents.delete(id);
        if (scene.selectedId === id) scene.selectedId = null;
      }
      return;
    }
    const r = scene.roomById.get(ag.roomId);
    if (!r || !r.work || !scene.placedOnce) return;
    if (ag.mode === 'new') {
      ag.desk = r.desks.find((d) => d.agentId === ag.id) || null;
      placeDirect(scene, ag, r);
      return;
    }
    if (ag.errand) {
      // delivering a message: follow the errand path, then resume normal behaviour
      if (ag.mode === 'walk') step(ag, dt);
      if (ag.mode !== 'walk') ag.errand = null;
      return;
    }
    const wantDesk = ag.state !== 'idle' && ag.desk;
    if (wantDesk) {
      if (ag.mode !== 'desk' && !(ag.mode === 'walk' && ag.after === 'desk')) goDesk(scene, ag, r);
    } else if (ag.mode === 'desk') {
      goLounge(scene, ag, r, true);
    } else if (ag.mode === 'walk' && ag.after === 'desk') {
      goLounge(scene, ag, r, false);
    } else if ((ag.mode === 'loiter' || ag.mode === 'sofa') && !scene.reducedMotion) {
      ag.timer -= dt;
      if (ag.timer <= 0) goLounge(scene, ag, r, false);
    }
    if (ag.mode === 'walk') step(ag, dt);
  });
}

function step(ag, dt) {
  let remaining = SPEED * dt;
  ag.walkPhase += dt * 8;
  while (remaining > 0 && ag.path.length) {
    const p = ag.path[0];
    const dx = p.x - ag.pos.x;
    const dy = p.y - ag.pos.y;
    const d = Math.hypot(dx, dy);
    if (d > 0.01) ag.faceBack = dy < 0 && Math.abs(dy) > Math.abs(dx);
    if (d <= remaining) {
      ag.pos.x = p.x;
      ag.pos.y = p.y;
      remaining -= d;
      ag.path.shift();
    } else {
      ag.pos.x += (dx / d) * remaining;
      ag.pos.y += (dy / d) * remaining;
      remaining = 0;
    }
  }
  if (!ag.path.length) arrive(ag);
}

// ---------- message errands: the sender walks to the receiver and back
// Points from an agent's spot to its room's aisle (the hub between desks and lounge).
function toHub(r, ag) {
  const pts = [];
  if (ag.mode === 'desk' && ag.desk) {
    pts.push({ x: ag.desk.chairX, y: ag.desk.cy }, { x: r.aisleX, y: ag.desk.cy });
    return pts;
  }
  if (ag.mode === 'sofa') pts.push({ x: ag.pos.x, y: ag.pos.y + 26 });
  pts.push({ x: r.doorIn.x, y: r.doorIn.y });
  r.doorPts.slice().reverse().forEach((p) => pts.push({ x: p.x, y: p.y }));
  return pts;
}
// Points from the receiver's room hub to a spot next to the receiver.
function fromHub(r, ag) {
  if (ag.mode === 'desk' && ag.desk) {
    return [{ x: r.aisleX, y: ag.desk.cy }, { x: ag.desk.chairX + 30, y: ag.desk.cy }];
  }
  const pts = toHub(r, ag).filter((p, i) => !(i === 0 && ag.mode === 'sofa')).reverse();
  pts.push({ x: ag.pos.x + 26, y: ag.pos.y + (ag.mode === 'sofa' ? 26 : 0) });
  return pts;
}

// Start a delivery walk. Returns false when either end cannot walk (not placed, no work room).
export function startErrand(scene, fromId, toId) {
  const a = scene.agents.get(fromId);
  const b = scene.agents.get(toId);
  if (!a || !b || a === b || a.removing || b.removing || a.errand || a.mode === 'new' || b.mode === 'new') return false;
  const ra = scene.roomById.get(a.roomId);
  const rb = scene.roomById.get(b.roomId);
  if (!ra || !rb || !ra.work || !rb.work || !scene.placedOnce) return false;
  const start = { x: a.pos.x, y: a.pos.y };
  const back = a.mode === 'desk' && a.desk ? 'desk' : 'loiter';
  const there = (a.mode === 'walk' ? [] : toHub(ra, a)).concat(fromHub(rb, b));
  releaseSeat(scene, a);
  const home = there.slice(0, -1).reverse();
  home.push(back === 'desk' ? { x: a.desk.chairX, y: a.desk.chairY } : start);
  walkTo(scene, a, there.concat(home), back);
  a.errand = { to: toId };
  return true;
}

// ---------- the owner's own character 「나」
export function createPlayer() {
  return {
    id: '__me', name: '나', isPlayer: true, persona: personaFor('__me', false), controller: false,
    state: 'idle', mode: 'stand', pos: { x: 0, y: 0 }, path: [], alpha: 1, removing: false,
    roomId: null, walkPhase: 0, faceBack: false, tagOff: 0, hit: [], drawIdx: -1,
  };
}

export function roomBounds(r) {
  return { minX: r.x + 16, minY: r.y + 64, maxX: r.x + r.w - 16, maxY: r.y + r.h - 10 };
}

// Put the player into a room (at the lounge door of a work room, else the middle).
export function placePlayer(scene, p, roomId) {
  const r = scene.roomById.get(roomId);
  if (!r || r.x === undefined) return false;
  p.roomId = r.id;
  p.pos = r.work ? { x: r.doorIn.x, y: r.doorIn.y } : { x: r.x + r.w / 2, y: r.y + r.h / 2 + 24 };
  return true;
}

// Hit test in world coordinates; the renderer fills ag.hit (rects) and ag.drawIdx.
export function agentAt(scene, x, y) {
  let best = null;
  scene.agents.forEach((ag) => {
    if (ag.removing || !ag.hit.length) return;
    const inside = ag.hit.some((b) => x >= b.x && x <= b.x + b.w && y >= b.y && y <= b.y + b.h);
    if (inside && (!best || ag.drawIdx > best.drawIdx)) best = ag;
  });
  return best;
}

export function counts(scene) {
  let total = 0;
  let busy = 0;
  scene.agents.forEach((ag) => {
    if (ag.removing) return;
    total++;
    if (ag.state === 'busy') busy++;
  });
  return { total, busy };
}
