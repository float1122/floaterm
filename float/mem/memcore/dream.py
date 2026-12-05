"""꿈 (dream): when a session rests, tidy its own memories with a small model.

Standalone: this module needs only sqlite3 + a `memories` table with
(id, ts, scope, source, kind, text, tags JSON, superseded_by) and an optional `links(src, dst, rel)` table,
so other SQLite memory DBs (appa, 앱B services) can reuse it through their own Adapter.

Two passes:
- batch (`run`): a capped batch of not-yet-dreamed rows of one scope -> drop (noise) / merge (related rows).
- topic (`topic_dream`): every row naming one keyword -> one memory 「전제 + 타임라인」.
Rows are never physically removed: drop = superseded_by 0 (retired), merge = new row + sources superseded.
A dry run plans and logs cost only. Protected: last day's rows and rows store tagged 오너 / 오너결정논리 from verified
owner words (owner Telegram chat, transcript lines a person typed).
"""
import json
import os
import re
import sqlite3
import time
import urllib.error
import urllib.request
from typing import Callable, Dict, Iterable, List, Optional

MODEL = "claude-haiku-5-5"
KEY_FILE = "~/.config/float-mem/anthropic.key"   # 0600 file with an Anthropic API key (override: MEM_DREAM_KEY_FILE)
FORBIDDEN_KEY_HINT = "do-not-use-for-dream"   # a key path containing this is refused
# Haiku 5.5 per million tokens: input $0.10, output $0.50; prompts over 100k tokens cost 5x,
# so one call's input is kept under MAX_INPUT_TOKENS.
PRICE_IN, PRICE_OUT, LONG_PROMPT_TOKENS, LONG_MULT = 0.10, 0.50, 100_000, 5.0
MAX_INPUT_TOKENS = 90_000
BATCH = 15
ROW_CHARS = 300
MAX_OUT_TOKENS = 4000
DAILY_USD_CAP = 0.50        # per scope (config dream_scope_daily_cents)
TOTAL_DAILY_USD_CAP = 0.50  # all scopes together (config dream_daily_cents)
PROTECT_DAYS = 1.0
MERGE_MAX_CHARS = 700
TOPIC_ROWS = 40
TOPIC_SNIPPET = 260

SCHEMA = """
CREATE TABLE IF NOT EXISTS dreamed (mem_id INTEGER PRIMARY KEY, ts TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS dream_runs (
  id INTEGER PRIMARY KEY, ts TEXT NOT NULL, scope TEXT NOT NULL, model TEXT NOT NULL, rows_seen INTEGER NOT NULL,
  input_tokens INTEGER NOT NULL, output_tokens INTEGER NOT NULL, cost_usd REAL NOT NULL, dry_run INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS dream_log (
  id INTEGER PRIMARY KEY, run_id INTEGER NOT NULL, ts TEXT NOT NULL, scope TEXT NOT NULL,
  action TEXT NOT NULL CHECK (action IN ('drop', 'merge')), src_ids TEXT NOT NULL, result_id INTEGER,
  reason TEXT, applied INTEGER NOT NULL DEFAULT 0);
"""

TIMELINE_FORMAT = """  전제: 지금 유효한 결론 한두 줄
  타임라인:
  - YYYY-MM-DD HH:MM · 누가 · 무엇을(세부) · 출처(tg 번호/세션)"""

PROMPT = """You tidy one AI session's long-term memory. Below are that session's memories (number·date·opening).
Reply with only one JSON: {"drop":[{"id":번호,"reason":"짧게"}],"merge":[{"ids":[번호,...],"text":"합친 기억","reason":"짧게"}]}
- drop: only contentless 잡담, exact duplicates of another memory, and old decisions a later memory overturned. A report with even one number·path·commit·decision·location → drop 禁 (a fact to find later). Unsure → keep it.
- Nothing to merge → merge is an empty list.
- merge: only 2~5 memories sharing the same keyword (same work·same target). Same date but different topic → don't merge. text in 한국어 within %d chars, in this form:
""" + TIMELINE_FORMAT + """
  Date order; keep changed decisions as lines too. Keep numbers·commits·file paths·오너 原文 in 「」 as is.
- Each number in only one of drop or merge.
기억:
"""

