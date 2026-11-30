"""Shared paths and small helpers. Secrets live only under ~/.config/free-llm (mode 600)."""
from __future__ import annotations

import os
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONFIG_DIR = Path(os.environ.get("FLH_CONFIG_DIR", Path.home() / ".config" / "free-llm"))
DATA_DIR = Path(os.environ.get("FLH_DATA_DIR", Path.home() / ".local" / "share" / "free-llm"))
KEYS_ENV = CONFIG_DIR / "keys.env"
ROUTER_ENV = CONFIG_DIR / "freellmapi.env"
ROUTER_CONFIG = CONFIG_DIR / "freellmapi.config.json"
ROUTER_DB = DATA_DIR / "freellmapi.db"
LEDGER_DB = DATA_DIR / "ledger.db"
PROVIDERS_YAML = ROOT / "config" / "providers.yaml"
PORT = int(os.environ.get("FLH_PORT", "3001"))
BASE_URL = f"http://127.0.0.1:{PORT}"


def read_env_file(path: Path) -> dict[str, str]:
    """Parse KEY=value lines. Values are returned to the caller and never logged here."""
    out: dict[str, str] = {}
    if not path.exists():
        return out
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        out[k.strip().removeprefix("export ").strip()] = v.strip()
    return out


def write_private(path: Path, text: str) -> None:
    """Write a file readable only by this user (0600), creating the parent dir 0700."""
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.chmod(path, 0o600)
