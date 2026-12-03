"""Tests for LAW_OC_FILE key loading (net.py) and LEGAL_MCP_LOG_DIR validation (audit.py)."""
from __future__ import annotations

import json
import os
import stat
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from legal_mcp.audit import DEFAULT_DIR, AuditLog
from legal_mcp.net import DrfClient, MissingKey, current_key, mask
from legal_mcp.tools import call_tool
from tests.helpers import FakeOpener, log_tmpdir


def _clean_env(**overrides: str):
    base = {k: v for k, v in os.environ.items() if k not in ("LAW_OC", "LAW_OC_FILE", "LEGAL_MCP_LOG_DIR")}
    base.update(overrides)
    return mock.patch.dict(os.environ, base, clear=True)


class LawOcFileTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.log_tmp = log_tmpdir()

    def tearDown(self):
        self.log_tmp.cleanup()
        self.tmp.cleanup()

    def test_key_read_from_law_oc_file_and_stripped(self):
        key_file = Path(self.tmp.name) / "oc.key"
        key_file.write_text("  test-oc-key \n", encoding="utf-8")
        opener = FakeOpener(key="test-oc-key")
        with _clean_env(LAW_OC_FILE=str(key_file)):
            client = DrfClient(opener=opener)
            _data, shown, _digest = client.get_json("search", {"target": "law", "query": "민법"})
            self.assertEqual(current_key(), "test-oc-key")
            self.assertEqual(mask("error with test-oc-key"), "error with ***")
        self.assertIn("OC=test-oc-key", opener.calls[0])
        self.assertIn("OC=***", shown)
        self.assertNotIn("test-oc-key", shown)

    def test_key_reread_on_every_call(self):
        key_file = Path(self.tmp.name) / "oc.key"
        key_file.write_text("test-oc-key-1\n", encoding="utf-8")
        opener = FakeOpener(key="test-oc-key-1")
        with _clean_env(LAW_OC_FILE=str(key_file)):
            client = DrfClient(opener=opener)
            client.get_json("search", {"target": "law", "query": "민법"})
            key_file.write_text("test-oc-key-2\n", encoding="utf-8")
            opener.key = "test-oc-key-2"
            client.get_json("search", {"target": "law", "query": "민법"})
        self.assertIn("OC=test-oc-key-1", opener.calls[0])
        self.assertIn("OC=test-oc-key-2", opener.calls[1])

    def test_missing_file_raises_missing_key_without_key_text(self):
        missing = str(Path(self.tmp.name) / "does-not-exist.key")
        opener = FakeOpener()
        with _clean_env(LAW_OC_FILE=missing, LAW_OC="test-oc-env-secret"):
            client = DrfClient(opener=opener)
            with self.assertRaises(MissingKey) as cm:
                client.get_json("search", {"target": "law", "query": "민법"})
            msg = str(cm.exception)
            self.assertIn(missing, msg)
            self.assertNotIn("test-oc-env-secret", msg)

            res = call_tool("law_search", {"name": "민법"}, client, AuditLog(self.log_tmp.name))
            self.assertTrue(res["isError"])
            text = res["content"][0]["text"]
            self.assertIn(missing, text)
            self.assertNotIn("test-oc-env-secret", text)
        self.assertEqual(opener.calls, [])

    def test_empty_file_raises_missing_key_without_key_text(self):
        empty = Path(self.tmp.name) / "empty.key"
        for content in ("", "   \n\t  "):
            with self.subTest(content=repr(content)):
                empty.write_text(content, encoding="utf-8")
                with _clean_env(LAW_OC_FILE=str(empty), LAW_OC="test-oc-env-secret"):
                    with self.assertRaises(MissingKey) as cm:
                        DrfClient(opener=FakeOpener()).get_json("search", {"target": "law", "query": "민법"})
                msg = str(cm.exception)
                self.assertIn(str(empty), msg)
                self.assertNotIn("test-oc-env-secret", msg)

    def test_unreadable_file_raises_missing_key_without_key_text(self):
        bad_utf8 = Path(self.tmp.name) / "bad-utf8.key"
        bad_utf8.write_bytes(b"\xff\xfe test-oc-key")
        with _clean_env(LAW_OC_FILE=str(bad_utf8)):
            with self.assertRaises(MissingKey) as cm:
                DrfClient(opener=FakeOpener()).get_json("search", {"target": "law", "query": "민법"})
        self.assertIn(str(bad_utf8), str(cm.exception))
        self.assertNotIn("test-oc-key", str(cm.exception))

        # Directory path instead of regular file.
        with _clean_env(LAW_OC_FILE=self.tmp.name):
            with self.assertRaises(MissingKey) as cm:
                DrfClient(opener=FakeOpener()).get_json("search", {"target": "law", "query": "민법"})
        self.assertIn(self.tmp.name, str(cm.exception))

        if os.geteuid() != 0:
            no_read = Path(self.tmp.name) / "noread.key"
            no_read.write_text("test-oc-key", encoding="utf-8")
            os.chmod(no_read, 0o000)
            try:
                with _clean_env(LAW_OC_FILE=str(no_read)):
                    with self.assertRaises(MissingKey) as cm:
                        DrfClient(opener=FakeOpener()).get_json("search", {"target": "law", "query": "민법"})
                self.assertIn(str(no_read), str(cm.exception))
                self.assertNotIn("test-oc-key", str(cm.exception))
            finally:
                os.chmod(no_read, 0o600)

    def test_relative_key_file_rejected(self):
        with _clean_env(LAW_OC_FILE="relative/oc.key", LAW_OC="test-oc-env-secret"):
            with self.assertRaises(MissingKey) as cm:
                DrfClient(opener=FakeOpener()).get_json("search", {"target": "law", "query": "민법"})
        msg = str(cm.exception)
        self.assertIn("relative/oc.key", msg)
        self.assertNotIn("test-oc-env-secret", msg)

    def test_law_oc_file_takes_priority_over_law_oc(self):
        key_file = Path(self.tmp.name) / "oc.key"
        key_file.write_text("test-oc-key-file\n", encoding="utf-8")
        opener = FakeOpener(key="test-oc-key-file")
        with _clean_env(LAW_OC_FILE=str(key_file), LAW_OC="test-oc-key-env"):
            DrfClient(opener=opener).get_json("search", {"target": "law", "query": "민법"})
            self.assertEqual(current_key(), "test-oc-key-file")
        self.assertIn("OC=test-oc-key-file", opener.calls[0])
        self.assertNotIn("test-oc-key-env", opener.calls[0])

    def test_law_oc_env_used_when_file_unset(self):
        opener = FakeOpener(key="test-oc-key")
        with _clean_env(LAW_OC="test-oc-key"):
            DrfClient(opener=opener).get_json("search", {"target": "law", "query": "민법"})
            self.assertEqual(current_key(), "test-oc-key")
        self.assertIn("OC=test-oc-key", opener.calls[0])


class AuditLogDirEnvTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()

    def tearDown(self):
        self.tmp.cleanup()

    def test_unset_uses_default_dir(self):
        with _clean_env():
            self.assertEqual(AuditLog().dir, DEFAULT_DIR)

    def test_absolute_0700_dir_is_used(self):
        target = Path(self.tmp.name) / "logs0700"
        target.mkdir(mode=0o700)
        os.chmod(target, 0o700)
        with _clean_env(LEGAL_MCP_LOG_DIR=str(target)):
            audit = AuditLog()
            self.assertEqual(audit.dir, target)
            audit.write("law_search", {"name": "민법"}, "https://www.law.go.kr/DRF/lawSearch.do?OC=***", "abc123")
        files = list(target.glob("audit-*.jsonl"))
        self.assertEqual(len(files), 1)
        self.assertEqual(stat.S_IMODE(files[0].stat().st_mode), 0o600)
        row = json.loads(files[0].read_text(encoding="utf-8").splitlines()[-1])
        self.assertEqual(row["tool"], "law_search")

    def test_missing_absolute_dir_created_with_0700_and_used(self):
        target = Path(self.tmp.name) / "nested" / "audit-logs"
        with _clean_env(LEGAL_MCP_LOG_DIR=str(target)):
            audit = AuditLog()
            self.assertEqual(audit.dir, target)
            self.assertTrue(target.is_dir())
            self.assertEqual(stat.S_IMODE(os.lstat(target).st_mode), 0o700)
            audit.write("law_search", {"name": "민법"}, "https://www.law.go.kr/DRF/lawSearch.do?OC=***", "abc123")
        self.assertEqual(len(list(target.glob("audit-*.jsonl"))), 1)

    def test_mode_0755_dir_refused(self):
        wide = Path(self.tmp.name) / "logs0755"
        wide.mkdir(mode=0o755)
        os.chmod(wide, 0o755)
        with _clean_env(LEGAL_MCP_LOG_DIR=str(wide)):
            with self.assertRaises(ValueError) as cm:
                AuditLog()
        self.assertIn("LEGAL_MCP_LOG_DIR", str(cm.exception))
        self.assertEqual(stat.S_IMODE(os.lstat(wide).st_mode), 0o755)
        self.assertEqual(list(wide.iterdir()), [])

    def test_relative_dir_refused(self):
        with _clean_env(LEGAL_MCP_LOG_DIR="relative/audit-logs"):
            with self.assertRaises(ValueError) as cm:
                AuditLog()
        self.assertIn("LEGAL_MCP_LOG_DIR", str(cm.exception))

    def test_symlink_dir_refused(self):
        real = Path(self.tmp.name) / "real0700"
        real.mkdir(mode=0o700)
        os.chmod(real, 0o700)
        link = Path(self.tmp.name) / "link_logs"
        os.symlink(real, link)
        for candidate in (str(link), str(link) + os.sep):
            with self.subTest(candidate=candidate):
                with _clean_env(LEGAL_MCP_LOG_DIR=candidate):
                    with self.assertRaises(ValueError) as cm:
                        AuditLog()
                self.assertIn("LEGAL_MCP_LOG_DIR", str(cm.exception))
        self.assertEqual(list(real.iterdir()), [])

    def test_wrong_owner_dir_refused(self):
        target = Path(self.tmp.name) / "other_owner"
        target.mkdir(mode=0o700)
        os.chmod(target, 0o700)
        with _clean_env(LEGAL_MCP_LOG_DIR=str(target)), mock.patch("os.getuid", return_value=os.getuid() + 1):
            with self.assertRaises(ValueError) as cm:
                AuditLog()
        self.assertIn("LEGAL_MCP_LOG_DIR", str(cm.exception))


if __name__ == "__main__":
    unittest.main()
