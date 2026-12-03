"""Input validation for tool arguments. Everything that reaches the network passes through here first."""
from __future__ import annotations

import datetime
import re
import unicodedata

MAX_KEYWORD_LEN = 80
MAX_ID_LEN = 20

# domain -> (target, label). Targets confirmed on open.law.go.kr guide pages (see README).
DOMAINS = {
    "expc": "법령해석례",
    "decc": "행정심판례",
    "ttSpecialDecc": "조세심판원 특별행정심판재결례",
    "ftc": "공정거래위원회 결정문",
    "ppc": "개인정보보호위원회 결정문",
    "detc": "헌법재판소 결정례",
}

# PII patterns. Matched on a copy where Unicode dashes (category Pd) became "-" and whitespace is removed,
# so 「900101 – 1234567」, 「9 0 0 1 0 1 1 2 3 4 5 6 7」 and 「010–1234–5678」 all look the same.
# Separators between digit groups: any 0-2 non-digits (-, /, _, ., en dash ...).
_RRN = re.compile(r"(?<!\d)\d{6}[^\d]{0,2}[1-8]\d{6}(?!\d)")
_PHONE = re.compile(r"(?<!\d)0\d{1,2}[^\d]{0,2}\d{3,4}[^\d]{0,2}\d{4}(?!\d)")
_PHONE_INTL = re.compile(r"\+\s*\d{1,3}[\s\-]*\d")
# Phone numbers spelled with Korean digit words (공일공 일이삼사 ...): starts with 공/영 (= 0) and has
# 9+ digit words, optionally separated. Ordinary legal words (영구, 삼일절, 공휴일) never reach 9.
_KO_DIGITS = str.maketrans({"공": "0", "영": "0", "일": "1", "이": "2", "삼": "3", "사": "4", "오": "5",
                            "육": "6", "륙": "6", "칠": "7", "팔": "8", "구": "9"})
_PHONE_KO_WORDS = re.compile(r"[공영](?:[\s\-./_]*[공영일이삼사오육륙칠팔구]){8,}")
_URLISH = re.compile(r"[a-zA-Z][a-zA-Z0-9+.-]*://|\bwww\.|\b[A-Za-z0-9-]+\.(?:com|net|org|kr|io|co|me|info|biz|example)\b",
                     re.IGNORECASE)
_ARTICLE = re.compile(r"^(?:제)?\s*(\d{1,4})\s*(?:조)?\s*(?:의\s*(\d{1,2}))?$")


class InputError(ValueError):
    """Raised for invalid tool input. Message is safe to show to the caller."""


def _strip_controls(s: str, nfkc: bool = True) -> str:
    out = []
    for ch in s:
        cat = unicodedata.category(ch)
        if ch in "\t\n\r\x0b\x0c":
            out.append(" ")
        elif cat in ("Cc", "Cf", "Cs", "Co", "Cn"):
            continue
        else:
            out.append(ch)
    # NFKC folds fullwidth forms (＠, ９) to ASCII so PII patterns cannot be bypassed with them. It also turns
    # 「ㆍ」(U+318D, used in law names like 표시ㆍ광고) into U+119E, so callers that send text onward use nfkc=False.
    return re.sub(r"\s+", " ", unicodedata.normalize("NFKC" if nfkc else "NFC", "".join(out))).strip()


def clean_keyword(value, field: str = "keywords") -> str:
    """Return a cleaned keyword string or raise InputError."""
    if not isinstance(value, str):
        raise InputError(f"{field}: 문자열이어야 함")
    original = _strip_controls(value, nfkc=False)  # what is returned / sent to DRF (keeps 「ㆍ」)
    s = _strip_controls(value)  # NFKC view, used only for the checks below
    if not original or not s:
        raise InputError(f"{field}: 비어 있음")
    if len(original) > MAX_KEYWORD_LEN or len(s) > MAX_KEYWORD_LEN:
        raise InputError(f"{field}: {MAX_KEYWORD_LEN}자 초과 — 법령명·조문번호·키워드만 넣어")
    if "@" in s:  # after NFKC, so fullwidth ＠ is caught too
        raise InputError(f"{field}: '@'가 있어 거부함 (이메일·계정 보호)")
    dashed = "".join("-" if unicodedata.category(c) == "Pd" else c for c in s)
    compact = re.sub(r"\s+", "", dashed)
    # Second view: Korean number words read as digits and every run of separators between digits removed, so
    # 「공일공-1234-5678」 or 「900101---1234567」 cannot slip past the {0,2}-separator patterns.
    digits = re.sub(r"(?<=\d)[^\w]+(?=\d)", "", compact.translate(_KO_DIGITS))
    if _RRN.search(compact) or _RRN.search(digits):
        raise InputError(f"{field}: 주민등록번호 형태가 있어 거부함 (개인정보 보호)")
    if (_PHONE.search(compact) or _PHONE.search(digits) or _PHONE_INTL.search(dashed)
            or _PHONE_KO_WORDS.search(dashed)):
        raise InputError(f"{field}: 전화번호 형태가 있어 거부함 (개인정보 보호)")
    if _URLISH.search(s):
        raise InputError(f"{field}: URL은 받지 않음 — 키워드만")
    return original


