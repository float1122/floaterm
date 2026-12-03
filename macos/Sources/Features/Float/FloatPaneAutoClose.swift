import AppKit
import OSLog

/// Pure rules for closing used-up panes on their own (unit-tested). FloatPaneAutoCloser applies them every
/// 30 seconds, through the same close path as pane_close without force, and records pane_auto_closed with the
/// session ID so the controller can bring the session back with `claude --resume` when needed.
///
/// A pane closes only when nothing in it still matters: not the controller, no role, no subagents, no
/// background work, no turn running or waiting on a question; and either
/// - an empty shell: no Claude process, no Claude session, at the prompt, for `idle` (default 10 minutes), or
/// - a spent Claude: done, idle or stopfail, its account's weekly window at 0%, nothing changed for `idle`.
enum FloatPaneAutoClose {
    /// What the app knows about one pane at a tick.
    struct Snapshot: Equatable {
        var paneID: String
        var isController: Bool = false
        var role: String? = nil
        var subagents: Int = 0
        /// Background shells that are (or might be) busy.
        var backgroundBusy: Bool = false
        /// Any Claude process in the pane (a process scan); nil when not judged.
        var claudeRunning: Bool? = nil
        var sessionID: String? = nil
        var phase: FloatPaneState.Phase? = nil
        /// When the hook state last changed.
        var phaseAt: Date? = nil
        /// The shell sits at its prompt (no foreground command).
        var atPrompt: Bool = false
        /// The pane's account weekly remaining %, nil when unknown.
        var weeklyRemaining: Int? = nil
        /// Since when the pane has been an empty shell (see `emptySince`), nil when it is not one.
        var emptySince: Date? = nil
    }

    enum Reason: String, Equatable {
        /// A shell with no Claude process and no session.
        case emptyShell = "empty_shell"
        /// A finished Claude whose account has no weekly quota left.
        case weeklySpent = "weekly_spent"
    }

    enum Decision: Equatable {
        case keep(String)
        case close(Reason)

        var reason: Reason? {
            if case .close(let reason) = self { return reason }
            return nil
        }
    }

    static let defaultIdle: TimeInterval = 10 * 60

    /// Hook phases after which a Claude counts as finished.
    static let finishedPhases: Set<FloatPaneState.Phase> = [.done, .idle, .stopFailed]

    /// Whether the pane is an empty shell right now: no Claude process (judged), no session, no live hook state.
    static func isEmptyShell(_ s: Snapshot) -> Bool {
        s.claudeRunning == false && (s.sessionID ?? "").isEmpty && s.atPrompt
            && (s.phase == nil || s.phase == .off)
    }

    /// The `emptySince` to keep for the next tick: the first time it was seen empty, cleared once it is not.
    static func emptySince(previous: Date?, isEmpty: Bool, now: Date) -> Date? {
        isEmpty ? (previous ?? now) : nil
    }

    static func decide(_ s: Snapshot, now: Date, idle: TimeInterval = defaultIdle) -> Decision {
        guard idle > 0 else { return .keep("off") }
        if s.isController { return .keep("controller") }
        if let role = s.role, !role.trimmingCharacters(in: .whitespaces).isEmpty { return .keep("role") }
        if s.subagents > 0 { return .keep("subagents") }
        if s.backgroundBusy { return .keep("busy") }
        if let phase = s.phase, FloatUpdateBusyRules.isBusy(phase) { return .keep("turn") }

        if isEmptyShell(s) {
            guard let since = s.emptySince, now.timeIntervalSince(since) >= idle else { return .keep("empty_recent") }
            return .close(.emptyShell)
        }
        guard let phase = s.phase, finishedPhases.contains(phase) else { return .keep("state") }
        guard s.weeklyRemaining == 0 else { return .keep("quota_left") }
        guard let at = s.phaseAt, now.timeIntervalSince(at) >= idle else { return .keep("changed_recently") }
        return .close(.weeklySpent)
    }
}

/// Applies FloatPaneAutoClose every 30 seconds. UserDefaults "floatAutoCloseIdleMinutes" sets the idle time
/// (default 10, 0 turns it off). Main thread only.
final class FloatPaneAutoCloser {
    static let shared = FloatPaneAutoCloser()
    static let idleMinutesKey = "floatAutoCloseIdleMinutes"

    private static let logger = Logger(subsystem: "do.float.term", category: "autoclose")
    private static let tick: TimeInterval = 30

    private var timer: Timer?
    /// Panes seen as empty shells, and since when (FloatPaneAutoClose.emptySince).
    private var emptyShellSince: [String: Date] = [:]

