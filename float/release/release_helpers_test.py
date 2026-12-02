#!/usr/bin/env python3
"""Tests for release_helpers.py (signing order, env files, keychain unlock)."""
import io
import os
import plistlib
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import release_helpers as rh  # noqa: E402

MACHO = b"\xcf\xfa\xed\xfe" + b"\0" * 28


def write(path, data=MACHO):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


def info_plist(bundle, exe):
    write(os.path.join(bundle, "Contents", "Info.plist"), plistlib.dumps({"CFBundleExecutable": exe}))


def fake_app(root):
    """A bundle shaped like FloatTerm.app: helpers, a plugin, a versioned framework with XPCs."""
    app = os.path.join(root, "Fake.app")
    info_plist(app, "main")
    write(os.path.join(app, "Contents/MacOS/main"))
    write(os.path.join(app, "Contents/MacOS/helper-a"))
    write(os.path.join(app, "Contents/MacOS/helper-b"))
    write(os.path.join(app, "Contents/Resources/script"), b"#!/bin/sh\necho hi\n")
    write(os.path.join(app, "Contents/Resources/lib/extra.dylib"))
    plug = os.path.join(app, "Contents/PlugIns/Dock.plugin")
    info_plist(plug, "Dock")
    write(os.path.join(plug, "Contents/MacOS/Dock"))
    fw = os.path.join(app, "Contents/Frameworks/Kit.framework")
    vb = os.path.join(fw, "Versions/B")
    write(os.path.join(vb, "Kit"))
    write(os.path.join(vb, "Autoupdate"))
    write(os.path.join(vb, "Resources/Info.plist"), plistlib.dumps({"CFBundleExecutable": "Kit"}))
    for name in ("Installer", "Downloader"):
        xpc = os.path.join(vb, "XPCServices", name + ".xpc")
        info_plist(xpc, name)
        write(os.path.join(xpc, "Contents/MacOS", name))
    upd = os.path.join(vb, "Updater.app")
    info_plist(upd, "Updater")
    write(os.path.join(upd, "Contents/MacOS/Updater"))
    os.symlink("B", os.path.join(fw, "Versions/Current"))
    os.symlink("Versions/Current/Kit", os.path.join(fw, "Kit"))
    os.symlink("Versions/Current/Resources", os.path.join(fw, "Resources"))
    os.symlink("Versions/Current/XPCServices", os.path.join(fw, "XPCServices"))
    return app


class SignPlanTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.app = fake_app(self.tmp.name)
        self.plan = rh.sign_plan(self.app)
        self.paths = [p for _, p in self.plan]

    def tearDown(self):
        self.tmp.cleanup()

    def test_app_is_signed_last(self):
        self.assertEqual(self.plan[-1], ("app", "."))

    def test_every_item_comes_before_its_container(self):
        for i, p in enumerate(self.paths):
            for later in self.paths[i + 1:]:
                self.assertFalse(p == "." or later.startswith(p + "/"),
                                 f"{later} is inside {p} but is signed after it")

    def test_lists_nested_code_once_and_skips_main_executables(self):
        self.assertEqual(sorted(self.paths), sorted([
            ".",
            "Contents/MacOS/helper-a",
            "Contents/MacOS/helper-b",
            "Contents/Resources/lib/extra.dylib",
            "Contents/PlugIns/Dock.plugin",
            "Contents/Frameworks/Kit.framework",
            "Contents/Frameworks/Kit.framework/Versions/B/Autoupdate",
            "Contents/Frameworks/Kit.framework/Versions/B/Updater.app",
            "Contents/Frameworks/Kit.framework/Versions/B/XPCServices/Installer.xpc",
            "Contents/Frameworks/Kit.framework/Versions/B/XPCServices/Downloader.xpc",
        ]))

    def test_only_top_level_executables_are_helpers(self):
        kinds = dict((p, k) for k, p in self.plan)
        self.assertEqual(kinds["Contents/MacOS/helper-a"], "helper")
        self.assertEqual(kinds["Contents/Resources/lib/extra.dylib"], "nested")
        self.assertEqual(kinds["Contents/Frameworks/Kit.framework"], "nested")

    def test_framework_signed_after_its_xpc_and_updater(self):
        fw = self.paths.index("Contents/Frameworks/Kit.framework")
        for p in ("Versions/B/Autoupdate", "Versions/B/Updater.app", "Versions/B/XPCServices/Installer.xpc"):
            self.assertLess(self.paths.index("Contents/Frameworks/Kit.framework/" + p), fw)

    def test_order_is_deterministic(self):
        self.assertEqual(self.plan, rh.sign_plan(self.app))

    def test_cli_prints_tab_separated_lines(self):
        out = io.StringIO()
        with redirect_stdout(out):
            self.assertEqual(rh.main(["plan", self.app]), 0)
        lines = out.getvalue().splitlines()
        self.assertEqual(lines[-1], "app\t.")
        self.assertIn("helper\tContents/MacOS/helper-a", lines)

    def test_rejects_non_bundle(self):
        with self.assertRaises(SystemExit):
            rh.sign_plan(os.path.join(self.tmp.name, "missing.app"))


class EnvFileTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.tmp.name, "x.env")
        with open(self.path, "w") as f:
            f.write("# comment\nexport A_KEY='va lue'\nB_KEY=\"q\"\nPLAIN=p=1\nPLAIN_ORIGIN=other\n\n")

    def tearDown(self):
        self.tmp.cleanup()

    def test_reads_quoted_exported_and_plain_values(self):
        self.assertEqual(rh.env_value(self.path, "A_KEY"), b"va lue")
        self.assertEqual(rh.env_value(self.path, "B_KEY"), b"q")
        self.assertEqual(rh.env_value(self.path, "PLAIN"), b"p=1")

    def test_missing_key_error_names_key_but_no_values(self):
        err = io.StringIO()
        with redirect_stderr(err), self.assertRaises(SystemExit):
            rh.env_value(self.path, "NOPE")
        self.assertIn("NOPE", err.getvalue())
        for secret in ("va lue", "p=1", "other"):
            self.assertNotIn(secret, err.getvalue())

    def test_expands_home_in_path(self):
        self.assertEqual(rh.expand("~/a/b", home="/h"), "/h/a/b")
        self.assertEqual(rh.expand("/abs", home="/h"), "/abs")


class FakeSecurity:
    def __init__(self, status=0):
        self.unlock_status = status
        self.calls = []

    def open(self, path):
        self.calls.append(("open", path))
        return 0, "ref"

    def unlock(self, ref, password):
        self.calls.append(("unlock", ref, password))
        return self.unlock_status

    def status(self, ref):
        return 0, self.status_bits


class UnlockTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.pw = os.path.join(self.tmp.name, "pw.env")
        with open(self.pw, "w") as f:
            f.write("PASSWORD=s3cr3t-value\nPASSWORD_ORIGIN=x\n")

    def tearDown(self):
        self.tmp.cleanup()

    def run_unlock(self, sec):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            try:
                code = rh.main(["unlock", "/k/login.keychain-db", self.pw, "PASSWORD"], security=sec)
            except SystemExit as e:
                code = e.code
        return code, out.getvalue() + err.getvalue()

    def test_passes_password_from_file_to_security(self):
        sec = FakeSecurity()
        code, output = self.run_unlock(sec)
        self.assertEqual(code, 0)
        self.assertEqual(sec.calls, [("open", "/k/login.keychain-db"), ("unlock", "ref", b"s3cr3t-value")])
        self.assertNotIn("s3cr3t", output)

    def test_failure_reports_status_without_password(self):
        code, output = self.run_unlock(FakeSecurity(status=-25293))
        self.assertNotEqual(code, 0)
        self.assertIn("-25293", output)
        self.assertNotIn("s3cr3t", output)

    def test_status_reports_locked_or_unlocked(self):
        for bits, word in ((0, "locked"), (1, "unlocked")):
            sec = FakeSecurity()
            sec.status_bits = bits
            out = io.StringIO()
            with redirect_stdout(out):
                self.assertEqual(rh.main(["status", "/k/login.keychain-db"], security=sec), 0)
            self.assertEqual(out.getvalue().strip(), word)

if __name__ == "__main__":
    unittest.main()
