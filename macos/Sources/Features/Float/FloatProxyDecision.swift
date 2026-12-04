import CryptoKit
import Darwin
import Foundation

/// Proxy decisions (docs/floaterm/PROXY-DECISION.md): the controller decides for the owner, Floaterm posts the
/// pick with its reason and cited owner memories to the owner channels (owner bot, phone card) with OK / 바꿔, and
/// runs it after a few minutes of owner silence, or waits for an explicit reply. Pure rules here, unit-tested;
/// FloatProxyDecisionCenter wires them to the decisions file, the owner bot, memory and the controller pane.
enum FloatProxyDecision {
    static let maxQuestion = 500
    /// How much of the question the card and the bot message show (one line).
    static let maxQuestionShown = 200
    static let maxOption = 200
    static let maxReason = 140
    static let maxContext = 1000
    static let maxCites = 20
    static let maxExcerpt = 100
    static let maxReplyText = 1000
    static let halfLifeDays = 90.0
    /// Shared words (memory text vs question + pick) a 오너결정논리 cite needs before the timer may run the card.
    static let minOverlap = 2
    /// Held (and hold-mode) cards expire after this; nothing runs.
    static let holdExpiry: TimeInterval = 24 * 3600
    /// An auto card still open this long after its first deadline (app closed or asleep) expires instead of running.
    static let staleAutoExpiry: TimeInterval = 6 * 3600
    /// A result line not typed into the controller pane within this long after the result is dropped.
    static let lineTTL: TimeInterval = 6 * 3600
    /// Busy-pane retries per result line before it is dropped.
    static let maxDeliverAttempts = 720
    static let lineHeader = "Floaterm 결정"

    /// Categories that never run on the timer, whatever the settings say.
    static let defaultCategories = ["money", "delete_data", "credentials", "bulk_send", "legal"]
    /// The only categories that may run on the timer. Missing or anything else holds.
    static let plainCategories: Set<String> = ["general", "other", "ops", "release", "design", "schedule", "content",
                                               "research", "code"]
    /// Keyword families for the default categories. ASCII words match whole words (plus s/es/ed/d/ing), `stem*`
    /// matches any word starting with the stem; other words match as substrings, also with spaces removed.
    static let defaultKeywords: [String: [String]] = [
        "money": ["결제", "환불", "송금", "가격", "요금", "수수료", "정산", "지급", "입금", "출금", "청구", "구독료",
                  "구매", "구입", "이체", "급여", "해지", "支払", "支付",
                  "pay*", "refund*", "price*", "pricing", "invoice*", "charge", "billing", "fee", "purchase", "buy",
                  "transfer"],
        "delete_data": ["삭제", "지워", "지우", "지운", "초기화", "날려", "폐기", "제거", "없애", "파기", "리셋",
                        "削除", "删除",
                        "delet*", "drop", "dropp*", "remov*", "wipe", "wiping", "purg*", "truncat*", "rm -rf", "eras*"],
        "credentials": ["비밀번호", "비번", "토큰", "시크릿", "인증서", "권한", "api 키", "api키", "키 교체", "키 발급",
                        "password*", "token*", "secret", "api key", "apikey", "credential", "keychain", "ssh key",
                        "permission", "revoke", "rotate"],
        "bulk_send": ["단체", "일괄 발송", "전체 발송", "대량 발송", "전체 메일", "전체 공지", "뉴스레터", "푸시 발송",
                      "broadcast", "mass mail", "bulk", "newsletter", "everyone", "all users", "blast"],
        "legal": ["약관", "법률", "법적", "법령", "위법", "계약", "소송", "개인정보", "처리방침", "저작권", "세금", "세무",
                  "legal", "contract", "lawsuit", "terms of service", "privacy policy", "copyright", "tax", "gdpr",
                  "lawyer", "compliance", "license"],
    ]

    struct Refusal: Error, Equatable, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    enum Mode: String, Equatable { case auto, hold }

    enum Confidence: String, Equatable { case high, medium, low }

    enum State: String, Equatable {
        case pending, held, confirmed, overridden
        case autoExecuted = "auto_executed"
        case expired, superseded

        var isOpen: Bool { self == .pending || self == .held }
    }

    // MARK: Integrity

