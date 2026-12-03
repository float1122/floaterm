import AppKit
import Foundation
import OSLog

/// Pure rules for auto-compact. An idle Claude pane with a high context gets a handoff note
/// (step A); once that turn has finished, `/compact` follows (step B). Every refusal is fail-closed.
enum FloatAutoCompactRules {
    static let source = "floatterm-auto-compact"
    static let defaultThreshold = 75
    static let thresholdRange = 50...95
    /// How long a pane must sit at idle or done before it qualifies.
    static let idleMinimum: TimeInterval = 2 * 60
    /// Handoffs typed per pane inside `attemptWindow`. Each attempt counts, even one that later aborts.
    static let maxAttempts = 2
    static let attemptWindow: TimeInterval = 24 * 3600
    /// Pause between the handoff turn finishing and the re-check before `/compact`.
    static let followUpDelay: TimeInterval = 30
    /// A pane that stays running this long aborts its sequence.
    static let runningLimit: TimeInterval = 10 * 60
    /// The longest one step may take before its sequence aborts.
    static let stepLimit: TimeInterval = 20 * 60
    /// Shortest exclude entry that matches as a UUID prefix, so a stray character never matches many panes.
    static let minimumPrefixLength = 4
    static let controllerEntry = "controller"

    static let handoffText = "[Floaterm] Context high, /compact soon. Briefly leave current work·next steps·key IDs/paths in memory or a handoff file, then reply in one line that you did."
    static let compactText = "/compact"

    static func isHighContext(_ used: Double?, threshold: Int) -> Bool {
        guard let used else { return false }
        return used >= Double(threshold)
    }

    /// True when the designated controller pane is ever asked (always, whatever the entries say), or the
    /// pane matches an entry: the controller pane for "controller", a session name (case-insensitive),
    /// or a UUID prefix of at least `minimumPrefixLength` characters.
    static func isExcluded(paneID: String, sessionName: String?, controllerPaneID: String?, entries: [String]) -> Bool {
        if let controllerPaneID, controllerPaneID.caseInsensitiveCompare(paneID) == .orderedSame { return true }
        return entries.contains { raw in
            let entry = raw.trimmingCharacters(in: .whitespaces)
            guard !entry.isEmpty else { return false }
            if entry.caseInsensitiveCompare(controllerEntry) == .orderedSame {
                return controllerPaneID.map { $0.caseInsensitiveCompare(paneID) == .orderedSame } ?? false
            }
            if let sessionName, sessionName.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(entry) == .orderedSame {
                return true
            }
            return entry.count >= minimumPrefixLength && paneID.uppercased().hasPrefix(entry.uppercased())
        }
    }

    /// Attempts whose start falls inside the rolling window.
    static func attempts(_ starts: [Date], now: Date) -> Int {
        starts.filter { now.timeIntervalSince($0) < attemptWindow }.count
    }

    /// What a pane's state says about starting a sequence on this tick.
    enum Trigger: Equatable {
        case none
        case skip(String)
        case start
    }

    /// Everything `trigger` judges except the live gate, which is asked only when it is needed.
    struct Eligibility {
        let contextPercent: Double?
        let threshold: Int
        let state: FloatPaneState?
        let now: Date
        let excluded: Bool
        let recentStarts: [Date]
        let typingBusy: Bool
    }

    /// Order: context, exclusion, idle phase and duration, attempt budget, other typing, then the gate.
    static func trigger(_ input: Eligibility, gateRefusal: () -> String?) -> Trigger {
        guard isHighContext(input.contextPercent, threshold: input.threshold) else { return .none }
        guard !input.excluded else { return .skip("제외 목록에 있는 패널이라 안 건드렸어") }
        guard let state = input.state, FloatNudgeGate.allows(state.phase),
              input.now.timeIntervalSince(state.at) >= idleMinimum else { return .none }
        guard attempts(input.recentStarts, now: input.now) < maxAttempts else {
            return .skip("24시간 안에 자동 컴팩트를 \(maxAttempts)번 해서 더 안 했어")
        }
        guard !input.typingBusy else { return .skip("이 패널에 다른 자동 입력이 진행 중이라 안 보냈어") }
        if let refusal = gateRefusal() { return .skip(refusal) }
        return .start
    }

