"""Round 5: case_lookup (사건번호, DRF nb), law_article 부칙 mode, law_find (in-law keyword search).
Real-shape fixtures captured 2026-10-21 (OC masked, trimmed)."""
from __future__ import annotations

import json
import urllib.parse
import unittest
from unittest import mock

from legal_mcp import tools as tools_mod
from legal_mcp.audit import AuditLog
from legal_mcp.guard import InputError, parse_case_no
from legal_mcp.net import DrfClient
from legal_mcp.tools import call_tool
from tests.helpers import AT, FAKE_KEY, FakeOpener, FakeResponse, load_fixture, log_tmpdir

EFIN = "전자금융거래법"
EFIN_RULE = "전자금융거래법 시행령"


class QueryOpener(FakeOpener):
    """Routes by (endpoint, target, query-or-MST) so two laws can be served in one test."""

    def open(self, req, timeout=None):
        url = req.full_url
        self.calls.append(url)
        q = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)
        ep = url.split("?")[0].rsplit("/", 1)[-1]
        target = q.get("target", [""])[0]
        if ep == "lawSearch.do" and target == "prec":
            name = "prec_nb_2005do977.real.json"
        elif ep == "lawSearch.do":
            name = {EFIN: "eflaw_search_efin.real.json", EFIN_RULE: "eflaw_search_efin_rule.real.json"}[q["query"][0]]
        else:
            assert "JO" not in q, "full-body fetch must not send JO"
            name = {"290247": "eflaw_full_efin.real.json", "285727": "eflaw_full_efin_rule.real.json"}[q["MST"][0]]
        return FakeResponse(load_fixture(name), url)


class _Base(unittest.TestCase):
    def setUp(self):
        self.tmp = log_tmpdir()

    def tearDown(self):
        self.tmp.cleanup()

    def call(self, name, args, opener=None):
        self.opener = opener or QueryOpener()
        res = call_tool(name, args, DrfClient(key=FAKE_KEY, opener=self.opener), AuditLog(self.tmp.name))
        return res, res["content"][0]["text"]

    def assert_attribution(self, text):
        self.assertIn("출처: 법제처 국가법령정보센터", text)
        self.assertIn("OC=***", text)
        self.assertNotIn(FAKE_KEY, text)


# ---------------------------------------------------------------- 1. case_lookup

class CaseNoGuardTest(unittest.TestCase):
    def test_valid(self):
        self.assertEqual(parse_case_no("2005도977"), "2005도977")
        self.assertEqual(parse_case_no(" 2024두62738 "), "2024두62738")
        self.assertEqual(parse_case_no("2010느합21"), "2010느합21")
        self.assertEqual(parse_case_no("２００５도９７７"), "2005도977")  # fullwidth digits folded

    def test_invalid(self):
        for s in ("2005-977", "도977", "abc", "900101-1234567", "010-1234-5678", f"a{AT}b.kr", "2005도977; x",
                  "2005도" + "9" * 8, "1805도1", "", None, 2005):
            with self.subTest(s=s):
                with self.assertRaises(InputError):
                    parse_case_no(s)


class CaseLookupTest(_Base):
    def test_exact_match_via_nb(self):
        res, text = self.call("case_lookup", {"case_no": "2005도977"})
        self.assertFalse(res["isError"], text)
        self.assertIn("「2005도977」 정확 일치 1건", text)
        self.assertIn("[216533] 방문판매등에관한법률위반 | 2005도977 | 대법원 | 선고 2005.11.25", text)
        q = urllib.parse.parse_qs(urllib.parse.urlsplit(self.opener.calls[0]).query)
        self.assertEqual(q["nb"], ["2005도977"])
        self.assertEqual(q["target"], ["prec"])
        self.assertNotIn("query", q)
        self.assert_attribution(text)

    def test_non_exact_rows_filtered(self):
        d = json.loads(load_fixture("prec_nb_2005do977.real.json").decode("utf-8"))
        row = d["PrecSearch"]["prec"]
        other = dict(row, 사건번호="2005도9770", 판례일련번호="999999")
        d["PrecSearch"]["prec"] = [row, other]
        res, text = self.call("case_lookup", {"case_no": "2005도977"},
                              FakeOpener(override=json.dumps(d, ensure_ascii=False).encode("utf-8")))
        self.assertIn("정확 일치 1건", text)
        self.assertIn("DRF 반환 2건", text)
        self.assertNotIn("999999", text)

    def test_no_match_is_not_error(self):
        d = {"PrecSearch": {"totalCnt": "0", "prec": []}}
        res, text = self.call("case_lookup", {"case_no": "2099도1"}, FakeOpener(override=json.dumps(d).encode()))
        self.assertFalse(res["isError"])
        self.assertIn("정확 일치 0건", text)

    def test_bad_input_no_network(self):
        opener = mock.Mock()
        for args in ({"case_no": "900101-1234567"}, {"case_no": "x"}, {}, {"case_no": "2005도977", "court": "대법원"}):
            with self.subTest(args=args):
                res = call_tool("case_lookup", args, DrfClient(key=FAKE_KEY, opener=opener), AuditLog(self.tmp.name))
                self.assertTrue(res["isError"])
        opener.open.assert_not_called()


# ---------------------------------------------------------------- 2. 부칙

