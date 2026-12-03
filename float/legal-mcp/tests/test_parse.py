"""Response parsing via the 6 tools with a fake opener (no network). Fixtures: real DRF shapes
(*.real.json, captured 2026-10-21) where available, hand-made otherwise (see tests/helpers.ROUTES)."""
from __future__ import annotations

import tempfile
import unittest

from legal_mcp.audit import AuditLog
from legal_mcp.net import DrfClient
from legal_mcp.tools import call_tool
from tests.helpers import FAKE_KEY, FakeOpener, log_tmpdir


class ParseTestBase(unittest.TestCase):
    def setUp(self):
        self.tmp = log_tmpdir()
        self.opener = FakeOpener()
        self.client = DrfClient(key=FAKE_KEY, opener=self.opener)
        self.audit = AuditLog(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def call(self, name, args):
        res = call_tool(name, args, self.client, self.audit)
        text = res["content"][0]["text"]
        return res, text

    def assert_attribution(self, text):
        self.assertIn("출처: 법제처 국가법령정보센터", text)
        self.assertIn("https://www.law.go.kr/DRF/", text)
        self.assertIn("OC=***", text)
        self.assertNotIn(FAKE_KEY, text)


class LawSearchTest(ParseTestBase):
    def test_lists_laws_with_mst_and_effective_date(self):
        res, text = self.call("law_search", {"name": "민법"})
        self.assertFalse(res["isError"])
        self.assertIn("민법 (법률)", text)
        self.assertIn("시행 20161220", text)  # 난민법 row (real)
        self.assertIn("MST 188376", text)
        self.assert_attribution(text)
        self.assertIn("target=law", self.opener.calls[0])


BANMUN = "방문판매 등에 관한 법률"


class LawArticleTest(ParseTestBase):
    def test_current_article_text(self):
        res, text = self.call("law_article", {"law": BANMUN, "article": "제2조"})
        self.assertFalse(res["isError"], text)
        self.assertIn("제2조(정의) 이 법에서 사용하는 용어의 뜻은 다음과 같다. <개정 2023.3.21>", text)
        self.assertIn('2. "방문판매자"란', text)
        self.assertIn("시행일자: 20261002", text)
        self.assertIn("MST: 290239", text)
        self.assert_attribution(text)
        svc = self.opener.calls[1]
        self.assertIn("target=eflaw", svc)
        self.assertIn("MST=290239", svc)
        self.assertIn("efYd=20261002", svc)
        self.assertIn("JO=000200", svc)

    def test_as_of_picks_version_in_force_on_date(self):
        res, text = self.call("law_article", {"law": BANMUN, "article": "2", "as_of": "20240901"})
        self.assertFalse(res["isError"], text)
        self.assertIn("efYd=19000101~20240901", self.opener.calls[0].replace("%7E", "~"))
        svc = self.opener.calls[1]
        self.assertIn("MST=260019", svc)
        self.assertIn("efYd=20240807", svc)
        self.assertIn("기준일(as_of): 20240901", text)

    def test_branch_article(self):
        """No real 가지조문 response captured — this one uses the hand-made 소득세법 fixture."""
        from tests.helpers import ROUTES
        routes = dict(ROUTES)
        routes[("lawSearch.do", "eflaw")] = "eflaw_search_sample.handmade.json"
        routes[("lawService.do", "eflaw")] = "law_service_sample.handmade.json"
        self.opener = FakeOpener(routes=routes)
        self.client = DrfClient(key=FAKE_KEY, opener=self.opener)
        res, text = self.call("law_article", {"law": "소득세법", "article": "제128조의2"})
        self.assertFalse(res["isError"], text)
        self.assertIn("가지조문 샘플", text)
        self.assertIn("JO=012802", self.opener.calls[1])
        res, text = self.call("law_article", {"law": "소득세법", "article": "제128조"})
        self.assertNotIn("가지조문 샘플", text)  # 128의2 must not leak into 128

    def test_unknown_law_is_error(self):
        res, text = self.call("law_article", {"law": "없는법", "article": "1"})
        self.assertTrue(res["isError"])
        self.assertIn("찾지 못함", text)


class LawHistoryTest(ParseTestBase):
    def test_versions_without_article(self):
        res, text = self.call("law_history", {"law": BANMUN})
        self.assertFalse(res["isError"], text)
        for d in ("20261002", "20250121", "20240807"):
            self.assertIn(d, text)
        self.assertNotIn("286997", text)  # 시행령 row filtered out (exact name only)
        self.assert_attribution(text)

    def test_article_history(self):
        res, text = self.call("law_history", {"law": BANMUN, "article": "제2조"})
        self.assertFalse(res["isError"], text)
        self.assertIn("lsJoHstInf", self.opener.calls[-1])
        self.assertIn("ID=000354", self.opener.calls[-1])
        self.assertIn("전부개정", text)
        self.assertIn("19920701", text)
        self.assert_attribution(text)


class CaseTest(ParseTestBase):
    def test_case_search(self):
        res, text = self.call("case_search", {"keywords": "다단계판매", "court": "대법원"})
        self.assertFalse(res["isError"], text)
        self.assertIn("624697", text)
        self.assertIn("2025나208215", text)
        self.assertIn("curt=", self.opener.calls[0])
        self.assert_attribution(text)

    def test_case_text(self):
        res, text = self.call("case_text", {"id": "880001"})
        self.assertFalse(res["isError"], text)
        self.assertIn("판결요지", text)
        self.assertIn("샘플 판결요지이다", text)
        self.assertIn("선고일자: 20990101", text)
        self.assertNotIn("<br/>", text)
        self.assert_attribution(text)


class DecisionTest(ParseTestBase):
    def test_ftc_decision(self):
        res, text = self.call("decision_text", {"domain": "ftc", "id": "770001"})
        self.assertFalse(res["isError"], text)
        self.assertIn("공정거래위원회", text)
        self.assertIn("샘플 결정요지", text)
        self.assertIn("target=ftc", self.opener.calls[0])
        self.assert_attribution(text)

    def test_bad_domain_rejected_without_network(self):
        res, text = self.call("decision_text", {"domain": "ntsCgmExpc", "id": "1"})
        self.assertTrue(res["isError"])
        self.assertEqual(self.opener.calls, [])


class NonJsonResponseTest(ParseTestBase):
    def test_non_json_body_is_clean_error(self):
        from tests.helpers import load_fixture
        self.client = DrfClient(key=FAKE_KEY, opener=FakeOpener(override=load_fixture("drf_error_sample.handmade.txt")))
        res, text = self.call("law_search", {"name": "소득세법"})
        self.assertTrue(res["isError"])
        self.assertIn("JSON", text)
        self.assertNotIn(FAKE_KEY, text)


class AuditLogTest(ParseTestBase):
    def test_audit_line_written(self):
        import json
        from pathlib import Path
        self.call("law_article", {"law": BANMUN, "article": "제2조"})
        files = list(Path(self.tmp.name).glob("*.jsonl"))
        self.assertEqual(len(files), 1)
        rows = [json.loads(line) for line in files[0].read_text(encoding="utf-8").splitlines()]
        self.assertEqual(len(rows), 2)  # search + service
        last = rows[-1]
        for k in ("ts", "tool", "keywords", "url", "sha256", "시행일"):
            self.assertIn(k, last)
        self.assertEqual(last["tool"], "law_article")
        self.assertEqual(last["시행일"], "20261002")
        self.assertEqual(len(last["sha256"]), 64)
        self.assertIn("OC=***", last["url"])


if __name__ == "__main__":
    unittest.main()
