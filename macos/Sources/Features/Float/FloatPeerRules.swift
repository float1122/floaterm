import Foundation

/// Personal-detail, token and evasion rules for check 2: the Swift twin of memcore/peer_check.py (check 1).
/// The two checks run in different languages and processes; the shared corpus
/// float/mem/tests/fixtures/peer_corpus.json is checked against both so neither can fall behind.
///
/// A text is checked as written, NFKC-normalized, de-obfuscated (10[.]0[.]0[.]1, name(at)host) and, for the
/// rules that cannot misfire on glued words, compacted (whitespace and dashes removed). Only rule ids come out.
enum FloatPeerRules {
    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    // MARK: Personal details (peer_check._PII, in the same order)

    static let pii: [(id: String, regex: NSRegularExpression)] = [
        ("phone_kr", #"(?<!\d)01[016789][ .-]?\d{3,4}[ .-]?\d{4}(?!\d)"#),
        ("phone_intl_kr", #"\+82[ .-]?\(?0?\)?1[016789][ .-]?\d{3,4}[ .-]?\d{4}(?!\d)"#),
        ("phone_e164", #"(?<![\w+])\+[1-9](?:[ .-]?\d){7,14}(?!\d)"#),
        ("email", #"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+"#),
        ("path_users", #"(?i)(?<![\w.])/users/[^\s/]+"#),
        ("path_home", #"(?<![\w.])/home/[^\s/]+"#),
        ("path_tilde", #"(?<![\w])~/"#),
        ("path_volumes", #"(?i)(?<![\w.])/volumes/[^\s/]+"#),
        ("path_windows_users", #"(?i)\b[a-z]:[\\/]+users[\\/]"#),
        ("host_tailnet", #"(?i)\b[a-z0-9-]+(?:\.[a-z0-9-]+)*\.ts\.net\b"#),
        ("host_local", #"(?i)\b[a-z0-9-]+(?:\.[a-z0-9-]+)*\.local\b"#),
        ("host_internal", #"(?i)\b[a-z0-9-]+(?:\.[a-z0-9-]+)*\.(?:internal|lan|corp|intranet|home\.arpa)\b"#),
        ("mac_address", #"(?i)\b[0-9a-f]{2}(?:[:-][0-9a-f]{2}){5}\b"#),
    ].map { (id: $0.0, regex: regex($0.1)) }

    private static let phoneLocal = regex(#"(?<![\d.:/-])(\d{4})[ .-](\d{4})(?![\d.:/-])"#)
    private static let phoneLandline = regex(#"(?<![\d+])0(?:2|[3-6][1-5]|70|50[2-8])[ .-]?\d{3,4}[ .-]\d{4}(?!\d)"#)
    private static let ipv4 = regex(#"(?<![\d.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![\d.])"#)
    private static let ipDecimal = regex(#"(?<![\w.])(\d{8,10})(?![\w.])"#)
    private static let ipHex = regex(#"(?i)(?<![\w.])0x([0-9a-f]{8})(?![\w.])"#)
    private static let ipv6Private = regex(#"(?i)(?<![0-9a-z:])(?:f[cd][0-9a-f]{2}|fe[89ab][0-9a-f]):[0-9a-f]{0,4}:|(?<![0-9a-z:])::1(?![0-9a-z:])|::ffff:\d"#)
    private static let url = regex(#"(?i)\b([a-z][a-z0-9+.-]*)://([^\s<>"']+)"#)

    /// (network, prefix length); the same list as peer_check._PRIVATE_NETS.
    static let privateNets: [(UInt32, UInt32)] = [
        (0x0000_0000, 8), (0x0A00_0000, 8), (0x6440_0000, 10), (0x7F00_0000, 8), (0xA9FE_0000, 16), (0xAC10_0000, 12),
        (0xC000_0000, 24), (0xC000_0200, 24), (0xC0A8_0000, 16), (0xC612_0000, 15), (0xC633_6400, 24), (0xCB00_7100, 24),
        (0xF000_0000, 4),
    ]

    static func isPrivateV4(_ value: UInt32) -> Bool {
        privateNets.contains { net, bits in
            let mask: UInt32 = bits == 0 ? 0 : ~UInt32(0) << (32 - bits)
            return value & mask == net & mask
        }
    }

    // MARK: Tokens

    private static let hexRun = regex(#"(?<![0-9A-Fa-f])[0-9A-Fa-f]{32,}(?![0-9A-Fa-f])"#)
    private static let b64Run = regex(#"[A-Za-z0-9+=_-]{32,}"#)
    private static let uuid = regex(#"(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b"#)
    private static let webhook = regex(#"\bwhsec_[A-Za-z0-9+/=]{16,}"#)
    private static let kvEnglish = regex(#"(?i)\b(?:password|passwd|passphrase|pass\s?code|pin(?:\s?code)?|secret(?:\s?key)?|token|api\s?key|"#
        + #"access\s?key|private\s?key|credentials?)\s+(?:is|was|are|=|:)\s*["'\x{201C}\x{2018}]?([^\s"'\x{201D}\x{2019},.;]{4,})"#)
    static let kvEnglishWords: Set<String> = [
        "valid", "invalid", "wrong", "correct", "incorrect", "expired", "missing", "required", "empty", "unset", "changed",
        "rotated", "stored", "saved", "fine", "okay", "same", "different", "still", "being", "here", "there", "already",
        "gone", "used", "safe", "secure", "hidden", "redacted", "masked", "shared", "leaked", "broken", "long", "short",
        "weak", "strong", "needed", "known", "unknown", "never", "always", "only", "also", "just", "what", "that", "this",
        "your", "their", "mine", "yours", "ours", "theirs", "none", "fixed", "reset", "revoked", "removed", "deleted",
    ]

    // MARK: Evasion

    private static let deobfuscations: [(NSRegularExpression, String)] = [
        (regex(#"(?i)\s*[\[({<]\s*(?:\.|dot|점)\s*[\])}>]\s*"#), "."),
        (regex(#"(?i)\s*[\[({<]\s*(?:@|at|골뱅이)\s*[\])}>]\s*"#), "@"),
        (regex(#"\s*[\[({<]\s*:\s*[\])}>]\s*"#), ":"),
        (regex(#"(?i)(?<=\w)\s+dot\s+(?=\w)"#), "."),
    ]
    private static let splitters = regex(#"[\s\-\x{2010}-\x{2015}\x{2212}]+"#)
    private static let splitKeys: [NSRegularExpression] = [
        #"(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}"#,
        #"(?:AKIA|ASIA)[A-Z0-9]{16}"#,
        #"AIza[0-9A-Za-z_]{30,}"#,
        #"(?:live|test)_(?:sk|ck|gck|gsk)_[A-Za-z0-9]{10,}"#,
        #"(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{10,}"#,
        #"whsec_[A-Za-z0-9+/=]{16,}"#,
        #"eyJ[A-Za-z0-9_]{8,}\.[A-Za-z0-9_]{8,}"#,
    ].map(regex)
    private static let splitRandom: [NSRegularExpression] = [#"sk[A-Za-z0-9_]{32,}"#, #"(?:xox[abeprs]|xapp)[A-Za-z0-9]{16,}"#].map(regex)

    // MARK: Entry points

    /// The rule a text breaks (characters already passed), or nil. `secrets` are values filled into the browser.
    static func rule(_ text: String, secrets: [String] = []) -> String? {
        let normalized = text.precomposedStringWithCompatibilityMapping
        let plain = deobfuscate(normalized)
        var seen = Set<String>()
        for form in [text, normalized, plain] where seen.insert(form).inserted {
            if let rule = FloatSecretDetector.rule(form, secrets: secrets) ?? piiRule(form) ?? tokenRule(form) { return rule }
        }
        return compactRule(compact(plain))
    }

    static func piiRule(_ text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        for rule in pii where rule.regex.firstMatch(in: text, range: range) != nil { return rule.id }
        if let phone = phoneMore(text) { return phone }
        if privateIP(text) || ipNumber(text) { return "private_ip" }
        if ipv6Private.firstMatch(in: text, range: range) != nil { return "ipv6_private" }
        return urlRule(text)
    }

    static func tokenRule(_ text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        if webhook.firstMatch(in: text, range: range) != nil { return "webhook_secret" }
        if kvEnglishHit(text) { return "kv_secret_en" }
        if hexToken(withoutUUIDs(text)) { return "token_hex" }
        if b64Token(text) { return "token_b64" }
        return nil
    }

    static func compactRule(_ text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        if splitKeys.contains(where: { $0.firstMatch(in: text, range: range) != nil }) { return "split_key" }
        for pattern in splitRandom where strings(pattern, in: text).contains(where: generated) { return "split_key" }
        if hexToken(text) { return "split_key" }
        return piiRule(text)
    }

    static func deobfuscate(_ text: String) -> String {
        deobfuscations.reduce(text) { out, item in
            item.0.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: item.1)
        }
    }

    /// Whitespace and dashes removed (UUIDs dropped first, they are not values).
    static func compact(_ text: String) -> String {
        let cleaned = withoutUUIDs(text)
        return splitters.stringByReplacingMatches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned), withTemplate: "")
    }

    // MARK: Helpers

    private static func withoutUUIDs(_ text: String) -> String {
        uuid.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
    }

    private static func strings(_ pattern: NSRegularExpression, in text: String, group: Int = 0) -> [String] {
        pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: group), in: text).map { String(text[$0]) }
        }
    }

    /// Looks machine-made: 4+ digits, 4+ letters and 3+ switches between letters and digits.
    static func generated(_ run: String) -> Bool {
        let chars = Array(run)
        let digits = chars.filter { $0.isASCII && $0.isNumber }.count
        let letters = chars.filter { $0.isASCII && $0.isLetter }.count
        var switches = 0
        for (a, b) in zip(chars, chars.dropFirst()) {
            if (a.isNumber && b.isLetter) || (a.isLetter && b.isNumber) { switches += 1 }
        }
        return digits >= 4 && letters >= 4 && switches >= 3
    }

    private static func hexToken(_ text: String) -> Bool {
        strings(hexRun, in: text).contains { $0.count != 40 }
    }

    private static func b64Token(_ text: String) -> Bool {
        strings(b64Run, in: withoutUUIDs(text)).contains { run in
            !run.allSatisfy(\.isHexDigit) && generated(run)
        }
    }

    private static func kvEnglishHit(_ text: String) -> Bool {
        strings(kvEnglish, in: text, group: 1).contains { !kvEnglishWords.contains($0.lowercased()) }
    }

    private static func phoneMore(_ text: String) -> String? {
        for match in phoneLocal.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let a = Range(match.range(at: 1), in: text), let b = Range(match.range(at: 2), in: text) else { continue }
            let years = ["19", "20"]
            if !(years.contains(String(text[a].prefix(2))) && years.contains(String(text[b].prefix(2)))) { return "phone_local" }
        }
        return phoneLandline.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil ? "phone_landline" : nil
    }

    private static func privateIP(_ text: String) -> Bool {
        ipv4.matches(in: text, range: NSRange(text.startIndex..., in: text)).contains { match in
            var value: UInt32 = 0
            for group in 1...4 {
                guard let r = Range(match.range(at: group), in: text), let part = UInt32(text[r]), part <= 255 else { return false }
                value = value << 8 | part
            }
            return isPrivateV4(value)
        }
    }

    private static func ipNumber(_ text: String) -> Bool {
        if strings(ipDecimal, in: text, group: 1).contains(where: { UInt64($0).map { $0 <= UInt64(UInt32.max) && isPrivateV4(UInt32($0)) } ?? false }) {
            return true
        }
        return strings(ipHex, in: text, group: 1).contains { UInt32($0, radix: 16).map(isPrivateV4) ?? false }
    }

    /// Only plain https:// links: no other scheme, no query or fragment, no user info.
    static func urlRule(_ text: String) -> String? {
        for match in url.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let schemeRange = Range(match.range(at: 1), in: text), let restRange = Range(match.range(at: 2), in: text) else { continue }
            if text[schemeRange].lowercased() != "https" { return "url_scheme" }
            let rest = text[restRange]
            if rest.contains("?") || rest.contains("#") { return "url_query" }
            if rest.split(separator: "/", maxSplits: 1).first?.contains("@") == true { return "url_credentials" }
        }
        return nil
    }
}
