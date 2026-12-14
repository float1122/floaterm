import AppKit
import Foundation

/// sessions_restore_all: reopens every known Claude session that no pane is running.
/// Sources are the saved layouts (current and previous) and the presets. A session that is already
/// running in a pane is skipped, and each session opens once even when several sources name it.
enum FloatSessionRestorePlanner {
    /// A session that can be reopened, with the launch it reopens with.
    struct Candidate: Equatable {
        let sessionID: String
        let launch: FloatLaunch
        let folder: String?
        /// False for a layout leaf or preset whose saved launch did not verify: its folder is not auto-trusted.
        var trustFolder: Bool = true
        /// True for a preset whose MAC did not verify (FloatPresetIntegrity): `launch` is the safe shape.
        var unverifiedPreset: Bool = false
    }

    enum Outcome: Equatable {
        case open(Candidate)
        case skipRunning(sessionID: String)
        case refused(sessionID: String, reason: String)
    }

    /// One outcome per distinct session. Layout leaves come first: they carry the login the session last ran on.
    static func plan(layouts: [FloatLayoutSnapshot.Leaf], presets: [FloatPreset],
                     presetVerified: (FloatPreset) -> Bool,
                     running: Set<String>, profileExists: (String?) -> Bool) -> [Outcome] {
        candidates(layouts: layouts, presets: presets, presetVerified: presetVerified).map { candidate in
            let sessionID = candidate.sessionID
            if let reason = FloatClientAdapters.readinessRefusal(for: candidate.launch.client) {
                return .refused(sessionID: sessionID, reason: reason)
            }
            if running.contains(sessionID) { return .skipRunning(sessionID: sessionID) }
            if !profileExists(candidate.launch.profileID) {
                return .refused(sessionID: sessionID, reason: "계정을 찾을 수 없어 (profileID: \(candidate.launch.profileID ?? "designated"))")
            }
            return .open(candidate)
        }
    }

    /// Distinct sessions from the layouts, then the presets. Non-Claude commands are left out.
    /// Layout leaves come checked (FloatLayoutIntegrity.checkedLeaves): only a verified one keeps its MAC.
    /// A preset for which `presetVerified` is false reopens only as FloatPresetIntegrity.safePreset
    /// (`claude --resume <id>`), without folder auto-trust.
    static func candidates(layouts: [FloatLayoutSnapshot.Leaf], presets: [FloatPreset],
                           presetVerified: (FloatPreset) -> Bool) -> [Candidate] {
        var seen = Set<String>()
        var result: [Candidate] = []
        for leaf in layouts {
            guard let launch = leaf.launch, let sessionID = FloatLayoutRules.resumeSessionID(in: launch.command),
                  seen.insert(sessionID).inserted else { continue }
            result.append(Candidate(sessionID: sessionID, launch: launch, folder: leaf.cwd,
                                    trustFolder: leaf.launchMAC != nil))
        }
        for saved in presets {
            guard let sessionID = FloatLayoutRules.resumeSessionID(in: saved.command),
                  seen.insert(sessionID).inserted else { continue }
            let verified = presetVerified(saved)
            let preset = verified ? saved : FloatPresetIntegrity.safePreset(saved)
            let launch = FloatLaunch(presetName: preset.name, command: preset.command,
                                     profileID: preset.profileID, homeProfileID: preset.profileID)
            if FloatClientAdapters.readinessRefusal(for: preset.client) != nil {
                var gatedLaunch = launch
                gatedLaunch.client = preset.client
                result.append(Candidate(sessionID: sessionID, launch: gatedLaunch, folder: preset.resolvedFolder,
                                        trustFolder: verified, unverifiedPreset: !verified))
                // The planner emits the existing failed row with this reason before opening anything.
                continue
            }
            // An unverified preset that is not a Claude command has no safe shape to reopen.
            guard verified || !preset.command.isEmpty else { continue }
            result.append(Candidate(sessionID: sessionID, launch: launch, folder: preset.resolvedFolder,
                                    trustFolder: verified, unverifiedPreset: !verified))
        }
        return result
    }
}

