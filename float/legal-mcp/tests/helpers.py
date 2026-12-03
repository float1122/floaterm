"""Shared test helpers: fake opener that serves hand-made fixtures (no network)."""
from __future__ import annotations

import io
import os
import tempfile
import urllib.parse
from pathlib import Path

FIXTURES = Path(__file__).parent / "fixtures"
ROOT = Path(__file__).resolve().parent.parent
LOGS = ROOT / "logs"


def log_tmpdir() -> tempfile.TemporaryDirectory:
    """Temp audit-log dir INSIDE legal-mcp/logs (the audit log refuses directories outside the repo)."""
    LOGS.mkdir(mode=0o700, exist_ok=True)
    return tempfile.TemporaryDirectory(dir=str(LOGS))
FAKE_KEY = "fakeOCkey9Zq7"
AT = chr(64)  # avoid storing literal email-like strings in the repo


def load_fixture(name: str, key: str = FAKE_KEY) -> bytes:
    text = (FIXTURES / name).read_text(encoding="utf-8")
    return text.replace("__OC__", key).encode("utf-8")


class FakeResponse(io.BytesIO):
    def __init__(self, body: bytes, url: str, status: int = 200):
        super().__init__(body)
        self.status = status
        self._url = url
        self.headers = {"Content-Type": "application/json;charset=UTF-8"}

    def geturl(self) -> str:
        return self._url

    def getcode(self) -> int:
        return self.status


# (endpoint, target) -> fixture file
ROUTES = {
    # Real shapes captured 2026-10-21 (OC masked) where available; handmade only where none exists.
    ("lawSearch.do", "law"): "law_search_minbeop.real.json",
    ("lawSearch.do", "eflaw"): "eflaw_banmun_versions.real.json",
    ("lawService.do", "eflaw"): "eflaw_service_banmun_2.real.json",
    ("lawService.do", "lsJoHstInf"): "jo_history_banmun_2.real.json",
    ("lawSearch.do", "prec"): "prec_search_dadangye.real.json",
    ("lawService.do", "prec"): "prec_service_sample.handmade.json",
    ("lawService.do", "ftc"): "ftc_service_sample.handmade.json",
    ("lawSearch.do", "admrul"): "admrul_search_teuksu.real.json",
    ("lawService.do", "admrul"): "admrul_service_teuksu.real.json",
}


class FakeOpener:
    """Stands in for urllib's OpenerDirector. Records every URL it is asked to open."""

    def __init__(self, routes=None, key: str = FAKE_KEY, override: bytes | None = None):
        self.routes = routes or ROUTES
        self.key = key
        self.override = override
        self.calls: list[str] = []

    def open(self, req, timeout=None):
        url = req.full_url if hasattr(req, "full_url") else str(req)
        self.calls.append(url)
        if self.override is not None:
            return FakeResponse(self.override, url)
        parts = urllib.parse.urlsplit(url)
        endpoint = parts.path.rsplit("/", 1)[-1]
        target = urllib.parse.parse_qs(parts.query).get("target", [""])[0]
        name = self.routes[(endpoint, target)]
        return FakeResponse(load_fixture(name, self.key), url)


def env_without_key() -> dict:
    env = dict(os.environ)
    env.pop("LAW_OC", None)
    env.pop("LAW_OC_FILE", None)
    return env
