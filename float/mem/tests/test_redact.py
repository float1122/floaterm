from memcore.redact import MASK, redact


def test_known_secret_formats_are_masked():
    samples = [
        "key sk" "-proj-abcdefghijklmnopqrstuvwxyz123456",
        "sk-" "ant-api03-abcdefghijklmnopqrstuvwx",
        "toss live_sk_ABCDEFGHIJKLmnop",
        "AK" "IAABCDEFGHIJKLMNOP",
        "gh" "p_abcdefghijklmnopqrstuvwxyz0123",
        "xo" "xb-1234567890-abcdefghij",
        "AIzaSyA1234567890abcdefghijklmnopqrstu",
        "bot 1234567890:ABCdefGHIjklMNOpqrSTUvwxYZ0123456789a",
        "Authorization: Bearer abcdefghijklmnop1234567890",
        "ey" "JhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdefghijklmnopqrstu",
        "-----BEGIN RSA PRIV" "ATE KEY-----\nMIIEow\n-----END RSA PRIVATE KEY-----",
        "postgres://admin:hunter22@db.example.com/x",
    ]
    for s in samples:
        out = redact(s)
        assert MASK in out, s
        assert "hunter22" not in out and "MIIEow" not in out and "abcdefghijklmnopqrst" not in out, out


def test_key_value_secrets_in_english_and_korean():
    assert redact("password=SuperSecret99") == "password=" + MASK
    assert redact("비밀번호: abc12345!") == "비밀번호: " + MASK
    assert redact('api_key: "zzzzzz123456"').startswith('api_key: "' + MASK)


def test_card_numbers_only_when_luhn_valid():
    assert MASK in redact("카드 4111 1111 1111 1111 결제")
    assert redact("주문번호 1234 5678 9012 3456") == "주문번호 1234 5678 9012 3456"


def test_ordinary_text_untouched():
    text = "커밋 0dc2ae16a 배포, msg 101 승인, 쿠폰 SAMPLE 수정, 2000-01-01 00:00"
    assert redact(text) == text


def test_env_json_korean_and_basic_auth_secrets():
    assert "wJalr" not in redact("AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMIK7MDENG")
    assert "eyabc" not in redact("SUPABASE_SERVICE_ROLE_KEY=eyabcdefgh12345")
    assert "hunter2hunter" not in redact('{"password": "hunter2hunter"}')
    assert "hunter2hunter" not in redact("비밀번호는 hunter2hunter 이야")
    assert "dXNlcjpwYXNz" not in redact("Authorization: Basic dXNlcjpwYXNzd29yZA==")
    assert redact("비밀번호 바꿨어") == "비밀번호 바꿨어"
