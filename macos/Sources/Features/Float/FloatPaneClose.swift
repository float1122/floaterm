import AppKit
import Foundation

/// Pure rule for pane_close (unit-tested): whether the controller may close a pane now.
enum FloatPaneCloseRules {
    /// What the app knows about the pane at the moment of the call.
    struct PaneFacts: Equatable {
        var exists: Bool
        /// nil when the last process scan did not judge this pane (no shell record yet).
        var claudeRunning: Bool?
        var phase: FloatPaneState.Phase?
        var subagents: Int
        var backgroundBusy: Bool
        /// Present only for app-launched supervised Codex/agy panes; never copied from Claude hook files.
        var clientPhase: String? = nil
        /// The pane's recorded shell is back at its prompt with no children (FloatShellRules).
        var clientAtShell: Bool = false
    }

    struct Refusal: Error, Equatable {
        let message: String
        /// True when force=true would close it anyway.
        let forceable: Bool
    }

    /// nil means close. Never the controller's own pane and never an unknown one, force or not.
    /// A turn in flight or a question (running/question) counts only while Claude may still be running;
    /// subagents and background shells always count. force overrides only those busy reasons.
    static func refusal(paneID: String, callerPaneID: String, facts: PaneFacts, force: Bool) -> Refusal? {
        guard paneID.caseInsensitiveCompare(callerPaneID) != .orderedSame else {
            return .init(message: "컨트롤러 자기 패널은 닫을 수 없어", forceable: false)
        }
        guard facts.exists else {
            return .init(message: "패널을 찾을 수 없어 (paneID 확인, panes_list)", forceable: false)
        }
        guard !force, let reason = busyReason(facts) else { return nil }
        return .init(message: "\(reason). 그래도 닫으려면 force=true (돌던 작업은 끊겨)", forceable: true)
    }

    /// Why the pane is busy, or nil when it may be closed without force.
    static func busyReason(_ facts: PaneFacts) -> String? {
        if let phase = facts.clientPhase {
            // A recorded state alone (even off) is never enough: a client may have been
            // started again by hand. Only a shell back at its prompt closes without force.
            if !facts.clientAtShell {
                return "클라이언트의 안전한 종료 상태를 확인하지 못했어 (state: \(phase))"
            }
            return facts.backgroundBusy ? "백그라운드 작업이 돌고 있어" : nil
        }
        if facts.claudeRunning != false, let phase = facts.phase, FloatUpdateBusyRules.isBusy(phase) {
            return phase == .question
                ? "Claude가 답을 기다리는 중이야 (state: question)"
                : "Claude가 작업 중이야 (state: running)"
        }
        if facts.subagents > 0 { return "서브에이전트가 \(facts.subagents)개 돌고 있어" }
        if facts.backgroundBusy { return "백그라운드 작업이 돌고 있어" }
        return nil
    }
}

/// Controller-only pane_close: closes a pane the way the app closes it once a close is confirmed
/// (the same path as AppleScript `close`), so no confirmation dialog blocks an unattended controller.
/// A Claude running in the pane gets the terminal's hang-up like any closed pane; its session can be
/// brought back later with preset_launch / pane_open --resume. Main thread only.
enum FloatPaneCloseTools {
    static let names: Set<String> = ["pane_close"]

    static func run(_ args: [String: Any], callerPaneID: String, now: Date = Date()) -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        guard let rawID = args["paneID"] as? String, !rawID.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .failure(.init(message: "paneID 가 필요해 (panes_list 의 paneID)"))
        }
        if args["force"] != nil, !(args["force"] is NSNull), !isBool(args["force"]) {
            return .failure(.init(message: "force 는 true 또는 false 야"))
        }
        let paneID = rawID.trimmingCharacters(in: .whitespaces).uppercased()
        let force = (args["force"] as? Bool) ?? false
        let surface = FloatControllerTools.surface(paneID)
        let supervised = FloatClientAdapters.supervisedProgram(surface?.floatLaunch) != nil
        // Custom/unknown clients and standalone gemini keep the old unforceable refusal.
        if !supervised, let reason = FloatClientAdapters.readinessRefusal(for: surface?.floatLaunch?.client) {
            return .success(.init(text: FloatControllerTools.json([
                "status": "refused", "reason": reason, "paneID": paneID, "forceable": false,
            ])))
        }
        let facts = self.facts(paneID: paneID, exists: surface != nil, now: now)
        let monitor = FloatUsageMonitor.shared
        let sessionID = supervised ? nil : monitor.byPane[paneID]?.sessionID

        if let refusal = FloatPaneCloseRules.refusal(paneID: paneID, callerPaneID: callerPaneID, facts: facts, force: force) {
            FloatEvents.record("controller_pane_close", paneID: callerPaneID, fields: [
                "outcome": "refused", "target": paneID, "forceable": refusal.forceable,
            ], now: now)
            return .success(.init(text: FloatControllerTools.json([
                "status": "refused", "reason": refusal.message, "paneID": paneID, "forceable": refusal.forceable,
            ])))
        }
        guard let surface, let controller = BaseTerminalController.controller(owning: surface) else {
            return .success(.init(text: FloatControllerTools.json([
                "status": "refused", "reason": "그 패널이 어느 창에도 속해 있지 않아", "paneID": paneID, "forceable": false,
            ])))
        }
        let busy = FloatPaneCloseRules.busyReason(facts)
        FloatEvents.record("controller_pane_close", paneID: callerPaneID, fields: [
            "outcome": "closed", "target": paneID, "forced": force && busy != nil,
            "sessionID": sessionID.map { $0 as Any } ?? NSNull(),
        ], now: now)
        controller.closeSurface(surface, withConfirmation: false)
        FloatClientState.shared.forget(paneID: paneID)
        return .success(.init(text: FloatControllerTools.json([
            "status": "closed",
            "paneID": paneID,
            "forced": force && busy != nil,
            "sessionID": sessionID.map { $0 as Any } ?? NSNull(),
        ])))
    }

    /// The same state panes_list shows: hook phase, subagents, background shells, and the last process scan.
    static func facts(paneID: String, exists: Bool, now: Date) -> FloatPaneCloseRules.PaneFacts {
        let launch = FloatControllerTools.surface(paneID)?.floatLaunch
        if FloatClientAdapters.supervisedProgram(launch) != nil {
            let phase = FloatClientState.shared.phase(paneID: paneID, client: launch?.client,
                                                     candidates: FloatProcessTable.candidates())
            let atShell = FloatPaneRoots.shared.root(for: paneID).map {
                FloatShellRules.refusal(FloatProcessTable.shellSnapshot(pid: $0.pid), root: $0) == nil
            } ?? false
            // Same source panes_list reports as busy.
            return .init(exists: exists, claudeRunning: nil, phase: nil, subagents: 0,
                         backgroundBusy: FloatBackgroundWork.paneHasBackgroundShells(paneID: paneID),
                         clientPhase: phase, clientAtShell: atShell)
        }
        let monitor = FloatUsageMonitor.shared
        let watch = FloatClaudeWatch.shared
        let key = paneID.uppercased()
        let running: Bool? = watch.checkedPaneIDs.contains(key) ? watch.livePaneIDs.contains(key) : nil
        return .init(
            exists: exists,
            claudeRunning: running,
            phase: monitor.states[paneID]?.phase,
            subagents: monitor.runningSubagents(paneID: paneID, now: now),
            backgroundBusy: FloatBackgroundWork.paneHasBackgroundShells(paneID: paneID))
    }

    private static func isBool(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }
}