TOPIC_PROMPT = """Below are memory fragments where keyword 「%s」 appears (date order, #번호 날짜 scope 출처: 내용).
Tidy them into one topic memory, text in 한국어. Only one JSON: {"premise":"지금 유효한 결론 1~2줄","premise_src":[근거 #번호],"covered":[이 주제 얘기만 있는 조각 #번호],"timeline":[{"what":"원문 표현을 그대로 짧게 옮긴 것","src":[#번호]}]}
- Extract only. Numbers·names·commits·「」 quotes in what·premise: only those actually written in that src fragment. No new numbers by calculation·estimate·interpretation.
- No date or who (auto-attached from fragment numbers).
- Use 「」 only when copying 原文 verbatim. Paraphrased → no 「」. No English words absent from 原文 (OFF etc.) either.
- Keep every point where a decision·fact changed as a timeline line, so it shows when what changed into what.
- premise: concretely how it actually runs live now (formula·numbers·commits). Leave out guesses·「가능성」.
- covered: only fragments with no other topic mixed in. Mixed → leave out.
- A later memory overturns an earlier one → premise = the latest confirmed fact. A line proven wrong: 「(틀림 → #번호)」 in what.
- Leave out 잡담·repeats of the same words. Timeline max 12 lines, date order. 「」 오너 原文 as is.
조각:
"""


# ---- time ------------------------------------------------------------------------

def ts_epoch(ts: Optional[str]) -> float:
    import datetime as _dt
    raw = (ts or "").strip().replace("Z", "+00:00")
    raw = re.sub(r"([+-]\d{2})(\d{2})$", r"\1:\2", raw)
    try:
        d = _dt.datetime.fromisoformat(raw)
    except ValueError:
        return 0.0
    if d.tzinfo is None:
        d = d.replace(tzinfo=_dt.timezone(_dt.timedelta(hours=9)))
    return d.timestamp()


def _now_iso() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S%z")


# ---- adapter: how this module reads/writes one memory DB --------------------------

class Adapter:
    """Default: the FloatTerm memory-engine schema. Other services subclass and override what differs."""

    def __init__(self, conn: sqlite3.Connection):
        self.conn = conn
        conn.row_factory = sqlite3.Row
        conn.executescript(SCHEMA)

    def live_rows(self, scope: str, limit: int) -> list:
        return self.conn.execute(
            "SELECT * FROM memories WHERE scope=? AND superseded_by IS NULL AND id NOT IN (SELECT mem_id FROM dreamed) "
            "ORDER BY id LIMIT ?", (scope, limit)).fetchall()

    def term_rows(self, term: str, scopes: Optional[List[str]]) -> list:
        q = "SELECT * FROM memories WHERE superseded_by IS NULL AND text LIKE ? AND source NOT LIKE 'dream-topic:%'"
        params: list = ["%" + term.replace("%", "") + "%"]
        if scopes:
            q += " AND scope IN (%s)" % ",".join("?" * len(scopes))
            params += list(scopes)
        return self.conn.execute(q, params).fetchall()

    def get(self, mid: int):
        return self.conn.execute("SELECT * FROM memories WHERE id=?", (mid,)).fetchone()

    def add(self, *, scope: str, source: str, text: str, ts: str, tags: List[str], replace_source: bool,
            from_role: Optional[str] = None) -> int:
        from . import store  # FloatTerm: redaction, FTS, tag index, auto links
        return store.add(self.conn, scope=scope, source=source, text=text, ts=ts, base_tags=tags,
                         replace_source=replace_source, from_role=from_role).id

    def retire(self, mid: int) -> None:
        self.conn.execute("UPDATE memories SET superseded_by=0 WHERE id=?", (mid,))

    def supersede(self, old: int, new: int) -> None:
        self.conn.execute("UPDATE memories SET superseded_by=? WHERE id=?", (new, old))

    def link(self, src: int, dst: int, rel: str) -> None:
        self.conn.execute("INSERT OR IGNORE INTO links(src, dst, rel, created_at) VALUES (?,?,?,?)",
                          (src, dst, rel, _now_iso()))


