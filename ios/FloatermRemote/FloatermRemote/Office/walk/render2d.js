// 2D pixel renderer for the scene model. Static parts (walls, floors, furniture) are
// cached in an offscreen canvas per layout; people, screens and badges redraw each frame.

import { painter, ST } from './pixel.js';
import { BADGE_KEY, questsFor } from './scene.js';
import { resourceLine, isHot, catPath } from './resources.js';

const SCREEN = { busy: 'on', blocked: 'warn', alert: 'err', unknown: 'off' };
const TAG_H = 17;

export function createRenderer(canvas) {
  const ctx = canvas.getContext('2d');
  const bg = document.createElement('canvas');
  const bgCtx = bg.getContext('2d');
  const P = painter(ctx);
  const PB = painter(bgCtx);
  let bgKey = '';

  function buildBackground(scene, k) {
    bg.width = canvas.width;
    bg.height = canvas.height;
    bgCtx.setTransform(k, 0, 0, k, 0, 0);
    bgCtx.imageSmoothingEnabled = false;
    PB.R(0, 0, scene.W, scene.H, '#1b1626');
    scene.rooms.forEach((r) => {
      if (r.x === undefined) return;
      if (r.work) workStatic(PB, r);
      else smallStatic(PB, r);
    });
  }

  function draw(scene, scale, dpr) {
    const k = scale * dpr;
    const key = [scene.layoutVersion, canvas.width, canvas.height].join('|');
    if (key !== bgKey) { buildBackground(scene, k); bgKey = key; }
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.imageSmoothingEnabled = false;
    ctx.drawImage(bg, 0, 0);
    ctx.setTransform(k, 0, 0, k, 0, 0);
    const t = scene.reducedMotion ? 0 : scene.time;
    const frame = { badges: [], tags: [], seq: 0 };
    scene.agents.forEach((ag) => { ag.hit = []; });
    scene.rooms.forEach((r) => {
      if (r.x === undefined) return;
      if (r.work) workDynamic(P, scene, r, t, frame);
      else {
        smallDynamic(P, r, t);
        const me = scene.player;
        if (me && me.roomId === r.id) {
          const pose = me.mode === 'walk' && !scene.reducedMotion ? (Math.floor(me.walkPhase) % 2 ? 'walkA' : 'walkB') : 'stand';
          P.sprite(Math.round(me.pos.x - 16), Math.round(me.pos.y - 48), me.persona, me.faceBack ? 'back' : 'front', pose);
          frame.tags.push({ ag: me, cx: me.pos.x, y: me.pos.y + 8, st: 'work' });
        }
      }
    });
    drawResources(scene, t);
    lastScale = scale;
    frame.badges.forEach((b) => {
      P.badge(b.x, b.y, b.key, b.big);
      if (b.quest) P.scroll(b.x + (b.big ? 22 : 18), b.y - 2 + Math.round(Math.sin(t * 3) * 2), 1);
    });
    placeTags(P, frame.tags);
    const sel = scene.selectedId ? scene.agents.get(scene.selectedId) : null;
    if (sel && sel.box && !sel.removing) P.selectBox(sel.box.x, sel.box.y, sel.box.w, sel.box.h, t);
  }

  // each room's resource status: red flash when severe, a status line, 핑코 and 아카 when busy
  const RES_COLOR = { ok: '#c8f0d0', bad: '#ffd27a', severe: '#ff7a7a' };
  const CAT_FUR = ['#ebc775', '#db9e5c'];
  function drawResources(scene, t) {
    if (!(scene.resources instanceof Map)) return;
    scene.rooms.forEach((r) => {
      if (r.x === undefined) return;
      const res = scene.resources.get(r.id);
      if (!res) return;
      if (res.severe) {
        P.alpha(scene.reducedMotion ? 0.22 : 0.08 + 0.25 * Math.abs(Math.sin(t * 4)));
        P.R(r.x, r.y + 48, r.w, r.h - 48, '#ff2a2a');
        P.alpha(1);
      }
      if (isHot(res)) {
        CAT_FUR.forEach((fur, i) => {
          const at = catPath(r, t * 1.6, i * 0.5);
          const hop = scene.reducedMotion ? 0 : Math.round(Math.abs(Math.sin(t * 14 + i)) * 3);
          const dir = Math.sin(at.yaw) >= 0 ? 1 : -1;
          P.R(at.x - 8, at.z - 8 - hop, 16, 7, fur);
          P.R(at.x + dir * 6 - 3, at.z - 12 - hop, 7, 7, fur);
        });
      }
      const line = resourceLine(res);
      if (!line) return;
      const text = P.fit(line, r.w - 40, 11, 800);
      const tw = Math.ceil(P.measure(text, 11, 800)) + 12;
      const x1 = r.x + r.w - 12;
      const y = r.y + r.h - 24;
      P.R(x1 - tw, y, tw, 18, res.severe ? 'rgba(90,8,12,0.86)' : 'rgba(20,16,32,0.8)');
      P.txt(text, x1 - 6, y + 9, 11, RES_COLOR[res.level] || RES_COLOR.ok, 'right', 800);
    });
  }

  let lastScale = 1;
  // CSS px position (relative to the canvas) just above a person's head, for speech bubbles.
  function screenPos(ag) {
    if (!ag || !ag.pos) return null;
    return { x: ag.pos.x * lastScale, y: (ag.pos.y - 72) * lastScale };
  }

  return { draw, screenPos, invalidate() { bgKey = ''; } };
}

