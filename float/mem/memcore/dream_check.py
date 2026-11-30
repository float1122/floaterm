"""Checks the dream applies to a subagent merge.

- keywords / missing_keywords: a source row may only be hidden behind a merged memory that still holds every keyword
  that row is found by: ids, URLs, paths, numbers, latin names, 「」 quotes and its tags (merges keep
  keywords; similarity only weighs the context). Without this a merge could lose e.g. an id and a URL.
- premise_error: the premise is a durable fact, not a copy of one timeline line and
  not a transient 「지금 …」 ("right now …") state.
- is_heartbeat: a narrow list of routine rows that may be dropped even though they hold numbers: every clause is a
  monitor restart, an idle pane (「10분째 쉬고 있어」, "idle for 10 minutes") or 「nothing new」 (「감시 다시 켰어, 새 신청
  없었어」). Quoted words, message numbers, 「」, URLs, decisions and commits never match.
- link_error: a link needs a short reason both rows actually talk about (no bare a-b, b-c, c-d chains).
"""
import re
from typing import Iterable, List, Optional

OWNER_MARK = "[오너]"
STOP_TAGS = frozenset({"오너언급", "오너", "컨트롤러", "기타"})  # speaker/counterparty markers, not topics

_URL = re.compile(r"https?://[^\s`'\"<>()\[\]{}「」]+")
_PATH = re.compile(r"(?<![\w/])(?:~|\.{1,2})?/[A-Za-z0-9_.\-]+(?:/[A-Za-z0-9_.\-]*)*")
_LATIN = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.\-]*[A-Za-z][A-Za-z0-9_.\-]*|[A-Za-z][A-Za-z0-9_.\-]+")
_NUM = re.compile(r"\d+")
# Dates and clock times are not search keywords: each timeline line carries its row's own date and time.
_WHEN = re.compile(r"\d{4}-\d{2}-\d{2}(?:[T ]\d{2}(?::\d{2}){0,2}(?:[+-]\d{2}:?\d{2}|Z)?)?"
                   r"|(?<![\d:])\d{1,2}:\d{2}(?::\d{2})?(?![\d:])|(?<![\d/])\d{1,2}/\d{1,2}(?![\d/])")
LATIN_MIN = 3
_QUOTE = re.compile(r"「([^」]{1,60})」")
_TRAIL = ".,:;!?)…"


def _norm(text: str) -> str:
    return " ".join((text or "").split()).lower()


def keywords(text: str, tags: Iterable[str] = ()) -> List[str]:
    """The search keywords of one memory, in order: URLs, paths, latin names/ids/commits, numbers, 「」 quotes, tags."""
    out: List[str] = []
    rest = _WHEN.sub(" ", text or "")
    for rx in (_URL, _PATH):
        for m in rx.findall(rest):
            out.append(m.rstrip(_TRAIL))
        rest = rx.sub(" ", rest)
    out += [w.strip(_TRAIL + "-_") for w in _LATIN.findall(rest) if len(w.strip(_TRAIL + "-_")) >= LATIN_MIN]
    out += _NUM.findall(rest)
    out += [q.strip() for q in _QUOTE.findall(text or "") if q.strip()]
    out += [t for t in tags if t and t not in STOP_TAGS]
    return [k for k in dict.fromkeys(out) if k]


def missing_keywords(src_text: str, merged_text: str, tags: Iterable[str] = (),
                     merged_tags: Iterable[str] = ()) -> List[str]:
    """Keywords of the source that the merged memory lost (tags may survive as the merged row's tags)."""
    hay = _norm(merged_text)
    nums = set(_NUM.findall(merged_text or ""))
    kept_tags = set(merged_tags)
    tag_set = {t for t in tags}
    out = []
    for k in keywords(src_text, tags):
        if k in tag_set and k in kept_tags:
            continue
        if k.isdigit():
            if k not in nums:
                out.append(k)
        elif _norm(k) not in hay:
            out.append(k)
    return out


_SENT = re.compile(r"(?<=[.!?。])\s*|\n+")
_TRANSIENT = re.compile(r"^(?:지금|현재|방금|아직|오늘|이번에|곧|당분간)(?:\s|은|는|도|까지|$)")
_PUNCT = re.compile(r"[\s.,·:;!?()\[\]「」`'\"~-]+")


def _flat(text: str) -> str:
    return _PUNCT.sub("", (text or "").lower())


def premise_error(premise: str, timeline: Iterable[str]) -> Optional[str]:
    """Why the premise is not a durable fact, or None (fixed messages, no echoed text)."""
    p = _flat(premise)
    for what in timeline:
        w = _flat(what)
        if not p or not w:
            continue
        short, long_ = sorted((p, w), key=len)
        if short in long_ and len(short) >= 0.8 * len(long_):
            return "전제가 타임라인 한 줄을 그대로 옮긴 것"
    for sent in _SENT.split(" ".join((premise or "").split())):
        if _TRANSIENT.match(sent.strip()):
            return "전제가 지금·현재 같은 일시 상태"
    return None


