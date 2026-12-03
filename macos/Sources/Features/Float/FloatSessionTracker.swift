import AppKit
import Combine

/// A pane whose account is being switched. Until Claude reports the new
/// profile (or the timeout passes), statuses from the old login are ignored.
struct FloatPendingSwitch: Equatable {
    let profileID: String
    let startedAt: Date
}

/// Remembers the Claude session running in each pane so a crash, restart or
/// self-update brings it back with `claude --resume <id>` on the same login —
/// also for sessions started by hand, not only from presets.
/// Main thread only.
final class FloatSessionTracker {
    static let shared = FloatSessionTracker()

    static let switchTimeout: TimeInterval = 60
    /// After a FloatTerm switch, login changes in that pane still count as FloatTerm's
    /// (the switch may finish after its pending entry timed out).
    static let floatDrivenGrace: TimeInterval = 15 * 60

    private var cancellable: AnyCancellable?
    private var pendingSwitches: [String: FloatPendingSwitch] = [:]
    private var lastFloatSwitch: [String: Date] = [:]
    /// Panes whose last sync was refused as a duplicate; rerun after each Claude watch scan.
    private var refusedPanes: Set<String> = []

    func start() {
        let monitor = FloatUsageMonitor.shared
        cancellable = monitor.$byPane.combineLatest(monitor.$states)
            .receive(on: RunLoop.main)
            .sink { [weak self] statuses, states in self?.sync(statuses, states) }
    }

    /// Called by the account switcher before it exits Claude in `paneID`.
    func beginSwitch(paneID: String, profileID: String) {
        let now = Date()
        pendingSwitches[paneID] = FloatPendingSwitch(profileID: profileID, startedAt: now)
        lastFloatSwitch[paneID] = now
    }

    /// Called after each Claude watch scan: a refusal that rested on a stale "live" other pane may lift now.
    func resyncRefused() {
        guard !refusedPanes.isEmpty else { return }
        let monitor = FloatUsageMonitor.shared
        sync(monitor.byPane, monitor.states)
    }

    private func sync(_ statuses: [String: FloatClaudeStatus], _ states: [String: FloatPaneState]) {
        guard let delegate = NSApp.delegate as? AppDelegate else { return }
        let profiles = FloatProfileStore.shared
        let sessionByPane = FloatSessionDuplicateRules.sessionsByPane(statuses.compactMapValues { $0.sessionID })
        let livePanes = FloatSessionDuplicates.livePanes(states: states)
        var refusals: [(paneID: String, otherPaneID: String, sessionID: String)] = []
        defer {
            refusedPanes = Set(refusals.map(\.paneID))
            FloatSessionDuplicates.noteRefusals(refusals)
        }
        for (paneID, status) in statuses {
            guard let uuid = UUID(uuidString: paneID),
                  let pane = delegate.findSurface(forUUID: uuid) else { continue }
            let profile = profiles.profile(configDirectory: status.configDirectory)
            if Self.isAwaitingSwitch(pendingSwitches[paneID], observedProfileID: profile.id, now: Date()) {
                continue
            }
            // A session another live pane already runs is never adopted: launch, profile and home stay as they were.
            // An ended session is still let through below, which only drops it from this pane's restart command.
            if states[paneID]?.phase != .off, let sid = FloatPaneResume.sessionID(status.sessionID),
               let other = Self.duplicateOwner(
                   sessionID: sid, paneID: paneID,
                   launchSession: pane.floatLaunch.flatMap { FloatLayoutRules.resumeSessionID(in: $0.command) },
                   sessionByPane: sessionByPane, livePanes: livePanes) {
                refusals.append((paneID: paneID, otherPaneID: other, sessionID: sid))
                continue
            }
            let now = Date()
            let floatDriven = Self.isFloatDriven(pending: pendingSwitches[paneID], lastSwitchAt: lastFloatSwitch[paneID], now: now)
            pendingSwitches[paneID] = nil
            let ended = states[paneID]?.phase == .off
            var next = Self.launch(
                current: pane.floatLaunch,
                sessionID: status.sessionID,
                ended: ended,
                profile: profile)
            if Self.adopts(previousID: pane.floatLaunch?.profileID, observedID: profile.id,
                           sessionID: status.sessionID, ended: ended),
               let previousID = pane.floatLaunch?.profileID, next != nil {
                let home = Self.adoptedHome(current: pane.floatLaunch?.homeProfileID, previous: previousID,
                                            observed: profile.id, floatDriven: floatDriven)
                next?.homeProfileID = home
                FloatEvents.record("profile_adopted", paneID: paneID, profile: profile, fields: [
                    "from": previousID, "to": profile.id, "home": home ?? NSNull(), "floatDriven": floatDriven,
                ], now: now)
            }
            guard next != pane.floatLaunch else { continue }
            pane.floatLaunch = next
            FloatPaneOpenPresetLink.follow(paneID: paneID, launch: next)
            // Persist now rather than at quit, so a crash keeps it too.
            pane.window?.invalidateRestorableState()
            FloatLayoutStore.shared.scheduleSave()
        }
    }