    static var idle: TimeInterval {
        let minutes = UserDefaults.standard.object(forKey: idleMinutesKey) as? Int ?? Int(FloatPaneAutoClose.defaultIdle / 60)
        return TimeInterval(max(0, minutes)) * 60
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in self?.check(now: Date()) }
    }

    private func check(now: Date) {
        let idle = Self.idle
        let panes = FloatControllerTools.allPanes()
        let open = Set(panes.map { $0.pane.id.uuidString })
        emptyShellSince = emptyShellSince.filter { open.contains($0.key) }
        guard idle > 0, !panes.isEmpty else {
            emptyShellSince.removeAll()
            return
        }
        let monitor = FloatUsageMonitor.shared
        let profiles = FloatProfileStore.shared
        let watch = FloatClaudeWatch.shared
        let controllerID = FloatController.paneID ?? ""
        // One process scan per tick, only once a pane needs it (panes without a Claude status are never scanned by the watch).
        var table: [FloatProcessCandidate]?
        func candidates() -> [FloatProcessCandidate] {
            if let table { return table }
            let scanned = FloatProcessTable.candidates()
            table = scanned
            return scanned
        }
        for (pane, _) in panes {
            guard FloatClientAdapters.readinessRefusal(for: pane.floatLaunch?.client) == nil else { continue }
            let id = pane.id.uuidString
            let status = monitor.byPane[id]
            let state = monitor.states[id]
            let session = status?.sessionID.flatMap { $0.isEmpty ? nil : $0 }
            var snapshot = FloatPaneAutoClose.Snapshot(
                paneID: id,
                isController: id.caseInsensitiveCompare(controllerID) == .orderedSame,
                role: FloatPaneRoleStore.shared.role(of: id),
                subagents: monitor.runningSubagents(paneID: id, now: now),
                sessionID: session,
                phase: state?.phase,
                phaseAt: state?.at,
                atPrompt: !pane.needsConfirmQuit)
            if session == nil, snapshot.phase == nil || snapshot.phase == .off, snapshot.atPrompt {
                snapshot.claudeRunning = !FloatClaudeMatch.claudePIDs(paneID: id, in: candidates()).isEmpty
            } else if watch.checkedPaneIDs.contains(id.uppercased()) {
                snapshot.claudeRunning = watch.livePaneIDs.contains(id.uppercased())
            }
            emptyShellSince[id] = FloatPaneAutoClose.emptySince(
                previous: emptyShellSince[id], isEmpty: FloatPaneAutoClose.isEmptyShell(snapshot), now: now)
            snapshot.emptySince = emptyShellSince[id]
            let profile = status.map { profiles.profile(configDirectory: $0.configDirectory) }
                ?? profiles.profile(id: pane.floatLaunch?.profileID)
            if status != nil {
                snapshot.weeklyRemaining = FloatAccountHome.remaining(
                    profiles.quota(for: profile, paneLive: status, now: now)?.sevenDay, now: now)
            }
            // Background shells cost a process scan: only for a pane that would close otherwise.
            guard FloatPaneAutoClose.decide(snapshot, now: now, idle: idle).reason != nil else { continue }
            snapshot.backgroundBusy = FloatBackgroundWork.paneHasBackgroundShells(paneID: id)
            guard let reason = FloatPaneAutoClose.decide(snapshot, now: now, idle: idle).reason else { continue }
            // pane_close's own rule, without force, has the last word.
            let facts = FloatPaneCloseTools.facts(paneID: id, exists: true, now: now)
            guard FloatPaneCloseRules.refusal(paneID: id, callerPaneID: controllerID, facts: facts, force: false) == nil,
                  let window = BaseTerminalController.controller(owning: pane) else { continue }
            Self.logger.notice("pane auto-closed pane=\(id, privacy: .public) reason=\(reason.rawValue, privacy: .public)")
            FloatEvents.record("pane_auto_closed", paneID: id, profile: status == nil ? nil : profile, fields: [
                "reason": reason.rawValue,
                "sessionID": session.map { $0 as Any } ?? NSNull(),
                "cwd": status?.cwd ?? pane.pwd ?? NSNull(),
                "state": state?.phase.rawValue ?? "unknown",
                "weeklyRemaining": snapshot.weeklyRemaining.map { $0 as Any } ?? NSNull(),
                "idleMinutes": Int(idle / 60),
            ], now: now)
            emptyShellSince[id] = nil
            window.closeSurface(pane, withConfirmation: false)
        }
    }
}
