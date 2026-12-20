"""`mem` command line. FloatTerm and hooks call this; output is plain text or --json."""
import argparse
import json
import logging
import os
import re
import sys
import threading
from typing import List, Optional

from . import budget as context_budget, config, ingest, live, notes as notes_mod, roles as roles_mod, store, tier
from . import topic_state
from .redact import redact
from .bundle import bundle_all
from .clean import EXEC_JOB_UNKNOWN, parse_screen, transcript_events
from .tagger import RemoteTagger, TaggerUnavailable, allowed_urls, parse_output

log = logging.getLogger("mem")


def _out(text: str) -> None:
    sys.stdout.write(text + ("\n" if not text.endswith("\n") else ""))


def _role(roles, value: Optional[str]) -> Optional[str]:
    if not value:
        return None
    return roles.from_alias(value) or roles.resolve(name=value) or value


OWNER_CHANNELS = {"tg", "owner-pane", "todo-owner", "owner-ui"}
_PANE_ID = re.compile(r"^[A-Za-z0-9-]{1,64}$")


DEFAULT_PANES_DIR = "~/Library/Application Support/FloatTerm/mem/panes"
DEFAULT_OWNER_TOKEN_FILE = "~/.config/float-mem/owner.token"


def _test_override(name: str, default: str) -> str:
    """Path overrides are honoured only in the test suite (MEM_ALLOW_TEST_OVERRIDES=1)."""
    if os.environ.get("MEM_ALLOW_TEST_OVERRIDES") == "1" and os.environ.get(name):
        return os.path.expanduser(os.environ[name])
    return os.path.expanduser(default)


def panes_dir() -> str:
    return _test_override("MEM_PANES_DIR", DEFAULT_PANES_DIR)


def owner_token_ok() -> bool:
    """FloatTerm's own ingest paths pass MEM_OWNER_TOKEN, the content of a 0600 file only it creates.

    Same-user processes could read that file, so this is not authentication; it keeps a
    session's text from becoming the owner's by mistake or by prompt injection.
    """
    given = os.environ.get("MEM_OWNER_TOKEN", "")
    path = _test_override("MEM_OWNER_TOKEN_FILE", DEFAULT_OWNER_TOKEN_FILE)
    try:
        st = os.stat(path)
        if st.st_mode & 0o077:
            return False
        with open(path, encoding="utf-8") as f:
            real = f.read().strip()
    except OSError:
        return False
    import hmac
    return bool(given) and len(real) >= 16 and hmac.compare_digest(given.strip(), real)


def caller_role(roles) -> Optional[str]:
    """Identity of a caller running inside a FloatTerm pane (a Claude session).

    FloatTerm writes <panes_dir>/<paneID> with the pane's role. Inside a pane the
    caller is that role, whatever the arguments or message text claim. Outside a
    pane (FloatTerm itself, the owner's shell) this returns None.
    """
    pid = os.environ.get("FLOATTERM_PANE_ID", "")
    if not pid:
        return None
    if not _PANE_ID.match(pid):
        return "peer"
    try:
        with open(os.path.join(panes_dir(), pid), encoding="utf-8") as f:
            role = f.read().strip()
    except OSError:
        return "peer"
    return role if role in roles.by_key and role != "owner" else "peer"


def _owner_allowed(caller: Optional[str], channel: Optional[str]) -> bool:
    """Fail closed: only FloatTerm itself (no pane, owner token) on an owner channel."""
    return caller is None and channel in OWNER_CHANNELS and owner_token_ok()


def _check_key(caller: Optional[str], key: str) -> None:
    """A pane may only write its own bundle key: pane:<its role>:<its paneID>."""
    if caller is None:
        return
    own = "pane:%s:%s" % (caller, os.environ.get("FLOATTERM_PANE_ID", ""))
    if key != own:
        raise SystemExit("mem: a session may only use its own key (%s)" % own)


def _tagger(args):
    if args.no_tag or os.environ.get("MEM_OFFLINE") == "1":
        return None
    return RemoteTagger()


def _add_one(conn, roles, caller, tagger, *, text, scope, source, kind=None, project=None, from_role=None,
             to_role=None, channel=None, supersedes=None, replace_source=False, purge_previous=False):
    if store.is_reserved_source(source):
        raise ValueError("source %r is reserved for dream" % source.split(":")[0])
    if store.is_ingest_source(source) and not _owner_allowed(caller, channel):
        raise ValueError("source %r is for ingest / the owner channel" % source.split(":")[0])
    hf, ht, body = roles_mod.parse_header(text, roles)
    to_key = _role(roles, to_role) or (ht if ht in roles.by_key else None)
    if caller:
        sender = caller  # identity comes from the pane, never from arguments or text
    else:
        sender = _role(roles, from_role) or (hf if hf in roles.by_key and hf != "owner" else None)
    if sender == "owner" and not _owner_allowed(caller, channel):
        log.warning("owner identity needs an owner channel (%s); stored without sender", ", ".join(sorted(OWNER_CHANNELS)))
        sender = None
    if hf:
        text = "[%s → %s] %s" % (roles.label(sender or "peer"), roles.label(to_key) if to_key else ht, body.strip())
    scope_key = _role(roles, scope)
    if scope_key == "owner" and not _owner_allowed(caller, channel):
        scope_key = caller or sender or "peer"
    if supersedes:
        why = hide_allowed(conn, caller, supersedes, scope_key)
        if why:
            raise ValueError(why)
    kw = dict(scope=scope_key, source=source, text=text, kind=kind, project=_role(roles, project),
              from_role=sender, to_role=to_key, supersedes=supersedes, replace_source=replace_source,
              purge_previous=purge_previous and caller is None)  # deleting is FloatTerm's own call only
    try:
        res = store.add(conn, tagger=tagger, **kw)
    except TaggerUnavailable as exc:
        log.warning("tagger unavailable (%s); stored without tags", exc)
        res = store.add(conn, **kw)
    return {"id": res.id, "created": res.created, "superseded": res.superseded, "scope": scope_key, "from": sender}


def cmd_add(args, conn, roles):
    text = args.text if args.text != "-" else sys.stdin.read()
    if store.is_reserved_source(args.source):
        raise SystemExit("mem add: source prefix %s is reserved for dream" % args.source.split(":")[0])
    if store.is_ingest_source(args.source) and not _owner_allowed(caller_role(roles), args.channel):
        raise SystemExit("mem add: source prefix %s is for ingest / the owner channel" % args.source.split(":")[0])
    out = _add_one(conn, roles, caller_role(roles), _tagger(args), text=text, scope=args.scope, source=args.source,
                   kind=args.kind, project=args.project, from_role=args.from_role, to_role=args.to_role,
                   channel=args.channel, supersedes=args.supersedes, replace_source=args.replace_source)
    _out(json.dumps(out))


