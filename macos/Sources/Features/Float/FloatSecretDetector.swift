import Foundation

/// Finds secret-shaped values: the Swift twin of memcore `notes.secret_rule` (redact.py patterns, then
/// card numbers, long key-like blobs and values filled into the browser). Same rule ids, same order;
/// float/mem/tests/fixtures/secret_corpus.json is checked against both so they cannot drift apart.
///
/// Only rule ids come out, never the value or where it sits.
enum FloatSecretDetector {
    /// (rule id, pattern), in memcore/redact.py `_PATTERNS` order.
    static let rules: [(id: String, regex: NSRegularExpression)] = [
        ("private_key", #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z ]*PRIVATE KEY-----|$)"#),
        ("jwt", #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#),
        ("anthropic", #"\bsk-ant-[A-Za-z0-9_-]{16,}"#),
        ("openai", #"\bsk-(proj-|live-|test-)?[A-Za-z0-9_-]{20,}"#),
        ("toss", #"\b(live|test)_(sk|ck|gck|gsk)_[A-Za-z0-9]{10,}"#),
        ("stripe", #"\b(sk|rk|pk)_(live|test)_[A-Za-z0-9]{10,}"#),
        ("aws_key_id", #"\b(AKIA|ASIA)[A-Z0-9]{16}\b"#),
        ("github", #"\b(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}|\bgithub_pat_[A-Za-z0-9_]{20,}"#),
        ("slack", #"\bxox[abeprs]-[A-Za-z0-9-]{10,}|\bxapp-[A-Za-z0-9-]{10,}"#),
        ("google", #"\bAIza[0-9A-Za-z_-]{30,}"#),
        // Bot tokens also sit glued to "bot" in API URLs (…/bot123456789:AA…/sendMessage), where \b never matches.
        ("telegram_bot", #"(?:(?<=bot)|\b)\d{8,10}:[A-Za-z0-9_-]{30,40}(?![A-Za-z0-9_-])"#),
        ("bearer", #"(?i)\b(bearer)\s+[A-Za-z0-9._~+/=-]{16,}"#),
        ("basic_auth", #"(?i)\b(basic)\s+[A-Za-z0-9+/=]{12,}"#),
        ("env_secret", #"\b([A-Z0-9_]*(?:SECRET|TOKEN|PASSWORD|PASSWD|_KEY|APIKEY)[A-Z0-9_]*\s*=\s*["']?)([^\s"']{4,})"#),
        ("url_credentials", #"(?i)\b([a-z][a-z0-9+.-]*://)[^\s:/@]+:[^\s@/]+@"#),
        // key = value / key: value for secret-ish names (English + Korean, e.g. 비번은 값, 비밀번호=값).
        ("kv_secret", #"(?i)((?:api[_-]?key|secret(?:[_-]?key)?|access[_-]?token|refresh[_-]?token|auth[_-]?token|token|password|passwd|pwd|"#
            + #"client[_-]?secret|private[_-]?key|비밀번호|비번|패스워드|시크릿|보안\s?키|api\s?키)["']?(?:\s*[:=]|(?<=[호번드릿키])(?:은|는|이|가)?\s)\s*["']?)"#
            + #"([^\s"',;]{5,})"#),
    ].map { (id: $0.0, regex: try! NSRegularExpression(pattern: $0.1)) }

    /// Card-number candidates; a match counts only when it passes the Luhn check (`isCard`).
    static let card = try! NSRegularExpression(pattern: #"\b(?:\d[ -]?){13,19}\b"#)
    /// A long key-like run; counts only with upper case, lower case and digits (git SHAs pass).
    static let blob = try! NSRegularExpression(pattern: #"[A-Za-z0-9+/_=-]{32,}"#)
    /// Filled values this long or longer count anywhere in the text; shorter ones only as a whole word.
    static let filledMin = 6

    /// The first rule `text` breaks, or nil. `secrets` are values filled into the browser (FloatSecretRegistry).
    static func rule(_ text: String, secrets: [String] = []) -> String? {
        guard !text.isEmpty else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        for rule in rules where rule.regex.firstMatch(in: text, range: range) != nil {
            return rule.id
        }
        if hasCard(text) { return "card" }
        for match in blob.matches(in: text, range: range) {
            if let r = Range(match.range, in: text), isBlob(String(text[r])) { return "blob" }
        }
        if secrets.contains(where: { holdsFilled(text, $0) }) { return "filled" }
        return nil
    }

    static func hasCard(_ text: String) -> Bool {
        card.matches(in: text, range: NSRange(text.startIndex..., in: text)).contains { match in
            guard let r = Range(match.range, in: text) else { return false }
            return isCard(text[r].filter(\.isASCIIDigitCharacter))
        }
    }

    /// 13-19 digits, Luhn-valid, not one digit repeated.
    static func isCard(_ digits: String) -> Bool {
        guard (13...19).contains(digits.count), Set(digits).count > 1 else { return false }
        var total = 0
        for (index, char) in digits.reversed().enumerated() {
            guard var d = char.wholeNumberValue else { return false }
            if index % 2 == 1 {
                d *= 2
                if d > 9 { d -= 9 }
            }
            total += d
        }
        return total % 10 == 0
    }

    static func isBlob(_ run: String) -> Bool {
        run.contains(where: \.isUppercase) && run.contains(where: \.isLowercase) && run.contains(where: \.isASCIIDigitCharacter)
    }

    /// A filled value of 6+ characters anywhere; a shorter one (a PIN) as a whole word. Letter-only values
    /// under 4 characters (a carrier, a gender) are everyday words, not secrets.
    static func holdsFilled(_ text: String, _ secret: String) -> Bool {
        guard !secret.isEmpty else { return false }
        if secret.count >= filledMin { return text.contains(secret) }
        if secret.count < 4 && !secret.contains(where: \.isASCIIDigitCharacter) { return false }
        let pattern = #"(?<!\w)"# + NSRegularExpression.escapedPattern(for: secret) + #"(?!\w)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return true }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Short Korean label for a rule id (tool answers name the kind of value, never the value).
    static func label(_ rule: String) -> String {
        labels[rule] ?? rule
    }

    private static let labels: [String: String] = [
        "private_key": "개인 키 블록", "jwt": "JWT 토큰", "anthropic": "Anthropic 키(sk-ant-)", "openai": "sk- 키",
        "toss": "토스 키", "stripe": "Stripe 키", "aws_key_id": "AWS 키(AKIA)", "github": "GitHub 토큰(ghp_)",
        "slack": "Slack 토큰", "google": "Google 키(AIza)", "telegram_bot": "텔레그램 봇 토큰", "bearer": "Bearer 값",
        "basic_auth": "Basic 인증 값", "env_secret": "KEY=값 꼴", "url_credentials": "주소 안 아이디:비번",
        "kv_secret": "비밀번호·토큰 = 값 꼴", "card": "카드 번호", "blob": "긴 키 모양 문자열", "filled": "브라우저에 채운 비밀값",
    ]
}

private extension Character {
    var isASCIIDigitCharacter: Bool { isASCII && isNumber }
}
