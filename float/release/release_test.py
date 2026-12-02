#!/usr/bin/env python3
"""Tests for release.sh and remote-sign.sh with every external tool stubbed.

ssh runs the "remote" command locally, rsync drops the host: prefix, and
codesign / security / xcrun / hdiutil / spctl / gh only log their arguments,
so the whole pipeline runs offline and nothing is signed or published.
"""
import os
import plistlib
import re
import stat
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
RELEASE = os.path.join(HERE, "release.sh")
REMOTE = os.path.join(HERE, "remote-sign.sh")
MACHO = b"\xcf\xfa\xed\xfe" + b"\0" * 28

STUBS = {
    # The "remote" is this machine: run the command string with bash.
    "ssh": 'echo "ssh $*" >> "$LOG"; while [ "${1#-}" != "$1" ]; do shift; done; shift; exec bash -c "$*"',
    "rsync": 'echo "rsync $*" >> "$LOG"; a=(); for x in "$@"; do a+=("${x#signhost:}"); done; exec /usr/bin/rsync "${a[@]}"',
    "codesign": 'echo "codesign $*" >> "$LOG"; [ -z "${FAIL_CODESIGN:-}" ] || exit 1; exit 0',
    "security": 'echo "security $*" >> "$LOG"',
    "hdiutil": 'echo "hdiutil $*" >> "$LOG"; for x in "$@"; do last=$x; done; echo dmg > "$last"',
    "spctl": 'echo "spctl $*" >> "$LOG"; echo "$3: accepted" >&2; echo "source=Notarized Developer ID" >&2; echo "origin=Developer ID Application: Example (ABCDE12345)" >&2',
    "xcrun": (
        'echo "xcrun $*" >> "$LOG"\n'
        'if [ "$1 $2" = "notarytool submit" ]; then echo "{\\"id\\":\\"sub-1\\",\\"status\\":\\"${NOTARY_STATUS:-Accepted}\\"}"; fi\n'
        'if [ "$1 $2" = "notarytool log" ]; then echo "{\\"teamId\\":\\"ABCDE12345\\",\\"issues\\":[]}"; fi\n'
        'if [ "$1 $2" = "stapler validate" ]; then echo "The validate action worked!"; fi\n'
        'exit 0'),
    "gh": 'echo "gh $*" >> "$LOG"',
}