def cmd_add_many(args, conn, roles):
    """JSON lines on stdin: {scope, source, text, kind?, from?, to?, channel?, replace_source?, purge_previous?,
    retire_source?}. purge_previous deletes the source's superseded rows (an edited to-do keeps no old text)."""
    caller, tagger, results = caller_role(roles), _tagger(args), []
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            item = json.loads(line)
        except json.JSONDecodeError:
            results.append({"error": "bad json"})
            continue
        if item.get("retire_source"):
            why = retire_source_allowed(conn, caller, item.get("channel"), item["retire_source"])
            if why:
                results.append({"error": "not_allowed"})
                continue
            conn.execute("UPDATE memories SET superseded_by=? WHERE source=? AND superseded_by IS NULL",
                         (ingest.REMOVED, item["retire_source"]))
            conn.commit()
            results.append({"retired_source": item["retire_source"]})
            continue
        try:
            results.append(_add_one(conn, roles, caller, tagger, text=item["text"], scope=item["scope"],
                                    source=item["source"], kind=item.get("kind"), from_role=item.get("from"),
                                    to_role=item.get("to"), channel=item.get("channel"),
                                    replace_source=bool(item.get("replace_source")),
                                    purge_previous=item.get("purge_previous") is True))
        except (KeyError, ValueError) as exc:
            results.append({"error": type(exc).__name__})
    _out(json.dumps(results, ensure_ascii=False))


def cmd_search(args, conn, roles):
    hits = store.search(conn, args.query or "", scope=_role(roles, args.scope), k=args.k,
                        from_role=_role(roles, args.from_role), to_role=_role(roles, args.to_role), kind=args.kind,
                        include_superseded=args.all)
    note = ""
    if not args.all and not args.hot_only and len(hits) < args.k and (args.query or "").strip():
        cold = tier.cold_search(args.query, scope=_role(roles, args.scope), k=args.k - len(hits))
        if cold is None:
            note = "(cold 계층 not connected — 옛 기억 unavailable)"
        else:
            have = {h["hash"] for h in hits}
            for h in cold:
                if h.get("hash") not in have:
                    h["tier"] = "cold"
                    hits.append(h)
    if args.json:
        _out(json.dumps(hits, ensure_ascii=False, default=str))
        return
    if note:
        _out(note)
    for h in hits:
        flag = " (대체됨→%s)" % h["superseded_by"] if h.get("superseded_by") is not None else ""
        flag += " [cold]" if h.get("tier") == "cold" else ""
        _out("%d\t%.3f\t%s\t%s\t%s\t%s%s" % (h["id"], h["score"], h["kind"], roles.label(h["scope"]), h["ts"][:16],
                                            h["text"].replace("\n", " ⏎ ")[:200], flag))


def _query_tags(args, query: str) -> Optional[List[str]]:
    """appa extractTagsFromMessage: the query is tagged by the same tag model. None -> use words."""
    tagger = _tagger(args)
    if not query or tagger is None:
        return None
    try:
        tags = parse_output(tagger(query))
    except TaggerUnavailable:
        return None
    return tags or None


def cmd_recall(args, conn, roles):
    scope = _role(roles, args.scope) or roles.resolve(preset=args.preset, session_name=args.session, cwd=args.cwd)
    if not scope:
        _out("")
        return
    cfg = config.load()
    k = args.k or cfg["recall_k"]
    query = args.query or ""
    budget = args.budget
    hook = _hook_input(sys.stdin.read()) if args.usage and not sys.stdin.isatty() else {}
    if budget is None:
        left = context_budget.remaining_tokens(cfg["context_total_pct"], args.usage, hook)
        budget = store.RECALL_TOKEN_BUDGET if left is None else left
    if budget <= 0:
        return  # the session's context total is reached: no recall block at all
    # SessionStart (hook JSON with a source): this session's topic state starts over on startup / clear / compact
    state_path = topic_state.path_for(args.db, hook) if hook.get("source") else None
    st = topic_state.load(state_path)
    ranked = False
    if not query and hook.get("source") == "compact":
        # after a compaction recall follows what the owner was just saying, not the role's fixed tag tree
        query = " ".join(st["prompts"]) or " ".join(_transcript_prompts(hook.get("transcript_path")))
        query = redact(query)
        ranked = bool(query.strip())
    if ranked:
        tags = _bounded_tags(query, cfg["topic_tag_ms"], cfg["topic_tag_remote_ok"])
    else:
        tags = _query_tags(args, query)
    info: dict = {}
    text = store.recall(conn, scope, query, k=k, label=roles.label, budget=budget, query_tags=tags,
                        order=args.order, tree_max=cfg["tree_max_entries"],
                        max_age_days=args.max_age or cfg["recall_max_age_days"], ranked=ranked, info=info)
    if state_path:
        got = context_budget.read_usage(args.usage, hook)
        topic_state.begin(st, hook, got[1] if got else None)
        topic_state.remember(st, info.get("ids") or [])  # topic memory will not repeat these
        topic_state.save(state_path, st)
    _out(text)


TRANSCRIPT_TAIL_BYTES = 512 * 1024


def _transcript_prompts(path, n: int = topic_state.MAX_PROMPTS) -> List[str]:
    """The last `n` prompts a person typed, from the tail of a Claude Code transcript (.jsonl); [] on any problem."""
    from .clean import _is_automated, _user_text
    if not isinstance(path, str) or not path.endswith(".jsonl") or not os.path.isfile(path):
        return []
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            start = max(0, f.tell() - TRANSCRIPT_TAIL_BYTES)
            f.seek(start)
            # split bytes, not text: str.splitlines() also breaks on U+2028/U+0085 left raw inside JSON strings
            tail = [ln.decode("utf-8", "replace") for ln in f.read().splitlines()]
            if start:
                tail = tail[1:]  # the first line was cut in the middle
    except OSError:
        return []
    out: List[str] = []
    for line in tail:
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if not isinstance(e, dict) or e.get("type") != "user" or e.get("isSidechain") or e.get("isMeta"):
            continue
        text = _user_text((e.get("message") or {}).get("content"))
        if text and not _is_automated(e, text) and not store.is_auto_prompt(text):
            out.append(text.strip()[:topic_state.PROMPT_CHARS])
    return out[-n:]


def _hook_input(raw: str) -> dict:
    """The Claude Code hook JSON (session_id, source, prompt); {} when it is not one."""
    try:
        data = json.loads(raw or "{}")
    except json.JSONDecodeError:
        return {}
    return data if isinstance(data, dict) else {}


def _topic_scopes(scope: str) -> Optional[List[str]]:
    """The controller (owner_recipients) searches every scope: the truth often sits in the working session's rows."""
    scopes = store.recall_scopes(scope)
    return None if "owner" in scopes else scopes


def _bounded_tags(text: str, ms: int, remote_ok: Optional[List[str]] = None) -> Optional[List[str]]:
    """Tags for a prompt within `ms` milliseconds, or None (offline, no tagger, slow, failed): word search only.
    Only loopback tag hosts, or https hosts listed in topic_tag_remote_ok, ever see the (redacted) prompt.
    The request runs in a daemon thread, so a host that hangs past the deadline never holds the hook."""
    if not text or ms <= 0 or os.environ.get("MEM_OFFLINE") == "1":
        return None
    urls = allowed_urls(remote_ok or [])
    if not urls:
        return None  # no allowed tag host: words only, silently
    try:
        tagger = RemoteTagger(urls=urls, timeout=ms / 1000.0)
    except TaggerUnavailable:
        return None
    box: dict = {}

    def work():
        try:
            box["tags"] = parse_output(tagger(redact(text)))  # secrets never leave for the tag host
        except Exception as exc:  # noqa: BLE001 - any tagger failure means words only
            box["error"] = type(exc).__name__

    th = threading.Thread(target=work, daemon=True)
    th.start()
    th.join(ms / 1000.0)
    return box.get("tags") or None


