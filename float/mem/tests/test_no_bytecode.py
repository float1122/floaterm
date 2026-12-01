"""The CLI runs from inside the signed app bundle; it must never leave __pycache__ there."""
import os
import shutil
import subprocess
import sys

MEM_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def _bundle_copy(tmp_path):
    dest = tmp_path / "mem"
    (dest / "memcore").mkdir(parents=True)
    shutil.copy2(os.path.join(MEM_DIR, "mem"), dest / "mem")
    for name in os.listdir(os.path.join(MEM_DIR, "memcore")):
        if name.endswith(".py"):
            shutil.copy2(os.path.join(MEM_DIR, "memcore", name), dest / "memcore" / name)
    for name in os.listdir(MEM_DIR):
        if name.endswith(".json"):
            shutil.copy2(os.path.join(MEM_DIR, name), dest / name)
    return dest


def test_running_the_cli_writes_no_bytecode_next_to_it(tmp_path):
    dest = _bundle_copy(tmp_path)
    env = {k: v for k, v in os.environ.items() if k != "PYTHONDONTWRITEBYTECODE"}
    env["MEM_DB"] = str(tmp_path / "mem.db")
    env["HOME"] = str(tmp_path)
    # No -B here on purpose: callers (hooks, scripts) may forget it.
    subprocess.run([sys.executable, str(dest / "mem"), "search", "anything"], env=env,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
    leftovers = [root for root, dirs, _ in os.walk(dest) if "__pycache__" in dirs]
    assert leftovers == []
