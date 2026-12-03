"""MCP stdio transport: newline-delimited JSON-RPC 2.0 on stdin/stdout. Logs go to stderr only."""
from __future__ import annotations

import json
import logging
import sys

from . import __version__
from .audit import AuditLog
from .net import DrfClient, MaskingFilter, mask
from .tools import TOOLS, UnknownTool, call_tool

PROTOCOL_VERSION = "2025-06-18"
MAX_LINE_CHARS = 1_000_000  # longer stdin lines are rejected (and drained) without parsing
SERVER_INFO = {"name": "float-legal-mcp", "version": __version__}
INSTRUCTIONS = ("법제처 국가법령정보센터 DRF 읽기 전용 도구. 질의에는 법령명·조문번호·키워드만 넣는다 "
                "(사실관계·개인정보 금지). 결과의 원문을 그대로 인용하고 시행일·출처 URL을 함께 기록한다.")

PARSE_ERROR, INVALID_REQUEST, METHOD_NOT_FOUND, INVALID_PARAMS, INTERNAL_ERROR = -32700, -32600, -32601, -32602, -32603

log = logging.getLogger("legal_mcp.server")


def _error(id_, code: int, message: str) -> dict:
    return {"jsonrpc": "2.0", "id": id_, "error": {"code": code, "message": mask(message)}}


def _ok(id_, result) -> dict:
    return {"jsonrpc": "2.0", "id": id_, "result": result}


class Server:
    def __init__(self, client=None, audit=None):
        self.client = client or DrfClient()
        self.audit = audit or AuditLog()

    def handle(self, msg):
        """Return a response dict, or None for notifications / responses."""
        if not isinstance(msg, dict):
            return _error(None, INVALID_REQUEST, "요청은 JSON 객체여야 함 (batch 미지원)")
        id_ = msg.get("id")
        if "id" in msg and (isinstance(id_, bool) or not isinstance(id_, (str, int, type(None)))):
            return _error(None, INVALID_REQUEST, "id는 문자열·정수여야 함")
        if msg.get("jsonrpc") != "2.0" or not isinstance(msg.get("method"), str):
            if "method" not in msg and ("result" in msg or "error" in msg):
                return None  # a response from the client; we never send requests, ignore
            return _error(id_ if isinstance(id_, (str, int)) else None, INVALID_REQUEST, "잘못된 JSON-RPC 요청")
        method, params = msg["method"], msg.get("params", {})
        is_notification = "id" not in msg
        if is_notification:
            if method not in ("notifications/initialized", "notifications/cancelled"):
                log.debug("ignored notification %s", method)
            return None
        try:
            return _ok(id_, self._dispatch(method, params))
        except _RpcError as e:
            return _error(id_, e.code, e.message)
        except Exception as e:  # noqa: BLE001
            log.error("internal error in %s: %s", method, mask(e))
            return _error(id_, INTERNAL_ERROR, f"내부 오류 ({type(e).__name__})")

    def _dispatch(self, method: str, params):
        if method == "initialize":
            return {"protocolVersion": PROTOCOL_VERSION,
                    "capabilities": {"tools": {"listChanged": False}},
                    "serverInfo": SERVER_INFO,
                    "instructions": INSTRUCTIONS}
        if method == "ping":
            return {}
        if method == "tools/list":
            return {"tools": TOOLS}
        if method == "tools/call":
            if not isinstance(params, dict) or not isinstance(params.get("name"), str):
                raise _RpcError(INVALID_PARAMS, "params.name(문자열)이 필요함")
            try:
                return call_tool(params["name"], params.get("arguments", {}), self.client, self.audit)
            except UnknownTool:
                raise _RpcError(INVALID_PARAMS, f"알 수 없는 도구: {params['name'][:40]}") from None
        raise _RpcError(METHOD_NOT_FOUND, f"지원하지 않는 메서드: {method[:60]}")


class _RpcError(Exception):
    def __init__(self, code: int, message: str):
        super().__init__(message)
        self.code, self.message = code, message


def _setup_logging() -> None:
    handler = logging.StreamHandler(sys.stderr)
    handler.addFilter(MaskingFilter())
    handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(name)s: %(message)s"))
    root = logging.getLogger()
    root.handlers[:] = [handler]
    root.setLevel(logging.INFO)


def _dump(resp: dict) -> str:
    # ensure_ascii: stdout stays pure ASCII JSON even if a request echoed a lone surrogate.
    return json.dumps(resp, ensure_ascii=True)


def _handle_line(server: Server, line: str):
    try:
        msg = json.loads(line)
    except (json.JSONDecodeError, RecursionError, ValueError):
        return _error(None, PARSE_ERROR, "JSON 파싱 실패")
    try:
        return server.handle(msg)
    except Exception as e:  # noqa: BLE001 - one bad line must never stop the server
        log.error("unhandled error: %s", mask(type(e).__name__))
        return _error(None, INTERNAL_ERROR, "내부 오류")


def _read_lines(stdin):
    """Yield (line, too_long). Lines over MAX_LINE_CHARS are drained and reported, never buffered whole."""
    while True:
        line = stdin.readline(MAX_LINE_CHARS + 1)
        if not line:
            return
        if len(line) > MAX_LINE_CHARS and not line.endswith("\n"):
            while True:
                rest = stdin.readline(MAX_LINE_CHARS)
                if not rest or rest.endswith("\n"):
                    break
            yield "", True
            continue
        yield line, False


def serve(stdin=None, stdout=None) -> int:
    _setup_logging()
    if stdin is None:
        sys.stdin.reconfigure(encoding="utf-8", errors="replace")
        stdin = sys.stdin
    stdout = stdout or sys.stdout
    try:
        server = Server()
    except ValueError as e:  # e.g. LEGAL_MCP_LOG_DIR outside the repo
        log.error("시작 거부: %s", mask(e))
        return 2
    log.info("float-legal-mcp %s started (stdio)", __version__)
    for raw, too_long in _read_lines(stdin):
        if too_long:
            resp = _error(None, INVALID_REQUEST, f"한 줄이 {MAX_LINE_CHARS}자를 넘어 거부함")
        else:
            line = raw.strip()
            if not line:
                continue
            resp = _handle_line(server, line)
        if resp is None:
            continue
        try:
            out = _dump(resp)
        except (ValueError, TypeError, RecursionError):
            out = _dump(_error(None, INTERNAL_ERROR, "응답 직렬화 실패"))
        stdout.write(out + "\n")
        stdout.flush()
    log.info("stdin closed, exiting")
    return 0
