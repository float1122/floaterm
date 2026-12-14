import AppKit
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

/// Which Claude session a pane is really running, proven from kernel facts only (audit 12/11 H1).
///
/// Proof chosen: the argv of the pane's live top-level Claude, read through KERN_PROCARGS2
/// (FloatProcessTable), where that Claude is a trusted Claude binary rooted in the pane's recorded
/// shell (FloatPeerAuth.paneTopClaudes, the same identity as FloatPeerAuth.liveClaudeStartMicros).
/// Every app path that brings a known session back into a pane (layout/window restore, preset
/// launch, sessions_restore_all, pane_resume) types `claude --resume <id>` into the pane's shell, so
/// after a relaunch the controller's Claude carries its session on its own command line.
/// Rejected alternatives: the status files `usage/<pane>.json` and the saved layout are plain files
/// any process of the user can write; the in-memory restore record (FloatRestoredSessions) is built
/// from that saved layout, so it adds nothing a forger can't also write; Claude does not keep its
/// transcript open, so there is no fd to read.
/// Limits: a Claude started without a session on its command line (plain `claude`, `--continue`,
/// or one whose session changed later, e.g. after /clear) has no proof; the owner is asked then.
enum FloatClaudeSessionProof {
    /// Session flags: each takes a session UUID.
    static let sessionFlags: Set<String> = ["--resume", "-r", "--session-id"]
    /// Flags without a value that the app types (FloatPaneOpenCommand, FloatResumeNudgeRules).
    static let bareFlags: Set<String> = ["--continue", "-c"]
    /// Flags with a value that the app types (FloatPaneOpenCommand.validate).
    static let valueFlags: Set<String> = ["--model", "--permission-mode"]

    /// Whether `value` is one the app types for the value flag `flag`.
    static func isAppValue(_ value: String, for flag: String) -> Bool {
        switch flag {
        case "--model": return !value.isEmpty && value.unicodeScalars.allSatisfy(isModelScalar)
        case "--permission-mode": return FloatPaneOpenCommand.permissionModes.contains(value)
        default: return false
        }
    }

    /// The session one Claude command line names: `--resume <id>`, `-r <id>`, `--session-id <id>`
    /// or their `=` forms. argv[0] is the program. nil when none is named, two different ones are,
    /// or the line carries anything the app does not type itself (audit 12/11 D-M1): only the session
    /// flags, `--continue`/`-c`, `--model <alnum.->` and `--permission-mode <default|acceptEdits|plan>`
    /// pass. Any other flag (`--settings`, `--mcp-config`, `--plugin-dir`, `--append-system-prompt`,
    /// `--dangerously-skip-permissions`, `--fork-session`, unknown ones), a positional prompt, "--" or a
    /// malformed value gives no proof (fail closed): a forged launch command cannot load extra
    /// settings, hooks or MCP servers into a pane that then proves the controller session.
    static func sessionID(argv: [String]) -> String? {
        var found: Set<String> = []
        var index = 1
        while index < argv.count {
            let word = argv[index]
            let name: String, inline: String?
            if word.hasPrefix("-"), let equals = word.firstIndex(of: "=") {
                name = String(word[..<equals])
                inline = String(word[word.index(after: equals)...])
            } else {
                name = word
                inline = nil
            }
            if bareFlags.contains(name), inline == nil {
                index += 1
                continue
            }
            let isSession = sessionFlags.contains(name)
            guard isSession || valueFlags.contains(name) else { return nil }
            let value: String
            if let inline {
                value = inline
            } else {
                guard index + 1 < argv.count else { return nil }
                value = argv[index + 1]
                index += 1
            }
            if isSession {
                guard let id = FloatPaneResume.sessionID(value) else { return nil }
                found.insert(id)
            } else if !isAppValue(value, for: name) {
                return nil
            }
            index += 1
        }
        return found.count == 1 ? found.first : nil
    }

