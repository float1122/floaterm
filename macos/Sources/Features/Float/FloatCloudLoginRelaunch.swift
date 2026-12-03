import Foundation
import OSLog

/// What to do with one pane whose launch carried the stored token, once /login credentials exist.
enum FloatCloudLoginRelaunchRules {
    enum Action: Equatable {
        /// Restart the pane's session on the same account with the credential it should use now.
        case relaunch
        /// Busy now (turn, question, background work, unknown state): look again on a later tick.
        case wait
        /// Nothing to relaunch: no login, no token in the launch, or the Claude session has ended.
        case drop
    }

    /// `tokenPreferred`: the account's /login failed (FloatClaudeTokenPreference), so its panes stay on the token.
    static func decide(credentialsNowPresent: Bool, tokenInjected: Bool, phase: FloatPaneState.Phase?,
                       hasBackgroundWork: Bool = false, tokenPreferred: Bool = false) -> Action {
        guard credentialsNowPresent, tokenInjected, !tokenPreferred else { return .drop }
        return whenIdle(phase: phase, hasBackgroundWork: hasBackgroundWork)
    }

    /// Panes that go back onto /login once its credentials appear: every pane whose Claude runs on the
    /// stored token, the token fallback and pane_resume lines included.
    static func selectsForLogin(_ launch: FloatLaunch?) -> Bool {
        launch?.carriesToken == true
    }

    /// The other direction: a pane still on the /login of an account that was just marked token-preferred.
    /// It keeps rotating the shared refresh token, so it moves to the token at its next idle moment.
    /// The controller pane is never restarted automatically.
    static func decideTokenMove(tokenPreferred: Bool, carriesToken: Bool, phase: FloatPaneState.Phase?,
                                hasBackgroundWork: Bool = false, isController: Bool = false) -> Action {
        guard tokenPreferred, !carriesToken, !isController else { return .drop }
        return whenIdle(phase: phase, hasBackgroundWork: hasBackgroundWork)
    }

    /// Same idle rule for both directions: only a finished or idle turn without background work.
    private static func whenIdle(phase: FloatPaneState.Phase?, hasBackgroundWork: Bool) -> Action {
        guard let phase else { return .wait }
        switch phase {
        case .off, .crashed:
            return .drop
        case .done, .idle:
            return hasBackgroundWork ? .wait : .relaunch
        case .running, .question, .stopFailed:
            return .wait
        }
    }

    /// Refusals (busy switch, running turn, subagents) that keep a pane pending before it is given up.
    static let maxAttempts = 5

    static func giveUp(attempts: Int) -> Bool {
        attempts >= maxAttempts
    }
}

/// Relaunches the panes of an account onto the credential it should use now, each at an idle moment.
/// - Onto /login once its credentials appear: a pane launched with the stored token keeps it until it
///   restarts, and the token ranks above /login, so cloud calls keep failing with 401 oauth_scope_insufficient.
/// - Onto the token once the account is marked token-preferred: its other /login panes keep rotating
///   the shared refresh token, which is what makes the /login fail again.
/// Main thread only. Events: cloud_login_relaunch, auth_token_move.
final class FloatCloudLoginRelaunch {
    static let shared = FloatCloudLoginRelaunch()

    private static let logger = Logger(subsystem: "do.float.term", category: "switch")
    /// How often the waiting panes are looked at again.
    static let tick: TimeInterval = 2

    private enum Direction {
        case toLogin
        case toToken
    }

    private struct Pending {
        let profile: FloatProfile
        let direction: Direction
    }

    /// Panes still waiting for an idle moment (or for a switch in flight to end), by pane ID.
    #if DEBUG
    private var pending: [String: Pending] = [:] {
        didSet { automationPendingChanged?(Set(pending.keys)) }
    }
    var automationPendingChanged: ((Set<String>) -> Void)?
    #else
    private var pending: [String: Pending] = [:]
    #endif

    /// Relaunch attempts that were refused, by pane ID. Reset when the pane is finished with.
    private var refusals: [String: Int] = [:]
    private var timer: Timer?

