"""행정규칙 (DRF target=admrul): admrul_search + admrul_text. Real-shape fixtures captured 2026-10-21
(특수판매에서의 소비자보호 지침, 공정위 예규 제493호; 담당자명·전화번호 scrubbed)."""
from __future__ import annotations

import json
import re
import unittest
from pathlib import Path
from unittest import mock

from legal_mcp.audit import AuditLog
from legal_mcp.net import DrfClient
from legal_mcp.tools import _admrul_body, call_tool
from tests.helpers import AT, FAKE_KEY, FakeOpener, load_fixture, log_tmpdir

SID = "2100000272822"
NAME = "특수판매에서의 소비자보호 지침"
RAW_LEN = 28392  # raw 조문내용 length in the real response


def _body():
    """Body as the tool shows it (전각 공백 → line break); offsets refer to this text."""
    return _admrul_body(json.loads(load_fixture("admrul_service_teuksu.real.json").decode("utf-8")))


BODY_LEN = len(_body())
IV = _body().index("Ⅳ. 권고")


class _Base(unittest.TestCase):
    def setUp(self):
        self.tmp = log_tmpdir()

    def tearDown(self):
        self.tmp.cleanup()

    def call(self, name, args, opener=None):
        self.opener = opener or FakeOpener()
        res = call_tool(name, args, DrfClient(key=FAKE_KEY, opener=self.opener), AuditLog(self.tmp.name))
        return res, res["content"][0]["text"]

    def assert_attribution(self, text):
        self.assertIn("출처: 법제처 국가법령정보센터", text)
        self.assertIn("OC=***", text)
        self.assertNotIn(FAKE_KEY, text)


class AdmrulSearchTest(_Base):
    def test_real_single_row_object(self):
        """Real shape: with one hit, AdmRulSearch.admrul is an object, not a list."""
        res, text = self.call("admrul_search", {"name": "특수판매"})
        self.assertFalse(res["isError"], text)
        self.assertIn(f"[{SID}] {NAME} (예규)", text)
        self.assertIn("1건 중 표시 1건", text)
        self.assertIn("발령 20251223 제493호", text)
        self.assertIn("시행 20251223", text)
        self.assertIn("공정거래위원회", text)
        self.assertIn("target=admrul", self.opener.calls[0])
        self.assert_attribution(text)

    def _names(self, text):
        return [m.group(1) for m in re.finditer(r"^- \[\d+\] (.+?) \(", text, re.M)]

    def test_exact_name_first(self):
        opener = FakeOpener(override=load_fixture("admrul_search_dadangye.real.json"))
        res, text = self.call("admrul_search", {"name": "다단계판매에 관한 해설자료 고시"}, opener)
        self.assertEqual(self._names(text)[0], "다단계판매에 관한 해설자료 고시")
        self.assertEqual(len(self._names(text)), 3)

    def test_prefix_keeps_api_order(self):
        opener = FakeOpener(override=load_fixture("admrul_search_dadangye.real.json"))
        res, text = self.call("admrul_search", {"name": "다단계판매"}, opener)
        self.assertEqual(self._names(text), ["다단계판매업자가 지켜야 할 사항 고시",
                                             "다단계판매업자·후원방문판매업자의 정보공개에 관한 고시",
                                             "다단계판매에 관한 해설자료 고시"])


