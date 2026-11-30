import Combine
import Foundation
import OSLog

/// Last known rate limits for one login, kept across restarts so a reset time
/// is still known after FloatTerm was closed.
struct FloatStoredLimit: Codable, Equatable {
    var fiveHour: FloatRateWindow?
    var sevenDay: FloatRateWindow?
    var updatedAt: Date
}

/// Per-account limits in Application Support/FloatTerm/limits.json, keyed by
/// CLAUDE_CONFIG_DIR ("" = default login). Main thread only.
final class FloatLimitStore: ObservableObject {
    static let shared = FloatLimitStore(file: FloatPaths.supportDirectory.appendingPathComponent("limits.json"))

    private static let logger = Logger(subsystem: "do.float.term", category: "limits")

    @Published private(set) var entries: [String: FloatStoredLimit]
    private let file: URL

    init(file: URL) {
        self.file = file
        if let data = try? Data(contentsOf: file),
           let decoded = try? JSONDecoder().decode([String: FloatStoredLimit].self, from: data) {
            entries = decoded
        } else {
            entries = [:]
        }
    }

    /// Takes a fresher status line for an account. Older data never overwrites newer.
    func record(key: String, status: FloatClaudeStatus) {
        guard status.fiveHour != nil || status.sevenDay != nil else { return }
        if let stored = entries[key], stored.updatedAt >= status.updatedAt { return }
        entries[key] = FloatStoredLimit(fiveHour: status.fiveHour, sevenDay: status.sevenDay, updatedAt: status.updatedAt)
        save()
    }

    /// Pure: saved keys that belong to no current profile (deleted profiles) and are not live in a pane.
    static func staleKeys(saved: Set<String>, profiles: Set<String>, live: Set<String>) -> [String] {
        saved.subtracting(profiles).subtracting(live).sorted()
    }

    /// Drops the saved limits of logins that are no profile anymore and not running in any pane.
    func prune(profiles: Set<String>, live: Set<String>) {
        let stale = Self.staleKeys(saved: Set(entries.keys), profiles: profiles, live: live)
        guard !stale.isEmpty else { return }
        for key in stale { entries[key] = nil }
        save()
        Self.logger.notice("dropped saved limits of \(stale.count, privacy: .public) removed login(s)")
    }

    /// Forgets the saved limits of one login (its account changed, so they are not its own anymore).
    func remove(key: String) {
        guard entries[key] != nil else { return }
        entries[key] = nil
        save()
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(entries)
            try data.write(to: file, options: .atomic)
        } catch {
            Self.logger.error("limits save failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Quota shown for a login: each window from the live status when it has one, else from the last saved entry.
struct FloatQuota: Equatable {
    /// Windows with `effective(at:)` applied: a passed reset reads as fresh.
    var fiveHour: FloatRateWindow?
    var sevenDay: FloatRateWindow?
    /// When these numbers were measured.
    var updatedAt: Date
    /// True when the numbers come from limits.json (no live status for this login now).
    var isSaved: Bool

    static func resolve(live: FloatClaudeStatus?, saved: FloatStoredLimit?, now: Date = Date()) -> FloatQuota? {
        if let live, live.fiveHour != nil || live.sevenDay != nil {
            // Per window, the fresher measurement wins: a pane whose status line stopped updating hours ago
            // (e.g. a 5h window reset yesterday read as 100% left, a week window 7% used read over the
            // saved 100%) must not override newer saved numbers. A window the status line leaves out
            // (Claude Code often shows only the 5h one) comes from the saved entry.
            let savedNewer = saved.map { $0.updatedAt > live.updatedAt } ?? false
            func pick(_ fromLive: FloatRateWindow?, _ fromSaved: FloatRateWindow?) -> FloatRateWindow? {
                savedNewer ? (fromSaved ?? fromLive) : (fromLive ?? fromSaved)
            }
            return FloatQuota(
                fiveHour: pick(live.fiveHour, saved?.fiveHour)?.effective(at: now),
                sevenDay: pick(live.sevenDay, saved?.sevenDay)?.effective(at: now),
                updatedAt: savedNewer ? (saved?.updatedAt ?? live.updatedAt) : live.updatedAt,
                isSaved: false)
        }
        if let saved, saved.fiveHour != nil || saved.sevenDay != nil {
            return FloatQuota(
                fiveHour: saved.fiveHour?.effective(at: now),
                sevenDay: saved.sevenDay?.effective(at: now),
                updatedAt: saved.updatedAt,
                isSaved: true)
        }
        return nil
    }
}
