import AppKit
import Foundation
import OSLog

/// Why a pane has no Claude right now, as far as FloatTerm knows. Only failures are resumed.
enum FloatExitCause: String, Equatable {
    case none
    /// The user ended Claude on purpose (/exit, Ctrl-D at the prompt). Never resumed.
    case deliberate
    /// Claude died while working or waiting on the user.
    case unexpected
    /// An account switch ended without a Claude to return to.
    case switchFailed

    var isFailure: Bool { self == .unexpected || self == .switchFailed }
}

/// Watchdog state of one pane. Plain values, so the rules stay pure.
struct FloatAutoResumeState: Equatable {
    var cause: FloatExitCause = .none
    /// First moment of the current stretch without a Claude.
    var idleSince: Date?
    /// Resume lines typed within the attempt window.
    var attempts: [Date] = []
    /// A resume line was typed and no Claude has been seen since.
    var awaitingVerify = false
    /// A resume is being judged or typed right now.
    var pending = false
    /// The shell refused the last try; no new try before this time.
    var retryAfter: Date?
}

/// Pure rules for the auto-resume watchdog: when a pane with a failed Claude may get one more resume line.
enum FloatAutoResumeRules {
    /// A pane must stay without a Claude this long before anything is typed.
    static let idleThreshold: TimeInterval = 60
    /// Typed attempts per pane within `attemptWindow`.
    static let maxAttempts = 3
    static let attemptWindow: TimeInterval = 60 * 60
    /// Wait before the next attempt: 60s, then 120s, then 240s.
    static let baseBackoff: TimeInterval = 60
    /// Wait after the shell refused the line (it was busy or not the original shell).
    static let refusalBackoff: TimeInterval = 60

    enum Step: Equatable {
        case none
        /// Type the resume line. `previousFailed`: the last typed line did not bring Claude up.
        case resume(previousFailed: Bool)
        /// Stop for good. The cause is cleared; only a new exit starts the watchdog again.
        case giveUp(previousFailed: Bool)
    }

    static func retryDelay(afterAttempts count: Int) -> TimeInterval {
        baseBackoff * TimeInterval(1 << min(max(count - 1, 0), 10))
    }

    /// One decision for one pane, and the state that follows it.
    static func step(_ state: FloatAutoResumeState, claudeAlive: Bool, switchInFlight: Bool,
                     now: Date) -> (step: Step, state: FloatAutoResumeState) {
        var next = state
        if claudeAlive {
            // Claude is back: the failure is over. Attempt history stays for the hourly cap.
            next.cause = .none
            next.idleSince = nil
            next.awaitingVerify = false
            next.retryAfter = nil
            return (.none, next)
        }
        // A deliberate exit, or no exit known, is never resumed. A switch in flight owns the pane.
        guard state.cause.isFailure, !switchInFlight else {
            next.idleSince = nil
            return (.none, next)
        }
        let since = next.idleSince ?? now
        next.idleSince = since
        guard now.timeIntervalSince(since) >= idleThreshold, !next.pending else { return (.none, next) }
        if let retryAfter = next.retryAfter, now < retryAfter { return (.none, next) }

        next.attempts = next.attempts.filter { now.timeIntervalSince($0) < attemptWindow }
        if let last = next.attempts.last, now.timeIntervalSince(last) < retryDelay(afterAttempts: next.attempts.count) {
            return (.none, next)
        }
        let previousFailed = next.awaitingVerify
        next.awaitingVerify = false
        if next.attempts.count >= maxAttempts {
            next.cause = .none
            next.idleSince = nil
            return (.giveUp(previousFailed: previousFailed), next)
        }
        return (.resume(previousFailed: previousFailed), next)
    }
}

/// Watchdog state of every pane, keyed by pane ID. Pure apart from its own storage. Main thread only.
struct FloatAutoResumeBook {
    private(set) var states: [String: FloatAutoResumeState] = [:]

    func state(_ paneID: String) -> FloatAutoResumeState {
        states[paneID] ?? FloatAutoResumeState()
    }

    func hasFailureCause(_ paneID: String) -> Bool {
        state(paneID).cause.isFailure
    }

    /// Claude ended in this pane. Only an unexpected end counts as a failure.
    mutating func noteExit(_ paneID: String, unexpected: Bool) {
        var next = state(paneID)
        next.cause = unexpected ? .unexpected : .deliberate
        next.idleSince = nil
        if !unexpected { next.awaitingVerify = false }
        states[paneID] = next
    }

    /// An account switch ended without a Claude in this pane.
    mutating func noteSwitchFailure(_ paneID: String) {
        var next = state(paneID)
        next.cause = .switchFailed
        next.idleSince = nil
        next.retryAfter = nil
        states[paneID] = next
    }

