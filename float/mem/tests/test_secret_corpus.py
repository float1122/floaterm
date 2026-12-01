"""The shared secret corpus: notes.secret_rule must flag each case with its rule (the Swift
FloatSecretDetector reads the same file, so the two detectors cannot drift apart)."""
import json
import os

from memcore.notes import secret_reason, secret_rule

CORPUS = os.path.join(os.path.dirname(__file__), "fixtures", "secret_corpus.json")


def _cases():
    with open(CORPUS, encoding="utf-8") as f:
        return json.load(f)["cases"]


def test_every_case_hits_its_rule():
    for case in _cases():
        text = "".join(case["parts"])
        got = secret_rule(text, case.get("secrets", []))
        assert got == case["rule"], (case["rule"], got, case["parts"][0][:6])


def test_reasons_never_echo_the_value():
    for case in _cases():
        if case["rule"] is None:
            continue
        text = "".join(case["parts"])
        reason = secret_reason(text, case.get("secrets", []))
        assert reason
        tail = case["parts"][-1]
        if len(tail) >= 8:
            assert tail not in reason
