import AppKit
import Foundation
import OSLog

/// Pure rules for a Claude process that disappeared from a pane while the pane still exists.
enum FloatClaudeExitRule {
    /// An account switch ends its pane's Claude on purpose; its exit is not reported for this long.
    static let switchGrace: TimeInterval = 120

    /// Dying mid-turn (working, or waiting on the user) is unexpected. Done, idle, off and stopfail
    /// count as normal: a /exit at the prompt looks the same, so these are not treated as crashes.
    static func isUnexpected(phase: FloatPaneState.Phase?) -> Bool {
        phase == .running || phase == .question
    }

    /// False while an account switch owns the pane's exit.
    static func isReportable(switchInFlight: Bool, switchStartedAt: Date?, now: Date) -> Bool {
        if switchInFlight { return false }
        guard let switchStartedAt else { return true }
        return now.timeIntervalSince(switchStartedAt) >= switchGrace
    }

    /// How far back a `claude_exited` counts as evidence for pane_resume.
    static let recentExitWindow: TimeInterval = 30 * 60

    /// pane_resume needs evidence the pane's Claude really died: a crashed state, or an exit
    /// recorded within `recentExitWindow`. A statusline JSON alone is never enough.
    static func hasRecentCrash(phase: FloatPaneState.Phase?, lastExit: Date?, now: Date) -> Bool {
        if phase == .crashed { return true }
        guard let lastExit else { return false }
        let age = now.timeIntervalSince(lastExit)
        return age >= 0 && age <= recentExitWindow
    }
}

/// Finds which panes have a live top-level Claude, from one process-table pass.
enum FloatClaudeLiveness {
    /// Pane ID → PID of the newest top-level Claude of that pane (only panes where one runs).
    static func livePIDs(_ roots: [String: FloatPaneRoot], trusted: [String], candidates: [FloatProcessCandidate]) -> [String: Int32] {
        var result: [String: Int32] = [:]
        for (paneID, root) in roots {
            let newest = FloatPeerAuth.paneTopClaudes(paneID: paneID, root: root, trusted: trusted, in: candidates)
                .max { ($0.startTime ?? 0) < ($1.startTime ?? 0) }
            if let newest { result[paneID] = newest.pid }
        }
        return result
    }

    /// Panes (uppercase) among `paneIDs` with a live Claude found by the pane ID in its environment. Only for
    /// panes with no recorded shell, and only to judge duplicates: without it they were judged by a state file
    /// that may be stale.
    static func livePanesWithoutRoots(_ paneIDs: some Sequence<String>, candidates: [FloatProcessCandidate]) -> Set<String> {
        Set(paneIDs.filter { !FloatClaudeMatch.claudePIDs(paneID: $0, in: candidates).isEmpty }.map { $0.uppercased() })
    }

    /// Pane roots for the given pane IDs (panes without a recorded shell are left out).
    static func roots(for paneIDs: some Sequence<String>) -> [String: FloatPaneRoot] {
        var result: [String: FloatPaneRoot] = [:]
        for paneID in paneIDs {
            if let root = FloatPaneRoots.shared.root(for: paneID) { result[paneID] = root }
        }
        return result
    }
}

/// Notices when a pane's Claude process goes away and writes `claude_exited` to the event feed.
/// Unexpected exits also mark the pane's state file "crashed", so the pane never looks busy.
/// Polls once per tick with a single process-table scan on a background queue. Main thread only.
final class FloatClaudeWatch {
    static let shared = FloatClaudeWatch()

    static let tick: TimeInterval = 30

    private static let logger = Logger(subsystem: "do.float.term", category: "claude")

    /// What a pane's Claude looked like the last time it was seen alive.
    private struct LastSeen {
        let sessionID: String?
        let cwd: String?
    }

    private var timer: Timer?
    private var scanning = false
    private var live: [String: LastSeen] = [:]
    /// When each pane's Claude last exited and was reported. Main thread only.
    private var lastExits: [String: Date] = [:]
    /// Live Claudes whose hook state still says off, per pane (FloatStaleState). Main thread only.
    private var staleStates: [String: FloatStaleState.Seen] = [:]
    private let queue = DispatchQueue(label: "do.float.term.claudewatch", qos: .utility)

