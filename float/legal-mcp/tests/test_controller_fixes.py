"""Controller review round 2 (M1-M3 + LOW). Each test maps to one requested fix."""
from __future__ import annotations

import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
import urllib.parse
from pathlib import Path

from legal_mcp import server as server_mod
from legal_mcp.audit import AuditLog
from legal_mcp.guard import InputError, clean_keyword
from legal_mcp.net import DrfClient, mask
from legal_mcp.tools import _s, call_tool
from tests.helpers import AT, FAKE_KEY, LOGS, ROOT, FakeOpener, FakeResponse, env_without_key, load_fixture, log_tmpdir

BANMUN = "방문판매 등에 관한 법률"
EN_DASH, EM_DASH, MINUS = "–", "—", "−"


# ---------------------------------------------------------------- M1 PII guard

class M1PiiGuardTest(unittest.TestCase):
    def _rejects(self, s):
        with self.assertRaises(InputError, msg=s):
            clean_keyword(s)

    def test_m1_rrn_with_other_separators(self):
        for sep in (EN_DASH, EM_DASH, MINUS, "/", "_", " / ", "--"):
            with self.subTest(sep=sep):
                self._rejects(f"900101{sep}1234567")

    def test_m1_phone_with_unicode_dashes(self):
        for s in (f"010{EN_DASH}1234{EN_DASH}5678", f"02{EM_DASH}123{EM_DASH}4567", "010/1234/5678", "010_1234_5678"):
            with self.subTest(s=s):
                self._rejects(s)

    def test_m1_long_separator_runs(self):
        for s in ("공일공-1234-5678", "공일공 1234 오육칠팔", "900101---1234567", "900101-/-1234567", "900101 - / - 1234567", "010--/1234--/5678", "010 . - 1234 . - 5678"):
            with self.subTest(s=s):
                self._rejects(s)

    def test_m1_phone_in_korean_number_words(self):
        for s in ("공일공 일이삼사 오육칠팔", "공일공일이삼사오육칠팔", "영일영-일이삼사-오육칠팔", "연락 공이 칠육오 사삼이일"):
            with self.subTest(s=s):
                self._rejects(s)

    def test_m1_any_at_sign_rejected(self):
        self._rejects(f"user{AT}naver")
        self._rejects(f"문의 {AT}handle")
        self._rejects(f"user{chr(0xFF20)}naver")  # fullwidth folds to ASCII

    def test_m1_legal_keywords_still_pass(self):
        for s in ("소득세법 제128조", "부가가치세법 시행령 제4조", "2019두12345", "원천징수 다음 달 10일",
                  "영구보존 문서", "사이버 명예훼손", "일반과세자 간이과세자", "구청장 영업정지 처분",
                  "삼일절 공휴일", "제1조 제2항 제3호", "20250101~20251231", "주식 1/2 양도"):
            with self.subTest(s=s):
                self.assertEqual(clean_keyword(s), s)


# ---------------------------------------------------------------- M2 tag stripping

class M2TagStripTest(unittest.TestCase):
    def test_m2_amendment_marks_survive(self):
        s = "① 원천징수의무자는 납부하여야 한다. <개정 2020. 12. 29.> <신설 2021. 1. 1.>"
        out = _s(s)
        self.assertIn("<개정 2020. 12. 29.>", out)
        self.assertIn("<신설 2021. 1. 1.>", out)

    def test_m2_html_tags_removed(self):
        s = ('<P class="x">본문<BR/>둘째 줄<br>셋째</P><span style="a">스팬</span><b>굵게</b><I>기울임</I>'
             '<strong>s</strong><em>e</em><a href="/x">링크</a><img src="y"/><table><tbody><tr><td>칸</td>'
             '<th>머리</th></tr></tbody></table><sup>1</sup><sub>2</sub><font color="red">폰트</font><u>밑줄</u>'
             '<div>디브</div><thead></thead>')
        out = _s(s)
        self.assertNotRegex(out, r"<\s*/?\s*(?i:p|br|span|b|i|strong|em|a|img|table|tbody|tr|td|th|sup|sub|font|u|div|thead)\b")
        for word in ("본문", "둘째 줄", "셋째", "스팬", "굵게", "기울임", "링크", "칸", "머리", "폰트", "밑줄", "디브"):
            self.assertIn(word, out)
        self.assertIn("본문\n둘째 줄\n셋째", out)

    def test_m2_unknown_angle_text_kept(self):
        self.assertEqual(_s("a <b c와 <script>x</script>"), "a <b c와 <script>x</script>")


# ---------------------------------------------------------------- M3 nesting + exact name

def _fixture_json(name):
    return json.loads(load_fixture(name).decode("utf-8"))