def _cold_finder(scope: Optional[str], timeout: int):
    def find(query: str, need: int):
        return tier.cold_search(query, scope=scope, k=need, timeout=timeout)
    return find


TOPIC_COLD_TIMEOUT = 2
TOPIC_DB_TIMEOUT = 3  # seconds; the prompt hook has 8


def _topic_budget(cfg: dict, args, hook: dict) -> int:
    if args.max_chars is not None:
        return args.max_chars
    scaled = context_budget.scaled_topic_chars(cfg["context_total_pct"], args.usage, hook, store.TOPIC_MAX_CHARS,
                                               cfg["topic_max_chars"], cfg["topic_share_pct"])
    return store.TOPIC_MAX_CHARS if scaled is None else scaled


def cmd_topic(args, conn, roles):
    """UserPromptSubmit: memories on the prompt's words (relevance-ranked), or nothing. Prompt JSON (hook input) or
    text on stdin. Per session (pane) it skips rows already shown and lets short follow-ups reuse the last words."""
    caller = caller_role(roles)
    scope = caller if caller and caller != "peer" else _role(roles, args.scope)
    if not scope:
        return
    raw = sys.stdin.read()
    prompt = raw
    hook: dict = {}
    if args.hook_json:
        try:
            prompt = json.loads(raw or "{}").get("prompt", "")
        except (json.JSONDecodeError, AttributeError):
            return
        hook = _hook_input(raw)
    if not isinstance(prompt, str) or store.is_auto_prompt(prompt):
        return
    prompt = redact(prompt)  # nothing below (tagger, cold-tier ssh argv, state file) sees a raw secret
    cfg = config.load()
    max_chars = _topic_budget(cfg, args, hook)
    state_path = topic_state.path_for(args.db, hook)
    st = topic_state.load(state_path)
    got = context_budget.read_usage(args.usage, hook) if args.usage else None
    topic_state.begin(st, hook, got[1] if got else None)
    scopes = _topic_scopes(scope)
    tags = None
    if max_chars > 0 and not store.is_follow_up(prompt):
        tags = _bounded_tags(prompt, cfg["topic_tag_ms"], cfg["topic_tag_remote_ok"])
    info: dict = {}
    text = store.topic(conn, prompt, scopes=scopes, k=cfg["topic_k"], max_chars=max_chars,
                       terms=cfg["topic_terms"], rare_max=cfg["topic_rare_max"],
                       snippet_chars=cfg["topic_snippet_chars"], max_age_days=cfg["topic_max_age_days"],
                       min_rel_pct=cfg["topic_min_rel_pct"], query_tags=tags, prev_terms=st["terms"],
                       prev_tags=st["tags"], exclude_ids=st["ids"], exclude_hashes=st["cold"], info=info,
                       cold=_cold_finder(None if scopes is None else scope, TOPIC_COLD_TIMEOUT)
                       if cfg["topic_cold"] else None)
    # a follow-up keeps the last topic; a fresh prompt replaces it (no topic words: cleared); not analyzed: kept
    topic = None
    if info.get("analyzed") and not info.get("follow"):
        topic = (info.get("terms") or [], info.get("tags") or [])
    topic_state.remember(st, info.get("ids") or [], prompt, topic=topic, cold=info.get("cold") or [])
    topic_state.save(state_path, st)
    if text:
        _out(text)


def link_allowed(caller: Optional[str], src_scope: str, dst_scope: str, rel: str) -> Optional[str]:
    """None when allowed, else why. FloatTerm/owner (caller None) may link anything; nobody else may hide an
    owner memory with 대체함; the controller links across scopes; a session only inside its own scope."""
    if caller is None:
        return None
    if rel == "replaces" and dst_scope == "owner":
        return "오너 기억을 대체함으로 숨기는 건 Floaterm(오너)만 돼"
    if caller == "controller":
        return None
    if src_scope != caller or dst_scope != caller:
        return "세션은 자기 scope(%s) 기억끼리만 연결해" % caller
    return None


def _scope_of(conn, mid) -> Optional[str]:
    r = conn.execute("SELECT scope FROM memories WHERE id=?", (mid,)).fetchone()
    return r["scope"] if r else None


def hide_allowed(conn, caller: Optional[str], old_id: int, new_scope: Optional[str] = None) -> Optional[str]:
    """Hiding a row (supersede / retire / add --supersedes) follows the same rule as `mem link --rel replaces`."""
    if caller is None:
        return None
    old_scope = _scope_of(conn, old_id)
    if old_scope is None:
        return None  # nothing to hide; the store call reports it
    return link_allowed(caller, new_scope or old_scope, old_scope, "replaces")


def retire_source_allowed(conn, caller: Optional[str], channel: Optional[str], source: str) -> Optional[str]:
    """A session may retire a source only when it could hide every live row under it."""
    if caller is None:
        return None
    if store.is_ingest_source(source) and not _owner_allowed(caller, channel):
        return "source %s 은 ingest / 오너 채널 것이라 세션이 못 지워" % source.split(":")[0]
    for r in conn.execute("SELECT DISTINCT scope FROM memories WHERE source=? AND superseded_by IS NULL", (source,)):
        why = link_allowed(caller, r["scope"], r["scope"], "replaces")
        if why:
            return why
    return None


def cmd_link(args, conn, roles):
    rel = store.REL_ALIASES.get(args.rel, "")
    scopes = {}
    for mid in (args.src, args.dst):
        r = conn.execute("SELECT scope FROM memories WHERE id=?", (mid,)).fetchone()
        if not r:
            raise SystemExit("mem link: 기억 #%d 이 없어" % mid)
        scopes[mid] = r["scope"]
    why = link_allowed(caller_role(roles), scopes[args.src], scopes[args.dst], rel)
    if why:
        raise SystemExit("mem link: %s" % why)
    try:
        created = store.link(conn, args.src, args.dst, args.rel)
    except ValueError as e:
        raise SystemExit("mem link: %s" % e)
    _out(json.dumps({"src": args.src, "dst": args.dst, "rel": store.REL_ALIASES[args.rel], "created": created},
                    ensure_ascii=False))


# Proxy decisions (docs/floaterm/PROXY-DECISION.md). The outcome becomes a base tag 대리결정/<outcome>.
PROXY_OUTCOMES = ("확인", "자동", "변경", "만료")
PROXY_SOURCE = "owner-decide:"
_PROXY_ID = re.compile(r"^[A-Za-z0-9_-]{1,40}$")


_EXCERPT_MAX = 100
_UNSAFE_CHARS = re.compile("[\x00-\x1f\x7f-\x9f\u00a0\u061c\u115f\u1160\u180e\u200b-\u200f\u2028-\u202e"
                           "\u2060-\u206f\u2800\u3000\u3164\ufe00-\ufe0f\ufeff\uffa0\ufff9-\ufffb"
                           "\U000e0000-\U000e007f\U000e0100-\U000e01ef]")


def _excerpt(text):
    """First ~100 characters on one line: controls, invisible and bidi characters become spaces."""
    flat = " ".join(_UNSAFE_CHARS.sub(" ", text or "").split())
    return flat if len(flat) <= _EXCERPT_MAX else flat[:_EXCERPT_MAX - 1] + "…"


