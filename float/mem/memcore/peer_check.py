"""Check 1 of the peer messenger (`mem secret-check`): secrets and personal details.

Every peer message is checked right before it is sent and right after it arrives. This is the
first of two independent checks (the second is FloatPeerGuard in Swift). It reuses the note
rules (notes.secret_match: key formats, Korean `비번=값`, card numbers, long blobs, filled values)
and adds personal / internal details that must never leave the machine: phone numbers, e-mail
addresses, home and volume paths, internal host names, private addresses (IPv4 dotted, as one number,
IPv6 unique-local), MAC addresses, URLs other than plain public https ones, and plain random tokens
(long hex or base64 runs, "the password is ...").

Evasion is closed off before the patterns run: characters outside an allow-list (format, invisible,
combining, variation selectors, odd spaces) are refused outright, and the patterns also run on the
NFKC form, a de-obfuscated form (10[.]0[.]0[.]1) and a compact form (whitespace and dashes removed),
and on all texts of a message joined. FloatPeerGuard (check 2, Swift) applies the same rules; the
shared corpus tests/fixtures/peer_corpus.json is checked against both.

Only rule ids come out, never the matched text or where it sits.
"""
import ipaddress
import re
import unicodedata
from typing import Iterable, List, Optional

from .notes import secret_rule