class RoutedOpener:
    """Fake opener routing by (endpoint, target, page) to in-memory JSON."""

    def __init__(self, table):
        self.table, self.calls = table, []

    def open(self, req, timeout=None):
        url = req.full_url
        self.calls.append(url)
        parts = urllib.parse.urlsplit(url)
        q = urllib.parse.parse_qs(parts.query)
        key = (parts.path.rsplit("/", 1)[-1], q.get("target", [""])[0], q.get("page", ["1"])[0])
        return FakeResponse(json.dumps(self.table[key], ensure_ascii=False).encode("utf-8"), url)


class M3StructureTest(unittest.TestCase):
    def setUp(self):
        self.tmp = log_tmpdir()

    def tearDown(self):
        self.tmp.cleanup()

    def _call(self, opener, name, args):
        res = call_tool(name, args, DrfClient(key=FAKE_KEY, opener=opener), AuditLog(self.tmp.name))
        return res, res["content"][0]["text"]

    def _eflaw(self):
        return _fixture_json("eflaw_banmun_versions.real.json")

    def test_m3_jo_history_list_of_nested_dicts(self):
        """REAL shape (captured 2026-10-21): list of {id, 조문정보{...}, 법령정보{...}}."""
        table = {("lawSearch.do", "eflaw", "1"): self._eflaw(),
                 ("lawService.do", "lsJoHstInf", "1"): _fixture_json("jo_history_banmun_2.real.json")}
        res, text = self._call(RoutedOpener(table), "law_history", {"law": BANMUN, "article": "제2조"})
        self.assertFalse(res["isError"], text)
        self.assertIn("— 3건", text)
        self.assertIn("조문변경일 20230321 | 변경사유 조문변경", text)
        self.assertIn("MST 940", text)

    def test_m3_jo_history_single_nested_dict(self):
        table = {("lawSearch.do", "eflaw", "1"): self._eflaw(),
                 ("lawService.do", "lsJoHstInf", "1"): _fixture_json("jo_history_single_dict.handmade.json")}
        res, text = self._call(RoutedOpener(table), "law_history", {"law": BANMUN, "article": "제2조"})
        self.assertFalse(res["isError"], text)
        self.assertIn("— 1건", text)
        self.assertIn("조문변경일 20260101 | 변경사유 조문개정 | 시행 20260101 | 공포 20251230", text)

    def test_m3_short_name_exact_match_across_pages(self):
        """「민법」: page 1 has only 난민법/민법 시행령-like rows; the exact 민법 is on page 2.
        HAND-MADE paging scenario (the real 민법 query returns 6 rows, so no real multi-page capture)."""
        page1 = _fixture_json("eflaw_minbeop_page1.handmade.json")
        page2 = _fixture_json("eflaw_minbeop_page2.handmade.json")
        svc = _fixture_json("eflaw_service_banmun_2.real.json")
        table = {("lawSearch.do", "eflaw", "1"): page1, ("lawSearch.do", "eflaw", "2"): page2,
                 ("lawService.do", "eflaw", "1"): svc}
        opener = RoutedOpener(table)
        res, text = self._call(opener, "law_article", {"law": "민법", "article": "제2조"})
        self.assertFalse(res["isError"], text)
        svc_call = [u for u in opener.calls if "lawService.do" in u][0]
        self.assertIn("MST=777001", svc_call)
        self.assertTrue(any("page=2" in u for u in opener.calls))

    def test_m3_full_name_preferred_over_abbreviation(self):
        page = _fixture_json("eflaw_minbeop_nw3.real.json")  # REAL 민법 list (nw=3)
        page["LawSearch"]["law"].insert(0, {
            "법령일련번호": "666001", "현행연혁코드": "현행", "법령명한글": "민사특별법(샘플)", "법령약칭명": "민법",
            "법령ID": "066600", "시행일자": "20260601", "공포일자": "20260101", "공포번호": "1"})
        table = {("lawSearch.do", "eflaw", "1"): page,
                 ("lawService.do", "eflaw", "1"): _fixture_json("eflaw_service_banmun_2.real.json")}
        opener = RoutedOpener(table)
        res, text = self._call(opener, "law_article", {"law": "민법", "article": "제2조"})
        self.assertFalse(res["isError"], text)
        self.assertIn("MST=284415", [u for u in opener.calls if "lawService.do" in u][0])

    def test_m3_abbreviation_used_when_no_full_name(self):
        page = {"LawSearch": {"totalCnt": "1", "law": [{
            "법령일련번호": "555001", "현행연혁코드": "현행", "법령명한글": "긴 정식 법령명(샘플)", "법령약칭명": "약칭법",
            "법령ID": "055500", "시행일자": "20260101", "공포일자": "20251201", "공포번호": "1"}]}}
        table = {("lawSearch.do", "eflaw", "1"): page,
                 ("lawService.do", "eflaw", "1"): _fixture_json("eflaw_service_banmun_2.real.json")}
        opener = RoutedOpener(table)
        res, text = self._call(opener, "law_article", {"law": "약칭법", "article": "제2조"})
        self.assertFalse(res["isError"], text)
        self.assertIn("MST=555001", [u for u in opener.calls if "lawService.do" in u][0])


