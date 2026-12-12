"""Live path: FloatTerm feeds events as they happen and calls flush on its timer.

Pending events wait in SQLite (redacted) so the bundling rule lives in one tested
place (bundle.Bundler) and survives FloatTerm restarts.
"""
import json
import os
import re
import time
from typing import Callable, Dict, List, Optional

from . import ingest, store
from . import roles as roles_mod
from .bundle import DEFAULT_WINDOW, Bundler
from .clean import EXEC_JOB_UNKNOWN, Event, transcript_events
from .redact import redact

_EXEC_JOB_SPEAKER = re.compile(r"exec-job:[A-Za-z0-9:._-]{1,64}")


def is_exec_job_speaker(speaker) -> bool:
    """`exec-job:<caller>`: a managed exec job's prompt, never the owner's or the controller's words."""
    return isinstance(speaker, str) and _EXEC_JOB_SPEAKER.fullmatch(speaker) is not None


def bundle_source_role(events) -> Optional[str]:
    """The provenance stored on a live memory: the exec-job speaker when the bundle holds one, else None."""
    return next((e.speaker for e in events if is_exec_job_speaker(e.speaker)), None)


def _key_source_state(key: str) -> str:
    return "exec-job-source:" + key


def key_source_role(conn, key: str) -> Optional[str]:
    """The exec-job speaker ever fed under this bundle key (kept across flushes), else None."""
    row = conn.execute("SELECT value FROM ingest_state WHERE key=?", (_key_source_state(key),)).fetchone()
    return row[0] if row and is_exec_job_speaker(row[0]) else None


def feed(conn, key: str, speaker: str, text: str, ts: Optional[float] = None, channel: str = "",
         ref: str = "", commit: bool = True) -> None:
    if is_exec_job_speaker(speaker):
        # the job's reply may close in a later bundle than its prompt; the key keeps the first exec-job label
        conn.execute("INSERT OR IGNORE INTO ingest_state (key, value) VALUES (?, ?)", (_key_source_state(key), speaker))
        if commit:
            conn.commit()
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
        key_role = key_source_role(conn, k)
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
                # exec-job bundles keep their real source, so recall never presents them as owner/controller words;
                # every bundle under a key that ever carried an exec-job speaker keeps that label
                from_role=bundle_source_role(b.events) or key_role,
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
                    user_role: str = "owner", client: str = "claude",
                    prompt_speaker: str = EXEC_JOB_UNKNOWN) -> int:
    """Queue owner text + final replies for turns completed since the last offset.

    final=True (session ended) also flushes the trailing turn. prompt_speaker (codex only): the job
    prompt's real source, `exec-job:<caller>`.
    """
    if client == "codex":
        if not is_exec_job_speaker(prompt_speaker):
            raise ValueError("codex prompt speaker must be exec-job:<caller>")
        return _feed_codex_transcript(conn, key, path, assistant_role, final, prompt_speaker)
    if client != "claude":
        raise ValueError("Unknown transcript client: %s" % client)
    state_key = "transcript:%s" % os.path.realpath(path)
    row = conn.execute("SELECT value FROM ingest_state WHERE key=?", (state_key,)).fetchone()
    offset = int(row[0]) if row else 0
    if offset > os.path.getsize(path):
        offset = 0  # file was truncated or replaced
    with open(path, "rb") as f:
        f.seek(offset)
        chunk = f.read()
    cut = chunk.rfind(b"\n") + 1  # whole lines only
    # Split the bytes on newlines, not the decoded text: str.splitlines() also breaks on U+2028/U+2029/U+0085,
    # which JSON.stringify leaves raw inside strings, and would cut one record into two undecodable halves.
    raw = chunk[:cut].splitlines(keepends=True)
    lines = [ln.decode("utf-8", errors="replace") for ln in raw]
    keep = len(lines) if final else _complete_prefix([ln.strip() for ln in lines])
    consumed = sum(len(ln) for ln in raw[:keep])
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


def _codex_complete_prefix(entries) -> int:
    """Hold every trailing turn until a verified final marker arrives."""
    complete = 0
    finished = False
    for i, e in enumerate(entries):
        if not isinstance(e, dict) or not isinstance(e.get("payload"), dict):
            continue
        p = e["payload"]
        if e.get("type") == "response_item" and p.get("type") == "message":
            if p.get("role") == "user":
                finished = False
            elif p.get("role") == "assistant" and p.get("phase") == "final_answer":
                finished = True
        elif e.get("type") == "event_msg" and p.get("type") == "task_complete":
            finished = isinstance(p.get("last_agent_message"), str) and bool(p["last_agent_message"].strip()) or finished
        if finished:
            complete = i + 1
    return complete


def _feed_codex_transcript(conn, key, path, assistant_role, final, prompt_speaker):
    from .clean import codex_transcript_events

    state_key = "transcript:%s" % os.path.realpath(path)
    row = conn.execute("SELECT value FROM ingest_state WHERE key=?", (state_key,)).fetchone()
    offset = int(row[0]) if row else 0
    with open(path, "rb") as f:
        data = f.read()
    if offset > len(data):
        offset = 0
    # Keep byte offsets exact even for malformed UTF-8 and incomplete writes.
    prefix = data[:offset].splitlines(keepends=True)
    chunk = data[offset:]
    lines = chunk[:chunk.rfind(b"\n") + 1].splitlines(keepends=True)

    def decode(line):
        try:
            return json.loads(line)
        except (ValueError, UnicodeDecodeError):
            return None

    previous = [decode(line) for line in prefix]
    entries = [decode(line) for line in lines]
    meta = next((e for e in previous + entries if isinstance(e, dict)
                 and e.get("type") == "session_meta"), None)
    keep = len(lines) if final else _codex_complete_prefix(entries)
    # A final reply may have been consumed before its task_complete mirror arrived.
    seen_final = False
    for e in previous:
        if not isinstance(e, dict) or not isinstance(e.get("payload"), dict):
            continue
        p = e["payload"]
        if e.get("type") == "response_item" and p.get("type") == "message":
            if p.get("role") == "user":
                seen_final = False
            elif p.get("role") == "assistant" and p.get("phase") == "final_answer":
                seen_final = True
        elif e.get("type") == "event_msg" and p.get("type") == "task_complete":
            seen_final = True
    fresh = []
    for e in entries[:keep]:
        p = e.get("payload") if isinstance(e, dict) else None
        if isinstance(p, dict):
            is_message = e.get("type") == "response_item" and p.get("type") == "message"
            if is_message and p.get("role") == "user":
                seen_final = False
            if seen_final and (
                    (is_message and p.get("role") == "assistant" and p.get("phase") == "final_answer")
                    or (e.get("type") == "event_msg" and p.get("type") == "task_complete")):
                continue
        fresh.append(e)
    events = codex_transcript_events([meta] + fresh, assistant_role, prompt_speaker=prompt_speaker)
    with conn:
        for ev in events:
            feed(conn, key, ev.speaker, ev.text, ev.ts or None, ev.channel, ev.ref, commit=False)
        conn.execute("INSERT OR REPLACE INTO ingest_state (key, value) VALUES (?, ?)",
                     (state_key, str(offset + sum(map(len, lines[:keep])))))
    return len(events)
