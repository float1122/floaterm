// Pure helpers for the chat strip and walking messengers. No DOM access here; the page
// renders message text with textContent only.

function valid(m) {
  return Boolean(m) && typeof m === 'object' && typeof m.id === 'string' && typeof m.at === 'string';
}

function agentOf(end) {
  return end && typeof end === 'object' && typeof end.agentId === 'string' ? end.agentId : null;
}

function byTime(a, b) {
  return a.at < b.at ? -1 : a.at > b.at ? 1 : 0;
}

function sorted(msgs) {
  return (Array.isArray(msgs) ? msgs : []).filter(valid).sort(byTime);
}

// Messages from or to a picked agent (null = all), oldest first. Input is never mutated.
export function filterMessages(msgs, picked) {
  const list = sorted(msgs);
  if (picked == null) return list;
  return list.filter((m) => picked.has(agentOf(m.from)) || picked.has(agentOf(m.to)));
}

// Messages whose id is not in prevIds, oldest first.
export function newMessages(prevIds, msgs) {
  return sorted(msgs).filter((m) => !prevIds.has(m.id));
}

// Decide which messages start a walk now. Queued items go before new ones. Messages with an
// unknown sender or receiver are dropped. A character already walking (busy or started this
// round) makes the message wait; max counts busy walkers too.
export function planWalks(queue, newMsgs, agentIds, busy, max = 3) {
  const walking = new Set(busy);
  let active = busy.size;
  const start = [];
  const rest = [];
  for (const m of [...(Array.isArray(queue) ? queue : []), ...(Array.isArray(newMsgs) ? newMsgs : [])]) {
    if (!valid(m)) continue;
    const from = agentOf(m.from);
    const to = agentOf(m.to);
    if (!agentIds.has(from) || !agentIds.has(to)) continue;
    if (active >= max || walking.has(from) || walking.has(to)) {
      rest.push(m);
      continue;
    }
    start.push({ msgId: m.id, from, to });
    walking.add(from);
    walking.add(to);
    active += 1;
  }
  return { start, queue: rest };
}

// One-line bubble text, at most max characters; overflow ends with an ellipsis.
export function bubbleText(text, max = 40) {
  if (typeof text !== 'string') return '';
  const chars = [...text.replace(/\s+/g, ' ').trim()];
  if (chars.length <= max) return chars.join('');
  return chars.slice(0, Math.max(0, max - 1)).join('') + '…';
}
