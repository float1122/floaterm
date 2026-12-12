"""Incremental, idempotent ingest of the phase-1 sources."""
import glob
import json
import logging
import os
import re
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Callable, Dict, List, Optional, Tuple

from . import roles as roles_mod
from . import store
from . import tagger as tg
from .bundle import DEFAULT_WINDOW, bundle_all
from .clean import Event, _is_automated, _user_text, classify_user_text, strip_wrappers
from .redact import redact

log = logging.getLogger("mem.ingest")
HOME = os.path.expanduser("~")
SOURCES = {
    "telegram": os.path.join(HOME, ".claude/channels/floaterm/inbox.jsonl"),
    # Optional owner documents, one memory per line. Override with MEM_SRC_<NAME> env vars.
    "memory_dir": os.environ.get("MEM_SRC_MEMORY_DIR", os.path.join(HOME, ".claude/projects/-Users-you-control-room/memory")),
    "morning": os.environ.get("MEM_SRC_MORNING", os.path.join(HOME, "control-room/morning-summary.md")),
    "owner_facts": os.environ.get("MEM_SRC_OWNER_FACTS", os.path.join(HOME, "control-room/owner/OWNER-FACTS.md")),
    "owner_persona": os.environ.get("MEM_SRC_OWNER_PERSONA", os.path.join(HOME, "control-room/owner/OWNER-PERSONA.md")),
}
REMOVED = 0  # superseded_by=0: the line no longer exists at its source

# Built-in auto-memory dirs (~/.claude/projects/<folder>/memory). Profile dirs are symlinks to the
# same tree, so roots are deduped by realpath. memory-folder-scopes.json maps folder name -> scope.
FOLDER_RULES_PATH = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "memory-folder-scopes.json")
SHARED_SCOPE = "appafamily"  # one folder shared by appa, appb and appe sessions
APPA_FAMILY = ("appa", "appb", "appe")


@dataclass
class Item:
    scope: str
    source: str
    text: str
    kind: Optional[str] = None
    ts: Optional[str] = None
    project: Optional[str] = None
    title: Optional[str] = None
    from_role: Optional[str] = None
    to_role: Optional[str] = None
    replace_source: bool = False
    tags: Optional[List[str]] = field(default=None)
    owner_words: Optional[List[str]] = field(default=None)  # verified owner text (store -> 오너)


TG_ACCESS = os.path.join(HOME, ".claude/channels/floaterm/access.json")  # {"owner": <owner chat_id>}


def owner_chat_id(path: str = TG_ACCESS) -> Optional[int]:
    """The owner's Telegram chat id, or None (then no tg message counts as verified owner words)."""
    try:
        with open(path, encoding="utf-8") as f:
            owner = json.load(f).get("owner")
    except (OSError, json.JSONDecodeError, AttributeError):
        return None
    return owner if isinstance(owner, int) else None


def _iso(epoch: float) -> str:
    return datetime.fromtimestamp(epoch, tz=timezone.utc).astimezone().isoformat(timespec="seconds")


def _parse_iso(raw: str) -> float:
    return datetime.fromisoformat(raw.replace("Z", "+00:00")).timestamp()


# ---- source readers ------------------------------------------------------------

TG_VERIFIED = "tg"            # message from the owner's chat (verified owner words)
TG_UNVERIFIED = "tg-unknown"  # chat id missing or not the owner's: stored, never 오너


