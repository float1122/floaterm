"""Notes a Claude session keeps for itself (Floaterm note_* tools).

Two slots, keyed by a name the session chooses:
- task:  what must not be forgotten until the current work is done (one pane).
- carry: facts the next session needs too, beyond the instructions (one role scope).
The session adds, rewrites and deletes them; SessionStart prints them back.
"""
import datetime as dt
import re
from typing import Iterable, List, Optional

from .redact import _PATTERNS, redact

SLOTS = ("task", "carry")
LIMITS = {"task": 50, "carry": 50}
KEY_MAX = 60
VALUE_MAX = 500
RENDER_MAX = 2000
# Notes are a short-term aid; memories (mem.db) are the main recall.
# SessionStart shows only a few fresh lines; task notes untouched for ARCHIVE_HOURS move into memories.
RENDER_TASK_HOURS = 48
RENDER_LINES = 3
RENDER_LINE_CHARS = 120
ARCHIVE_HOURS = 72

HEADERS = {
    "task": "[끝낼 때까지 꼭 기억 — 이 패널] 完 items → delete via note_delete(slot=task, key).",
    "carry": "[다음에도 가져갈 기억 — %s] 틀렸거나 필요 없어진 것 → delete via note_delete(slot=carry, key).",
}


class NoteError(ValueError):
    """A refused note write, with a message for the session."""


def _now() -> str:
    return dt.datetime.now(dt.timezone.utc).astimezone().isoformat(timespec="seconds")


def owner_for(slot: str, pane_id: str, scope: str) -> str:
    if slot not in SLOTS:
        raise NoteError("slot 은 task 또는 carry 야")
    owner = pane_id if slot == "task" else scope
    if not owner:
        raise NoteError("이 패널의 %s 를 알 수 없어" % ("패널 id" if slot == "task" else "역할(scope)"))
    return owner


# Filled values this long or longer are refused anywhere in a note; shorter ones only as a whole word.
FILLED_MIN = 6
# A long key-like run: mixed case and digits, 32+ characters (base64 keys). Git SHAs (lowercase hex) pass.
_BLOB = re.compile(r"[A-Za-z0-9+/_=-]{32,}")
_LABELS = {
    "private_key": "개인 키 블록", "jwt": "JWT 토큰", "anthropic": "Anthropic 키(sk-ant-)", "openai": "sk- 키",
    "toss": "토스 키", "stripe": "Stripe 키", "aws_key_id": "AWS 키(AKIA)", "github": "GitHub 토큰(ghp_)",
    "slack": "Slack 토큰", "google": "Google 키(AIza)", "telegram_bot": "텔레그램 봇 토큰", "bearer": "Bearer 값",
    "basic_auth": "Basic 인증 값", "env_secret": "KEY=값 꼴", "url_credentials": "주소 안 아이디:비번",
    "kv_secret": "비밀번호·토큰 = 값 꼴", "card": "카드 번호", "blob": "긴 키 모양 문자열", "filled": "브라우저에 채운 비밀값",
}


def _is_blob(run: str) -> bool:
    return (any(c.isupper() for c in run) and any(c.islower() for c in run) and any(c.isdigit() for c in run))


def secret_match(text: str, secrets: Iterable[str] = ()) -> Optional[tuple]:
    """(rule id, start offset or None) of the first secret-looking value in `text`, or None.

    Rule ids are the redact.py pattern names plus "card", "blob" and "filled". The Swift
    FloatSecretDetector applies the same rules in the same order (shared corpus:
    tests/fixtures/secret_corpus.json)."""
    if not text:
        return None
    for name, pat in _PATTERNS:
        m = pat.search(text)
        if m:
            return name, m.start()
    if redact(text) != text:
        return "card", None
    for m in _BLOB.finditer(text):
        if _is_blob(m.group(0)):
            return "blob", m.start()
    if any(_holds_filled(text, s) for s in secrets):
        return "filled", None
    return None


def secret_rule(text: str, secrets: Iterable[str] = ()) -> Optional[str]:
    """The rule id that flags `text` as holding a secret, or None. Never the value itself."""
    hit = secret_match(text, secrets)
    return hit[0] if hit else None


