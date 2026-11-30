#!/usr/bin/env python3
"""Tests for float/test_summary.py. Run: python3 float/test_summary_test.py"""
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import test_summary as ts  # noqa: E402

LOG = """\
Test case 'ATests/one()' passed on 'My Mac - FloatTerm (1)' (0.000 seconds)
Test case 'ATests/one()' passed on 'My Mac - FloatTerm (2)' (0.000 seconds)
Test case 'ATests/hook(event:)' passed on 'My Mac - FloatTerm (1)' (0.000 seconds)
Test case 'ATests/hook(event:)' passed on 'My Mac - FloatTerm (1)' (0.000 seconds)
Test case 'BTests/flaky()' failed on 'My Mac - FloatTerm (1)' (2.000 seconds)
Test case 'BTests/flaky()' passed on 'My Mac - FloatTerm (2)' (0.000 seconds)
Test case 'BTests/bench()' skipped on 'My Mac - FloatTerm (1)' (0.000 seconds)
noise line
"""


class SummaryTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        root = pathlib.Path(self.dir.name)
        (root / "Sub").mkdir()
        (root / "A.swift").write_text("import Testing\nstruct ATests {\n  @Test func one() {}\n}\nstruct Helper {}\n")
        (root / "Sub" / "B.swift").write_text("@MainActor\nfinal class BTests: XCTestCase {}\n")
        (root / "C.swift").write_text("@MainActor struct View_CTests {\n}\n")

    def tearDown(self):
        self.dir.cleanup()

    def test_repeated_lines_count_once_and_a_failure_wins(self):
        outcomes = ts.parse_log(LOG)
        self.assertEqual(len(outcomes), 4)
        self.assertEqual(outcomes[("BTests", "flaky()")], "failed")

    def test_source_suites_skip_helpers_and_read_attributes(self):
        self.assertEqual(ts.source_suites(self.dir.name), {"ATests", "BTests", "View_CTests"})

    def test_full_run_reports_suites_over_total_and_fails_on_a_suite_that_never_ran(self):
        line, problems = ts.summarize(ts.parse_log(LOG), ts.source_suites(self.dir.name), full=True)
        self.assertEqual(line, "tests: suites 2/3, passed 2, failed 1, skipped 1")
        self.assertTrue(any("never ran: View_CTests" in p for p in problems))
        self.assertTrue(any("BTests/flaky()" in p for p in problems))

    def test_quick_run_does_not_ask_for_every_suite(self):
        log = "Test case 'ATests/one()' passed on 'x (1)' (0.000 seconds)\n"
        line, problems = ts.summarize(ts.parse_log(log), ts.source_suites(self.dir.name), full=False)
        self.assertEqual(line, "tests: suites 1/3, passed 1, failed 0, skipped 0 (quick list)")
        self.assertEqual(problems, [])

    def test_a_non_zero_xcodebuild_status_fails_even_with_clean_lines(self):
        log = "Test case 'ATests/one()' passed on 'x (1)' (0.000 seconds)\n"
        _, problems = ts.summarize(ts.parse_log(log), {"ATests"}, full=True, status=65)
        self.assertEqual(problems, ["xcodebuild exited 65"])


if __name__ == "__main__":
    unittest.main()
