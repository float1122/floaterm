"""Pane -> memory scope.

1. FloatTerm preset: scopes.json (support folder; seeded from scopes.default.json) maps each
   preset name to a scope key. FloatTerm adds a key for every new preset.
2. Fallback for panes without a preset and for backfill: roles.json patterns and aliases.
"""
import hashlib
import json
import os
import re
from functools import lru_cache

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_CONFIG = os.path.join(HERE, "roles.json")
DEFAULT_SCOPES = os.path.join(HERE, "scopes.default.json")
SUPPORT_SCOPES = "~/Library/Application Support/FloatTerm/mem/scopes.json"
RESERVED = {"owner", "peer"}


def scopes_path() -> str:
    custom = os.path.expanduser(os.environ.get("MEM_SCOPES", SUPPORT_SCOPES))
    return custom if os.path.exists(custom) else DEFAULT_SCOPES


def load_presets(path: str) -> dict:
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, json.JSONDecodeError):
        return {}
    presets = data.get("presets", {}) if isinstance(data, dict) else {}
    return {k: v for k, v in presets.items() if isinstance(k, str) and isinstance(v, str)
            and re.match(r"^[a-z0-9]{1,32}$", v) and v not in RESERVED}


def scope_key_for(preset: str, taken: set) -> str:
    """Key for a new preset (same rule in FloatMemoryScopes.key): its ASCII slug, else a hash."""
    slug = re.sub(r"[^a-z0-9]", "", preset.lower())[:24]
    if slug and slug not in taken and slug not in RESERVED:
        return slug
    return "p" + hashlib.sha256(preset.encode("utf-8")).hexdigest()[:10]


class Roles:
    def __init__(self, config_path: str = DEFAULT_CONFIG, scopes_file: str = None):
        with open(config_path, encoding="utf-8") as f:
            data = json.load(f)
        self.roles = [dict(r, presets=[]) for r in data["roles"]]
        self.by_key = {r["key"]: r for r in self.roles}
        self.presets = load_presets(scopes_file or scopes_path())
        for preset, key in self.presets.items():
            role = self.by_key.get(key)
            if role is None:  # a scope that exists only as a preset
                role = {"key": key, "label": preset, "aliases": [], "presets": [],
                        "session_patterns": [], "cwd_patterns": [], "keywords": []}
                self.roles.append(role)
                self.by_key[key] = role
            role["presets"].append(preset)
            role["aliases"] = list(role.get("aliases", [])) + [preset]
        self._session = [(r["key"], re.compile(p, re.I)) for r in self.roles for p in r.get("session_patterns", [])]
        self._cwd = [(r["key"], re.compile(p)) for r in self.roles for p in r.get("cwd_patterns", [])]

    def keys(self):
        return [r["key"] for r in self.roles]

    def label(self, key):
        r = self.by_key.get(key)
        return r["label"] if r else key

    def from_alias(self, name):
        """Exact alias/label/key match (case-insensitive, '세션' suffix tolerated)."""
        if not name:
            return None
        n = name.strip().lower()
        n2 = n[:-2] if n.endswith("세션") else n
        for r in self.roles:
            names = {r["key"].lower(), r["label"].lower(), *[a.lower() for a in r.get("aliases", [])]}
            if n in names or n2 in names:
                return r["key"]
        return None

    def resolve(self, *, preset=None, session_name=None, cwd=None, name=None):
        """Best scope for a pane. Preset wins (appa/appb/appe share one cwd)."""
        if preset and preset in self.presets:
            return self.presets[preset]
        for cand in (session_name, name):
            if cand:
                k = self.from_alias(cand)
                if k:
                    return k
                for key, pat in self._session:
                    if pat.search(cand):
                        return key
        if cwd:
            for key, pat in self._cwd:
                if pat.search(cwd):
                    return key
        return None

    def infer_project(self, text):
        """Single project whose keywords appear in text; None when zero or ambiguous."""
        low = (text or "").lower()
        hits = {r["key"] for r in self.roles if any(k.lower() in low for k in r.get("keywords", []))}
        return hits.pop() if len(hits) == 1 else None


@lru_cache(maxsize=4)
def _load(config_path: str, scopes_file: str, mtime: float) -> Roles:
    return Roles(config_path, scopes_file)


def load(config_path: str = DEFAULT_CONFIG) -> Roles:
    path = scopes_path()
    try:
        mtime = os.path.getmtime(path)
    except OSError:
        mtime = 0.0
    return _load(config_path, path, mtime)


HEADER = re.compile(r"^\s*\[([^\]\n→]+?)\s*(?:→|->)\s*([^\]\n]+?)\]\s*")


def parse_header(text, roles: Roles):
    """'[앱A세션 → 컨트롤러] body' -> (from_key, to_key, body). Unknown names map via resolve()."""
    m = HEADER.match(text or "")
    if not m:
        return None, None, text
    a, b = m.group(1).strip(), m.group(2).strip()
    fa = roles.resolve(name=a) or a
    fb = roles.resolve(name=b) or b
    return fa, fb, text[m.end():]
