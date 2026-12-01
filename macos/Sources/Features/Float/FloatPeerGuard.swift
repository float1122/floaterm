import Foundation

/// Check 2 of the peer messenger, run on every message right before it is sent and right after it
/// arrives (the receiver never trusts the sender's checks). It works differently from check 1
/// (`mem secret-check`, pattern rules in Python) on purpose:
///   1. strict schema: no unknown keys, right types, lengths and enum values per message type;
///   2. character allow-list: no control, bidi, zero-width or tag characters, no code fences;
///   3. entropy: a long random-looking chunk is refused even when no pattern knows its shape;
///   4. a local, private deny-list: hosts.json names, ssh aliases, the home folder's user name and
///      ~/.config/floaterm/peer-denylist (names, services, numbers the owner never wants to leave).
/// Text is NFKC-normalized before 2-4, so full-width or compatibility look-alikes match too.
/// Only rule ids come out, never the text.
enum FloatPeerGuard {
    // MARK: Schema

    /// Keys a message may carry, by type. `v`, `id`, `from`, `seq`, `ts`, `type` and `sig` are always required.
    static let envelope: Set<String> = ["v", "id", "from", "seq", "ts", "type", "sig"]
    static let optional: [FloatPeerKind: Set<String>] = [
        .request: ["title", "body"],
        .reply: ["ref", "title", "body"],
        .status: ["ref", "state", "body"],
        .decline: ["ref", "reason", "body"],
        .revoke: [],
    ]
    static let required: [FloatPeerKind: Set<String>] = [
        .request: ["title"],
        .reply: ["ref", "body"],
        .status: ["ref", "state"],
        .decline: ["ref", "reason"],
        .revoke: [],
    ]

