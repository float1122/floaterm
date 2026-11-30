"""Unit tests for the harness's own parts (config generation, quota windows, launcher guard)."""
from __future__ import annotations

import subprocess
from datetime import datetime, timezone

from harness import gen_config, status
from harness.paths import ROOT


def test_render_key_fills_vars_and_skips_missing():
    assert gen_config.render_key("{A}:{B}", {"A": "1", "B": "2"}) == "1:2"
    assert gen_config.render_key("{A}:{B}", {"A": "1"}) is None


def test_build_orders_chain_and_disables_the_rest():
    doc = {"providers": {"google": {"key_template": "{G}"}, "kilo": {"keyless": True}, "groq": {"key_template": "{Q}"}},
           "chain": [{"platform": "kilo", "model": "k1"}, {"platform": "google", "model": "g1", "limits": {"rpd": 20}},
                     {"platform": "google", "model": "g2", "enabled": False}, {"platform": "groq", "model": "q1"}]}
    cfg = gen_config.build(doc, {"G": "secret"}, {}, [("google", "g1"), ("google", "old"), ("kilo", "k1")])
    assert {k["platform"] for k in cfg["keys"]} == {"google", "kilo"}  # groq has no key -> skipped
    on = [(f["platform"], f["modelId"]) for f in cfg["fallback"] if f["enabled"]]
    assert on == [("kilo", "k1"), ("google", "g1")]
    off = {(f["platform"], f["modelId"]) for f in cfg["fallback"] if not f["enabled"]}
    assert ("google", "old") in off
    g1 = next(m for m in cfg["models"] if m["modelId"] == "g1")
    assert g1["rpdLimit"] == 20 and cfg["routing"]["strategy"] == "priority"


def test_google_window_resets_at_pacific_midnight():
    now = datetime(2026, 11, 10, 7, 30, tzinfo=timezone.utc)  # 23:30 PST on 11/09
    start, nxt = status.window("pacific-midnight", now)
    assert start == datetime(2026, 11, 9, 8, 0, tzinfo=timezone.utc)
    assert nxt == datetime(2026, 11, 10, 8, 0, tzinfo=timezone.utc)
    s2, n2 = status.window("utc-midnight", now)
    assert s2.hour == 0 and n2.day == 11


def test_launcher_refuses_main_service_repos(tmp_path):
    for repo in ("~/work/production-api", "~/work/payments"):
        path = repo.replace("~", str(__import__("pathlib").Path.home()))
        if not __import__("os").path.isdir(path):
            continue  # the example entries only exist on machines that have those repos
        p = subprocess.run([str(ROOT / "start-free-claude.sh"), path, "-p", "hi"], capture_output=True, text=True)
        assert p.returncode == 3 and "refused" in p.stderr