    #if DEBUG
    var automationPending: Set<String> { Set(pending.keys) }
    var automationRefusals: [String: Int] { refusals }
    func automationDecision(paneID: String, profile: FloatProfile) -> FloatCloudLoginRelaunchRules.Action {
        decision(paneID: paneID, entry: Pending(profile: profile, direction: .toLogin), now: Date())
    }
    func automationRefused(paneID: String, profile: FloatProfile) {
        refused(paneID: paneID, entry: Pending(profile: profile, direction: .toLogin), reason: "fixture", now: Date())
    }
    func automationStop() { timer?.invalidate(); timer = nil }
    #endif


    /// Called when /login credentials are seen for an account. Relaunches its token-carrying panes
    /// now when they are idle, otherwise as soon as they are.
    func start(for profile: FloatProfile, now: Date = Date()) {
        // A failing /login is not worth moving onto; the token stays until a fresh login clears the mark.
        guard !FloatClaudeTokenPreference.shared.isPreferred(profile.id) else { return }
        for entry in FloatControllerTools.allPanes() {
            let launch = entry.pane.floatLaunch
            guard FloatClientAdapters.readinessRefusal(for: launch?.client) == nil else { continue }
            guard FloatCloudLoginRelaunchRules.selectsForLogin(launch),
                  FloatProfileStore.shared.profile(id: launch?.profileID).id == profile.id else { continue }
            pending[entry.pane.id.uuidString] = Pending(profile: profile, direction: .toLogin)
            refusals[entry.pane.id.uuidString] = nil
        }
        process(now: now)
        schedule()
    }

    /// Called when an account is marked token-preferred. Moves its other panes that still run on the
    /// /login (all but `except`, the pane whose own fallback is already under way) onto the token.
    func startTokenMove(for profile: FloatProfile, except: String, now: Date = Date()) {
        for entry in FloatControllerTools.allPanes() {
            guard FloatClientAdapters.readinessRefusal(for: entry.pane.floatLaunch?.client) == nil else { continue }
            let paneID = entry.pane.id.uuidString
            guard paneID != except, entry.pane.floatLaunch?.carriesToken != true,
                  accountProfileID(paneID: paneID, launch: entry.pane.floatLaunch) == profile.id else { continue }
            // The controller pane is left on its /login; its own 401 still gets the per-pane fallback.
            if FloatController.isController(paneID) {
                FloatEvents.record("auth_token_move_skipped", paneID: paneID, profile: profile, fields: ["reason": "controller"])
                continue
            }
            pending[paneID] = Pending(profile: profile, direction: .toToken)
            refusals[paneID] = nil
        }
        process(now: now)
        schedule()
    }

    /// The pane's live account first, then the account its launch recorded.
    private func accountProfileID(paneID: String, launch: FloatLaunch?) -> String? {
        let store = FloatProfileStore.shared
        if let status = FloatUsageMonitor.shared.byPane[paneID] {
            return store.profile(configDirectory: status.configDirectory).id
        }
        guard let launch else { return nil }
        return store.profile(id: launch.profileID).id
    }