# (rule id, pattern). Checked on the raw and the NFKC-normalized text.
_PII = [
    # Korean mobile numbers: 01x, then 3-4 and 4 digits, with dashes, spaces, dots or nothing between
    ("phone_kr", re.compile(r"(?<!\d)01[016789][ .-]?\d{3,4}[ .-]?\d{4}(?!\d)")),
    # +82 10 1234 5678, +82-10-1234-5678
    ("phone_intl_kr", re.compile(r"\+82[ .-]?\(?0?\)?1[016789][ .-]?\d{3,4}[ .-]?\d{4}(?!\d)")),
    # E.164: + and 8-15 digits, optional separators between groups
    ("phone_e164", re.compile(r"(?<![\w+])\+[1-9](?:[ .-]?\d){7,14}(?!\d)")),
    ("email", re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+")),
    ("path_users", re.compile(r"(?i)(?<![\w.])/users/[^\s/]+")),
    ("path_home", re.compile(r"(?<![\w.])/home/[^\s/]+")),
    ("path_tilde", re.compile(r"(?<![\w])~/")),
    ("path_volumes", re.compile(r"(?i)(?<![\w.])/volumes/[^\s/]+")),
    ("path_windows_users", re.compile(r"(?i)\b[a-z]:[\\/]+users[\\/]")),
    ("host_tailnet", re.compile(r"(?i)\b[a-z0-9-]+(?:\.[a-z0-9-]+)*\.ts\.net\b")),
    ("host_local", re.compile(r"(?i)\b[a-z0-9-]+(?:\.[a-z0-9-]+)*\.local\b")),
    ("host_internal", re.compile(r"(?i)\b[a-z0-9-]+(?:\.[a-z0-9-]+)*\.(?:internal|lan|corp|intranet|home\.arpa)\b")),
    ("mac_address", re.compile(r"(?i)\b[0-9a-f]{2}(?:[:-][0-9a-f]{2}){5}\b")),
]


# More phone shapes: 8 digits as 4-4 (not a year range like 2025-2026) and Korean landlines.
_PHONE_LOCAL = re.compile(r"(?<![\d.:/-])(\d{4})[ .-](\d{4})(?![\d.:/-])")
_PHONE_LANDLINE = re.compile(r"(?<![\d+])0(?:2|[3-6][1-5]|70|50[2-8])[ .-]?\d{3,4}[ .-]\d{4}(?!\d)")

_IPV4 = re.compile(r"(?<![\d.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![\d.])")
# A whole address written as one number (decimal or 0x hex): 3232235530 is 192.168.0.10.
_IP_DECIMAL = re.compile(r"(?<![\w.])(\d{8,10})(?![\w.])")
_IP_HEX = re.compile(r"(?i)(?<![\w.])0x([0-9a-f]{8})(?![\w.])")
# IPv6 unique-local (fc00::/7, Tailscale's fd7a:…), link-local (fe80::/10), loopback and v4-mapped.
_IPV6_PRIVATE = re.compile(r"(?i)(?<![0-9a-z:])(?:f[cd][0-9a-f]{2}|fe[89ab][0-9a-f]):[0-9a-f]{0,4}:"
                           r"|(?<![0-9a-z:])::1(?![0-9a-z:])|::ffff:\d")
# The same list on both checks (FloatPeerRules.privateNets in Swift).
_PRIVATE_NETS = [ipaddress.ip_network(n) for n in (
    "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24",
    "192.0.2.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "240.0.0.0/4")]
_URL = re.compile(r"(?i)\b([a-z][a-z0-9+.-]*)://([^\s<>\"']+)")

# Plain random tokens with no known prefix: 32+ hex characters (a 40-character git SHA is allowed), or a
# 32+ character base64 / url-safe run that mixes letters and digits like a generated key does.
_HEX_RUN = re.compile(r"(?<![0-9A-Fa-f])[0-9A-Fa-f]{32,}(?![0-9A-Fa-f])")
_B64_RUN = re.compile(r"[A-Za-z0-9+=_-]{32,}")
_UUID = re.compile(r"(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b")
_WEBHOOK = re.compile(r"\bwhsec_[A-Za-z0-9+/=]{16,}")
# "the password is hunter2", "api key: …" in English (Korean 비번은 … is a notes rule).
_KV_EN = re.compile(r"(?i)\b(?:password|passwd|passphrase|pass\s?code|pin(?:\s?code)?|secret(?:\s?key)?|token|api\s?key|"
                    r"access\s?key|private\s?key|credentials?)\s+(?:is|was|are|=|:)\s*[\"'“‘]?([^\s\"'”’,.;]{4,})")
_KV_EN_WORDS = {
    "valid", "invalid", "wrong", "correct", "incorrect", "expired", "missing", "required", "empty", "unset", "changed",
    "rotated", "stored", "saved", "fine", "okay", "same", "different", "still", "being", "here", "there", "already",
    "gone", "used", "safe", "secure", "hidden", "redacted", "masked", "shared", "leaked", "broken", "long", "short",
    "weak", "strong", "needed", "known", "unknown", "never", "always", "only", "also", "just", "what", "that", "this",
    "your", "their", "mine", "yours", "ours", "theirs", "none", "fixed", "reset", "revoked", "removed", "deleted",
}

# Obfuscated separators: 10[.]0[.]0[.]1, name(at)example.com, fd7a[:]…, "10 dot 0 dot 0 dot 1".
_DEOBFUSCATE = [
    (re.compile(r"(?i)\s*[\[({<]\s*(?:\.|dot|점)\s*[\])}>]\s*"), "."),
    (re.compile(r"(?i)\s*[\[({<]\s*(?:@|at|골뱅이)\s*[\])}>]\s*"), "@"),
    (re.compile(r"\s*[\[({<]\s*:\s*[\])}>]\s*"), ":"),
    (re.compile(r"(?i)(?<=\w)\s+dot\s+(?=\w)"), "."),
]
# Removed for the compact copy: whitespace (line breaks too) and dashes, so a value split by them joins up.
_SPLITTERS = re.compile(r"[\s\-‐-―−]+")
# Known key prefixes in the compact copy (no word boundary: compacting glues words together).
_SPLIT_KEYS = [
    re.compile(r"(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}"),
    re.compile(r"(?:AKIA|ASIA)[A-Z0-9]{16}"),
    re.compile(r"AIza[0-9A-Za-z_]{30,}"),
    re.compile(r"(?:live|test)_(?:sk|ck|gck|gsk)_[A-Za-z0-9]{10,}"),
    re.compile(r"(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{10,}"),
    re.compile(r"whsec_[A-Za-z0-9+/=]{16,}"),
    re.compile(r"eyJ[A-Za-z0-9_]{8,}\.[A-Za-z0-9_]{8,}"),
]
# sk… and xox… only when the tail looks generated (compacted English can start with "sk" too).
_SPLIT_RANDOM = [re.compile(r"sk[A-Za-z0-9_]{32,}"), re.compile(r"(?:xox[abeprs]|xapp)[A-Za-z0-9]{16,}")]

# Characters that never belong in a collaboration message, by number (the rest go by Unicode category).
_BIDI = {0x061C, 0x200E, 0x200F} | set(range(0x202A, 0x202F)) | set(range(0x2066, 0x206A))
_INVISIBLE = {0x034F, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180E, 0x2800, 0x3164, 0xFEFF, 0xFFA0} \
    | set(range(0x200B, 0x200E)) | set(range(0x2060, 0x2065))


def char_rule(text: str) -> Optional[str]:
    """Allow-list on the text as sent (not normalized, so a combining mark cannot hide by composing): line feed and the ordinary space are the only control or space characters;
    no format (Cf), private-use, unassigned, separator, combining-mark or variation-selector characters, no
    braille blank or Hangul fillers. Mirrors FloatPeerGuard.characterRule."""
    for ch in text:
        cp = ord(ch)
        if ch in ("\n", " "):
            continue
        if cp in _BIDI:
            return "char_bidi"
        if 0xE0000 <= cp <= 0xE007F:
            return "char_tag"
        if 0xFE00 <= cp <= 0xFE0F or 0xE0100 <= cp <= 0xE01EF:
            return "char_variation"
        if cp in _INVISIBLE:
            return "char_invisible"
        cat = unicodedata.category(ch)
        if cat in ("Cc", "Cs", "Zl", "Zp"):
            return "char_control"
        if cat == "Co":
            return "char_private_use"
        if cat == "Cn":
            return "char_unassigned"
        if cat == "Cf":
            return "char_format"
        if cat == "Zs":
            return "char_space"
        if cat in ("Mn", "Me"):
            return "char_combining"
    return None


def _is_private_v4(value: int) -> bool:
    ip = ipaddress.ip_address(value)
    return any(ip in net for net in _PRIVATE_NETS)


def _private_ip(text: str) -> bool:
    for m in _IPV4.finditer(text):
        parts = [int(g) for g in m.groups()]
        if any(p > 255 for p in parts):
            continue
        if _is_private_v4((parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]):
            return True
    return False


def _ip_number(text: str) -> bool:
    for m in _IP_DECIMAL.finditer(text):
        value = int(m.group(1))
        if value <= 0xFFFFFFFF and _is_private_v4(value):
            return True
    return any(_is_private_v4(int(m.group(1), 16)) for m in _IP_HEX.finditer(text))


def _url_rule(text: str) -> Optional[str]:
    """Only plain public https:// URLs: no other scheme, no query, no fragment, no user info."""
    for m in _URL.finditer(text):
        scheme, rest = m.group(1).lower(), m.group(2)
        if scheme != "https":
            return "url_scheme"
        if "?" in rest or "#" in rest:
            return "url_query"
        if "@" in rest.split("/", 1)[0]:
            return "url_credentials"
    return None


def _generated(run: str) -> bool:
    """Looks machine-made: 4+ digits, 4+ letters and 3+ switches between letters and digits."""
    digits = sum(c.isdigit() for c in run)
    letters = sum(c.isascii() and c.isalpha() for c in run)
    switches = sum(1 for a, b in zip(run, run[1:]) if (a.isdigit() and b.isalpha()) or (a.isalpha() and b.isdigit()))
    return digits >= 4 and letters >= 4 and switches >= 3


def _hex_token(text: str) -> bool:
    return any(len(m.group(0)) != 40 for m in _HEX_RUN.finditer(text))


def _b64_token(text: str) -> bool:
    for m in _B64_RUN.finditer(_UUID.sub(" ", text)):
        run = m.group(0)
        if all(c in "0123456789abcdefABCDEF" for c in run):
            continue  # hex runs are _hex_token's
        if _generated(run):
            return True
    return False


def _kv_english(text: str) -> bool:
    return any(m.group(1).lower() not in _KV_EN_WORDS for m in _KV_EN.finditer(text))


def _phone_more(text: str) -> Optional[str]:
    for m in _PHONE_LOCAL.finditer(text):
        a, b = m.group(1), m.group(2)
        if not (a[:2] in ("19", "20") and b[:2] in ("19", "20")):
            return "phone_local"
    return "phone_landline" if _PHONE_LANDLINE.search(text) else None


def pii_rule(text: str) -> Optional[str]:
    for name, pat in _PII:
        if pat.search(text):
            return name
    phone = _phone_more(text)
    if phone:
        return phone
    if _private_ip(text) or _ip_number(text):
        return "private_ip"
    if _IPV6_PRIVATE.search(text):
        return "ipv6_private"
    return _url_rule(text)


def token_rule(text: str) -> Optional[str]:
    if _WEBHOOK.search(text):
        return "webhook_secret"
    if _kv_english(text):
        return "kv_secret_en"
    if _hex_token(_UUID.sub(" ", text)):
        return "token_hex"
    if _b64_token(text):
        return "token_b64"
    return None


def deobfuscate(text: str) -> str:
    for pat, repl in _DEOBFUSCATE:
        text = pat.sub(repl, text)
    return text


def compact(text: str) -> str:
    """Whitespace and dashes removed (UUIDs dropped first, they are not values)."""
    return _SPLITTERS.sub("", _UUID.sub(" ", text))


def compact_rule(text: str) -> Optional[str]:
    """Rules for the compact copy: known key prefixes, personal details and hex tokens split by spaces or dashes."""
    if any(p.search(text) for p in _SPLIT_KEYS):
        return "split_key"
    for p in _SPLIT_RANDOM:
        if any(_generated(m.group(0)) for m in p.finditer(text)):
            return "split_key"
    if _hex_token(text):
        return "split_key"
    return pii_rule(text)


def text_rule(text: str, secrets: List[str]) -> Optional[str]:
    rule = char_rule(text)
    if rule:
        return rule
    normalized = unicodedata.normalize("NFKC", text)
    plain = deobfuscate(normalized)
    for form in dict.fromkeys([text, normalized, plain]):
        rule = secret_rule(form, secrets) or pii_rule(form) or token_rule(form)
        if rule:
            return rule
    return compact_rule(compact(plain))


def check(texts: Iterable[str], secrets: Iterable[str] = ()) -> Optional[str]:
    """The first rule id any text breaks, or None when all pass. Each text and all of them joined by a line break
    are checked (a value split between title and body joins up), each as written, NFKC-normalized (full-width
    look-alikes), de-obfuscated (10[.]0[.]0[.]1) and compacted (whitespace and dashes removed)."""
    secrets = [s for s in secrets if s]
    texts = [t for t in texts if t]
    if len(texts) > 1:
        texts.append("\n".join(texts))
    for text in texts:
        rule = text_rule(text, secrets)
        if rule:
            return rule
    return None
