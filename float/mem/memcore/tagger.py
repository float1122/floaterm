"""Memory engine tag model client.

Any OpenAI-compatible completion server works (e.g. llama-server with a small
instruct model such as a Qwen3 0.6B/1.7B gguf). The prompt is ChatML (system +
'문장:' user turn) and the output is a JSON array of 3-10 tags. Tags are then
indexed memory-engine-style ('환율/3', autoIndex) per scope. The optional key is read at
runtime from a 0600 file and only ever used in the Authorization header. When no
server answers, memories are stored untagged and full-text search still works.
"""
import json
import os
import re
import stat
import threading
import urllib.error
import urllib.parse
import urllib.request
from typing import Callable, Dict, Iterable, List, Optional

# MEM_TAGGER_URL may list hosts, comma-separated, in try order (default: a local llama-server).
DEFAULT_URLS = [u.strip() for u in os.environ.get(
    "MEM_TAGGER_URL", "http://127.0.0.1:8081").split(",") if u.strip()]
DEFAULT_URL = DEFAULT_URLS[0]
DEFAULT_KEY_FILE = os.path.expanduser(os.environ.get("MEM_TAGGER_KEY_FILE", "~/.config/float-mem/tagger.key"))
MAX_CONCURRENCY = 2      # keep a shared tagger host responsive
MAX_INPUT_CHARS = 800    # appa tags summaries capped at SUMMARY_CAP_CHARS = 800
TIMEOUT = 60             # appa tag-service.client DEFAULT_TIMEOUT_MS = 60_000

SYSTEM = "너는 태그 생성기다. 출력은 JSON 배열 하나만."
USER_TMPL = "문장: {text}\n태그 3~10개. 너무 디테일하지 않게. 언더스코어 금지. JSON 배열만."

_SEM = threading.BoundedSemaphore(MAX_CONCURRENCY)
_THINK = re.compile(r"<think>[\s\S]*?</think>")


def _allowed_url(url: str) -> bool:
    """https anywhere; plain http only to this machine (a local llama-server)."""
    if url.startswith("https://"):
        return True
    return any(url == p or url.startswith(p + "/") or url.startswith(p + ":")
               for p in ("http://127.0.0.1", "http://localhost", "http://[::1]"))


class TaggerUnavailable(RuntimeError):
    pass


def build_prompt(text: str) -> str:
    user = USER_TMPL.format(text=text[:MAX_INPUT_CHARS])
    return (
        "<|im_start|>system\n" + SYSTEM + "<|im_end|>\n<|im_start|>user\n" + user
        + "<|im_end|>\n<|im_start|>assistant\n"
    )


def parse_output(raw: str) -> Optional[List[str]]:
    """Model text -> tag list, or None when the output breaks the schema."""
    if not isinstance(raw, str):
        return None
    body = _THINK.sub("", raw).strip()
    m = re.search(r"\[[\s\S]*?\]", body)
    if not m:
        return None
    try:
        arr = json.loads(m.group(0))
    except json.JSONDecodeError:
        return None
    if not isinstance(arr, list) or not all(isinstance(t, str) for t in arr):
        return None
    tags = []
    for t in arr:
        t = t.strip().strip("#")
        if not t or "_" in t or len(t) > 30:
            return None
        t = escape_base(t)
        if t not in tags:
            tags.append(t)
    return tags if 1 <= len(tags) <= 10 else None


def _read_key(path: str) -> str:
    try:
        st = os.stat(path)
    except FileNotFoundError as exc:
        raise TaggerUnavailable("tagger key file missing: %s" % path) from exc
    if st.st_mode & (stat.S_IRWXG | stat.S_IRWXO):
        raise TaggerUnavailable("tagger key file must be 0600: %s" % path)
    with open(path, encoding="utf-8") as f:
        key = f.read().strip()
    if not key:
        raise TaggerUnavailable("tagger key file empty")
    return key


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):  # never forward the key to another host
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)


LOOPBACK_HOSTS = ("127.0.0.1", "::1", "localhost")


def host_allowed(url: str, remote_ok: Iterable[str] = ()) -> bool:
    """May a prompt be sent to this tag host? Loopback (http or https) always; another host only over https
    and only when its hostname is exactly in `remote_ok` (the topic_tag_remote_ok config list)."""
    try:
        parts = urllib.parse.urlsplit(url.strip())
        host = (parts.hostname or "").lower()
    except ValueError:
        return False
    if not host or parts.scheme not in ("http", "https"):
        return False
    if host in LOOPBACK_HOSTS:
        return True
    return parts.scheme == "https" and host in {h.strip().lower() for h in remote_ok}