def telegram_items(path: str, roles, now: float, window: float = DEFAULT_WINDOW,
                   access_path: str = TG_ACCESS) -> List[Item]:
    events: List[Event] = []
    if not os.path.exists(path):
        return []
    owner_chat = owner_chat_id(access_path) if _private_file(path) else None  # a 0600 inbox only
    with open(path, encoding="utf-8") as f:
        for line in f:
            try:
                m = json.loads(line)
            except json.JSONDecodeError:
                continue
            text = strip_wrappers(m.get("text") or "")
            if not text or not m.get("ts"):
                continue
            ts = _parse_iso(m["ts"])
            if m.get("reply_text"):
                events.append(Event(ts - 0.001, "controller", strip_wrappers(m["reply_text"]), "tg"))
            verified = owner_chat is not None and m.get("chat_id") == owner_chat
            events.append(Event(ts, "owner", text, TG_VERIFIED if verified else TG_UNVERIFIED,
                                str(m.get("message_id", ""))))
    items = []
    for b in bundle_all(events, window):
        owners = b.owner_events
        if not owners:
            continue
        if now - b.last_owner_ts <= window:
            continue  # still open: FloatTerm/next run will close it
        ids = [e.ref for e in owners if e.ref]
        text = b.render(roles.label)
        owner_text = "\n".join(e.text for e in owners)
        items.append(Item(
            scope="owner", source="tg:%s" % (ids[0] if ids else int(b.first_ts)), text=text,
            kind=store.classify(owner_text), ts=_iso(b.first_ts), project=roles.infer_project(owner_text),
            # only the owner's own chat is trusted owner speech; any unverified message makes the bundle untrusted
            from_role="owner" if all(e.channel == TG_VERIFIED for e in owners) else TG_UNVERIFIED,
            to_role="controller", replace_source=True, owner_words=[e.text for e in owners if e.channel == TG_VERIFIED],
            title="tg %s" % ("–".join(dict.fromkeys([ids[0], ids[-1]])) if ids else "")))
    return items


_FRONT = re.compile(r"^---\n([\s\S]*?)\n---\n?", re.M)


def _frontmatter(raw: str):
    m = _FRONT.match(raw)
    if not m:
        return {}, raw
    meta = {}
    for line in m.group(1).splitlines():
        mm = re.match(r"^\s*([A-Za-z_]+):\s*(.*)$", line)
        if mm:
            meta[mm.group(1)] = mm.group(2).strip().strip('"')
    return meta, raw[m.end():]


def _memory_files(dir_path: str):
    """Yield (path, meta, text, name) for every memory md file except the MEMORY.md index."""
    for p in sorted(glob.glob(os.path.join(dir_path, "*.md"))):
        if os.path.basename(p) == "MEMORY.md":
            continue
        with open(p, encoding="utf-8") as f:
            meta, body = _frontmatter(f.read())
        name = meta.get("name") or os.path.splitext(os.path.basename(p))[0]
        text = redact("%s — %s\n%s" % (name, meta.get("description", ""), body.strip()))
        yield p, meta, text, name


def memory_file_items(dir_path: str, roles) -> List[Item]:
    """Controller's memory dir. Sessions write these files, so they are never owner scope or verified owner words
    (security rule); feedback/user files get only 오너언급 (owner_tag)."""
    items = []
    for p, meta, text, name in _memory_files(dir_path):
        mtype = meta.get("type", "")
        ts = meta.get("modified") or _iso(os.path.getmtime(p))
        items.append(Item(
            scope="controller", source="memory-file:%s" % os.path.basename(p),
            text=text, kind="rule" if mtype == "feedback" else None, ts=ts, project=roles.infer_project(text),
            title=name, replace_source=True))
    return items


def load_folder_rules(path: str = FOLDER_RULES_PATH):
    """[(compiled regex, scope)] from memory-folder-scopes.json; first match wins."""
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    return [(re.compile(r["regex"]), r["scope"]) for r in data.get("folders", [])]


def scope_for_folder(folder: str, rules) -> Optional[str]:
    for pat, scope in rules:
        if pat.search(folder):
            return scope
    return None


def default_memory_roots() -> List[str]:
    return [os.path.join(HOME, ".claude/projects")] + sorted(glob.glob(os.path.join(HOME, ".claude-profiles/*/projects")))


def _project_memory_dirs(roots, skip_real):
    """(folder name, realpath) per distinct project memory dir; profile symlinks collapse to one."""
    seen, out = set(), []
    for root in roots:
        if not os.path.isdir(root):
            continue
        for folder in sorted(os.listdir(root)):
            real = os.path.realpath(os.path.join(root, folder, "memory"))
            if real in seen or real == skip_real or not os.path.isdir(real):
                continue
            seen.add(real)
            out.append((folder, real))
    return out


