"""옛 상태 고치기 (fixing stale state): a loop that labels or hides outdated memories.

A memory that states a temporary condition (「저장 공간 꽉 참」, 「막힘」, 「꺼짐」) goes stale once a newer memory says
it was fixed, but nobody rewrites the old one, so sessions keep repeating it. This module
- `find_pairs`: picks older state-fact rows of one scope (1..14 days old, the window recall/topic read) and pairs each
  with later rows the same session may recall (recall_scopes) whose words for the same subject sit next to a fix word;
- `mark` / `marks_for`: remembers each judged pair (stale_checks) and tells recall/topic which rows are known-stale.
The dream subagent judges the pairs inside the normal dream packet (dream_session); apply hides a short stale row
(superseded_by = the newer row) and only labels a long one, whose other facts stay visible. Nothing is deleted.
"""
import re
from typing import Dict, Iterable, List, Optional

from . import store

STALE_PAIRS = 4             # pairs per dream packet
NEWER_PER_OLD = 2           # newer rows shown per old row
MIN_AGE_DAYS, MAX_AGE_DAYS = 1.0, 14.0
TERMS = 3                   # subject words that tie a newer row to the old fact
RARE_MAX = 6000             # a word in more live rows than this (~1/5 of them) does not pin a topic
HIDE_MAX_CHARS = 400        # a stale row this short is about that fact: hidden; longer rows are labelled only
GUARD_DAYS = 2.0            # topic: a state line this old, with newer lines on the topic, is labelled
WINDOW = 90                 # chars of context on each side of the state words
NEAR = 150                  # key words of one fact sit this close together
CLOSE = 40                  # a fix word this close to them is strong evidence
SCAN_MAX = 150              # old rows looked at per scope per packet

# Temporary conditions (Korean spoken forms + a few English words).
STATE = re.compile(
    r"꽉\s?(차|참|찼|찬)|가득\s?(차|참|찼|찬)|막(힘|혔|힌|혀\s?있|혀서)|안\s?(돼서|됨|된다|붙|열려|열림|뜸)|"
    r"못\s?(붙|씀|열어|올려)|꺼(짐|졌|져\s?있)|멈(춤|췄|춰\s?있)|깨(짐|졌|져\s?있)|고장|"
    r"\b(full|blocked|failing|broken)\b", re.I)
# Words a later row uses when the condition went away. A newer row is shown to the judge only with one of them
# near the key words: a later row that merely repeats the topic is no evidence (and costs packet space).
FIXED = re.compile(r"비웠|비움|비워|정리\s?(끝|했|완료)|해결|고쳤|고침|풀렸|풀림|복구|정상|줄었|줄여|다시\s?(돼|됨|켜|살)|"
                   r"살아났|켰|켜졌|열렸|붙어|붙음|첨부\s?됨|\b(fixed|cleared|resolved|works?|restored)\b", re.I)

SCHEMA = """
CREATE TABLE IF NOT EXISTS stale_checks (
  old_id INTEGER NOT NULL, new_id INTEGER NOT NULL, verdict INTEGER NOT NULL, ts TEXT NOT NULL,
  PRIMARY KEY (old_id, new_id));
"""


def ensure(conn) -> None:
    conn.executescript(SCHEMA)


SPANS_PER_ROW = 3


def state_spans(text: str) -> List[tuple]:
    return [(m.start(), m.end()) for m in STATE.finditer(text or "")][:SPANS_PER_ROW]


def looks_state(text: str) -> bool:
    return bool(STATE.search(text or ""))


def _window(text: str, start: int, end: int, size: int = WINDOW) -> str:
    flat = text or ""
    a, b = max(0, start - size), min(len(flat), end + size)
    return ("…" if a else "") + flat[a:b] + ("…" if b < len(flat) else "")


_CLAUSE_END = re.compile(r"[.!?\n|*:•·]|- ")


def _key_terms(conn, text: str, span, live: set) -> List[str]:
    """Up to TERMS topic words of the clause that carries the state words (its subject: 「ChatGPT 저장 공간이」 꽉 참),
    nearest first; each must be in 2..RARE_MAX live rows. Too few in the clause: the WINDOW chars before it."""
    def words(chunk: str) -> List[str]:
        out = []
        for t in reversed(store._terms(chunk)):  # nearest to the state words first
            st = store._stem(t)
            if st in out or st in store._STOP or t in store._STOP or st.isdigit() or not store._is_topic_word(t) \
                    or looks_state(st):
                continue
            if 2 <= len(store._text_ids(conn, [st]) & live) <= RARE_MAX:
                out.append(st)
            if len(out) >= TERMS:
                break
        return out
    head = text[max(0, span[0] - WINDOW):span[0]]
    ends = list(_CLAUSE_END.finditer(head))
    got = words(head[ends[-1].end():] if ends else head)
    return got if len(got) >= 2 else words(head)


def evidence_scopes(scope: str) -> Optional[List[str]]:
    """Scopes whose rows may answer `scope`'s old fact: exactly what that session may recall (its own + shared scopes);
    None (every scope) only for owner_recipients, the same rule as cli._topic_scopes. Rows outside never enter its
    dream packet and never supersede its rows."""
    scopes = store.recall_scopes(scope)
    return None if "owner" in scopes else scopes


def in_evidence(scope: str, other_scope: str) -> bool:
    allowed = evidence_scopes(scope)
    return allowed is None or other_scope in allowed


def _evidence_where(scope: str) -> tuple:
    return store._live_where(evidence_scopes(scope))


def _checked(conn, old_id: int) -> set:
    return {r[0] for r in conn.execute("SELECT new_id FROM stale_checks WHERE old_id=?", (old_id,))}