# ---- heartbeat rows ------------------------------------------------------------------------------
# Each form must cover a whole clause (sentence, or a part split at 「는데」/comma), so a routine phrase with other
# news in the same clause never matches. Covers pending-watch, idle, monitor-rearm and
# nothing-new rows such as 「10분째 쉬고 있어」, 「30분 만료로 꺼져서 다시 켰어」, 「새로 들어온 알림은 없었어」.
_LABEL = re.compile(r"^\s*\[[^\]]{1,20}\]\s*")
_END = r"[.!]?$"
_HB_RESTART = re.compile(r"^[^.]{0,30}?(감시|모니터|Monitor|워처|watch)[^.]{0,40}?"
                         r"(다시 켰|다시 켜 ?놨|다시 켜 ?뒀|재시작했|다시 띄웠)(어|다|음)?" + _END)
_HB_NOTHING = re.compile(r"^[^.]{0,30}?(새로 |새 )?(들어온 |온 )?(신청|문의|메일|요청|알림|글|건|이벤트|메시지|것|게)"
                         r"[은는이가도]? ?(하나도 |아무것도 )?(없었어|없어|없음|없이 끝났어|없었다|0건이야|0건)" + _END)
_HB_NONE_CAME = re.compile(r"^[^.]{0,30}?(하나도|아무것도|아무 일도) 안 (들어왔|왔)(어|다)" + _END)
_HB_PROMISE = re.compile(r"^[^.]{0,30}(오면|들어오면|생기면|뜨면) 바로[^.]{0,20}" + _END)
_HB_IDLE = re.compile(r"^[^.]{0,30}?(패널|창|세션)[이가은는]? ?\d{1,4}분째 (조용히 )?(쉬고|놀고|대기하고|멈춰) ?"
                      r"있(어|다|음|는데)" + _END)
_HB_EN_IDLE = re.compile(r"^[\w\- ]{0,40}?\b(pane|window|session) (has been|is|was|went) idle for \d{1,4} ?"
                         r"(minutes?|mins?)\.?$", re.I)
_HB_EN_RESTART = re.compile(r"^(i )?(re-?armed|restarted|re-?started)( the)? [\w\- ]{0,30}?\b(monitor|watch|watcher)\b"
                            r"[\w\- ]{0,40}\.?$", re.I)
_HB_EN_NOTHING = re.compile(r"^(no new|nothing new)\b[\w\- ]{0,40}\.?$", re.I)
_HB_ANCHORS = (_HB_RESTART, _HB_NOTHING, _HB_NONE_CAME, _HB_IDLE, _HB_EN_IDLE, _HB_EN_RESTART, _HB_EN_NOTHING)
_HB_FORMS = _HB_ANCHORS + (_HB_PROMISE,)
_HB_CLAUSE = re.compile(r"(?<=[.!?])\s+|\n+|(?<=는데),?\s+|,\s+")
_HB_NEVER = re.compile(r"\[오너\]|\btg ?\d|「|https?://|승인했|반려|결정|정했|바꿨|커밋|배포|고쳤|보냈|오너"
                       r"|\b(commit|deploy|approv|decid|merge|push|ship|fixed|sent)"
                       r"|\b(?=[0-9a-f]*\d)(?=[0-9a-f]*[a-f])[0-9a-f]{7,40}\b", re.I)
HEARTBEAT_MAX_CHARS = 260


def is_heartbeat(text: str) -> bool:
    """True only when every clause is a monitor restart, an idle pane, 「nothing new」 or 「will handle when it comes」
    (at least one of the first three)."""
    body = _LABEL.sub("", text or "").strip()
    if not body or len(body) > HEARTBEAT_MAX_CHARS or _HB_NEVER.search(text or ""):
        return False
    clauses = [c.strip() for c in _HB_CLAUSE.split(body) if c and c.strip()]
    if not clauses or not all(any(rx.match(c) for rx in _HB_FORMS) for c in clauses):
        return False
    return any(rx.match(c) for c in clauses for rx in _HB_ANCHORS)


# ---- links ---------------------------------------------------------------------------------------
GENERIC_LINK_REASONS = frozenset({"이어짐", "연속", "다음", "후속", "같은 주제", "관련", "이어지는 일", "연결"})
LINK_REASON_CHARS = (2, 80)
LINK_OVERLAP_MIN = 0.5


def link_error(reason, a_text: str, b_text: str, overlap) -> Optional[str]:
    """Why a link may not be made, or None. `overlap(text, sources)` is dream_session.overlap."""
    r = " ".join(str(reason or "").split()) if isinstance(reason, str) else ""
    lo, hi = LINK_REASON_CHARS
    if not lo <= len(r) <= hi:
        return "연결 이유 없음"
    if r in GENERIC_LINK_REASONS:
        return "연결 이유가 막연함"
    if overlap(r, [a_text]) < LINK_OVERLAP_MIN and overlap(r, [b_text]) < LINK_OVERLAP_MIN:
        return "연결 이유가 두 기억에 없음"
    return None
