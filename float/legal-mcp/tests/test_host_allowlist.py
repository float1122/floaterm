"""Host allowlist: anything other than https://www.law.go.kr/DRF/{lawSearch,lawService}.do is blocked
before any opener/socket use."""
from __future__ import annotations

import email.message
import io
import socket
import unittest
import urllib.request
import urllib.response
from unittest import mock

from legal_mcp import net
from legal_mcp.net import BlockedURL, DrfClient, assert_allowed, fetch_url
from tests.helpers import AT, FAKE_KEY, FakeOpener

BAD_URLS = [
    "https://evil.example/DRF/lawSearch.do?target=law",
    "http://www.law.go.kr/DRF/lawSearch.do?target=law",            # plain http
    "https://www.law.go.kr.evil.example/DRF/lawSearch.do",          # suffix trick
    f"https://www.law.go.kr{AT}evil.example/DRF/lawSearch.do",      # userinfo trick
    "https://www.law.go.kr:8443/DRF/lawSearch.do",                  # odd port
    "https://www.law.go.kr/LSW/flDownload.do?flSeq=1",              # other path
    "https://www.law.go.kr/DRF/../LSW/main.do",                     # traversal
    "https://taxlaw.nts.go.kr/action.do",                           # not in allowlist
    "ftp://www.law.go.kr/DRF/lawSearch.do",
    "file:///etc/passwd",
    "https://open.law.go.kr/LSO/openApi/guideList.do",
    # security review LOW-8: whitespace / control / non-ASCII / empty port
    " https://www.law.go.kr/DRF/lawSearch.do",
    "https://www.law.go.kr/DRF/law\nSearch.do",
    "https://www.law.go.\u212Ar/DRF/lawSearch.do",
    "https://www.law.go.kr:/DRF/lawSearch.do",
    "https://www.law.go.kr./DRF/lawSearch.do",
]


class AllowlistTest(unittest.TestCase):
    def test_allowed_urls_pass(self):
        assert_allowed("https://www.law.go.kr/DRF/lawSearch.do?target=law&type=JSON")
        assert_allowed("https://www.law.go.kr/DRF/lawService.do?target=eflaw&type=JSON")
        assert_allowed("https://law.go.kr/DRF/lawService.do?target=prec")
        assert_allowed("https://WWW.LAW.GO.KR:443/DRF/lawService.do?target=prec")

    def test_bad_urls_raise(self):
        for url in BAD_URLS:
            with self.subTest(url=url):
                with self.assertRaises(BlockedURL):
                    assert_allowed(url)

    def test_fetch_blocks_before_opener_and_socket(self):
        opener = mock.Mock()
        with mock.patch.object(socket.socket, "connect", side_effect=AssertionError("socket used")) as conn, \
                mock.patch.object(urllib.request, "urlopen", side_effect=AssertionError("urlopen used")) as uo:
            for url in BAD_URLS:
                with self.subTest(url=url):
                    with self.assertRaises(BlockedURL):
                        fetch_url(url, opener=opener)
            opener.open.assert_not_called()
            conn.assert_not_called()
            uo.assert_not_called()

    def test_client_cannot_be_pointed_elsewhere(self):
        opener = mock.Mock()
        client = DrfClient(key=FAKE_KEY, opener=opener)
        with mock.patch.object(net, "BASE_URL", "https://evil.example/DRF/"):
            with self.assertRaises(BlockedURL):
                client.get_json("search", {"target": "law", "query": "x"})
        opener.open.assert_not_called()

    def test_unknown_endpoint_rejected(self):
        opener = mock.Mock()
        client = DrfClient(key=FAKE_KEY, opener=opener)
        with self.assertRaises(BlockedURL):
            client.get_json("../../LSW/flDownload", {"target": "law"})
        opener.open.assert_not_called()


class RedirectTest(unittest.TestCase):
    def _redirect(self, newurl):
        handler = net.GuardedRedirectHandler()
        req = urllib.request.Request("https://www.law.go.kr/DRF/lawSearch.do?target=law")
        return handler.redirect_request(req, None, 302, "Found", {}, newurl)

    def test_redirect_to_other_host_blocked(self):
        for url in ("https://evil.example/x", "http://www.law.go.kr/DRF/lawSearch.do",
                    "https://www.law.go.kr/LSW/main.do"):
            with self.subTest(url=url):
                with self.assertRaises(BlockedURL):
                    self._redirect(url)

    def test_redirect_within_allowlist_ok(self):
        new = self._redirect("https://www.law.go.kr/DRF/lawService.do?target=law")
        self.assertEqual(new.host, "www.law.go.kr")

    def test_real_opener_has_guard_and_no_proxy(self):
        opener = net.build_opener()
        kinds = {type(h).__name__ for h in opener.handlers}
        self.assertIn("GuardedRedirectHandler", kinds)
        self.assertNotIn("HTTPRedirectHandler", kinds)
        self.assertNotIn("ProxyHandler", kinds)
        self.assertNotIn("HTTPHandler", kinds)
        self.assertNotIn("FileHandler", kinds)
        self.assertNotIn("FTPHandler", kinds)

    def test_redirect_through_real_opener_never_connects_elsewhere(self):
        """A 302 from law.go.kr pointing to another host, driven through the real handler chain."""
        connected = []

        class FakeHTTPS(urllib.request.HTTPSHandler):
            def https_open(self, req):
                connected.append(req.full_url)
                hdrs = email.message.Message()
                hdrs["Location"] = "https://evil.example/steal"
                resp = urllib.response.addinfourl(io.BytesIO(b""), hdrs, req.full_url, 302)
                resp.msg = "Found"
                return resp

        opener = net.build_opener(https_handler=FakeHTTPS())
        with self.assertRaises(BlockedURL):
            fetch_url("https://www.law.go.kr/DRF/lawSearch.do?target=law", opener=opener)
        self.assertEqual(connected, ["https://www.law.go.kr/DRF/lawSearch.do?target=law"])


class TlsContextTest(unittest.TestCase):
    def test_keylog_disabled_even_if_env_set(self):
        """Security review LOW-5: SSLKEYLOGFILE must not be honored."""
        with mock.patch.dict("os.environ", {"SSLKEYLOGFILE": "/tmp/should-not-be-used.log"}):
            ctx = net.tls_context()
        self.assertIsNone(ctx.keylog_filename)


class DeadlineTest(unittest.TestCase):
    def test_total_deadline_enforced(self):
        """Security review LOW-4: slow-drip body must hit an overall deadline."""
        class Drip:
            def __init__(self):
                self.n = 0
            def __enter__(self):
                return self
            def __exit__(self, *a):
                return False
            def geturl(self):
                return "https://www.law.go.kr/DRF/lawSearch.do"
            def read(self, size=-1):
                self.n += 1
                return b"x" if self.n < 10_000 else b""

        class Op:
            def open(self, req, timeout=None):
                return Drip()

        clock = iter(range(0, 10_000, 1))
        with mock.patch.object(net.time, "monotonic", side_effect=lambda: next(clock)):
            with self.assertRaises(net.FetchError):
                fetch_url("https://www.law.go.kr/DRF/lawSearch.do?target=law", opener=Op(), total_deadline=30)


class SizeCapTest(unittest.TestCase):
    def test_oversized_response_rejected(self):
        big = b"{" + b" " * (net.MAX_BYTES + 10) + b"}"
        client = DrfClient(key=FAKE_KEY, opener=FakeOpener(override=big))
        with self.assertRaises(net.FetchError):
            client.get_json("search", {"target": "law", "query": "x"})


if __name__ == "__main__":
    unittest.main()