# Words that say nothing about what a decision is about; they never count as shared.
_RELEVANCE_STOP = frozenset((
    "지금 오너 결정 하자 할까 해야 하면 하는 하고 해서 해줘 해도 우리 그냥 바로 이거 그거 저거 이번 정도 까요 할지 있어 없어"
    " 에서 으로 이유 왜냐 냐면 때문 니까 니깐 거든 같아 같은 그래 근데 그럼 어떻 어떤 무엇 뭐로 대로 하기 했어 한다 된다"
    " the and for this that with should which what when then than from into have has not are was were will would"
    " could can our you your its it's now just let decide decisi owner").split())


def _relevance_terms(text):
    """Words for the cite relevance check: ASCII words (3+ letters, first 6 as a crude stem), Hangul/CJK as bigrams;
    common words (_RELEVANCE_STOP) left out."""
    out = set()
    for term in store._TERM.findall((text or "").lower()):
        if term.isascii():
            if len(term) >= 3 and not term.isdigit():
                out.add(term[:6])
        else:
            out.update(term[i:i + 2] for i in range(len(term) - 1))
    return out - _RELEVANCE_STOP


def _topic_tag_terms(bases):
    """Relevance terms of a memory's topic tags (owner and proxy-decision tags are provenance, not topics)."""
    from . import owner_tag
    out = set()
    for base in bases:
        if base in owner_tag.RESERVED_TAGS or base.startswith("대리결정/"):
            continue
        out |= _relevance_terms(base)
    return out


def cmd_cites(args, conn, roles):
    """Provenance of cited memories: found, superseded, owner tags, proxy outcome, a one-line excerpt (~100 chars)
    and, with --query-stdin, how many words each memory shares with the query (the proxy question + pick), the
    query's size, and how many of its topic tags match the query or --tag-terms (the card category's words)."""
    from . import owner_tag
    from . import tagger as tg
    query = _relevance_terms(sys.stdin.read()[:4000]) if args.query_stdin else set()
    topic = query | _relevance_terms((args.tag_terms or "")[:1000])
    out = []
    for mid in args.ids[:20]:
        r = conn.execute("SELECT id, ts, source, text, tags, superseded_by FROM memories WHERE id=?", (mid,)).fetchone()
        if not r:
            out.append({"id": mid, "found": False})
            continue
        bases = [tg.base_of(t) for t in json.loads(r["tags"])]
        proxy = None
        if (r["source"] or "").startswith(PROXY_SOURCE):
            proxy = next((b.split("/", 1)[1] for b in bases if b.startswith("대리결정/")
                          and b.split("/", 1)[1] in PROXY_OUTCOMES), None)
        out.append({"id": r["id"], "found": True, "superseded": r["superseded_by"] is not None, "ts": r["ts"],
                    "owner": owner_tag.OWNER_TAG in bases, "logic": owner_tag.LOGIC_TAG in bases,
                    "mention": owner_tag.MENTION_TAG in bases, "proxy": proxy, "excerpt": _excerpt(r["text"]),
                    "overlap": len(query & _relevance_terms(r["text"])), "query_terms": len(query),
                    "tag_overlap": len(topic & _topic_tag_terms(bases))})
    _out(json.dumps(out, ensure_ascii=False))


def cmd_decide_record(args, conn, roles):
    """stdin {id, outcome, text, cites}: one decision row (FloatTerm only, owner token), linked to each cite."""
    if caller_role(roles) is not None or not owner_token_ok():
        raise SystemExit("mem decide-record: FloatTerm only")
    try:
        item = json.loads(sys.stdin.read() or "{}")
        pid, outcome, text = item["id"], item["outcome"], item["text"]
        cites = [int(c) for c in item.get("cites") or []][:20]
    except (ValueError, KeyError, TypeError):
        raise SystemExit("mem decide-record: bad input")
    if not isinstance(pid, str) or not _PROXY_ID.match(pid) or outcome not in PROXY_OUTCOMES \
            or not isinstance(text, str) or not text.strip():
        raise SystemExit("mem decide-record: bad input")
    # 변경 (owner changed it, also after it ran) replaces this decision's earlier row (e.g. 자동).
    res = store.add(conn, scope="controller", source=PROXY_SOURCE + pid, text=text[:2000], kind="decision",
                    base_tags=["대리결정/" + outcome], replace_source=outcome == "변경")
    links = 0
    for cite in cites:
        if cite == res.id or not conn.execute("SELECT 1 FROM memories WHERE id=?", (cite,)).fetchone():
            continue
        store.link(conn, res.id, cite, "follows")
        links += 1
    _out(json.dumps({"id": res.id, "created": res.created, "links": links}))


def cmd_expand(args, conn, roles):
    text = store.expand(conn, args.id, depth=args.depth, max_chars=args.max_chars)
    if text.startswith("기억 #") and text.endswith("없음"):
        cold = tier.cold_call(["expand", str(args.id), "--depth", str(args.depth), "--max-chars", str(args.max_chars)])
        if cold is not None and cold.strip():
            text = "[cold] " + cold.strip()
        elif cold is None:
            text += " (cold 계층 not connected — 옛 기억 unavailable)"
    _out(text)


def cmd_dream(args, conn, roles):
    from . import dream
    if args.action:
        from .cli_dream import cmd_dream_session
        return cmd_dream_session(args, conn, roles)
    if not args.scope:
        raise SystemExit("mem dream: prepare | apply | pending, or --scope for the API dream")
    if not config.load()["dream_api"]:
        raise SystemExit("mem dream: API 꿈은 꺼져 있어 (dream_api=0). 세션 꿈은 mem dream prepare / apply")
    caller = caller_role(roles)
    scope = _role(roles, args.scope)
    if caller not in (None, "controller") and scope != caller:
        raise SystemExit("mem dream: a session dreams only its own scope")
    if scope not in roles.by_key or scope in ("owner", "peer"):
        raise SystemExit("mem dream: unknown scope %r (known session roles only)" % scope)
    _dream_status("꿈꾸는중... (%s%s%s)" % (scope, " · " + args.topic if args.topic else "", "" if args.apply else " · dry-run"))
    cfg = config.load()
    cap, total = cfg["dream_scope_daily_cents"] / 100.0, cfg["dream_daily_cents"] / 100.0
    if args.topic:
        out = dream.topic_dream(conn, args.topic, scope=scope, scopes=_topic_scopes(scope), apply=args.apply,
                                daily_cap=cap, total_cap=total,
                                can_link=lambda s, d, rel: link_allowed(caller, s, d, rel) is None)
    else:
        out = dream.run(conn, scope, apply=args.apply, batch=args.batch, daily_cap=cap, total_cap=total)
    merged = len(out.get("merge", [])) if not args.topic else (1 if out.get("ok") else 0)
    tokens = (out.get("input_tokens") or 0) + (out.get("output_tokens") or 0)
    _dream_status("꿈 끝: 합침 %d·지움 %d·토큰 %d ($%.4f)%s" % (merged, len(out.get("drop", [])), tokens,
                                                          out.get("cost_usd") or 0, "" if args.apply else " · dry-run"))
    _out(json.dumps(out, ensure_ascii=False, indent=1))