    /// Panes (uppercase) where the last process scan saw a live top-level Claude. Main thread only.
    var livePaneIDs: Set<String> {
        Set(live.keys.map { $0.uppercased() })
    }

    /// Panes (uppercase) the last process scan judged. For these the scan, not the state file, says whether Claude runs.
    private(set) var checkedPaneIDs: Set<String> = []
    /// Panes (uppercase) without a recorded shell that the last scan judged by their Claude's environment, and
    /// those of them with a live Claude. Used for duplicates only.
    private(set) var rootlessCheckedPaneIDs: Set<String> = []
    private(set) var rootlessLivePaneIDs: Set<String> = []
    /// When the last applied scan read the process table; a state written after it is newer evidence.
    private(set) var lastScanStartedAt: Date?

    /// The last reported `claude_exited` time of a pane, nil when none is recent. Main thread only.
    func lastExit(paneID: String) -> Date? {
        lastExits[paneID]
    }

    /// True while the pane still exists in a window. Used to drop state of closed panes.
    static func paneExists(_ paneID: String) -> Bool {
        UUID(uuidString: paneID).flatMap { (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: $0) } != nil
    }

    func start() {
        guard FloatEvents.isEnabled, timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in self?.check() }
    }

    private func check() {
        guard !scanning else { return }
        let monitor = FloatUsageMonitor.shared
        let roots = FloatClaudeLiveness.roots(for: Set(monitor.byPane.keys).union(live.keys))
        let rootless = Set(monitor.byPane.keys).subtracting(roots.keys).filter(Self.paneExists)
        if roots.isEmpty { live.removeAll() }
        guard !roots.isEmpty || !rootless.isEmpty else { return }
        scanning = true
        let startedAt = Date()
        queue.async {
            let candidates = FloatProcessTable.candidates()
            let alive = FloatClaudeLiveness.livePIDs(roots, trusted: FloatPeerAuth.trustedClaudeExecutables(),
                                                     candidates: candidates)
            let rootlessLive = FloatClaudeLiveness.livePanesWithoutRoots(rootless, candidates: candidates)
            DispatchQueue.main.async {
                self.rootlessCheckedPaneIDs = Set(rootless.map { $0.uppercased() })
                self.rootlessLivePaneIDs = rootlessLive
                self.lastScanStartedAt = startedAt
                self.apply(alive: alive, checked: Set(roots.keys))
            }
        }
    }

    /// Main thread. Panes missing from `checked` had no shell record, so they are not judged here
    /// (exits, auto-resume); duplicates judge them by `rootlessLivePaneIDs`.
    private func apply(alive: [String: Int32], checked: Set<String>) {
        scanning = false
        let monitor = FloatUsageMonitor.shared
        let now = Date()
        // Panes that were closed no longer count as live, and their exit records age out.
        live = live.filter { Self.paneExists($0.key) }
        lastExits = lastExits.filter { now.timeIntervalSince($0.value) <= FloatClaudeExitRule.recentExitWindow }
        FloatAutoResume.shared.prune()
        for paneID in checked {
            if alive[paneID] != nil {
                let status = monitor.byPane[paneID]
                live[paneID] = LastSeen(sessionID: status?.sessionID, cwd: status?.cwd)
            } else if live.removeValue(forKey: paneID) != nil {
                reportExit(paneID, now: now)
            }
            FloatAutoResume.shared.observe(paneID: paneID, claudeAlive: alive[paneID] != nil, now: now)
            noteStaleState(paneID, pid: alive[paneID], now: now)
        }
        staleStates = staleStates.filter { checked.contains($0.key) }
        // Two panes reporting one live session: record and alert only, never stop either.
        checkedPaneIDs = Set(checked.map { $0.uppercased() })
        FloatSessionDuplicates.check(alive: Set(alive.keys).intersection(checked).union(rootlessLivePaneIDs),
                                     launchSessions: Self.launchSessions(of: checked.union(rootlessLivePaneIDs)), now: now)
        // A pane refused only because another pane looked live may adopt now that the scan is fresh.
        FloatSessionTracker.shared.resyncRefused()
    }

    /// Pane ID → the session each pane's own restart command resumes, for naming the newcomer of a duplicate.
    private static func launchSessions(of paneIDs: Set<String>) -> [String: String] {
        guard let delegate = NSApp.delegate as? AppDelegate else { return [:] }
        return paneIDs.reduce(into: [:]) { result, paneID in
            guard let uuid = UUID(uuidString: paneID),
                  let command = delegate.findSurface(forUUID: uuid)?.floatLaunch?.command,
                  let sid = FloatLayoutRules.resumeSessionID(in: command) else { return }
            result[paneID] = sid
        }
    }

    /// A live Claude whose state stays off past the start-up grace is recorded once (`state_stale`),
    /// with what the judgement rested on, so the next stuck pane can be traced.
    private func noteStaleState(_ paneID: String, pid: Int32?, now: Date) {
        let phase = FloatUsageMonitor.shared.states[paneID]?.phase
        let step = FloatStaleState.step(staleStates[paneID], pid: pid, phase: phase, now: now)
        staleStates[paneID] = step.seen
        guard step.report, let seen = step.seen else { return }
        var fields = FloatPaneEvidence.fields(paneID: paneID, now: now)
        fields["pid"] = Int(seen.pid)
        fields["offForSec"] = Int(now.timeIntervalSince(seen.since))
        FloatEvents.record("state_stale", paneID: paneID, fields: fields, now: now)
        Self.logger.notice("state_stale pane=\(paneID, privacy: .public) pid=\(seen.pid, privacy: .public)")
    }

    private func reportExit(_ paneID: String, now: Date) {
        guard Self.paneExists(paneID) else { return }
        let phase = FloatUsageMonitor.shared.states[paneID]?.phase
        let unexpected = FloatClaudeExitRule.isUnexpected(phase: phase)
        // An exit during a switch belongs to the switch; its outcome is noted there.
        if !FloatAccountSwitcher.isSwitchInFlight(paneID) {
            FloatAutoResume.shared.noteExit(paneID: paneID, unexpected: unexpected)
        }
        guard FloatClaudeExitRule.isReportable(
            switchInFlight: FloatAccountSwitcher.isSwitchInFlight(paneID),
            switchStartedAt: FloatAccountSwitcher.lastSwitchStart(paneID),
            now: now) else { return }

        lastExits[paneID] = now
        // sessionID, cwd and profile come from the pane's last status line (the event context).
        FloatEvents.record("claude_exited", paneID: paneID,
                           fields: ["unexpected": unexpected, "state": phase?.rawValue ?? "unknown"], now: now)
        Self.logger.notice("claude gone pane=\(paneID, privacy: .public) unexpected=\(unexpected, privacy: .public)")
        if unexpected { markCrashed(paneID, now: now) }
    }

    /// Writes the same "<phase> <epoch> <event>\n<message>" format the hook script uses.
    private func markCrashed(_ paneID: String, now: Date) {
        let url = FloatUsageMonitor.shared.directory.appendingPathComponent("\(paneID).state")
        let text = "\(FloatPaneState.Phase.crashed.rawValue) \(Int(now.timeIntervalSince1970)) ProcessGone\n"
        do {
            try Self.writeAtomically(text, to: url)
        } catch {
            Self.logger.error("could not mark pane crashed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Temp file in the same directory, then rename(2), so a reader (the usage monitor, the hook
    /// script's readers) sees the old file or the new one, never a partial write. The temp name is
    /// hidden and has no state extension, so the usage monitor ignores it.
    static func writeAtomically(_ text: String, to url: URL) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(getpid()).tmp")
        try text.write(to: temp, atomically: false, encoding: .utf8)
        guard rename(temp.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
