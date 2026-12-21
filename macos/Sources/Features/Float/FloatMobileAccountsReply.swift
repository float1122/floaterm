import Foundation

/// `/ㄱ` or `/계정` typed in the phone chat: the Mac answers with the account usage list itself (one block per login,
/// most remaining first, with scrubbed names), and the message does not go to the controller. Only the bare command; anything with
/// arguments stays a controller request.
enum FloatMobileAccountsReply {
    /// Where the answer comes from in the chat log (`"from":"app"`, `"source":"app:accounts"`).
    static let appName = "accounts"
    /// More panes than this on one login are shown as a count.
    static let maxListedPanes = 3

    static func isCommand(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for command in ["/계정", "/ㄱ"] where trimmed.hasPrefix(command) {
            // Bare, or with a chat-bot style "@botname" suffix (no spaces, no arguments).
            let rest = trimmed.dropFirst(command.count)
            if rest.isEmpty { return true }
            return rest.first == "@" && rest.count > 1 && !rest.contains(where: \.isWhitespace)
        }
        return false
    }

    /// One login, in reply order. `reset5h` is only set when the 5-hour % is known.
    struct Entry {
        let id: String
        let remaining5h: Int?
        let remaining7d: Int?
        let reset5h: String?
        let reset7d: String?
        let panes: [[String: Any]]
    }

    /// Account rows with their panes, most remaining first (5h, else weekly; ties keep source order).
    /// The text reply and the phone's mini accounts JSON (FloatMobileMini) both start from this.
    static func entries(accounts: [[String: Any]], panes: [[String: Any]]) -> [Entry] {
        var byAccount: [String: [[String: Any]]] = [:]
        for pane in panes {
            guard let id = pane["profileID"] as? String else { continue }
            byAccount[id, default: []].append(pane)
        }
        let sorted = accounts.enumerated().sorted { lhs, rhs in
            let l = effectiveRemaining(lhs.element), r = effectiveRemaining(rhs.element)
            return l != r ? l > r : lhs.offset < rhs.offset
        }.map(\.element)
        return sorted.compactMap { account in
            guard let id = account["profileID"] as? String else { return nil }
            let remaining5h = int(account["remaining5h"])
            return Entry(id: id, remaining5h: remaining5h, remaining7d: int(account["remaining7d"]),
                         reset5h: remaining5h != nil ? kst(account["reset5h"]) : nil, reset7d: kst(account["reset7d"]),
                         panes: byAccount[id] ?? [])
        }
    }

    /// The list from account rows and pane rows (only the fields named below are read). Names are cleaned like the
    /// mini accounts route (`FloatMobileMini.cleanName`): scrubbed, and an email or path becomes a fallback.
    static func format(accounts: [[String: Any]], panes: [[String: Any]], scrub: (String) -> String) -> String {
        guard !accounts.isEmpty else { return "계정 정보가 아직 없어" }
        let blocks = entries(accounts: accounts, panes: panes).enumerated().map { index, entry -> String in
            let name = entry.id == FloatProfile.defaultID
                ? "기본" : FloatMobileMini.cleanName(entry.id, fallback: "계정 \(index + 1)", scrub: scrub)
            var parts: [String] = []
            if let remaining5h = entry.remaining5h { parts.append("5시간 \(remaining5h)%") }
            parts.append("주간 \(entry.remaining7d.map(String.init) ?? "?")%")
            if entry.panes.count > maxListedPanes {
                parts.append("\(entry.panes.count)개")
            } else if !entry.panes.isEmpty {
                let names = entry.panes.map { pane -> String in
                    guard let raw = displayName(pane) else { return FloatMobileMini.unnamedPane }
                    return FloatMobileMini.cleanName(raw, fallback: FloatMobileMini.unnamedPane, scrub: scrub)
                }
                parts.append(names.joined(separator: " "))
            }
            var lines = ["\(name) \(parts.joined(separator: " · "))"]
            if let reset = entry.reset5h { lines.append("5시간 초기화 \(reset)") }
            if let reset = entry.reset7d { lines.append("주간 초기화 \(reset)") }
            return lines.joined(separator: "\n")
        }
        return blocks.isEmpty ? "계정 정보가 아직 없어" : blocks.joined(separator: "\n\n")
    }

    /// Reads the account and pane rows together on the main thread.
    static func live(scrub: @escaping (String) -> String, accounts: @escaping () -> [[String: Any]],
                     panes: @escaping () -> [[String: Any]]) -> String {
        let read = { format(accounts: accounts(), panes: panes(), scrub: scrub) }
        return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    }

    // MARK: Helpers

    /// role, else session name, else the title without its leading status glyph word; nil when none is set.
    static func displayName(_ pane: [String: Any]) -> String? {
        if let role = pane["role"] as? String, !role.isEmpty { return role }
        if let session = pane["sessionName"] as? String, !session.isEmpty { return session }
        if let title = pane["title"] as? String {
            // Drop a leading status glyph word ("✳ mail work" → "mail work").
            var stripped = Substring(title)
            if let space = title.firstIndex(where: \.isWhitespace), space != title.startIndex {
                stripped = title[title.index(after: space)...]
            }
            if !stripped.isEmpty { return String(stripped) }
        }
        return nil
    }

    private static func effectiveRemaining(_ account: [String: Any]) -> Int {
        int(account["remaining5h"]) ?? int(account["remaining7d"]) ?? -1
    }

    private static func int(_ value: Any?) -> Int? {
        guard let value, !(value is NSNull) else { return nil }
        if let number = value as? NSNumber { return number.intValue }
        return value as? Int
    }

    private static let weekdays = ["일", "월", "화", "수", "목", "금", "토"]

    /// "12/22(화) 0시 30분" in KST; nil for a missing or unreadable time.
    private static func kst(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let parser = ISO8601DateFormatter()
        var date = parser.date(from: text)
        if date == nil {
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            date = parser.date(from: text)
        }
        guard let date, let zone = TimeZone(secondsFromGMT: 9 * 3600) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let c = calendar.dateComponents([.month, .day, .weekday, .hour, .minute], from: date)
        guard let month = c.month, let day = c.day, let weekday = c.weekday, let hour = c.hour, let minute = c.minute else { return nil }
        return "\(month)/\(day)(\(weekdays[weekday - 1])) \(hour)시" + (minute == 0 ? "" : " \(minute)분")
    }
}