    /// HMAC-SHA256 (hex) over `domain` + the object without `mac` (sorted keys), keyed by FloatProxyDecisionKey.
    static func mac(_ object: [String: Any], domain: String, key: SymmetricKey) -> String? {
        var copy = object
        copy.removeValue(forKey: "mac")
        guard let body = try? JSONSerialization.data(withJSONObject: copy, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        let code = HMAC<SHA256>.authenticationCode(for: Data(domain.utf8) + body, using: key)
        return code.map { String(format: "%02x", $0) }.joined()
    }

    static func signed(_ object: [String: Any], domain: String = lineDomain, key: SymmetricKey) -> [String: Any] {
        var out = object
        out["mac"] = mac(object, domain: domain, key: key)
        return out
    }

    /// Constant-time check of the object's `mac`.
    static func isSigned(_ object: [String: Any], domain: String = lineDomain, key: SymmetricKey) -> Bool {
        guard let stored = (object["mac"] as? String).flatMap(unhex), stored.count == 32 else { return false }
        var copy = object
        copy.removeValue(forKey: "mac")
        guard let body = try? JSONSerialization.data(withJSONObject: copy, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return false
        }
        return HMAC<SHA256>.isValidAuthenticationCode(stored, authenticating: Data(domain.utf8) + body, using: key)
    }

    static let lineDomain = "floaterm-owner-decide-line\n"
    static let settingsDomain = "floaterm-owner-decide-settings\n"

    private static func unhex(_ text: String) -> Data? {
        guard text.count % 2 == 0 else { return nil }
        var out = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    /// A regular file owned by this user with no group/other permission bits.
    static func isPrivateFile(_ url: URL) -> Bool {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        return (a[.type] as? FileAttributeType) == .typeRegular
            && ((a[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0
            && (a[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
    }

    // MARK: Settings

    /// `~/.config/floaterm/owner-decide.json` (0600, owned by this user; anything else reads as defaults).
    /// Settings ▸ 오너 봇 ▸ 대리 결정 writes and signs it. `enabled` counts only with a valid signature, so a file
    /// written by anything else never turns proxy decisions on; private extras (categories, keywords) can still be
    /// added by hand and take effect once the owner saves in Settings.
    struct Settings: Equatable {
        var enabled = false
        var timeoutMinutes = 5
        /// Extra words that hold a card (category "custom").
        var keywords: [String] = []
        /// Extra never-auto categories with their words (private overlay).
        var extraCategories: [String: [String]] = [:]
        /// Quiet hours, minutes after local midnight; both nil = off.
        var quietStart: Int?
        var quietEnd: Int?
        var maxPending = 5
        var maxPerHour = 12
        var maxPerDay = 60
        /// The file says enabled but is not signed by Settings (hand edit or another program): off until saved there.
        var unverifiedEnable = false

        static var file: URL { FloatPeerPaths.configDirectory.appendingPathComponent("owner-decide.json") }

        static func load(_ url: URL = file, key: SymmetricKey? = FloatProxyDecisionKey.shared) -> Settings {
            guard isPrivateFile(url), let data = try? Data(contentsOf: url), data.count <= 64 * 1024,
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return Settings() }
            var s = Settings()
            let wantsOn = object["enabled"] as? Bool ?? false
            let signed = key.map { isSigned(object, domain: settingsDomain, key: $0) } ?? false
            s.enabled = wantsOn && signed
            s.unverifiedEnable = wantsOn && !signed
            s.timeoutMinutes = clamp(object["timeoutMinutes"], 1...60, default: 5)
            s.keywords = words(object["keywords"])
            if let extra = object["extraCategories"] as? [String: Any] {
                for (name, list) in extra where isSlug(name, max: 40) { s.extraCategories[name] = words(list) }
            }
            if let start = object["quietStart"] as? NSNumber, let end = object["quietEnd"] as? NSNumber,
               (0..<1440).contains(start.intValue), (0..<1440).contains(end.intValue) {
                s.quietStart = start.intValue
                s.quietEnd = end.intValue
            }
            s.maxPending = clamp(object["maxPending"], 1...20, default: 5)
            s.maxPerHour = clamp(object["maxPerHour"], 1...60, default: 12)
            s.maxPerDay = clamp(object["maxPerDay"], 1...500, default: 60)
            return s
        }

        /// Settings only (the owner's save): signs the file so `enabled` counts.
        func save(to url: URL = file, key: SymmetricKey? = FloatProxyDecisionKey.shared) throws {
            guard let key else { throw CocoaError(.fileWriteNoPermission) }
            var object: [String: Any] = ["enabled": enabled, "timeoutMinutes": timeoutMinutes, "keywords": keywords,
                                         "extraCategories": extraCategories, "maxPending": maxPending,
                                         "maxPerHour": maxPerHour, "maxPerDay": maxPerDay]
            if let quietStart, let quietEnd {
                object["quietStart"] = quietStart
                object["quietEnd"] = quietEnd
            }
            object = signed(object, domain: settingsDomain, key: key)
            let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let temp = url.deletingLastPathComponent().appendingPathComponent(".owner-decide-\(UUID().uuidString)")
            guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }

        private static func clamp(_ value: Any?, _ range: ClosedRange<Int>, default fallback: Int) -> Int {
            guard let number = value as? NSNumber else { return fallback }
            return min(max(number.intValue, range.lowerBound), range.upperBound)
        }

        private static func words(_ value: Any?) -> [String] {
            ((value as? [Any]) ?? []).compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0.count <= 60 }
                .prefix(100).map { $0 }
        }
    }

    // MARK: Arguments

    struct Request: Equatable {
        var question: String
        var options: [String]
        var pick: String
        var reason: String
        var cites: [Int]
        var category: String?
        var topic: String?
        var context: String?
        var timeoutMinutes: Int?
        var replace: Bool
    }

    static func parse(_ args: [String: Any]) -> Result<Request, Refusal> {
        func fail(_ message: String) -> Result<Request, Refusal> { .failure(.init(message: message)) }
        let question = clean(args["question"] as? String ?? "", keepNewlines: true)
        guard !question.isEmpty, question.count <= maxQuestion else { return fail("question 은 1~\(maxQuestion)자") }
        guard let rawOptions = args["options"] as? [Any] else { return fail("options 는 문자열 2~6개") }
        let options = rawOptions.compactMap { ($0 as? String).map { clean($0, keepNewlines: false) } }
        guard options.count == rawOptions.count, (2...6).contains(options.count),
              options.allSatisfy({ !$0.isEmpty && $0.count <= maxOption }), Set(options).count == options.count else {
            return fail("options 는 서로 다른 문자열 2~6개 (각 \(maxOption)자까지)")
        }
        let pick = clean(args["pick"] as? String ?? "", keepNewlines: false)
        guard options.contains(pick) else { return fail("pick 은 options 중 하나와 똑같아야 해") }
        let reason = clean(args["reason"] as? String ?? "", keepNewlines: false)
        guard !reason.isEmpty, reason.count <= maxReason else { return fail("reason 은 1~\(maxReason)자") }
        guard let rawCites = args["cites"] as? [Any], !rawCites.isEmpty, rawCites.count <= maxCites else {
            return fail("cites 는 오너 결정·이유가 담긴 기억 id 1~\(maxCites)개 (mem search 로 먼저 찾아)")
        }
        var cites: [Int] = []
        for raw in rawCites {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  !CFNumberIsFloatType(number), number.intValue > 0 else { return fail("cites 는 양의 정수 기억 id") }
            if !cites.contains(number.intValue) { cites.append(number.intValue) }
        }
        var category: String?
        if let raw = args["category"] as? String, !raw.isEmpty {
            guard isSlug(raw, max: 40) else { return fail("category 는 소문자·숫자·_ 40자까지") }
            category = raw
        }
        var topic: String?
        if let raw = args["topic"] as? String, !raw.isEmpty {
            guard isSlug(raw, max: 80) else { return fail("topic 은 소문자·숫자·_- 80자까지") }
            topic = raw
        }
        var context: String?
        if let raw = args["context"] as? String {
            let text = clean(raw, keepNewlines: true)
            guard text.count <= maxContext else { return fail("context 는 \(maxContext)자까지") }
            context = text.isEmpty ? nil : text
        }
        var timeout: Int?
        if let raw = args["timeout_min"], !(raw is NSNull) {
            guard let number = raw as? NSNumber, (1...60).contains(number.intValue) else { return fail("timeout_min 은 1~60") }
            timeout = number.intValue
        }
        return .success(Request(question: question, options: options, pick: pick, reason: reason, cites: cites,
                                category: category, topic: topic, context: context, timeoutMinutes: timeout,
                                replace: args["replace"] as? Bool == true))
    }

    /// The caller may ask for a longer wait, never a shorter one than the owner set.
    static func timeoutMinutes(_ request: Request, settings: Settings) -> Int {
        max(settings.timeoutMinutes, request.timeoutMinutes ?? 0)
    }

    static func isSlug(_ text: String, max: Int) -> Bool {
        (1...max).contains(text.count)
            && text.unicodeScalars.allSatisfy { $0.isASCII && (("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-") }
    }

    /// Scalars hidden or misleading on a card: the pane gate's set (controls, bidi, zero-width, tags) plus Hangul
    /// fillers, braille blank, variation selectors and non-breaking / ideographic spaces.
    static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        if FloatNudgeGate.isUnsafe(scalar) { return true }
        switch scalar.value {
        case 0x00A0, 0x3000: return true
        case 0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800: return true
        case 0xFE00...0xFE0F, 0xE0100...0xE01EF: return true
        default: return false
        }
    }

    /// Unsafe spaces and line breaks become spaces (newlines kept only when asked); every other unsafe scalar
    /// (zero-width, bidi, fillers, controls) is removed, so it cannot split a word. Trimmed.
    static func clean(_ text: String, keepNewlines: Bool) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if keepNewlines, scalar == "\n" {
                out.append(scalar)
            } else if isUnsafe(scalar) {
                if scalar.properties.isWhitespace { out.append(" ") }
            } else {
                out.append(scalar)
            }
        }
        return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One line: unsafe scalars and newlines become spaces, runs of spaces collapse, cut at `max` (with …).
    static func oneLine(_ text: String, max: Int) -> String {
        let flat = clean(text, keepNewlines: false).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count <= max ? flat : String(flat.prefix(max - 1)) + "…"
    }

    // MARK: Cites and scoring

    /// One cited memory as `mem cites` reports it.
    struct Cite: Equatable {
        var id: Int
        var found: Bool
        var superseded: Bool
        var owner: Bool
        var logic: Bool
        var mention: Bool
        /// Outcome of a prior proxy decision row: 확인 | 자동 | 변경 | 만료.
        var proxy: String?
        var ts: Date?
        /// The first ~100 characters of the memory, one line, read by Floaterm itself.
        var excerpt: String? = nil
        /// Shared words between the memory text and the question + pick (`mem cites --query-stdin`).
        var overlap: Int = 0

        var isVerifiedOwner: Bool { owner || logic }
    }

    /// `mem cites` JSON → cites by id; nil when it cannot be read (every cite then drops: fail closed).
    static func parseCites(_ data: Data) -> [Int: Cite]? {
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        var out: [Int: Cite] = [:]
        for row in rows {
            guard let id = (row["id"] as? NSNumber)?.intValue else { continue }
            let excerpt = (row["excerpt"] as? String).map { oneLine($0, max: maxExcerpt) }
            out[id] = Cite(id: id, found: row["found"] as? Bool ?? false, superseded: row["superseded"] as? Bool ?? true,
                           owner: row["owner"] as? Bool ?? false, logic: row["logic"] as? Bool ?? false,
                           mention: row["mention"] as? Bool ?? false, proxy: row["proxy"] as? String,
                           ts: (row["ts"] as? String).flatMap(date),
                           excerpt: excerpt?.isEmpty == false ? excerpt : nil,
                           overlap: max(0, (row["overlap"] as? NSNumber)?.intValue ?? 0))
        }
        return out
    }

    /// What `mem cites --query-stdin` compares each cited memory with.
    static func relevanceQuery(question: String, pick: String) -> String {
        question + "\n" + pick
    }

    /// Kept: live rows with verified owner words (오너 / 오너결정논리) or a prior proxy decision. Everything else
    /// (오너언급 only, superseded, missing, unreadable) is dropped and listed back.
    static func filter(requested: [Int], known: [Int: Cite]?) -> (kept: [Cite], dropped: [Int]) {
        var kept: [Cite] = []
        var dropped: [Int] = []
        for id in requested {
            if let cite = known?[id], cite.found, !cite.superseded, cite.isVerifiedOwner || cite.proxy != nil {
                kept.append(cite)
            } else {
                dropped.append(id)
            }
        }
        return (kept, dropped)
    }

    static func weight(_ cite: Cite) -> Double {
        if cite.logic { return 3 }
        if cite.owner { return 2 }
        switch cite.proxy {
        case "확인": return 2
        case "자동": return 0.7
        case "변경": return -2
        default: return 0
        }
    }

    /// Σ weight × recency (half-life 90 days). A cite without a timestamp counts nothing.
    static func score(_ cites: [Cite], now: Date) -> Double {
        cites.reduce(0) { total, cite in
            guard let ts = cite.ts else { return total }
            let age = max(0, now.timeIntervalSince(ts) / 86400)
            return total + weight(cite) * pow(0.5, age / halfLifeDays)
        }
    }

    static func confidence(_ score: Double) -> Confidence {
        if score >= 3 - 1e-9 { return .high }
        if score >= 1.5 - 1e-9 { return .medium }
        return .low
    }

    // MARK: Guard

    /// The never-auto category this request hits, or nil. No category → "uncategorized"; a never-auto or unknown
    /// category → that category (fail closed); else a keyword in the question, options, pick, reason, context or topic.
    static func guardHit(_ request: Request, settings: Settings) -> String? {
        let families = defaultKeywords.merging(settings.extraCategories) { base, _ in base }
        guard let category = request.category else { return "uncategorized" }
        if families[category] != nil || !plainCategories.contains(category) { return category }
        let text = guardText([request.question, request.pick, request.reason, request.context ?? "", request.topic ?? ""]
                             + request.options)
        for name in defaultCategories + settings.extraCategories.keys.sorted() {
            if (families[name] ?? []).contains(where: { matches($0, in: text) }) { return name }
        }
        if settings.keywords.contains(where: { matches($0, in: text) }) { return "custom" }
        return nil
    }

    /// NFKC, lowercased; spaces of any kind and controls become one space; invisible scalars (zero-width, format,
    /// fillers, variation selectors) are removed, so they cannot split a keyword.
    static func guardText(_ parts: [String]) -> String {
        let joined = parts.joined(separator: "\n").precomposedStringWithCompatibilityMapping.lowercased()
        var out = String.UnicodeScalarView()
        for scalar in joined.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) {
                out.append(" ")
            } else if isUnsafe(scalar) || scalar.properties.generalCategory == .format {
                continue
            } else {
                out.append(scalar)
            }
        }
        return String(out).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    static func matches(_ word: String, in text: String) -> Bool {
        var needle = guardText([word])
        guard !needle.isEmpty else { return false }
        guard needle.unicodeScalars.allSatisfy(\.isASCII) else {
            if text.contains(needle) { return true }
            let squeezed = needle.replacingOccurrences(of: " ", with: "")
            return !squeezed.isEmpty && text.replacingOccurrences(of: " ", with: "").contains(squeezed)
        }
        let stem = needle.hasSuffix("*")
        if stem { needle.removeLast() }
        guard !needle.isEmpty else { return false }
        let tail = stem ? "" : "(?:s|es|ed|d|ing)?(?![a-z0-9])"
        let pattern = "(?<![a-z0-9])" + NSRegularExpression.escapedPattern(for: needle) + tail
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    // MARK: Assessment

    struct Assessment: Equatable {
        var kept: [Cite]
        var dropped: [Int]
        var confidence: Confidence
        var mode: Mode
        /// Why it holds (nil = auto).
        var reason: String?
    }

    /// auto only when nothing holds it: on, a plain category without guarded words, medium+ confidence, a kept
    /// 오너결정논리 cite whose text shares words with the question + pick, no 변경 history on the topic, and a
    /// channel that reaches the owner. Run when posting and again just before the timer runs it.
    static func assess(_ request: Request, known: [Int: Cite]?, settings: Settings, channels: Bool,
                       changedBefore: Bool, now: Date) -> Assessment {
        let filtered = filter(requested: request.cites, known: known)
        let confidence = confidence(score(filtered.kept, now: now))
        let logic = filtered.kept.filter(\.logic)
        let reason: String?
        if !settings.enabled {
            reason = "disabled"
        } else if let hit = guardHit(request, settings: settings) {
            reason = "category:" + hit
        } else if confidence == .low {
            reason = "low_confidence"
        } else if logic.isEmpty {
            reason = "no_logic_cite"
        } else if !logic.contains(where: { $0.overlap >= minOverlap }) {
            reason = "low_relevance"
        } else if changedBefore {
            reason = "changed_before"
        } else if !channels {
            reason = "no_channel"
        } else {
            reason = nil
        }
        return Assessment(kept: filtered.kept, dropped: filtered.dropped, confidence: confidence,
                          mode: reason == nil ? .auto : .hold, reason: reason)
    }

    /// The owner changed an earlier decision on this topic (overridden, or answered after it ran).
    static func changedBefore(topic: String, in records: [Record], except id: String? = nil) -> Bool {
        records.contains { $0.id != id && $0.topic == topic && ($0.state == .overridden || $0.lateText != nil) }
    }

    // MARK: Topic and limits

    /// The caller's topic, else a hash of the question (lowercased, spaces collapsed).
    static func topicKey(_ request: Request) -> String {
        if let topic = request.topic { return topic }
        let normalized = request.question.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return "q-" + String(hash, radix: 16)
    }

    static func openRecord(topic: String, in records: [Record]) -> Record? {
        records.first { $0.topic == topic && $0.state.isOpen }
    }

    static func rateRefusal(_ records: [Record], replacing: String? = nil, now: Date, settings: Settings) -> String? {
        let open = records.filter { $0.state.isOpen && $0.id != replacing }.count
        if open >= settings.maxPending { return "열린 대리 결정이 \(open)개야 (최대 \(settings.maxPending)). 답이 오거나 만료된 뒤 다시 해" }
        let hour = records.filter { now.timeIntervalSince($0.createdAt) < 3600 }.count
        if hour >= settings.maxPerHour { return "한 시간에 \(settings.maxPerHour)개까지만 올릴 수 있어" }
        let day = records.filter { now.timeIntervalSince($0.createdAt) < 86400 }.count
        if day >= settings.maxPerDay { return "하루에 \(settings.maxPerDay)개까지만 올릴 수 있어" }
        return nil
    }

    static func isQuiet(_ now: Date, settings: Settings, timeZone: TimeZone = .current) -> Bool {
        guard let start = settings.quietStart, let end = settings.quietEnd, start != end else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.hour, .minute], from: now)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        return start < end ? (start..<end).contains(minute) : (minute >= start || minute < end)
    }

    // MARK: Records and the state machine

    struct Record: Equatable {
        var id: String
        var question: String
        var choices: [String]
        var pick: String
        var reason: String
        /// Kept cites only (verified owner words or prior proxy records).
        var cites: [Int]
        /// Excerpts of the kept cites, as shown on the card and the bot message.
        var excerpts: [Int: String] = [:]
        var context: String?
        var confidence: Confidence
        var mode: Mode
        var holdReason: String?
        var category: String?
        var topic: String
        var createdAt: Date
        /// When the timer runs it (auto mode only). Moved later after a restart or wake.
        var deadline: Date?
        /// The deadline the card was posted with.
        var firstDeadline: Date?
        var quiet: Bool
        var state: State
        var answerText: String? = nil
        var by: String? = nil
        var resolvedAt: Date? = nil
        /// A reply after the timer ran it; "" = a cancel without text (아니 / 바꿔).
        var lateText: String? = nil
        var lateAt: Date? = nil
        var delivered = false
        var lateDelivered = false

        init(id: String, question: String, choices: [String], pick: String, reason: String, cites: [Int],
             excerpts: [Int: String] = [:], context: String?, confidence: Confidence, mode: Mode, holdReason: String?,
             category: String?, topic: String, createdAt: Date, deadline: Date?, quiet: Bool, state: State) {
            self.id = id
            self.question = question
            self.choices = choices
            self.pick = pick
            self.reason = reason
            self.cites = cites
            self.excerpts = excerpts
            self.context = context
            self.confidence = confidence
            self.mode = mode
            self.holdReason = holdReason
            self.category = category
            self.topic = topic
            self.createdAt = createdAt
            self.deadline = deadline
            self.firstDeadline = deadline
            self.quiet = quiet
            self.state = state
        }
    }

    /// The request a record was posted from, for the checks run again before the timer runs it.
    static func request(of r: Record) -> Request {
        Request(question: r.question, options: r.choices, pick: r.pick, reason: r.reason, cites: r.cites,
                category: r.category, topic: r.topic, context: r.context, timeoutMinutes: nil, replace: false)
    }

    enum Input: Equatable {
        case ok
        case change
        case text(String)
        case timer
        case expire
        case supersede
    }

    enum Step: Equatable {
        case resolve(State, text: String?)
        /// 바꿔 without text: the timer stops, the card waits for the text.
        case hold
        /// A reply after the timer already ran it ("" = cancel without text).
        case late(String)
        case ignore
    }

    static func step(_ record: Record, _ input: Input, now: Date) -> Step {
        switch record.state {
        case .pending, .held:
            switch input {
            case .ok: return .resolve(.confirmed, text: nil)
            case .change: return record.state == .pending ? .hold : .ignore
            case .text(let text): return .resolve(.overridden, text: text)
            case .timer:
                guard record.state == .pending, record.mode == .auto, let deadline = record.deadline, now >= deadline else { return .ignore }
                return .resolve(.autoExecuted, text: nil)
            case .expire:
                let waits = record.state == .held || record.mode == .hold
                if waits { return now.timeIntervalSince(record.createdAt) >= holdExpiry ? .resolve(.expired, text: nil) : .ignore }
                guard let first = record.firstDeadline ?? record.deadline else { return .ignore }
                return now.timeIntervalSince(first) >= staleAutoExpiry ? .resolve(.expired, text: nil) : .ignore
            case .supersede: return .resolve(.superseded, text: nil)
            }
        case .autoExecuted:
            guard record.lateText == nil else { return .ignore }
            switch input {
            case .text(let text): return .late(text)
            case .change: return .late("")
            default: return .ignore
            }
        case .confirmed, .overridden, .expired, .superseded:
            return .ignore
        }
    }

    /// A reply from the owner: OK, 바꿔 / 아니 (or nothing usable), or the text to follow.
    static func input(reply: String) -> Input {
        let text = clean(reply, keepNewlines: true)
        let key = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!~ "))
        if ["ok", "okay", "오케이", "ㅇㅋ", "확인", "좋아", "yes", "응", "ㅇㅇ", "그래"].contains(key) { return .ok }
        if key.isEmpty || ["바꿔", "바꿔줘", "change", "no", "아니", "아니야", "취소", "cancel", "stop", "하지마", "하지 마"].contains(key) {
            return .change
        }
        return .text(String(text.prefix(maxReplyText)))
    }

    // MARK: Decisions file lines (each signed by the center)

    static let okOption = (id: "ok", label: "OK")
    static let changeOption = (id: "change", label: "바꿔")

    /// The card (MOBILE-PROTOCOL.md §10.10 shape, `kind: proxy`): the phone shows it with OK / 바꿔.
    static func cardLine(_ r: Record) -> [String: Any] {
        var out: [String: Any] = [
            "id": r.id, "kind": "proxy", "from": "controller", "title": cardTitle(r),
            "options": [["id": okOption.id, "label": okOption.label], ["id": changeOption.id, "label": changeOption.label]],
            "recommend": okOption.id, "createdAt": timestamp(r.createdAt),
            "question": r.question, "choices": r.choices, "pick": r.pick, "reason": r.reason, "cites": r.cites,
            "citeExcerpts": r.cites.compactMap { id in r.excerpts[id].map { ["id": id, "excerpt": $0] as [String: Any] } },
            "confidence": r.confidence.rawValue, "mode": r.mode.rawValue, "topic": r.topic, "quiet": r.quiet,
        ]
        out["deadline"] = r.firstDeadline.map { timestamp($0) as Any } ?? NSNull()
        if let reason = r.holdReason { out["holdReason"] = reason }
        if let category = r.category { out["category"] = category }
        if let context = r.context { out["context"] = context }
        return out
    }

    /// The phone card title (cut at 500 by the phone list): the pick and the reason first, so nothing in the
    /// question can push them out or fake them; then the question on one line and the cite excerpts.
    static func cardTitle(_ r: Record) -> String {
        let tail = r.mode == .auto ? "답 없으면 \(minutes(r))분 뒤 실행" : "답이 올 때까지 기다림"
        var lines = ["대신 정함: \(oneLine(r.pick, max: maxOption))", "이유: \(oneLine(r.reason, max: maxReason))",
                     "질문: \(oneLine(r.question, max: maxQuestionShown))"]
        lines += r.cites.compactMap { id in r.excerpts[id].map { "근거 #\(id): \($0)" } }
        let body = String(lines.joined(separator: "\n").prefix(500 - tail.count - 1))
        return body + "\n" + tail
    }

    /// The one resolution line (`answer` + `option` like any card answer, so the phone shows it answered).
    static func resolutionLine(id: String, state: State, text: String?, by: String, now: Date) -> [String: Any] {
        let option: String
        switch state {
        case .confirmed: option = okOption.id
        case .overridden: option = changeOption.id
        case .autoExecuted: option = "auto"
        case .expired: option = "expired"
        case .superseded: option = "superseded"
        case .pending, .held: option = "none"
        }
        var out: [String: Any] = ["answer": id, "option": option, "outcome": state.rawValue, "by": by, "ts": timestamp(now)]
        if let text { out["note"] = text }
        return out
    }

    static func heldLine(id: String, by: String, reason: String?, now: Date) -> [String: Any] {
        var out: [String: Any] = ["proxyHeld": id, "by": by, "ts": timestamp(now)]
        if let reason { out["reason"] = reason }
        return out
    }

    static func lateLine(id: String, text: String, by: String, now: Date) -> [String: Any] {
        ["proxyLate": id, "note": text, "by": by, "ts": timestamp(now)]
    }

    static func deliveredLine(id: String, late: Bool, now: Date) -> [String: Any] {
        ["proxyDelivered": id, "late": late, "ts": timestamp(now)]
    }

    /// Proxy records from the decisions file. Only lines signed with `key` count (anything else, including other
    /// cards and answers written by other programs, is skipped). The first resolution line wins.
    static func records(from data: Data, key: SymmetricKey) -> [Record] {
        var records: [Record] = []
        var index: [String: Int] = [:]
        for line in data.split(separator: 0x0A) {
            guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], isSigned(o, key: key) else { continue }
            if o["kind"] as? String == "proxy", let id = o["id"] as? String, index[id] == nil,
               let record = record(card: o) {
                index[id] = records.count
                records.append(record)
            } else if let id = o["answer"] as? String, let i = index[id], records[i].state.isOpen,
                      let outcome = (o["outcome"] as? String).flatMap(State.init(rawValue:)), !outcome.isOpen {
                records[i].state = outcome
                records[i].answerText = o["note"] as? String
                records[i].by = o["by"] as? String
                records[i].resolvedAt = (o["ts"] as? String).flatMap(date)
            } else if let id = o["proxyHeld"] as? String, let i = index[id], records[i].state == .pending {
                records[i].state = .held
                if let reason = o["reason"] as? String { records[i].holdReason = reason }
            } else if let id = o["proxyLate"] as? String, let i = index[id], records[i].state == .autoExecuted,
                      records[i].lateText == nil {
                records[i].lateText = o["note"] as? String ?? ""
                records[i].lateAt = (o["ts"] as? String).flatMap(date)
            } else if let id = o["proxyDelivered"] as? String, let i = index[id] {
                if o["late"] as? Bool == true { records[i].lateDelivered = true } else { records[i].delivered = true }
            }
        }
        return records
    }

    private static func record(card o: [String: Any]) -> Record? {
        guard let id = o["id"] as? String, FloatMobileDecisions.isValidID(id), let question = o["question"] as? String,
              let choices = o["choices"] as? [String], let pick = o["pick"] as? String, let reason = o["reason"] as? String,
              let created = (o["createdAt"] as? String).flatMap(date),
              let mode = (o["mode"] as? String).flatMap(Mode.init(rawValue:)),
              let confidence = (o["confidence"] as? String).flatMap(Confidence.init(rawValue:)) else { return nil }
        let deadline = (o["deadline"] as? String).flatMap(date)
        var excerpts: [Int: String] = [:]
        for item in o["citeExcerpts"] as? [[String: Any]] ?? [] {
            if let id = (item["id"] as? NSNumber)?.intValue, let text = item["excerpt"] as? String { excerpts[id] = text }
        }
        // An auto card without a readable deadline never runs on the timer.
        return Record(id: id, question: question, choices: choices, pick: pick, reason: reason,
                      cites: (o["cites"] as? [NSNumber] ?? []).map(\.intValue), excerpts: excerpts,
                      context: o["context"] as? String, confidence: confidence, mode: deadline == nil ? .hold : mode,
                      holdReason: o["holdReason"] as? String, category: o["category"] as? String,
                      topic: o["topic"] as? String ?? "", createdAt: created, deadline: deadline,
                      quiet: o["quiet"] as? Bool ?? false, state: .pending)
    }

    // MARK: Texts

    /// The owner bot message: the pick and the reason first, then the question, the cite excerpts and when it runs.
    static func botText(_ r: Record, minutesLeft: Int) -> String {
        var text = "대신 정함: \(oneLine(r.pick, max: maxOption))\n이유: \(oneLine(r.reason, max: maxReason))"
        text += "\n질문: \(oneLine(r.question, max: maxQuestionShown))"
        let cites = r.cites.map { id in r.excerpts[id].map { "#\(id) 「\($0)」" } ?? "#\(id)" }
        text += "\n근거:" + (cites.isEmpty ? " 없음" : "\n" + cites.joined(separator: "\n"))
        if r.mode == .auto {
            text += "\n\(minutesLeft)분 뒤 실행 · 답장하면 그걸 따름"
        } else {
            text += "\n답이 올 때까지 실행 안 함 (\(holdText(r.holdReason)))"
        }
        if let context = r.context { text += "\n참고: " + oneLine(context, max: 300) }
        text += "\n이 메시지에 답장: OK · 바꿔 · 또는 바꿀 내용"
        return String(text.prefix(3500))
    }

    static func followUpText(_ r: Record) -> String {
        "뭘로 바꿀지 이 메시지에 답장해줘 (결정 \(r.id): \(oneLine(r.pick, max: maxOption)))"
    }

    static func holdText(_ reason: String?) -> String {
        guard let reason else { return "확인 필요" }
        if reason == "category:uncategorized" { return "종류(category)가 없음" }
        if reason.hasPrefix("category:") { return "자동 실행 안 하는 종류: " + String(reason.dropFirst("category:".count)) }
        switch reason {
        case "disabled": return "대리 결정이 꺼져 있음"
        case "low_confidence": return "근거가 약함"
        case "no_logic_cite": return "오너가 직접 밝힌 결정 이유(오너결정논리) 근거가 없음"
        case "low_relevance": return "근거가 이 질문과 잘 안 맞음"
        case "changed_before": return "이 주제는 오너가 전에 바꾼 적 있음"
        case "no_channel": return "알릴 채널이 없음"
        case "channel_lost": return "봇 질문이 끊김"
        default: return reason
        }
    }

    /// The line typed into the controller pane once the result is in: only the id and that a result arrived.
    /// The pick and the owner's answer come from owner_decide_status, never from typed text.
    static func paneLine(_ r: Record) -> String? {
        switch r.state {
        case .confirmed, .autoExecuted, .overridden, .expired: return "[\(lineHeader) \(r.id)] 결과 도착 — owner_decide_status로 확인"
        case .pending, .held, .superseded: return nil
        }
    }

    static func lateLine(_ r: Record) -> String? {
        guard r.state == .autoExecuted, r.lateText != nil else { return nil }
        return "[\(lineHeader) \(r.id)] 실행 뒤 오너 답 도착 — owner_decide_status로 확인"
    }

    /// What the controller should do now (owner_decide_status `action`).
    static func action(_ r: Record) -> String {
        switch r.state {
        case .pending, .held: return "wait"
        case .confirmed: return "run_pick"
        case .autoExecuted:
            guard let late = r.lateText else { return "run_pick" }
            return late.isEmpty ? "owner_cancelled_after_run" : "owner_answered_after_run"
        case .overridden: return "follow_owner_answer"
        case .expired, .superseded: return "do_not_run"
        }
    }

    // MARK: Memory

    static func memoryOutcome(_ state: State) -> String? {
        switch state {
        case .confirmed: "확인"
        case .autoExecuted: "자동"
        case .overridden: "변경"
        case .expired: "만료"
        case .pending, .held, .superseded: nil
        }
    }

    /// stdin for `mem decide-record` (kept cites only).
    static func memoryPayload(_ r: Record, outcome: String) -> String? {
        var text = "Q: \(r.question)\npick: \(r.pick)\nreason: \(r.reason)\noutcome: \(outcome)"
        if let answer = r.answerText, r.state == .overridden { text += "\nowner: " + answer }
        if let late = r.lateText { text += "\nowner (after it ran): " + (late.isEmpty ? "취소 (내용 없음)" : late) }
        let object: [String: Any] = ["id": r.id, "outcome": outcome, "text": String(text.prefix(2000)), "cites": r.cites]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: Helpers

    /// The wait the card was posted with, in minutes.
    static func minutes(_ r: Record) -> Int {
        guard let deadline = r.firstDeadline ?? r.deadline else { return 0 }
        return max(1, Int((deadline.timeIntervalSince(r.createdAt) / 60).rounded()))
    }

    static func timestamp(_ date: Date) -> String { FloatMobileProtocol.timestamp(date) }

    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }
}

/// The proxy-decision integrity key: 32 random bytes in a self-only login Keychain item (like the connected-apps
/// key), created on first use. Signs every proxy line in the decisions file and the settings file. Nil when the
/// Keychain refuses (or in the unit-test host): nothing is posted and nothing runs.
enum FloatProxyDecisionKey {
    static var service: String { (Bundle.main.bundleIdentifier ?? "do.float.term") + ".owner-decide" }

    static let shared: SymmetricKey? = FloatTerm.isUnitTestHost ? nil : loadOrCreate()

    static func store() -> FloatSecretStore {
        FloatKeychainSecretStore(service: service, account: "hmac", label: "Floaterm proxy decision integrity key")
    }

    static func loadOrCreate(store: FloatSecretStore = store()) -> SymmetricKey? {
        switch store.trustedRead() {
        case .found(let data):
            return data.count == 32 ? SymmetricKey(data: data) : nil
        case .missing:
            let bytes = FloatAPIAppStore.secureRandom(32)
            return store.replace(with: bytes) == .added ? SymmetricKey(data: bytes) : nil
        case .failed:
            return nil
        }
    }
}