def merged_from_role(rows) -> Optional[str]:
    """Provenance for a row merged from `rows`: any exec-job label wins (a job's words never turn trusted by
    being merged), then any other untrusted source, then the from_role every input shares, else None."""
    from .live import is_exec_job_speaker
    from .store import untrusted_source
    roles = [r["from_role"] if "from_role" in r.keys() else None for r in rows]
    job = next((x for x in roles if is_exec_job_speaker(x)), None)
    if job:
        return job
    other = next((x for x in roles if untrusted_source({"from_role": x})), None)
    if other:
        return other
    return roles[0] if roles and all(x == roles[0] for x in roles) else None


# ---- model ------------------------------------------------------------------------

def _key() -> str:
    path = os.path.expanduser(os.environ.get("MEM_DREAM_KEY_FILE", KEY_FILE))
    if FORBIDDEN_KEY_HINT in path:
        raise SystemExit("dream: voice-test 키는 쓰면 안 돼 (오너 전화 봇 전용)")
    with open(path, encoding="utf-8") as f:
        return f.read().strip()


def call_model(prompt: str) -> dict:
    """Anthropic Messages API -> {"text", "input_tokens", "output_tokens"}."""
    body = json.dumps({"model": MODEL, "max_tokens": MAX_OUT_TOKENS,
                       "thinking": {"type": "disabled"},  # tidy-up needs no reasoning tokens
                       "messages": [{"role": "user", "content": prompt}]}).encode()
    req = urllib.request.Request("https://api.anthropic.com/v1/messages", data=body, method="POST", headers={
        "x-api-key": _key(), "anthropic-version": "2023-06-01", "content-type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            data = json.loads(r.read())
    except urllib.error.HTTPError as e:
        raise SystemExit("dream: API %s %s" % (e.code, e.read()[:200].decode("utf-8", "replace")))
    text = "".join(b.get("text", "") for b in data.get("content", []) if b.get("type") == "text")
    u = data.get("usage", {})
    return {"text": text, "input_tokens": u.get("input_tokens", 0), "output_tokens": u.get("output_tokens", 0),
            "stop_reason": data.get("stop_reason"), "types": [b.get("type") for b in data.get("content", [])]}


def cost_usd(input_tokens: int, output_tokens: int) -> float:
    mult = LONG_MULT if input_tokens > LONG_PROMPT_TOKENS else 1.0
    return round(mult * (input_tokens * PRICE_IN + output_tokens * PRICE_OUT) / 1e6, 6)


def est_tokens(text: str) -> int:
    ascii_n = sum(1 for c in text if ord(c) < 128)
    return ascii_n // 4 + (len(text) - ascii_n)


def _parse(text: str) -> dict:
    m = re.search(r"\{.*\}", text or "", re.S)
    try:
        return json.loads(m.group(0)) if m else {}
    except json.JSONDecodeError:
        return {}


def _fit(lines: List[str], head: str) -> str:
    """Drop the oldest lines until the prompt is under MAX_INPUT_TOKENS (never pay the 5x long-prompt rate)."""
    while lines and est_tokens(head + "\n".join(lines)) > MAX_INPUT_TOKENS:
        lines = lines[1:]
    return head + "\n".join(lines)


# ---- rules ------------------------------------------------------------------------

def _owner_quotes(text: str) -> List[str]:
    return [m.strip() for m in re.findall(r"\[오너\]([^\[]+)", text or "") if m.strip()]


# Protection comes only from verified owner words (security rule): store tags a row 오너 / 오너결정논리 only
# when ingest handed in owner_words from the owner's Telegram chat or a transcript line a person typed; the tagger
# and callers' base_tags cannot set those names. Scope, sender, source, typed 「[오너]」 text and 오너언급 do not
# protect a row, so the owner's decisions and their reasons survive while look-alike text does not.
PROTECTED_TAG_BASES = frozenset({"오너", "오너결정논리"})


def _tag_bases(row) -> set:
    try:
        return {str(t).split("/")[0] for t in json.loads(row["tags"] or "[]")}
    except (ValueError, TypeError):
        return set()


def protected(row, now: Optional[float] = None) -> bool:
    if ((now or time.time()) - ts_epoch(row["ts"])) / 86400 < PROTECT_DAYS:
        return True
    return bool(_tag_bases(row) & PROTECTED_TAG_BASES)


def over_cap(conn, scope: str, scope_cap: float, total_cap: float) -> Optional[str]:
    """Why an applied dream may not run now, or None. Both the scope's and the all-scope daily caps count."""
    if spent_today(conn, scope) >= scope_cap:
        return "오늘 %s 꿈 비용 상한(%.2f USD) 다 씀" % (scope, scope_cap)
    if spent_today(conn) >= total_cap:
        return "오늘 전체 꿈 비용 상한(%.2f USD) 다 씀" % total_cap
    return None


def spent_today(conn, scope: Optional[str] = None) -> float:
    """Applied runs' cost today (all scopes, or one scope)."""
    day = time.strftime("%Y-%m-%d")
    q, params = "SELECT sum(cost_usd) FROM dream_runs WHERE substr(ts,1,10)=? AND dry_run=0", [day]
    if scope:
        q += " AND scope=?"
        params.append(scope)
    r = conn.execute(q, params).fetchone()
    return r[0] or 0.0


def _log_run(conn, scope: str, rows: int, res: dict, apply: bool) -> int:
    cur = conn.execute("INSERT INTO dream_runs(ts, scope, model, rows_seen, input_tokens, output_tokens, cost_usd,"
                       " dry_run) VALUES (?,?,?,?,?,?,?,?)",
                       (_now_iso(), scope, MODEL, rows, res["input_tokens"], res["output_tokens"],
                        cost_usd(res["input_tokens"], res["output_tokens"]), 0 if apply else 1))
    return cur.lastrowid


# ---- batch dream --------------------------------------------------------------------

def pending_count(conn, scope: str, now: Optional[float] = None, limit: int = 2000) -> int:
    """Live rows of `scope` the dream has not seen and may touch (the idle trigger's 「새 기억 N개」)."""
    ad = Adapter(conn)
    return sum(1 for r in ad.live_rows(scope, limit) if not protected(r, now))


def candidates(ad: Adapter, scope: str, batch: int = BATCH, now: Optional[float] = None) -> list:
    rows = [r for r in ad.live_rows(scope, batch * 3) if not protected(r, now)][:batch]
    rows.sort(key=lambda r: (json.loads(r["tags"] or "[]")[:1], r["id"]))  # related rows side by side
    return rows


def plan(ad: Adapter, scope: str, *, complete: Callable[[str], dict] = call_model, batch: int = BATCH,
         now: Optional[float] = None) -> dict:
    rows = candidates(ad, scope, batch, now)
    empty = {"rows": len(rows), "seen_ids": [], "drop": [], "merge": [], "rejected": [], "input_tokens": 0,
             "output_tokens": 0, "cost_usd": 0.0}
    if len(rows) < 2:
        return empty
    by_id: Dict[int, sqlite3.Row] = {r["id"]: r for r in rows}
    lines = ["#%d %s %s" % (r["id"], r["ts"][:10], " ".join(r["text"].split())[:ROW_CHARS]) for r in rows]
    res = complete(_fit(lines, PROMPT % MERGE_MAX_CHARS))
    data = _parse(res["text"])
    used, drop, merge, rejected = set(), [], [], []
    for d in data.get("drop", []) or []:
        i = d.get("id")
        if i in by_id and i not in used and "[오너]" not in by_id[i]["text"]:
            used.add(i)
            drop.append({"id": i, "reason": str(d.get("reason", ""))[:200]})
        else:
            rejected.append({"drop": i, "why": "모르는 번호·중복·오너 원문 포함"})
    for g in data.get("merge", []) or []:
        ids = [i for i in (g.get("ids") or []) if i in by_id]
        text = str(g.get("text", "")).strip()
        if len(ids) < 2 or any(i in used for i in ids) or not text or len(text) > MERGE_MAX_CHARS * 2:
            rejected.append({"merge": g.get("ids"), "why": "번호 부족·겹침·빈 글"})
            continue
        quotes = [q for i in ids for q in _owner_quotes(by_id[i]["text"])]
        if any(q[:40] not in text for q in quotes):
            rejected.append({"merge": ids, "why": "오너 원문이 합친 글에 그대로 없음"})
            continue
        used.update(ids)
        merge.append({"ids": ids, "text": text, "reason": str(g.get("reason", ""))[:200]})
    return {"rows": len(rows), "seen_ids": [r["id"] for r in rows], "drop": drop, "merge": merge,
            "rejected": rejected, "input_tokens": res["input_tokens"], "output_tokens": res["output_tokens"],
            "cost_usd": cost_usd(res["input_tokens"], res["output_tokens"])}


def run(conn, scope: str, *, apply: bool = False, complete: Callable[[str], dict] = call_model,
        batch: int = BATCH, daily_cap: float = DAILY_USD_CAP, now: Optional[float] = None,
        adapter: Optional[Adapter] = None, total_cap: float = TOTAL_DAILY_USD_CAP) -> dict:
    ad = adapter or Adapter(conn)
    over = over_cap(conn, scope, daily_cap, total_cap) if apply else None
    if over:
        return {"ok": False, "error": over}
    p = plan(ad, scope, complete=complete, batch=batch, now=now)
    run_id = _log_run(conn, scope, p["rows"], p, apply)
    stamp = _now_iso()
    for d in p["drop"]:
        conn.execute("INSERT INTO dream_log(run_id, ts, scope, action, src_ids, reason, applied) VALUES (?,?,?,?,?,?,?)",
                     (run_id, stamp, scope, "drop", json.dumps([d["id"]]), d["reason"], 1 if apply else 0))
        if apply:
            ad.retire(d["id"])
    for n, g in enumerate(p["merge"]):
        result = None
        if apply:
            src = [ad.get(i) for i in g["ids"]]
            tags = list(dict.fromkeys(t.split("/")[0] for r in src for t in json.loads(r["tags"] or "[]")))[:8]
            newest = max(src, key=lambda r: ts_epoch(r["ts"]))
            result = ad.add(scope=scope, source="dream:%d:%d" % (run_id, n), text=g["text"], ts=newest["ts"],
                            tags=tags, replace_source=False, from_role=merged_from_role(src))
            for i in g["ids"]:
                ad.supersede(i, result)
                ad.link(result, i, "replaces")
        conn.execute("INSERT INTO dream_log(run_id, ts, scope, action, src_ids, result_id, reason, applied) "
                     "VALUES (?,?,?,?,?,?,?,?)", (run_id, stamp, scope, "merge", json.dumps(g["ids"]), result,
                                                  g["reason"], 1 if apply else 0))
    if apply:
        conn.executemany("INSERT OR IGNORE INTO dreamed(mem_id, ts) VALUES (?,?)", [(i, stamp) for i in p["seen_ids"]])
    conn.commit()
    p.update({"ok": True, "run_id": run_id, "applied": apply})
    return p


# ---- topic dream: one memory per keyword, 큰 전제 + 타임라인 ----------------------------

TOPIC_WINDOWS = 3
OWNER_LINE_CHARS = 140


def _snippet(text: str, term: str, n: int = TOPIC_SNIPPET) -> str:
    """Every place the row names the term (up to 3 windows) plus the owner's own lines in it: the owner's
    correction often sits a few turns after the keyword."""
    flat = " ".join((text or "").split())
    parts, last_end, start = [], -1, 0
    while len(parts) < TOPIC_WINDOWS:
        i = flat.find(term, start)
        if i < 0:
            break
        a = max(0, i - n // 3, last_end)
        b = min(len(flat), a + n)
        if b > a:
            parts.append(flat[a:b])
        last_end, start = b, i + len(term)
    for seg in re.findall(r"\[오너\][^\[]{2,%d}" % OWNER_LINE_CHARS, flat):
        if not any(seg in p for p in parts):
            parts.append(seg.strip())
    return " … ".join(parts) if parts else flat[:n]


SHORT_ROW = 600
CHARS_PER_MENTION = 400
OPENING_CHARS = 200


def mostly_about(text: str, term: str) -> bool:
    """The model's 「covered」 list is checked here: a long bundle that names the term once or twice also holds
    other subjects, so hiding it behind the topic memory would hide those too (follows, not replaces)."""
    text = text or ""
    if term not in text[:OPENING_CHARS]:
        return False  # the row opens with another subject (another product launch, a refund thread …)
    return len(text) <= SHORT_ROW or text.count(term) * CHARS_PER_MENTION >= len(text)


# ---- grounding: every number, latin/commit token and 「quote」 must be in the cited source text --------------
_NUM = re.compile(r"\d[\d,.]*")
_LATIN = re.compile(r"[A-Za-z][A-Za-z0-9_.\-]{2,}")
_QUOTE = re.compile(r"「([^」]{2,})」")
_HANGUL = re.compile(r"[가-힣]{2,}")
HANGUL_COVERAGE = 0.5
INTERPRETED = "(해석)"


def _norm(text: str) -> str:
    t = " ".join((text or "").split()).lower()
    return t.replace("−", "-").replace("–", "-").replace("÷", "/")


def _nums(text: str) -> List[str]:
    return [n.rstrip(".,").replace(",", "") for n in _NUM.findall(text) if n.rstrip(".,")]


_LEAD_DATE = re.compile(r"^\s*(?:\d{4}-\d{2}-\d{2}|\d{1,2}/\d{1,2})(?:\s*\d{1,2}:\d{2})?\s*[·:,-]?\s*")
_ROW_REF = re.compile(r"#(\d+)|\b(\d{4,7})\b")  # 「#123」 or a bare long number that is a cited row id


def _stamp_tokens(stamps: Iterable[str]) -> set:
    """M/D and H:MM of the cited rows' own timestamps: a claim may name when its source happened."""
    out = set()
    for ts in stamps:
        m = re.match(r"\d{4}-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})", ts or "")
        if m:
            out |= {"%d/%d" % (int(m.group(1)), int(m.group(2))), "%d:%s" % (int(m.group(3)), m.group(4)),
                    "%s:%s" % (m.group(3), m.group(4))}
    return out


_DATE_TOKEN = re.compile(r"\b\d{1,2}/\d{1,2}\b|\b\d{1,2}:\d{2}\b")


def check_grounded(claim: str, sources: List[str], row_ids: Iterable[int] = (), stamps: Iterable[str] = ()) -> dict:
    """Which hard facts of `claim` (numbers, latin/commit tokens, quotes) are missing from `sources`, and how many
    of its Korean words the sources contain. ok=False -> the claim states something no source says."""
    src = _norm(" ".join(sources))
    src_nums = set(_nums(src))
    refs = {str(i) for i in row_ids}
    claim_wo_refs = _ROW_REF.sub(lambda m: "" if (m.group(1) or m.group(2)) in refs else m.group(0), claim)
    known = _stamp_tokens(stamps)
    claim_wo_refs = _DATE_TOKEN.sub(lambda m: "" if m.group(0) in known else m.group(0), claim_wo_refs)
    missing = [n for n in _nums(claim_wo_refs) if n not in src_nums]
    missing += [w for w in _LATIN.findall(claim) if w.lower() not in src]
    missing += [q for q in _QUOTE.findall(claim) if _norm(q)[:30] not in src]
    words = [w for w in _HANGUL.findall(claim)]
    covered = sum(1 for w in words if w[:2] in src) / len(words) if words else 1.0
    return {"ok": not missing, "missing": missing, "hangul": round(covered, 2),
            "interpreted": bool(words) and covered < HANGUL_COVERAGE}


def _src_ids(raw) -> List[int]:
    vals = raw if isinstance(raw, list) else re.findall(r"\d+", str(raw or ""))
    out = []
    for v in vals:
        try:
            out.append(int(str(v).lstrip("#")))
        except ValueError:
            continue
    return out


def ground_topic(data: dict, by_id: Dict[int, sqlite3.Row]) -> dict:
    """Keep timeline lines whose cited rows really say their facts; date and speaker come from the row itself."""
    kept, dropped = [], []
    for t in data.get("timeline", []) or []:
        # one stored line: newlines would let a `what` fake carried lines (re-parsed later from the stored text)
        what = _LEAD_DATE.sub("", " ".join(str(t.get("what", "")).split()))  # the date comes from the cited row
        ids = [i for i in _src_ids(t.get("src")) if i in by_id]
        if not what or not ids:
            dropped.append({"what": what, "why": "출처 없음"})
            continue
        chk = check_grounded(what, [by_id[i]["text"] for i in ids], by_id.keys(), [by_id[i]["ts"] for i in ids])
        if not chk["ok"]:
            dropped.append({"what": what, "why": "원문에 없음: %s" % ", ".join(chk["missing"][:5]), "src": ids})
            continue
        first = min((by_id[i] for i in ids), key=lambda r: ts_epoch(r["ts"]))
        kept.append({"at": first["ts"][:16].replace("T", " "), "who": first["scope"],
                     "what": what + (" " + INTERPRETED if chk["interpreted"] else ""), "src": ids,
                     "epoch": ts_epoch(first["ts"])})
    kept.sort(key=lambda x: x["epoch"])
    premise = str(data.get("premise", "")).strip()
    p_ids = [i for i in _src_ids(data.get("premise_src")) if i in by_id] or list(by_id)
    pchk = check_grounded(premise, [by_id[i]["text"] for i in p_ids], by_id.keys(), [by_id[i]["ts"] for i in p_ids])
    if not pchk["ok"] or pchk["interpreted"]:
        premise = "%s %s" % (INTERPRETED, premise) + (" [원문에 없음: %s]" % ", ".join(pchk["missing"][:5])
                                                     if pchk["missing"] else "")
    return {"premise": premise, "premise_src": p_ids, "timeline": kept, "dropped": dropped}


def render_topic(term: str, data: dict) -> str:
    lines = ["[주제: %s] 전제: %s" % (term, str(data.get("premise", "")).strip()), "타임라인:"]
    for t in data.get("timeline", []) or []:
        src = t.get("src", "")
        src = " ".join("#%d" % i for i in src) if isinstance(src, list) else src
        lines.append("- %s · %s · %s · %s" % (t.get("at", ""), t.get("who", ""), t.get("what", ""), src))
    return "\n".join(lines)


def topic_dream(conn, term: str, *, scope: str, scopes: Optional[List[str]] = None, apply: bool = False,
                complete: Callable[[str], dict] = call_model, adapter: Optional[Adapter] = None,
                limit: int = TOPIC_ROWS, daily_cap: float = DAILY_USD_CAP, now: Optional[float] = None,
                total_cap: float = TOTAL_DAILY_USD_CAP,
                can_link: Optional[Callable[[str, str, str], bool]] = None) -> dict:
    ad = adapter or Adapter(conn)
    over = over_cap(conn, scope, daily_cap, total_cap) if apply else None
    if over:
        return {"ok": False, "error": over}
    rows = sorted(ad.term_rows(term, scopes), key=lambda r: ts_epoch(r["ts"]))[-limit:]
    if len(rows) < 2:
        return {"ok": False, "error": "「%s」 기억이 2개 미만" % term}
    lines = ["#%d %s %s %s: %s" % (r["id"], r["ts"][:16].replace("T", " "), r["scope"], (r["source"] or "")[:40],
                                   _snippet(r["text"], term)) for r in rows]
    res = complete(_fit(lines, TOPIC_PROMPT % term))
    data = _parse(res["text"])
    if not data.get("premise"):
        run_id = _log_run(conn, scope, len(rows), res, False)  # the call still cost tokens
        return {"ok": False, "error": "모델 답을 못 읽음", "raw": res["text"][:300], "stop": res.get("stop_reason"),
                "types": res.get("types"), "input_tokens": res["input_tokens"], "output_tokens": res["output_tokens"],
                "run_id": run_id}
    grounded = ground_topic(data, {r["id"]: r for r in rows})
    if not grounded["timeline"]:
        run_id = _log_run(conn, scope, len(rows), res, False)
        return {"ok": False, "error": "근거 있는 타임라인 줄이 없음", "dropped": grounded["dropped"], "run_id": run_id,
                "input_tokens": res["input_tokens"], "output_tokens": res["output_tokens"]}
    text = render_topic(term, grounded)
    run_id = _log_run(conn, scope, len(rows), res, apply)
    result = None
    if apply:
        result = ad.add(scope=scope, source="dream-topic:" + term, text=text, ts=rows[-1]["ts"], tags=[term],
                        replace_source=True, from_role=merged_from_role(rows))
        row_ids = {r["id"] for r in rows}
        covered = {i for i in (data.get("covered") or []) if isinstance(i, int) and i in row_ids}
        allowed = can_link or (lambda src_scope, dst_scope, rel: src_scope == dst_scope)
        for r in rows:
            # 대체함 only for this dream's own scope, never for protected rows; other scopes get 이어짐 at most
            # rows carrying the owner's own lines are never hidden (conservative: a typed 「[오너]」 can only keep a
            # row visible, it grants nothing — protection itself still follows verified provenance)
            replace = (r["id"] in covered and r["scope"] == scope and not protected(r, now)
                       and "[오너]" not in (r["text"] or "")
                       and mostly_about(r["text"], term) and allowed(scope, r["scope"], "replaces"))
            rel = "replaces" if replace else "follows"
            if rel == "follows" and not allowed(scope, r["scope"], "follows"):
                continue
            ad.link(result, r["id"], rel)
    conn.execute("INSERT INTO dream_log(run_id, ts, scope, action, src_ids, result_id, reason, applied) "
                 "VALUES (?,?,?,?,?,?,?,?)", (run_id, _now_iso(), scope, "merge", json.dumps([r["id"] for r in rows]),
                                              result, "topic:" + term, 1 if apply else 0))
    conn.commit()
    return {"ok": True, "term": term, "rows": len(rows), "text": text, "result_id": result,
            "dropped": grounded["dropped"],
            "covered": sorted(i for i in (data.get("covered") or []) if isinstance(i, int)),
            "input_tokens": res["input_tokens"], "output_tokens": res["output_tokens"],
            "cost_usd": cost_usd(res["input_tokens"], res["output_tokens"])}
