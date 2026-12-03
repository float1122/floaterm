"""Input guard: keywords only, <=80 chars, control chars stripped, privacy patterns rejected."""
from __future__ import annotations

import tempfile
import unittest
from unittest import mock

from legal_mcp.audit import AuditLog
from legal_mcp.guard import (InputError, clean_keyword, parse_article, parse_date,
                             parse_domain, parse_id)
from legal_mcp.net import DrfClient
from legal_mcp.tools import call_tool
from tests.helpers import AT, FAKE_KEY, log_tmpdir


class KeywordTest(unittest.TestCase):
    def test_ok(self):
        self.assertEqual(clean_keyword("  소득세법  "), "소득세법")
        self.assertEqual(clean_keyword("원천징수 납부기한"), "원천징수 납부기한")

    def test_control_chars_stripped(self):
        self.assertEqual(clean_keyword("소득\x00세\x1b법​"), "소득세법")
        self.assertEqual(clean_keyword("원천\n징수\t기한"), "원천 징수 기한")

    def test_length(self):
        clean_keyword("가" * 80)
        with self.assertRaises(InputError):
            clean_keyword("가" * 81)
        with self.assertRaises(InputError):
            clean_keyword("   ")
        with self.assertRaises(InputError):
            clean_keyword("\x00\x01")

    def test_type(self):
        for bad in (None, 123, ["a"], {"a": 1}):
            with self.assertRaises(InputError):
                clean_keyword(bad)

    def test_email_rejected(self):
        # Built at runtime so no literal address is stored in the repo.
        for s in (f"someone{AT}example.com 문의", f"a.b+c{AT}sub.domain.kr", f"문의 user {AT} host.com"):
            with self.subTest(s=s):
                with self.assertRaises(InputError):
                    clean_keyword(s)

    def test_rrn_rejected(self):
        for s in ("900101-1234567", "9001011234567", "주민 900101 - 2234567 확인"):
            with self.subTest(s=s):
                with self.assertRaises(InputError):
                    clean_keyword(s)

    def test_phone_rejected(self):
        for s in ("010-1234-5678", "01012345678"):
            with self.subTest(s=s):
                with self.assertRaises(InputError):
                    clean_keyword(s)

    def test_url_rejected(self):
        for s in ("https://evil.example/x", "www.evil.example/x", "evil.com 참고"):
            with self.subTest(s=s):
                with self.assertRaises(InputError):
                    clean_keyword(s)

    def test_obfuscated_pii_rejected(self):
        """Security review LOW-3: fullwidth / spaced / dotted / international forms."""
        fw_at = chr(0xFF20)
        for s in (f"a{fw_at}b.com", "９００１０１-１２３４５６７", "900101.1234567",
                  "9 0 0 1 0 1 1 2 3 4 5 6 7", "+82 10 1234 5678", "+82-10-1234-5678"):
            with self.subTest(s=s):
                with self.assertRaises(InputError):
                    clean_keyword(s)

    def test_law_names_with_numbers_still_ok(self):
        for s in ("소득세법 제128조", "2019두12345", "부가가치세법 시행령 제4조"):
            self.assertEqual(clean_keyword(s), s)

    def test_case_number_allowed(self):
        self.assertEqual(clean_keyword("2019두12345"), "2019두12345")


class ArticleTest(unittest.TestCase):
    def test_forms(self):
        self.assertEqual(parse_article("제128조"), ("012800", "128", ""))
        self.assertEqual(parse_article("128"), ("012800", "128", ""))
        self.assertEqual(parse_article("제10조의2"), ("001002", "10", "2"))
        self.assertEqual(parse_article("10조의2"), ("001002", "10", "2"))
        self.assertEqual(parse_article(" 제 3 조 "), ("000300", "3", ""))

    def test_bad(self):
        for s in ("", "제0조", "제10000조", "abc", "제1조 제2항; DROP", "1-1"):
            with self.subTest(s=s):
                with self.assertRaises(InputError):
                    parse_article(s)


class OtherFieldsTest(unittest.TestCase):
    def test_date(self):
        self.assertEqual(parse_date("20261020"), "20261020")
        for s in ("2026-10-20", "20261301", "2026102", "abcdefgh", "20260230"):
            with self.subTest(s=s):
                with self.assertRaises(InputError):
                    parse_date(s)

    def test_id(self):
        self.assertEqual(parse_id("228541"), "228541")
        self.assertEqual(parse_id(228541), "228541")
        for s in ("", "12a", "1" * 21, "-1", "1 2"):
            with self.subTest(s=s):
                with self.assertRaises(InputError):
                    parse_id(s)

    def test_domain(self):
        for d in ("expc", "decc", "ttSpecialDecc", "ftc", "ppc", "detc"):
            self.assertEqual(parse_domain(d), d)
        for d in ("prec", "law", "ntsCgmExpc", "", "FTC"):
            with self.subTest(d=d):
                with self.assertRaises(InputError):
                    parse_domain(d)


class GuardBeforeNetworkTest(unittest.TestCase):
    def test_tools_reject_before_network(self):
        opener = mock.Mock()
        client = DrfClient(key=FAKE_KEY, opener=opener)
        bad_calls = [
            ("law_search", {"name": f"a{AT}b.co"}),
            ("law_search", {"name": "가" * 81}),
            ("law_search", {}),
            ("law_article", {"law": "소득세법", "article": "제x조"}),
            ("law_article", {"law": "소득세법", "article": "1", "as_of": "2026-10-20"}),
            ("case_search", {"keywords": "900101-1234567"}),
            ("case_search", {"keywords": "원천징수", "court": f"x{AT}y.kr"}),
            ("case_text", {"id": "12; rm"}),
            ("decision_text", {"domain": "law", "id": "1"}),
            ("law_search", {"name": "소득세법", "extra": "x"}),
            ("law_history", {"law": "소득세법", "article": "900101-1234567"}),
            ("law_history", {"law": "소득세법", "article": ["x"]}),
        ]
        with log_tmpdir() as d:
            for name, args in bad_calls:
                with self.subTest(name=name, args=args):
                    res = call_tool(name, args, client, AuditLog(d))
                    self.assertTrue(res["isError"])
            # security review MEDIUM-2: nothing rejected may reach the audit log
            import os
            self.assertEqual(os.listdir(d), [])
        opener.open.assert_not_called()


if __name__ == "__main__":
    unittest.main()
