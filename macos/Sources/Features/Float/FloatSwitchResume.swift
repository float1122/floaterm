import AppKit
import Foundation
import OSLog

/// Pure rules for what follows an account switch. The pane's Claude restarts with the new login.
/// Keystrokes never answer a dialog: a folder-trust dialog only raises an alert, and the resume line is
/// typed only when the hook reports Claude idle. Screen text can block the resume line, never trigger it.
enum FloatSwitchResumeRules {
    /// A switch that never shows a trust dialog within this window needs no further watching (manual switches).
    static let trustWindow: TimeInterval = 60
    /// Give up on the resume line when Claude is still not idle after this long.
    static let resumeWindow: TimeInterval = 10 * 60
    /// Manual switches get the resume line too. Flip to false to resume only automatic switches.
    static let resumeAfterManualSwitch = true
    /// Idle must hold this long before a line is typed: right after SessionStart the input box may not be drawn yet.
    static let settleDelay: TimeInterval = 1
    /// Enter is sent this long after the text, as its own keystroke. Text and Enter in one burst can land as a paste.
    static let enterDelay: TimeInterval = 0.5
    /// After an Enter, wait this long for the hook to report the turn started (UserPromptSubmit).
    static let submitWindow: TimeInterval = 4
    /// Enter presses per typed line. The text itself is never typed twice.
    static let maxEnterPresses = 3

    static let resumeText = "[Floaterm] Session restarted by account switch. 하던 작업 그대로 이어서 해. Stopped subagents (background agents) → continue them via SendMessage, or if that fails relaunch with the same task and carry it to the end."

    /// The folder-trust screen. Used only to raise an alert; it is never answered.
    static func isTrustPrompt(_ screen: String) -> Bool {
        let text = screen.lowercased()
        return text.contains("trust the files in this folder") && text.contains("yes, proceed")
    }

    /// Any other dialog that waits for a key (permission prompt, question, menu). Blocks the resume line only.
    static func isDialogOnScreen(_ screen: String) -> Bool {
        screen.lowercased().contains("esc to cancel")
    }

    static func resumes(after reason: FloatSwitchReason) -> Bool {
        switch reason {
        case .manual: resumeAfterManualSwitch
        // The pane was idle before the restart: typing "continue the work" would start a turn nobody asked for.
        case .cloudLogin, .tokenMove: false
        }
    }

    static func next(_ watch: FloatSwitchResumeWatch, screen: String, state: FloatPaneState?, now: Date) -> FloatSwitchResumeAction {
        let elapsed = now.timeIntervalSince(watch.startedAt)
        // A folder-trust dialog is the user's to answer. Tell them once and stop watching this pane.
        if isTrustPrompt(screen) {
            return .alertTrust
        }
        guard watch.resumes else {
            return elapsed >= trustWindow ? .finish : .wait
        }
        if elapsed >= resumeWindow {
            return .expire
        }
        // Only a hook state written after this switch counts; an older one is from the previous session.
        // "question" (a dialog waiting for a key) never matches, so the line cannot answer it.
        guard let state, state.phase == .idle || state.phase == .done, state.at >= watch.startedAt else {
            return .wait
        }
        guard isSettled(state, now: now), !isDialogOnScreen(screen) else { return .wait }
        return .sendResume
    }

    /// The idle state has held for `settleDelay`.
    static func isSettled(_ state: FloatPaneState, now: Date) -> Bool {
        now.timeIntervalSince(state.at) >= settleDelay
    }

    /// Whether a line typed at `submit.typedAt` has been submitted: a turn ran after it.
    /// Ticks are 2 s apart, so the turn may already be over when it is read: a Stop, StopFailure or tool
    /// question stamped after the typing proves the submit as well as UserPromptSubmit does. Typing only
    /// happens once the previous turn's state is `settleDelay` old, so that state never counts here.
    static func isSubmitted(_ submit: FloatResumeSubmit, state: FloatPaneState?) -> Bool {
        // Whole-second hook stamp: a turn that started in the typing's own second counts.
        guard let state, FloatNudgeGate.writtenAfter(state.at, submit.typedAt) else { return false }
        if state.event == "UserPromptSubmit" { return true }
        switch state.phase {
        case .running, .done, .stopFailed: return state.event != "SessionStart"
        // Only a tool call proves a turn: other Notifications (auth_success, elicitation) also map to question
        // and come without one.
        case .question: return state.event == "PreToolUse"
        // A restart, an exit or a crash is not a turn.
        case .idle, .off, .crashed: return false
        }
    }