DREAM_LOG = "~/Library/Application Support/FloatTerm/mem/dream.log"
FLOATTERM_DB = "~/Library/Application Support/FloatTerm/mem/mem.db"


def _dream_status(line: str) -> None:
    """「꿈꾸는중...」/「꿈 끝: …」 on stderr (terminal, launchd log) and one line in dream.log."""
    sys.stderr.write(line + "\n")
    try:
        path = _test_override("MEM_DREAM_LOG", DREAM_LOG)
        with open(path, "a", encoding="utf-8") as f:
            f.write("%s %s\n" % (store._now_iso(), line))
    except OSError:
        pass


def cmd_tier(args, conn, roles):
    if caller_role(roles) not in (None, "controller"):
        raise SystemExit("mem tier: Floaterm or the controller pane only")
    days = args.days or config.load()["hot_days"]
    if args.action == "import":  # cold side
        _out(json.dumps(tier.import_file(conn, args.out), ensure_ascii=False))
    elif args.action == "digest":
        _out(json.dumps(tier.digest(conn, days), ensure_ascii=False))
    elif args.action == "sync":
        _out(json.dumps(tier.sync_superseded(conn, args.out), ensure_ascii=False))
    elif args.action == "check":
        _out(json.dumps(tier.check_ids(conn, args.out), ensure_ascii=False))
    elif args.action == "backup-diff":
        _out(json.dumps(tier.backup_missing(conn, args.out), ensure_ascii=False))
    elif args.action == "plan":
        _out(json.dumps(tier.plan(conn, days), ensure_ascii=False))
    elif args.action == "export":
        _out(json.dumps(tier.export(conn, days, args.out), ensure_ascii=False))
    elif args.action == "push":
        _out(json.dumps(tier.push(conn, days, args.out), ensure_ascii=False))
    elif args.action == "verify":
        _out(json.dumps(tier.verify(conn, days), ensure_ascii=False))
    elif args.action == "prune":
        if not args.yes:
            raise SystemExit("mem tier prune: removes verified cold rows from hot; needs --yes (owner approval)")
        _out(json.dumps(tier.prune(conn, days), ensure_ascii=False))


# Dream tuning keys any caller may change. Keys that spend money (dream_api,
# dream_daily_cents, dream_scope_daily_cents) and every non-dream key keep the owner token.
TOKENLESS_CONFIG_KEYS = frozenset((
    "dream_auto", "dream_subagent", "dream_packet_rows", "dream_packet_chars", "dream_stamina_rows",
    "dream_stamina_packets", "dream_max_load", "dream_every_min", "dream_idle_min", "dream_min_new"))


def cmd_config(args, conn, roles):
    """Reading is open. TOKENLESS_CONFIG_KEYS change without the owner token; the rest
    (cost caps, API path, recall window, tiers) are for FloatTerm / the owner only."""
    updates = {}
    if args.recall_k is not None:
        updates["recall_k"] = args.recall_k
    if args.bundle_window is not None:
        updates["bundle_window_sec"] = args.bundle_window
    if args.tree_max_entries is not None:
        updates["tree_max_entries"] = args.tree_max_entries
    for key in ("recall_max_age_days", "hot_days", "dream_idle_min", "dream_min_new", "dream_scope_daily_cents",
                "dream_auto", "dream_daily_cents", "dream_subagent", "dream_every_min", "dream_packet_chars",
                "dream_api", "dream_packet_rows", "dream_stamina_rows", "dream_stamina_packets", "dream_max_load",
                "context_total_pct", "topic_max_chars", "topic_share_pct", "topic_k", "topic_snippet_chars",
                "topic_terms", "topic_rare_max", "topic_min_rel_pct", "topic_max_age_days", "topic_tag_ms",
                "topic_cold"):
        if getattr(args, key) is not None:
            updates[key] = getattr(args, key)
    if args.topic_tag_remote_ok is not None:
        updates["topic_tag_remote_ok"] = [h.strip() for h in args.topic_tag_remote_ok.split(",") if h.strip()]
    guarded = [k for k in updates if k not in TOKENLESS_CONFIG_KEYS]
    if guarded and not (caller_role(roles) is None and owner_token_ok()):
        raise SystemExit("mem config: %s 바꾸기는 Floaterm(오너 토큰)만 돼. 꿈 조정 키는 토큰 없이 돼. 읽기는 mem config 로"
                         % ", ".join(guarded))
    try:
        cfg = config.save(updates) if updates else config.load()
    except ValueError as exc:
        raise SystemExit("mem config: %s" % exc)
    _out(json.dumps(cfg))


def cmd_supersede(args, conn, roles):
    why = hide_allowed(conn, caller_role(roles), args.old, _scope_of(conn, args.new))
    if why:
        raise SystemExit("mem supersede: %s" % why)
    store.supersede(conn, args.old, args.new)
    _out(json.dumps({"old": args.old, "superseded_by": args.new}))


def cmd_ingest(args, conn, roles):
    if caller_role(roles) is not None or not owner_token_ok():
        raise SystemExit("mem ingest writes owner memories: run it from Floaterm (owner token), not a session")
    counts = ingest.run(conn, _tagger(args))
    total = {r["scope"]: r["n"] for r in conn.execute(
        "SELECT scope, count(*) n FROM memories WHERE superseded_by IS NULL GROUP BY scope")}
    _out(json.dumps({"inserted": counts, "live_by_scope": total}, ensure_ascii=False))


def cmd_bundle(args, conn, roles):
    """Turn a transcript JSONL or a pasted screen into bundle memories (backfill path)."""
    caller = caller_role(roles)
    if args.source and (store.is_reserved_source(args.source) or store.is_ingest_source(args.source)):
        # Bundles are session rows: never under a trusted (owner / ingest / proxy-decision) or dream source.
        raise SystemExit("mem bundle: source prefix %s is not for bundles" % args.source.split(":")[0])
    speaker, user = _transcript_roles(roles, caller, args.speaker or "controller")
    scope = caller or _role(roles, args.scope) or speaker
    if scope == "owner":
        raise SystemExit("mem: bundles are stored under a session role, not owner")
    with open(args.file, encoding="utf-8") as f:
        raw = f.read()
    if args.format == "transcript":
        entries = [json.loads(line) for line in raw.splitlines() if line.strip().startswith("{")]
        events = transcript_events(entries, speaker, user_role=user)
    else:
        events = parse_screen(raw, speaker, user_role=user)
    bundles = bundle_all(events, args.window or float(config.load()["bundle_window_sec"]))
    if args.dry_run:
        for b in bundles:
            _out(b.render(roles.label) + "\n---")
        return
    tagger = _tagger(args)
    source = args.source or "bundle:%s" % os.path.basename(args.file)
    for i, b in enumerate(bundles):
        owner_text = "\n".join(e.text for e in b.owner_events)
        items = [ingest.Item(scope=scope, source="%s#%d" % (source, i),
                             text=b.render(roles.label), kind=store.classify(owner_text),
                             project=roles.infer_project(owner_text), replace_source=True)]
        ingest.write_items(conn, items, tagger)
    _out(json.dumps({"bundles": len(bundles)}))


def _key_role(roles, key):
    """Bundle keys look like 'pane:<role>:<paneID>' or 'tg'; the role is the scope."""
    parts = key.split(":")
    if parts[0] == "tg":
        return "owner"
    return _role(roles, parts[1]) if len(parts) > 1 else "owner"