    /// ASCII letters, digits, '-' and '.' (the pane_open rule for `--model`).
    private static func isModelScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9", "-", ".": true
        default: false
        }
    }

    /// The session the pane's single top-level, pane-rooted, trusted Claude runs; nil = no proof.
    static func provenSession(paneID: String, root: FloatPaneRoot?, trusted: [String],
                              in candidates: [FloatProcessCandidate]) -> String? {
        guard let root else { return nil }
        let tops = FloatPeerAuth.paneTopClaudes(paneID: paneID, root: root, trusted: trusted, in: candidates)
        guard tops.count == 1, let claude = tops.first else { return nil }
        return sessionID(argv: claude.args.argv)
    }

    /// Live proof reader for one status publish: the process table is read once, lazily, on the
    /// first pane that needs a proof, and shared by later calls of the same closure. Main thread.
    static func liveProof() -> (String) -> String? {
        var candidates: [FloatProcessCandidate]?
        var trusted: [String]?
        return { paneID in
            let table = candidates ?? FloatControllerTools.clientCandidates()
            candidates = table
            let paths = trusted ?? FloatPeerAuth.trustedClaudeExecutables()
            trusted = paths
            return provenSession(paneID: paneID, root: FloatPaneRoots.shared.root(for: paneID),
                                 trusted: paths, in: table)
        }
    }
}

/// Per-launch decisions for keeping the controller on its session (audit 12/11 H1). Pure value type;
/// the app keeps one in FloatUpdateResume. A status file is only a hint of where to look: designating,
/// storing a session and the ambiguity rule count argv proofs (FloatClaudeSessionProof) only.
/// Unproven claims go to the owner, at most one sheet at a time and `maxAsks` per launch.
struct FloatControllerRestoreLedger {
    enum Decision: Equatable {
        case none
        case designate(pane: String)
        /// No process proof: ask the owner (in app, Touch ID). `reason` is "no_proof" or "mismatch".
        case askOwner(pane: String, reason: String)
        /// Unproven, but no owner sheet: one is already open, the per-launch cap is used up, or several
        /// panes claim the session ("several_claims", a forger could pick the pane). Record the event only.
        case unproven(panes: [String], reason: String)
        /// More than one pane proved the stored session within this launch: never designate.
        case refuseAmbiguous(panes: [String])
        /// The controller pane is open and another pane proves the same session: event only, no change.
        case conflict(panes: [String])
    }

    enum SessionUpdate: Equatable {
        case none
        case store(String)
        case askOwner(session: String, reason: String)
        /// Unproven, no sheet (one open, or the cap is used up): event only.
        case unproven(session: String, reason: String)
    }

    /// How long one pane's process proof is reused before the process table is read again.
    static let proofTTL: TimeInterval = 5
    /// Owner sheets per launch for the controller restore (re-designation and session updates together).
    static let maxAsks = 3

    /// Stored session → panes whose live Claude proved it this launch (uppercase).
    private var proven: [String: Set<String>] = [:]
    private var refused: Set<String> = []
    private var asked: Set<String> = []
    private var conflicts: Set<String> = []
    /// Pane → (proven session, read at). Keyed by pane only: the proof is the pane's own session,
    /// whatever session the status claims, so a status rotating IDs cannot force a fresh scan each time.
    private var proofCache: [String: (session: String?, at: Date)] = [:]
    private(set) var asksUsed = 0
    private(set) var sheetOpen = false

    static func unprovenReason(_ proven: String?) -> String {
        proven == nil ? "no_proof" : "mismatch"
    }

    func isRefused(session: String?) -> Bool {
        FloatPaneResume.sessionID(session).map { refused.contains($0) } ?? false
    }

    /// The owner sheet that `askOwner` opened is closed (any answer).
    mutating func askFinished() {
        sheetOpen = false
    }

