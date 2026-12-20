"""The 6 read-only tools. Each validates input, calls DRF through DrfClient, parses JSON
(envelope-agnostic: the guide documents field names, not the JSON wrapper keys), and returns text
with source attribution (출처) and the masked request URL."""
from __future__ import annotations

import datetime
import html
import logging
import re

from .guard import (DOMAINS, InputError, clean_keyword, parse_addendum_no, parse_article, parse_buchik,
                    parse_case_no, parse_date, parse_domain, parse_id, parse_offset)
from .net import BlockedURL, FetchError, MissingKey, mask

log = logging.getLogger("legal_mcp.tools")

SOURCE = "출처: 법제처 국가법령정보센터"
SECTION_CAP = 6000
LIST_DISPLAY = 20
VERSIONS_DISPLAY = 100


class UnknownTool(Exception):
    pass


class NotFound(Exception):
    pass


# ---------------------------------------------------------------- tool definitions (tools/list)

def _schema(props: dict, required: list) -> dict:
    return {"type": "object", "properties": props, "required": required, "additionalProperties": False}


_KW = {"type": "string", "maxLength": 80}
_ANN = {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True, "openWorldHint": True}

TOOLS = [
    {"name": "law_search",
     "description": "현행 법령을 법령명으로 검색 (DRF target=law). 법령명·MST·법령ID·시행일자·공포일자를 돌려준다.",
     "inputSchema": _schema({"name": dict(_KW, description="법령명 키워드 (예: 소득세법)")}, ["name"])},
    {"name": "law_article",
     "description": "법령 조문 원문 + 시행일자 + MST + 링크 (DRF target=eflaw). as_of(YYYYMMDD)를 주면 그날 시행 중이던 판을 고른다.",
     "inputSchema": _schema({
         "law": dict(_KW, description="정확한 법령명 (예: 소득세법)"),
         "article": {"type": "string", "maxLength": 20,
                     "description": "조문 (예: 제128조, 128, 제10조의2). 부칙은 「부칙」 또는 「부칙 제2조」"},
         "as_of": {"type": "string", "pattern": "^[0-9]{8}$", "description": "기준일 YYYYMMDD (선택)"},
         "addendum_no": {"type": "string", "pattern": "^[0-9]{1,6}$",
                         "description": "부칙 공포번호 (선택, article이 부칙일 때만. 없으면 부칙 목록)"},
     }, ["law", "article"])},
    {"name": "law_history",
     "description": "법령 개정 연혁. article 없으면 판(시행일·공포일·제개정구분) 목록 (DRF target=eflaw, nw=1,2,3), "
                    "article 있으면 조문별 변경 이력 (DRF target=lsJoHstInf).",
     "inputSchema": _schema({
         "law": dict(_KW, description="정확한 법령명"),
         "article": {"type": "string", "maxLength": 20, "description": "조문 (선택)"},
     }, ["law"])},
    {"name": "case_search",
     "description": "판례 본문 키워드 검색 (DRF target=prec, search=2). court로 법원명 지정 가능 (예: 대법원).",
     "inputSchema": _schema({
         "keywords": dict(_KW, description="키워드만 (사실관계·개인정보 금지)"),
         "court": dict(_KW, maxLength=30, description="법원명 (선택, 예: 대법원)"),
     }, ["keywords"])},
    {"name": "case_text",
     "description": "판례 본문 (DRF target=prec, ID=판례일련번호). 국세청 판례는 DRF가 HTML만 제공해 본문이 안 올 수 있음.",
     "inputSchema": _schema({"id": {"type": "string", "pattern": "^[0-9]{1,20}$", "description": "판례일련번호"}},
                            ["id"])},
    {"name": "decision_text",
     "description": "결정문·해석례 본문. domain: expc 법령해석례, decc 행정심판례, ttSpecialDecc 조세심판원 "
                    "특별행정심판, ftc 공정위, ppc 개보위, detc 헌재.",
     "inputSchema": _schema({
         "domain": {"type": "string", "enum": list(DOMAINS)},
         "id": {"type": "string", "pattern": "^[0-9]{1,20}$", "description": "일련번호"},
     }, ["domain", "id"])},
    {"name": "admrul_search",
     "description": "행정규칙(지침·고시·예규·훈령) 이름 검색 (DRF target=admrul, 현행). 일련번호·종류·발령·시행일을 돌려준다. "
                    "이름이 정확히 같은 것을 맨 위에.",
     "inputSchema": _schema({"name": dict(_KW, description="행정규칙명 키워드 (예: 특수판매에서의 소비자보호 지침)")}, ["name"])},
    {"name": "admrul_text",
     "description": "행정규칙 본문 (DRF target=admrul, ID=일련번호). 본문을 6000자씩 보여 주고 전체 길이와 다음 offset을 "
                    "알려 준다. find로 문구 위치부터, offset으로 원하는 위치부터 읽는다.",
     "inputSchema": _schema({
         "id": {"type": "string", "pattern": "^[0-9]{1,20}$", "description": "행정규칙 일련번호"},
         "find": dict(_KW, description="이 문구가 처음 나오는 곳부터 보여 줌 (선택, offset 이후에서 찾음)"),
         "offset": {"type": "integer", "minimum": 0, "description": "본문 시작 위치(문자 수, 선택)"},
     }, ["id"])},
    {"name": "case_lookup",
     "description": "사건번호로 판례 찾기 (DRF target=prec, nb=사건번호). 사건번호가 정확히 같은 것만 돌려준다. 본문은 case_text(id).",
     "inputSchema": _schema({"case_no": {"type": "string", "maxLength": 20, "description": "사건번호 (예: 2005도977)"}},
                            ["case_no"])},
    {"name": "law_find",
     "description": "법령 안에서 키워드가 든 조문 찾기 — 조문 번호를 모를 때. 법령 본문 전체(DRF target=eflaw, JO 없이)를 한 번 받아 "
                    "조문·부칙에서 찾고 조문 번호와 짧은 발췌를 돌려준다(최대 20개). as_of로 기준일 판.",
     "inputSchema": _schema({
         "law": dict(_KW, description="정확한 법령명"),
         "keyword": dict(_KW, maxLength=40, description="찾을 문구 2~40자 (공백 차이 무시)"),
         "as_of": {"type": "string", "pattern": "^[0-9]{8}$", "description": "기준일 YYYYMMDD (선택)"},
     }, ["law", "keyword"])}
]
for _t in TOOLS:
    _t["annotations"] = dict(_ANN)
