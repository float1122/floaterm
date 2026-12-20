"""wait-mail: block until the controller adds an entry to docs/agent-bridge/from-controller.md.

Runs inside the free session's sandbox: `python3 ~/bin/wait-mail.py [timeout_seconds]`.
File reads only (the repo's mailbox and its own seen-state in this HOME). Prints the new
`## [C-nnn]` entries, or "timeout" after the timeout (default 600 s).
"""
import json
import os
import re
import sys
import time

# The launcher sets FLH_REPO; the model may have cd'ed into a subdirectory (Bash keeps its cwd).
ROOT = os.environ.get("FLH_REPO") or "."
MAILBOX = os.path.join(ROOT, "docs", "agent-bridge", "from-controller.md")
STATE = os.path.join(os.path.expanduser("~"), ".wait-mail-seen.json")
HEADER = re.compile(r"^## \[(C-\d{1,5})\][^\n]*$", re.M)
MAX_BYTES = 512 * 1024


def entries():
    try:
        fd = os.open(MAILBOX, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        return []
    with os.fdopen(fd, "rb") as f:
        # new entries are appended: read the newest MAX_BYTES, from a whole line
        size = os.fstat(f.fileno()).st_size
        if size > MAX_BYTES:
            f.seek(size - MAX_BYTES)
            data = f.read(MAX_BYTES)
            data = data[data.find(b"\n") + 1:]
        else:
            data = f.read(MAX_BYTES)
        text = data.decode("utf-8", "replace")
    heads = list(HEADER.finditer(text))
    return [(m.group(1), text[m.start():(heads[i + 1].start() if i + 1 < len(heads) else len(text))].strip())
            for i, m in enumerate(heads)]


def main():
    timeout = float(sys.argv[1]) if len(sys.argv) > 1 else 600.0
    repo = os.path.realpath(ROOT)
    try:
        with open(STATE) as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = {}
    seen = set(state.get(repo, []))
    deadline = time.time() + timeout
    while True:
        new = [(i, body) for i, body in entries() if i not in seen]
        if new:
            state[repo] = sorted(seen | {i for i, _ in new})
            with open(STATE, "w") as f:
                json.dump(state, f)
            print("\n\n".join(body for _, body in new))
            return 0
        if time.time() >= deadline:
            print("timeout")
            return 0
        time.sleep(3)


if __name__ == "__main__":
    sys.exit(main())
