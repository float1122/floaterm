// Pixel-art drawing kit (style "A": cozy top-down office, 4px cells).
// Every function draws with fillRect/fillText only; strings reach the canvas via fillText.

export const FONT = '"Apple SD Gothic Neo","Malgun Gothic","Noto Sans KR",system-ui,sans-serif';
export const U = 4; // one sprite cell = 4 world px; a character is 8x12 cells

// state key -> [colour, label]
export const ST = {
  work: ['#3fbf5f', '일하는 중'],
  idle: ['#8aa0b8', '돌아다님'],
  rest: ['#a77bd6', '쉬는 중'],
  block: ['#f29a2e', '막힘'],
  alert: ['#e5484d', '경고'],
  unk: ['#9aa0a6', '확인 불가'],
};

export const SKINS = ['#f6d5b8', '#eab68c', '#c98d62', '#9a6440', '#6b4329', '#f0c49c'];
const HAIRS = ['#2b2021', '#1d1a1a', '#5a3825', '#c9a15a', '#d46aa0', '#e6e1d8', '#3b4a8c', '#c0392b', '#6b6b6b'];
const STYLES = ['short', 'long', 'spiky', 'bun'];
const SHIRTS = ['#2f6fd6', '#e2725b', '#3fa37a', '#34495e', '#f2c14e', '#ff8c69', '#7d5ba6',
  '#263b5e', '#0aa3d8', '#9bbf3a', '#ff6fa1', '#4cc9f0', '#8bc34a'];
const HATS = ['#d64545', '#2f9e8f', '#f4a261', '#3b4a8c'];

// FNV-1a 32-bit
export function hash32(s) {
  let h = 0x811c9dc5;
  for (let i = 0; i < s.length; i++) {
    h ^= s.charCodeAt(i);
    h = Math.imul(h, 0x01000193) >>> 0;
  }
  return h >>> 0;
}

// integer -> [0,1), stable (mulberry32 step)
export function h01(n) {
  let t = (n + 0x6D2B79F5) | 0;
  t = Math.imul(t ^ (t >>> 15), 1 | t);
  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
  return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
}

// Look of a character, derived only from its id (same id -> same person).
export function personaFor(id, controller) {
  const h = hash32(String(id));
  const h2 = hash32(String(id) + '#look');
  const p = {
    sk: h % SKINS.length,
    hc: HAIRS[(h >>> 4) % HAIRS.length],
    hs: STYLES[(h >>> 9) % STYLES.length],
    sh: SHIRTS[(h >>> 13) % SHIRTS.length],
    hat: null,
    hatT: null,
    crown: !!controller,
  };
  if (!controller && h2 % 100 < 28) {
    p.hat = HATS[(h2 >>> 8) % HATS.length];
    p.hatT = (h2 >>> 12) % 2 ? 'cap' : 'beanie';
  }
  return p;
}

export function shade(hex, a) {
  const n = parseInt(hex.slice(1), 16);
  const t = a < 0 ? 0 : 255;
  const k = Math.abs(a);
  const m = (v) => Math.round(v + (t - v) * k);
  return 'rgb(' + m(n >> 16) + ',' + m((n >> 8) & 255) + ',' + m(n & 255) + ')';
}

export function tokenColor(pct) {
  if (pct === null) return '#8a8f9c';
  return pct > 50 ? '#5fd068' : pct > 20 ? '#ffc23d' : '#ff5a5a';
}

