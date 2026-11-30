"""qa-browser: look at your own page in a real (headless) Chrome before saying UI work is done.

Runs inside the free session's sandbox. It only writes a request file into REPO/.qa/requests/ and
waits for REPO/.qa/results/<id>.json; a broker OUTSIDE the sandbox starts a fresh Chrome with all
outside network blocked and answers. Steps run in the order given.

  python3 qa-browser.py URL_OR_FILE [--viewport 1280x800] [--click CSS] [--wait MS] [--press KEY]
                        [--eval JS] ... [--no-screenshot] [--timeout 120]

  URL_OR_FILE  index.html (a file in this repo) or file:///abs/path/in/repo (no http: no dev server)
  --click CSS  click the centre of the first element matching CSS
  --wait MS    wait (max 10000 per step)
  --press KEY  key press: Enter, Escape, Space, ArrowLeft/Up/Right/Down, Tab, or one character
  --eval JS    JS expression; its JSON value is returned (e.g. "document.title")

Prints the result JSON: console, page_errors, blocked (outside requests that were refused),
failed_requests, steps (with eval values), screenshot (PNG path under .qa/shots/; open it with Read).
Exit 0 when ok, 1 on error or timeout. At most 20 steps.
"""
import json
import os
import secrets
import sys
import time

QA = ".qa"
MAX_RESULT = 512 * 1024


def usage(msg=""):
    print((msg + "\n\n" if msg else "") + __doc__, file=sys.stderr)
    sys.exit(2)


def parse(argv):
    if not argv or argv[0] in ("-h", "--help"):
        usage()
    target, req, timeout = argv[0], {"viewport": [1280, 800], "steps": [], "screenshot": True}, 120.0
    i = 1
    while i < len(argv):
        a = argv[i]
        if a == "--no-screenshot":
            req["screenshot"] = False
            i += 1
            continue
        if i + 1 >= len(argv):
            usage(f"{a} needs a value")
        v = argv[i + 1]
        if a == "--viewport":
            try:
                w, h = (int(x) for x in v.lower().split("x"))
            except ValueError:
                usage("--viewport WIDTHxHEIGHT, e.g. 1280x800")
            req["viewport"] = [w, h]
        elif a == "--click":
            req["steps"].append({"click": v})
        elif a == "--press":
            req["steps"].append({"press": v})
        elif a == "--eval":
            req["steps"].append({"eval": v})
        elif a == "--wait":
            req["steps"].append({"wait_ms": int(v)})
        elif a == "--timeout":
            timeout = min(float(v), 120.0)
        else:
            usage(f"unknown option {a}")
        i += 2
    if "://" in target:
        req["url"] = target
    else:
        req["url"] = "file://" + os.path.realpath(target)
    return req, timeout


def main():
    req, timeout = parse(sys.argv[1:])
    rid = time.strftime("%Y%m%d-%H%M%S-") + secrets.token_hex(3)
    root = os.environ.get("FLH_REPO") or "."   # the launcher sets FLH_REPO; else run from the repo root
    reqdir, resdir = os.path.join(root, QA, "requests"), os.path.join(root, QA, "results")
    os.makedirs(reqdir, exist_ok=True)
    tmp = os.path.join(reqdir, f".{rid}.tmp")
    with open(tmp, "w") as f:
        json.dump(req, f)
    os.rename(tmp, os.path.join(reqdir, f"{rid}.json"))  # the broker only picks up complete *.json files
    path = os.path.join(resdir, f"{rid}.json")
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
        except OSError:
            time.sleep(0.5)
            continue
        with os.fdopen(fd, "rb") as f:
            res = json.loads(f.read(MAX_RESULT).decode("utf-8", "replace"))
        print(json.dumps(res, ensure_ascii=False, indent=1))
        return 0 if res.get("ok") else 1
    print(json.dumps({"id": rid, "ok": False, "error": f"no answer from the QA broker within {timeout:.0f}s "
                      "(it starts with the session; say so in your report instead of claiming the UI works)"}))
    return 1


if __name__ == "__main__":
    sys.exit(main())