    mutating func observe(_ paneID: String, claudeAlive: Bool, switchInFlight: Bool, now: Date) -> FloatAutoResumeRules.Step {
        let result = FloatAutoResumeRules.step(state(paneID), claudeAlive: claudeAlive,
                                               switchInFlight: switchInFlight, now: now)
        states[paneID] = result.state
        return result.step
    }

    mutating func resumeStarted(_ paneID: String) {
        var next = state(paneID)
        next.pending = true
        states[paneID] = next
    }

    /// Records how a resume ended. Only a typed line counts as an attempt.
    mutating func resumeFinished(_ paneID: String, outcome: FloatResumeOutcome, now: Date) {
        var next = state(paneID)
        next.pending = false
        switch outcome {
        case .resumed, .launched:
            next.attempts.append(now)
            next.awaitingVerify = true
        case .refused:
            next.retryAfter = now.addingTimeInterval(FloatAutoResumeRules.refusalBackoff)
        }
        states[paneID] = next
    }

    mutating func prune(keeping isKept: (String) -> Bool) {
        states = states.filter { isKept($0.key) }
    }
}

/// Auto-resume watchdog. FloatClaudeWatch reports every pane once per tick. When a pane whose Claude
/// failed has had no Claude for a minute and its shell is at a prompt, the same pane_resume path types
/// `claude --resume <id>` (same checks, same typing gate). Main thread only.
final class FloatAutoResume {
    static let shared = FloatAutoResume()

    private static let logger = Logger(subsystem: "do.float.term", category: "autoresume")

    private var book = FloatAutoResumeBook()

    #if DEBUG
    var automationStates: [String: FloatAutoResumeState] { book.states }
    #endif


    /// Runs the pane_resume checks and typing, then calls back on main. Replaced in tests.
    var resumer: (String, @escaping (FloatResumeOutcome) -> Void) -> Void = { paneID, done in
        FloatControllerTools.performResume(paneID: paneID, completion: done)
    }

    func noteExit(paneID: String, unexpected: Bool) {
        book.noteExit(paneID, unexpected: unexpected)
    }

    func noteSwitchFailure(paneID: String) {
        book.noteSwitchFailure(paneID)
    }

    /// True when the pane's Claude failed and nothing has brought it back. Counts as pane_resume evidence.
    func hasFailureCause(paneID: String) -> Bool {
        book.hasFailureCause(paneID)
    }

    func prune() {
        book.prune { FloatClaudeWatch.paneExists($0) }
    }

    func observe(paneID: String, claudeAlive: Bool, now: Date = Date()) {
        guard FloatClientAdapters.readinessRefusal(for: FloatControllerTools.surface(paneID)?.floatLaunch?.client) == nil else { return }
        let cause = book.state(paneID).cause
        let step = book.observe(paneID, claudeAlive: claudeAlive,
                                switchInFlight: FloatAccountSwitcher.isSwitchInFlight(paneID), now: now)
        switch step {
        case .none:
            return
        case .resume(let previousFailed):
            if previousFailed { recordFailure(paneID, reason: "claude_not_up") }
            book.resumeStarted(paneID)
            resumer(paneID) { [weak self] outcome in self?.finished(paneID, outcome: outcome) }
        case .giveUp(let previousFailed):
            if previousFailed { recordFailure(paneID, reason: "claude_not_up") }
            recordFailure(paneID, reason: "gave_up")
            FloatTelegramAlert.shared.send(
                kind: "resume_failed", target: paneID, paneID: paneID,
                message: FloatTelegramAlertText.resumeFailed(pane: paneName(paneID), afterSwitch: cause == .switchFailed))
        }
    }

    private func finished(_ paneID: String, outcome: FloatResumeOutcome) {
        book.resumeFinished(paneID, outcome: outcome, now: Date())
        switch outcome {
        case .resumed(let pid):
            FloatEvents.record("auto_resume_started", paneID: paneID,
                               fields: ["attempt": book.state(paneID).attempts.count, "pid": Int(pid)])
        case .launched:
            FloatEvents.record("auto_resume_started", paneID: paneID,
                               fields: ["attempt": book.state(paneID).attempts.count])
        case .refused(let reason):
            Self.logger.notice("auto resume not typed pane=\(paneID, privacy: .public) reason=\(reason, privacy: .public)")
        }
    }

    private func recordFailure(_ paneID: String, reason: String) {
        Self.logger.notice("auto resume failed pane=\(paneID, privacy: .public) reason=\(reason, privacy: .public)")
        FloatEvents.record("auto_resume_failed", paneID: paneID, fields: ["reason": reason])
    }

    private func paneName(_ paneID: String) -> String {
        guard let uuid = UUID(uuidString: paneID),
              let pane = (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: uuid) else { return "패널" }
        return FloatPaneNaming.name(for: pane)
    }
}