    private mutating func proofOf(_ pane: String, now: Date, _ proof: (String) -> String?) -> String? {
        if let cached = proofCache[pane] {
            let age = now.timeIntervalSince(cached.at)
            if age >= 0, age < Self.proofTTL { return cached.session }
        }
        let value = proof(pane)
        proofCache[pane] = (value, now)
        return value
    }

    /// nil: already handled for this key. true: open a sheet now. false: event only.
    private mutating func claimAsk(_ key: String) -> Bool? {
        guard asked.insert(key).inserted else { return nil }
        guard !sheetOpen, asksUsed < Self.maxAsks else { return false }
        sheetOpen = true
        asksUsed += 1
        return true
    }

    /// Every status publish. With the stored controller pane closed: the pane to re-designate.
    /// With it open: watches for a second pane proving the controller's session (conflict).
    /// `proof` returns the process-proven session of an (uppercase) pane, nil when unproven; it is
    /// called only for panes whose status names the stored session, never for one already asked about.
    mutating func decide(storedSessionID: String?, currentPaneID: String?, openPaneIDs: Set<String>,
                         sessionByPane: [String: String], now: Date = Date(),
                         proof: (String) -> String?) -> Decision {
        guard let stored = FloatPaneResume.sessionID(storedSessionID) else { return .none }
        let open = Set(openPaneIDs.map { $0.uppercased() })
        let current = currentPaneID?.uppercased()
        let currentOpen = current.map { open.contains($0) } ?? false
        if !currentOpen, refused.contains(stored) { return .none }
        let hinted = sessionByPane.compactMap { pane, raw -> String? in
            let key = pane.uppercased()
            return key != current && open.contains(key) && FloatPaneResume.sessionID(raw) == stored ? key : nil
        }.sorted()
        var provenNow: [String] = []
        var unprovenNow: [(pane: String, proven: String?)] = []
        for pane in hinted where !asked.contains(Self.designateKey(pane, stored)) {
            let session = proofOf(pane, now: now, proof)
            if session == stored { provenNow.append(pane) } else { unprovenNow.append((pane, session)) }
        }
        if let current, currentOpen {
            guard !provenNow.isEmpty, proofOf(current, now: now, proof) == stored else { return .none }
            let panes = ([current] + provenNow).sorted()
            proven[stored, default: []].formUnion(panes)
            guard conflicts.insert(panes.joined(separator: ",")).inserted else { return .none }
            return .conflict(panes: panes)
        }
        let seen = proven[stored, default: []].union(provenNow)
        proven[stored] = seen
        if seen.count > 1 {
            refused.insert(stored)
            return .refuseAmbiguous(panes: seen.sorted())
        }
        if let pane = provenNow.first { return .designate(pane: pane) }
        if unprovenNow.count > 1 {
            let fresh = unprovenNow.map(\.pane).filter { asked.insert(Self.designateKey($0, stored)).inserted }
            return fresh.isEmpty ? .none : .unproven(panes: fresh, reason: "several_claims")
        }
        guard let only = unprovenNow.first else { return .none }
        let reason = Self.unprovenReason(only.proven)
        switch claimAsk(Self.designateKey(only.pane, stored)) {
        case nil: return .none
        case true?: return .askOwner(pane: only.pane, reason: reason)
        case false?: return .unproven(panes: [only.pane], reason: reason)
        }
    }

    /// While the controller pane is open and its status names another session than the stored one.
    mutating func sessionUpdate(controllerPaneID: String, statusSession: String?, storedSession: String?,
                                now: Date = Date(), proof: (String) -> String?) -> SessionUpdate {
        guard let status = FloatPaneResume.sessionID(statusSession),
              status != FloatPaneResume.sessionID(storedSession) else { return .none }
        let pane = controllerPaneID.uppercased()
        let key = "session|\(pane)|\(status)"
        guard !asked.contains(key) else { return .none }
        let session = proofOf(pane, now: now, proof)
        if session == status { return .store(status) }
        let reason = Self.unprovenReason(session)
        switch claimAsk(key) {
        case nil: return .none
        case true?: return .askOwner(session: status, reason: reason)
        case false?: return .unproven(session: status, reason: reason)
        }
    }

