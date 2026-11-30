import Foundation
import OSLog
import UserNotifications

/// Login health. A turn that ends with `authentication_failed` (Claude Code's
/// StopFailure hook, e.g. an expired OAuth token) marks that login as needing
/// /login again. It clears when a turn on that login finishes after the
/// failure, or when a FloatTerm login flow for it completes.
enum FloatAuthHealth {
    /// StopFailure `error` codes that mean the login itself is bad.
    static let loginErrorCodes: Set<String> = ["authentication_failed"]

    /// One pane's latest state, tagged with the login it runs on.
    struct Observation: Equatable {
        let profileID: String
        let state: FloatPaneState
    }

    /// Per-login record. Failing while it has no clear time, or a failure newer than the last clear.
    struct Record: Codable, Equatable {
        var failedAt: Date
        var clearedAt: Date?

        var isFailing: Bool {
            guard let clearedAt else { return true }
            return failedAt > clearedAt
        }
    }

    /// True when a pane's turn stopped on a login error.
    static func isLoginFailure(_ state: FloatPaneState) -> Bool {
        state.phase == .stopFailed && loginErrorCodes.contains(state.message)
    }

    /// Hook events that only fire after the model answered: a tool call ran or AskUserQuestion was asked.
    /// UserPromptSubmit, Notification and SessionStart reach no API, so they prove nothing.
    static let answerEvents: Set<String> = ["PostToolUse", "PostToolUseFailure", "PreToolUse"]

    /// True when this state shows the login working: the turn finished, or the model answered mid-turn.
    /// Long turns may not reach Stop for an hour, and a pane that answers must not read "재로그인 필요".
    static func provesLogin(_ state: FloatPaneState) -> Bool {
        switch state.phase {
        case .done: return true
        case .running, .question: return answerEvents.contains(state.event)
        default: return false
        }
    }

    /// Next record for one login, given its newest login failure and newest success.
    static func next(_ record: Record?, failedAt: Date?, successAt: Date?) -> Record? {
        var result = record
        if let failedAt,
           failedAt > (result?.failedAt ?? .distantPast),
           failedAt > (result?.clearedAt ?? .distantPast) {
            result = Record(failedAt: failedAt, clearedAt: result?.clearedAt)
        }
        if let successAt, let current = result, current.isFailing, successAt > current.failedAt {
            result = Record(failedAt: current.failedAt, clearedAt: successAt)
        }
        return result
    }

    /// Records for every login, from the panes' latest states and login marks (profile ID → time).
    static func update(_ records: [String: Record], observations: [Observation], loginMarks: [String: Date]) -> [String: Record] {
        let profileIDs = Set(records.keys)
            .union(observations.map(\.profileID))
            .union(loginMarks.keys)
        var result: [String: Record] = [:]
        for id in profileIDs {
            let mine = observations.filter { $0.profileID == id }
            let failedAt = mine.filter { isLoginFailure($0.state) }.map(\.state.at).max()
            let finishedAt = mine.filter { provesLogin($0.state) }.map(\.state.at).max()
            let successAt = [finishedAt, loginMarks[id]].compactMap { $0 }.max()
            if let record = next(records[id], failedAt: failedAt, successAt: successAt) {
                result[id] = record
            }
        }
        return result
    }

    /// Logins that started failing (not ones that were already failing).
    /// Logins with a stored long-lived token are left out: their panes go on on the token.
    static func newIncidents(old: [String: Record], new: [String: Record],
                             longLivedToken: (String) -> Bool = { _ in false }) -> [String] {
        new.compactMap { id, record in
            record.isFailing && old[id]?.isFailing != true && !longLivedToken(id) ? id : nil
        }.sorted()
    }

    /// Whether a login needs /login again. A login with a stored long-lived token never does:
    /// a /login 401 there falls back to the token and the panes keep answering
    /// (the long-lived token mark stays; no "login needed" warning for it).
    static func needsRelogin(_ record: Record?, longLivedToken: Bool) -> Bool {
        record?.isFailing == true && !longLivedToken
    }

    /// Header label in place of "재로그인 필요" for a login with a stored long-lived token:
    /// shown while the pane runs on the token, or while its /login is failing and the token covers it.
    static func showsLongLivedToken(longLivedToken: Bool, paneCarriesToken: Bool, record: Record?) -> Bool {
        longLivedToken && (paneCarriesToken || record?.isFailing == true)
    }

