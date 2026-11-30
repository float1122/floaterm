import Combine
import Foundation
import OSLog

/// Pure rules for the resume nudge that follows an update restart.
enum FloatResumeNudgeRules {
    /// Typed once into each resumed Claude pane, followed by Enter.
    static let text = "[Floaterm] 업데이트 재시작 완료 — 재시작 직전에 하던 작업을 이어서 해."
    /// Nudges are typed only within this long after launch.
    static let launchWindow: TimeInterval = 600
    /// A marker older than this at launch belongs to an apply that never relaunched the app.
    static let markerMaxAge: TimeInterval = 900

    enum PaneAction: Equatable {
        case nudge
        case wait
        case skip
    }

    /// The marker counts only when the restart it describes happened just before this launch.
    static func markerApplies(writtenAt: Date, launchedAt: Date) -> Bool {
        let age = launchedAt.timeIntervalSince(writtenAt)
        return age >= 0 && age <= markerMaxAge
    }

    static func isWindowOpen(launchedAt: Date, now: Date) -> Bool {
        let elapsed = now.timeIntervalSince(launchedAt)
        return elapsed >= 0 && elapsed <= launchWindow
    }

    /// True when a pane's launch command resumes a Claude session (`--resume`, `-r`, `--continue`, `-c`).
    static func resumesSession(command: String) -> Bool {
        guard FloatClaudeCommand.isClaude(command) else { return false }
        let resumeFlags: Set<String> = ["--resume", "-r", "--continue", "-c"]
        return FloatClaudeCommand.words(command).contains { resumeFlags.contains($0) }
    }

    /// `refusal` is the live gate's reason (nil = the pane is ready now). A pane that is not ready
    /// yet waits; one that never gets ready inside the window is left alone.
    static func action(resumesSession: Bool, alreadyNudged: Bool, windowOpen: Bool, refusal: String?) -> PaneAction {
        guard resumesSession, !alreadyNudged, windowOpen else { return .skip }
        return refusal == nil ? .nudge : .wait
    }

    /// Session gate: only a pane still on the session the restore launched there is nudged,
    /// and never one whose session also runs in another pane. A pane the restore did not resume is skipped;
    /// an unknown or different current session waits (the status line may still be the pre-restart one).
    /// A `claude -c/--continue` restore names no session: any known session passes, once the duplicate
    /// check can see it (an unknown session waits).
    static func sessionGate(restored: FloatRestoredResume?, currentSessionID: String?, liveElsewhere: Bool) -> PaneAction {
        guard let restored, !liveElsewhere else { return .skip }
        guard let currentSessionID else { return .wait }
        guard case .session(let restoredSessionID) = restored else { return .nudge }
        return currentSessionID == restoredSessionID ? .nudge : .wait
    }
}

/// Pure rule for the controller designation after a relaunch. Pane IDs change on relaunch,
/// so the controller is found again through its Claude session.
enum FloatControllerRedesignation {
    /// The open pane to designate, or nil. Moves only when the stored controller pane is no longer
    /// open and exactly one open pane runs the stored controller session (an ambiguous match is not guessed).
    /// Pane IDs are compared case-insensitively; the result is an uppercase pane ID.
    static func paneToDesignate(storedSessionID: String?, currentPaneID: String?,
                                openPaneIDs: Set<String>, sessionByPane: [String: String]) -> String? {
        guard let stored = FloatPaneResume.sessionID(storedSessionID) else { return nil }
        let open = Set(openPaneIDs.map { $0.uppercased() })
        if let currentPaneID, open.contains(currentPaneID.uppercased()) { return nil }
        let matches = sessionByPane.keys.filter { pane in
            open.contains(pane.uppercased()) && FloatPaneResume.sessionID(sessionByPane[pane]) == stored
        }
        guard matches.count == 1, let pane = matches.first else { return nil }
        return pane.uppercased()
    }
}

/// Pure gate for app_apply_update: an unattended restart must not interrupt another pane's turn or question.
enum FloatUpdateBusyRules {
    /// Running (a turn in flight) or question (waiting on the user) would be cut off by a restart.
    static func isBusy(_ phase: FloatPaneState.Phase) -> Bool {
        phase == .running || phase == .question
    }

    /// Busy panes among `phases`, excluding the caller, sorted. Panes without a known phase are not busy.
    static func busyPanes(phases: [String: FloatPaneState.Phase], callerPaneID: String) -> [String] {
        phases.compactMap { id, phase -> String? in
            guard id.caseInsensitiveCompare(callerPaneID) != .orderedSame, isBusy(phase) else { return nil }
            return id
        }.sorted()
    }