// ---------- static layer
function workStatic(P, r) {
  const { x, y, w, h } = r;
  P.roomShell(x, y, w, h, '#efe2c6', '#e6d6b5');
  const L = r.lounge;
  const f = r.furn;
  if (!r.narrow) {
    P.clip(x, y + 48, w, h - 48, () => {
      P.wood(x, y + 48, 624, h - 48, '#d9a86c', '#c08f55');
      P.checker(L.x, y + 48, L.w, h - 48, '#5fb3a6', '#57a89b', 24);
    });
    [160, 290, 420].forEach((wx) => {
      P.win(x + wx, y + 8, 90, !r.online);
      if (r.online) P.poly([x + wx, y + 48, x + wx + 90, y + 48, x + wx + 140, y + 242, x + wx + 50, y + 242], 'rgba(255,244,200,.09)');
    });
    // poster
    P.R(x + 850, y + 10, 52, 32, '#1d1a2b'); P.R(x + 852, y + 12, 48, 28, '#ff6fa1');
    P.R(x + 858, y + 18, 12, 12, '#ffd23f'); P.R(x + 876, y + 24, 18, 3, '#ffffff'); P.R(x + 876, y + 30, 12, 3, '#ffffff');
    // divider wall with a doorway at doorY
    const top = r.doorY - 44;
    const bot = r.doorY + 40;
    P.R(x + 622, y + 48, 10, top - (y + 48), '#7a5a44'); P.R(x + 622, y + 48, 10, 3, '#9a7a60');
    P.R(x + 622, bot, 10, y + h - bot, '#7a5a44'); P.R(x + 622, bot, 10, 3, '#9a7a60');
    P.plant(x + 627, top + 2, 0.7);
    P.plant(x + 627, y + h - 4, 0.7);
  } else {
    P.clip(x, y + 48, w, h - 48, () => {
      P.wood(x, y + 48, w, L.y - (y + 48), '#d9a86c', '#c08f55');
      P.checker(x, L.y, w, L.h, '#5fb3a6', '#57a89b', 24);
    });
    [200, 300].forEach((wx) => P.win(x + wx, y + 8, 80, !r.online));
    P.R(x, L.y - 6, r.aisleX - 36 - x, 10, '#7a5a44'); P.R(x, L.y - 6, r.aisleX - 36 - x, 3, '#9a7a60');
  }
  if (r.rug) P.rug(r.rug.x, r.rug.y, r.rug.w, r.rug.h);
  // bottom of the desk area
  const by = r.bottom.y;
  P.bookshelf(x + 24, by + 12, Math.floor(x + by));
  P.printer(x + 156, by + 50);
  if (!r.narrow) { P.kanban(x + 370, by, 200); P.plant(x + 592, by + 140); }
  else P.plant(x + 242, by + 96, 0.9);
  // lounge
  P.counter(f.counter.x, f.counter.y, f.counter.w);
  P.cooler(f.cooler.x, f.cooler.y);
  P.sofa(f.sofa.x, f.sofa.y);
  P.table(f.table.x, f.table.y);
  f.beanbags.forEach((b) => P.beanbag(b.x, b.y, b.c));
  f.plants.forEach((p) => P.plant(p.x, p.y, p.s));
  P.plaque(x + 12, y + 6, r.name, r.online ? r.agentIds.length + '명' : '소등', !r.online, w);
}

const SMALL_LOOK = {
  mac: ['#dcd3c2', '#d2c8b6', 'wood', '#c9a27a', '#b08a62'],
  windows: ['#e3eef7', '#d6e5f1', 'check', '#f1ece2', '#e7e0d2'],
  linux: ['#7d8797', '#737d8d', 'check', '#9aa3b5', '#8f98aa'],
};

