"""OC key must never appear in logs, exceptions, tool outputs or the audit log."""
from __future__ import annotations

import io
import logging
import os
import tempfile
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

from legal_mcp import net
from legal_mcp.audit import AuditLog
from legal_mcp.net import DrfClient, mask
from legal_mcp.tools import TOOLS, call_tool
from tests.helpers import FAKE_KEY, FakeOpener, log_tmpdir


class MaskFunctionTest(unittest.TestCase):
    def test_mask_query_param(self):
        s = "https://www.law.go.kr/DRF/lawSearch.do?OC=abc123&target=law"
        self.assertEqual(mask(s), "https://www.law.go.kr/DRF/lawSearch.do?OC=***&target=law")

    def test_mask_literal_key_anywhere(self):
        self.assertNotIn(FAKE_KEY, mask(f"echo {FAKE_KEY} here", key=FAKE_KEY))

    def test_mask_encoded_and_case_variants(self):
        s = f"oc={FAKE_KEY}&x=1 / OC%3D{FAKE_KEY}"
        out = mask(s, key=FAKE_KEY)
        self.assertNotIn(FAKE_KEY, out)


class NoLeakTest(unittest.TestCase):
    """Run every tool with a fake key through success and failure paths; scan everything."""

    def setUp(self):
        self.tmp = log_tmpdir()
        self.env = mock.patch.dict(os.environ, {"LAW_OC": FAKE_KEY})
        self.env.start()
        self.log_stream = io.StringIO()
        self.handler = logging.StreamHandler(self.log_stream)
        self.handler.addFilter(net.MaskingFilter())
        root = logging.getLogger()
        root.addHandler(self.handler)
        self.old_level = root.level
        root.setLevel(logging.DEBUG)

    def tearDown(self):
        root = logging.getLogger()
        root.removeHandler(self.handler)
        root.setLevel(self.old_level)
        self.env.stop()
        self.tmp.cleanup()

    def _all_text(self, outputs):
        audit = "".join(p.read_text(encoding="utf-8") for p in Path(self.tmp.name).glob("*"))
        return "\n".join(outputs) + self.log_stream.getvalue() + audit

    def test_success_paths(self):
        client = DrfClient(opener=FakeOpener())  # key from env
        audit = AuditLog(self.tmp.name)
        calls = [
            ("law_search", {"name": "민법"}),
            ("law_article", {"law": "방문판매 등에 관한 법률", "article": "제2조"}),
            ("law_article", {"law": "방문판매 등에 관한 법률", "article": "2", "as_of": "20250601"}),
            ("law_history", {"law": "방문판매 등에 관한 법률"}),
            ("law_history", {"law": "방문판매 등에 관한 법률", "article": "제2조"}),
            ("case_search", {"keywords": "원천징수"}),
            ("case_text", {"id": "880001"}),
            ("decision_text", {"domain": "ftc", "id": "770001"}),
            ("admrul_search", {"name": "특수판매"}),
            ("admrul_text", {"id": "2100000272822", "find": "모집 자체"}),
            ("case_lookup", {"case_no": "2024두62738"}),
            ("law_find", {"law": "방문판매 등에 관한 법률", "keyword": "다단계판매"}),
        ]
        self.assertEqual({c[0] for c in calls}, {t["name"] for t in TOOLS})
        results = [call_tool(n, a, client, audit) for n, a in calls]
        self.assertEqual([r["isError"] for r in results], [False] * len(calls))  # success paths really ran
        outs = [r["content"][0]["text"] for r in results]
        blob = self._all_text(outs)
        self.assertNotIn(FAKE_KEY, blob)
        self.assertIn("OC=***", blob)

    def test_http_error_path(self):
        class ErrOpener:
            def open(self, req, timeout=None):
                raise urllib.error.HTTPError(req.full_url, 500, f"boom {req.full_url}", {}, None)

        client = DrfClient(opener=ErrOpener())
        audit = AuditLog(self.tmp.name)
        res = call_tool("law_search", {"name": "소득세법"}, client, audit)
        self.assertTrue(res["isError"])
        blob = self._all_text([res["content"][0]["text"]])
        self.assertNotIn(FAKE_KEY, blob)

    def test_raised_exceptions_do_not_carry_key(self):
        class ErrOpener:
            def open(self, req, timeout=None):
                raise urllib.error.URLError(f"cannot reach {req.full_url}")

        client = DrfClient(opener=ErrOpener())
        with self.assertRaises(net.FetchError) as cm:
            client.get_json("search", {"target": "law", "query": "x"})
        exc = cm.exception
        self.assertNotIn(FAKE_KEY, str(exc))
        self.assertNotIn(FAKE_KEY, repr(exc.args))
        self.assertIsNone(exc.__cause__)
        self.assertTrue(exc.__suppress_context__)

    def test_unexpected_exception_in_tool_is_masked(self):
        class Boom:
            def open(self, req, timeout=None):
                raise RuntimeError(f"weird {req.full_url}")

        client = DrfClient(opener=Boom())
        res = call_tool("case_text", {"id": "1"}, client, AuditLog(self.tmp.name))
        self.assertTrue(res["isError"])
        self.assertNotIn(FAKE_KEY, self._all_text([res["content"][0]["text"]]))

    def test_client_repr_hides_key(self):
        for client in (DrfClient(opener=FakeOpener()), DrfClient(key=FAKE_KEY, opener=FakeOpener())):
            self.assertNotIn(FAKE_KEY, repr(client))
            self.assertNotIn(FAKE_KEY, str(vars(client)))


class MissingKeyTest(unittest.TestCase):
    def test_missing_key_clear_error_no_network(self):
        opener = mock.Mock()
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("LAW_OC", None)
            client = DrfClient(opener=opener)
            with log_tmpdir() as d:
                res = call_tool("law_search", {"name": "소득세법"}, client, AuditLog(d))
        self.assertTrue(res["isError"])
        self.assertIn("LAW_OC", res["content"][0]["text"])
        opener.open.assert_not_called()


if __name__ == "__main__":
    unittest.main()
