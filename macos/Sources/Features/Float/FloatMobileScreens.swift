import CryptoKit
import Foundation

/// Pane text and event records for the phone (MOBILE-PROTOCOL.md §7, §10.2, §10.3). Pure functions:
/// every string leaves the Mac only after the secret registry scrub and FloatRedact.
enum FloatMobileText {
    /// What a masked secret looks like on the phone.
    static let mask = "‹가림›"
    /// Masks the two sources produce before they are turned into `mask`.
    private static let sourceMasks = [FloatRedact.mask, "•••"]

    static let defaultTailLines = 200
    static let maxTailLines = 2000
    /// UTF-8 bytes of pane text in one answer or one WebSocket message (the end is kept).
    static let maxTextBytes = 96 * 1024
    /// Lines and bytes of the short tail each card gets in the `panes` topic.
    static let maxCardLines = 20
    static let maxCardBytes = 4 * 1024
    /// One event record on the wire; larger records are replaced by a stub.
    static let maxEventBytes = 16 * 1024

    enum Scope: String { case visible, tail }

    struct Shown: Equatable {
        var text: String
        var hash: String
        var redacted: Int
        var truncated: Bool
    }

    /// Pane ids are UUIDs on the Mac; anything outside this shape is refused before a lookup.
    static func isValidPaneID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    /// Plain text: no control characters except newline and tab, no trailing spaces or trailing blank lines.
    static func clean(_ text: String) -> String {
        let scalars = text.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0) }
        var lines = String(String.UnicodeScalarView(scalars)).components(separatedBy: "\n").map { line -> String in
            var line = line
            while line.last == " " { line.removeLast() }
            return line
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// The last `lines` lines of the cleaned text.
    static func tail(_ text: String, lines: Int) -> String {
        let all = clean(text).components(separatedBy: "\n")
        return all.suffix(max(0, lines)).joined(separator: "\n")
    }

    /// Registry scrub, then FloatRedact; both masks become `mask`. Returns the text and how many were masked.
    static func redact(_ text: String, scrub: (String) -> String) -> (text: String, count: Int) {
        let masked = FloatRedact.redact(scrub(text))
        let count = sourceMasks.reduce(0) { $0 + max(0, occurrences($1, in: masked) - occurrences($1, in: text)) }
        let shown = sourceMasks.reduce(masked) { $0.replacingOccurrences(of: $1, with: mask) }
        return (shown, count)
    }

    static func occurrences(_ needle: String, in text: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        return text.components(separatedBy: needle).count - 1
    }

    /// Keeps the end of `text` within `maxBytes` UTF-8 bytes, starting at a line boundary when there is one.
    static func capped(_ text: String, maxBytes: Int) -> (text: String, truncated: Bool) {
        guard text.utf8.count > maxBytes else { return (text, false) }
        var bytes = Array(text.utf8.suffix(maxBytes))
        // Never start inside a multi-byte character.
        while let first = bytes.first, first & 0xC0 == 0x80 { bytes.removeFirst() }
        if let newline = bytes.firstIndex(of: 0x0A), newline + 1 < bytes.count { bytes.removeFirst(newline + 1) }
        return (String(decoding: bytes, as: UTF8.self), true)
    }

    /// Hash of the text as sent (never of the raw screen, so it says nothing about a masked secret).
    static func hash(_ text: String) -> String { String(FloatMobileProtocol.hex(FloatMobileProtocol.sha256(Data(text.utf8))).prefix(16)) }

    /// Raw pane text → what the phone gets. `tail` keeps the last `lines` lines; `visible` the whole screen.
    static func shown(_ raw: String, scope: Scope, lines: Int, maxBytes: Int = maxTextBytes, scrub: (String) -> String) -> Shown {
        let picked = scope == .tail ? tail(raw, lines: lines) : clean(raw)
        let masked = redact(picked, scrub: scrub)
        let cut = capped(masked.text, maxBytes: maxBytes)
        return Shown(text: cut.text, hash: hash(cut.text), redacted: masked.count, truncated: cut.truncated)
    }

    // MARK: Events

    /// Event keys a phone never gets: account e-mail, folders and Claude session ids.
    static let privateEventKeys: Set<String> = ["email", "cwd", "sessionID", "session_id", "folder", "path"]

    /// One events.jsonl line → `{ts, type, paneID, sessionName, fields}`, every string masked.
    static func event(line: String, scrub: (String) -> String) -> [String: Any]? {
        guard let data = line.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        var fields: [String: Any] = [:]
        for (key, value) in object where !["ts", "type", "paneID", "sessionName"].contains(key) && !privateEventKeys.contains(key) {
            fields[key] = masked(value, scrub: scrub)
        }
        var out: [String: Any] = ["ts": object["ts"] as? String ?? "", "type": type,
                                  "paneID": object["paneID"] as? String ?? "",
                                  "sessionName": (object["sessionName"] as? String).map { redact($0, scrub: scrub).text as Any } ?? NSNull(),
                                  "fields": fields]
        if let encoded = try? JSONSerialization.data(withJSONObject: out), encoded.count > maxEventBytes {
            out["fields"] = ["truncated": true]
        }
        return out
    }

    private static func masked(_ value: Any, scrub: (String) -> String) -> Any {
        switch value {
        case let text as String: return redact(text, scrub: scrub).text
        case let list as [Any]: return list.map { masked($0, scrub: scrub) }
        case let object as [String: Any]:
            var out: [String: Any] = [:]
            for (key, inner) in object where !privateEventKeys.contains(key) { out[key] = masked(inner, scrub: scrub) }
            return out
        default: return value
        }
    }

    /// Byte cursor after each line of a page read from `start` (the last one is the page's `next`).
    static func cursors(lines: [String], start: UInt64, next: UInt64) -> [UInt64] {
        var offset = start
        var out: [UInt64] = []
        for line in lines {
            offset += UInt64(line.utf8.count) + 1
            out.append(offset)
        }
        if !out.isEmpty { out[out.count - 1] = next }
        return out
    }
}

/// What one session's WebSocket is subscribed to (MOBILE-PROTOCOL.md §7). Guarded by the server lock.
struct FloatMobileSubscriptions {
    struct Pane {
        var id: String
        var scope: FloatMobileText.Scope
        var lines: Int
        var hash: String?
        var sentAt: Date?
        var checkedAt: Date?
    }

    /// Byte cursor into the event feed.
    var events: UInt64?
    var eventsCheckedAt: Date?
    /// Lines of tail per card (0 = none) and when the list was last sent.
    var panes: (tail: Int, sentAt: Date?)?
    /// The one pane being looked at; a new pane subscription replaces it.
    var pane: Pane?

    var isEmpty: Bool { events == nil && panes == nil && pane == nil }

    /// Throttles: the open pane at most once a second (and only on change), the list every 5 s,
    /// the event feed checked once a second.
    static let paneEvery: TimeInterval = 1
    static let panesEvery: TimeInterval = 5
    static let eventsEvery: TimeInterval = 1
    static let eventsPerTick = 100
}