    private static func designateKey(_ pane: String, _ session: String) -> String {
        "designate|\(pane)|\(session)"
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
    /// Matches, refusals and owner questions of the controller restore for this launch.
    private var restoreLedger = FloatControllerRestoreLedger()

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
    /// The status files are only hints (any local process can write them): storing a session and
    /// re-designating both need the pane's live Claude to prove the session (FloatClaudeSessionProof),
    /// or the owner's yes in the app with Touch ID.
    private func syncController(_ statuses: [String: FloatClaudeStatus]) {
        let open = Set(FloatControllerTools.allPanes().map { $0.pane.id.uuidString.uppercased() })
        let sessionByPane = statuses.reduce(into: [String: String]()) { result, entry in
            guard let session = FloatPaneResume.sessionID(entry.value.sessionID) else { return }
            result[entry.key.uppercased()] = session
        }
        let controller = FloatController.paneID?.uppercased()
        // One lazy process-table read per publish, shared by every proof below.
        let proof = FloatClaudeSessionProof.liveProof()
        if let controller, open.contains(controller) {
            syncControllerSession(controller: controller, statusSession: sessionByPane[controller], proof: proof)
        }
        let stored = FloatController.sessionID
        let decision = restoreLedger.decide(storedSessionID: stored, currentPaneID: controller,
                                            openPaneIDs: open, sessionByPane: sessionByPane, proof: proof)
        switch decision {
        case .none:
            return
        case .designate(let pane):
            FloatController.designate(paneID: pane, sessionID: stored)
            FloatEvents.record("controller_restored", paneID: pane, fields: ["proof": "argv"])
            Self.logger.notice("controller designation restored after relaunch (process proof)")
        case .refuseAmbiguous(let panes):
            FloatEvents.record("controller_restore_refused", paneID: "",
                               fields: ["reason": "ambiguous", "panes": panes.count])
            Self.logger.error("controller restore refused: several panes proved the controller session")
        case .conflict(let panes):
            FloatEvents.record("controller_restore_conflict", paneID: controller ?? "",
                               fields: ["panes": panes.count])
            Self.logger.error("another pane proves the controller session; designation left unchanged")
        case .unproven(let panes, let reason):
            for pane in panes {
                FloatEvents.record("controller_restore_unproven", paneID: pane,
                                   fields: ["reason": reason, "kind": "redesignate", "asked": false])
            }
        case .askOwner(let pane, let reason):
            FloatEvents.record("controller_restore_unproven", paneID: pane,
                               fields: ["reason": reason, "kind": "redesignate", "asked": true])
            Self.logger.error("controller restore unproven; asking the owner")
            FloatControllerOwnerAsk.ask(.redesignate(pane: pane, session: stored)) { [weak self] yes in
                self?.restoreLedger.askFinished()
                FloatEvents.record("controller_restore_owner", paneID: pane,
                                   fields: ["kind": "redesignate", "granted": yes])
                guard yes, let self, !self.restoreLedger.isRefused(session: stored),
                      FloatController.sessionID == stored,
                      FloatControllerTools.surface(pane) != nil,
                      !(FloatController.paneID.map { FloatControllerTools.surface($0) != nil } ?? false)
                else { return }
                FloatController.designate(paneID: pane, sessionID: stored)
                FloatEvents.record("controller_restored", paneID: pane, fields: ["proof": "owner"])
            }
        }
    }

    private func syncControllerSession(controller: String, statusSession: String?, proof: (String) -> String?) {
        let update = restoreLedger.sessionUpdate(controllerPaneID: controller, statusSession: statusSession,
                                                 storedSession: FloatController.sessionID, proof: proof)
        switch update {
        case .none:
            return
        case .store(let session):
            FloatController.storeSessionID(session)
        case .unproven(_, let reason):
            FloatEvents.record("controller_restore_unproven", paneID: controller,
                               fields: ["reason": reason, "kind": "session_update", "asked": false])
        case .askOwner(let session, let reason):
            FloatEvents.record("controller_restore_unproven", paneID: controller,
                               fields: ["reason": reason, "kind": "session_update", "asked": true])
            FloatControllerOwnerAsk.ask(.storeSession(pane: controller, session: session)) { [weak self] yes in
                self?.restoreLedger.askFinished()
                FloatEvents.record("controller_restore_owner", paneID: controller,
                                   fields: ["kind": "session_update", "granted": yes])
                guard yes, FloatController.isController(controller) else { return }
                FloatController.storeSessionID(session)
            }
        }
    }
}

/// The owner question behind the controller restore (H1) and the unstamped-designation adoption (M1).
/// Thin UI side: an in-app sheet whose default is Deny, and a yes counts only after Touch ID or the
/// Mac password (FloatOwnerPresenceGate). The unit-test host never shows UI and always answers no.
enum FloatControllerOwnerAsk {
    enum Request: Equatable {
        case redesignate(pane: String, session: String?)
        case storeSession(pane: String, session: String)
        case adopt(pane: String?, session: String?)
        /// One page of presets.json entries whose MAC did not verify, one line each (FloatPresetStore.adoptionSheet).
        /// `refused`: presets never put on a page (hidden characters or a too-long value), only counted.
        case adoptPresets(lines: [String], refused: Int)
    }