def cmd_feed(args, conn, roles):
    text = args.text if args.text != "-" else sys.stdin.read()
    caller = caller_role(roles)
    _check_key(caller, args.key)
    speaker = _role(roles, args.speaker) or "peer"
    if caller and speaker != caller:
        speaker = caller  # a session can only speak as itself
    if speaker == "owner" and not _owner_allowed(caller, args.channel):
        speaker = "peer"
    live.feed(conn, args.key, speaker, text, args.ts, args.channel or "", args.ref or "")
    _out(json.dumps({"queued": True, "speaker": speaker}))


def cmd_flush(args, conn, roles):
    window = args.window or float(config.load()["bundle_window_sec"])
    stored = live.flush(conn, scope_of=lambda k: _key_role(roles, k), label=roles.label,
                        infer_project=roles.infer_project, complete=_tagger(args), now=args.now,
                        window=window, key=args.key)
    _out(json.dumps({"stored": stored}))


def _transcript_roles(roles, caller, speaker_arg, channel="owner-pane"):
    """(assistant role, user-side role). Inside a pane the assistant is that pane and the
    user side is an unknown counterpart, never the owner."""
    if caller:
        return caller, "peer"
    assistant = _role(roles, speaker_arg) or "peer"
    if assistant == "owner":
        raise SystemExit("mem: the assistant side cannot be the owner")
    return assistant, "owner" if _owner_allowed(None, channel) else "peer"


def cmd_feed_transcript(args, conn, roles):
    caller = caller_role(roles)
    _check_key(caller, args.key)
    if args.key == "tg" or args.key.startswith("owner"):
        raise SystemExit("mem: owner keys are not for transcripts")
    assistant, user = _transcript_roles(roles, caller, args.speaker)
    if args.client == "codex":
        speaker = args.prompt_speaker or EXEC_JOB_UNKNOWN
        if not live.is_exec_job_speaker(speaker):
            raise SystemExit("mem: --prompt-speaker must be exec-job:<caller>")
        n = live.feed_transcript(conn, args.key, args.file, assistant, final=args.final, client="codex",
                                 prompt_speaker=speaker)
        _out(json.dumps({"events": n, "assistant": assistant, "user": speaker}))
        return
    n = live.feed_transcript(conn, args.key, args.file, assistant, final=args.final, user_role=user)
    _out(json.dumps({"events": n, "assistant": assistant, "user": user}))


def cmd_retire(args, conn, roles):
    caller = caller_role(roles)
    if args.source:
        why = retire_source_allowed(conn, caller, getattr(args, "channel", None), args.source)
        if why:
            raise SystemExit("mem retire: %s" % why)
        cur = conn.execute("UPDATE memories SET superseded_by=? WHERE source=? AND superseded_by IS NULL",
                           (ingest.REMOVED, args.source))
        conn.commit()
        _out(json.dumps({"retired_source": args.source, "rows": cur.rowcount}))
        return
    if args.id is None:
        raise SystemExit("mem retire: give an id or --source")
    why = hide_allowed(conn, caller, args.id)
    if why:
        raise SystemExit("mem retire: %s" % why)
    store.supersede(conn, args.id, ingest.REMOVED)
    _out(json.dumps({"retired": args.id}))


