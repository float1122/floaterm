"""Check 1 of the peer messenger (`mem secret-check`): secrets and personal details.

Every peer message is checked right before it is sent and right after it arrives. This is the
first of two independent checks (the second is FloatPeerGuard in Swift). It reuses the note
rules (notes.secret_match: key formats, Korean `비번=값`, card numbers, long blobs, filled values)
and adds personal / internal details that must never leave the machine: phone numbers, e-mail
addresses, home and volume paths, internal host names, private addresses, MAC addresses, and
URLs other than plain public https ones.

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

_IPV4 = re.compile(r"(?<![\d.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![\d.])")
_URL = re.compile(r"(?i)\b([a-z][a-z0-9+.-]*)://([^\s<>\"']+)")
_TAILNET = ipaddress.ip_network("100.64.0.0/10")


def _private_ip(text: str) -> bool:
    for m in _IPV4.finditer(text):
        parts = [int(g) for g in m.groups()]
        if any(p > 255 for p in parts):
            continue
        ip = ipaddress.ip_address(".".join(map(str, parts)))
        if ip.is_private or ip.is_loopback or ip.is_link_local or ip in _TAILNET:
            return True
    return False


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


def pii_rule(text: str) -> Optional[str]:
    for name, pat in _PII:
        if pat.search(text):
            return name
    if _private_ip(text):
        return "private_ip"
    return _url_rule(text)


def check(texts: Iterable[str], secrets: Iterable[str] = ()) -> Optional[str]:
    """The first rule id any text breaks, or None when all pass. Raw and NFKC forms are both checked,
    so full-width or compatibility look-alikes cannot slip a value past the patterns."""
    secrets = [s for s in secrets if s]
    for text in texts:
        if not text:
            continue
        forms: List[str] = [text]
        normalized = unicodedata.normalize("NFKC", text)
        if normalized != text:
            forms.append(normalized)
        for form in forms:
            rule = secret_rule(form, secrets) or pii_rule(form)
            if rule:
                return rule
    return None