function smallStatic(P, r) {
  const { x, y, w, h } = r;
  const look = SMALL_LOOK[r.kind] || SMALL_LOOK.mac;
  P.roomShell(x, y, w, h, look[0], look[1]);
  P.clip(x, y + 48, w, h - 48, () => {
    if (look[2] === 'wood') P.wood(x, y + 48, w, h - 48, look[3], look[4]);
    else P.checker(x, y + 48, w, h - 48, look[3], look[4], r.kind === 'linux' ? 20 : 24);
  });
  if (r.kind !== 'linux') P.win(x + 240, y + 8, 90, !r.online);
  if (r.kind === 'linux') {
    [24, 92, 160, 228].forEach((dx) => P.rack(x + dx, y + 52));
    P.R(x + 320, y + 72, 64, 40, '#d9dde6'); P.R(x + 324, y + 78, 56, 4, '#9aa3b5'); P.R(x + 324, y + 86, 56, 4, '#9aa3b5');
    P.R(x + 40, y + 172, 230, 4, '#2c3140'); P.R(x + 80, y + 176, 4, 40, '#2c3140');
  } else if (r.kind === 'windows') {
    P.desk(x + 32, y + 112, 'off', 0, 1); P.chairBack(x + 60, y + 130);
    P.plant(x + 372, y + 230, 1.1); P.plant(x + 160, y + 126, 0.8);
  } else {
    P.desk(x + 32, y + 122, 'off', 0, 2); P.chairBack(x + 60, y + 140);
    P.desk(x + 140, y + 122, 'off', 0, 3); P.chairBack(x + 168, y + 140);
    P.plant(x + 372, y + 230);
  }
  if (!r.online) {
    P.R(x, y, w, h, 'rgba(8,12,36,.72)');
    if (r.kind !== 'linux') {
      P.poly([x + 243, y + 40, x + 327, y + 40, x + 360, y + h, x + 220, y + h], 'rgba(170,200,255,.13)');
      P.moon(x + 270, y + 22);
      P.R(x + 298, y + 16, 2, 2, '#ffffff'); P.R(x + 312, y + 28, 2, 2, '#ffffff');
    }
  } else if (r.kind === 'windows') {
    P.poly([x + 243, y + 40, x + 327, y + 40, x + 370, y + h - 22, x + 280, y + h - 22], 'rgba(255,244,200,.18)');
  }
  const info = !r.online ? '소등' : '비어 있음';
  P.plaque(x + 12, y + 6, r.name, info, !r.online, w);
}

// ---------- dynamic layer
function smallDynamic(P, r, t) {
  const { x, y, w, h } = r;
  if (r.kind === 'linux') [24, 92, 160, 228].forEach((dx, i) => P.rackLeds(x + dx, y + 52, r.online ? t : 0, i + 1));
  if (r.kind === 'windows' && r.online) P.robot(x + 230, y + 176, t);
  if (!r.online) {
    P.zzz(x + w - 70, y + h - 60, t);
    if (r.error) P.txt(P.fit(r.error, w - 140, 11, 700), x + 20, y + h - 18, 11, '#aab4e6', 'left', 700);
  }
}

