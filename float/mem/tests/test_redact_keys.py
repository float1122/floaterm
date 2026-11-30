"""Key formats redact() must hide wherever they sit (e.g. a Telegram bot token glued to /bot in a URL).

Fake values are built at runtime so this file holds no key-shaped literal.
"""
from memcore.redact import MASK, redact

ALNUM = "Ab1Cd2Ef3Gh4Ij5Kl6Mn7Op8Qr9St0UvWxYz"


def fake(n: int, chars: str = ALNUM) -> str:
    return (chars * (n // len(chars) + 1))[:n]


def hidden(text: str, secret: str) -> bool:
    out = redact(text)
    return secret not in out and MASK in out


def test_telegram_bot_token_in_api_url_and_alone():
    tok = "1234567890:" + fake(34) + "-"            # ends in '-' like real tokens can
    assert hidden("https://api.telegram.org/bot%s/sendMessage?chat_id=1" % tok, tok)
    assert hidden("curl .../bot%s/getUpdates" % tok, tok)
    assert hidden("TOKEN 값 %s 확인" % tok, tok)
    assert hidden("(%s)" % tok, tok)
    assert redact("시각 2026:11 그리고 12:30") == "시각 2026:11 그리고 12:30"   # plain numbers stay


def test_common_provider_keys():
    cases = [
        "sk-ant-api03-" + fake(40),                    # Anthropic
        "sk-proj-" + fake(40),                         # OpenAI project key
        "sk-" + fake(48),                              # OpenAI legacy
        "AKIA" + fake(16, "ABCDEFGHIJKLMNOP0123456789"),  # AWS key id
        "AIza" + fake(35),                             # Google API key
        "ghp_" + fake(36),                             # GitHub PAT
        "gho_" + fake(36),                             # GitHub OAuth
        "xoxb-" + fake(12, "0123456789") + "-" + fake(24),  # Slack bot
        "xapp-1-" + fake(30),                          # Slack app-level
    ]
    for key in cases:
        assert hidden("key: %s end" % key, key), key[:6]
        assert hidden("https://x.example/api?k=%s&x=1" % key, key), key[:6]
