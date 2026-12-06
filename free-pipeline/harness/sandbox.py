"""Sandbox for anything the free (untrusted) models run: Claude Code itself and their tests.

macOS sandbox-exec profile from session/sandbox.sb.in: the real home is unreadable except the
work repo, the fake HOME, the claude install and the shared Python env; outbound network is
only the local router port. Plus a minimal environment (PATH + fake HOME).

  python -m harness.sandbox render REPO PORT     -> prints the profile
  python -m harness.sandbox settings             -> prints session settings.json with absolute denies
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

from harness.paths import DATA_DIR, ROOT

HOME = Path.home()
FAKE_HOME = DATA_DIR / "homes" / "_harness"   # harness-run tests; sessions get homes/<repo-id>
RO_DIR = DATA_DIR / "ro"   # gate + wait-mail: readable, never writable from the sandbox
PY_BIN = DATA_DIR / "py" / "bin"
SECRET_DIRS = [HOME / ".config", HOME / ".ssh", HOME / ".aws", HOME / ".gnupg", HOME / ".claude",
               HOME / ".claude-profiles", HOME / ".codex", HOME / "Library" / "Keychains"]


def python_base() -> Path:
    """Install prefix of the interpreter behind the shared venv (its python is a symlink there)."""
    real = (PY_BIN / "python").resolve()
    return real.parent.parent


def render(repo: Path, port: int, fake_home: Path | None = None) -> str:
    tpl = (ROOT / "session" / "sandbox.sb.in").read_text()
    for k, v in {"@HOME@": HOME, "@REPO@": Path(repo).resolve(), "@FAKE_HOME@": Path(fake_home or FAKE_HOME), "@RO@": RO_DIR,
                 "@DATA@": DATA_DIR, "@PORT@": port, "@PYBASE@": python_base()}.items():
        tpl = tpl.replace(k, str(v))
    return tpl


TMP = FAKE_HOME / "tmp"


def minimal_env() -> dict[str, str]:
    TMP.mkdir(parents=True, exist_ok=True)
    return {"PATH": f"{PY_BIN}:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(FAKE_HOME), "LANG": "en_US.UTF-8",
            "TMPDIR": str(TMP), "DEVELOPER_DIR": "/Library/Developer/CommandLineTools"}


def wrap(cmd: list[str], repo: Path, port: int, profile_path: Path) -> list[str]:
    profile_path.write_text(render(repo, port))
    return ["/usr/bin/sandbox-exec", "-f", str(profile_path), *cmd]


def settings() -> dict:
    """Session settings with deny rules on absolute real-home paths (`//` = filesystem root)."""
    raw = (ROOT / "session" / "settings.json").read_text().replace("__HOME__", str(Path.home()))
    base = json.loads(raw)
    deny = list(base["permissions"].get("deny", []))
    for d in SECRET_DIRS:
        for tool in ("Read", "Edit"):
            deny.append(f"{tool}(/{d}/**)")
        deny.append(f"Bash(*{d}*)")
    for name in (".config", ".ssh", ".aws", ".gnupg", ".codex"):
        deny.append(f"Bash(*~/{name}*)")
    base["permissions"]["deny"] = deny
    return base


def main(argv: list[str]) -> int:
    if argv[:1] == ["render"] and len(argv) in (3, 4):
        print(render(Path(argv[1]), int(argv[2]), Path(argv[3]) if len(argv) == 4 else None))
        return 0
    if argv[:1] == ["settings"]:
        print(json.dumps(settings(), indent=2))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