def allowed_urls(remote_ok: Iterable[str] = (), urls: Optional[List[str]] = None) -> List[str]:
    """The configured tag hosts (MEM_TAGGER_URL order) a prompt may go to."""
    ok = list(remote_ok)
    return [u for u in (DEFAULT_URLS if urls is None else urls) if host_allowed(u, ok)]


class RemoteTagger:
    def __init__(self, url: Optional[str] = None, key_file: str = DEFAULT_KEY_FILE,
                 urls: Optional[List[str]] = None, timeout: float = TIMEOUT):
        hosts = urls or ([url] if url else DEFAULT_URLS)
        if not hosts or any(not _allowed_url(u) for u in hosts):
            raise TaggerUnavailable("tagger URL must be https (or http on loopback)")
        self.urls = [u.rstrip("/") for u in hosts]
        self.url = self.urls[0]
        self.key_file = key_file
        self._key: Optional[str] = None
        self.timeout = timeout  # per request; the prompt hook passes a short one

    def _complete(self, prompt: str) -> str:
        if self._key is None:
            self._key = _read_key(self.key_file)
        body = json.dumps({"prompt": prompt, "max_tokens": 128, "temperature": 0.2, "stop": ["<|im_end|>"]}).encode()
        last = "none"
        for base in self.urls:  # first host that answers wins
            req = urllib.request.Request(
                base + "/v1/completions", data=body,
                headers={"Content-Type": "application/json", "Authorization": "Bearer " + self._key,
                         "User-Agent": "float-mem/0.1"})
            with _SEM:
                try:
                    with _OPENER.open(req, timeout=self.timeout) as resp:
                        data = json.load(resp)
                except (urllib.error.URLError, TimeoutError, OSError, ValueError) as exc:
                    last = type(exc).__name__
                    continue
            return ((data.get("choices") or [{}])[0]).get("text", "")
        raise TaggerUnavailable("tagger request failed on all hosts: %s" % last)

    def __call__(self, text: str) -> str:
        return self._complete(build_prompt(text))


def tag_text(text: str, complete: Callable[[str], str]) -> Optional[List[str]]:
    """Ask the model; one retry on a schema violation; None means 'store without tags'."""
    for _ in range(2):
        tags = parse_output(complete(text))
        if tags:
            return tags
    return None


# ---- tag index (autoIndex) --------------------------------------------------

def escape_base(tag: str) -> str:
    return tag.replace("\\", "_backslash_").replace("/", "_slash_")


def parse_tag(tag: str) -> Dict:
    parts = [p for p in tag.split("/") if p != ""]
    if parts and parts[0] == "ref":
        return {"base": None, "index": None, "is_ref": True, "target": "/".join(parts[1:])}
    if len(parts) >= 2 and parts[-1].isdigit():
        # "세션/9/0" (an already-indexed tag indexed again) -> base "세션", index 0.
        base = parts[:-1]
        while len(base) > 1 and base[-1].isdigit():
            base = base[:-1]
        return {"base": "/".join(base), "index": int(parts[-1]), "is_ref": False}
    return {"base": "/".join(parts), "index": None, "is_ref": False}


def base_of(tag: str) -> str:
    p = parse_tag(tag)
    return p["base"] or ""


def next_index(existing: Iterable[str], base: str) -> int:
    best = -1
    for t in existing:
        p = parse_tag(t)
        if p["base"] == base:
            best = max(best, p["index"] if p["index"] is not None else 0)
    return best + 1


def auto_index(base_tags: List[str], existing: Iterable[str]) -> List[str]:
    existing = list(existing)
    return ["%s/%d" % (b, next_index(existing, b)) for b in base_tags]


def render_tree(tags: Iterable[str], max_entries: int = 20) -> str:
    """buildTree + renderTreeAsContext: concepts in first-seen order, each with the number
    of indexed records under it; '최근 기억 구조:\n- 환율: 3개'."""
    root: Dict = {"children": {}, "count": 0}
    for t in tags:
        p = parse_tag(t)
        if p["is_ref"] or not p["base"]:
            continue
        node = root
        for seg in p["base"].split("/"):
            node = node["children"].setdefault(seg, {"children": {}, "count": 0})
        if p["index"] is not None:
            node["count"] += 1
    entries: List[str] = []

    def total(node) -> int:
        return node["count"] + sum(total(c) for c in node["children"].values())

    def walk(node, path):
        n = total(node)
        if n > 0:
            entries.append("- %s: %d개" % ("/".join(path), n))
        for key, child in node["children"].items():
            walk(child, path + [key])

    for key, child in root["children"].items():
        walk(child, [key])
    if not entries:
        return ""
    return "최근 기억 구조:\n" + "\n".join(entries[:max_entries])
