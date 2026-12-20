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
    static func redact(_ text: String, scrub: (String) -> String, keepUUIDs: Bool = false,
                       compacted: Bool = false) -> (text: String, count: Int) {
        let masked = FloatRedact.redact(scrub(text), keepUUIDs: keepUUIDs, compacted: compacted)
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

    /// Raw text longer than this is cut to its end before masking (its first, possibly partial, line is dropped).
    static let maxRawBytes = 256 * 1024

    /// Raw pane text → what the phone gets. `tail` keeps the last `lines` lines; `visible` the whole screen.
    /// Order matters: the whole text is masked first and only then cut, so a cut can never leave half of a
    /// key block or token that the patterns would no longer recognise.
    static func shown(_ raw: String, scope: Scope, lines: Int, maxBytes: Int = maxTextBytes, scrub: (String) -> String) -> Shown {
        var whole = raw
        if whole.utf8.count > maxRawBytes {
            var bytes = Array(whole.utf8.suffix(maxRawBytes))
            // The cut lands mid-line: drop everything up to the first newline.
            if let newline = bytes.firstIndex(of: 0x0A) { bytes.removeFirst(newline + 1) } else { bytes.removeAll() }
            whole = String(decoding: bytes, as: UTF8.self)
        }
        let masked = maskUnpairedKeyBlocks(redact(clean(whole), scrub: scrub).text)
        let picked = scope == .tail ? masked.components(separatedBy: "\n").suffix(max(0, lines)).joined(separator: "\n") : masked
        let cut = capped(picked, maxBytes: maxBytes)
        return Shown(text: cut.text, hash: hash(cut.text), redacted: occurrences(mask, in: cut.text), truncated: cut.truncated)
    }

    private static let keyMarker = try! NSRegularExpression(pattern: #"-----(BEGIN|END) [A-Z0-9 ]*KEY-----"#)

    /// A `BEGIN … KEY` line with no `END` after it is masked from there to the end of the text; an `END … KEY`
    /// line with no `BEGIN` before it is masked from the start of the text down to it (the start was cut off).
    static func maskUnpairedKeyBlocks(_ text: String) -> String {
        var out: [String] = []
        var openAt: Int?
        for line in text.components(separatedBy: "\n") {
            let marker = keyMarker.firstMatch(in: line, range: NSRange(line.startIndex..., in: line))
                .flatMap { Range($0.range(at: 1), in: line) }.map { String(line[$0]) }
            switch marker {
            case "BEGIN":
                if openAt == nil { openAt = out.count }
                out.append(line)
            case "END" where openAt != nil:
                openAt = nil
                out.append(line)
            case "END":
                out = [mask]
            default:
                out.append(line)
            }
        }
        if let openAt {
            out.removeSubrange(openAt...)
            out.append(mask)
        }
        return out.joined(separator: "\n")
    }

    // MARK: Events

    /// The `fields` keys each event type may send to the phone. Anything not listed (other keys, other event
    /// types) stays on the Mac: an unknown type goes out as `ts`, `type`, `paneID` and `sessionName` only.
    static let eventFieldAllowlist: [String: Set<String>] = [
        "turn_done": ["state"],
        "pane_idle": ["state"],
        "claude_exited": ["unexpected", "state"],
        "auth_expired": ["error"],
        "permission_prompt": ["title", "detail", "question", "options", "hash", "untrusted"],
        "permission_answered": ["choice", "by", "outcome", "title", "detail", "hash"],
        "switch_started": ["from", "to", "reason", "subagents"],
        "switch_completed": ["from", "to", "newSessionResumed"],
        "switch_failed": ["to", "reason"],
        "todo_added": ["id", "status", "assignee", "by"],
        "todo_updated": ["id", "status", "note", "by"],
        "todo_assigned": ["id", "from", "to", "by"],
        "owner_asked": ["via"],
        "schedule_delivered": ["id", "lateSec"],
        "state_stale": ["offForSec"],
        "practice_added": ["session", "kind", "id"],
        "practice_stage_up": ["session", "stage", "stageName"],
        "mobile_settings_patch": ["by", "keys", "result"],
        "mobile_todo_added": ["by", "titleLength"],
        "mobile_push": ["kind", "level", "status"],
    ]

    /// One events.jsonl line → `{ts, type, paneID, sessionName, fields}`; `fields` holds only allowlisted keys
    /// with plain values (strings, numbers, booleans, lists of those), every string masked.
    static func event(line: String, scrub: (String) -> String) -> [String: Any]? {
        guard let data = line.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        var fields: [String: Any] = [:]
        for key in eventFieldAllowlist[type] ?? [] {
            if let value = object[key].flatMap({ plain($0, scrub: scrub) }) { fields[key] = value }
        }
        var out: [String: Any] = ["ts": object["ts"] as? String ?? "", "type": redact(type, scrub: scrub).text,
                                  "paneID": object["paneID"] as? String ?? "",
                                  "sessionName": (object["sessionName"] as? String).map { redact($0, scrub: scrub).text as Any } ?? NSNull(),
                                  "fields": fields]
        if let encoded = try? JSONSerialization.data(withJSONObject: out), encoded.count > maxEventBytes {
            out["fields"] = ["truncated": true]
        }
        return out
    }

    /// A masked copy of a plain value; objects (and lists holding them) are dropped.
    private static func plain(_ value: Any, scrub: (String) -> String) -> Any? {
        switch value {
        case let text as String: return redact(text, scrub: scrub).text
        case let number as NSNumber: return number
        case let list as [Any]:
            let items = list.map { plain($0, scrub: scrub) }
            return items.contains { $0 == nil || $0 is [Any] } ? nil : items.compactMap { $0 }
        default: return nil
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
    /// Byte cursor into the chat log.
    var chat: UInt64?
    var chatCheckedAt: Date?
    /// What the asks topic last sent (a change stamp), and when it last looked.
    var asks: String?
    var asksCheckedAt: Date?
    /// Byte cursor into the alerts store (its own file, never the chat log).
    var alerts: UInt64?
    var alertsCheckedAt: Date?
    /// Position in the hub files, the current file's fstat stamp after the last full read (nil = read again), and
    /// when it last looked.
    var hub: FloatHubReader.Position?
    var hubStamp: String?
    var hubCheckedAt: Date?

    var isEmpty: Bool { events == nil && panes == nil && pane == nil && chat == nil && asks == nil && alerts == nil && hub == nil }

    /// Throttles: the open pane at most once a second (and only on change), the list every 5 s,
    /// the event feed checked once a second.
    static let paneEvery: TimeInterval = 1
    static let panesEvery: TimeInterval = 5
    static let eventsEvery: TimeInterval = 1
    static let eventsPerTick = 100
    /// The chat log and the asks list are checked once a second.
    static let chatEvery: TimeInterval = 1
    static let chatPerTick = 50
    static let asksEvery: TimeInterval = 1
    /// The alerts store is checked once a second too.
    static let alertsEvery: TimeInterval = 1
    static let alertsPerTick = 50
    /// The hub topic: an fstat once a second, a read only when the current file's inode or size changed.
    static let hubEvery: TimeInterval = 1
    static let hubPerTick = 50
}
