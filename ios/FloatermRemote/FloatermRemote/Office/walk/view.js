// Pure view state: camera mode (first/third person) and current room.

function roomIds(rooms) {
  return (Array.isArray(rooms) ? rooms : [])
    .map((r) => (r && typeof r.id === 'string' ? r.id : null))
    .filter((id) => id !== null);
}

// Id of the room with the most people (scene rooms: agentIds[], office.json: agents[]).
// A tie keeps the given order; no rooms -> null.
export function busiestRoom(rooms) {
  let best = null;
  let most = -1;
  (Array.isArray(rooms) ? rooms : []).forEach((r) => {
    if (!r || typeof r.id !== 'string') return;
    const list = Array.isArray(r.agentIds) ? r.agentIds : Array.isArray(r.agents) ? r.agents : [];
    if (list.length > most) { most = list.length; best = r.id; }
  });
  return best;
}

export function createView(rooms) {
  return { mode: 'third', room: busiestRoom(rooms) };
}

export function toggleMode(v) {
  return { ...v, mode: v.mode === 'first' ? 'third' : 'first' };
}

// Switch to a known room; unknown ids leave the view unchanged.
export function goRoom(v, id, rooms) {
  if (typeof id !== 'string' || !roomIds(rooms).includes(id)) return v;
  return { ...v, room: id };
}
