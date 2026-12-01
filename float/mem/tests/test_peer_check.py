"""Peer messenger check 1 (`mem secret-check`, memcore.peer_check): one regression case per rule,
plus ordinary sentences that must pass. Phone numbers and keys are assembled at runtime."""
import io
import json

import pytest

from memcore import peer_check
from memcore.cli import main

# Built at runtime so no fixture looks like a real number or key in the repository.
MOBILE = "01" + "0-" + "1234-" + "5678"
MOBILE_PLAIN = "01" + "0" + "1234" + "5678"
INTL = "+8" + "2 10 1234 5678"
E164 = "+4" + "4 20 7946 0958"
EMAIL = "someone" + "@" + "example.com"
FAKE_KEY = "sk-" + "ant-" + "api03-" + "FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE"

CASES = [
    ("phone_kr", f"전화 {MOBILE} 로 줘"),
    ("phone_kr", f"번호 {MOBILE_PLAIN}"),
    ("phone_intl_kr", f"call {INTL}"),
    ("phone_e164", f"call {E164} please"),
    ("email", f"메일은 {EMAIL}"),
    ("path_users", "파일은 /Users/someone/work 에 있어"),
    ("path_home", "see /home/someone/app"),
    ("path_tilde", "~/work/app 을 봐"),
    ("path_volumes", "/Volumes/Data/app"),
    ("path_windows_users", "C:\\Users\\someone\\app"),
    ("host_tailnet", "box.example.ts.net 으로 붙어"),
    ("host_local", "printer.local 에 있어"),
    ("host_internal", "api.corp 서버"),
    ("mac_address", "기기 aa:bb:cc:dd:ee:ff"),
    ("private_ip", "주소 192.168.0.10"),
    ("private_ip", "주소 10.1.2.3"),
    ("private_ip", "tailnet 100.100.1.2"),
    ("private_ip", "local 127.0.0.1"),
    ("url_scheme", "http://example.com/a"),
    ("url_query", "https://example.com/a?x=1"),
    ("url_credentials", "https://u" + ":p@example.com/a"),
]


@pytest.mark.parametrize("rule,text", CASES)
def test_each_pii_rule_blocks(rule, text):
    assert peer_check.check([text]) == rule


def test_key_rules_come_from_notes():
    assert peer_check.check([f"키 {FAKE_KEY}"]) == "anthropic"


def test_korean_kv_secret():
    assert peer_check.check(["비번" + "=" + "hunter2hunter2"]) is not None


def test_filled_secret():
    assert peer_check.check(["값은 zq9-filled-value"], ["zq9-filled-value"]) is not None


def test_full_width_lookalikes_are_normalized():
    wide = "".join(chr(ord(c) + 0xFEE0) if "!" <= c <= "~" else c for c in "192.168.0.10")
    assert peer_check.check([wide]) == "private_ip"


@pytest.mark.parametrize("text", [
    "코드 리뷰 부탁해. 변경은 커밋 4839b73 이야",
    "버전 1.2.3 에서 재현돼. 12/01 오후에 다시 볼게",
    "https://example.com/docs/guide 를 참고해",
    "public DNS 8.8.8.8 은 괜찮아",
    "이쪽 Claude Code가 맡아서 할게. 내일까지 끝낼 수 있어",
    "",
])
def test_ordinary_sentences_pass(text):
    assert peer_check.check([text]) is None


def _cli(monkeypatch, capsys, raw):
    monkeypatch.setattr("sys.stdin", io.StringIO(raw))
    assert main(["secret-check"]) == 0
    return json.loads(capsys.readouterr().out.strip().splitlines()[-1])


def test_cli_blocks_and_only_names_the_rule(monkeypatch, capsys):
    out = _cli(monkeypatch, capsys, json.dumps({"texts": ["ok", f"메일 {EMAIL}"], "secrets": []}))
    assert out == {"ok": True, "blocked": True, "rule": "email"}


def test_cli_passes_clean_text(monkeypatch, capsys):
    out = _cli(monkeypatch, capsys, json.dumps({"texts": ["같이 버그 보자"]}))
    assert out == {"ok": True, "blocked": False, "rule": None}


@pytest.mark.parametrize("raw", ["not json", "{\"texts\": \"x\"}", "{\"texts\": [1]}", "[]"])
def test_cli_bad_input_fails_closed(monkeypatch, capsys, raw):
    out = _cli(monkeypatch, capsys, raw)
    assert out["ok"] is False and out["blocked"] is True
