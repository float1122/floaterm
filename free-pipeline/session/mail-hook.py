"""PostToolUse hook: push new controller mailbox entries into the running free session.

A free session in /goal mode never re-reads docs/agent-bridge/from-controller.md,
so controller fixes could be skipped. This hook runs after every tool call, and when
the mailbox has `## [C-nnn]` entries the session hasn't been shown yet, returns them as
additionalContext. Seen ids live in the fake HOME. First run (no state) shows only the last 5.
"""
import json
import os
import re
import sys

MAILBOX = os.path.join("docs", "agent-bridge", "from-controller.md")
STATE = os.path.join(os.path.expanduser("~"), ".mail-hook-seen.json")
HEADER = re.compile(r"^## \[(C-\d{1,5})\][^\n]*$", re.M)
MAX_BYTES = 512 * 1024
FIRST_RUN_SHOW = 5


def entries(repo: str) -> list:
    try:
        fd = os.open(os.path.join(repo, MAILBOX), os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        return []
    with os.fdopen(fd, "rb") as f:
        text = f.read(MAX_BYTES).decode("utf-8", "replace")
    heads = list(HEADER.finditer(text))
    return [(m.group(1), text[m.start():(heads[i + 1].start() if i + 1 < len(heads) else len(text))].strip())
            for i, m in enumerate(heads)]


def main() -> int:
    try:
        event = json.load(sys.stdin)
    except ValueError:
        event = {}
    # pinned to the launch repo (FLH_REPO from start-free-claude.sh); a cd elsewhere cannot swap the mailbox
    if os.environ.get("FLH_REPO"):
        repo = os.path.realpath(os.environ["FLH_REPO"])
    else:
        # sessions launched before FLH_REPO existed: accept the event cwd only when it is the repo
        # this fake HOME was made for (homes/<repo basename>), i.e. the launch repo
        repo = os.path.realpath(event.get("cwd") or ".")
        if os.path.basename(repo) != os.path.basename(os.path.expanduser("~")):
            return 0
    all_entries = entries(repo)
    if not all_entries:
        return 0
    try:
        with open(STATE) as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = {}
    if repo in state:
        seen = set(state[repo])
    else:
        seen = {i for i, _ in all_entries[:-FIRST_RUN_SHOW]}
    new = [(i, body) for i, body in all_entries if i not in seen]
    if not new:
        return 0
    state[repo] = sorted(seen | {i for i, _ in new})
    with open(STATE, "w") as f:
        json.dump(state, f)
    text = ("컨트롤러 새 지시가 왔어. 지금 하던 작업보다 먼저 이것부터 해:\n\n"
            + "\n\n".join(body for _, body in new))
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": text}},
                     ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
