// Pure helpers for each office's resource status. The Mac adds `resources` next to
// office.json's own keys: { generatedAt, offices: { <office id>: { level, severe, cpu?, mem?, diskFreeGB? } } }.
// Labels and numbers only; an older Mac sends nothing and every room stays as before.

const LEVELS = ['ok', 'bad', 'severe'];
// 「많이 쓰는 곳」: 핑코 and 아카 run around rooms at or above these.
export const HOT_CPU = 70;
export const HOT_MEM = 80;

function pct(v) {
  return Number.isFinite(v) ? Math.max(0, Math.min(100, Math.round(v))) : null;
}

function gb(v) {
  return Number.isFinite(v) && v >= 0 ? Math.floor(v) : null;
}

// office id -> { level, severe, cpu, mem, diskFreeGB, numbers }; anything malformed is dropped.
// numbers is true only for the FloaTerm app; otherwise cpu/mem/diskFreeGB are dropped here (levels only).
export function sanitizeResources(raw, { numbers = false } = {}) {
  const withNumbers = numbers === true;
  const out = new Map();
  const offices = raw && typeof raw === 'object' && raw.offices && typeof raw.offices === 'object' && !Array.isArray(raw.offices)
    ? raw.offices : null;
  if (!offices) return out;
  Object.keys(offices).forEach((id) => {
    const o = offices[id];
    if (!o || typeof o !== 'object' || Array.isArray(o)) return;
    const level = LEVELS.includes(o.level) ? o.level : 'ok';
    out.set(String(id), {
      level,
      severe: o.severe === true || level === 'severe',
      cpu: withNumbers ? pct(o.cpu) : null,
      mem: withNumbers ? pct(o.mem) : null,
      diskFreeGB: withNumbers ? gb(o.diskFreeGB) : null,
      numbers: withNumbers,
    });
  });
  return out;
}

// One line for the room's board, e.g. "비상 · CPU 100% · 메모리 46% · 디스크 7GB 남음". null = nothing to show.
export function resourceLine(res) {
  if (!res) return null;
  if (res.numbers !== true) return res.level === 'severe' ? '비상' : res.level === 'bad' ? '주의' : null;
  const parts = [];
  if (res.cpu !== null) parts.push('CPU ' + res.cpu + '%');
  if (res.mem !== null) parts.push('메모리 ' + res.mem + '%');
  if (res.diskFreeGB !== null) parts.push('디스크 ' + res.diskFreeGB + 'GB 남음');
  if (res.severe) parts.unshift('비상');
  return parts.length ? parts.join(' · ') : null;
}

// Whether 핑코 and 아카 run around in this room.
export function isHot(res) {
  if (!res) return false;
  if (res.numbers !== true) return res.level === 'bad' || res.level === 'severe';
  return (res.cpu !== null && res.cpu >= HOT_CPU) || (res.mem !== null && res.mem >= HOT_MEM);
}

// Where a running cat is at time t (seconds) on an oval inside the room's floor (world px), and which
// way it faces. phase 0..1 spreads the two cats apart.
export function catPath(room, t, phase) {
  const x0 = room.x + 40;
  const x1 = room.x + room.w - 40;
  const z0 = room.y + 80;
  const z1 = room.y + room.h - 30;
  const cx = (x0 + x1) / 2;
  const cz = (z0 + z1) / 2;
  const rx = Math.max(10, (x1 - x0) / 2);
  const rz = Math.max(10, (z1 - z0) / 2);
  const a = t * 0.9 + phase * Math.PI * 2;
  const x = cx + Math.cos(a) * rx;
  const z = cz + Math.sin(a) * rz;
  // direction of travel (derivative of the oval)
  const dx = -Math.sin(a) * rx;
  const dz = Math.cos(a) * rz;
  return { x, z, yaw: Math.atan2(dx, dz) };
}
