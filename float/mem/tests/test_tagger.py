from memcore import tagger as tg


def test_prompt_matches_float_right_on_device_tagger():
    p = tg.build_prompt("환율 고쳐")
    assert p == ("<|im_start|>system\n너는 태그 생성기다. 출력은 JSON 배열 하나만.<|im_end|>\n<|im_start|>user\n"
                 "문장: 환율 고쳐\n태그 3~10개. 너무 디테일하지 않게. 언더스코어 금지. JSON 배열만.<|im_end|>\n"
                 "<|im_start|>assistant\n")


def test_parse_output_accepts_qwen_think_prefix():
    assert tg.parse_output('<think>\n\n</think>\n\n["환율", "앱A", "환율"]') == ["환율", "앱A"]


def test_parse_output_rejects_schema_violations():
    assert tg.parse_output("태그: 환율, 앱A") is None
    assert tg.parse_output('["a_b"]') is None
    assert tg.parse_output("[]") is None
    assert tg.parse_output('[1, 2]') is None


def test_retry_once_then_store_without_tags():
    calls = []

    def bad(text):
        calls.append(text)
        return "nope"
    assert tg.tag_text("x", bad) is None
    assert len(calls) == 2

    seq = iter(["nope", '["태그"]'])
    assert tg.tag_text("x", lambda t: next(seq)) == ["태그"]


def test_auto_index_and_tree():
    assert tg.auto_index(["감정", "고민"], ["감정/0", "감정/1", "고민/0"]) == ["감정/2", "고민/1"]
    assert tg.auto_index(["관계"], []) == ["관계/0"]
    assert tg.parse_tag("가족/어머니/0")["base"] == "가족/어머니"
    assert tg.escape_base("경로/파일") == "경로_slash_파일"
    tree = tg.render_tree(["환율/0", "환율/1", "앱A/0"])
    assert tree.splitlines() == ["최근 기억 구조:", "- 환율: 2개", "- 앱A: 1개"]


def test_remote_tagger_requires_https():
    import pytest
    with pytest.raises(tg.TaggerUnavailable):
        tg.RemoteTagger(url="http://tagger.example.com")


def test_double_index_tag_keeps_only_last_index():
    from memcore.tagger import parse_tag, render_tree
    assert parse_tag("세션/9/0") == {"base": "세션", "index": 0, "is_ref": False}
    tree = render_tree(["게임/1/0", "게임/3"])
    assert "게임/1" not in tree and "- 게임: 2개" in tree


def test_remote_tagger_falls_back_to_next_host(monkeypatch, tmp_path):
    import io, json, urllib.error
    from memcore import tagger
    key = tmp_path / "k"
    key.write_text("x")
    key.chmod(0o600)
    seen = []

    def fake_open(req, timeout=None):
        seen.append(req.full_url)
        if "first" in req.full_url:
            raise urllib.error.URLError("down")
        return io.BytesIO(json.dumps({"choices": [{"text": '["ok"]'}]}).encode())

    monkeypatch.setattr(tagger._OPENER, "open", fake_open)
    t = tagger.RemoteTagger(urls=["https://first.example", "https://second.example"], key_file=str(key))
    assert t("문장") == '["ok"]'
    assert [u.split("/v1")[0] for u in seen] == ["https://first.example", "https://second.example"]


def test_default_host_is_local_llama_server():
    from memcore import tagger
    assert tagger.DEFAULT_URLS == ["http://127.0.0.1:8081"]


def test_plain_http_only_on_loopback():
    from memcore import tagger
    assert tagger._allowed_url("http://127.0.0.1:8081")
    assert tagger._allowed_url("http://localhost:8081")
    assert not tagger._allowed_url("http://127.0.0.1.evil.com")
    assert not tagger._allowed_url("http://tagger.example.com")