    /// Where one pane's sequence stands. A sequence with no stage has ended.
    enum Stage: Equatable {
        /// Step A was typed at `sentAt`; waiting for a turn to run and finish.
        case handoff(sentAt: Date)
        /// The handoff turn finished; `/compact` is due at `dueAt`.
        case compactDue(dueAt: Date)
    }

    enum Action: Equatable {
        case wait
        case sendCompact
        case skip(String)
        case abort(String)
    }

    struct Step: Equatable {
        /// The stage to keep, or nil when the sequence ends.
        let stage: Stage?
        let action: Action
    }

    /// Facts one step judges on a tick.
    struct Observation {
        let now: Date
        let state: FloatPaneState?
        let contextPercent: Double?
        let threshold: Int
        let typingBusy: Bool
    }

    /// Advances a sequence by one tick. Pure: the caller performs any typing the action asks for.
    static func advance(_ stage: Stage, _ seen: Observation, gateRefusal: () -> String?) -> Step {
        if let state = seen.state, state.phase == .running, seen.now.timeIntervalSince(state.at) > runningLimit {
            return Step(stage: nil, action: .abort("작업이 10분 넘게 계속 돌아서 중단했어"))
        }
        switch stage {
        case .handoff(let sentAt):
            if seen.now.timeIntervalSince(sentAt) > stepLimit {
                return Step(stage: nil, action: .abort("인계 턴이 제한 시간 안에 안 끝났어"))
            }
            // Finished means: idle or done, and written after step A was typed. The stamp is whole
            // seconds, so this needs a later second: the record left by the turn before step A often
            // shares step A's second, while the handoff turn itself never ends within that second.
            guard let state = seen.state, FloatNudgeGate.allows(state.phase), state.at > sentAt else {
                return Step(stage: stage, action: .wait)
            }
            return Step(stage: .compactDue(dueAt: seen.now.addingTimeInterval(followUpDelay)), action: .wait)
        case .compactDue(let dueAt):
            if seen.now.timeIntervalSince(dueAt) > stepLimit {
                return Step(stage: nil, action: .abort("/compact 전 확인이 제한 시간을 넘었어"))
            }
            guard seen.now >= dueAt else { return Step(stage: stage, action: .wait) }
            guard isHighContext(seen.contextPercent, threshold: seen.threshold) else {
                return Step(stage: nil, action: .skip("컨텍스트가 기준 아래로 내려가서 /compact 안 보냈어"))
            }
            guard !seen.typingBusy else {
                return Step(stage: stage, action: .skip("이 패널에 다른 자동 입력이 진행 중이라 /compact 안 보냈어"))
            }
            if let refusal = gateRefusal() { return Step(stage: stage, action: .skip(refusal)) }
            return Step(stage: nil, action: .sendCompact)
        }
    }
}

/// Types one line and Enter into a pane. Injected so the sequence can be tested without a window.
protocol FloatAutoCompactTyper {
    /// True when the text was typed and submitted.
    func submit(_ text: String, to paneID: String) -> Bool
}

/// The live typer: the same path as pane_send_text (validated text, then FloatAccountSwitcher.sendLine).
struct FloatPaneTyper: FloatAutoCompactTyper {
    func submit(_ text: String, to paneID: String) -> Bool {
        guard FloatNudgeGate.validate(text) == nil,
              let pane = UUID(uuidString: paneID).flatMap({ (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: $0) }),
              pane.surfaceModel != nil else { return false }
        guard FloatClientAdapters.readinessRefusal(for: pane.floatLaunch?.client) == nil else { return false }
        FloatAccountSwitcher.sendLine(text, to: pane)
        return true
    }
}

/// Auto-compacts idle Claude panes with a high context. Main thread only.
/// Events go to events.jsonl with source "floatterm-auto-compact".
final class FloatAutoCompact {
    static let shared = FloatAutoCompact(
        typer: FloatPaneTyper(),
        storeFile: FloatPaths.supportDirectory.appendingPathComponent("auto-compact.json"))

    static let tick: TimeInterval = 15

    private static let logger = Logger(subsystem: "do.float.term", category: "autocompact")

