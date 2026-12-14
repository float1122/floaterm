"""Round 3: tests against REAL DRF response shapes (tests/fixtures/*.real.json, captured 2026-10-21,
OC masked) plus the law_search ordering bug."""
from __future__ import annotations

import json
import unittest

from legal_mcp.audit import AuditLog
from legal_mcp.net import DrfClient
from legal_mcp.tools import call_tool
from tests.helpers import FAKE_KEY, FakeOpener, load_fixture, log_tmpdir

BANMUN = "방문판매 등에 관한 법률"


def _real(name):
    return json.loads(load_fixture(name + ".real.json").decode("utf-8"))


class _Base(unittest.TestCase):
    def setUp(self):
        self.tmp = log_tmpdir()

    def tearDown(self):
        self.tmp.cleanup()

    def call(self, name, args, opener=None):
        self.opener = opener or FakeOpener()
        res = call_tool(name, args, DrfClient(key=FAKE_KEY, opener=self.opener), AuditLog(self.tmp.name))
        return res, res["content"][0]["text"]


class LawSearchOrderTest(_Base):
    """Bug: law_search("민법") listed 「민법」 4th (난민법 first). Exact → prefix → rest (API order)."""

    def _names(self, text):
        return [line[2:].split(" (")[0] for line in text.splitlines() if line.startswith("- ")]

    def test_exact_name_first_then_prefix_then_rest(self):
        opener = FakeOpener(override=load_fixture("law_search_minbeop.real.json"))
        res, text = self.call("law_search", {"name": "민법"}, opener)
        self.assertFalse(res["isError"], text)
        self.assertEqual(self._names(text), [
            "민법",
            "민법법인 및 특수법인 등기규칙",
            "민법제312조의2단서의시행에관한규정",
            "난민법",
            "난민법 시행령",
            "북한이탈주민의 보호 및 정착지원에 관한 법률",
        ])
        self.assertIn("9건 중 표시 6건", text)

    def test_exact_abbreviation_ranks_after_exact_full_name(self):
        data = _real("law_search_minbeop")
        rows = data["LawSearch"]["law"]
        # 「북한이탈주민법」 is the real 약칭 of the last row; searching by it must put that row first.
        opener = FakeOpener(override=json.dumps(data, ensure_ascii=False).encode("utf-8"))
        res, text = self.call("law_search", {"name": "북한이탈주민법"}, opener)
        self.assertEqual(self._names(text)[0], "북한이탈주민의 보호 및 정착지원에 관한 법률")
        self.assertEqual(len(self._names(text)), len(rows))


class RealShapeTest(_Base):
    def test_real_eflaw_article_with_hang_holding_only_ho(self):
        """Real 제2조: 항 is a dict with only 호 (no 항내용); 조문내용 carries <개정 2023.3.21>."""
        res, text = self.call("law_article", {"law": BANMUN, "article": "제2조"})
        self.assertFalse(res["isError"], text)
        self.assertIn("제2조(정의) 이 법에서 사용하는 용어의 뜻은 다음과 같다. <개정 2023.3.21>", text)
        self.assertIn('1. "방문판매"란', text)
        self.assertIn("시행일자: 20261002", text)
        self.assertIn("MST: 290239", text)
        svc = [u for u in self.opener.calls if "lawService.do" in u][0]
        self.assertIn("MST=290239", svc)
        self.assertIn("efYd=20261002", svc)

    def test_real_as_of_picks_older_version(self):
        res, text = self.call("law_article", {"law": BANMUN, "article": "2", "as_of": "20250601"})
        self.assertFalse(res["isError"], text)
        svc = [u for u in self.opener.calls if "lawService.do" in u][0]
        self.assertIn("MST=268293", svc)
        self.assertIn("efYd=20250121", svc)

    def test_real_versions_filter_exact_name(self):
        res, text = self.call("law_history", {"law": BANMUN})
        self.assertFalse(res["isError"], text)
        self.assertIn("판 4개", text)
        for d in ("20261002", "20250121", "20240807", "20230711"):
            self.assertIn(d, text)
        self.assertNotIn("286997", text)  # 시행령 row (same prefix) excluded

    def test_real_jo_history_nested_list(self):
        """Real lsJoHstInf: list of {id, 조문정보{...}, 법령정보{...}} (verified 2026-10-21)."""
        res, text = self.call("law_history", {"law": BANMUN, "article": "제2조"})
        self.assertFalse(res["isError"], text)
        self.assertIn("— 3건", text)
        self.assertIn("ID=000354", self.opener.calls[-1])
        self.assertIn("조문변경일 20230321 | 변경사유 조문변경", text)
        self.assertIn("조문변경일 19920701 | 변경사유 제정 | 시행 19920701 | 공포 19911231 제04481호 | 제정 | MST 940",
                      text)

    def test_real_prec_search(self):
        res, text = self.call("case_search", {"keywords": "다단계판매"})
        self.assertFalse(res["isError"], text)
        self.assertIn("308건 중 표시 3건", text)
        self.assertIn("[624697] 매매대금반환·기타분양대금청구의소 | 2025나208215 | 서울고등법원 | 선고 2026.07.10", text)

    def test_real_short_name_exact_match(self):
        """Real eflaw list for 「민법」(nw=3): 민법 plus 난민법 시행령 etc. Must pick 민법 (MST 284415)."""
        opener = _RouteOpener({"lawSearch.do": load_fixture("eflaw_minbeop_nw3.real.json"),
                               "lawService.do": load_fixture("eflaw_service_banmun_2.real.json")})
        res, text = self.call("law_article", {"law": "민법", "article": "제2조"}, opener)
        self.assertFalse(res["isError"], text)
        self.assertIn("MST=284415", [u for u in opener.calls if "lawService.do" in u][0])


class _RouteOpener(FakeOpener):
    def __init__(self, by_endpoint):
        super().__init__()
        self.by_endpoint = by_endpoint

    def open(self, req, timeout=None):
        from tests.helpers import FakeResponse
        url = req.full_url
        self.calls.append(url)
        ep = url.split("?")[0].rsplit("/", 1)[-1]
        return FakeResponse(self.by_endpoint[ep], url)


class MiddleDotNameTest(unittest.TestCase):
    """Found on real data: NFKC turned 「ㆍ」(U+318D) into U+119E, so 「표시ㆍ광고의 공정화에 관한 법률」 never
    matched exactly. PII checks still run on the NFKC copy; the returned keyword keeps the original form."""

    def test_middle_dot_preserved(self):
        from legal_mcp.guard import clean_keyword
        for s in ("표시ㆍ광고의 공정화에 관한 법률", "관리ㆍ운영", "약관의 규제에 관한 법률"):
            self.assertEqual(clean_keyword(s), s)

    def test_fullwidth_pii_still_rejected(self):
        from legal_mcp.guard import InputError, clean_keyword
        for s in ("９００１０１-１２３４５６７", "user" + chr(0xFF20) + "naver"):
            with self.assertRaises(InputError):
                clean_keyword(s)


if __name__ == "__main__":
    unittest.main()