_ALLOWED_ARGS = {t["name"]: (set(t["inputSchema"]["properties"]), set(t["inputSchema"]["required"])) for t in TOOLS}


# ---------------------------------------------------------------- JSON helpers

def _as_list(x) -> list:
    if x is None:
        return []
    return x if isinstance(x, list) else [x]


_HTML_TAG = re.compile(
    r"<\s*/?\s*(?:br|p|span|div|b|i|strong|em|a|img|table|tr|td|th|tbody|thead|sup|sub|font|u)"
    r"(?:\s[^<>]*)?\s*/?\s*>", re.IGNORECASE)


def _s(v) -> str:
    """Field value to clean text. Handles {'content': ...}, lists, HTML fragments."""
    if v is None:
        return ""
    if isinstance(v, dict):
        v = v.get("content", "")
    if isinstance(v, list):
        return "\n".join(t for t in (_s(i) for i in v) if t)
    s = str(v)
    s = re.sub(r"(?i)<br\s*/?>", "\n", s)
    s = _HTML_TAG.sub("", s)  # only known HTML tags — keeps <개정 2020. 12. 29.>, <신설 …>
    s = html.unescape(s)
    return "\n".join(line.rstrip() for line in s.strip().splitlines())


def _dicts(obj, key: str) -> list:
    """All dicts (anywhere in obj) that contain key. Does not descend into matched dicts."""
    out = []
    stack = [obj]
    while stack:
        cur = stack.pop()
        if isinstance(cur, dict):
            if key in cur:
                out.append(cur)
                continue
            stack.extend(reversed(list(cur.values())))
        elif isinstance(cur, list):
            stack.extend(reversed(cur))
    return out


def _best_record(obj, fields: list) -> dict | None:
    """The dict with the most known field names (for single-document responses)."""
    best, score = None, 0
    stack = [obj]
    while stack:
        cur = stack.pop()
        if isinstance(cur, dict):
            n = sum(1 for f in fields if f in cur)
            if n > score:
                best, score = cur, n
            stack.extend(cur.values())
        elif isinstance(cur, list):
            stack.extend(cur)
    return best


def _cap(text: str, n: int = SECTION_CAP) -> str:
    return text if len(text) <= n else text[:n] + f"\n…(이하 {len(text) - n}자 생략 — 전체는 출처 URL)"


def _footer(urls: list) -> str:
    lines = ["", SOURCE]
    for u in urls:
        lines.append(f"URL: {u}")
    lines.append("(URL의 OC=*** 자리는 본인 인증값 — 키는 출력하지 않음)")
    return "\n".join(lines)


# ---------------------------------------------------------------- call context

class _Ctx:
    def __init__(self, tool: str, client, audit):
        # args holds only VALIDATED values (set by each handler before any request) — never raw input.
        self.tool, self.args, self.client, self.audit = tool, {}, client, audit
        self.urls: list = []

    def get(self, endpoint: str, params: dict, effective_of=None):
        if not self.args:
            raise RuntimeError("handler must validate and set ctx.args before any request")
        try:
            data, url, digest = self.client.get_json(endpoint, params)
        except FetchError as e:
            if self.audit:
                self.audit.write(self.tool, self.args, self.client.masked_url(endpoint, params), "", "",
                                 status=f"error: {e}")
            raise
        self.urls.append(url)
        eff = effective_of(data) if effective_of else ""
        if self.audit:
            self.audit.write(self.tool, self.args, url, digest, eff)
        return data


MAX_SEARCH_PAGES = 5  # paging cap when an exact name is not on page 1 (short names like 「민법」)


def _total(data):
    """totalCnt from a list response, or None if absent/garbled."""
    for d in _dicts(data, "totalCnt"):
        try:
            return int(_s(d.get("totalCnt")))
        except ValueError:
            return None
    return None


def _exact_versions(data, name: str) -> list:
    """Rows whose full name equals name; only if none, rows whose 약칭 equals name.
    Substring hits (난민법, 민법 시행령) are never accepted."""
    rows = _dicts(data, "법령일련번호")
    full = [r for r in rows if _s(r.get("법령명한글")) == name]
    if full:
        return full
    return [r for r in rows if _s(r.get("법령약칭명")) == name]