def _pane_scope(pid: str) -> str:
    try:
        with open(os.path.join(panes_dir(), pid), encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


NOTE_FALLBACK_SCOPE = "unknown"


def _note_to_memory(conn, roles):
    def add(note: dict) -> int:
        slot, owner = note["slot"], note["owner"]
        # Role stored on the note row (set_note), else the pane file FloatTerm wrote; never parsed from
        # memory text/sources, never 'owner', unknown roles go to a fixed non-owner scope.
        cand = note.get("scope") or (_pane_scope(owner) if slot == "task" else owner)
        scope = cand if cand in roles.by_key and cand not in ("owner", "peer") else NOTE_FALLBACK_SCOPE
        text = "[메모 이관 — %s %s] %s: %s%s" % (slot, note["updated_at"][:16], note["key"], note["value"],
                                              " (출처 %s)" % note["source"] if note.get("source") else "")
        res = store.add(conn, scope=scope, source="note:%s:%s:%s" % (slot, owner, note["key"]), text=text,
                        ts=note["updated_at"])
        return res.id
    return add


def cmd_note(args, conn, roles):
    """Floaterm note_* tools and the SessionStart hook. Values arrive as JSON on stdin only.

    Inside a pane (a Claude session's shell or hook) the caller only reaches its own
    pane's task notes and its own role's carry notes, whatever the arguments say;
    list-all is for the controller pane. Outside a pane only FloatTerm (owner token)
    may name a pane and scope. Same-user processes can open mem.db directly, so this
    keeps sessions in their lane rather than authenticating them; the MCP tools are
    gated by FloatPeerAuth.
    """
    own = os.environ.get("FLOATTERM_PANE_ID", "")
    if own:
        if not _PANE_ID.match(own):
            raise SystemExit("mem note: bad FLOATTERM_PANE_ID")
        pane, scope = own, _pane_scope(own)
        if args.action == "list-all" and scope != "controller":
            _out(json.dumps({"ok": False, "error": "list-all 은 컨트롤러 패널만 돼"}, ensure_ascii=False))
            return
    else:
        # No pane id: only FloatTerm itself (its owner token) names a pane and scope.
        if not owner_token_ok():
            _out(json.dumps({"ok": False, "error": "mem note 은 Floaterm 이나 패널 안에서만 돼"}, ensure_ascii=False))
            return
        pane = args.pane or ""
        if pane and not _PANE_ID.match(pane):
            raise SystemExit("mem note: bad --pane")
        scope = _role(roles, args.scope) or ""
    if args.action == "archive":
        if own and scope != "controller":
            _out(json.dumps({"ok": False, "error": "archive 는 컨트롤러 패널이나 Floaterm 만 돼"}, ensure_ascii=False))
            return
        moved = notes_mod.archive_stale(conn, add_memory=_note_to_memory(conn, roles), hours=args.hours,
                                        slot=args.slot, dry_run=args.dry_run)
        _out(json.dumps({"ok": True, "dry_run": args.dry_run, "moved": moved}, ensure_ascii=False))
        return
    if args.action == "render":
        if pane:  # stale task notes of this pane move into memories before the short render
            notes_mod.archive_stale(conn, add_memory=_note_to_memory(conn, roles), owner=pane)
        text = notes_mod.render(conn, pane_id=pane, scope=scope, label=roles.label(scope) if scope else "")
        if text:
            _out("\n" + text)
        return
    if args.action == "list-all":
        _out(json.dumps({"ok": True, "notes": notes_mod.list_all(conn)}, ensure_ascii=False))
        return
    if args.action == "list":
        found = {slot: notes_mod.list_notes(conn, slot=slot, owner=owner)
                 for slot, owner in (("task", pane), ("carry", scope)) if owner}
        _out(json.dumps({"ok": True, "scope": scope, **found}, ensure_ascii=False))
        return
    try:
        req = json.loads(sys.stdin.read() or "{}")
        if args.action == "set":
            result = notes_mod.set_note(conn, slot=req.get("slot", ""), pane_id=pane, scope=scope,
                                        key=req.get("key", ""), value=req.get("value", ""), source=req.get("source"),
                                        session_id=req.get("session_id"), secrets=req.get("secrets") or [])
        else:
            result = "deleted" if notes_mod.delete_note(conn, slot=req.get("slot", ""), pane_id=pane, scope=scope,
                                                        key=req.get("key", "")) else "missing"
    except (notes_mod.NoteError, json.JSONDecodeError) as e:
        _out(json.dumps({"ok": False, "error": str(e)}, ensure_ascii=False))
        return
    _out(json.dumps({"ok": True, "result": result, "scope": scope}, ensure_ascii=False))


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="mem", description="Shared long-term memory for Claude sessions (Floaterm).")
    p.add_argument("--db", default=store.DEFAULT_DB)
    p.add_argument("--no-tag", action="store_true", help="skip the tag model")
    sub = p.add_subparsers(dest="cmd", required=True)

    a = sub.add_parser("add")
    a.add_argument("--scope", required=True)
    a.add_argument("--source", required=True)
    a.add_argument("--kind", choices=store.KINDS)
    a.add_argument("--project")
    a.add_argument("--from", dest="from_role")
    a.add_argument("--to", dest="to_role")
    a.add_argument("--supersedes", type=int)
    a.add_argument("--channel", help="owner identity only on: " + ", ".join(sorted(OWNER_CHANNELS)))
    a.add_argument("--replace-source", action="store_true", help="new text for this source supersedes the old one")
    a.add_argument("text", help="memory text, or - for stdin")

    sub.add_parser("add-many", help="JSON lines on stdin (Floaterm batches)")

    s = sub.add_parser("search")
    s.add_argument("query", nargs="?", default="")
    s.add_argument("--scope")
    s.add_argument("--from", dest="from_role")
    s.add_argument("--to", dest="to_role")
    s.add_argument("--kind", choices=store.KINDS)
    s.add_argument("--k", type=int, default=20)
    s.add_argument("--all", action="store_true", help="include superseded rows")
    s.add_argument("--json", action="store_true")
    s.add_argument("--hot-only", action="store_true", help="do not ask the cold tier")

    r = sub.add_parser("recall")
    r.add_argument("--scope")
    r.add_argument("--preset")
    r.add_argument("--session")
    r.add_argument("--cwd")
    r.add_argument("--query", default="")
    r.add_argument("--k", type=int, help="default: config recall_k (owner setting)")
    r.add_argument("--order", choices=store.ORDERS, default="recent",
                   help="recent: tag overlap weighted by age (default); relevance: relevance first; newest: newest first")
    r.add_argument("--max-age", type=float, help="days to look back (default: config recall_max_age_days)")

    tp = sub.add_parser("topic", help="UserPromptSubmit: memories on the prompt's words, most relevant first")
    tp.add_argument("--scope")
    tp.add_argument("--hook-json", action="store_true", help="stdin is the hook JSON ({prompt})")
    tp.add_argument("--max-chars", type=int, help="default: %d, or by --usage: up to config topic_max_chars while the "
                                                  "session has room" % store.TOPIC_MAX_CHARS)
    tp.add_argument("--usage", help="the pane's status line JSON: sizes topic memory by config context_total_pct")

    ln = sub.add_parser("link", help="connect two memories: 이어짐(follows) | 대체함(replaces: src is newer)")
    ln.add_argument("src", type=int)
    ln.add_argument("dst", type=int)
    ln.add_argument("--rel", default="follows", choices=sorted(store.REL_ALIASES))

    ci = sub.add_parser("cites", help="provenance of memory ids (JSON, 100-char excerpt): proxy-decision cite check")
    ci.add_argument("ids", type=int, nargs="+")
    ci.add_argument("--query-stdin", action="store_true", help="count words each memory shares with stdin")
    ci.add_argument("--tag-terms", help="words a memory's topic tags may match besides the query (card category)")
    sub.add_parser("decide-record", help="FloatTerm: store a resolved proxy decision (JSON on stdin)")

    ex = sub.add_parser("expand", help="a memory in full plus its linked memories")
    ex.add_argument("id", type=int)
    ex.add_argument("--depth", type=int, default=1)
    ex.add_argument("--max-chars", type=int, default=8000)

    dr = sub.add_parser("dream", help="prepare | apply (stdin JSON) | pending | runs: a session's own subagent tidies its "
                                      "scope; no action + --scope: old API dream (dream_api, dry run unless --apply)")
    dr.add_argument("action", nargs="?", choices=["prepare", "apply", "pending", "runs", "retry",
                                                         "unhide-lossy", "full"])
    dr.add_argument("full_action", nargs="?", choices=["plan", "prepare", "apply", "status", "verify"])
    dr.add_argument("--run", type=int, help="full status/verify: full-dream run number")
    dr.add_argument("--scope", help="default in a pane: the pane's own role")
    dr.add_argument("--json", action="store_true", help="apply: full result as JSON")
    dr.add_argument("--packet", type=int, help="apply: read the agent's reply-<packet>.json from dream-packets/; "
                                               "retry: set a bad reply aside so the agent can answer again")
    dr.add_argument("--out", nargs="?", const="", help="prepare: write the packet to a 0600 file under the mem "
                                                       "state dir (dream-packets/) and print only its path + id")
    dr.add_argument("--apply", action="store_true")
    dr.add_argument("--dry-run", action="store_true", help="unhide-lossy: count only, change nothing")
    dr.add_argument("--batch", type=int, default=15)
    dr.add_argument("--topic", help="one keyword -> one 전제+타임라인 memory")

    ti = sub.add_parser("tier", help="hot/cold tiers: plan | export | push | verify | prune --yes")
    ti.add_argument("action", choices=["plan", "export", "push", "verify", "prune", "import", "digest", "check", "sync",
                                       "backup-diff"])
    ti.add_argument("--days", type=int, help="default: config hot_days")
    ti.add_argument("--out", help="export file (default: scratch next to the db)")
    ti.add_argument("--yes", action="store_true")
    r.add_argument("--budget", type=int, help="tokens (default: %d, or the room --usage leaves)" % store.RECALL_TOKEN_BUDGET)
    r.add_argument("--usage", help="the pane's status line JSON: recall fills only up to config context_total_pct "
                                   "of the context window (hook JSON on stdin: session_id, source)")

    su = sub.add_parser("supersede")
    su.add_argument("old", type=int)
    su.add_argument("new", type=int)

    sub.add_parser("ingest")
    sub.add_parser("init", help="create an empty memory database (schema only) and print its path")

    cf = sub.add_parser("config", help="owner settings: recall count and bundle window")
    cf.add_argument("--recall-k", type=int)
    cf.add_argument("--bundle-window", type=int, help="seconds")
    cf.add_argument("--tree-max-entries", type=int, help="lines of the recent tag tree in recall")
    cf.add_argument("--recall-max-age-days", type=int)
    cf.add_argument("--hot-days", type=int)
    cf.add_argument("--dream-idle-min", type=int)
    cf.add_argument("--dream-min-new", type=int)
    cf.add_argument("--dream-scope-daily-cents", type=int)
    cf.add_argument("--dream-auto", type=int, help="1 on, 0 pauses the idle dream trigger")
    cf.add_argument("--dream-daily-cents", type=int, help="all scopes together, per day")
    cf.add_argument("--dream-subagent", type=int, help="1 on, 0 off: FloatTerm asks idle panes to dream (Haiku subagent)")
    cf.add_argument("--dream-every-min", type=int, help="at most one dream line per pane this often")
    cf.add_argument("--dream-packet-chars", type=int, help="size cap of one dream work packet")
    cf.add_argument("--dream-packet-rows", type=int, help="rows of one topic per dream work packet")
    cf.add_argument("--dream-api", type=int, help="1 re-enables the old API-key dream")
    cf.add_argument("--dream-stamina-rows", type=int, help="undreamed rows that make a pane sleep a full run")
    cf.add_argument("--dream-stamina-packets", type=int, help="packets in one dream run (full sleep or nap)")
    cf.add_argument("--dream-max-load", type=int, help="no dream run while the 5-minute load is at/above this "
                                                       "(0: CPU cores x 0.8)")
    cf.add_argument("--context-total-pct", type=int, help="memory stops once the session's context use reaches this "
                                                          "%% of its window (0: fixed limits)")
    cf.add_argument("--topic-max-chars", type=int, help="per-prompt memory ceiling while the session has room")
    cf.add_argument("--topic-share-pct", type=int, help="per-prompt memory at the start: this %% of the context line")
    cf.add_argument("--topic-k", type=int, help="rows per prompt at most")
    cf.add_argument("--topic-snippet-chars", type=int, help="characters shown per row")
    cf.add_argument("--topic-terms", type=int, help="prompt words searched (rarest first)")
    cf.add_argument("--topic-rare-max", type=int, help="a word in more live rows never counts")
    cf.add_argument("--topic-min-rel-pct", type=int, help="rows under this %% of the best row's relevance stay out")
    cf.add_argument("--topic-max-age-days", type=int, help="older rows only fill in when recent ones are few")
    cf.add_argument("--topic-tag-ms", type=int, help="time for the tag model per prompt (0: words only)")
    cf.add_argument("--topic-cold", type=int, help="1: ask the cold tier when hot rows are few")
    cf.add_argument("--topic-tag-remote-ok", dest="topic_tag_remote_ok",
                    help="comma-separated https tag hosts the prompt may be sent to ('' clears; loopback always ok)")

    b = sub.add_parser("bundle")
    b.add_argument("file")
    b.add_argument("--format", choices=("transcript", "screen"), default="screen")
    b.add_argument("--speaker", default="controller", help="role of the assistant side")
    b.add_argument("--scope")
    b.add_argument("--source", help="default: bundle:<file name>")
    b.add_argument("--window", type=float, help="default: config bundle_window_sec")
    b.add_argument("--dry-run", action="store_true")
    fd = sub.add_parser("feed", help="queue a live event (Floaterm)")
    fd.add_argument("--key", required=True, help="bundle key, e.g. pane:appa:<paneID> or tg")
    fd.add_argument("--speaker", required=True)
    fd.add_argument("--ts", type=float)
    fd.add_argument("--channel", help="owner speech only on: " + ", ".join(sorted(OWNER_CHANNELS)))
    fd.add_argument("--ref")
    fd.add_argument("text")

    fl = sub.add_parser("flush", help="store bundles whose 3-minute timer ran out")
    fl.add_argument("--key")
    fl.add_argument("--now", type=float)
    fl.add_argument("--window", type=float, help="default: config bundle_window_sec")

    ft = sub.add_parser("feed-transcript", help="queue new owner text + final replies from a transcript")
    ft.add_argument("--key", required=True)
    ft.add_argument("--speaker", required=True, help="role of the session")
    ft.add_argument("--final", action="store_true", help="turn is finished (Stop hook): include the last turn")
    ft.add_argument("--client", choices=("claude", "codex"), default="claude")
    ft.add_argument("--prompt-speaker", help="codex: the job prompt's real source, exec-job:<caller>")
    ft.add_argument("file")

    nt = sub.add_parser("note", help="session notes (task/carry): set|delete read JSON from stdin")
    nt.add_argument("action", choices=["set", "delete", "list", "list-all", "render", "archive"])
    nt.add_argument("--hours", type=float, default=notes_mod.ARCHIVE_HOURS)
    nt.add_argument("--slot", default="task", choices=list(notes_mod.SLOTS))
    nt.add_argument("--dry-run", action="store_true")
    nt.add_argument("--pane")
    nt.add_argument("--scope")

    sub.add_parser("secret-check", help="peer messenger check 1: JSON {texts, secrets} on stdin -> {ok, blocked, rule}")

    rt = sub.add_parser("retire", help="hide a memory (superseded_by=0)")
    rt.add_argument("id", type=int, nargs="?")
    rt.add_argument("--source")
    return p