    /// The schema rule a wire object breaks, or nil.
    static func schemaRule(_ object: [String: Any]) -> String? {
        guard let rawType = object["type"] as? String, let kind = FloatPeerKind(rawValue: rawType) else { return "schema_type" }
        let allowed = envelope.union(optional[kind] ?? [])
        if object.keys.contains(where: { !allowed.contains($0) }) { return "schema_unknown_key" }
        for key in envelope.union(required[kind] ?? []) where object[key] == nil { return "schema_missing" }
        guard let v = object["v"] as? NSNumber, !isBool(v), v.intValue == FloatPeerProtocol.version else { return "schema_version" }
        guard let seq = object["seq"] as? NSNumber, !isBool(seq), seq.doubleValue == Double(seq.int64Value),
              seq.int64Value >= 1, seq.int64Value <= Int64(Int32.max) else { return "schema_seq" }
        for key in ["id", "from", "ts", "sig", "ref", "title", "body", "state", "reason"] {
            if let value = object[key], !(value is String) { return "schema_type_\(key)" }
        }
        guard let id = object["id"] as? String, isUUID(id) else { return "schema_id" }
        if let ref = object["ref"] as? String, !isUUID(ref) { return "schema_ref" }
        guard let from = object["from"] as? String, FloatPeerIdentity.isPeerID(from) else { return "schema_from" }
        guard let ts = object["ts"] as? String, FloatPeerProtocol.parseTimestamp(ts) != nil else { return "schema_ts" }
        guard let sig = object["sig"] as? String, let raw = Data(base64Encoded: sig), raw.count == 64 else { return "schema_sig" }
        if let title = object["title"] as? String {
            if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "schema_title_empty" }
            if title.count > FloatPeerProtocol.maxTitle { return "schema_title_length" }
            if title.contains(where: \.isNewline) { return "schema_title_newline" }
        }
        if let body = object["body"] as? String {
            if body.count > FloatPeerProtocol.maxBody { return "schema_body_length" }
            if body.split(separator: "\n", omittingEmptySubsequences: false).count > FloatPeerProtocol.maxLines { return "schema_body_lines" }
            if (required[kind] ?? []).contains("body"), body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "schema_body_empty" }
        }
        if let state = object["state"] as? String, FloatPeerState(rawValue: state) == nil { return "schema_state" }
        if let reason = object["reason"] as? String, FloatPeerDeclineReason(rawValue: reason) == nil { return "schema_reason" }
        return nil
    }

    /// The JSON bool bridge is an NSNumber too; `true` is never a version or a sequence number.
    private static func isBool(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    static func isUUID(_ text: String) -> Bool {
        text.count == 36 && UUID(uuidString: text) != nil
    }

    // MARK: Text

    /// The text rule `text` breaks, or nil. `denylist` holds the owner's private words (FloatPeerDenylist).
    static func textRule(_ text: String, denylist: [String]) -> String? {
        if let rule = characterRule(text) { return rule }
        let normalized = text.precomposedStringWithCompatibilityMapping
        for form in Set([text, normalized]) {
            if form.contains("```") || form.contains("~~~") { return "code_fence" }
            if let rule = urlRule(form) { return rule }
            if isHighEntropy(form) { return "entropy" }
            if denylisted(form, denylist: denylist) { return "denylist" }
        }
        return nil
    }

    /// Every scalar must be printable: line feed is the only control allowed (bodies may have lines).
    static func characterRule(_ text: String) -> String? {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0A: continue
            case 0x00...0x1F, 0x7F...0x9F: return "char_control"
            case 0x202A...0x202E, 0x2066...0x2069, 0x061C, 0x200E, 0x200F: return "char_bidi"
            case 0x200B...0x200D, 0x2060...0x2064, 0xFEFF, 0x180E, 0x034F, 0x115F, 0x1160, 0x3164, 0xFFA0: return "char_invisible"
            case 0xE0000...0xE007F: return "char_tag"
            case 0x2028, 0x2029, 0xFFF9...0xFFFB: return "char_control"
            case 0xD800...0xDFFF, 0xFFFE, 0xFFFF: return "char_control"
            case 0xE000...0xF8FF, 0xF0000...0x10FFFF: return "char_private_use"
            default: continue
            }
        }
        return nil
    }

    private static let url = try! NSRegularExpression(pattern: #"(?i)\b([a-z][a-z0-9+.-]*)://([^\s<>"']+)"#)
    private static let bareQuery = try! NSRegularExpression(pattern: #"(?i)\bwww\.[^\s]*[?#]"#)

    /// Only plain https:// links: no other scheme, no query or fragment, no user info.
    static func urlRule(_ text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        for match in url.matches(in: text, range: range) {
            guard let schemeRange = Range(match.range(at: 1), in: text), let restRange = Range(match.range(at: 2), in: text) else { continue }
            if text[schemeRange].lowercased() != "https" { return "url_scheme" }
            let rest = text[restRange]
            if rest.contains("?") || rest.contains("#") { return "url_query" }
            if rest.split(separator: "/", maxSplits: 1).first?.contains("@") == true { return "url_credentials" }
        }
        if bareQuery.firstMatch(in: text, range: range) != nil { return "url_query" }
        return nil
    }

    // MARK: Entropy

    /// A run of the base64 alphabet longer than this many characters is measured.
    static let entropyMinLength = 21
    private static let chunk = try! NSRegularExpression(pattern: #"[A-Za-z0-9+/=]{21,}"#)

    /// True when a long chunk looks random: letters and digits, not hex, letters and digits switch at least
    /// three times, and its Shannon entropy is at least 0.8 × log2(length). Words, camel-case names, dates,
    /// version numbers and git SHAs stay below it.
    static func isHighEntropy(_ text: String) -> Bool {
        chunk.matches(in: text, range: NSRange(text.startIndex..., in: text)).contains { match in
            guard let r = Range(match.range, in: text) else { return false }
            return looksRandom(String(text[r]))
        }
    }

    static func looksRandom(_ run: String) -> Bool {
        let chars = Array(run)
        guard chars.count >= entropyMinLength,
              chars.contains(where: { $0.isASCII && $0.isLetter }), chars.contains(where: { $0.isASCII && $0.isNumber }),
              !chars.allSatisfy({ $0.isHexDigit }) else { return false }
        var switches = 0
        for (a, b) in zip(chars, chars.dropFirst()) where (a.isLetter && b.isNumber) || (a.isNumber && b.isLetter) {
            switches += 1
        }
        guard switches >= 3 else { return false }
        return shannon(chars) >= 0.8 * log2(Double(min(chars.count, 64)))
    }

    static func shannon(_ chars: [Character]) -> Double {
        var counts: [Character: Int] = [:]
        for c in chars { counts[c, default: 0] += 1 }
        let n = Double(chars.count)
        return counts.values.reduce(0) { total, count in
            let p = Double(count) / n
            return total - p * log2(p)
        }
    }

    // MARK: Deny-list

    /// Whole-word (ASCII entries) or substring (others) match, ignoring case. Entries under 3 characters are ignored.
    static func denylisted(_ text: String, denylist: [String]) -> Bool {
        let lower = text.lowercased()
        for raw in denylist {
            let entry = raw.trimmingCharacters(in: .whitespaces).lowercased()
            guard entry.count >= 3 else { continue }
            if entry.allSatisfy({ $0.isASCII }) {
                let pattern = #"(?<![a-z0-9])"# + NSRegularExpression.escapedPattern(for: entry) + #"(?![a-z0-9])"#
                if let regex = try? NSRegularExpression(pattern: pattern),
                   regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil { return true }
            } else if lower.contains(entry) {
                return true
            }
        }
        return false
    }

    // MARK: Whole message

    /// Check 2 on a wire object: schema first, then every text field. Returns the rule id that blocks it, or nil.
    static func check(_ object: [String: Any], denylist: [String]) -> String? {
        if let rule = schemaRule(object) { return rule }
        for key in ["title", "body"] {
            if let text = object[key] as? String, let rule = textRule(text, denylist: denylist) { return rule }
        }
        return nil
    }
}

/// The owner's private words for check 2. Read fresh for each message; never part of the repository.
enum FloatPeerDenylist {
    static var defaultFile: URL { FloatPeerPaths.configDirectory.appendingPathComponent("peer-denylist") }

    /// hosts.json names and ssh aliases, the user name, and the deny-list file (one entry per line, # comments).
    static func load(file: URL = defaultFile, hosts: FloatRemoteHostsConfig = FloatRemoteHosts.load(),
                     userName: String = NSUserName()) -> [String] {
        var words = hosts.hosts.flatMap { [$0.name, $0.ssh] }
        words.append(userName)
        if let text = try? String(contentsOf: file, encoding: .utf8) {
            words += parse(text)
        }
        return words.filter { $0.count >= 3 }
    }

    static func parse(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }
}