export function painter(g) {
  function R(x, y, w, h, c) {
    g.fillStyle = c;
    g.fillRect(Math.round(x), Math.round(y), Math.round(w), Math.round(h));
  }
  function txt(s, x, y, size, col, align, weight) {
    g.font = (weight || 700) + ' ' + size + 'px ' + FONT;
    g.fillStyle = col;
    g.textAlign = align || 'left';
    g.textBaseline = 'middle';
    g.fillText(s, x, y);
  }
  function measure(s, size, weight) {
    g.font = (weight || 700) + ' ' + size + 'px ' + FONT;
    return g.measureText(s).width;
  }
  function fit(s, maxW, size, weight) {
    if (measure(s, size, weight) <= maxW) return s;
    let t = s;
    while (t.length > 1 && measure(t + '…', size, weight) > maxW) t = t.slice(0, -1);
    return t + '…';
  }
  function alpha(a) { g.globalAlpha = a; }
  function clip(x, y, w, h, fn) { g.save(); g.beginPath(); g.rect(x, y, w, h); g.clip(); fn(); g.restore(); }
  function tri(x, y, c) { g.fillStyle = c; g.beginPath(); g.moveTo(x, y - 7); g.lineTo(x + 9, y); g.lineTo(x, y + 7); g.closePath(); g.fill(); }
  function poly(pts, c) {
    g.fillStyle = c;
    g.beginPath();
    g.moveTo(pts[0], pts[1]);
    for (let i = 2; i < pts.length; i += 2) g.lineTo(pts[i], pts[i + 1]);
    g.closePath();
    g.fill();
  }

  // ---------- character: view 'front'|'back'; pose 'stand'|'walkA'|'walkB'|'rest'
  function sprite(ox, oy, p, view, pose) {
    const sk = SKINS[p.sk];
    const hc = p.hc;
    const sh = p.sh;
    const dk = shade(p.sh, -0.28);
    const pa = '#3a3550';
    const so = '#211c2c';
    const px = (c, x, y, w, h) => R(ox + x * U, oy + y * U, (w || 1) * U, (h || 1) * U, c);
    if (view === 'back') {
      if (pose === 'walkA' || pose === 'walkB') {
        const a = pose === 'walkA';
        px(pa, 2, 9, 2, a ? 2 : 1); px(so, 2, a ? 11 : 10, 2, 1);
        px(pa, 4, 9, 2, a ? 1 : 2); px(so, 4, a ? 10 : 11, 2, 1);
      }
      px(sh, 0, 5, 1, 2); px(sh, 7, 5, 1, 2); px(sk, 0, 4); px(sk, 7, 4);
      px(sh, 1, 5, 6, 4); px(dk, 1, 8, 6, 1); px(sk, 3, 5, 2, 1);
      px(hc, 2, 0, 4, 1); px(hc, 1, 1, 6, 4);
      if (p.hs === 'long') px(hc, 1, 5, 6, 2); else { px(sk, 1, 3); px(sk, 6, 3); }
    } else {
      if (pose === 'walkA') { px(pa, 2, 9, 2, 2); px(so, 2, 11, 2, 1); px(pa, 4, 9, 2, 1); px(so, 4, 10, 2, 1); }
      else if (pose === 'walkB') { px(pa, 2, 9, 2, 1); px(so, 2, 10, 2, 1); px(pa, 4, 9, 2, 2); px(so, 4, 11, 2, 1); }
      else if (pose === 'rest') { px(pa, 1, 9, 6, 1); px(so, 1, 10, 2, 1); px(so, 5, 10, 2, 1); }
      else { px(pa, 2, 9, 4, 2); px(so, 2, 11, 2, 1); px(so, 4, 11, 2, 1); }
      px(sh, 1, 5, 6, 4); px(dk, 1, 8, 6, 1);
      if (pose === 'walkA') { px(sh, 0, 5, 1, 2); px(sk, 0, 7); px(sh, 7, 5, 1, 3); px(sk, 7, 8); }
      else if (pose === 'walkB') { px(sh, 0, 5, 1, 3); px(sk, 0, 8); px(sh, 7, 5, 1, 2); px(sk, 7, 7); }
      else { px(sh, 0, 5, 1, 3); px(sk, 0, 8); px(sh, 7, 5, 1, 3); px(sk, 7, 8); }
      px(sk, 1, 1, 6, 4); px(hc, 2, 0, 4, 1); px(hc, 1, 1, 6, 1); px(hc, 1, 2); px(hc, 6, 2);
      if (p.hs === 'long') { px(hc, 0, 1, 1, 5); px(hc, 7, 1, 1, 5); }
      px('#1d1a2b', 2, 3); px('#1d1a2b', 5, 3); px('#ee9a9a', 1, 4); px('#ee9a9a', 6, 4);
    }
    if (p.hs === 'spiky') { px(hc, 1, -1); px(hc, 3, -1); px(hc, 5, -1); }
    if (p.hs === 'bun') px(hc, 3, -2, 2, 2);
    if (p.hat) {
      px(p.hat, 1, -1, 6, 2);
      if (p.hatT === 'cap') { if (view === 'front') px(shade(p.hat, -0.25), 0, 1, 8, 1); }
      else px('#ffffff', 3, -2, 2, 1);
    }
    if (p.crown) {
      const y = '#ffd23f';
      px(y, 1, -3); px(y, 3, -3, 2, 1); px(y, 6, -3); px(y, 1, -2, 6, 1); px('#e5484d', 3, -2, 2, 1);
    }
  }
  function chairBack(ox, oy) {
    R(ox + 4, oy + 30, 24, 14, '#3d4456'); R(ox + 4, oy + 30, 24, 3, '#566077');
    R(ox + 14, oy + 44, 4, 6, '#2a2f3d'); R(ox + 6, oy + 50, 20, 3, '#2a2f3d');
    R(ox + 4, oy + 52, 4, 3, '#1d1a2b'); R(ox + 24, oy + 52, 4, 3, '#1d1a2b');
  }

  // ---------- furniture
  // scr: 'on' (typing) | 'warn' | 'err' | 'off' | 'sleep'; t = scene time; seed = per-desk number
  function desk(dx, dy, scr, t, seed) {
    R(dx + 2, dy + 38, 88, 5, 'rgba(0,0,0,.18)');
    R(dx, dy, 88, 24, '#c98a4b'); R(dx, dy, 88, 3, '#e3a868'); R(dx, dy + 24, 88, 12, '#8e5a2e'); R(dx, dy + 24, 88, 2, '#a86c39');
    R(dx + 4, dy + 36, 6, 5, '#5c3a1e'); R(dx + 78, dy + 36, 6, 5, '#5c3a1e');
    const pal = {
      on: ['#10314a', '#6fe3ff', '#9bf6a6', '#ff9de2'],
      warn: ['#4a2a10', '#ffb454', '#ffd08a', '#ff9a3c'],
      err: ['#4a1215', '#ff6b6b', '#ff9a9a', '#ff4d4d'],
      off: ['#1f2230'],
      sleep: ['#161a2a'],
    }[scr] || ['#1f2230'];
    const lit = scr === 'on' || scr === 'warn' || scr === 'err';
    if (lit) {
      let a = scr === 'on' ? 0.12 : scr === 'warn' ? 0.16 : 0.18;
      if (scr === 'err') a *= 0.6 + 0.4 * Math.abs(Math.sin(t * 5));
      const rgb = scr === 'on' ? '111,227,255' : scr === 'warn' ? '255,180,84' : '255,90,90';
      R(dx + 12, dy - 34, 64, 44, 'rgba(' + rgb + ',' + a.toFixed(3) + ')');
    }
    R(dx + 20, dy - 28, 48, 32, '#1d1a2b'); R(dx + 23, dy - 25, 42, 24, pal[0]);
    if (lit) {
      // 'on' scrolls new code lines ~3x/s; warn/err stay still
      const tick = scr === 'on' ? Math.floor(t * 3) : 0;
      for (let i = 0; i < 5; i++) {
        const lw = 6 + Math.floor(h01(seed * 131 + (i + tick) * 7) * 24);
        R(dx + 26 + ((i + tick) % 2) * 4, dy - 22 + i * 4, lw, 2, pal[1 + ((i + tick) % 3)]);
      }
      if (scr === 'on' && Math.floor(t * 2) % 2 === 0) R(dx + 26, dy - 22 + 16, 3, 2, '#ffffff');
    } else if (scr === 'sleep') {
      // sleeping screen: a slow dot drifting across
      const k = (t * 0.25 + h01(seed)) % 1;
      R(dx + 25 + k * 36, dy - 14 + Math.sin(k * 6.28) * 6, 3, 3, '#3b4a8c');
    }
    R(dx + 40, dy + 4, 8, 4, '#1d1a2b'); R(dx + 34, dy + 7, 20, 2, '#1d1a2b');
    R(dx + 28, dy + 12, 32, 7, '#ece8df'); R(dx + 29, dy + 14, 30, 1, '#c8c1b4'); R(dx + 29, dy + 16, 30, 1, '#c8c1b4');
    R(dx + 70, dy + 8, 7, 8, '#f4f1ea'); R(dx + 77, dy + 10, 2, 4, '#f4f1ea');
  }
  function wood(x, y, w, h, a, b) {
    R(x, y, w, h, a);
    let row = 0;
    for (let yy = y; yy < y + h; yy += 16, row++) {
      R(x, yy + 15, w, 1, b);
      for (let xx = x + (row % 2 ? 24 : 0); xx < x + w; xx += 48) R(xx, yy, 1, 15, b);
    }
  }
  function checker(x, y, w, h, a, b, s) {
    R(x, y, w, h, a);
    for (let j = 0; j * s < h; j++) for (let i = 0; i * s < w; i++) if ((i + j) % 2) R(x + i * s, y + j * s, s, s, b);
  }
  function roomShell(x, y, w, h, wa, wb) {
    R(x - 6, y - 6, w + 12, h + 12, '#120f1c'); R(x - 4, y - 4, w + 8, h + 8, '#4a3d5e');
    R(x, y, w, 48, wa);
    for (let i = x + 4; i < x + w; i += 16) R(i, y, 6, 42, wb);
    R(x, y + 42, w, 6, '#6b4b3a'); R(x, y + 42, w, 2, '#8a6550');
  }
  function win(x, y, w, night) {
    R(x, y, w, 32, '#5c4636'); R(x + 3, y + 3, w - 6, 26, night ? '#1c2452' : '#8fd3ff');
    if (!night) { R(x + 3, y + 3, w - 6, 8, '#b5e3ff'); R(x + 12, y + 16, 16, 4, '#ffffff'); R(x + 16, y + 13, 8, 3, '#ffffff'); }
    R(x + w / 2 - 1, y + 3, 3, 26, '#5c4636'); R(x + 3, y + 15, w - 6, 2, '#5c4636'); R(x - 2, y + 30, w + 4, 4, '#7a5a44');
  }
  function plant(x, y, s) {
    s = s || 1;
    const L = [[-10, -30, 10, 12], [2, -34, 10, 14], [-4, -44, 8, 14], [-14, -22, 8, 8], [8, -24, 8, 8], [-2, -28, 6, 8]];
    L.forEach((l, i) => R(x + l[0] * s, y + l[1] * s, l[2] * s, l[3] * s, i % 2 ? '#3f9b4f' : '#5cc26a'));
    R(x - 8 * s, y - 14 * s, 16 * s, 14 * s, '#b4643c'); R(x - 9 * s, y - 16 * s, 18 * s, 4 * s, '#d07a4e'); R(x - 6 * s, y, 12 * s, 3, 'rgba(0,0,0,.2)');
  }
  function bookshelf(x, y, seed) {
    R(x, y, 110, 70, '#6b4423'); R(x + 4, y + 4, 102, 28, '#3a2414'); R(x + 4, y + 36, 102, 30, '#3a2414');
    const cs = ['#e5484d', '#3fa37a', '#2f6fd6', '#f2c14e', '#a77bd6', '#ff8c69'];
    let k = seed * 977;
    for (let s = 0; s < 2; s++) {
      let bx = x + 6;
      while (bx < x + 98) {
        const bw = 5 + Math.floor(h01(k++) * 6);
        const bh = 18 + Math.floor(h01(k++) * 8);
        R(bx, y + 4 + s * 32 + (28 - bh), bw, bh, cs[Math.floor(h01(k++) * cs.length)]);
        bx += bw + 1;
      }
    }
  }
  function counter(x, y, w) {
    R(x, y, w, 30, '#e6d6b8'); R(x, y, w, 3, '#f6ead2'); R(x, y + 30, w, 10, '#8e6a48');
    R(x + 12, y - 14, 28, 36, '#3b3f4c'); R(x + 16, y - 10, 20, 7, '#ff9a3c'); R(x + 22, y + 10, 8, 7, '#ffffff'); R(x + 23, y + 11, 6, 2, '#6b3e1e');
    R(x + 54, y + 6, 14, 14, '#ffffff'); R(x + 56, y + 4, 10, 4, '#e5484d'); R(x + 80, y + 8, 22, 12, '#f2c14e'); R(x + 84, y + 6, 6, 4, '#d9a52a');
    if (w >= 150) R(x + 118, y + 4, 30, 18, '#7fc8f8');
  }
  function cooler(x, y) {
    R(x, y + 20, 26, 40, '#e8edf3'); R(x, y + 56, 26, 4, '#b9c2cf'); R(x + 3, y, 20, 22, '#7fc8f8'); R(x + 3, y, 20, 5, '#b5e3ff');
    R(x + 6, y + 30, 6, 4, '#3a8de0'); R(x + 14, y + 30, 6, 4, '#e5484d');
  }
  function arcade(x, y, t) {
    R(x + 4, y + 84, 44, 5, 'rgba(0,0,0,.2)'); R(x, y, 48, 84, '#6b5bd2'); R(x, y, 48, 6, '#8a7ce6');
    R(x + 6, y + 10, 36, 26, '#120f1c'); R(x + 9, y + 13, 30, 20, '#2ad4a8');
    const k = Math.floor(t * 2) % 4;
    R(x + 12 + k * 4, y + 22, 6, 6, '#ffd23f'); R(x + 30 - k * 3, y + 16, 6, 6, '#ff6fa1');
    R(x, y + 42, 48, 8, '#ff6fa1'); R(x + 10, y + 38, 4, 6, '#e5484d'); R(x + 30, y + 44, 4, 4, '#ffd23f'); R(x + 36, y + 44, 4, 4, '#4cc9f0');
  }
  function beanbag(x, y, c) { R(x - 18, y + 10, 36, 4, 'rgba(0,0,0,.18)'); R(x - 18, y - 10, 36, 20, c); R(x - 14, y - 14, 28, 4, c); R(x - 12, y - 8, 16, 4, shade(c, 0.3)); }
  function kanban(x, y, w) {
    w = w || 200;
    R(x + 8, y + 84, 4, 16, '#5c4636'); R(x + w - 12, y + 84, 4, 16, '#5c4636');
    R(x, y, w, 86, '#1d1a2b'); R(x + 3, y + 3, w - 6, 80, '#f3efe4');
    const hc = ['#8aa0b8', '#3fbf5f', '#f29a2e'];
    const ns = ['#fff07a', '#ffc4d6', '#bdf0c4', '#c4dcff'];
    const cw = Math.floor((w - 16) / 3);
    for (let c = 0; c < 3; c++) {
      R(x + 8 + c * cw, y + 8, cw - 8, 6, hc[c]);
      const n = [4, 3, 2][c];
      for (let i = 0; i < n; i++) R(x + 10 + c * cw + (i % 2) * Math.floor(cw * 0.4), y + 20 + Math.floor(i / 2) * 26, Math.floor(cw * 0.34), 20, ns[(c + i) % 4]);
    }
  }
  function sofa(x, y) {
    R(x + 4, y + 52, 184, 6, 'rgba(0,0,0,.2)');
    R(x, y, 188, 22, '#c0533f'); R(x, y, 188, 4, '#d9705a'); R(x - 8, y, 14, 50, '#a8432f'); R(x + 182, y, 14, 50, '#a8432f');
  }
  function sofaFront(x, y) { R(x + 6, y + 22, 176, 20, '#d9705a'); R(x + 6, y + 22, 176, 3, '#ea8b75'); R(x + 92, y + 22, 2, 20, '#c0533f'); R(x + 6, y + 42, 176, 8, '#a8432f'); }
  function table(x, y) {
    R(x + 4, y + 36, 6, 8, '#5c3a1e'); R(x + 100, y + 36, 6, 8, '#5c3a1e'); R(x, y, 110, 30, '#8e5a2e'); R(x, y, 110, 4, '#b07a3e'); R(x, y + 30, 110, 6, '#6e4422');
    R(x + 14, y + 8, 8, 8, '#ffffff'); R(x + 60, y + 10, 26, 14, '#4cc9f0'); R(x + 64, y + 13, 18, 2, '#ffffff');
  }
  function printer(x, y) { R(x, y, 60, 32, '#d9dde6'); R(x, y, 60, 6, '#f1f3f8'); R(x + 10, y - 8, 40, 10, '#ffffff'); R(x + 46, y + 14, 6, 4, '#5fd068'); R(x + 8, y + 32, 44, 4, '#9aa3b5'); }
  function rug(x, y, w, h) {
    R(x, y, w, h, '#b8323c'); R(x + 6, y + 6, w - 12, h - 12, '#d94c4c');
    R(x + 6, y + 12, w - 12, 2, '#f2c14e'); R(x + 6, y + h - 14, w - 12, 2, '#f2c14e');
  }
  function rack(x, y) {
    R(x + 2, y + 112, 56, 4, 'rgba(0,0,0,.3)'); R(x, y, 56, 112, '#2c3140'); R(x + 4, y + 4, 48, 104, '#1d212c');
    for (let i = 0; i < 7; i++) R(x + 6, y + 8 + i * 14, 44, 10, '#353b4d');
  }
  function rackLeds(x, y, t, seed) {
    for (let i = 0; i < 7; i++) {
      const blink = h01(seed * 53 + i * 11 + Math.floor(t * (1.5 + (i % 3) * 0.7)));
      const c = blink < 0.75 ? '#5fffa0' : '#4cc9f0';
      R(x + 37, y + 9 + i * 14, 10, 8, c === '#5fffa0' ? 'rgba(95,255,160,.25)' : 'rgba(76,201,240,.25)');
      R(x + 40, y + 11 + i * 14, 4, 4, c);
      if (blink < 0.5) R(x + 32, y + 12 + i * 14, 3, 2, '#ffd23f');
    }
  }
  function zzz(x, y, t) {
    const b = Math.sin(t * 1.6) * 3;
    txt('Z', x, y + b, 22, 'rgba(205,218,255,.95)', 'left', 900);
    txt('z', x + 18, y - 18 + b * 1.3, 16, 'rgba(205,218,255,.8)', 'left', 900);
    txt('z', x + 31, y - 32 + b * 1.6, 12, 'rgba(205,218,255,.6)', 'left', 900);
  }
  function moon(x, y) { R(x - 8, y - 8, 16, 16, 'rgba(244,241,201,.25)'); R(x - 5, y - 5, 10, 10, '#f4f1c9'); R(x - 1, y - 5, 6, 6, '#1c2452'); }
  function plaque(x, y, name, info, dark, maxW) {
    const nm = fit(name, Math.max(40, (maxW || 400) - 120), 15, 800);
    const tw = Math.ceil(measure(nm, 15, 800));
    const iw = info ? Math.ceil(measure(info, 11, 700)) + 16 : 0;
    const w = tw + iw + 46;
    const bg = dark ? '#3b3f5c' : '#8a5a2b';
    const hi = dark ? '#525a80' : '#b07a3e';
    const tl = dark ? '#2b2e45' : '#6b4423';
    R(x - 10, y + 8, 14, 20, tl); R(x + w - 4, y + 8, 14, 20, tl);
    R(x, y, w, 32, '#1d1a2b'); R(x + 2, y + 2, w - 4, 28, bg); R(x + 2, y + 2, w - 4, 4, hi);
    R(x + 7, y + 14, 4, 4, '#e8d6a8'); R(x + w - 11, y + 14, 4, 4, '#e8d6a8');
    txt(nm, x + 18, y + 17, 15, dark ? '#d8defa' : '#fff3d6', 'left', 800);
    if (info) {
      const ix = x + 26 + tw;
      R(ix, y + 8, iw, 17, 'rgba(0,0,0,.28)');
      txt(info, ix + 8, y + 17, 11, dark ? '#aab4e6' : '#ffe9b0', 'left', 700);
    }
  }
  function robot(cx, cy, t) {
    // vacuum robot circling on an ellipse with a dotted trail
    for (let a = 0; a < 26; a++) {
      const k = (a / 26) * Math.PI * 1.7;
      R(cx + Math.cos(k + t * 0.5) * 70, cy + Math.sin(k + t * 0.5) * 28, 4, 4, 'rgba(76,201,240,.35)');
    }
    const ang = t * 0.5 + Math.PI * 1.7;
    const rx = cx + Math.cos(ang) * 70;
    const ry = cy + Math.sin(ang) * 28;
    R(rx - 14, ry + 10, 28, 4, 'rgba(0,0,0,.18)'); R(rx - 12, ry - 10, 24, 22, '#e8edf3'); R(rx - 16, ry - 6, 32, 14, '#e8edf3');
    R(rx - 16, ry + 6, 32, 3, '#9aa3b5'); R(rx - 6, ry - 6, 12, 5, '#4cc9f0'); R(rx + 8, ry - 3, 3, 3, Math.floor(t * 2) % 2 ? '#5fd068' : '#2a7a34');
  }
  function cup(x, y, t) {
    R(x, y, 8, 8, '#ffffff'); R(x + 8, y + 2, 3, 4, '#ffffff'); R(x + 1, y + 1, 6, 2, '#6b3e1e');
    const s = Math.floor(t * 2) % 3;
    R(x + 2, y - 10 + s, 2, 4, 'rgba(255,255,255,.7)'); R(x + 5, y - 16 + s, 2, 4, 'rgba(255,255,255,.55)'); R(x + 2, y - 22 + s, 2, 3, 'rgba(255,255,255,.4)');
  }

  // ---------- badges / tags
  function glyph(x, y, k, r) {
    const w = '#ffffff';
    if (k === 'block' || k === 'alert') { R(x - 1.5, y - r + 3, 3, 2 * r - 10, w); R(x - 1.5, y + r - 5, 3, 3, w); }
    else if (k === 'unk') txt('?', x, y + 1, Math.round(r * 1.5), w, 'center', 900);
    else if (k === 'work') { g.fillStyle = w; g.beginPath(); g.moveTo(x - r * 0.4, y - r * 0.55); g.lineTo(x + r * 0.6, y); g.lineTo(x - r * 0.4, y + r * 0.55); g.closePath(); g.fill(); }
    else if (k === 'idle') { R(x - r + 2, y - 1, 2, 2, w); R(x - 1, y - 1, 2, 2, w); R(x + r - 4, y - 1, 2, 2, w); }
    else if (k === 'rest') { R(x - r * 0.55, y - r * 0.3, r * 0.9, r * 0.8, w); R(x + r * 0.35, y - r * 0.15, r * 0.3, r * 0.4, w); }
  }
  function badge(x, y, k, big) {
    const r = big ? 11 : 7;
    const c = ST[k][0];
    if (k === 'alert') R(x - r - 6, y - r - 6, 2 * r + 12, 2 * r + 12, 'rgba(229,72,77,.25)');
    if (k === 'block' && big) R(x - r - 5, y - r - 5, 2 * r + 10, 2 * r + 10, 'rgba(242,154,46,.22)');
    R(x - r - 2, y - r - 2, 2 * r + 4, 2 * r + 4, '#1d1a2b'); R(x - r, y - r, 2 * r, 2 * r, c); R(x - r, y - r, 2 * r, 2, 'rgba(255,255,255,.35)');
    R(x - 2, y + r + 2, 4, 3, '#1d1a2b');
    glyph(x, y, k, r);
  }
  // quest marker: small gold scroll
  function scroll(x, y, s) {
    s = s || 1;
    R(x - 7 * s, y - 6 * s, 14 * s, 12 * s, '#1d1a2b');
    R(x - 6 * s, y - 5 * s, 12 * s, 10 * s, '#ffe08a');
    R(x - 7 * s, y - 6 * s, 3 * s, 12 * s, '#c98a12'); R(x + 4 * s, y - 6 * s, 3 * s, 12 * s, '#c98a12');
    R(x - 3 * s, y - 2 * s, 6 * s, 1 * s, '#8a5a2b'); R(x - 3 * s, y + 1 * s, 5 * s, 1 * s, '#8a5a2b');
  }
  function tagBox(r, name, st) {
    R(r.x, r.y, r.w, r.h, '#1d1a2b');
    R(r.x + 2, r.y + 2, r.w - 4, r.h - 4, st === 'unk' ? '#4a4658' : '#fbf6e9');
    R(r.x + 5, r.y + 6, 5, 5, ST[st][0]);
    txt(name, r.x + 13, r.y + r.h / 2 + 0.5, 11, st === 'unk' ? '#c9c5d6' : '#2a2238', 'left', 700);
  }
  function selectBox(x, y, w, h, t) {
    const c = Math.floor(t * 3) % 2 ? '#ffd23f' : '#fff3a0';
    const L = 8;
    R(x, y, L, 3, c); R(x, y, 3, L, c);
    R(x + w - L, y, L, 3, c); R(x + w - 3, y, 3, L, c);
    R(x, y + h - 3, L, 3, c); R(x, y + h - L, 3, L, c);
    R(x + w - L, y + h - 3, L, 3, c); R(x + w - 3, y + h - L, 3, L, c);
  }

  // ---------- HUD icons (small canvases)
  function sunIco(x, y) { const c = '#ffcf3f'; R(x - 2, y - 13, 4, 4, c); R(x - 2, y + 9, 4, 4, c); R(x - 13, y - 2, 4, 4, c); R(x + 9, y - 2, 4, 4, c); R(x - 7, y - 7, 14, 14, c); R(x - 5, y - 5, 10, 10, '#ffe27a'); }
  function moonIco(x, y) { R(x - 8, y - 8, 16, 16, '#f4f1c9'); R(x - 2, y - 10, 12, 12, '#3a3152'); R(x + 6, y + 4, 2, 2, '#ffffff'); }
  function personIco(x, y, c) { R(x - 4, y - 11, 8, 8, c); R(x - 8, y - 1, 16, 11, c); R(x - 8, y - 1, 16, 2, 'rgba(255,255,255,.35)'); }
  function coinIco(x, y) { R(x - 8, y - 6, 16, 12, '#c98a12'); R(x - 6, y - 8, 12, 16, '#c98a12'); R(x - 6, y - 6, 12, 12, '#ffd866'); R(x - 1, y - 4, 2, 8, '#c98a12'); }
  function todoIco(x, y, k) {
    if (k === 'open') { R(x - 7, y - 9, 14, 18, '#c98a4b'); R(x - 5, y - 6, 10, 13, '#fbf6e9'); R(x - 3, y - 11, 6, 4, '#8a8f9c'); R(x - 3, y - 3, 6, 1, '#8a8f9c'); R(x - 3, y, 6, 1, '#8a8f9c'); R(x - 3, y + 3, 4, 1, '#8a8f9c'); }
    else if (k === 'prog') { R(x - 8, y - 8, 16, 16, '#3fbf5f'); tri(x - 3, y, '#ffffff'); }
    else { R(x - 5, y - 8, 10, 16, '#f29a2e'); R(x - 8, y - 5, 16, 10, '#f29a2e'); R(x - 5, y - 1, 10, 3, '#ffffff'); }
  }

  return {
    R, txt, measure, fit, alpha, clip, poly, sprite, chairBack, desk, wood, checker, roomShell, win, plant, bookshelf,
    counter, cooler, arcade, beanbag, kanban, sofa, sofaFront, table, printer, rug, rack, rackLeds, zzz, moon,
    plaque, robot, cup, badge, scroll, tagBox, selectBox, sunIco, moonIco, personIco, coinIco, todoIco,
  };
}