function workDynamic(P, scene, r, t, frame) {
  const f = r.furn;
  P.arcade(f.arcade.x, f.arcade.y, t);
  const agentOf = (id) => {
    const ag = scene.agents.get(id);
    return ag && ag.roomId === r.id && ag.alpha > 0.01 ? ag : null;
  };
  const seated = [];
  const desks = r.desks.slice().sort((a, b) => a.dy - b.dy || a.dx - b.dx);
  desks.forEach((d) => {
    const ag = agentOf(d.agentId);
    const sit = ag && ag.mode === 'desk';
    P.desk(d.dx, d.dy, sit ? SCREEN[ag.state] || 'off' : 'sleep', t, d.seed);
    const ox = d.dx + 28;
    const oy = d.dy + 18;
    if (sit) {
      const typing = ag.state === 'busy' && Math.floor(t * 6 + d.seed) % 2 === 0 ? 1 : 0;
      setAlpha(P, ag.alpha * (ag.state === 'unknown' ? 0.35 : 1));
      P.sprite(ox, oy + typing, ag.persona, 'back', 'stand');
      setAlpha(P, 1);
      ag.drawIdx = ++frame.seq;
      ag.box = { x: ox - 6, y: oy - 18, w: 44, h: 74 };
      ag.hit.push({ x: d.dx + 16, y: d.dy - 34, w: 56, h: 96 });
      seated.push(ag);
      frame.badges.push({ x: d.dx + 44, y: d.dy - 42, key: BADGE_KEY[ag.state], big: ag.state !== 'busy', quest: questsFor(scene, ag) > 0 });
      frame.tags.push({ ag, cx: d.dx + 44, y: d.dy + 78, st: BADGE_KEY[ag.state] });
    }
    P.chairBack(ox, oy);
  });

  // sofa: sitters between the back and the front cushion
  r.seats.forEach((s) => {
    const ag = s.by ? agentOf(s.by) : null;
    if (!ag || ag.mode !== 'sofa') return;
    const ox = s.x - 16;
    const oy = s.y - 48;
    setAlpha(P, ag.alpha);
    P.sprite(ox, oy, ag.persona, 'front', 'rest');
    P.cup(ox + 26, oy + 26, t);
    setAlpha(P, 1);
    ag.drawIdx = ++frame.seq;
    ag.box = { x: ox - 6, y: oy - 18, w: 44, h: 70 };
    ag.hit.push({ x: ox - 4, y: oy - 14, w: 40, h: 64 });
    frame.badges.push({ x: s.x, y: oy - 22, key: 'rest', big: true, quest: questsFor(scene, ag) > 0 });
    frame.tags.push({ ag, cx: s.x, y: f.sofa.y + 58, st: 'rest' });
  });
  P.sofaFront(f.sofa.x, f.sofa.y);

  // people standing or walking, back to front
  const movers = [];
  scene.agents.forEach((ag) => {
    if (ag.roomId === r.id && ag.alpha > 0.01 && (ag.mode === 'walk' || ag.mode === 'loiter')) movers.push(ag);
  });
  const me = scene.player;
  if (me && me.roomId === r.id) movers.push(me);
  movers.sort((a, b) => a.pos.y - b.pos.y);
  movers.forEach((ag) => {
    const ox = Math.round(ag.pos.x - 16);
    const oy = Math.round(ag.pos.y - 48);
    const walking = ag.mode === 'walk' && !scene.reducedMotion;
    const pose = walking ? (Math.floor(ag.walkPhase) % 2 ? 'walkA' : 'walkB') : 'stand';
    if (walking) {
      for (let i = 1; i <= 3; i++) P.R(ag.pos.x - 2, ag.pos.y - 2 + i * 3, 4, 2, 'rgba(255,255,255,' + (0.3 - i * 0.08).toFixed(2) + ')');
    }
    setAlpha(P, ag.alpha * (ag.state === 'unknown' ? 0.35 : 1));
    P.sprite(ox, oy, ag.persona, ag.faceBack && walking ? 'back' : 'front', pose);
    setAlpha(P, 1);
    ag.drawIdx = ++frame.seq;
    ag.box = { x: ox - 6, y: oy - 18, w: 44, h: 72 };
    ag.hit.push({ x: ox - 4, y: oy - 14, w: 40, h: 64 });
    const key = ag.state === 'idle' ? 'idle' : BADGE_KEY[ag.state];
    if (ag.isPlayer) { frame.tags.push({ ag, cx: ag.pos.x, y: ag.pos.y + 8, st: 'work' }); return; }
    frame.badges.push({ x: ag.pos.x, y: oy - 22, key, big: key !== 'idle' && key !== 'work', quest: questsFor(scene, ag) > 0 });
    frame.tags.push({ ag, cx: ag.pos.x, y: ag.pos.y + 8, st: key });
  });

  if (!r.online) {
    P.R(r.x, r.y, r.w, r.h, 'rgba(8,12,36,.7)');
    P.zzz(r.x + r.w - 90, r.y + 120, t);
  }
}

function setAlpha(P, a) { P.alpha(a); }

// Name pills never overlap: try a few offsets per person, keep the last one that worked.
function placeTags(P, tags) {
  const placed = [];
  const overlaps = (r) => placed.some((p) => r.x < p.x + p.w + 3 && p.x < r.x + r.w + 3 && r.y < p.y + p.h + 2 && p.y < r.y + r.h + 2);
  tags.forEach((tg) => {
    const name = P.fit(tg.ag.name, 110, 11, 700);
    const w = Math.ceil(P.measure(name, 11, 700)) + 22;
    const offs = [[0, 0], [0, 19], [0, -19], [-w / 2 - 4, 0], [w / 2 + 4, 0], [0, 38], [0, -38], [-w - 8, 19], [w + 8, 19], [0, 57]];
    const order = [tg.ag.tagOff].concat(offs.map((_, i) => i).filter((i) => i !== tg.ag.tagOff));
    let rect = null;
    for (const i of order) {
      const o = offs[i] || offs[0];
      const c = { x: Math.round(tg.cx - w / 2 + o[0]), y: Math.round(tg.y + o[1]), w, h: TAG_H };
      if (!overlaps(c)) { rect = c; tg.ag.tagOff = i; break; }
    }
    if (!rect) rect = { x: Math.round(tg.cx - w / 2), y: Math.round(tg.y + 76), w, h: TAG_H };
    placed.push(rect);
    P.tagBox(rect, name, tg.st in ST ? tg.st : 'unk');
    tg.ag.hit.push(rect);
  });
}
