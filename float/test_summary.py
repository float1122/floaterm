#!/usr/bin/env python3
"""Summarises an xcodebuild test log for float/build.sh (a plain count of "passed" lines counted output lines of a fixed list of
142 suites, while 175 suites exist and new ones were never run).

    float/test_summary.py LOG TESTS_DIR [--full] [--status N]

Prints one line: suites run / suites in the source, distinct tests passed, failed, skipped. Exits 1 when a test failed,
when xcodebuild exited non-zero (--status), or, with --full, when a suite in the source never ran (a new test file left
out of the test target)."""
import argparse
import pathlib
import re
import sys

CASE = re.compile(r"^Test case '([A-Za-z0-9_]+)/([^']+)' (passed|failed|skipped)")
# Top-level test types: `struct FooTests`, `final class FooTests: XCTestCase`, with attributes such as @MainActor before.
SUITE = re.compile(r"^\s*(?:@[A-Za-z]+(?:\([^)]*\))?\s+)*(?:final\s+)?(?:struct|class)\s+([A-Za-z0-9_]+Tests)\b", re.M)


def parse_log(text):
    """Distinct test outcomes: {(suite, test): outcome}. A test reported twice (parallel runners, retries) counts once;
    a failure anywhere wins over a pass."""
    outcomes = {}
    for line in text.splitlines():
        m = CASE.match(line)
        if not m:
            continue
        key, outcome = (m.group(1), m.group(2)), m.group(3)
        if outcomes.get(key) != "failed":
            outcomes[key] = outcome
    return outcomes


def source_suites(tests_dir):
    names = set()
    for path in pathlib.Path(tests_dir).rglob("*.swift"):
        names.update(SUITE.findall(path.read_text(encoding="utf-8", errors="replace")))
    return names


def summarize(outcomes, suites, full, status=0):
    ran = {suite for suite, _ in outcomes}
    counts = {k: sum(1 for v in outcomes.values() if v == k) for k in ("passed", "failed", "skipped")}
    missing = sorted(suites - ran) if full else []
    total = len(suites)
    line = (f"tests: suites {len(ran & suites) if total else len(ran)}/{total}, passed {counts['passed']}, "
            f"failed {counts['failed']}, skipped {counts['skipped']}" + ("" if full else " (quick list)"))
    problems = []
    if counts["failed"]:
        problems.append("failed: " + ", ".join(f"{s}/{t}" for (s, t), v in sorted(outcomes.items()) if v == "failed"))
    if missing:
        problems.append("suites in the source that never ran: " + ", ".join(missing))
    if status:
        problems.append(f"xcodebuild exited {status}")
    return line, problems


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("log")
    parser.add_argument("tests_dir")
    parser.add_argument("--full", action="store_true")
    parser.add_argument("--status", type=int, default=0)
    args = parser.parse_args(argv)
    outcomes = parse_log(pathlib.Path(args.log).read_text(encoding="utf-8", errors="replace"))
    line, problems = summarize(outcomes, source_suites(args.tests_dir), args.full, args.status)
    print(line)
    for problem in problems:
        print("✗ " + problem, file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