    /// Back home after an auth switch: home logs in again, is not out of quota, and the turn is idle or done.
    static func shouldReturnHomeAfterAuth(
        current: String,
        home: String,
        homeFailing: Bool,
        homeLimit: FloatStoredLimit?,
        awayForAuth: Bool,
        phase: FloatPaneState.Phase?,
        now: Date
    ) -> Bool {
        guard awayForAuth, current != home, !homeFailing, phase == .done || phase == .idle else { return false }
        return !FloatAccountHome.isExhausted(fiveHour: homeLimit?.fiveHour, sevenDay: homeLimit?.sevenDay, now: now)
    }
}

/// Persisted login health and the panes that were moved off their home login
/// for an auth failure. Main thread only.
final class FloatAuthHealthStore: ObservableObject {
    static let shared = FloatAuthHealthStore(
        fileURL: FloatPaths.supportDirectory.appendingPathComponent("auth-health.json"),
        markDirectory: FloatPaths.supportDirectory.appendingPathComponent("auth-ok", isDirectory: true))

    private static let logger = Logger(subsystem: "do.float.term", category: "authhealth")

    private struct Persisted: Codable {
        var records: [String: FloatAuthHealth.Record]
        var away: [String: String]
    }

    @Published private(set) var records: [String: FloatAuthHealth.Record]
    /// Pane ID → home login the pane should return to after an auth switch.
    @Published private(set) var away: [String: String]

    private let fileURL: URL
    private let markDirectory: URL
    /// Whether a login has a stored long-lived token (metadata only; the token itself is never read).
    private let longLivedToken: (String) -> Bool

    init(fileURL: URL, markDirectory: URL,
         longLivedToken: @escaping (String) -> Bool = { FloatClaudeTokenStore.shared.records[$0] != nil }) {
        self.fileURL = fileURL
        self.markDirectory = markDirectory
        self.longLivedToken = longLivedToken
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(Persisted.self, from: data) {
            records = decoded.records
            away = decoded.away
        } else {
            records = [:]
            away = [:]
        }
    }

    /// Needs /login again ("재로그인 필요"). Never for a login with a stored long-lived token.
    func isFailing(profileID: String) -> Bool {
        FloatAuthHealth.needsRelogin(records[profileID], longLivedToken: longLivedToken(profileID))
    }

    /// Header shows "1년 토큰" for this pane's login instead of "재로그인 필요".
    func showsLongLivedToken(profileID: String, paneCarriesToken: Bool) -> Bool {
        FloatAuthHealth.showsLongLivedToken(longLivedToken: longLivedToken(profileID),
                                            paneCarriesToken: paneCarriesToken, record: records[profileID])
    }

    /// Login marks are touched by the FloatTerm login window when `claude auth login` succeeds.
    func loginMarkURL(_ profileID: String) -> URL {
        markDirectory.appendingPathComponent(profileID)
    }

    /// When the login mark was last touched, i.e. the account's last fresh login.
    func loginMarkDate(_ profileID: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: loginMarkURL(profileID).path))?[.modificationDate] as? Date
    }

    /// Records a fresh login finished outside the login window (the "Claude 클라우드 연결" /login).
    func touchLoginMark(_ profileID: String) {
        let url = loginMarkURL(profileID)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            } else {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
        } catch {
            Self.logger.error("login mark touch failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Applies the latest pane states. Returns the logins that just started failing.
    @discardableResult
    func update(observations: [FloatAuthHealth.Observation], profileIDs: [String]) -> [String] {
        var marks: [String: Date] = [:]
        for id in profileIDs {
            if let date = loginMarkDate(id) { marks[id] = date }
        }
        let next = FloatAuthHealth.update(records, observations: observations, loginMarks: marks)
        let incidents = FloatAuthHealth.newIncidents(old: records, new: next, longLivedToken: longLivedToken)
        if next != records {
            records = next
            save()
        }
        return incidents
    }

    func markAway(paneID: String, home: String) {
        guard away[paneID] != home else { return }
        away[paneID] = home
        save()
    }

    func awayHome(paneID: String) -> String? {
        away[paneID]
    }

    func clearAway(paneID: String) {
        guard away[paneID] != nil else { return }
        away[paneID] = nil
        save()
    }

    /// One notification per incident; the stable identifier replaces an older one for the same login.
    static func notifyExpired(profile: FloatProfile) {
        let content = UNMutableNotificationContent()
        content.title = "\(profile.name) 로그인이 만료됐어 — 재로그인 필요"
        content.body = "패널 헤더의 '재로그인 필요'를 누르거나 설정 ▸ Claude 계정에서 다시 로그인해."
        content.sound = .default
        let request = UNNotificationRequest(identifier: "do.float.term.auth.\(profile.id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                logger.error("auth notification failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Persisted(records: records, away: away))
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error("auth health save failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
