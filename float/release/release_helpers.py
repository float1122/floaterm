#!/usr/bin/env python3
"""Helpers for float/release (runs on the build Mac and on the signing Mac; Python 3.9+).

  release_helpers.py plan <App.app>                 inside-out codesign order, "kind<TAB>relpath" per line
  release_helpers.py env <file> <KEY>               print one value from a KEY=VALUE file
  release_helpers.py unlock <keychain> <file> <KEY> unlock a keychain with the password stored in <file>
  release_helpers.py status <keychain>              print "locked" or "unlocked"

`unlock` keeps the password in this process only: it never goes on a command
line, into a child's environment, or into any output.
"""
import ctypes
import os
import plistlib
import sys

BUNDLE_EXTS = (".app", ".framework", ".xpc", ".appex", ".plugin", ".bundle")
MACHO_MAGIC = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",  # 32-bit
    b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",  # 64-bit
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",  # universal
}


def die(msg):
    print(f"release_helpers: {msg}", file=sys.stderr)
    raise SystemExit(1)


def is_macho(path):
    try:
        with open(path, "rb") as f:
            return f.read(4) in MACHO_MAGIC
    except OSError:
        return False


def bundle_main_executable(bundle):
    """Real path of a bundle's main executable, or None."""
    if bundle.endswith(".framework"):
        name = os.path.splitext(os.path.basename(bundle))[0]
        exe = os.path.join(bundle, name)
        return os.path.realpath(exe) if os.path.exists(exe) else None
    try:
        with open(os.path.join(bundle, "Contents", "Info.plist"), "rb") as f:
            exe = plistlib.load(f).get("CFBundleExecutable")
    except (OSError, plistlib.InvalidFileException):
        return None
    return os.path.realpath(os.path.join(bundle, "Contents", "MacOS", exe)) if exe else None


def sign_plan(app):
    """Everything to codesign in `app`, deepest first, the app itself last.

    Returns [(kind, relpath)]: kind is "helper" for executables directly in
    Contents/MacOS (they run as the app and get its entitlements), "nested" for
    other code (frameworks, XPC services, plug-ins, dylibs), "app" for the app.
    A bundle's main executable is signed with its bundle, so it is not listed.
    Symlinks (framework Versions/Current etc.) are never followed.
    """
    app = os.path.abspath(app)
    if not (os.path.isdir(app) and app.endswith(".app")):
        die(f"not an app bundle: {app}")
    main_exes = set()
    app_main = bundle_main_executable(app)
    if app_main:
        main_exes.add(app_main)
    items = []
    for dirpath, dirnames, filenames in os.walk(app, followlinks=False):
        for d in list(dirnames):
            full = os.path.join(dirpath, d)
            if os.path.islink(full):
                dirnames.remove(d)
                continue
            if d.endswith(BUNDLE_EXTS):
                items.append(full)
                exe = bundle_main_executable(full)
                if exe:
                    main_exes.add(exe)
        for name in filenames:
            full = os.path.join(dirpath, name)
            if not os.path.islink(full) and is_macho(full):
                items.append(full)
    macos_dir = os.path.join(app, "Contents", "MacOS")
    plan = []
    for full in items:
        if os.path.isfile(full) and os.path.realpath(full) in main_exes:
            continue
        rel = os.path.relpath(full, app)
        kind = "helper" if os.path.isfile(full) and os.path.dirname(full) == macos_dir else "nested"
        plan.append((kind, rel))
    # A container is always shallower than what it holds: deepest first signs inside-out.
    plan.sort(key=lambda kp: (-kp[1].count("/"), kp[1]))
    plan.append(("app", "."))
    return plan


def expand(path, home=None):
    home = home if home is not None else os.path.expanduser("~")
    return home + path[1:] if path == "~" or path.startswith("~/") else path


def env_value(path, key):
    """Value of KEY in a KEY=VALUE file (optional `export`, optional quotes). Errors never show values."""
    try:
        with open(expand(path), "rb") as f:
            data = f.read()
    except OSError as e:
        die(f"cannot read env file ({e.strerror})")
    want = key.encode()
    for raw in data.splitlines():
        line = raw.strip()
        if not line or line.startswith(b"#"):
            continue
        if line.startswith(b"export "):
            line = line[7:].lstrip()
        name, sep, value = line.partition(b"=")
        if not sep or name.strip() != want:
            continue
        value = value.strip()
        if len(value) >= 2 and value[:1] == value[-1:] and value[:1] in (b"'", b'"'):
            value = value[1:-1]
        return value
    die(f"key {key} not found in env file")


class Security:
    """Security.framework keychain calls through ctypes."""

    def __init__(self):
        self.lib = ctypes.cdll.LoadLibrary("/System/Library/Frameworks/Security.framework/Security")
        self.lib.SecKeychainOpen.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_void_p)]
        self.lib.SecKeychainOpen.restype = ctypes.c_int32
        self.lib.SecKeychainUnlock.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_char_p, ctypes.c_bool]
        self.lib.SecKeychainUnlock.restype = ctypes.c_int32
        self.lib.SecKeychainGetStatus.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
        self.lib.SecKeychainGetStatus.restype = ctypes.c_int32

    def open(self, path):
        ref = ctypes.c_void_p()
        status = self.lib.SecKeychainOpen(path.encode(), ctypes.byref(ref))
        return status, ref

    def unlock(self, ref, password):
        return self.lib.SecKeychainUnlock(ref, len(password), password, True)

    def status(self, ref):
        bits = ctypes.c_uint32()
        status = self.lib.SecKeychainGetStatus(ref, ctypes.byref(bits))
        return status, bits.value


class FakeSecurity:
    """Test stand-in (RELEASE_HELPERS_FAKE_KEYCHAIN=1): touches no keychain."""

    def open(self, path):
        return 0, path

    def unlock(self, ref, password):
        return 0

    def status(self, ref):
        return 0, 0


def default_security():
    return FakeSecurity() if os.environ.get("RELEASE_HELPERS_FAKE_KEYCHAIN") == "1" else Security()


def unlock(keychain, env_file, key, security=None):
    password = env_value(env_file, key)
    if not password:
        die(f"key {key} is empty in env file")
    sec = security or default_security()
    status, ref = sec.open(expand(keychain))
    if status != 0:
        die(f"SecKeychainOpen failed (OSStatus {status})")
    status = sec.unlock(ref, password)
    del password
    if status != 0:
        die(f"SecKeychainUnlock failed (OSStatus {status})")
    print("keychain unlocked", file=sys.stderr)
    return 0


def keychain_status(keychain, security=None):
    sec = security or default_security()
    status, ref = sec.open(expand(keychain))
    if status == 0:
        status, bits = sec.status(ref)
    if status != 0:
        die(f"cannot read keychain status (OSStatus {status})")
    print("unlocked" if bits & 1 else "locked")  # kSecUnlockStateStatus
    return 0


def main(argv, security=None):
    if len(argv) == 2 and argv[0] == "plan":
        for kind, rel in sign_plan(argv[1]):
            print(f"{kind}\t{rel}")
        return 0
    if len(argv) == 3 and argv[0] == "env":
        sys.stdout.buffer.write(env_value(argv[1], argv[2]))
        sys.stdout.flush()
        return 0
    if len(argv) == 4 and argv[0] == "unlock":
        return unlock(argv[1], argv[2], argv[3], security=security)
    if len(argv) == 2 and argv[0] == "status":
        return keychain_status(argv[1], security=security)
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