class AdmrulTextTest(_Base):
    def test_normalized_length_close_to_raw(self):
        self.assertLess(RAW_LEN - BODY_LEN, 100)  # only 전각 공백 runs collapse
        self.assertNotIn("\u3000", _body())

    def test_first_chunk_reports_total_and_next_offset(self):
        res, text = self.call("admrul_text", {"id": SID})
        self.assertFalse(res["isError"], text)
        self.assertIn(f"[행정규칙] {NAME}", text)
        self.assertIn("종류: 예규 | 발령: 20251223 제493호 | 시행일자: 20251223 | 일부개정 | 현행", text)
        self.assertIn(f"본문 전체 {BODY_LEN:,}자 중 0~6,000자 표시", text)
        self.assertIn(f'다음: admrul_text(id="{SID}", offset=6000)', text)
        self.assertIn("Ⅰ. 목적", text)
        self.assertIn(f"ID={SID}", self.opener.calls[0])
        self.assert_attribution(text)

    def test_no_personal_fields(self):
        res, text = self.call("admrul_text", {"id": SID})
        meta = text.split("원문:", 1)[0]  # the 지침 body itself legitimately contains words like 「전화번호」
        for bad in ("담당자", "전화번호", "담당부서"):
            self.assertNotIn(bad, meta)
        for bad in ("테스트 픽스처에서 삭제", "044-"):  # scrubbed name placeholder / office number never shown
            self.assertNotIn(bad, text)

    def test_find_jumps_to_phrase(self):
        res, text = self.call("admrul_text", {"id": SID, "find": "모집 자체에 대하여 경제적 이익을 지급하는 경우"})
        self.assertFalse(res["isError"], text)
        start = _body().index("모집 자체에 대하여 경제적 이익을 지급하는 경우")
        self.assertIn(f"{start:,}~", text)
        self.assertIn("그 매출로 인해 발생한 후원수당의 범위 내에서", text)

    def test_find_with_offset_searches_after_offset(self):
        body = _body()
        first = body.index("후원수당")
        res, text = self.call("admrul_text", {"id": SID, "find": "후원수당", "offset": first + 1})
        self.assertIn(f"{body.index('후원수당', first + 1):,}~", text)

    def test_offset_window_and_last_chunk(self):
        res, text = self.call("admrul_text", {"id": SID, "offset": IV})
        self.assertFalse(res["isError"], text)
        self.assertTrue(text.split("원문:\n", 1)[1].startswith("Ⅳ. 권고"))
        self.assertIn(f"{IV:,}~{BODY_LEN:,}자 표시", text)
        self.assertIn("(본문 끝)", text)
        self.assertNotIn("다음: admrul_text", text)

    def test_offset_past_end_is_error(self):
        res, text = self.call("admrul_text", {"id": SID, "offset": BODY_LEN})
        self.assertTrue(res["isError"])
        self.assertIn(f"{BODY_LEN:,}", text)

    def test_find_not_found_is_error(self):
        res, text = self.call("admrul_text", {"id": SID, "find": "존재하지않는문구"})
        self.assertTrue(res["isError"])
        self.assertIn("찾지 못함", text)

    def test_ideographic_space_becomes_line_break(self):
        res, text = self.call("admrul_text", {"id": SID})
        self.assertNotIn("　", text)
        self.assertIn("목적이 있다.\nⅡ. 구성", text)

    def test_attachment_names_listed(self):
        res, text = self.call("admrul_text", {"id": SID})
        self.assertIn("첨부파일: (붙임2) 특수판매에서의 소비자보호 지침_개정안 전문.pdf", text)

    def test_audit_effective_date(self):
        self.call("admrul_text", {"id": SID, "find": "모집 자체"})
        rows = [json.loads(x) for p in Path(self.tmp.name).glob("*.jsonl") for x in p.read_text(encoding="utf-8").splitlines()]
        self.assertEqual(rows[-1]["tool"], "admrul_text")
        self.assertEqual(rows[-1]["시행일"], "20251223")
        self.assertEqual(rows[-1]["keywords"], {"id": SID, "find": "모집 자체"})


class AdmrulGuardTest(_Base):
    def test_bad_inputs_rejected_before_network(self):
        opener = mock.Mock()
        bad = [
            ("admrul_search", {"name": f"a{AT}b.kr"}),
            ("admrul_search", {"name": "가" * 81}),
            ("admrul_search", {}),
            ("admrul_text", {"id": "12x"}),
            ("admrul_text", {"id": SID, "offset": -1}),
            ("admrul_text", {"id": SID, "offset": True}),
            ("admrul_text", {"id": SID, "offset": "10"}),
            ("admrul_text", {"id": SID, "offset": 10_000_001}),
            ("admrul_text", {"id": SID, "find": "900101-1234567"}),
            ("admrul_text", {"id": SID, "find": ""}),
            ("admrul_text", {"id": SID, "section": "Ⅳ"}),
        ]
        for name, args in bad:
            with self.subTest(name=name, args=args):
                res = call_tool(name, args, DrfClient(key=FAKE_KEY, opener=opener), AuditLog(self.tmp.name))
                self.assertTrue(res["isError"])
        opener.open.assert_not_called()


if __name__ == "__main__":
    unittest.main()
