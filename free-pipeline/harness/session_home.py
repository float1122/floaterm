"""Prepare a free session's HOME before entering the sandbox."""
from __future__ import annotations

import fcntl
import json
import os
import re
import secrets
import stat
import sys
from contextlib import ExitStack
from pathlib import Path

from harness import sandbox
from harness.paths import ROOT

GIT_CONFIG = "[user]\n\tname = free-claude\n\temail = free-claude@localhost\n[init]\n\tdefaultBranch = main\n"


def _check_dir(path: Path, info: os.stat_result) -> None:
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
        raise PermissionError(f"{path}: expected a directory owned by the current user (no symlinks)")


def _open_dir(stack: ExitStack, parent: int, path: Path, *, create: bool = True) -> int:
    if create:
        try:
            os.mkdir(path.name, dir_fd=parent)
        except FileExistsError:
            pass
    try:
        fd = os.open(path.name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
    except OSError as e:
        raise OSError(f"{path}: cannot open directory without following symlinks: {e.strerror}") from e
    stack.callback(os.close, fd)
    _check_dir(path, os.fstat(fd))
    return fd


def _rename_new(directory: int, temporary: str, name: str) -> None:
    # Standard rename can overwrite a .gitconfig created by another process.
    if sys.platform == "darwin":
        import ctypes

        rename = ctypes.CDLL(None, use_errno=True).renameatx_np
        rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
        rename_excl = 0x00000004
        if rename(directory, os.fsencode(temporary), directory, os.fsencode(name), rename_excl) != 0:
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error), name)
    else:
        os.link(temporary, name, src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False)


def _write_file(directory: int, name: str, content: str, *, only_if_missing: bool = False) -> None:
    temporary = f".launcher-{secrets.token_hex(12)}"
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o666, dir_fd=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
        if only_if_missing:
            try:
                _rename_new(directory, temporary, name)
            except FileExistsError:
                pass
        else:
            os.replace(temporary, name, src_dir_fd=directory, dst_dir_fd=directory)
    finally:
        try:
            os.unlink(temporary, dir_fd=directory)
        except FileNotFoundError:
            pass


def _migrate_home(parent: int, config_fd: int, config: Path, repo: Path) -> None:
    canonical = repo.resolve()
    old_name = canonical.name
    if old_name in ("", "_harness", config.parent.name):
        return

    # Claude Code names a project dir by replacing every non-alphanumeric path character with "-".
    project = re.sub(r"[^A-Za-z0-9]", "-", str(canonical))
    legacy = config.parent.parent / old_name
    legacy_config = legacy / ".claude"
    with ExitStack() as stack:
        try:
            old_home_fd = _open_dir(stack, parent, legacy, create=False)
            old_config_fd = _open_dir(stack, old_home_fd, legacy_config, create=False)
            source = _open_dir(stack, old_config_fd, legacy_config / "projects", create=False)
            if os.listdir(source) != [project]:
                return
            history = os.open(project, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=source)
            stack.callback(os.close, history)
            destination = _open_dir(stack, config_fd, config / "projects")
        except OSError:
            return
        try:
            os.lstat(project, dir_fd=destination)
        except FileNotFoundError:
            os.rename(project, project, src_dir_fd=source, dst_dir_fd=destination)


def prepare_home(fake_home: Path, repo: Path | None = None) -> None:
    """Validate host-managed directories and install files relative to their open descriptors."""
    config = fake_home / ".claude"
    tmp = fake_home / "tmp"
    with ExitStack() as stack:
        fake_home.parent.mkdir(parents=True, exist_ok=True)
        parent = os.open(fake_home.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        stack.callback(os.close, parent)
        # Serialize migration and home creation across concurrent launches.
        fcntl.flock(parent, fcntl.LOCK_EX)
        home = _open_dir(stack, parent, fake_home)
        for path in (config, tmp):
            try:
                info = os.stat(path.name, dir_fd=home, follow_symlinks=False)
            except FileNotFoundError:
                continue
            _check_dir(path, info)
        config_fd = _open_dir(stack, home, config)
        _open_dir(stack, home, tmp)
        if repo is not None:
            _migrate_home(parent, config_fd, config, repo)

        instructions = (ROOT / "session" / "CLAUDE.md").read_text(encoding="utf-8")
        _write_file(config_fd, "CLAUDE.md", instructions.replace("__HOME__", str(Path.home())))
        _write_file(config_fd, "settings.json", json.dumps(sandbox.settings(), indent=2) + "\n")
        try:
            os.stat(".gitconfig", dir_fd=home, follow_symlinks=False)
        except FileNotFoundError:
            _write_file(home, ".gitconfig", GIT_CONFIG, only_if_missing=True)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: python -m harness.session_home FAKE_HOME REPO")
    try:
        prepare_home(Path(sys.argv[1]), Path(sys.argv[2]))
    except OSError as e:
        sys.exit(f"refused: cannot prepare session home: {e}")