def project_memory_items(roots, rules, skip_real) -> Tuple[List[Item], List[str]]:
    """Memories from every project memory dir, scoped by folder. Returns (items, unmapped folders)."""
    roles = roles_mod.load()
    items, skipped = [], []
    for folder, mem_dir in _project_memory_dirs(roots, skip_real):
        scope = scope_for_folder(folder, rules)
        if scope is None:
            skipped.append(folder)
            continue
        if scope == "controller":  # the controller's dir is read by memory_file_items
            continue
        for p, meta, text, name in _memory_files(mem_dir):
            project = roles.infer_project(text)
            if scope == SHARED_SCOPE:  # keep the role tag, but the row is read by all members
                project = project if project in APPA_FAMILY else None
            mtype = meta.get("type", "")
            items.append(Item(
                scope=scope, source="memory-file:%s:%s" % (folder, os.path.basename(p)), text=text,
                kind="rule" if mtype == "feedback" else None,
                ts=meta.get("modified") or _iso(os.path.getmtime(p)), project=project, title=name,
                replace_source=True))
    return items, sorted(set(skipped))


def dedupe_memory_items(items: List[Item]) -> List[Item]:
    """One memory per (scope, text): the same file copied into several folders is kept once."""
    seen, out = set(), []
    for it in items:
        key = (it.scope, store._hash(redact(it.text).strip()))
        if key not in seen:
            seen.add(key)
            out.append(it)
    return out


def _md_lines(path: str):
    """Yield (section, line) for bullet lines and table rows of a markdown file."""
    section = ""
    with open(path, encoding="utf-8") as f:
        for raw in f:
            line = raw.rstrip()
            if line.startswith("#"):
                section = line.lstrip("#").strip()
                continue
            yield section, line


def morning_items(path: str, roles) -> List[Item]:
    if not os.path.exists(path):
        return []
    src = "morning-summary:%s" % os.path.basename(path)
    ts = _iso(os.path.getmtime(path))
    items = []
    for section, line in _md_lines(path):
        if not line.startswith("- "):
            continue
        text = "%s: %s" % (section, line[2:].strip()) if section else line[2:].strip()
        items.append(Item(scope="controller", source=src, text=text,
                          kind="fact" if "끝난" in section else None, ts=ts, project=roles.infer_project(text)))
    return items


def owner_facts_items(path: str, roles) -> List[Item]:
    if not os.path.exists(path):
        return []
    ts = _iso(os.path.getmtime(path))
    items = []
    for section, line in _md_lines(path):
        body = None
        if line.startswith("|") and not re.match(r"^\|[\s:|-]+\|?$", line):
            cells = [c.strip() for c in line.strip("|").split("|")]
            if cells and cells[0] in ("기간", "항목", "구분", "이름", "연도", "날짜"):
                continue  # header row
            body = " · ".join(c for c in cells if c and c != "—")
        elif line.startswith("- "):
            body = line[2:].strip()
        if body:
            text = "%s: %s" % (section, body) if section else body
            items.append(Item(scope="owner", source="owner-facts", text=text, kind="fact", ts=ts,
                              project=roles.infer_project(text)))
    return items


def owner_persona_rules(path: str, roles) -> List[Item]:
    """§9 「오너처럼 판단하기」 rules only."""
    if not os.path.exists(path):
        return []
    ts = _iso(os.path.getmtime(path))
    items, inside, sub = [], False, ""
    with open(path, encoding="utf-8") as f:
        for raw in f:
            line = raw.rstrip()
            if line.startswith("## "):
                inside = line.startswith("## 9.")
                continue
            if not inside:
                continue
            if line.startswith("### "):
                sub = line[4:].strip()
                continue
            m = re.match(r"^\s*(?:\d+[.)]|-)\s+(.*)$", line)
            if m and len(m.group(1)) > 8:
                text = "%s: %s" % (sub, m.group(1)) if sub else m.group(1)
                items.append(Item(scope="owner", source="owner-persona-s9", text=text, kind="rule", ts=ts,
                                  project=roles.infer_project(text)))
    return items


