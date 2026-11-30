"""Build FreeLLMAPI's declarative startup config from config/providers.yaml + keys.env.

The output (~/.config/free-llm/freellmapi.config.json, mode 600) holds plaintext keys,
so it is written only under ~/.config and never printed.

- keys: one row per provider whose key variables are all present in keys.env
- models: per-model free limits and tool support from providers.yaml
- fallback: the chain order from providers.yaml (priority 1 = first); every other
  model already in the router DB is switched off in the chain, so only tested models route
- routing: strategy "priority" so the router walks the chain in our order
"""
from __future__ import annotations

import json
import re
import sqlite3
import sys
from pathlib import Path

import yaml

from harness.paths import KEYS_ENV, PROVIDERS_YAML, ROUTER_CONFIG, ROUTER_DB, ROUTER_ENV, read_env_file, write_private

TEMPLATE_VAR = re.compile(r"\{([A-Z][A-Z0-9_]*)\}")


def load_providers(path: Path = PROVIDERS_YAML) -> dict:
    data = yaml.safe_load(path.read_text()) or {}
    data.setdefault("providers", {})
    data.setdefault("chain", [])
    return data


def render_key(template: str, env: dict[str, str]) -> str | None:
    """Fill {VAR} placeholders from keys.env; None when any variable is missing."""
    names = TEMPLATE_VAR.findall(template)
    if not names or any(not env.get(n) for n in names):
        return None
    return TEMPLATE_VAR.sub(lambda m: env[m.group(1)], template)


def key_rows(providers: dict, env: dict[str, str]) -> list[dict]:
    rows = []
    for platform, meta in providers.items():
        if meta.get("lane") and meta["lane"] != "router":
            continue
        if meta.get("keyless"):
            rows.append({"platform": platform, "label": meta.get("label", "keyless"), "enabled": True})
            continue
        key = render_key(meta.get("key_template", ""), env)
        if key is None:
            continue
        rows.append({"platform": platform, "key": key, "label": meta.get("label", platform), "enabled": True})
    return rows


def configured_platforms(rows: list[dict]) -> set[str]:
    return {r["platform"] for r in rows}


def model_rows(chain: list[dict], platforms: set[str]) -> list[dict]:
    out = []
    for entry in chain:
        if entry["platform"] not in platforms:
            continue
        limits = entry.get("limits") or {}
        row = {
            "platform": entry["platform"],
            "modelId": entry["model"],
            "enabled": entry.get("enabled", True),
            "fallbackEnabled": entry.get("enabled", True),
            "supportsTools": True,
        }
        for src, dst in (("rpm", "rpmLimit"), ("rpd", "rpdLimit"), ("tpm", "tpmLimit"), ("tpd", "tpdLimit")):
            if isinstance(limits.get(src), int) and limits[src] > 0:
                row[dst] = limits[src]
        if isinstance(entry.get("context_window"), int):
            row["contextWindow"] = entry["context_window"]
        out.append(row)
    return out


def existing_models(db_path: Path = ROUTER_DB) -> list[tuple[str, str]]:
    """(platform, model_id) of chat models already in the router DB; empty before first boot."""
    if not db_path.exists():
        return []
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    try:
        return [(p, m) for p, m in con.execute("SELECT platform, model_id FROM models")]
    except sqlite3.Error:
        return []
    finally:
        con.close()


def fallback_rows(chain: list[dict], platforms: set[str], known: list[tuple[str, str]]) -> list[dict]:
    wanted = [(e["platform"], e["model"]) for e in chain if e["platform"] in platforms and e.get("enabled", True)]
    rows = [{"platform": p, "modelId": m, "priority": i + 1, "enabled": True} for i, (p, m) in enumerate(wanted)]
    chosen = set(wanted)
    known_set = set(known)
    # A chain model the router does not know yet is skipped by the router with a warning; keep it in the list.
    base = len(rows)
    for j, (p, m) in enumerate(sorted(known_set - chosen)):
        rows.append({"platform": p, "modelId": m, "priority": base + j + 1, "enabled": False})
    return rows


def build(providers_doc: dict, env: dict[str, str], admin: dict[str, str], known: list[tuple[str, str]]) -> dict:
    keys = key_rows(providers_doc["providers"], env)
    platforms = configured_platforms(keys)
    cfg = {
        "keys": keys,
        # chain models the bundled catalog lacks (e.g. gemini-3.8-flash) are created on the provider's platform
        "models": model_rows(providers_doc["chain"], platforms),
        "fallback": fallback_rows(providers_doc["chain"], platforms, known) if known else [],
        "routing": {"strategy": "priority"},
    }
    if admin.get("ADMIN_EMAIL") and admin.get("ADMIN_PASSWORD"):
        cfg["admin"] = {"email": admin["ADMIN_EMAIL"], "password": admin["ADMIN_PASSWORD"]}
    return cfg


def main() -> int:
    doc = load_providers()
    cfg = build(doc, read_env_file(KEYS_ENV), read_env_file(ROUTER_ENV), existing_models())
    write_private(ROUTER_CONFIG, json.dumps(cfg, indent=1))
    enabled = [f"{r['platform']}/{r['modelId']}" for r in cfg["fallback"] if r["enabled"]]
    print(f"keys for: {', '.join(sorted(configured_platforms(cfg['keys']))) or '(none)'}")
    print(f"chain ({len(enabled)}): {' > '.join(enabled) or '(router default until first boot)'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