    /// Decides the Enter for a typed line. Only Enter is ever retried; the text is never sent again.
    static func nextSubmit(_ submit: FloatResumeSubmit, state: FloatPaneState?, screen: String, now: Date) -> FloatResumeSubmitAction {
        if isSubmitted(submit, state: state) { return .finish }
        // Claude exited or crashed after the typing, or a dialog never went away: stop watching instead of
        // blocking this pane's other typing for good.
        if let state, FloatNudgeGate.writtenAfter(state.at, submit.typedAt), state.phase == .off || state.phase == .crashed {
            return .giveUp
        }
        if now.timeIntervalSince(submit.typedAt) >= resumeWindow { return .giveUp }
        // A dialog or question would take the Enter as its answer.
        guard !isDialogOnScreen(screen), let state, state.phase == .idle || state.phase == .done else { return .wait }
        guard let lastPressAt = submit.lastPressAt else {
            return now.timeIntervalSince(submit.typedAt) >= enterDelay ? .pressEnter : .wait
        }
        if now.timeIntervalSince(lastPressAt) < submitWindow { return .wait }
        return submit.presses < maxEnterPresses ? .pressEnter : .giveUp
    }
}

/// A line typed into a pane that still needs its Enter confirmed by a UserPromptSubmit hook.
struct FloatResumeSubmit: Equatable {
    let typedAt: Date
    var presses: Int
    var lastPressAt: Date?
}

enum FloatResumeSubmitAction: Equatable {
    case wait
    case pressEnter
    case finish
    case giveUp
}

/// One pane's pending follow-up after a switch.
struct FloatSwitchResumeWatch: Equatable {
    let startedAt: Date
    let reason: FloatSwitchReason
    let resumes: Bool
}

enum FloatSwitchResumeAction: Equatable {
    case wait
    case alertTrust
    case sendResume
    case expire
    case finish
}

extension Ghostty.SurfaceView {
    /// The visible screen text (viewport), cached by the surface for a short time.
    var floatVisibleText: String {
        cachedVisibleContents.get()
    }
}

/// Follows each pane after an account switch: alerts on a folder-trust dialog and types one resume line.
/// Main thread only. Events: switch_trust_required, switch_resume_sent, switch_resume_submitted,
/// switch_resume_unconfirmed, switch_resume_expired.
final class FloatSwitchResume {
    static let shared = FloatSwitchResume()

    static let tick: TimeInterval = 2

    private static let logger = Logger(subsystem: "do.float.term", category: "switch")

    private var watches: [String: FloatSwitchResumeWatch] = [:]
    /// Typed lines waiting for their Enter to be confirmed, by pane.
    private var submits: [String: FloatResumeSubmit] = [:]
    private var timer: Timer?

    #if DEBUG
    var automationLines: [String: String] { lines }
    var automationWatches: [String: FloatSwitchResumeWatch] { watches }
    var automationSubmits: [String: FloatResumeSubmit] { submits }
    func automationTick() { tick() }
    func automationAdvanceSubmit(paneID: String, now: Date) {
        guard let submit = submits[paneID] else { return }
        advanceSubmit(paneID, submit, now: now)
    }
    func automationStop() { timer?.invalidate(); timer = nil }
    #endif


    /// True while a typed line of this pane has not been submitted yet. Other typing waits for it.
    func isSubmitPending(paneID: String) -> Bool {
        submits[paneID] != nil
    }

    /// Types a line, then presses Enter in a later tick once the hook shows the input is ready.
    /// Retries Enter until a UserPromptSubmit confirms the submit; gives up after `maxEnterPresses`.
    func typeLine(_ text: String, paneID: String, pane: Ghostty.SurfaceView, now: Date = Date()) {
        guard FloatClientAdapters.readinessRefusal(for: pane.floatLaunch?.client) == nil else { return }
        FloatAccountSwitcher.typeText(text, to: pane)
        submits[paneID] = FloatResumeSubmit(typedAt: now, presses: 0, lastPressAt: nil)
        startTimer()
    }

    /// Called once a switch has started Claude. A newer switch replaces the old watch.
    /// A line to type instead of the resume text after this pane's next switch (spare fill).
    private var lines: [String: String] = [:]

    func setLine(_ text: String, for paneID: String) {
        guard FloatClientAdapters.readinessRefusal(for: FloatControllerTools.surface(paneID)?.floatLaunch?.client) == nil else { return }
        lines[paneID] = text
    }

    func clearLine(for paneID: String) {
        lines[paneID] = nil
    }

