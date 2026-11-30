import Foundation

/// Pure rule, unit-tested: a live top-level Claude whose hook state still says off (or has no state).
/// Normal while Claude starts up (no SessionStart yet); reported once per process when it lasts `grace`.
enum FloatStaleState {
    static let grace: TimeInterval = 120

    struct Seen: Equatable {
        let pid: Int32
        let since: Date
        var reported: Bool
    }

    /// The pane's tracking entry after one process scan, and whether to report now.
    static func step(_ seen: Seen?, pid: Int32?, phase: FloatPaneState.Phase?, now: Date) -> (seen: Seen?, report: Bool) {
        guard let pid, phase == nil || phase == .off else { return (nil, false) }
        guard let seen, seen.pid == pid else { return (Seen(pid: pid, since: now, reported: false), false) }
        if !seen.reported, now.timeIntervalSince(seen.since) >= grace {
            return (Seen(pid: pid, since: seen.since, reported: true), true)
        }
        return (seen, false)
    }
}

/// What a pane's state judgement rested on, for events (refusals, stale state). Numbers and names only,
/// never screen text or commands. Main thread only.
enum FloatPaneEvidence {
    static func fields(paneID: String, now: Date = Date()) -> [String: Any] {
        let monitor = FloatUsageMonitor.shared
        let state = monitor.states[paneID]
        let status = monitor.byPane[paneID]
        var fields: [String: Any] = [
            "phase": state.map { $0.phase.rawValue as Any } ?? NSNull(),
            "stateEvent": state.map { $0.event as Any } ?? NSNull(),
            "stateAgeSec": state.map { Int(now.timeIntervalSince($0.at)) as Any } ?? NSNull(),
            "statusAgeSec": status.map { Int(now.timeIntervalSince($0.updatedAt)) as Any } ?? NSNull(),
            "watchSawClaude": FloatClaudeWatch.shared.livePaneIDs.contains(paneID.uppercased()),
        ]
        if let start = FloatAccountSwitcher.lastSwitchStart(paneID) {
            fields["switchAgeSec"] = Int(now.timeIntervalSince(start))
        }
        return fields
    }
}
