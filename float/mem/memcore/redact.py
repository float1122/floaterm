"""Conservative secret redaction applied before anything is stored."""
import re

MASK = "[REDACTED]"

# (name, pattern) — order matters: specific formats first, generic key=value last.
_PATTERNS = [
    ("private_key", re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z ]*PRIVATE KEY-----|$)")),
    ("jwt", re.compile(r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}")),
    ("anthropic", re.compile(r"\bsk-ant-[A-Za-z0-9_-]{16,}")),
    ("openai", re.compile(r"\bsk-(proj-|live-|test-)?[A-Za-z0-9_-]{20,}")),
    ("toss", re.compile(r"\b(live|test)_(sk|ck|gck|gsk)_[A-Za-z0-9]{10,}")),
    ("stripe", re.compile(r"\b(sk|rk|pk)_(live|test)_[A-Za-z0-9]{10,}")),
    ("aws_key_id", re.compile(r"\b(AKIA|ASIA)[A-Z0-9]{16}\b")),
    ("github", re.compile(r"\b(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}|\bgithub_pat_[A-Za-z0-9_]{20,}")),
    ("slack", re.compile(r"\bxox[abeprs]-[A-Za-z0-9-]{10,}|\bxapp-[A-Za-z0-9-]{10,}")),
    ("google", re.compile(r"\bAIza[0-9A-Za-z_-]{30,}")),
    # bot tokens also sit glued to "bot" in API URLs (…/bot123456789:AA…/sendMessage), where \b never matches
    ("telegram_bot", re.compile(r"(?:(?<=bot)|\b)\d{8,10}:[A-Za-z0-9_-]{30,40}(?![A-Za-z0-9_-])")),
    ("bearer", re.compile(r"(?i)\b(bearer)\s+[A-Za-z0-9._~+/=-]{16,}")),
    ("basic_auth", re.compile(r"(?i)\b(basic)\s+[A-Za-z0-9+/=]{12,}")),
    ("env_secret", re.compile(r"\b([A-Z0-9_]*(?:SECRET|TOKEN|PASSWORD|PASSWD|_KEY|APIKEY)[A-Z0-9_]*\s*=\s*[\"']?)([^\s\"']{4,})")),
    ("url_credentials", re.compile(r"(?i)\b([a-z][a-z0-9+.-]*://)[^\s:/@]+:[^\s@/]+@")),
    # key = value / key: value for secret-ish names (English + Korean).
    ("kv_secret", re.compile(
        r"(?i)((?:api[_-]?key|secret(?:[_-]?key)?|access[_-]?token|refresh[_-]?token|auth[_-]?token|token|password|passwd|pwd|"
        r"client[_-]?secret|private[_-]?key|비밀번호|비번|패스워드|시크릿|보안\s?키|api\s?키)[\"']?(?:\s*[:=]|(?<=[호번드릿키])(?:은|는|이|가)?\s)\s*[\"']?)"
        r"([^\s\"',;]{5,})")),
]

_CARD = re.compile(r"\b(?:\d[ -]?){13,19}\b")


def _luhn_ok(digits: str) -> bool:
    total, alt = 0, False
    for ch in reversed(digits):
        d = ord(ch) - 48
        if alt:
            d *= 2
            if d > 9:
                d -= 9
        total += d
        alt = not alt
    return total % 10 == 0


def _card_sub(m: "re.Match[str]") -> str:
    digits = re.sub(r"\D", "", m.group(0))
    if 13 <= len(digits) <= 19 and _luhn_ok(digits) and len(set(digits)) > 1:
        return MASK
    return m.group(0)


def redact(text: str) -> str:
    """Return text with anything secret-looking replaced by [REDACTED]."""
    if not text:
        return text
    out = text
    for name, pat in _PATTERNS:
        if name in ("kv_secret", "env_secret"):
            out = pat.sub(lambda m: m.group(1) + MASK, out)
        elif name in ("bearer", "basic_auth"):
            out = pat.sub(lambda m: m.group(1) + " " + MASK, out)
        elif name == "url_credentials":
            out = pat.sub(lambda m: m.group(1) + MASK + "@", out)
        else:
            out = pat.sub(MASK, out)
    return _CARD.sub(_card_sub, out)