def write(path, data, mode=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb" if isinstance(data, bytes) else "w") as f:
        f.write(data)
    if mode:
        os.chmod(path, mode)


def fake_app(path):
    write(os.path.join(path, "Contents/Info.plist"), plistlib.dumps({"CFBundleExecutable": "main"}))
    write(os.path.join(path, "Contents/MacOS/main"), MACHO)
    write(os.path.join(path, "Contents/MacOS/helper"), MACHO)
    write(os.path.join(path, "Contents/PlugIns/P.plugin/Contents/Info.plist"), plistlib.dumps({"CFBundleExecutable": "P"}))
    write(os.path.join(path, "Contents/PlugIns/P.plugin/Contents/MacOS/P"), MACHO)


class Pipeline(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = self.tmp.name
        self.log = os.path.join(t, "log")
        self.stubs = os.path.join(t, "bin")
        for name, body in STUBS.items():
            write(os.path.join(self.stubs, name), "#!/bin/bash\n" + body + "\n", 0o755)
        self.remote_tmp = os.path.join(t, "remote-tmp")
        os.makedirs(self.remote_tmp)
        self.app = os.path.join(t, "src", "Fake.app")
        fake_app(self.app)
        self.out = os.path.join(t, "out")
        write(os.path.join(t, "notary.env"), "K_ID=key-id-value\nK_ISS=issuer-value\nK_PATH=/keys/AuthKey.p8\n")
        write(os.path.join(t, "pw.env"), "PW=hunter2-secret\n")
        self.env = {
            "PATH": self.stubs + ":/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": t,
            "TMPDIR": self.remote_tmp,
            "LOG": self.log,
            "SIGN_HOST": "signhost",
            "SIGN_IDENTITY": "Developer ID Application: Example",
            "NOTARY_ENV_FILE": os.path.join(t, "notary.env"),
            "NOTARY_KEY_ID_VAR": "K_ID",
            "NOTARY_ISSUER_VAR": "K_ISS",
            "NOTARY_KEY_PATH_VAR": "K_PATH",
            "SIGN_KEYCHAIN": "~/kc/login.keychain-db",
            "SIGN_KEYCHAIN_PASSWORD_FILE": os.path.join(t, "pw.env"),
            "SIGN_KEYCHAIN_PASSWORD_KEY": "PW",
            # The stubbed keychain unlock: no real Security.framework call in tests.
            "RELEASE_HELPERS_FAKE_KEYCHAIN": "1",
        }

    def tearDown(self):
        self.tmp.cleanup()

    def run_release(self, *args, **env):
        e = dict(self.env)
        e.update(env)
        return subprocess.run(["bash", RELEASE, *args], env=e, capture_output=True, text=True, timeout=60)

    def logged(self):
        try:
            return open(self.log).read().splitlines()
        except FileNotFoundError:
            return []

    def remote_dirs_left(self):
        return [d for d in os.listdir(self.remote_tmp) if d.startswith("floaterm-release.")]

    # --- arguments and config -------------------------------------------------

    def test_unknown_option_exits_2(self):
        r = self.run_release("--bogus")
        self.assertEqual(r.returncode, 2)
        self.assertIn("--bogus", r.stderr)

    def test_help_exits_0(self):
        r = self.run_release("--help")
        self.assertEqual(r.returncode, 0)
        self.assertIn("SIGN_HOST", r.stdout)

    def test_each_required_variable_is_checked(self):
        for var in ("SIGN_HOST", "SIGN_IDENTITY", "NOTARY_ENV_FILE"):
            r = self.run_release("--check", **{var: ""})
            self.assertEqual(r.returncode, 2, var)
            self.assertIn(var, r.stderr)

    def test_publish_requires_release_repo(self):
        r = self.run_release("--check", "--publish")
        self.assertEqual(r.returncode, 2)
        self.assertIn("RELEASE_REPO", r.stderr)

    def test_check_passes_with_full_config_and_touches_nothing(self):
        r = self.run_release("--check", "--app", self.app)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("config ok", r.stdout)
        self.assertEqual(self.logged(), [])

    def test_option_needing_value_without_one_exits_2(self):
        for opt in ("--app", "--out", "--tag", "--notes-file"):
            self.assertEqual(self.run_release(opt).returncode, 2, opt)

    def test_missing_app_exits_2(self):
        r = self.run_release("--app", os.path.join(self.tmp.name, "nope.app"), "--out", self.out)
        self.assertEqual(r.returncode, 2)
        self.assertEqual(self.logged(), [])

    # --- full run ---------------------------------------------------------------

    def test_full_run_signs_inside_out_notarizes_and_cleans_up(self):
        r = self.run_release("--app", self.app, "--out", self.out, "--tag", "v9.9.9")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        log = self.logged()
        signs = [l for l in log if l.startswith("codesign --force")]
        self.assertEqual(len(signs), 3)
        self.assertTrue(signs[0].endswith("/Contents/PlugIns/P.plugin") or signs[0].endswith("/Contents/MacOS/helper"))
        self.assertTrue(signs[-1].endswith("/Fake.app"))
        for s in signs:
            self.assertIn("--options runtime", s)
            self.assertIn("--timestamp", s)
            self.assertNotIn("--deep", s)
        self.assertIn("--entitlements", signs[-1])
        helper = [s for s in signs if s.endswith("/Contents/MacOS/helper")][0]
        plugin = [s for s in signs if s.endswith("/P.plugin")][0]
        # Only the app's main executable gets the app entitlements (TCC, Apple Events...):
        # helpers and nested code are signed with hardened runtime and no entitlements.
        self.assertNotIn("--entitlements", helper)
        self.assertNotIn("--entitlements", plugin)
        self.assertEqual(sum("--entitlements" in s for s in signs), 1)
        # keychain locked after signing and again on exit, never unlocked through `security`
        self.assertFalse(any("unlock-keychain" in l for l in log))
        locks = [i for i, l in enumerate(log) if l.startswith("security lock-keychain")]
        self.assertGreaterEqual(len(locks), 1)
        self.assertLess(log.index(signs[-1]), locks[0])
        submit = [l for l in log if l.startswith("xcrun notarytool submit")]
        self.assertEqual(len(submit), 1)
        self.assertLess(locks[0], log.index(submit[0]))  # locked before the long notary wait
        self.assertTrue(any(l.startswith("xcrun stapler staple") for l in log))
        # outputs
        files = sorted(os.listdir(self.out))
        self.assertIn("Fake-9.9.9-macos.zip", files)
        self.assertIn("SHA256SUMS", files)
        sums = open(os.path.join(self.out, "SHA256SUMS")).read()
        self.assertIn("Fake-9.9.9-macos.zip", sums)
        # remote cleanup and no publish without --publish
        self.assertEqual(self.remote_dirs_left(), [])
        self.assertFalse(any(l.startswith("gh ") for l in log))
        # secrets never printed; team id masked
        for secret in ("hunter2", "key-id-value", "issuer-value", "ABCDE12345"):
            self.assertNotIn(secret, r.stdout + r.stderr)

    def test_password_never_on_a_command_line(self):
        self.run_release("--app", self.app, "--out", self.out)
        self.assertNotIn("hunter2", open(self.log).read())

    def test_source_app_is_not_modified(self):
        before = sorted(os.walk(self.app))
        self.run_release("--app", self.app, "--out", self.out)
        self.assertEqual(before, sorted(os.walk(self.app)))

    def test_dmg_is_signed_notarized_and_stapled(self):
        r = self.run_release("--app", self.app, "--out", self.out, "--tag", "v1.0.0", "--dmg")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        log = self.logged()
        self.assertTrue(any(l.startswith("hdiutil create") for l in log))
        self.assertTrue(any(l.startswith("codesign --force") and l.endswith(".dmg") for l in log))
        submit = [l for l in log if l.startswith("xcrun notarytool submit")]
        self.assertEqual(len(submit), 1)
        self.assertIn(".dmg", submit[0])
        self.assertIn("Fake-1.0.0-macos.dmg", os.listdir(self.out))

    def test_codesign_failure_still_locks_keychain_and_removes_remote_dir(self):
        r = self.run_release("--app", self.app, "--out", self.out, FAIL_CODESIGN="1")
        self.assertNotEqual(r.returncode, 0)
        log = self.logged()
        self.assertTrue(any(l.startswith("security lock-keychain") for l in log))
        self.assertFalse(any(l.startswith("xcrun notarytool submit") for l in log))
        self.assertEqual(self.remote_dirs_left(), [])

    def test_rejected_notarization_fails_and_cleans_up(self):
        r = self.run_release("--app", self.app, "--out", self.out, NOTARY_STATUS="Invalid")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("Invalid", r.stdout + r.stderr)
        self.assertNotIn("ABCDE12345", r.stdout + r.stderr)
        self.assertTrue(any(l.startswith("security lock-keychain") for l in self.logged()))
        self.assertEqual(self.remote_dirs_left(), [])

    def test_publish_runs_gh_with_repo_tag_and_assets(self):
        r = self.run_release("--app", self.app, "--out", self.out, "--tag", "v2.0.0", "--publish",
                             RELEASE_REPO="example/floaterm")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        gh = [l for l in self.logged() if l.startswith("gh ")]
        self.assertEqual(len(gh), 1)
        self.assertIn("release create v2.0.0", gh[0])
        self.assertIn("--repo example/floaterm", gh[0])
        self.assertIn("Fake-2.0.0-macos.zip", gh[0])
        self.assertIn("SHA256SUMS", gh[0])

    def test_clean_remote_removes_leftover_work_dirs_only(self):
        for d in ("floaterm-release.aaaaaa", "floaterm-release.bbbbbb", "other-dir"):
            os.makedirs(os.path.join(self.remote_tmp, d, "x"))
        r = self.run_release("--clean-remote")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.remote_dirs_left(), [])
        self.assertIn("other-dir", os.listdir(self.remote_tmp))
        self.assertIn("removed 2", r.stdout)

    def test_without_password_file_keychain_is_left_alone(self):
        r = self.run_release("--app", self.app, "--out", self.out, SIGN_KEYCHAIN_PASSWORD_FILE="")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertFalse(any(l.startswith("security lock-keychain") for l in self.logged()))


class StaticChecks(unittest.TestCase):
    def test_password_never_reaches_argv_in_shell_scripts(self):
        for path in (RELEASE, REMOTE):
            src = open(path).read()
            self.assertNotIn("unlock-keychain", src)
            self.assertNotIn("set -x", src)

    def test_scripts_have_no_baked_in_hosts_or_identities(self):
        for path in (RELEASE, REMOTE):
            src = open(path).read()
            self.assertIsNone(re.search(r"Developer ID Application: \w", src), path)

    def test_scripts_are_executable(self):
        for path in (RELEASE, REMOTE):
            self.assertTrue(os.stat(path).st_mode & stat.S_IXUSR, path)


if __name__ == "__main__":
    unittest.main()
