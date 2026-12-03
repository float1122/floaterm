"""Local JSONL audit log. Never contains the OC key (URLs are masked before they get here, and the
line is masked again on write)."""
from __future__ import annotations

import datetime
import json
import os
import stat
from pathlib import Path

from .net import mask

REPO_ROOT = Path(os.path.realpath(Path(__file__).resolve().parent.parent))
DEFAULT_DIR = REPO_ROOT / "logs"
LOG_DIR_ENV = "LEGAL_MCP_LOG_DIR"


def _is_safe_dir(st: os.stat_result) -> bool:
    return (
        stat.S_ISDIR(st.st_mode)
        and stat.S_IMODE(st.st_mode) == 0o700
        and st.st_uid == os.getuid()
    )


def _validate_env_dir(raw: str) -> Path:
    """Validate an absolute LEGAL_MCP_LOG_DIR (creating with 0700 if missing) without following symlinks."""
    if not raw or not os.path.isabs(raw):
        raise ValueError(f"{LOG_DIR_ENV}는 절대경로여야 함 (받은 경로: {raw})")
    cleaned = raw.rstrip(os.sep)
    if not cleaned or ".." in cleaned.split(os.sep):
        raise ValueError(f"{LOG_DIR_ENV} 경로가 올바르지 않음 (받은 경로: {raw})")
    try:
        st = os.lstat(cleaned)
    except FileNotFoundError:
        try:
            os.makedirs(cleaned, mode=0o700, exist_ok=False)
        except OSError as e:
            raise ValueError(f"{LOG_DIR_ENV} 디렉터리를 만들 수 없음 (받은 경로: {cleaned}: {e})") from None
        try:
            st = os.lstat(cleaned)
        except OSError as e:
            raise ValueError(f"{LOG_DIR_ENV} 경로를 확인할 수 없음 (받은 경로: {cleaned}: {e})") from None
    except OSError as e:
        raise ValueError(f"{LOG_DIR_ENV} 경로를 확인할 수 없음 (받은 경로: {cleaned}: {e})") from None
    if not _is_safe_dir(st):
        raise ValueError(f"{LOG_DIR_ENV}는 현재 사용자 소유의 0700 비심볼릭 디렉터리여야 함 (받은 경로: {cleaned})")
    try:
        fd = os.open(cleaned, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except OSError:
        raise ValueError(f"{LOG_DIR_ENV}는 현재 사용자 소유의 0700 비심볼릭 디렉터리여야 함 (받은 경로: {cleaned})") from None
    try:
        if not _is_safe_dir(os.fstat(fd)):
            raise ValueError(f"{LOG_DIR_ENV}는 현재 사용자 소유의 0700 비심볼릭 디렉터리여야 함 (받은 경로: {cleaned})")
    finally:
        os.close(fd)
    return Path(cleaned)


class AuditLog:
    """Audit log directory.

    When LEGAL_MCP_LOG_DIR is set, uses it only if it is an absolute path to a non-symlink directory
    (created with mode 0700 if missing) with mode 0700 owned by the current user; otherwise raises
    ValueError. When unset, uses the in-package logs directory. Explicit directory arguments must
    stay inside the legal-mcp folder.
    """

    def __init__(self, directory: str | os.PathLike | None = None):
        self._external = False
        if directory:
            resolved = Path(os.path.realpath(directory))
            if resolved != REPO_ROOT and REPO_ROOT not in resolved.parents:
                raise ValueError(f"LEGAL_MCP_LOG_DIR는 legal-mcp 폴더 안이어야 함 (받은 경로: {resolved})")
            self.dir = resolved
            return

        env_raw = os.environ.get(LOG_DIR_ENV, "").strip()
        if env_raw:
            self.dir = _validate_env_dir(env_raw)
            self._external = True
            return

        self.dir = DEFAULT_DIR

    def write(self, tool: str, keywords: dict, url: str, sha256: str, effective_date: str = "",
              status: str = "ok") -> None:
        now = datetime.datetime.now(datetime.timezone.utc).astimezone()
        row = {
            "ts": now.isoformat(timespec="seconds"),
            "tool": tool,
            "keywords": keywords,
            "url": url,
            "sha256": sha256,
            "시행일": effective_date,
            "status": status,
        }
        payload = (mask(json.dumps(row, ensure_ascii=False)) + "\n").encode("utf-8")
        filename = f"audit-{now:%Y%m%d}.jsonl"
        if self._external:
            # Re-open the dir with O_NOFOLLOW | O_DIRECTORY and verify mode/owner on the fd (no TOCTOU).
            dir_fd = os.open(self.dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                if not _is_safe_dir(os.fstat(dir_fd)):
                    raise OSError("LEGAL_MCP_LOG_DIR no longer meets 0700 / owner requirements")
                fd = os.open(filename, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600, dir_fd=dir_fd)
                try:
                    os.fchmod(fd, 0o600)
                    os.write(fd, payload)
                finally:
                    os.close(fd)
            finally:
                os.close(dir_fd)
            return

        if not self.dir.exists():
            self.dir.mkdir(parents=True, mode=0o700)
        os.chmod(self.dir, 0o700)  # inside the repo by construction, so tightening is safe
        path = self.dir / filename
        # O_NOFOLLOW: a symlink planted at the log path raises ELOOP instead of writing elsewhere.
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
        try:
            os.fchmod(fd, 0o600)
            os.write(fd, payload)
        finally:
            os.close(fd)