# ---- writer ------------------------------------------------------------------

def _exists(conn, item: Item) -> bool:
    h = store._hash(redact(item.text).strip())
    return conn.execute("SELECT 1 FROM memories WHERE source=? AND hash=? AND superseded_by IS NULL",
                        (item.source, h)).fetchone() is not None


def write_items(conn, items: List[Item], complete: Optional[Callable[[str], str]],
                sync_sources: Optional[List[str]] = None) -> Dict[str, int]:
    """Tag new items (≤2 concurrent requests) and insert. Returns {scope: inserted}."""
    fresh = [it for it in items if not _exists(conn, it)]
    if complete and fresh:
        def work(it):
            try:
                return tg.tag_text(redact(it.text), complete)
            except tg.TaggerUnavailable as exc:
                log.warning("tagger unavailable, storing without tags: %s", exc)
                return None
        with ThreadPoolExecutor(max_workers=tg.MAX_CONCURRENCY) as pool:
            for it, tags in zip(fresh, pool.map(work, fresh)):
                it.tags = tags
    counts: Dict[str, int] = {}
    for it in fresh:
        res = store.add(conn, scope=it.scope, source=it.source, text=it.text, kind=it.kind, ts=it.ts,
                        project=it.project, title=it.title, from_role=it.from_role, to_role=it.to_role,
                        replace_source=it.replace_source, base_tags=it.tags or [], owner_words=it.owner_words)
        if res.created:
            counts[it.scope] = counts.get(it.scope, 0) + 1
    for src in sync_sources or []:  # multi-line sources: retire lines that disappeared
        live = {store._hash(redact(it.text).strip()) for it in items if it.source == src}
        rows = conn.execute("SELECT id, hash FROM memories WHERE source=? AND superseded_by IS NULL", (src,))
        gone = [r["id"] for r in rows if r["hash"] not in live]
        for rid in gone:
            conn.execute("UPDATE memories SET superseded_by=? WHERE id=?", (REMOVED, rid))
    conn.commit()
    return counts


def run(conn, complete: Optional[Callable[[str], str]], now: Optional[float] = None,
        sources: Optional[Dict[str, str]] = None) -> Dict[str, int]:
    src = dict(SOURCES, **(sources or {}))
    roles = roles_mod.load()
    now = now or time.time()
    items: List[Item] = []
    from . import config
    items += telegram_items(src["telegram"], roles, now, float(config.load()["bundle_window_sec"]),
                            access_path=src.get("tg_access", TG_ACCESS))
    memory = memory_file_items(src["memory_dir"], roles)
    roots = src["memory_roots"] if "memory_roots" in src else default_memory_roots()
    project, unmapped = project_memory_items(roots,
                                             load_folder_rules(src.get("folder_rules", FOLDER_RULES_PATH)),
                                             os.path.realpath(src["memory_dir"]))
    if unmapped:
        log.warning("memory folders with no scope rule, not ingested: %s", ", ".join(unmapped))
    memory += project
    live_files = {it.source for it in memory if it.source.startswith("memory-file:")}  # before dedupe
    items += dedupe_memory_items(memory)
    items += morning_items(src["morning"], roles)
    items += owner_facts_items(src["owner_facts"], roles)
    items += owner_persona_rules(src["owner_persona"], roles)
    multi = sorted({it.source for it in items if not it.replace_source})
    counts = write_items(conn, items, complete, sync_sources=multi)
    if os.path.isdir(src["memory_dir"]):  # deleted memory files: retire their rows
        for (s,) in conn.execute("SELECT DISTINCT source FROM memories WHERE source LIKE 'memory-file:%' "
                                 "AND superseded_by IS NULL").fetchall():
            if s not in live_files:
                conn.execute("UPDATE memories SET superseded_by=? WHERE source=? AND superseded_by IS NULL",
                             (REMOVED, s))
        conn.commit()
    return counts


