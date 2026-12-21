import Foundation

/// The phone's dashboard mini apps (MOBILE-PROTOCOL §10.16): a read-grade route answered from data the Mac already
/// holds. No collector runs and no network call at request time.
///
/// - `GET /v1/mini/accounts`: per login the nickname, 5-hour and weekly remaining %, reset times (KST text) and the
///   names of its panes, sorted like the chat `/계정` reply. Never an email, token, key or config path, or an id.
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

    /// Built from `FloatMobileAccountsReply.entries` (the step before the text reply's formatting).
    static func accountsBody(accounts: [[String: Any]], panes: [[String: Any]], scrub: (String) -> String,
                             now: Date) -> [String: Any] {
        let rows = FloatMobileAccountsReply.entries(accounts: accounts, panes: panes).enumerated().map { index, entry -> [String: Any] in
            let nickname = entry.id == FloatProfile.defaultID ? "기본" : entry.id
            let names = entry.panes.prefix(maxPanes).map { pane -> String in
                guard let raw = FloatMobileAccountsReply.displayName(pane) else { return unnamedPane }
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
}
