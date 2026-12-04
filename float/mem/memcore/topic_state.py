"""Per-session state of per-prompt topic memory: what this session was already shown, and the
owner's last words for short follow-ups and for the query after a compaction.

One small JSON file per pane under <mem dir>/topic-state/ (next to the db), 0600. Ids are dropped when the
session changes, on SessionStart startup / clear / compact, and when the status line shows the context
shrank a lot (a compaction the SessionStart hook did not report).
"""
import json
import logging
import os
import re
import tempfile
from typing import Iterable, List, Optional, Tuple

from .redact import redact

log = logging.getLogger("mem")

DIRNAME = "topic-state"
MAX_IDS = 2000        # newest kept; a session that saw more has long been compacted
MAX_PROMPTS = 3       # owner prompts kept for the post-compaction query
PROMPT_CHARS = 500
MAX_FILE_BYTES = 256 * 1024
RESET_SOURCES = frozenset(("startup", "clear", "compact"))
# The context dropped below this share of what it was (and by at least SHRINK_MIN_TOKENS): it was compacted.
SHRINK_RATIO = 0.5
SHRINK_MIN_TOKENS = 20000
_KEY = re.compile(r"[A-Za-z0-9-]{1,64}")


def empty() -> dict:
    # cold: hashes of cold-tier rows shown (their ids belong to another db)
    return {"session": None, "ids": [], "terms": [], "tags": [], "prompts": [], "cold": [], "used": None}


def path_for(db_path: str, hook: Optional[dict]) -> Optional[str]:
    """<db dir>/topic-state/<pane id>.json; the session id stands in outside a pane; None for :memory: dbs."""
    if not db_path or db_path == ":memory:":
        return None
    key = os.environ.get("FLOATTERM_PANE_ID", "")
    if not _KEY.fullmatch(key):
        sid = (hook or {}).get("session_id") if isinstance(hook, dict) else None
        key = sid if isinstance(sid, str) and _KEY.fullmatch(sid) else ""
    if not key:
        return None
    return os.path.join(os.path.dirname(os.path.abspath(db_path)), DIRNAME, key + ".json")


def _list(value) -> list:
    """A field that is not a list (a hand-edited or corrupt file) reads as empty."""
    return value if isinstance(value, list) else []


def load(path: Optional[str]) -> dict:
    st = empty()
    if not path:
        return st
    try:
        with open(path, "rb") as f:
            raw = f.read(MAX_FILE_BYTES + 1)
        if len(raw) > MAX_FILE_BYTES:
            return st
        data = json.loads(raw)
    except (OSError, ValueError, RecursionError):
        return st
    if not isinstance(data, dict):
        return st
    if isinstance(data.get("session"), str):
        st["session"] = data["session"]
    st["ids"] = [i for i in _list(data.get("ids")) if isinstance(i, int) and not isinstance(i, bool)][-MAX_IDS:]
    st["terms"] = [t for t in _list(data.get("terms")) if isinstance(t, str)][:12]
    st["tags"] = [t for t in _list(data.get("tags")) if isinstance(t, str)][:12]
    st["prompts"] = [p for p in _list(data.get("prompts")) if isinstance(p, str)][-MAX_PROMPTS:]
    st["cold"] = [h for h in _list(data.get("cold")) if isinstance(h, str)][-MAX_IDS:]
    used = data.get("used")
    st["used"] = used if isinstance(used, (int, float)) and not isinstance(used, bool) else None
    return st


def save(path: Optional[str], st: dict) -> None:
    if not path:
        return
    try:
        d = os.path.dirname(path)
        os.makedirs(d, mode=0o700, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=d, prefix=".topic-", suffix=".tmp")  # 0600, unique per writer
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump({"session": st.get("session"), "ids": list(st.get("ids") or [])[-MAX_IDS:],
                       "terms": list(st.get("terms") or [])[:12], "tags": list(st.get("tags") or [])[:12],
                       "prompts": list(st.get("prompts") or [])[-MAX_PROMPTS:],
                       "cold": list(st.get("cold") or [])[-MAX_IDS:], "used": st.get("used")},
                      f, ensure_ascii=False)
        os.replace(tmp, path)  # a failed write leaves only a small .topic-*.tmp next to the state
    except OSError as exc:  # never fail the hook over its state
        log.warning("topic state not saved (%s)", type(exc).__name__)


def begin(st: dict, hook: Optional[dict], used: Optional[float]) -> dict:
    """Start one hook call: forget shown ids when this is another session, a fresh start / compaction,
    or the context shrank a lot since the last prompt. Words and prompts stay across a compaction (follow-ups
    after it); another session starts with none."""
    hook = hook if isinstance(hook, dict) else {}
    sid = hook.get("session_id") if isinstance(hook.get("session_id"), str) else None
    prev = st.get("used")
    shrank = (used is not None and prev is not None and used < prev * SHRINK_RATIO
              and prev - used >= SHRINK_MIN_TOKENS)
    other = bool(sid and st.get("session") and sid != st["session"])
    if other or hook.get("source") in RESET_SOURCES or shrank:
        st["ids"], st["cold"] = [], []
    if other:
        st["terms"], st["tags"], st["prompts"] = [], [], []
    if sid:
        st["session"] = sid
    if used is not None:
        st["used"] = used
    return st


def remember(st: dict, ids: List[int], prompt: Optional[str] = None,
             topic: Optional[Tuple[List[str], List[str]]] = None, cold: Iterable[str] = ()) -> dict:
    """Add shown ids (and cold-row hashes); topic = (words, tags) of a prompt that is not a follow-up replaces the
    last topic, an empty one clears it; None (a follow-up, session-start recall) keeps it."""
    seen = set(st.get("ids") or [])
    st["ids"] = (list(st.get("ids") or []) + [i for i in ids if i not in seen])[-MAX_IDS:]
    have = set(st.get("cold") or [])
    st["cold"] = (list(st.get("cold") or []) + [h for h in cold if h not in have])[-MAX_IDS:]
    if topic is not None:
        st["terms"] = list(topic[0] or [])[:12]
        st["tags"] = list(topic[1] or [])[:12]
    if prompt:
        st["prompts"] = (list(st.get("prompts") or []) + [redact(prompt.strip())[:PROMPT_CHARS]])[-MAX_PROMPTS:]
    return st