# ---------------------------------------------------------------- LOW: law_search totalCnt

class LowTotalCountTest(unittest.TestCase):
    def test_low_law_search_reports_total_cnt(self):
        data = _fixture_json("law_search_minbeop.real.json")
        data["LawSearch"]["totalCnt"] = "57"
        opener = FakeOpener(override=json.dumps(data, ensure_ascii=False).encode("utf-8"))
        with log_tmpdir() as d:
            res = call_tool("law_search", {"name": "민법"}, DrfClient(key=FAKE_KEY, opener=opener), AuditLog(d))
        text = res["content"][0]["text"]
        self.assertIn("57건", text)
        self.assertIn("표시 6건", text)


# ---------------------------------------------------------------- LOW: stdin line cap

class LowLineCapTest(unittest.TestCase):
    def test_low_oversized_line_rejected_server_continues(self):
        big = '{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":"' + "a" * (server_mod.MAX_LINE_CHARS + 10) + '"}}'
        stdin = io.StringIO(big + "\n" + json.dumps({"jsonrpc": "2.0", "id": 2, "method": "ping"}) + "\n")
        stdout = io.StringIO()
        with log_tmpdir() as d:
            old = os.environ.get("LEGAL_MCP_LOG_DIR")
            os.environ["LEGAL_MCP_LOG_DIR"] = d
            try:
                code = server_mod.serve(stdin=stdin, stdout=stdout)
            finally:
                if old is None:
                    os.environ.pop("LEGAL_MCP_LOG_DIR", None)
                else:
                    os.environ["LEGAL_MCP_LOG_DIR"] = old
        self.assertEqual(code, 0)
        out = [json.loads(x) for x in stdout.getvalue().splitlines()]
        self.assertEqual(out[0]["error"]["code"], -32600)
        self.assertIsNone(out[0]["id"])
        self.assertEqual(out[1], {"jsonrpc": "2.0", "id": 2, "result": {}})


# ---------------------------------------------------------------- LOW: audit dir/file hardening

class LowAuditHardeningTest(unittest.TestCase):
    def test_low_existing_dir_and_file_tightened(self):
        with log_tmpdir() as d:
            os.chmod(d, 0o755)
            log = AuditLog(d)
            log.write("t", {}, "u", "h")
            f = next(Path(d).glob("audit-*.jsonl"))
            os.chmod(f, 0o644)
            log.write("t", {}, "u", "h")
            self.assertEqual(stat.S_IMODE(os.stat(d).st_mode), 0o700)
            self.assertEqual(stat.S_IMODE(os.stat(f).st_mode), 0o600)

    def test_low_symlinked_log_file_refused(self):
        with log_tmpdir() as d, tempfile.TemporaryDirectory() as outside:
            log = AuditLog(d)
            import datetime
            name = f"audit-{datetime.datetime.now().astimezone():%Y%m%d}.jsonl"
            target = Path(outside) / "victim.txt"
            target.write_text("keep", encoding="utf-8")
            os.symlink(target, Path(d) / name)
            with self.assertRaises(OSError):
                log.write("t", {}, "u", "h")
            self.assertEqual(target.read_text(encoding="utf-8"), "keep")

    def test_low_log_dir_outside_repo_refused(self):
        with tempfile.TemporaryDirectory() as outside:
            os.chmod(outside, 0o755)  # an outside dir is allowed only when it is 0700
            with self.assertRaises(ValueError):
                AuditLog(outside)
            env = env_without_key()
            env["LEGAL_MCP_LOG_DIR"] = outside
            proc = subprocess.run([sys.executable, "-m", "legal_mcp"], input="", capture_output=True, text=True,
                                  cwd=str(ROOT), env=env, timeout=30)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("LEGAL_MCP_LOG_DIR", proc.stderr)
            self.assertEqual(os.listdir(outside), [])

    def test_low_symlinked_log_dir_escaping_repo_refused(self):
        with tempfile.TemporaryDirectory() as outside:
            LOGS.mkdir(mode=0o700, exist_ok=True)
            link = LOGS / "escape-link-test"
            if link.is_symlink():
                link.unlink()
            os.symlink(outside, link)
            try:
                with self.assertRaises(ValueError):
                    AuditLog(link)
            finally:
                link.unlink()


# ---------------------------------------------------------------- LOW: short key masking

class LowShortKeyTest(unittest.TestCase):
    def test_low_short_key_masked_only_as_whole_token(self):
        # A short key is still masked, but only where it stands alone, so ordinary words containing it survive.
        text = "abc 결과 abc OC=abc&x=1 abcd xabc"
        out = mask(text, key="abc")
        self.assertEqual(out, "*** 결과 *** OC=***&x=1 abcd xabc")

    def test_low_normal_key_still_replaced(self):
        self.assertNotIn(FAKE_KEY, mask(f"x {FAKE_KEY} y", key=FAKE_KEY))


if __name__ == "__main__":
    unittest.main()
