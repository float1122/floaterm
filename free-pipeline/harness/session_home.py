"""Prepare a free session's HOME before entering the sandbox."""
from __future__ import annotations

import errno
import fcntl
import json
import logging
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
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
SESSION_ID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")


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
        fd = os.open(path.name, DIR_FLAGS, dir_fd=parent)
    except OSError as e:
        raise OSError(f"{path}: cannot open directory without following symlinks: {e.strerror}") from e
    stack.callback(os.close, fd)
    _check_dir(path, os.fstat(fd))
    return fd


def _rename_exclusive(source: int, destination: int, old_name: str, new_name: str) -> None:
    import ctypes

    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin":
        rename = libc.renameatx_np
        no_replace = 0x00000004  # RENAME_EXCL
    else:
        rename = getattr(libc, "renameat2", None)
        if rename is None:
            raise OSError(errno.ENOTSUP, os.strerror(errno.ENOTSUP), new_name)
        no_replace = 1  # RENAME_NOREPLACE
    rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    if rename(source, os.fsencode(old_name), destination, os.fsencode(new_name), no_replace) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), new_name)


def _rename_new(directory: int, temporary: str, name: str) -> None:
    # Standard rename can overwrite a .gitconfig created by another process.
    if sys.platform == "darwin":
        _rename_exclusive(directory, directory, temporary, name)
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


def _history_is_safe(history: int) -> bool:
    count = size = 0
    with ExitStack() as cleanup:
        root = cleanup.enter_context(ExitStack())
        pending = [(history, root.enter_context(os.scandir(history)), root)]
        while pending:
            directory, entries, frame = pending[-1]
            entry = next(entries, None)
            if entry is None:
                pending.pop()
                frame.close()
                continue
            count += 1
            if count > 5000:
                return False
            info = os.lstat(entry.name, dir_fd=directory)
            at_root = frame is root
            if stat.S_ISDIR(info.st_mode):
                if entry.name.lower() == "memory" or (at_root and not SESSION_ID.fullmatch(entry.name)):
                    return False
                child = cleanup.enter_context(ExitStack())
                fd = os.open(entry.name, DIR_FLAGS, dir_fd=directory)
                child.callback(os.close, fd)
                if not os.path.samestat(info, os.fstat(fd)):
                    return False
                pending.append((fd, child.enter_context(os.scandir(fd)), child))
            elif stat.S_ISREG(info.st_mode):
                if info.st_nlink != 1 or (at_root and not entry.name.endswith(".jsonl")):
                    return False
                size += info.st_size
                if size > 512 * 1024 * 1024:
                    return False
            else:
                return False
    return True


def _legacy_session_is_running(homes: int, old_name: str) -> bool:
    with ExitStack() as stack:
        data = os.open("..", DIR_FLAGS, dir_fd=homes)
        stack.callback(os.close, data)
        try:
            fd = os.open(f"qa-broker-{old_name}.pids", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=data)
        except FileNotFoundError:
            return False
        stack.callback(os.close, fd)
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return True
        pids = stack.enter_context(os.fdopen(fd, "rb", closefd=False))
        for line in pids:
            for value in line.split():
                try:
                    pid = int(value)
                    if pid > 0:
                        os.kill(pid, 0)
                        return True
                except PermissionError:
                    return True
                except (ProcessLookupError, ValueError, OverflowError):
                    continue
    return False


def _migrate_home(parent: int, config_fd: int, config: Path, repo: Path) -> None:
    try:
        canonical = repo.resolve()
    except OSError:
        return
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
            if _legacy_session_is_running(parent, old_name):
                return
            staging_path = config.parent.parent / f".migrate-{secrets.token_hex(8)}"
            os.mkdir(staging_path.name, 0o700, dir_fd=parent)
        except OSError:
            return

        staged = False
        try:
            staging = _open_dir(stack, parent, staging_path, create=False)
            os.rename(project, project, src_dir_fd=source, dst_dir_fd=staging)
            staged = True
            history = os.open(project, DIR_FLAGS, dir_fd=staging)
            stack.callback(os.close, history)
            if not _history_is_safe(history):
                return
            if not os.path.samestat(os.fstat(history), os.lstat(project, dir_fd=staging)):
                return
            destination = _open_dir(stack, config_fd, config / "projects")
            _rename_exclusive(staging, destination, project, project)
            staged = False
        except OSError:
            pass
        finally:
            if staged:
                try:
                    _rename_exclusive(staging, source, project, project)
                    staged = False
                except OSError:
                    logging.getLogger(__name__).warning("Legacy history retained in staging at %r", str(staging_path))
            if not staged:
                try:
                    os.rmdir(staging_path.name, dir_fd=parent)
                except OSError:
                    pass


def prepare_home(fake_home: Path, repo: Path | None = None) -> None:
    """Validate host-managed directories and install files relative to their open descriptors."""
    config = fake_home / ".claude"
    tmp = fake_home / "tmp"
    with ExitStack() as stack:
        fake_home.parent.mkdir(parents=True, exist_ok=True)
        parent = os.open(fake_home.parent, DIR_FLAGS)
        stack.callback(os.close, parent)
        _check_dir(fake_home.parent, os.fstat(parent))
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
