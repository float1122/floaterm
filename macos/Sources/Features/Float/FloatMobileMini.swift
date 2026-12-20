import Foundation

/// The phone's dashboard mini apps (MOBILE-PROTOCOL §10.16): a read-grade route answered from data the Mac already
/// holds. No collector runs and no network call at request time.
///
/// - `GET /v1/mini/accounts`: per login the nickname, 5-hour and weekly remaining %, reset times (KST text) and the
///   names of its panes, most remaining first. Never an email, token, key or config path, or an id.
///
/// Errors are the fixed §8 bodies. Each successful read records `mobile_mini_read` with names only.
enum FloatMobileMini {
    /// Pane names listed per login, at most.
    static let maxPanes = 20
    static let unnamedPane = "이름 없음"

    /// `route` is the route table's name (`mini_accounts`); `target` the request target with its query.
    static func answer(_ route: String, target: String, env: FloatMobileEnvironment) -> (status: Int, body: [String: Any]) {
        switch route {
        case "mini_accounts":
            guard !target.contains("?"), !target.contains("#") else { return (400, FloatMobileError.badRequest.body) }
            let body = accountsBody(accounts: env.dashboardAccounts(), panes: env.panes(), scrub: env.scrub, now: env.now())
            env.record("mobile_mini_read", ["route": "accounts"])
            return (200, body)
        default:
            return (404, FloatMobileError.notFound.body)
        }
    }

    // MARK: Accounts

    static func accountsBody(accounts: [[String: Any]], panes: [[String: Any]], scrub: (String) -> String,
                             now: Date) -> [String: Any] {
        let rows = entries(accounts: accounts, panes: panes).enumerated().map { index, entry -> [String: Any] in
            let nickname = entry.id == FloatProfile.defaultID ? "기본" : entry.id
            let names = entry.panes.prefix(maxPanes).map { pane -> String in
                guard let raw = displayName(pane) else { return unnamedPane }
                return cleanName(raw, fallback: unnamedPane, scrub: scrub)
            }
            return [
                "name": cleanName(nickname, fallback: "계정 \(index + 1)", scrub: scrub),
                "remaining5h": entry.remaining5h.map { $0 as Any } ?? NSNull(),
                "remaining7d": entry.remaining7d.map { $0 as Any } ?? NSNull(),
                "reset5h": entry.reset5h.map { $0 as Any } ?? NSNull(),
                "reset7d": entry.reset7d.map { $0 as Any } ?? NSNull(),
                "panes": names,
            ]
        }
        return ["accounts": rows, "updatedAt": FloatMobileProtocol.timestamp(now)]
    }

    /// Scrubbed and masked (`FloatMobileDashboard.label`); anything with `@` or `/` (an email or a path), or
    /// nothing left, is `fallback`.
    static func cleanName(_ raw: String, fallback: String, scrub: (String) -> String) -> String {
        let label = FloatMobileDashboard.label(raw, fallback: fallback, scrub: scrub)
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.contains("/"), !trimmed.contains("/"), !trimmed.contains("@"), !trimmed.isEmpty else { return fallback }
        return trimmed
    }

    /// One login, in list order. `reset5h` is only set when the 5-hour % is known.
    struct Entry {
        let id: String
        let remaining5h: Int?
        let remaining7d: Int?
        let reset5h: String?
        let reset7d: String?
        let panes: [[String: Any]]
    }

    /// Account rows with their panes, most remaining first (5h, else weekly; ties keep source order).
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