def parse_article(value) -> tuple:
    """'제10조의2' -> ('001002', '10', '2'). Returns (JO code, article number, branch number or '')."""
    if isinstance(value, int) and not isinstance(value, bool):
        value = str(value)
    if not isinstance(value, str):
        raise InputError("article: 문자열이어야 함 (예: 제128조, 10조의2)")
    s = _strip_controls(value)
    m = _ARTICLE.match(s)
    if not m:
        raise InputError("article: 조문 형식이 아님 (예: 제128조, 128, 제10조의2)")
    num, branch = int(m.group(1)), int(m.group(2) or 0)
    if num < 1:
        raise InputError("article: 조 번호는 1 이상")
    return f"{num:04d}{branch:02d}", str(num), (str(branch) if branch else "")


def parse_date(value, field: str = "as_of") -> str:
    if not isinstance(value, str) or not re.fullmatch(r"\d{8}", value):
        raise InputError(f"{field}: YYYYMMDD 8자리여야 함")
    try:
        datetime.datetime.strptime(value, "%Y%m%d")
    except ValueError:
        raise InputError(f"{field}: 없는 날짜") from None
    return value


def parse_id(value, field: str = "id") -> str:
    if isinstance(value, int) and not isinstance(value, bool) and value >= 0:
        value = str(value)
    if not isinstance(value, str) or not re.fullmatch(r"\d{1,%d}" % MAX_ID_LEN, value):
        raise InputError(f"{field}: 숫자 일련번호만 (최대 {MAX_ID_LEN}자리)")
    return value


_CASE_NO = re.compile(r"^(?:19|20)\d{2}[가-힣]{1,4}\d{1,7}$")
_BUCHIK = re.compile(r"^부칙\s*(?:제?\s*(\d{1,3})\s*조)?$")


def parse_case_no(value) -> str:
    """사건번호 like 2005도977, 2024두62738, 2010느합21 (year + 1-4 Hangul case-type letters + serial)."""
    if not isinstance(value, str):
        raise InputError("case_no: 문자열이어야 함 (예: 2005도977)")
    s = re.sub(r"\s+", "", _strip_controls(value))
    if not _CASE_NO.fullmatch(s):
        raise InputError("case_no: 사건번호 형식이 아님 (예: 2005도977, 2024두62738)")
    clean_keyword(s, "case_no")  # same PII guard as every other keyword
    return s


def parse_buchik(value):
    """'부칙' -> 0, '부칙 제2조' -> 2; anything else -> None (not a 부칙 reference)."""
    if not isinstance(value, str):
        return None
    m = _BUCHIK.fullmatch(_strip_controls(value))
    if not m:
        return None
    return int(m.group(1)) if m.group(1) else 0


def parse_addendum_no(value) -> str:
    """부칙 공포번호 (1-6 digits). Compared numerically, so 7929 matches DRF's '07929'."""
    if isinstance(value, int) and not isinstance(value, bool) and value > 0:
        value = str(value)
    if not isinstance(value, str) or not re.fullmatch(r"\d{1,6}", value) or int(value) == 0:
        raise InputError("addendum_no: 부칙 공포번호 숫자(1~6자리, 예: 19734)")
    return str(int(value))


MAX_OFFSET = 10_000_000


def parse_offset(value, field: str = "offset") -> int:
    """Non-negative int character offset (JSON integer only; bool and strings rejected)."""
    if isinstance(value, bool) or not isinstance(value, int) or not 0 <= value <= MAX_OFFSET:
        raise InputError(f"{field}: 0 이상 {MAX_OFFSET} 이하 정수")
    return value


def parse_domain(value) -> str:
    if value not in DOMAINS:
        raise InputError("domain: " + ", ".join(DOMAINS) + " 중 하나")
    return value