def _versions_search(ctx: _Ctx, name: str, nw: str, ef_range: str = "", collect: list | None = None) -> list:
    """Exact-name versions. By default stops at the first page with a match. With collect=[] it keeps
    reading pages (up to MAX_SEARCH_PAGES) so versions on later pages are not dropped, and appends
    True to collect when pages were left unread."""
    params = {"target": "eflaw", "query": name, "nw": nw, "display": VERSIONS_DISPLAY, "sort": "efdes"}
    if ef_range:
        params["efYd"] = ef_range
    seen_names: set = set()
    all_rows: list = []
    found = False
    for page in range(1, MAX_SEARCH_PAGES + 1):
        data = ctx.get("search", dict(params, page=page) if page > 1 else params)
        rows = _exact_versions(data, name)
        if rows and collect is None:
            return rows
        found = found or bool(rows)
        known = {_s(r.get("법령일련번호")) for r in all_rows}
        fresh = [r for r in _dicts(data, "법령일련번호") if _s(r.get("법령일련번호")) not in known]
        all_rows.extend(fresh)
        if page > 1 and not fresh:
            break  # page repeated what we already have: nothing more to read
        seen_names |= {_s(r.get("법령명한글")) for r in _dicts(data, "법령일련번호")}
        total = _total(data)
        if total is None or total <= page * VERSIONS_DISPLAY:
            break
    else:
        if collect is not None:
            collect.append(True)
    if found:
        return _exact_versions(all_rows, name)
    names = sorted(n for n in seen_names if n)[:10]
    hint = f" — 비슷한 이름: {', '.join(names)}" if names else ""
    raise NotFound(f"법령명 「{name}」과 정확히 같은 법령을 찾지 못함 (최대 {MAX_SEARCH_PAGES}쪽 확인){hint}")


_HISTORY_KEYS = ("변경사유", "조문변경일")


def _flatten(d: dict) -> dict:
    """Merge scalar fields of d and its nested dicts (not lists) into one flat dict; outer keys win."""
    out: dict = {}
    stack = [d]
    while stack:
        cur = stack.pop(0)
        for k, v in cur.items():
            if isinstance(v, dict):
                stack.append(v)
            elif not isinstance(v, list) and k not in out:
                out[k] = v
    return out


def _history_records(data) -> list:
    """lsJoHstInf rows, tolerant of nesting (실키 첫 호출 때 대조): items may be flat or split into
    nested dicts (e.g. 법령정보/조문정보), and a single row may come as a dict instead of a list."""
    if isinstance(data, list):
        return [r for item in data for r in _history_records(item)]
    if not isinstance(data, dict):
        return []
    flat = _flatten(data)
    if any(k in flat for k in _HISTORY_KEYS):
        return [flat]
    return [r for v in data.values() if isinstance(v, (dict, list)) for r in _history_records(v)]


def _article_label(num: str, branch: str) -> str:
    return f"제{num}조" + (f"의{branch}" if branch else "")


def _article_units(data, num: str, branch: str) -> list:
    out = []
    for u in _dicts(data, "조문번호"):
        if _s(u.get("조문여부")) not in ("", "조문"):
            continue
        b = _s(u.get("조문가지번호"))
        if _s(u.get("조문번호")) == num and (b if b not in ("0", "00") else "") == branch:
            out.append(u)
    return out


def _article_text(unit: dict) -> str:
    lines = [_s(unit.get("조문내용"))]
    for hang in _as_list(unit.get("항")):
        if not isinstance(hang, dict):
            continue
        lines.append(_s(hang.get("항내용")))
        for ho in _as_list(hang.get("호")):
            if not isinstance(ho, dict):
                continue
            lines.append(_s(ho.get("호내용")))
            for mok in _as_list(ho.get("목")):
                if isinstance(mok, dict):
                    lines.append(_s(mok.get("목내용")))
    return "\n".join(x for x in lines if x)


# ---------------------------------------------------------------- tools

def _name_rank(row: dict, name: str) -> int:
    """0 exact 법령명, 1 exact 약칭, 2 법령명 starts with query, 3 everything else."""
    full, abbr = _s(row.get("법령명한글")), _s(row.get("법령약칭명"))
    if full == name:
        return 0
    if abbr == name:
        return 1
    if full.startswith(name):
        return 2
    return 3


def _law_search(ctx: _Ctx, a: dict) -> str:
    name = clean_keyword(a["name"], "name")
    ctx.args = {"name": name}
    data = ctx.get("search", {"target": "law", "query": name, "display": LIST_DISPLAY})
    rows = sorted(_dicts(data, "법령일련번호"), key=lambda r: _name_rank(r, name))  # stable: API order within rank
    total = _total(data)
    out = [f"[법령 검색] 「{name}」 {total if total is not None else len(rows)}건 중 표시 {len(rows)}건 (현행)"]
    for r in rows:
        out.append(
            f"- {_s(r.get('법령명한글'))} ({_s(r.get('법령구분명'))}) | MST {_s(r.get('법령일련번호'))} | "
            f"법령ID {_s(r.get('법령ID'))} | 시행 {_s(r.get('시행일자'))} | 공포 {_s(r.get('공포일자'))} "
            f"제{_s(r.get('공포번호'))}호 | {_s(r.get('제개정구분명'))} | {_s(r.get('소관부처명'))}")
    return "\n".join(out) + _footer(ctx.urls)


