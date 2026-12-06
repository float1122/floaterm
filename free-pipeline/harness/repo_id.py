"""Stable session id shared by the launcher, screen and QA broker."""
from __future__ import annotations

import hashlib
import os
import re
import sys
from pathlib import Path


def repo_id(repo: Path) -> str:
    canonical = repo.resolve()
    # Keep the screen socket name short and safe to parse from screen -ls.
    name = re.sub(r"[^A-Za-z0-9_.-]", "_", canonical.name)[:48] or "root"
    suffix = hashlib.sha256(os.fsencode(canonical)).hexdigest()[:12]
    return f"{name}-{suffix}"


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: python -m harness.repo_id REPO")
    print(repo_id(Path(sys.argv[1])))
