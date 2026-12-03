"""HTTP access to 법제처 DRF only. Hard allowlist, HTTPS only, guarded redirects, no proxies,
timeout + size cap, OC key masking everywhere."""
from __future__ import annotations

import hashlib
import json
import logging
import os
import re
import ssl
import time
import urllib.error
import urllib.parse
import urllib.request

log = logging.getLogger("legal_mcp.net")

USER_AGENT = "FloatLegalMCP/1.0"
BASE_URL = "https://www.law.go.kr/DRF/"
ALLOWED_HOSTS = frozenset({"www.law.go.kr", "law.go.kr"})
ALLOWED_PATHS = frozenset({"/DRF/lawSearch.do", "/DRF/lawService.do"})
ENDPOINTS = {"search": "lawSearch.do", "service": "lawService.do"}
TIMEOUT_SEC = 15          # per socket operation
TOTAL_DEADLINE_SEC = 30   # whole request incl. body read
CHUNK = 64 * 1024
MAX_BYTES = 2 * 1024 * 1024
KEY_ENV = "LAW_OC"
KEY_FILE_ENV = "LAW_OC_FILE"
MAX_KEY_FILE_BYTES = 65536
MIN_KEY_LEN_FOR_BODY_MASK = 4  # shorter keys are masked only as whole tokens (avoid mangling ordinary text)

_OC_PARAM = re.compile(r"(?i)(\bOC(?:=|%3D))[^&\s\"'<>]*")


class BlockedURL(Exception):
    """URL is outside the allowlist. Raised before any network activity."""


class FetchError(Exception):
    """Network/HTTP/format failure. Message is already masked."""


class MissingKey(Exception):
    """LAW_OC / LAW_OC_FILE is not set, or the key file is missing/empty/unreadable."""


def _read_key_file(path: str) -> str:
    if not os.path.isabs(path):
        raise MissingKey(f"LAW_OC_FILE은 절대경로여야 함 ({path})")
    try:
        with open(path, encoding="utf-8") as f:
            k = f.read(MAX_KEY_FILE_BYTES).strip()
    except (OSError, UnicodeDecodeError):
        raise MissingKey(f"LAW_OC_FILE을 읽을 수 없음 ({path})") from None
    if not k:
        raise MissingKey(f"LAW_OC_FILE이 비어 있음 ({path})")
    return k


def resolve_key() -> str:
    """Read the OC key from LAW_OC_FILE (if set) or LAW_OC. Raises MissingKey on failure."""
    key_file = os.environ.get(KEY_FILE_ENV, "").strip()
    if key_file:
        return _read_key_file(key_file)
    k = os.environ.get(KEY_ENV, "").strip()
    if not k:
        raise MissingKey(
            "LAW_OC 환경변수가 없음 — open.law.go.kr에서 받은 OC 값을 LAW_OC 또는 LAW_OC_FILE로 설정한 뒤 서버를 다시 띄워")
    return k


def current_key() -> str:
    """Best-effort current key for masking (never raises)."""
    try:
        return resolve_key()
    except MissingKey:
        return ""


def mask(text, key: str | None = None) -> str:
    """Mask OC=... query values and any literal occurrence of the key (plain or URL-encoded)."""
    s = str(text)
    s = _OC_PARAM.sub(lambda m: m.group(1) + "***", s)
    k = key if key is not None else current_key()
    if not k:
        return s
    for variant in {k, urllib.parse.quote(k, safe=""), urllib.parse.quote_plus(k)}:
        if not variant:
            continue
        if len(variant) >= MIN_KEY_LEN_FOR_BODY_MASK:
            s = s.replace(variant, "***")
        else:
            # A short key is still masked, but only as a whole token so ordinary words that contain it survive.
            s = re.sub(rf"(?<![A-Za-z0-9]){re.escape(variant)}(?![A-Za-z0-9])", "***", s)
    return s


class MaskingFilter(logging.Filter):
    """Logging filter that masks the key in every record (message + args)."""

    def filter(self, record: logging.LogRecord) -> bool:
        try:
            msg = record.getMessage()
        except Exception:  # noqa: BLE001 - never let logging crash the server
            msg = str(record.msg)
        record.msg = mask(msg)
        record.args = ()
        if record.exc_info:
            import traceback
            record.exc_text = mask("".join(traceback.format_exception(*record.exc_info)))
            record.exc_info = None
        return True


def assert_allowed(url: str) -> None:
    """Raise BlockedURL unless url is https://{allowed host}[:443]/DRF/{lawSearch,lawService}.do."""
    if not isinstance(url, str) or not url.isascii() or any(c.isspace() or ord(c) < 33 or ord(c) == 127 for c in url):
        raise BlockedURL("URL에 공백·제어문자·비ASCII 문자가 있음")
    try:
        parts = urllib.parse.urlsplit(url)
        port = parts.port
    except ValueError:
        raise BlockedURL("URL 파싱 실패") from None
    if parts.scheme != "https":
        raise BlockedURL(f"https만 허용 (scheme={parts.scheme or '-'})")
    if parts.username is not None or parts.password is not None or "@" in parts.netloc:
        raise BlockedURL("URL에 사용자 정보가 있음")
    host = (parts.hostname or "").lower()
    if host not in ALLOWED_HOSTS:
        raise BlockedURL(f"허용되지 않은 호스트: {host or '-'}")
    if port not in (None, 443):
        raise BlockedURL(f"허용되지 않은 포트: {port}")
    if parts.netloc.lower() not in ALLOWED_HOSTS | {h + ":443" for h in ALLOWED_HOSTS}:
        raise BlockedURL("호스트 표기가 허용 형식과 다름")
    if parts.path not in ALLOWED_PATHS:
        raise BlockedURL(f"허용되지 않은 경로: {parts.path or '-'}")


class GuardedRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Follows a redirect only if the new URL passes the same allowlist."""

    max_redirections = 3

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        newurl = urllib.parse.urljoin(req.full_url, newurl)
        try:
            assert_allowed(newurl)
        except BlockedURL as e:
            raise BlockedURL(f"리다이렉트 차단: {e} → {mask(newurl)}") from None
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def tls_context() -> ssl.SSLContext:
    """Default verifying context, but never write TLS secrets to SSLKEYLOGFILE (they would expose OC)."""
    ctx = ssl.create_default_context()
    ctx.keylog_filename = None
    return ctx


def build_opener(https_handler: urllib.request.BaseHandler | None = None) -> urllib.request.OpenerDirector:
    """Minimal opener: HTTPS + guarded redirects + error processing. No proxy/http/ftp/file/data handlers."""
    opener = urllib.request.OpenerDirector()
    ctx = tls_context()
    for h in (
        https_handler or urllib.request.HTTPSHandler(context=ctx),
        GuardedRedirectHandler(),
        urllib.request.HTTPDefaultErrorHandler(),
        urllib.request.HTTPErrorProcessor(),
    ):
        opener.add_handler(h)
    return opener


def fetch_url(url: str, opener=None, timeout: float = TIMEOUT_SEC, max_bytes: int = MAX_BYTES,
              total_deadline: float = TOTAL_DEADLINE_SEC) -> bytes:
    """GET url after the allowlist check. Errors come back as masked FetchError/BlockedURL."""
    assert_allowed(url)  # before anything touches the network
    opener = opener or build_opener()
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    start = time.monotonic()
    try:
        with opener.open(req, timeout=timeout) as resp:
            final = resp.geturl() if hasattr(resp, "geturl") else url
            assert_allowed(final)
            body = _read_capped(resp, max_bytes, start, total_deadline, url)
    except (BlockedURL, FetchError):
        raise
    except urllib.error.HTTPError as e:
        raise FetchError(f"HTTP {e.code} — {mask(url)}") from None
    except urllib.error.URLError as e:
        raise FetchError(f"연결 실패({mask(getattr(e, 'reason', ''))}) — {mask(url)}") from None
    except (TimeoutError, OSError) as e:
        raise FetchError(f"네트워크 오류({type(e).__name__}) — {mask(url)}") from None
    if len(body) > max_bytes:
        raise FetchError(f"응답이 {max_bytes} 바이트 상한 초과 — {mask(url)}")
    return body


def _read_capped(resp, max_bytes: int, start: float, total_deadline: float, url: str) -> bytes:
    """Read in chunks; stop at max_bytes+1 or when the overall deadline passes (slow-drip guard)."""
    buf = bytearray()
    while len(buf) <= max_bytes:
        if time.monotonic() - start > total_deadline:
            raise FetchError(f"전체 {total_deadline}초 제한 초과 — {mask(url)}")
        chunk = resp.read(min(CHUNK, max_bytes + 1 - len(buf)))
        if not chunk:
            break
        buf += chunk
    return bytes(buf)


class DrfClient:
    """Calls DRF endpoints. The key is read from LAW_OC_FILE or LAW_OC unless given; it is never stored in repr."""

    def __init__(self, key: str | None = None, opener=None, timeout: float = TIMEOUT_SEC):
        # Closure keeps an explicit key out of vars()/repr; None means "read LAW_OC_FILE/LAW_OC at call time".
        self._explicit_key = (lambda: key)
        self._opener = opener
        self._timeout = timeout

    def __repr__(self) -> str:
        return "DrfClient(key=***)"

    def _key(self) -> str:
        explicit = self._explicit_key()
        if explicit is not None:
            if not explicit:
                raise MissingKey(
                    "LAW_OC 환경변수가 없음 — open.law.go.kr에서 받은 OC 값을 LAW_OC 또는 LAW_OC_FILE로 설정한 뒤 서버를 다시 띄워")
            return explicit
        return resolve_key()

    def masked_url(self, endpoint: str, params: dict) -> str:
        return self._url(endpoint, params, "***")

    def _url(self, endpoint: str, params: dict, key: str) -> str:
        if endpoint not in ENDPOINTS:
            raise BlockedURL(f"알 수 없는 엔드포인트: {endpoint}")
        q = {"OC": key, **params, "type": "JSON"}
        return BASE_URL + ENDPOINTS[endpoint] + "?" + urllib.parse.urlencode(q, safe="~,*")

    def get_json(self, endpoint: str, params: dict):
        """Returns (data, masked_url, sha256_hex)."""
        key = self._key()
        shown = mask(self._url(endpoint, params, "***"), key)
        url = self._url(endpoint, params, key)
        log.info("GET %s", shown)
        try:
            body = fetch_url(url, opener=self._opener, timeout=self._timeout)
        except (BlockedURL, FetchError) as e:
            raise type(e)(mask(str(e), key)) from None
        digest = hashlib.sha256(body).hexdigest()
        try:
            data = json.loads(body.decode("utf-8-sig"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            head = mask(body[:200].decode("utf-8", "replace"), key)
            raise FetchError(
                f"응답이 JSON이 아님 (OC 미승인·IP 미등록·대상 오류일 수 있음) — {shown} — 앞부분: {head!r}"
            ) from None
        return data, shown, digest