def _pick_version(rows: list, as_of: str) -> dict:
    if as_of:
        cands = [r for r in rows if _s(r.get("시행일자")) and _s(r.get("시행일자")) <= as_of]
    else:
        cands = [r for r in rows if _s(r.get("현행연혁코드")) == "현행"]
        if not cands:
            today = datetime.date.today().strftime("%Y%m%d")
            cands = [r for r in rows if _s(r.get("시행일자")) and _s(r.get("시행일자")) <= today]
    if not cands:
        raise NotFound("기준일에 시행 중인 판을 찾지 못함")
    return max(cands, key=lambda r: _s(r.get("시행일자")))


def _law_version(ctx: _Ctx, name: str, as_of: str) -> dict:
    rows = _versions_search(ctx, name, "1,2,3" if as_of else "3", f"19000101~{as_of}" if as_of else "")
    return _pick_version(rows, as_of)


def _full_body(ctx: _Ctx, ver: dict):
    """Whole law text for one version (eflaw without JO). Returns (data, info)."""
    mst, efyd = _s(ver.get("법령일련번호")), _s(ver.get("시행일자"))

    def eff(d):
        return _s((_best_record(d, ["법령명_한글", "시행일자", "공포일자"]) or {}).get("시행일자")) or efyd

    data = ctx.get("service", {"target": "eflaw", "MST": mst, "efYd": efyd}, effective_of=eff)
    return data, _best_record(data, ["법령명_한글", "시행일자", "공포일자", "공포번호"]) or {}


def _version_lines(info: dict, ver: dict, as_of: str) -> list:
    return [
        f"기준일(as_of): {as_of}" if as_of else "기준일(as_of): 지정 안 함 → 현행",
        f"시행일자: {_s(info.get('시행일자')) or _s(ver.get('시행일자'))} | 공포일자: {_s(info.get('공포일자')) or _s(ver.get('공포일자'))} | "
        f"공포번호: {_s(info.get('공포번호')) or _s(ver.get('공포번호'))} | 판 구분: {_s(ver.get('현행연혁코드'))}",
        f"MST: {_s(ver.get('법령일련번호'))} | 법령ID: {_s(info.get('법령ID')) or _s(ver.get('법령ID'))}",
    ]


def _addenda(data) -> list:
    """[(공포번호, 공포일자, [lines])] from 법령.부칙.부칙단위 (부칙내용 is a list of lists of strings)."""
    out = []
    for u in _dicts(data, "부칙공포번호"):
        lines = []
        stack = [u.get("부칙내용")]
        while stack:
            cur = stack.pop(0)
            if isinstance(cur, list):
                stack[0:0] = cur
            elif cur is not None:
                t = _s(cur)
                if t:
                    lines.append(t)
        out.append((_s(u.get("부칙공포번호")), _s(u.get("부칙공포일자")), lines))
    return out


_ADD_ART = re.compile(r"^제\s*(\d+)\s*조")


def _addendum_article(lines: list, n: int) -> list:
    """Lines of 부칙 제n조 (from its line up to the next 제M조 line)."""
    out, inside = [], False
    for line in lines[1:]:
        m = _ADD_ART.match(line)
        if m:
            if inside:
                break
            inside = int(m.group(1)) == n
        if inside:
            out.append(line)
    return out


def _law_addendum(ctx: _Ctx, a: dict, name: str, n: int) -> str:
    as_of = parse_date(a["as_of"]) if a.get("as_of") else ""
    no = parse_addendum_no(a["addendum_no"]) if "addendum_no" in a else ""
    if n and not no:
        raise InputError("addendum_no: 「부칙 제N조」는 어느 부칙인지 공포번호가 필요함 — 먼저 article=「부칙」으로 목록을 봐")
    ctx.args = {"law": name, "article": "부칙" + (f" 제{n}조" if n else ""),
                **({"addendum_no": no} if no else {}), **({"as_of": as_of} if as_of else {})}
    ver = _law_version(ctx, name, as_of)
    data, info = _full_body(ctx, ver)
    adds = _addenda(data)
    head = [f"[법령 부칙] {_s(info.get('법령명_한글')) or name}"] + _version_lines(info, ver, as_of)
    if not no:
        lst = [f"- 공포번호 {pn} | 공포일자 {pd} | {lines[0] if lines else ''}" for pn, pd, lines in adds]
        return "\n".join(head + ["", f"부칙 {len(adds)}건 (addendum_no=공포번호로 본문):"] + lst) + _footer(ctx.urls)
    hit = [x for x in adds if x[0].isdigit() and int(x[0]) == int(no)]
    if not hit:
        raise NotFound(f"공포번호 {no}의 부칙이 이 판에 없음 — 있는 공포번호: {', '.join(x[0] for x in adds)}")
    pn, pd, lines = hit[0]
    title = lines[0] if lines else f"부칙 <제{pn}호>"
    if n:
        body = _addendum_article(lines, n)
        if not body:
            raise NotFound(f"{title}에 제{n}조가 없음 (조 구분 없는 부칙이면 article=「부칙」으로 전체를 봐)")
        label = f"{title} 제{n}조"
    else:
        body, label = lines[1:], title
    return "\n".join(head + ["", f"{label} (공포일자 {pd})", "", "원문:", _cap("\n".join(body))]) + _footer(ctx.urls)