    /// Pure rule, unit-tested: skip a pane's status while its account switch is
    /// pending, until the status shows the target profile or the timeout passes.
    static func isAwaitingSwitch(_ pending: FloatPendingSwitch?, observedProfileID: String, now: Date) -> Bool {
        guard let pending else { return false }
        if now.timeIntervalSince(pending.startedAt) > switchTimeout { return false }
        return observedProfileID != pending.profileID
    }

    /// Pure rule, unit-tested: did FloatTerm itself move this pane's login?
    /// True while a switch is pending or within `floatDrivenGrace` of one.
    static func isFloatDriven(pending: FloatPendingSwitch?, lastSwitchAt: Date?, now: Date) -> Bool {
        if pending != nil { return true }
        guard let lastSwitchAt else { return false }
        return now.timeIntervalSince(lastSwitchAt) < floatDrivenGrace
    }

    /// Pure rule, unit-tested: does this status move the pane to the observed login?
    /// Only a live session carries its login over. An ended one (phase off, its last status
    /// still naming a session) keeps the pane's profile: `launch` leaves it unchanged, so
    /// adopting it would log the same adoption on every status update without end.
    static func adopts(previousID: String?, observedID: String, sessionID: String?, ended: Bool) -> Bool {
        guard !ended, !(sessionID ?? "").isEmpty, let previousID else { return false }
        return previousID != observedID
    }

    /// Pure rule, unit-tested: the pane's home login after Claude is seen under `observed`.
    /// Home moves only when the owner started Claude under another login by hand, outside
    /// any FloatTerm switch (`floatDriven` false). A FloatTerm switch never rewrites home:
    /// the pane keeps the login it started with. Older saves without a
    /// home keep `previous` as home so the rule never moves it by accident.
    static func adoptedHome(current: String?, previous: String, observed: String, floatDriven: Bool) -> String? {
        guard observed != previous else { return current }
        if floatDriven { return current ?? previous }
        return observed
    }

    /// Pure rule, unit-tested: the other live pane that already runs `sessionID`, or nil when this pane may adopt it.
    /// A pane whose own launch already resumes the session (its original owner) is never refused, the same
    /// newcomer rule the Claude watch uses (FloatSessionDuplicateRules.newcomer).
    static func duplicateOwner(sessionID: String, paneID: String, launchSession: String?,
                               sessionByPane: [String: String], livePanes: Set<String>) -> String? {
        if FloatPaneResume.sessionID(launchSession) == sessionID { return nil }
        return FloatSessionDuplicateRules.otherPane(running: sessionID, paneID: paneID,
                                                    sessionByPane: sessionByPane, livePanes: livePanes)
    }

    /// Pure rule, unit-tested: what a pane should re-run on restore.
    static func launch(current: FloatLaunch?, sessionID: String?, ended: Bool, profile: FloatProfile) -> FloatLaunch? {
        if FloatClientAdapters.isNonClaude(current?.client) { return current }
        // Always explicit: a built-in login is "default", never nil (nil follows the designated login).
        let profileID = profile.id
        if ended {
            // Claude was quit on purpose: keep its preset flags, drop the session.
            guard let current, FloatClaudeCommand.isClaude(current.command) else { return current }
            let rest = FloatClaudeCommand.removingSession(current.command)
            // A bare `claude` that was never a preset means "plain shell" again.
            let command = rest == "claude" && current.presetName.isEmpty ? "" : rest
            return FloatLaunch(presetName: current.presetName, command: command, profileID: current.profileID, homeProfileID: current.homeProfileID)
        }
        guard let sessionID, !sessionID.isEmpty else { return current }
        return FloatLaunch(
            presetName: current?.presetName ?? "",
            command: FloatClaudeCommand.resuming(sessionID, from: current?.command),
            profileID: profileID,
            homeProfileID: current?.homeProfileID,
            tokenInjected: current?.tokenInjected,
            tokenCarried: current?.tokenCarried)
    }
}