    /// Pure: whether the sheet for `request` offers Allow. A preset page does when it lists any preset
    /// (Allow signs exactly those lines); a page with only refused presets is OK-only.
    static func offersAllow(_ request: Request) -> Bool {
        if case .adoptPresets(let lines, _) = request { return !lines.isEmpty }
        return true
    }

    /// Injectable for tests; the app uses `liveAsk`. Main thread.
    static var ask: (Request, @escaping (Bool) -> Void) -> Void = { liveAsk($0, done: $1) }

    static let buttons = [
        FloatSafeAlert.Button(title: "거절 / Deny", keyEquivalent: "\u{1b}"),
        FloatSafeAlert.Button(title: "허용 / Allow", keyEquivalent: ""),
    ]

    // Controller asks without a parent window keep their turn through the presence check and completion.
    private static var modalRequests: [() -> Void] = []
    private static var showingModal = false

    static func liveAsk(_ request: Request, modal: FloatSafeAlert.Modal? = nil, done: @escaping (Bool) -> Void) {
        guard modal != nil || !FloatTerm.isUnitTestHost else { return done(false) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        let (title, body, pane) = texts(request)
        alert.messageText = title
        alert.informativeText = body
        let canAllow = offersAllow(request)
        FloatSafeAlert.add(canAllow ? buttons : [FloatSafeAlert.Button(title: "확인 / OK", keyEquivalent: "\u{1b}")],
                           to: alert)
        if modal == nil, let window = sheetWindow(pane: pane) {
            alert.beginSheetModal(for: window) { answer(request, response: $0, done: done) }
            FloatSafeAlert.arm(alert)
        } else {
            modalRequests.append {
                (modal ?? .init()).runLater(alert) { response in
                    answer(request, response: response) { allowed in
                        done(allowed)
                        showingModal = false
                        showNextModal()
                    }
                }
            }
            showNextModal()
        }
    }

    private static func sheetWindow(pane: String?) -> NSWindow? {
        let window = pane.flatMap { FloatControllerTools.surface($0)?.window } ?? NSApp.mainWindow ?? NSApp.keyWindow
        // The active modal alert can itself become the key window.
        return window === NSApp.modalWindow ? nil : window
    }

    private static func showNextModal() {
        guard !showingModal, !modalRequests.isEmpty else { return }
        showingModal = true
        modalRequests.removeFirst()()
    }

    /// The sheet's answer as the owner's: only Allow (the second button) on a page that offers it counts as a
    /// yes, and a yes still needs Touch ID or the Mac password. Deny, OK, Escape or a closed alert is a no.
    static func answer(_ request: Request, response: NSApplication.ModalResponse,
                       presence: FloatOwnerPresence = FloatOwnerPresenceGate.shared, done: @escaping (Bool) -> Void) {
        let yes = offersAllow(request) && response == .alertSecondButtonReturn
        FloatOwnerPresenceGate.confirm(yes, reason: gateReason(request), presence: presence, done: done)
    }

    private static func gateReason(_ request: Request) -> String {
        if case .adoptPresets = request { return "서명 없는 프리셋을 그대로 쓰려면 본인 확인이 필요해" }
        return "컨트롤러 지정을 바꾸려면 본인 확인이 필요해"
    }

    private static func short(_ id: String?) -> String {
        id.map { String($0.prefix(8)) } ?? "-"
    }

    private static func texts(_ request: Request) -> (String, String, String?) {
        let warning = "패널 상태 파일은 다른 프로그램도 쓸 수 있어서, 이 앱이 직접 확인하지 못한 컨트롤러 변경은 오너가 허용해야 해. 모르는 요청이면 거절해. / "
            + "Pane status files can be written by other programs; Floaterm could not verify this change itself. Deny if you did not expect it."
        switch request {
        case .redesignate(let pane, let session):
            return ("이 패널을 컨트롤러로 다시 지정할까? / Make this pane the controller again?",
                    "패널 \(short(pane)) · 세션 \(short(session))\n\n" + warning, pane)
        case .storeSession(let pane, let session):
            return ("컨트롤러 세션을 바꿀까? / Change the controller session?",
                    "패널 \(short(pane)) · 새 세션 \(short(session))\n\n" + warning, pane)
        case .adopt(let pane, let session):
            return ("저장된 컨트롤러 지정을 이어받을까? / Keep the stored controller designation?",
                    "패널 \(short(pane)) · 세션 \(short(session))\n\n서명(스탬프) 없이 저장된 지정이야. 다른 프로그램이 썼을 수 있어. / "
                    + "This designation has no stamp and may have been written by another program.", nil)
        case .adoptPresets(let lines, let refused):
            let refusedLine = refused > 0
                ? "숨은 문자·너무 긴 값이 든 프리셋 \(refused)개 — 이 창에서는 허용 안 됨 / "
                    + "\(refused) preset(s) with hidden characters or too-long values — cannot be allowed here"
                : ""
            guard !lines.isEmpty else {
                return ("서명 없는 프리셋이 있어 / Some presets are unsigned",
                        refusedLine + "\n\n이 프리셋들은 `claude --resume <세션>` 모양으로만 열려. / "
                        + "These presets open only as `claude --resume <session>`.", nil)
            }
            return ("서명 없는 프리셋을 저장된 그대로 쓸까? / Run these unsigned presets as saved?",
                    lines.map { "• " + $0 }.joined(separator: "\n") + (refusedLine.isEmpty ? "" : "\n\n" + refusedLine)
                    + "\n\npresets.json은 다른 프로그램도 쓸 수 있어. 허용하면 위에 보이는 프리셋만 서명되고, 남은 게 있으면 이어서 물어봐. "
                    + "거절하면 이번 실행에서는 더 묻지 않고 `claude --resume <세션>` 모양으로만 열려. 모르는 명령이면 거절해. / "
                    + "presets.json can be written by other programs. Allow signs only the presets listed above and asks about "
                    + "the rest next. Deny stops asking for this launch; they open only as `claude --resume <session>`. "
                    + "Deny if you do not recognize a command.", nil)
        }
    }
}