def _law_article(ctx: _Ctx, a: dict) -> str:
    name = clean_keyword(a["law"], "law")
    n = parse_buchik(a["article"])
    if n is not None:
        return _law_addendum(ctx, a, name, n)
    if "addendum_no" in a:
        raise InputError("addendum_no는 article이 「부칙」·「부칙 제N조」일 때만 씀")
    jo, num, branch = parse_article(a["article"])
    as_of = parse_date(a["as_of"]) if a.get("as_of") else ""
    label = _article_label(num, branch)
    ctx.args = {"law": name, "article": label, **({"as_of": as_of} if as_of else {})}
    rows = _versions_search(ctx, name, "1,2,3" if as_of else "3", f"19000101~{as_of}" if as_of else "")
    ver = _pick_version(rows, as_of)
    mst, efyd = _s(ver.get("법령일련번호")), _s(ver.get("시행일자"))

    def eff(d):
        info = _best_record(d, ["법령명_한글", "시행일자", "공포일자"]) or {}
        return _s(info.get("시행일자")) or efyd

    data = ctx.get("service", {"target": "eflaw", "MST": mst, "efYd": efyd, "JO": jo}, effective_of=eff)
    info = _best_record(data, ["법령명_한글", "시행일자", "공포일자", "공포번호"]) or {}
    units = _article_units(data, num, branch)
    if not units:
        raise NotFound(f"{name} {label}을 응답에서 찾지 못함 (MST {mst}, 시행 {efyd})")
    u = units[0]
    title = _s(u.get("조문제목"))
    out = [
        f"[법령 조문] {_s(info.get('법령명_한글')) or name} {label}" + (f"({title})" if title else ""),
        f"기준일(as_of): {as_of}" if as_of else "기준일(as_of): 지정 안 함 → 현행",
        f"시행일자: {_s(info.get('시행일자')) or efyd} | 공포일자: {_s(info.get('공포일자')) or _s(ver.get('공포일자'))} | "
        f"공포번호: {_s(info.get('공포번호')) or _s(ver.get('공포번호'))} | "
        f"제개정구분: {_s(info.get('제개정구분')) or _s(ver.get('제개정구분명'))} | 판 구분: {_s(ver.get('현행연혁코드'))}",
        f"MST: {mst} | 법령ID: {_s(info.get('법령ID')) or _s(ver.get('법령ID'))} | "
        f"조문시행일자: {_s(u.get('조문시행일자'))}",
        "",
        "원문:",
        _cap(_article_text(u)),
    ]
    return "\n".join(out) + _footer(ctx.urls)


def _law_history(ctx: _Ctx, a: dict) -> str:
    name = clean_keyword(a["law"], "law")
    art = parse_article(a["article"]) if a.get("article") not in (None, "") else None
    ctx.args = {"law": name, **({"article": _article_label(art[1], art[2])} if art else {})}
    more: list = []
    rows = _versions_search(ctx, name, "1,2,3", collect=None if art else more)
    if not art:
        out = [f"[법령 연혁] {name} — 판 {len(rows)}개 (시행일 내림차순, 연혁·현행·시행예정)"]
        for r in sorted(rows, key=lambda r: _s(r.get("시행일자")), reverse=True):
            out.append(f"- 시행 {_s(r.get('시행일자'))} | 공포 {_s(r.get('공포일자'))} 제{_s(r.get('공포번호'))}호 | "
                       f"{_s(r.get('제개정구분명'))} | {_s(r.get('현행연혁코드'))} | MST {_s(r.get('법령일련번호'))}")
        if more:
            out.append(f"(검색 결과 {MAX_SEARCH_PAGES}쪽까지만 확인 — 더 오래된 판은 생략)")
        return "\n".join(out) + _footer(ctx.urls)
    jo, num, branch = art
    law_id = _s(rows[0].get("법령ID"))
    if not law_id:
        raise NotFound("법령ID를 응답에서 찾지 못함")
    data = ctx.get("service", {"target": "lsJoHstInf", "ID": law_id, "JO": jo, "display": VERSIONS_DISPLAY})
    hist = _history_records(data)
    out = [f"[조문 변경 이력] {name} {_article_label(num, branch)} — {len(hist)}건 (법령ID {law_id})"]
    for r in sorted(hist, key=lambda r: _s(r.get("조문변경일")) or _s(r.get("시행일자")), reverse=True):
        out.append(f"- 조문변경일 {_s(r.get('조문변경일'))} | 변경사유 {_s(r.get('변경사유'))} | "
                   f"시행 {_s(r.get('시행일자'))} | 공포 {_s(r.get('공포일자'))} 제{_s(r.get('공포번호'))}호 | "
                   f"{_s(r.get('제개정구분명'))} | MST {_s(r.get('법령일련번호'))}")
    return "\n".join(out) + _footer(ctx.urls)