class AddendumTest(_Base):
    def test_list_addenda(self):
        res, text = self.call("law_article", {"law": EFIN, "article": "부칙"})
        self.assertFalse(res["isError"], text)
        self.assertIn("부칙 3건", text)
        self.assertIn("공포번호 19734 | 공포일자 20230914 | 부칙 <제19734호,2023.9.14>", text)
        self.assertIn("공포번호 07929 | 공포일자 20060428", text)
        self.assertIn("MST: 290247", text)
        svc = [u for u in self.opener.calls if "lawService.do" in u][0]
        self.assertNotIn("JO=", svc)
        self.assert_attribution(text)

    def test_one_addendum_article(self):
        res, text = self.call("law_article", {"law": EFIN, "article": "부칙 제2조", "addendum_no": "19734"})
        self.assertFalse(res["isError"], text)
        self.assertIn("부칙 <제19734호,2023.9.14> 제2조", text)
        self.assertIn("새롭게 등록의 대상이 되는 자는 이 법 시행일부터 6개월 이내에 이 법에 따른 요건을 갖추어 제28조제2항에 따라 등록하여야 한다.", text)
        self.assertNotIn("제1조(시행일)", text)
        self.assertIn("시행일자: 20261002", text)

    def test_whole_addendum(self):
        res, text = self.call("law_article", {"law": EFIN, "article": "부칙", "addendum_no": "19734"})
        self.assertIn("제1조(시행일) 이 법은 공포 후 1년이 경과한 날부터 시행한다.", text)
        self.assertIn("제2조(선불전자지급수단", text)

    def test_leading_zero_number(self):
        res, text = self.call("law_article", {"law": EFIN, "article": "부칙 제1조", "addendum_no": "7929"})
        self.assertFalse(res["isError"], text)
        self.assertIn("제1조 (시행일) 이 법은 2007년 1월 1일부터 시행한다.", text)

    def test_unknown_addendum_lists_available(self):
        res, text = self.call("law_article", {"law": EFIN, "article": "부칙", "addendum_no": "11111"})
        self.assertTrue(res["isError"])
        self.assertIn("19734", text)

    def test_missing_article_in_addendum(self):
        res, text = self.call("law_article", {"law": EFIN, "article": "부칙 제9조", "addendum_no": "19734"})
        self.assertTrue(res["isError"])
        self.assertIn("제9조", text)

    def test_addendum_no_needs_buchik_article(self):
        opener = mock.Mock()
        res = call_tool("law_article", {"law": EFIN, "article": "제2조", "addendum_no": "19734"},
                        DrfClient(key=FAKE_KEY, opener=opener), AuditLog(self.tmp.name))
        self.assertTrue(res["isError"])
        opener.open.assert_not_called()

    def test_bad_addendum_no(self):
        opener = mock.Mock()
        for bad in ("19734a", "1234567", "", "-1"):
            res = call_tool("law_article", {"law": EFIN, "article": "부칙", "addendum_no": bad},
                            DrfClient(key=FAKE_KEY, opener=opener), AuditLog(self.tmp.name))
            self.assertTrue(res["isError"], bad)
        opener.open.assert_not_called()


# ---------------------------------------------------------------- 3. law_find

class LawFindTest(_Base):
    def test_finds_article_with_snippet(self):
        res, text = self.call("law_find", {"law": EFIN_RULE, "keyword": "특수관계인"})
        self.assertFalse(res["isError"], text)
        self.assertIn("제18조(재무건전성 기준 등)", text)
        self.assertIn('(이하 "특수관계인"이라 한다)', text)
        self.assertIn("조문 5개 중 1개", text)
        self.assertIn("시행일자: 20260428", text)
        self.assertIn("MST: 285727", text)
        svc = [u for u in self.opener.calls if "lawService.do" in u][0]
        self.assertNotIn("JO=", svc)
        self.assert_attribution(text)

    def test_finds_in_addenda(self):
        res, text = self.call("law_find", {"law": EFIN, "keyword": "새롭게 등록의 대상"})
        self.assertFalse(res["isError"], text)
        self.assertIn("부칙 <제19734호,2023.9.14>", text)
        self.assertIn("조문 3개 중 0개, 부칙 1개에서 찾음", text)

    def test_branch_article_label(self):
        res, text = self.call("law_find", {"law": EFIN_RULE, "keyword": "가맹점의 범위"})
        self.assertIn("제4조의2(가맹점의 범위)", text)

    def test_no_match_not_error(self):
        res, text = self.call("law_find", {"law": EFIN_RULE, "keyword": "존재하지않는말"})
        self.assertFalse(res["isError"])
        self.assertIn("일치 없음", text)

    def test_cap(self):
        with mock.patch.object(tools_mod, "LAW_FIND_MAX", 2):
            res, text = self.call("law_find", {"law": EFIN_RULE, "keyword": "법 제"})
        self.assertIn("상위 2개만 표시", text)
        self.assertEqual(text.count("\n- "), 2)

    def test_whitespace_insensitive(self):
        res, text = self.call("law_find", {"law": EFIN_RULE, "keyword": "재무건전성  기준"})
        self.assertIn("제18조", text)

    def test_keyword_guard_no_network(self):
        opener = mock.Mock()
        for kw in ("가", "가" * 41, f"x{AT}y.kr", "900101-1234567", ""):
            with self.subTest(kw=kw):
                res = call_tool("law_find", {"law": EFIN_RULE, "keyword": kw}, DrfClient(key=FAKE_KEY, opener=opener),
                                AuditLog(self.tmp.name))
                self.assertTrue(res["isError"])
        opener.open.assert_not_called()

    def test_as_of_passes_range(self):
        res, text = self.call("law_find", {"law": EFIN_RULE, "keyword": "특수관계인", "as_of": "20261020"})
        self.assertIn("efYd=19000101~20261020", self.opener.calls[0].replace("%7E", "~"))


if __name__ == "__main__":
    unittest.main()