    func arm(paneID: String, reason: FloatSwitchReason, now: Date = Date()) {
        guard FloatClientAdapters.readinessRefusal(for: FloatControllerTools.surface(paneID)?.floatLaunch?.client) == nil else { return }
        watches[paneID] = FloatSwitchResumeWatch(startedAt: now, reason: reason,
                                                 resumes: FloatSwitchResumeRules.resumes(after: reason))
        submits[paneID] = nil
        startTimer()
    }

    private func startTimer() {
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in
                self?.tick()
            }
        }
    }

    private func tick() {
        let now = Date()
        for (paneID, watch) in Array(watches) {
            advance(paneID, watch, now: now)
        }
        for (paneID, submit) in Array(submits) {
            advanceSubmit(paneID, submit, now: now)
        }
        if watches.isEmpty, submits.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    private func advanceSubmit(_ paneID: String, _ submit: FloatResumeSubmit, now: Date) {
        // A switch that started meanwhile restarts Claude: the typed line no longer has a target.
        guard !FloatAccountSwitcher.isSwitchInFlight(paneID),
              let uuid = UUID(uuidString: paneID),
              let pane = (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: uuid) else {
            submits[paneID] = nil
            return
        }
        guard FloatClientAdapters.readinessRefusal(for: pane.floatLaunch?.client) == nil else { return }
        let state = FloatUsageMonitor.shared.states[paneID]
        switch FloatSwitchResumeRules.nextSubmit(submit, state: state, screen: pane.floatVisibleText, now: now) {
        case .wait:
            return
        case .finish:
            submits[paneID] = nil
            FloatEvents.record("switch_resume_submitted", paneID: paneID, fields: ["presses": submit.presses])
        case .giveUp:
            submits[paneID] = nil
            Self.logger.notice("typed line not submitted pane=\(paneID, privacy: .public) presses=\(submit.presses)")
            FloatEvents.record("switch_resume_unconfirmed", paneID: paneID, fields: ["presses": submit.presses])
        case .pressEnter:
            var next = submit
            next.presses += 1
            next.lastPressAt = now
            submits[paneID] = next
            FloatAccountSwitcher.pressEnter(to: pane)
        }
    }

    private func advance(_ paneID: String, _ watch: FloatSwitchResumeWatch, now: Date) {
        // A switch that started meanwhile owns the pane now; its own arm() replaces this watch.
        guard !FloatAccountSwitcher.isSwitchInFlight(paneID) else { return }
        // A line for this pane is still being submitted: the resume line waits its turn.
        guard submits[paneID] == nil else { return }
        guard let uuid = UUID(uuidString: paneID),
              let pane = (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: uuid) else {
            watches[paneID] = nil
            return
        }
        guard FloatClientAdapters.readinessRefusal(for: pane.floatLaunch?.client) == nil else { return }
        let action = FloatSwitchResumeRules.next(watch, screen: pane.floatVisibleText,
                                                 state: FloatUsageMonitor.shared.states[paneID], now: now)
        switch action {
        case .wait:
            return
        case .finish:
            watches[paneID] = nil
        case .expire:
            watches[paneID] = nil
            Self.logger.notice("switch resume expired pane=\(paneID, privacy: .public)")
            FloatEvents.record("switch_resume_expired", paneID: paneID, fields: ["reason": watch.reason.rawValue])
        case .alertTrust:
            watches[paneID] = nil
            Self.logger.notice("switch left a folder-trust dialog pane=\(paneID, privacy: .public)")
            FloatEvents.record("switch_trust_required", paneID: paneID, fields: ["reason": watch.reason.rawValue])
            FloatNotifier.shared.post(pane, title: "\(pane.title) 계정 전환 뒤 폴더 신뢰 확인이 필요해",
                                      body: "패널에서 폴더 신뢰 질문에 직접 답해줘. Floaterm은 아무것도 누르지 않았어.")
            FloatTelegramAlert.shared.send(kind: "trust_required", target: paneID, paneID: paneID,
                                           message: FloatTelegramAlertText.trustRequired(pane: FloatPaneNaming.name(for: pane)))
        case .sendResume:
            watches[paneID] = nil
            typeLine(lines.removeValue(forKey: paneID) ?? FloatSwitchResumeRules.resumeText, paneID: paneID, pane: pane, now: now)
            Self.logger.notice("switch resume typed pane=\(paneID, privacy: .public)")
            FloatEvents.record("switch_resume_sent", paneID: paneID, fields: ["reason": watch.reason.rawValue])
        }
    }
}