def _case_search(ctx: _Ctx, a: dict) -> str:
    kw = clean_keyword(a["keywords"])
    params = {"target": "prec", "query": kw, "search": 2, "display": LIST_DISPLAY}
    if a.get("court"):
        params["curt"] = clean_keyword(a["court"], "court")
    ctx.args = {"keywords": kw, **({"court": params["curt"]} if "curt" in params else {})}
    data = ctx.get("search", params)
    rows = _dicts(data, "판례일련번호")
    total = _total(data)
    out = [f"[판례 검색] 「{kw}」 {total if total is not None else len(rows)}건 중 표시 {len(rows)}건 "
           f"(본문검색, 선고일 내림차순 기본)"]
    for r in rows:
        out.append(f"- [{_s(r.get('판례일련번호'))}] {_s(r.get('사건명'))} | {_s(r.get('사건번호'))} | "
                   f"{_s(r.get('법원명'))} | 선고 {_s(r.get('선고일자'))} | {_s(r.get('판결유형'))} | "
                   f"데이터출처 {_s(r.get('데이터출처명'))}")
    out.append("본문은 case_text(id=대괄호 안 번호)")
    return "\n".join(out) + _footer(ctx.urls)


_PREC_META = ["사건명", "사건번호", "선고일자", "선고", "법원명", "사건종류명", "판결유형"]
_PREC_BODY = ["판시사항", "판결요지", "참조조문", "참조판례", "판례내용"]

# domain -> (meta fields, body sections, date field(s) used as 버전/일자)
_DECISION_FIELDS = {
    "expc": (["안건명", "안건번호", "해석일자", "해석기관명", "질의기관명"], ["질의요지", "회답", "이유"], ["해석일자"]),
    "decc": (["사건명", "사건번호", "처분일자", "의결일자", "처분청", "재결청", "재결례유형명"],
             ["재결요지", "주문", "청구취지", "이유"], ["의결일자"]),
    "ttSpecialDecc": (["사건명", "사건번호", "청구번호", "처분일자", "의결일자", "처분청", "재결청", "재결례유형명",
                       "세목", "데이터기준일시"],
                      ["재결요지", "주문", "청구취지", "이유", "관련법령", "따른결정", "참조결정"], ["의결일자"]),
    "ftc": (["문서유형", "사건번호", "사건명", "회의종류", "결정번호", "결정일자", "의결일자"],
            ["결정요지", "주문", "신청취지", "이유", "의결문", "시정권고사항", "시정권고이유", "법위반내용", "적용법조"],
            ["결정일자", "의결일자"]),
    # 신청인·위원서명은 개인 이름이 들어갈 수 있어 출력하지 않음.
    "ppc": (["기관명", "안건번호", "안건명", "회의종류", "결정", "의결연월일", "의결일자"],
            ["결정요지", "주문", "이유", "주요내용", "배경", "이의제기방법및기간"], ["의결일자", "의결연월일"]),
    "detc": (["사건번호", "사건명", "종국일자", "사건종류명"],
             ["판시사항", "결정요지", "심판대상조문", "참조조문", "참조판례", "전문"], ["종국일자"]),
}


def _render_doc(ctx: _Ctx, head: str, rec: dict, meta: list, body: list, date_fields: list) -> str:
    out = [head]
    for f in meta:
        v = _s(rec.get(f))
        if v:
            out.append(f"{f}: {v}")
    date = next((_s(rec.get(f)) for f in date_fields if _s(rec.get(f))), "")
    out.append(f"일자(버전 기준): {date or '응답에 없음'}")
    for f in body:
        v = _s(rec.get(f))
        if v:
            out += ["", f"【{f}】", _cap(v)]
    return "\n".join(out) + _footer(ctx.urls)


def _case_text(ctx: _Ctx, a: dict) -> str:
    pid = parse_id(a["id"])
    ctx.args = {"id": pid}
    fields = _PREC_META + _PREC_BODY

    def eff(d):
        return _s((_best_record(d, fields) or {}).get("선고일자"))

    data = ctx.get("service", {"target": "prec", "ID": pid}, effective_of=eff)
    rec = _best_record(data, fields)
    if not rec or not any(_s(rec.get(f)) for f in _PREC_BODY):
        raise NotFound(f"판례 {pid} 본문 없음 (국세청 판례는 DRF가 HTML만 제공 — 사람 확인 필요)")
    return _render_doc(ctx, f"[판례 본문] 판례일련번호 {pid}", rec, _PREC_META, _PREC_BODY, ["선고일자"])


def _decision_text(ctx: _Ctx, a: dict) -> str:
    domain = parse_domain(a["domain"])
    did = parse_id(a["id"])
    ctx.args = {"domain": domain, "id": did}
    meta, body, dates = _DECISION_FIELDS[domain]

    def eff(d):
        r = _best_record(d, meta + body) or {}
        return next((_s(r.get(f)) for f in dates if _s(r.get(f))), "")

    data = ctx.get("service", {"target": domain, "ID": did}, effective_of=eff)
    rec = _best_record(data, meta + body)
    if not rec or not any(_s(rec.get(f)) for f in body):
        raise NotFound(f"{DOMAINS[domain]} {did} 본문 없음")
    return _render_doc(ctx, f"[{DOMAINS[domain]}] 일련번호 {did} (target={domain})", rec, meta, body, dates)