    private func schedule() {
        guard timer == nil, !pending.isEmpty else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in
            self?.process(now: Date())
        }
    }

    private func process(now: Date) {
        for (paneID, entry) in Array(pending) {
            switch decision(paneID: paneID, entry: entry, now: now) {
            case .wait:
                continue
            case .drop:
                pending[paneID] = nil
                refusals[paneID] = nil
            case .relaunch:
                pending[paneID] = nil
                relaunch(paneID: paneID, entry: entry, now: now)
            }
        }
        if pending.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    private func decision(paneID: String, entry: Pending, now: Date) -> FloatCloudLoginRelaunchRules.Action {
        guard FloatClientAdapters.readinessRefusal(for: FloatControllerTools.surface(paneID)?.floatLaunch?.client) == nil else { return .drop }
        let monitor = FloatUsageMonitor.shared
        let profile = entry.profile
        // Without a live status and a session ID there is no session to resume, so nothing is restarted.
        guard let pane = FloatControllerTools.surface(paneID),
              monitor.byPane[paneID]?.sessionID != nil else { return .drop }
        // A switch or a typed line already owns this pane: its outcome decides what comes next.
        guard !FloatAccountSwitcher.isSwitchInFlight(paneID), !FloatSwitchResume.shared.isSubmitPending(paneID: paneID) else {
            return .wait
        }
        let phase = monitor.states[paneID]?.phase
        // Background work is checked only for an idle pane: a busy one waits anyway, and the check scans processes.
        let idle = phase == .done || phase == .idle
        let hasBackgroundWork = idle && (monitor.runningSubagents(paneID: paneID, now: now) > 0
            || FloatBackgroundWork.paneHasBackgroundShells(paneID: paneID))
        let preferred = FloatClaudeTokenPreference.shared.isPreferred(profile.id)
        switch entry.direction {
        case .toLogin:
            return FloatCloudLoginRelaunchRules.decide(
                credentialsNowPresent: FloatClaudeLoginCache.shared.hasLogin(profile, now: now),
                tokenInjected: FloatCloudLoginRelaunchRules.selectsForLogin(pane.floatLaunch),
                phase: phase,
                hasBackgroundWork: hasBackgroundWork,
                tokenPreferred: preferred)
        case .toToken:
            // The pane may have moved to another account meanwhile (auth or limit switch).
            guard accountProfileID(paneID: paneID, launch: pane.floatLaunch) == profile.id else { return .drop }
            return FloatCloudLoginRelaunchRules.decideTokenMove(
                tokenPreferred: preferred,
                carriesToken: pane.floatLaunch?.carriesToken == true,
                phase: phase,
                hasBackgroundWork: hasBackgroundWork,
                isController: FloatController.isController(paneID))
        }
    }

    private func relaunch(paneID: String, entry: Pending, now: Date) {
        guard let pane = FloatControllerTools.surface(paneID) else { return }
        // Re-check the input gate right before typing: the state may have moved since the decision.
        if let reason = FloatControllerTools.liveNudgeRefusal(paneID: paneID) {
            return refused(paneID: paneID, entry: entry, reason: reason, now: now)
        }
        // The switch line picks the credential itself (FloatClaudeLoginPolicy.launchTokenFile).
        let reason: FloatSwitchReason = entry.direction == .toLogin ? .cloudLogin : .tokenMove
        // A failure after the switch was accepted comes back here and counts as one refusal.
        let retry: (String) -> Void = { [weak self] code in
            self?.refused(paneID: paneID, entry: entry, reason: code, now: Date())
            self?.schedule()
        }
        switch FloatAccountSwitcher.switchPane(pane, to: entry.profile, reason: reason, onSilentFailure: retry) {
        case .accepted:
            // The count stays: a failure after acceptance comes back through `retry` and must stay bounded.
            let type = entry.direction == .toLogin ? "cloud_login_relaunch" : "auth_token_move"
            FloatEvents.record(type, paneID: paneID, profile: entry.profile, now: now)
        case .refused(let reason), .deferred(let reason):
            refused(paneID: paneID, entry: entry, reason: reason, now: now)
        }
    }

    /// Keeps the pane pending for a later tick, up to `maxAttempts`. Silent: no popup, no switch_failed.
    private func refused(paneID: String, entry: Pending, reason: String, now: Date) {
        guard FloatClientAdapters.readinessRefusal(for: FloatControllerTools.surface(paneID)?.floatLaunch?.client) == nil else { return }
        let attempts = (refusals[paneID] ?? 0) + 1
        Self.logger.notice("cloud login relaunch refused pane=\(paneID, privacy: .public) attempt=\(attempts) reason=\(reason, privacy: .public)")
        if FloatCloudLoginRelaunchRules.giveUp(attempts: attempts) {
            refusals[paneID] = nil
            let type = entry.direction == .toLogin ? "cloud_login_relaunch_gave_up" : "auth_token_move_gave_up"
            FloatEvents.record(type, paneID: paneID, profile: entry.profile, fields: ["attempts": attempts], now: now)
            return
        }
        refusals[paneID] = attempts
        pending[paneID] = entry
    }
}