# ---- verifying older rows' owner lines (backfill / migration; not exposed through the CLI) ---------------------
# Rows stored before owner_words existed show the owner only as 「[오너] …」 lines, which any session could type.
# A line counts as the owner's only when, in the raw text (no normalising), the whole line block after 「[오너]」 up
# to the next known role label (or the end) equals, character for character, something the owner sent:
#   - a Telegram message from the owner's chat (inbox file must be 0600),
#   - a prompt in Claude Code's prompt history (history_owner_texts), or
#   - a transcript line a person typed (type=user, promptSource typed/queued/suggestion_accepted, or no
#     promptSource in an interactive cli entry; no tool result, no injected text, not another session's envelope),
#     taken only from sessions where a person typed at least once (panes the owner types into).
# Blocks shorter than MIN_OWNER_CHARS never verify (「ㅇㅋ」 「응」 would match anything).
# Transcript lines arrive as an iterable (pre-filtered by grep for '"type":"user"'): no transcript is read whole.

MIN_OWNER_CHARS = 8
HUMAN_PROMPT_SOURCES = ("typed", "queued", "suggestion_accepted")
_OWNER_LABEL = re.compile(r"(?m)^[ \t]*\[오너\][ \t]*")


def _clean_owner_text(text: str) -> str:
    return redact(text or "").strip()


def _typed_by_person(e: dict) -> bool:
    src = e.get("promptSource")
    if src is not None:
        return src in HUMAN_PROMPT_SOURCES
    return e.get("entrypoint") == "cli"


def transcript_owner_texts(lines, roles=None) -> set:
    """Owner-typed texts (redacted, stripped) from transcript JSONL lines (str or bytes)."""
    roles = roles or roles_mod.load()
    entries = []
    for raw in lines:
        try:
            e = json.loads(raw)
        except ValueError:
            continue
        if isinstance(e, dict) and e.get("type") == "user" and not e.get("isSidechain") and not e.get("isMeta"):
            entries.append(e)
    typed_sessions = {e.get("sessionId") for e in entries if e.get("promptSource") == "typed"}
    out = set()
    for e in entries:
        if e.get("sessionId") not in typed_sessions or not _typed_by_person(e):
            continue
        text = _user_text((e.get("message") or {}).get("content"))
        if not text or _is_automated(e, text):
            continue
        speaker, body = classify_user_text(text, roles, "owner")
        body = _clean_owner_text(body)
        if speaker == "owner" and body:
            out.add(body)
    return out


def _private_file(path: str) -> bool:
    try:
        return os.stat(path).st_mode & 0o077 == 0
    except OSError:
        return False


PROMPT_HISTORY = os.path.join(HOME, ".claude/history.jsonl")  # Claude Code's record of what was typed at the prompt
_PASTE_MARK = re.compile(r"\[(?:Pasted text|Image|Pasted image)\b[^\]]*\]")


def history_owner_texts(lines, roles=None) -> set:
    """Owner-typed prompts (redacted, stripped) from Claude Code's prompt history lines. Entries with pasted
    content or paste/image placeholders, slash commands and injected text are left out."""
    roles = roles or roles_mod.load()
    out = set()
    for raw in lines:
        try:
            e = json.loads(raw)
        except ValueError:
            continue
        if not isinstance(e, dict) or e.get("pastedContents"):
            continue
        text = e.get("display")
        if not isinstance(text, str) or not text.strip() or _PASTE_MARK.search(text):
            continue
        if text.lstrip().startswith(("/", "!")) or _is_automated({}, text):
            continue
        speaker, body = classify_user_text(text, roles, "owner")
        body = _clean_owner_text(body)
        if speaker == "owner" and body:
            out.add(body)
    return out