def cmd_init(args, conn, roles) -> None:
    """store.connect already created the schema; report where."""
    count = conn.execute("SELECT COUNT(*) FROM memories").fetchone()[0]
    print("%s (%d memories)" % (args.db, count))


def cmd_secret_check(raw: str) -> int:
    """Peer messenger check 1. Reads {"texts": [...], "secrets": [...]} and prints {"ok", "blocked", "rule"}.
    Only the rule id comes out, never the text or where the match sits. Bad input is blocked (fail closed)."""
    from . import peer_check
    try:
        body = json.loads(raw or "{}")
        texts = body.get("texts")
        secrets = body.get("secrets") or []
        if not isinstance(texts, list) or not all(isinstance(t, str) for t in texts) \
                or not isinstance(secrets, list) or not all(isinstance(s, str) for s in secrets):
            raise ValueError("bad shape")
    except (ValueError, AttributeError):
        _out(json.dumps({"ok": False, "blocked": True, "rule": "bad_input"}))
        return 0
    rule = peer_check.check(texts, secrets)
    _out(json.dumps({"ok": True, "blocked": rule is not None, "rule": rule}))
    return 0


def main(argv: Optional[List[str]] = None) -> int:
    logging.basicConfig(level=logging.WARNING, format="mem: %(message)s")
    args = build_parser().parse_args(argv)
    if args.cmd == "dream" and args.action and "MEM_DB" not in os.environ and args.db == store.DEFAULT_DB:
        args.db = os.path.expanduser(FLOATTERM_DB)  # a pane's own `mem dream …` uses FloatTerm's db and packet folder
    if args.cmd == "secret-check":  # never opens the memory database
        return cmd_secret_check(sys.stdin.read())
    roles = roles_mod.load()
    # the per-prompt hook must not sit behind a long write lock: it waits 3 s at most, then gives nothing
    conn = store.connect(args.db, timeout=TOPIC_DB_TIMEOUT if args.cmd == "topic" else 10)
    try:
        {"init": cmd_init, "add": cmd_add, "search": cmd_search, "recall": cmd_recall, "supersede": cmd_supersede,
         "ingest": cmd_ingest, "bundle": cmd_bundle,
         "feed": cmd_feed, "add-many": cmd_add_many, "config": cmd_config, "flush": cmd_flush, "feed-transcript": cmd_feed_transcript, "retire": cmd_retire, "note": cmd_note,
         "topic": cmd_topic, "link": cmd_link, "expand": cmd_expand, "cites": cmd_cites,
         "decide-record": cmd_decide_record, "tier": cmd_tier, "dream": cmd_dream}[args.cmd](args, conn, roles)
    finally:
        conn.close()
    return 0