ADMRUL_WINDOW = 6000
_ADMRUL_META = ["행정규칙명", "행정규칙종류", "발령일자", "발령번호", "시행일자", "제개정구분명", "현행여부",
                "소관부처명", "행정규칙ID", "행정규칙일련번호"]


def _admrul_search(ctx: _Ctx, a: dict) -> str:
    name = clean_keyword(a["name"], "name")
    ctx.args = {"name": name}
    data = ctx.get("search", {"target": "admrul", "query": name, "display": LIST_DISPLAY})
    rows = _dicts(data, "행정규칙일련번호")
    rank = {0: [], 1: [], 2: []}
    for r in rows:  # stable: exact name, then prefix, then rest (API order within each)
        n = _s(r.get("행정규칙명"))
        rank[0 if n == name else 1 if n.startswith(name) else 2].append(r)
    rows = rank[0] + rank[1] + rank[2]
    total = _total(data)
    out = [f"[행정규칙 검색] 「{name}」 {total if total is not None else len(rows)}건 중 표시 {len(rows)}건 (현행)"]
    for r in rows:
        out.append(f"- [{_s(r.get('행정규칙일련번호'))}] {_s(r.get('행정규칙명'))} ({_s(r.get('행정규칙종류'))}) | "
                   f"{_s(r.get('소관부처명'))} | 발령 {_s(r.get('발령일자'))} 제{_s(r.get('발령번호'))}호 | "
                   f"시행 {_s(r.get('시행일자'))} | {_s(r.get('제개정구분명'))} | {_s(r.get('현행연혁구분'))} | "
                   f"행정규칙ID {_s(r.get('행정규칙ID'))}")
    out.append("본문은 admrul_text(id=대괄호 안 일련번호)")
    return "\n".join(out) + _footer(ctx.urls)


def _admrul_body(data) -> str:
    """조문내용 as one text; 전각 공백(U+3000, used as a paragraph break in DRF text) becomes a line break."""
    rec = _best_record(data, ["조문내용", "행정규칙기본정보"]) or {}
    raw = rec.get("조문내용")
    parts = raw if isinstance(raw, list) else [raw]
    text = "\n".join(_s(p) for p in parts if _s(p))
    return re.sub(r"[ \t]*\u3000+[ \t]*", "\n", text).strip()


def _admrul_text(ctx: _Ctx, a: dict) -> str:
    rid = parse_id(a["id"])
    find = clean_keyword(a["find"], "find") if "find" in a else ""
    offset = parse_offset(a["offset"]) if "offset" in a else 0
    ctx.args = {"id": rid, **({"find": find} if find else {}), **({"offset": offset} if "offset" in a else {})}

    def eff(d):
        return _s((_best_record(d, _ADMRUL_META) or {}).get("시행일자"))

    data = ctx.get("service", {"target": "admrul", "ID": rid}, effective_of=eff)
    info = _best_record(data, _ADMRUL_META) or {}
    body = _admrul_body(data)
    if not info or not body:
        raise NotFound(f"행정규칙 {rid} 본문 없음")
    total = len(body)
    if offset >= total:
        raise NotFound(f"offset {offset:,}이 본문 길이 {total:,}자를 넘음")
    start = offset
    if find:
        pos = body.find(find, offset)
        if pos < 0:
            raise NotFound(f"본문(offset {offset:,} 이후)에서 「{find}」를 찾지 못함 — 전체 {total:,}자")
        start = pos
    end = min(total, start + ADMRUL_WINDOW)
    # 담당자명·전화번호·담당부서 are deliberately never printed (개인 이름·연락처).
    out = [
        f"[행정규칙] {_s(info.get('행정규칙명'))}",
        f"종류: {_s(info.get('행정규칙종류'))} | 발령: {_s(info.get('발령일자'))} 제{_s(info.get('발령번호'))}호 | "
        f"시행일자: {_s(info.get('시행일자'))} | {_s(info.get('제개정구분명'))} | "
        f"{'현행' if _s(info.get('현행여부')) == 'Y' else '현행 아님(' + _s(info.get('현행여부')) + ')'}",
        f"소관: {_s(info.get('소관부처명'))} | 행정규칙ID: {_s(info.get('행정규칙ID'))} | 일련번호: {rid}",
    ]
    files = [_s(x) for x in _as_list((_best_record(data, ["첨부파일명"]) or {}).get("첨부파일명")) if _s(x)]
    for f in files:
        out.append(f"첨부파일: {f}")
    out += ["", f"본문 전체 {total:,}자 중 {start:,}~{end:,}자 표시" + (f" (「{find}」 위치부터)" if find else ""),
            "원문:", body[start:end]]
    if end < total:
        out.append(f'…(이어짐) 다음: admrul_text(id="{rid}", offset={end})')
    else:
        out.append("(본문 끝)")
    return "\n".join(out) + _footer(ctx.urls)


LAW_FIND_MAX = 20
SNIPPET = 60


def _ws(t: str) -> str:
    return re.sub(r"\s+", " ", t).strip()


def _snippet(text: str, i: int, k: int) -> str:
    a, b = max(0, i - SNIPPET), min(len(text), i + k + SNIPPET)
    return ("…" if a else "") + text[a:b] + ("…" if b < len(text) else "")