def secret_reason(text: str, secrets: Iterable[str] = ()) -> Optional[str]:
    """Why `text` looks like a secret ("KEY=값 꼴: 'FLOAT_' 뒤"), or None. Never echoes the secret itself."""
    hit = secret_match(text, secrets)
    if not hit:
        return None
    name, start = hit
    label = _LABELS.get(name, name)
    return label if start is None else "%s: %s" % (label, _where(text, start))


def _holds_filled(text: str, secret: str) -> bool:
    """A filled value of 6+ characters anywhere; a shorter one (a PIN) as a whole word. Letter-only values under
    4 characters (a carrier, a gender) are everyday words, not secrets."""
    if not secret:
        return False
    if len(secret) >= FILLED_MIN:
        return secret in text
    if len(secret) < 4 and not any(c.isdigit() for c in secret):
        return False
    return re.search(r"(?<!\w)" + re.escape(secret) + r"(?!\w)", text) is not None


def _where(text: str, start: int) -> str:
    before = text[max(0, start - 8):start].strip()
    return ("'%s' 뒤" % before) if before else "맨 앞"


def looks_secret(text: str, secrets: Iterable[str] = ()) -> bool:
    """True when `text` holds a key-shaped value, or a known filled secret of 6+ characters."""
    return secret_reason(text, secrets) is not None


def _clean(key: str, value: str) -> tuple:
    key = " ".join((key or "").split())
    value = (value or "").strip()
    if not key or len(key) > KEY_MAX:
        raise NoteError("key 는 1~%d자야" % KEY_MAX)
    if not value or len(value) > VALUE_MAX:
        raise NoteError("value 는 1~%d자야. 길면 나눠서 넣어" % VALUE_MAX)
    return key, value


def set_note(conn, *, slot: str, pane_id: str, scope: str, key: str, value: str, source: Optional[str] = None,
             session_id: Optional[str] = None, secrets: Iterable[str] = (), now: Optional[str] = None) -> str:
    """Adds or rewrites a note; returns "added" or "updated". Secrets are refused, never stored."""
    owner = owner_for(slot, pane_id, scope)
    key, value = _clean(key, value)
    source = " ".join((source or "").split())[:80] or None
    secrets = list(secrets)
    for field, text in (("key", key), ("value", value), ("source", source or "")):
        reason = secret_reason(text, secrets)
        if reason:
            raise NoteError("비밀값으로 보여서 저장 안 했어 (%s의 %s). 비밀값은 기억 칸에 넣지 마" % (field, reason))
    stamp = now or _now()
    row = conn.execute("SELECT id FROM notes WHERE slot=? AND owner=? AND key=?", (slot, owner, key)).fetchone()
    if row:
        conn.execute("UPDATE notes SET value=?, source=COALESCE(?, source), pane_id=?, session_id=?, updated_at=?, "
                     "archived_at=NULL, scope=COALESCE(?, scope) WHERE id=?",
                     (value, source, pane_id, session_id, stamp, scope or None, row["id"]))
        conn.commit()
        return "updated"
    count = conn.execute("SELECT COUNT(*) FROM notes WHERE slot=? AND owner=? AND archived_at IS NULL",
                         (slot, owner)).fetchone()[0]
    if count >= LIMITS[slot]:
        raise NoteError("%s 칸이 가득 찼어(%d개). 끝났거나 필요 없는 키부터 지워" % (slot, LIMITS[slot]))
    conn.execute("INSERT INTO notes(slot, owner, key, value, source, pane_id, session_id, created_at, updated_at, scope) "
                 "VALUES (?,?,?,?,?,?,?,?,?,?)", (slot, owner, key, value, source, pane_id, session_id, stamp, stamp,
                                                  scope or None))
    conn.commit()
    return "added"


def delete_note(conn, *, slot: str, pane_id: str, scope: str, key: str) -> bool:
    owner = owner_for(slot, pane_id, scope)
    cur = conn.execute("DELETE FROM notes WHERE slot=? AND owner=? AND key=?", (slot, owner, " ".join(key.split())))
    conn.commit()
    return cur.rowcount > 0