def tg_owner_texts(inbox: str, access_path: str = TG_ACCESS) -> set:
    """Texts (redacted, stripped) of Telegram messages from the owner's chat; empty unless the inbox is 0600."""
    owner = owner_chat_id(access_path)
    out = set()
    if owner is None or not _private_file(inbox):
        return out
    with open(inbox, encoding="utf-8") as f:
        for line in f:
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if isinstance(m, dict) and m.get("chat_id") == owner and m.get("text"):
                t = _clean_owner_text(strip_wrappers(m["text"]))
                if t:
                    out.add(t)
    return out


def _next_label(roles) -> "re.Pattern":
    labels = {roles.label(k) for k in roles.by_key} | set(roles.by_key) | {roles.label("peer"), "오너"}
    alt = "|".join(re.escape(x) for x in sorted((x for x in labels if x), key=len, reverse=True))
    return re.compile(r"\n[ \t]*\[(?:%s)\]" % alt)


def owner_blocks(text: str, roles=None) -> List[str]:
    """Raw text after each line-opening 「[오너]」 up to the next known role label line (or the end)."""
    roles = roles or roles_mod.load()
    nxt = _next_label(roles)
    out = []
    for m in _OWNER_LABEL.finditer(text or ""):
        stop = nxt.search(text, m.end())
        out.append(text[m.end():stop.start() if stop else len(text)].strip())
    return out


def verified_owner_lines(text: str, owner_texts: set, roles=None) -> List[str]:
    """The 「[오너]」 blocks of `text` that are exactly (raw, at line boundaries, ≥ MIN_OWNER_CHARS) something the
    owner sent."""
    return [b for b in owner_blocks(text, roles) if len(b) >= MIN_OWNER_CHARS and b in owner_texts]


def migrate_owner_tags(conn, owner_texts: set, roles=None) -> Dict[str, Dict[str, int]]:
    """Bring 오너 tags in line with the verified-only rule. Rows are never removed:
    - memory-file rows that sat in the owner scope go back to the controller scope (where ingest writes them);
    - a row whose 「[오너]」 blocks match owner_texts gets 오너 (+ 오너결정논리 when one block holds a decision and
      its reason);
    - every other row that had 오너 / 오너결정논리 (scope, sender, memory file, unverified tg), or that looks like
      the owner (owner_tag.mention_reason), gets 오너언급 instead.
    Returns tag counts before and after plus the number of moved rows."""
    from . import owner_tag as ot
    roles = roles or roles_mod.load()

    def counts() -> Dict[str, int]:
        return {b: conn.execute("SELECT count(*) FROM memories WHERE tags LIKE ?", ('%"' + b + '/%',)).fetchone()[0]
                for b in (ot.OWNER_TAG, ot.LOGIC_TAG, ot.MENTION_TAG)}

    before = counts()
    moved = conn.execute("UPDATE memories SET scope='controller' WHERE scope='owner' "
                         "AND source LIKE 'memory-file:%'").rowcount
    conn.commit()
    verified, logic, mention, touched = [], [], [], []
    for r in conn.execute("SELECT id, source, text, tags FROM memories").fetchall():
        bases = {tg.base_of(t) for t in json.loads(r["tags"])}
        had_owner = bool(bases & {ot.OWNER_TAG, ot.LOGIC_TAG})
        if bases & ot.RESERVED_TAGS:
            touched.append(r["id"])
        words = verified_owner_lines(r["text"], owner_texts, roles) if "[오너]" in r["text"] else []
        if words:
            verified.append(r["id"])
            if ot.is_owner_logic(owner_words=words):
                logic.append(r["id"])
        elif had_owner or ot.mention_reason(r["text"], r["source"]):
            mention.append(r["id"])
    for b in ot.RESERVED_TAGS:
        store.remove_tag(conn, touched, b)
    store.add_tag(conn, verified, ot.OWNER_TAG)
    store.add_tag(conn, logic, ot.LOGIC_TAG)
    store.add_tag(conn, mention, ot.MENTION_TAG)
    return {"before": before, "after": counts(), "moved_to_controller": {"memory-file": moved}}
