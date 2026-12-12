"""Regression tests for cloud audit 1212 findings (no network: fake opener only)."""
import json
import unittest
import urllib.parse

from legal_mcp.guard import InputError
from legal_mcp.net import DrfClient
from legal_mcp.tools import call_tool
from tests.helpers import FAKE_KEY, FakeResponse


def _row(mst, name, d):
    return {"법령일련번호": str(mst), "법령명한글": name, "법령ID": "001", "시행일자": d, "공포일자": d,
            "공포번호": "1", "현행연혁코드": "연혁", "제개정구분명": "일부개정"}


class _PagedOpener:
    def __init__(self, pages):
        self.pages = pages
        self.calls = []

    def open(self, req, timeout=None):
        self.calls.append(req.full_url)
        q = urllib.parse.parse_qs(urllib.parse.urlsplit(req.full_url).query)
        body = self.pages[q.get("page", ["1"])[0]]
        return FakeResponse(json.dumps(body, ensure_ascii=False).encode(), req.full_url)


class _NoAudit:
    def write(self, *a, **k):
        pass


def _mixed_pages(n_pages):
    """100 rows/page, alternating the exact law and its 시행령 (as DRF returns for 「소득세법」)."""
    pages = {}
    for p in range(1, n_pages + 1):
        rows = [_row(p * 1000 + i, "소득세법" if i % 2 == 0 else "소득세법 시행령", f"{2030 - p}{(100 - i):04d}")
                for i in range(100)]
        pages[str(p)] = {"LawSearch": {"totalCnt": str(100 * n_pages), "law": rows}}
    return pages


class LawHistoryPagingTest(unittest.TestCase):
    def _text(self, opener, args):
        res = call_tool("law_history", args, DrfClient(key=FAKE_KEY, opener=opener), _NoAudit())
        return res["content"][0]["text"]

    def test_exact_versions_on_later_pages_are_not_dropped(self):
        op = _PagedOpener(_mixed_pages(2))
        text = self._text(op, {"law": "소득세법"})
        self.assertIn("판 100개", text.splitlines()[0])
        self.assertNotIn("생략", text)

    def test_truncation_notice_when_pages_remain_unread(self):
        op = _PagedOpener(_mixed_pages(7))  # more than MAX_SEARCH_PAGES
        text = self._text(op, {"law": "소득세법"})
        self.assertIn("생략", text)


class AddendumValidationOrderTest(unittest.TestCase):
    def test_addendum_article_without_number_fails_before_any_request(self):
        op = _PagedOpener({})
        res = call_tool("law_article", {"law": "민법", "article": "부칙 제2조"},
                        DrfClient(key=FAKE_KEY, opener=op), _NoAudit())
        self.assertTrue(res.get("isError"))
        self.assertIn("addendum_no", res["content"][0]["text"])
        self.assertEqual(op.calls, [])


if __name__ == "__main__":
    unittest.main()