def list_notes(conn, *, slot: str, owner: str) -> List[dict]:
    rows = conn.execute("SELECT key, value, source, pane_id, created_at, updated_at FROM notes "
                        "WHERE slot=? AND owner=? AND archived_at IS NULL ORDER BY updated_at DESC, id DESC",
                        (slot, owner)).fetchall()
    return [dict(r) for r in rows]


def list_all(conn) -> List[dict]:
    rows = conn.execute("SELECT slot, owner, key, value, source, pane_id, updated_at FROM notes "
                        "WHERE archived_at IS NULL ORDER BY slot, owner, updated_at DESC").fetchall()
    return [dict(r) for r in rows]


def _line(note: dict, max_chars: int = 0) -> str:
    meta = [m for m in (note.get("source"), (note.get("updated_at") or "")[5:16].replace("T", " ").replace("-", "/")) if m]
    value = note["value"]
    if max_chars and len(value) > max_chars:
        value = value[:max_chars].rstrip() + "…"
    return "- %s: %s%s" % (note["key"], value, " (%s)" % " · ".join(meta) if meta else "")


def _block(header: str, notes: List[dict], budget: int, max_lines: int = 0, line_chars: int = 0,
           hidden: int = 0) -> List[str]:
    lines, used = [header], len(header)
    shown = 0
    for i, note in enumerate(notes):
        line = _line(note, line_chars)
        if (max_lines and shown >= max_lines) or used + len(line) + 1 > budget:
            hidden += len(notes) - i
            break
        lines.append(line)
        used += len(line) + 1
        shown += 1
    if hidden:
        lines.append("… +%d개 더 (note_list 로 봐. 옛 일은 mem search 로)" % hidden)
    return lines


def _hours_old(stamp: str, now: dt.datetime) -> float:
    try:
        t = dt.datetime.fromisoformat(stamp)
    except (TypeError, ValueError):
        return 0.0
    if t.tzinfo is None:
        t = t.replace(tzinfo=now.tzinfo)
    return (now - t).total_seconds() / 3600.0


def render(conn, *, pane_id: str, scope: str, label: str = "", now: Optional[dt.datetime] = None,
           max_lines: int = RENDER_LINES, line_chars: int = RENDER_LINE_CHARS) -> str:
    """SessionStart block: a few fresh task notes for this pane, then the newest carry notes (short lines)."""
    now = now or dt.datetime.now(dt.timezone.utc).astimezone()
    out: List[str] = []
    if pane_id:
        task = list_notes(conn, slot="task", owner=pane_id)
        fresh = [n for n in task if _hours_old(n["updated_at"], now) <= RENDER_TASK_HOURS]
        if task:
            out += _block(HEADERS["task"], fresh, RENDER_MAX, max_lines, line_chars, hidden=len(task) - len(fresh))
    if scope:
        carry = list_notes(conn, slot="carry", owner=scope)
        if carry:
            if out:
                out.append("")
            out += _block(HEADERS["carry"] % (label or scope), carry, RENDER_MAX, max_lines, line_chars)
    return "\n".join(out)


def archive_stale(conn, *, add_memory, owner: Optional[str] = None, hours: float = ARCHIVE_HOURS,
                  slot: str = "task", now: Optional[dt.datetime] = None, dry_run: bool = False) -> List[dict]:
    """Moves notes untouched for `hours` into memories (text, date, source kept) and marks them archived.

    add_memory(note) -> memory id; the note row stays (archived_at set), nothing is deleted.
    """
    now = now or dt.datetime.now(dt.timezone.utc).astimezone()
    q = "SELECT * FROM notes WHERE slot=? AND archived_at IS NULL"
    params: list = [slot]
    if owner:
        q += " AND owner=?"
        params.append(owner)
    moved = []
    for r in conn.execute(q, params).fetchall():
        note = dict(r)
        if _hours_old(note["updated_at"], now) < hours:
            continue
        if dry_run:
            moved.append({"key": note["key"], "owner": note["owner"], "updated_at": note["updated_at"]})
            continue
        mid = add_memory(note)
        conn.execute("UPDATE notes SET archived_at=? WHERE id=?", (now.isoformat(timespec="seconds"), note["id"]))
        moved.append({"key": note["key"], "owner": note["owner"], "memory": mid})
    conn.commit()
    return moved