def _law_find(ctx: _Ctx, a: dict) -> str:
    name = clean_keyword(a["law"], "law")
    kw = clean_keyword(a["keyword"], "keyword")
    if not 2 <= len(kw) <= 40:
        raise InputError("keyword: 2~40자")
    as_of = parse_date(a["as_of"]) if a.get("as_of") else ""
    ctx.args = {"law": name, "keyword": kw, **({"as_of": as_of} if as_of else {})}
    ver = _law_version(ctx, name, as_of)
    data, info = _full_body(ctx, ver)
    needle = _ws(kw)
    hits, n_articles = [], 0
    for u in _dicts(data, "조문번호"):
        if _s(u.get("조문여부")) not in ("", "조문"):
            continue
        n_articles += 1
        text = _ws(_article_text(u))
        i = text.find(needle)
        if i >= 0:
            br = _s(u.get("조문가지번호"))
            label = _article_label(_s(u.get("조문번호")), br if br not in ("0", "00") else "")
            title = _s(u.get("조문제목"))
            hits.append(f"- {label}" + (f"({title})" if title else "") + f": {_snippet(text, i, len(needle))}")
    n_art_hits = len(hits)
    for pn, pd, lines in _addenda(data):
        text = _ws(" ".join(lines[1:]))
        i = text.find(needle)
        if i >= 0:
            hits.append(f"- {lines[0] if lines else '부칙 <제' + pn + '호>'} (공포번호 {pn}): {_snippet(text, i, len(needle))}")
    head = [f"[법령 안 찾기] {_s(info.get('법령명_한글')) or name} — 「{kw}」"] + _version_lines(info, ver, as_of)
    summary = f"조문 {n_articles}개 중 {n_art_hits}개, 부칙 {len(hits) - n_art_hits}개에서 찾음 (받은 공식 본문에서 공백 차이 무시하고 대조)"
    if not hits:
        return "\n".join(head + ["", summary, "일치 없음"]) + _footer(ctx.urls)
    shown = hits[:LAW_FIND_MAX]
    more = [f"(총 {len(hits)}개 중 상위 {LAW_FIND_MAX}개만 표시 — 키워드를 더 좁혀)"] if len(hits) > LAW_FIND_MAX else []
    tail = ["조문 원문은 law_article(law, article), 부칙은 law_article(law, 「부칙 제N조」, addendum_no=공포번호)"]
    return "\n".join(head + ["", summary] + more + shown + tail) + _footer(ctx.urls)


def _case_lookup(ctx: _Ctx, a: dict) -> str:
    no = parse_case_no(a["case_no"])
    ctx.args = {"case_no": no}
    data = ctx.get("search", {"target": "prec", "nb": no, "display": LIST_DISPLAY})
    rows = _dicts(data, "판례일련번호")
    exact = [r for r in rows if re.sub(r"\s+", "", _s(r.get("사건번호"))) == no]
    out = [f"[판례 사건번호 조회] 「{no}」 정확 일치 {len(exact)}건 (DRF 반환 {len(rows)}건, nb 파라미터)"]
    for r in exact:
        out.append(f"- [{_s(r.get('판례일련번호'))}] {_s(r.get('사건명'))} | {_s(r.get('사건번호'))} | "
                   f"{_s(r.get('법원명'))} | 선고 {_s(r.get('선고일자'))} | {_s(r.get('판결유형'))} | "
                   f"데이터출처 {_s(r.get('데이터출처명'))}")
    out.append("본문은 case_text(id=대괄호 안 번호)")
    return "\n".join(out) + _footer(ctx.urls)


_HANDLERS = {
    "law_search": _law_search,
    "law_article": _law_article,
    "law_history": _law_history,
    "case_search": _case_search,
    "case_text": _case_text,
    "decision_text": _decision_text,
    "admrul_search": _admrul_search,
    "admrul_text": _admrul_text,
    "case_lookup": _case_lookup,
    "law_find": _law_find,
}


def _check_args(name: str, args) -> dict:
    if args is None:
        args = {}
    if not isinstance(args, dict):
        raise InputError("arguments는 객체여야 함")
    allowed, required = _ALLOWED_ARGS[name]
    extra = set(args) - allowed
    if extra:
        raise InputError(f"알 수 없는 인자: {', '.join(sorted(extra))}")
    missing = [r for r in sorted(required) if args.get(r) in (None, "")]
    if missing:
        raise InputError(f"필수 인자 없음: {', '.join(missing)}")
    return args


def _result(text: str, is_error: bool) -> dict:
    return {"content": [{"type": "text", "text": mask(text)}], "isError": is_error}


def call_tool(name: str, args, client, audit) -> dict:
    """Run a tool. Raises UnknownTool for names not in TOOLS; every other failure is an isError result."""
    if name not in _HANDLERS:
        raise UnknownTool(name)
    try:
        args = _check_args(name, args)
        ctx = _Ctx(name, client, audit)
        return _result(_HANDLERS[name](ctx, args), False)
    except (InputError, MissingKey, BlockedURL, FetchError, NotFound) as e:
        log.info("%s failed: %s", name, mask(e))
        return _result(f"오류: {e}", True)
    except Exception as e:  # noqa: BLE001 - never crash the server, never leak the key
        log.error("%s internal error: %s: %s", name, type(e).__name__, mask(e))
        return _result(f"오류: 내부 오류 ({type(e).__name__}) — {mask(e)}", True)