    /// What the controller knows about one pane for a single tick.
    struct PaneInput {
        let paneID: String
        let contextPercent: Double?
        let state: FloatPaneState?
        let excluded: Bool
        let typingBusy: Bool
    }

    private let typer: FloatAutoCompactTyper
    private let storeFile: URL?
    private var timer: Timer?
    /// Handoffs typed per pane, kept for the rate window and persisted to `storeFile`.
    private var starts: [String: [Date]]
    private var sequences: [String: FloatAutoCompactRules.Stage] = [:]
    /// Panes whose high context was already reported; re-armed when the context drops.
    private var reportedHigh: Set<String> = []
    /// Last skip reason per pane, so a skip is reported once until its reason changes.
    private var lastSkip: [String: String] = [:]

    init(typer: FloatAutoCompactTyper, storeFile: URL?) {
        self.typer = typer
        self.storeFile = storeFile
        self.starts = Self.loadStarts(storeFile)
    }

    func start() {
        guard FloatEvents.isEnabled, timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in self?.tick() }
    }

    /// Reads every pane from the usage monitor and advances it by one step.
    private func tick() {
        let now = Date()
        let settings = FloatSettingsStore.shared.settings
        let monitor = FloatUsageMonitor.shared
        let controller = FloatController.paneID
        for paneID in Set(monitor.byPane.keys).union(sequences.keys) {
            guard let status = monitor.byPane[paneID], FloatClaudeWatch.paneExists(paneID) else {
                abortIfRunning(paneID, "패널 상태가 사라져서 중단했어")
                continue
            }
            guard settings.autoCompact else {
                abortIfRunning(paneID, "자동 컴팩트가 꺼져서 중단했어")
                continue
            }
            let input = PaneInput(
                paneID: paneID,
                contextPercent: status.contextUsedPercentage,
                state: monitor.states[paneID],
                excluded: FloatAutoCompactRules.isExcluded(
                    paneID: paneID, sessionName: status.sessionName,
                    controllerPaneID: controller, entries: settings.autoCompactExclude),
                typingBusy: FloatAccountSwitcher.isSwitchInFlight(paneID) || FloatControllerTools.isResumeInFlight(paneID))
            step(input, threshold: settings.autoCompactThreshold, now: now, gateRefusal: { Self.liveGateRefusal(paneID) })
        }
    }

    /// Advances one pane. `gateRefusal` is asked only when the pane is about to be typed into.
    func step(_ input: PaneInput, threshold: Int, now: Date, gateRefusal: () -> String?) {
        let paneID = input.paneID
        if FloatAutoCompactRules.isHighContext(input.contextPercent, threshold: threshold) {
            if reportedHigh.insert(paneID).inserted {
                record("ctx_high_detected", paneID, ["contextPercent": input.contextPercent ?? 0, "threshold": threshold], now: now)
            }
        } else {
            reportedHigh.remove(paneID)
        }

        if let stage = sequences[paneID] {
            advance(paneID, stage, input, threshold: threshold, now: now, gateRefusal: gateRefusal)
            return
        }

        let eligibility = FloatAutoCompactRules.Eligibility(
            contextPercent: input.contextPercent, threshold: threshold, state: input.state, now: now,
            excluded: input.excluded, recentStarts: starts[paneID] ?? [], typingBusy: input.typingBusy)
        switch FloatAutoCompactRules.trigger(eligibility, gateRefusal: gateRefusal) {
        case .none:
            lastSkip[paneID] = nil
        case .skip(let reason):
            skipOnce(paneID, reason, now: now)
        case .start:
            begin(paneID, now: now)
        }
    }

    private func begin(_ paneID: String, now: Date) {
        guard typer.submit(FloatAutoCompactRules.handoffText, to: paneID) else {
            skipOnce(paneID, "입력을 보내지 못해서 안 보냈어", now: now)
            return
        }
        lastSkip[paneID] = nil
        sequences[paneID] = .handoff(sentAt: now)
        let kept = (starts[paneID] ?? []).filter { now.timeIntervalSince($0) < FloatAutoCompactRules.attemptWindow }
        starts[paneID] = kept + [now]
        persist()
        record("handoff_requested", paneID, ["attempt": starts[paneID]?.count ?? 0], now: now)
        Self.logger.notice("handoff requested pane=\(paneID, privacy: .public)")
    }

    private func advance(_ paneID: String, _ stage: FloatAutoCompactRules.Stage, _ input: PaneInput,
                         threshold: Int, now: Date, gateRefusal: () -> String?) {
        let seen = FloatAutoCompactRules.Observation(
            now: now, state: input.state, contextPercent: input.contextPercent,
            threshold: threshold, typingBusy: input.typingBusy)
        let step = FloatAutoCompactRules.advance(stage, seen, gateRefusal: gateRefusal)
        sequences[paneID] = step.stage
        switch step.action {
        case .wait:
            break
        case .sendCompact:
            sequences[paneID] = nil
            if typer.submit(FloatAutoCompactRules.compactText, to: paneID) {
                lastSkip[paneID] = nil
                record("compact_sent", paneID, now: now)
            } else {
                record("aborted", paneID, ["reason": "/compact 입력을 보내지 못했어"], now: now)
            }
        case .skip(let reason):
            skipOnce(paneID, reason, now: now)
        case .abort(let reason):
            lastSkip[paneID] = nil
            record("aborted", paneID, ["reason": reason], now: now)
        }
    }

    private func abortIfRunning(_ paneID: String, _ reason: String) {
        guard sequences.removeValue(forKey: paneID) != nil else { return }
        record("aborted", paneID, ["reason": reason])
    }

    private func skipOnce(_ paneID: String, _ reason: String, now: Date) {
        guard lastSkip[paneID] != reason else { return }
        lastSkip[paneID] = reason
        record("skipped", paneID, ["reason": reason], now: now)
    }

    private func record(_ type: String, _ paneID: String, _ fields: [String: Any] = [:], now: Date = Date()) {
        var fields = fields
        fields["source"] = FloatAutoCompactRules.source
        FloatEvents.record(type, paneID: paneID, fields: fields, now: now)
    }

    /// The same live gate pane_send_text applies: Claude running, state written after it started,
    /// no subagents, no background shells.
    private static func liveGateRefusal(_ paneID: String) -> String? {
        if let reason = FloatClientAdapters.readinessRefusal(for: FloatControllerTools.surface(paneID)?.floatLaunch?.client) {
            return reason
        }
        let monitor = FloatUsageMonitor.shared
        let claudeStart = FloatPaneRoots.shared.root(for: paneID).flatMap { root in
            FloatPeerAuth.liveClaudeStartMicros(paneID: paneID, root: root,
                                                trusted: FloatPeerAuth.trustedClaudeExecutables(),
                                                in: FloatProcessTable.candidates())
        }.map { Date(timeIntervalSince1970: TimeInterval($0) / 1_000_000) }
        return FloatNudgeGate.refusal(
            state: monitor.states[paneID],
            claudeStartedAt: claudeStart,
            subagents: monitor.runningSubagents(paneID: paneID),
            backgroundBusy: FloatBackgroundWork.paneHasBackgroundShells(paneID: paneID))
    }

    #if DEBUG
    static func automationLiveGate(_ paneID: String) -> String? { liveGateRefusal(paneID) }
    #endif

    // MARK: Persistence

    /// `{"<paneID>": [epoch seconds, ...]}`. A missing or unreadable file starts empty.
    private static func loadStarts(_ file: URL?) -> [String: [Date]] {
        guard let file, let data = try? Data(contentsOf: file),
              let raw = try? JSONDecoder().decode([String: [TimeInterval]].self, from: data) else { return [:] }
        return raw.mapValues { $0.map { Date(timeIntervalSince1970: $0) } }
    }

    private func persist() {
        guard let storeFile else { return }
        let raw = starts.mapValues { $0.map { $0.timeIntervalSince1970 } }
        guard let data = try? JSONEncoder().encode(raw), let text = String(data: data, encoding: .utf8) else { return }
        do {
            try FileManager.default.createDirectory(at: storeFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FloatClaudeWatch.writeAtomically(text, to: storeFile)
        } catch {
            Self.logger.error("could not save auto-compact history: \(error.localizedDescription, privacy: .public)")
        }
    }
}