/// Controller tool glue for sessions_restore_all. Main thread only.
enum FloatSessionsRestoreTool {
    static func run() -> String {
        guard let ghostty = (NSApp.delegate as? AppDelegate)?.ghostty else {
            return json(["status": "refused", "reason": "Floaterm 엔진이 아직 준비되지 않았어"])
        }
        let store = FloatProfileStore.shared
        let running = Set(FloatUsageMonitor.shared.byPane.values.compactMap { FloatPaneResume.sessionID($0.sessionID) })
        let presets = FloatPresetStore.shared
        let outcomes = FloatSessionRestorePlanner.plan(
            layouts: savedLeaves(), presets: presets.presets, presetVerified: presets.isTrusted, running: running,
            profileExists: { id in id == nil || store.exactProfile(id: id!) != nil })

        var rows: [[String: Any]] = []
        for outcome in outcomes {
            switch outcome {
            case .skipRunning(let sessionID):
                rows.append(row(sessionID, "skipped_running", reason: "이미 패널에서 돌고 있어"))
            case .refused(let sessionID, let reason):
                rows.append(failedRow(sessionID, reason: reason))
            case .open(let candidate):
                if let reason = directoryRefusal(for: candidate) {
                    rows.append(failedRow(candidate.sessionID, reason: reason))
                    continue
                }
                guard let pane = open(candidate, ghostty: ghostty) else {
                    rows.append(row(candidate.sessionID, "failed", reason: "패널을 만들지 못했어"))
                    continue
                }
                if candidate.unverifiedPreset {
                    let saved = FloatPreset(name: candidate.launch.presetName, command: candidate.launch.command,
                                            folder: candidate.folder ?? "", profileID: candidate.launch.profileID)
                    let reason = FloatLayoutIntegrity.currentKey() == nil ? "no_key" : "unverified"
                    FloatPresetIntegrity.record(saved, reason: reason, source: "sessions_restore_all",
                                                paneID: pane.id.uuidString)
                }
                var opened = row(candidate.sessionID, "opened", reason: nil)
                opened["paneID"] = pane.id.uuidString
                opened["profileID"] = candidate.launch.profileID ?? NSNull()
                rows.append(opened)
                FloatEvents.record("session_restored", paneID: pane.id.uuidString, fields: [
                    "sessionID": candidate.sessionID, "profileID": candidate.launch.profileID ?? NSNull(),
                ])
            }
        }
        let count = { (status: String) in rows.filter { $0["status"] as? String == status }.count }
        return json([
            "status": "done", "opened": count("opened"), "skipped": count("skipped_running"),
            "failed": count("failed"), "results": rows,
        ])
    }

    /// Leaves of the current and previous saved layouts. The previous file keeps the last good state if a save went wrong.
    private static func savedLeaves() -> [FloatLayoutSnapshot.Leaf] {
        let snapshots = [FloatLayoutStore.loadForRestore(), FloatLayoutStore.read(from: FloatLayoutStore.previousFileURL)]
        let leaves = snapshots.compactMap { $0 }.flatMap { snapshot in
            snapshot.windows.flatMap { $0.tabs.flatMap { FloatLayoutTree.leaves($0.root) } }
        }
        // Unsigned or tampered leaves reopen only in the safe shape (audit 12/11 D-M1).
        let checked = FloatLayoutIntegrity.checkedLeaves(leaves, key: FloatLayoutIntegrity.currentKey())
        FloatLayoutIntegrity.record(checked.rejections, source: "sessions_restore_all")
        return checked.leaves
    }

    static func directoryRefusal(
        for candidate: FloatSessionRestorePlanner.Candidate,
        reachable: (String) -> Bool = { FloatRestoreDirectoryProbe.reachable($0) }
    ) -> String? {
        guard FloatRestoreDirectoryProbe.unreachableDirectory(candidate.folder, reachable: reachable) != nil else {
            return nil
        }
        return "작업 폴더에 접근할 수 없어"
    }

    /// One tab in the key window (or a new window when none), running the session on its own login.
    private static func open(_ candidate: FloatSessionRestorePlanner.Candidate, ghostty: Ghostty.App) -> Ghostty.SurfaceView? {
        let restored = FloatPresetLauncher.restoration(of: candidate.launch, workingDirectory: candidate.folder,
                                                       trustFolder: candidate.trustFolder)
        let parent = NSApp.keyWindow ?? TerminalController.all.first?.window
        let controller = TerminalController.newTab(ghostty, from: parent, withBaseConfig: restored.config)
            ?? TerminalController.newWindow(ghostty, withBaseConfig: restored.config)
        let leaf = controller.surfaceTree.root?.leftmostLeaf()
        leaf?.floatLaunch = restored.launch
        // The update-restart nudge recognizes this pane's restored session too.
        if let leaf { FloatRestoredSessions.note(paneID: leaf.id.uuidString, launch: restored.launch) }
        return leaf
    }

    private static func failedRow(_ sessionID: String, reason: String) -> [String: Any] {
        FloatEvents.record("pane_restore_failed", paneID: "", fields: [
            "sessionID": sessionID, "reason": reason,
        ])
        return row(sessionID, "failed", reason: reason)
    }

    private static func row(_ sessionID: String, _ status: String, reason: String?) -> [String: Any] {
        ["sessionID": sessionID, "status": status, "reason": reason.map { $0 as Any } ?? NSNull()]
    }

    private static func json(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])) ?? Data("null".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