    /// `force` overrides busy panes; with none busy the restart may always go ahead.
    static func mayRestart(busy: [String], force: Bool) -> Bool {
        force || busy.isEmpty
    }
}

/// Runs once per launch (from FloatMenu's startup). After an update restart it nudges each resumed
/// Claude pane once, and keeps the controller designation on the pane that runs the controller's session.
/// Main thread only.
final class FloatUpdateResume {
    static let shared = FloatUpdateResume()

    private static let logger = Logger(subsystem: "do.float.term", category: "updater")
    private static let tickInterval: TimeInterval = 5

    private let launchedAt = Date()
    private var nudged: Set<String> = []
    private var nudgeTimer: Timer?
    private var cancellable: AnyCancellable?

    func start() {
        guard cancellable == nil else { return }
        if let writtenAt = Self.takeMarker(),
           FloatResumeNudgeRules.markerApplies(writtenAt: writtenAt, launchedAt: launchedAt) {
            openNudgeWindow()
        }
        cancellable = FloatUsageMonitor.shared.$byPane
            .receive(on: RunLoop.main)
            .sink { [weak self] statuses in self?.syncController(statuses) }
    }

    /// Reads and removes the marker, so one apply nudges one launch only.
    private static func takeMarker() -> Date? {
        let url = FloatUpdater.resumeMarker
        defer { try? FileManager.default.removeItem(at: url) }
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let seconds = TimeInterval(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private func openNudgeWindow() {
        Self.logger.notice("update restart: resume nudges armed")
        let timer = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in self?.nudgeTick() }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        nudgeTimer = timer
    }

    private func nudgeTick() {
        let windowOpen = FloatResumeNudgeRules.isWindowOpen(launchedAt: launchedAt, now: Date())
        guard windowOpen else {
            nudgeTimer?.invalidate()
            nudgeTimer = nil
            Self.logger.notice("update restart: nudge window closed")
            return
        }
        for entry in FloatControllerTools.allPanes() {
            let pane = entry.pane
            let id = pane.id.uuidString
            guard let command = pane.floatLaunch?.command,
                  FloatResumeNudgeRules.resumesSession(command: command),
                  !nudged.contains(id) else { continue }
            let current = FloatPaneResume.sessionID(FloatUsageMonitor.shared.byPane[id]?.sessionID)
            let gate = FloatResumeNudgeRules.sessionGate(
                restored: FloatRestoredSessions.resume(paneID: id),
                currentSessionID: current,
                liveElsewhere: FloatSessionDuplicates.isLiveElsewhere(current, paneID: id))
            guard gate == .nudge else { continue }
            // The same live gate as pane_send_text: Claude must be idle or done and must have started after this launch.
            let refusal = FloatControllerTools.liveNudgeRefusal(paneID: id)
            let action = FloatResumeNudgeRules.action(resumesSession: true, alreadyNudged: false,
                                                      windowOpen: windowOpen, refusal: refusal)
            guard action == .nudge else { continue }
            nudged.insert(id)
            FloatControllerTools.typeAndSubmit(FloatResumeNudgeRules.text, to: pane)
            FloatEvents.record("resume_nudge", paneID: id)
        }
    }

    /// Keeps the stored controller session in step with the controller pane, and re-designates the
    /// controller after a relaunch when its session is now running in another open pane.
    private func syncController(_ statuses: [String: FloatClaudeStatus]) {
        let open = Set(FloatControllerTools.allPanes().map { $0.pane.id.uuidString })
        let sessionByPane = statuses.reduce(into: [String: String]()) { result, entry in
            guard let session = FloatPaneResume.sessionID(entry.value.sessionID) else { return }
            result[entry.key.uppercased()] = session
        }
        let controller = FloatController.paneID?.uppercased()
        if let controller, open.contains(controller), let session = sessionByPane[controller],
           session != FloatController.sessionID {
            FloatController.storeSessionID(session)
        }
        guard let pane = FloatControllerRedesignation.paneToDesignate(
            storedSessionID: FloatController.sessionID,
            currentPaneID: controller,
            openPaneIDs: open,
            sessionByPane: sessionByPane) else { return }
        FloatController.designate(paneID: pane, sessionID: FloatController.sessionID)
        FloatEvents.record("controller_restored", paneID: pane)
        Self.logger.notice("controller designation restored after relaunch")
    }
}