def find_pairs(conn, scope: str, *, now: Optional[float] = None, limit: int = STALE_PAIRS) -> List[dict]:
    """[{old, new, old_line, new_line, ...}] for the judge: newest state facts of `scope` first (one fact per row),
    each with up to NEWER_PER_OLD newest later rows holding all its key words close together with a fix word, pairs
    not judged before."""
    ensure(conn)
    old_where, old_params = store._live_where([scope])
    rows = conn.execute("SELECT * FROM memories WHERE %s AND substr(ts, 1, 10) >= ? ORDER BY ts DESC, id DESC"
                        % old_where, old_params + [store._cutoff_date(MAX_AGE_DAYS, now)]).fetchall()
    ev = _evidence_where(scope)
    live: Optional[set] = None
    out, scanned = [], 0
    for r in rows:
        if len(out) >= limit or scanned >= SCAN_MAX:
            break
        spans = state_spans(r["text"])
        if not spans or store.age_days(r["ts"], now) < MIN_AGE_DAYS:
            continue
        scanned += 1
        if live is None:
            live = store._live_ids(conn, *ev)
        for span in spans:
            got = _pairs_for(conn, r, span, live, ev)
            if got:
                out += got[:limit - len(out)]
                break
    return out


def _pairs_for(conn, r, span, live: set, ev: tuple) -> List[dict]:
    text = r["text"] or ""
    terms = _key_terms(conn, text, span, live)
    if len(terms) < 2:  # one shared word drifts to other subjects
        return []
    ids = set.intersection(*(store._text_ids(conn, [t]) & live for t in terms)) - {r["id"]} - _checked(conn, r["id"])
    old_t = store.ts_epoch(r["ts"])
    core = " ".join(text[max(0, span[0] - 30):span[1]].split())  # a later row quoting this line repeats it
    newer = []
    for n in store._rows(conn, ids, *ev):
        body = n["text"] or ""
        if store.ts_epoch(n["ts"]) <= old_t or core in " ".join(body.split()):
            continue
        spot = _fix_spot(body, terms)
        if spot:
            newer.append((n, spot[0], spot[1]))
    # a fix word right next to the key words first (「ChatGPT 저장 공간 정리 끝」), then the newest
    newer.sort(key=lambda x: (x[2] > CLOSE, -store.ts_epoch(x[0]["ts"])))
    return [{"old": r["id"], "new": n["id"], "terms": terms, "old_line": _window(text, *span), "new_line": line,
             "old_ts": r["ts"], "new_ts": n["ts"], "old_scope": r["scope"], "new_scope": n["scope"]}
            for n, line, _ in newer[:NEWER_PER_OLD]]


def _dist(m, i: int) -> int:
    return min(abs(m.start() - i), abs(m.end() - i))


def _fix_spot(text: str, terms: List[str]):
    """(line, distance) for the fix word closest to a spot where every key word sits within NEAR chars of the first
    one and no state word sits closer, or None. In a long bundle the words must talk about the same thing, not sit in
    unrelated paragraphs."""
    low = (text or "").lower()
    head, rest = terms[0], terms[1:]
    best = None
    i = low.find(head)
    while i >= 0:
        a, b = max(0, i - NEAR), i + len(head) + NEAR
        if all(low.find(t, a, b) >= 0 for t in rest):
            # the status word nearest the subject must be a fix: 「저장 공간 정리 끝」 yes, 「저장 공간이 꽉 차서 … 고쳤어」 no
            ds = min((_dist(m, i) for m in STATE.finditer(text, a, b)), default=NEAR * 2)
            for m in FIXED.finditer(text, a, b):
                d = _dist(m, i)
                if d < ds and (best is None or d < best[0]):
                    best = (d, m.start(), m.end(), i)
        i = low.find(head, i + 1)
    if best is None:
        return None
    d, ms, me, i = best
    return _window(text, min(i, ms), max(i + len(head), me), WINDOW // 2), d


def mark(conn, old_id: int, new_id: int, verdict: bool, ts: str, *, update_in_place: bool = False) -> None:
    """Inside dream apply's write (no ensure here: executescript would commit half of it)."""
    if update_in_place:
        conn.execute("INSERT INTO stale_checks(old_id, new_id, verdict, ts) VALUES (?,?,?,?) "
                     "ON CONFLICT(old_id, new_id) DO UPDATE SET verdict=excluded.verdict, ts=excluded.ts",
                     (old_id, new_id, 1 if verdict else 0, ts))
        return
    conn.execute("INSERT OR REPLACE INTO stale_checks(old_id, new_id, verdict, ts) VALUES (?,?,?,?)",
                 (old_id, new_id, 1 if verdict else 0, ts))


def marks_for(conn, ids: Iterable[int]) -> Dict[int, int]:
    """{old id: newest live newer id} for rows a dream judged stale (labels in recall/topic)."""
    ids = sorted(set(ids))
    if not ids or not conn.execute("SELECT 1 FROM sqlite_master WHERE name='stale_checks'").fetchone():
        return {}
    out: Dict[int, int] = {}
    for i in range(0, len(ids), 500):
        chunk = ids[i:i + 500]
        for r in conn.execute(
                "SELECT s.old_id, MAX(s.new_id) FROM stale_checks s JOIN memories m ON m.id = s.new_id "
                "WHERE s.verdict = 1 AND m.superseded_by IS NULL AND s.old_id IN (%s) GROUP BY s.old_id"
                % ",".join("?" * len(chunk)), chunk):
            out[r[0]] = r[1]
    return out


def label(new_id: int) -> str:
    return "(옛 상태일 수 있음 → 더 새 기억 #%d)" % new_id
