"""Live path: FloatTerm feeds events as they happen and calls flush on its timer.

Pending events wait in SQLite (redacted) so the bundling rule lives in one tested
place (bundle.Bundler) and survives FloatTerm restarts.
"""
import json
import os
import time
from typing import Callable, Dict, List, Optional

from . import ingest, store
from . import roles as roles_mod
from .bundle import DEFAULT_WINDOW, Bundler
from .clean import Event, transcript_events
from .redact import redact


def feed(conn, key: str, speaker: str, text: str, ts: Optional[float] = None, channel: str = "",
         ref: str = "", commit: bool = True) -> None:
    body = redact(text or "").strip()
    if not body:
        return
    conn.execute("INSERT INTO pending_events (bundle_key, ts, speaker, text, channel, ref) VALUES (?,?,?,?,?,?)",
                 (key, ts or time.time(), speaker, body, channel, ref))
    if commit:
        conn.commit()


def flush(conn, *, scope_of: Callable[[str], str], label: Callable[[str], str], infer_project,
          complete=None, now: Optional[float] = None, window: float = DEFAULT_WINDOW,
          key: Optional[str] = None) -> Dict[str, int]:
    """Store every bundle whose timer ran out; keep the open ones pending."""
    now = now or time.time()
    keys = [key] if key else [r[0] for r in conn.execute("SELECT DISTINCT bundle_key FROM pending_events")]
    stored: Dict[str, int] = {}
    for k in keys:
        rows = conn.execute("SELECT * FROM pending_events WHERE bundle_key=? ORDER BY ts, id", (k,)).fetchall()
        bundler = Bundler(window)
        row_id = {}
        closed = []
        for r in rows:
            ev = Event(r["ts"], r["speaker"], r["text"], r["channel"] or "", r["ref"] or "")
            row_id[id(ev)] = r["id"]
            closed.extend(bundler.feed(ev))
        closed.extend(bundler.flush(now))
        done_ids: List[int] = []
        items = []
        for b in closed:
            owner_text = "\n".join(e.text for e in b.owner_events) or b.events[0].text
            # pending_events ids restart at 1 once the table empties, so "<key>:<first row id>" alone came back
            # for unrelated later bundles and replace_source wiped many memories. A closed bundle
            # never grows, so the source carries its first event time and nothing is replaced.
            first = b.events[0]
            items.append(ingest.Item(
                scope=scope_of(k), source="live:%s:%d:%d" % (k, row_id[id(first)], int((first.ts or now) * 1000)),
                text=b.render(label), kind=store.classify(owner_text), ts=ingest._iso(b.first_ts or now),
                project=infer_project(owner_text), replace_source=False,
                # verified owner words: transcript lines a person typed (feed_transcript, owner channel only)
                owner_words=[e.text for e in b.owner_events if e.channel == "transcript"]))
            done_ids.extend(row_id[id(e)] for e in b.events)
        if items:
            ingest.write_items(conn, items, complete)
            stored[k] = len(items)
        if done_ids:
            conn.execute("DELETE FROM pending_events WHERE id IN (%s)" % ",".join("?" * len(done_ids)), done_ids)
            conn.commit()
    return stored


def _complete_prefix(lines: List[str]) -> int:
    """Number of leading lines that end with a finished turn.

    A trailing assistant turn may still get a tool call (making its text progress
    chatter), so it is held back until the next real user entry arrives.
    """
    last_user = 0
    for i, line in enumerate(lines):
        try:
            e = json.loads(line)
        except json.JSONDecodeError:
            continue
        if e.get("type") == "user" and not e.get("isSidechain") and not e.get("isMeta"):
            content = (e.get("message") or {}).get("content")
            is_tool_result = isinstance(content, list) and any(
                isinstance(b, dict) and b.get("type") == "tool_result" for b in content)
            if not is_tool_result:
                last_user = i
    return last_user


def feed_transcript(conn, key: str, path: str, assistant_role: str, final: bool = False,
                    user_role: str = "owner") -> int:
    """Queue owner text + final replies for turns completed since the last offset.

    final=True (session ended) also flushes the trailing turn.
    """
    state_key = "transcript:%s" % os.path.realpath(path)
    row = conn.execute("SELECT value FROM ingest_state WHERE key=?", (state_key,)).fetchone()
    offset = int(row[0]) if row else 0
    if offset > os.path.getsize(path):
        offset = 0  # file was truncated or replaced
    with open(path, "rb") as f:
        f.seek(offset)
        chunk = f.read()
    cut = chunk.rfind(b"\n") + 1  # whole lines only
    lines = chunk[:cut].decode("utf-8", errors="replace").splitlines(keepends=True)
    keep = len(lines) if final else _complete_prefix([ln.strip() for ln in lines])
    consumed = sum(len(ln.encode("utf-8")) for ln in lines[:keep])
    entries = []
    for line in lines[:keep]:
        try:
            entries.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    events = transcript_events(entries, assistant_role, user_role=user_role, roles=roles_mod.load())
    with conn:  # events + offset in one transaction
        for ev in events:
            feed(conn, key, ev.speaker, ev.text, ev.ts or None, "transcript", ev.ref, commit=False)
        conn.execute("INSERT OR REPLACE INTO ingest_state (key, value) VALUES (?, ?)",
                     (state_key, str(offset + consumed)))
    return len(events)
