import AppKit
import Foundation

/// Turns the Claude session running in a pane into a launch preset.
/// The rules here are pure and unit-tested; `FloatSessionPresetAction` glues
/// them to the pane, the preset store and the MCP tool.
enum FloatSessionPreset {
    /// `new` adds a preset; `updateCurrent` rewrites the preset the pane was launched from.
    enum Mode: String {
        case new
        case updateCurrent = "update_current"
    }

    enum PlanError: Error, Equatable {
        case noSession
        /// The session ID is not a UUID, so it cannot go into a `claude --resume` command.
        case invalidSession

        var message: String {
            switch self {
            case .noSession:
                "아직 세션 ID를 모르겠어 — Claude에게 메시지를 한 번 보낸 뒤 다시 해줘."
            case .invalidSession:
                "세션 ID 형식이 맞지 않아서(UUID가 아니라서) 프리셋으로 저장하지 않았어."
            }
        }
    }

    struct Plan: Equatable {
        let preset: FloatPreset
        /// True when an existing preset was rewritten instead of adding one.
        let isUpdate: Bool
    }

    /// Pure rule: what to save for a pane's session.
    /// - Parameters:
    ///   - folder: the pane's working folder, already `~`-relative.
    ///   - profileID: the pane's login (nil = default login).
    ///   - existing: the presets currently stored (for name uniqueness and update lookup).
    static func plan(
        sessionID: String?,
        mode: Mode,
        requestedName: String?,
        launch: FloatLaunch?,
        folder: String,
        profileID: String?,
        existing: [FloatPreset]
    ) throws -> Plan {
        guard let sessionID = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !sessionID.isEmpty else {
            throw PlanError.noSession
        }
        guard FloatAPIOwnerAsk.isUUID(sessionID) else { throw PlanError.invalidSession }
        let launchedName = launch?.presetName ?? ""

        if mode == .updateCurrent, !launchedName.isEmpty,
           let index = existing.firstIndex(where: { $0.name == launchedName }) {
            // Keep the preset's name, folder and login; only the session moves.
            var updated = existing[index]
            updated.command = FloatClaudeCommand.resuming(sessionID, from: updated.command)
            return Plan(preset: updated, isUpdate: true)
        }

        let requested = requestedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let base = !requested.isEmpty ? requested : (launchedName.isEmpty ? folderName(folder) : launchedName)
        let preset = FloatPreset(
            name: uniqueName(base, taken: existing.map(\.name)),
            command: FloatClaudeCommand.resuming(sessionID, from: launch?.command),
            folder: folder,
            profileID: profileID)
        return Plan(preset: preset, isUpdate: false)
    }

    /// Last path component of a folder, used as the default preset name.
    static func folderName(_ folder: String) -> String {
        let last = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath).lastPathComponent
        return last.isEmpty || last == "/" || last == "~" ? "Claude" : last
    }

    /// `base`, or `base 2`, `base 3`... when `base` is already taken.
    static func uniqueName(_ base: String, taken: [String]) -> String {
        let names = Set(taken)
        guard names.contains(base) else { return base }
        var number = 2
        while names.contains("\(base) \(number)") { number += 1 }
        return "\(base) \(number)"
    }

    /// Writes a path as `~/...` when it is inside the home folder.
    static func tildePath(_ path: String, home: String = NSHomeDirectory()) -> String {
        guard path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    /// Korean confirmation shown in the notification and returned to the MCP caller.
    /// `signed` false (the store would not trust and sign the saved value, e.g. hidden characters): one more line
    /// saying it opens in the basic shape.
    static func confirmation(for plan: Plan, signed: Bool = true) -> String {
        let headline = plan.isUpdate
            ? "프리셋 '\(plan.preset.name)'을 이 세션으로 업데이트했어"
            : "프리셋 '\(plan.preset.name)'으로 저장했어"
        let text = "\(headline)\n명령: \(plan.preset.command)\n폴더: \(plan.preset.folder)"
        return signed ? text : text + "\n" + unsignedNote
    }

    static let unsignedNote = "서명 안 됨 — 기본 모양으로 열려 / unsigned, opens in the basic shape"
}

/// Pane and store glue for saving a session as a preset (menu and MCP tool).
/// Main thread only.
enum FloatSessionPresetAction {
    /// Reads the pane's state, applies `FloatSessionPreset.plan`, and writes the store.
    static func save(
        pane: Ghostty.SurfaceView,
        mode: FloatSessionPreset.Mode,
        requestedName: String?,
        store: FloatPresetStore = .shared
    ) throws -> FloatSessionPreset.Plan {
        let paneID = pane.id.uuidString
        let plan = try FloatSessionPreset.plan(
            sessionID: FloatUsageMonitor.shared.byPane[paneID]?.sessionID,
            mode: mode,
            requestedName: requestedName,
            launch: pane.floatLaunch,
            folder: FloatSessionPreset.tildePath(pane.pwd ?? NSHomeDirectory()),
            profileID: currentProfileID(of: pane),
            existing: store.presets)
        if plan.isUpdate {
            store.update(plan.preset)
        } else {
            store.add(plan.preset)
        }
        return plan
    }

    /// The pane's login: the live Claude status when there is one, else the launch record.
    private static func currentProfileID(of pane: Ghostty.SurfaceView) -> String? {
        guard let status = FloatUsageMonitor.shared.byPane[pane.id.uuidString] else {
            return pane.floatLaunch?.profileID
        }
        return FloatProfileStore.shared.profile(configDirectory: status.configDirectory).id
    }

    /// Pane ⋯ / right-click menu entry point: notification on success, alert on failure.
    static func saveFromMenu(pane: Ghostty.SurfaceView, mode: FloatSessionPreset.Mode) {
        do {
            let plan = try save(pane: pane, mode: mode, requestedName: nil)
            let body = FloatSessionPreset.confirmation(for: plan, signed: FloatPresetStore.shared.isTrusted(plan.preset))
            pane.showUserNotification(title: "📌 프리셋", body: body, requireFocus: false)
        } catch let error as FloatSessionPreset.PlanError {
            pane.showUserNotification(title: "프리셋으로 저장하지 못했어", body: error.message, requireFocus: false)
        } catch {
            pane.showUserNotification(title: "📌 프리셋 저장 실패", body: error.localizedDescription, requireFocus: false)
        }
    }

    /// MCP `preset_save_session` handler, called after the pane is verified.
    static func fromTool(paneID: String, args: [String: Any]) -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        guard let uuid = UUID(uuidString: paneID),
              let pane = (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: uuid) else {
            return .failure(.init(message: "이 패널을 Floaterm에서 찾을 수 없어 (FLOATTERM_PANE_ID 확인)"))
        }
        let rawMode = args["mode"] as? String ?? FloatSessionPreset.Mode.new.rawValue
        guard let mode = FloatSessionPreset.Mode(rawValue: rawMode) else {
            return .failure(.init(message: "mode는 new 또는 update_current 중 하나여야 해"))
        }
        do {
            let plan = try save(pane: pane, mode: mode, requestedName: args["name"] as? String)
            return .success(.init(text: FloatSessionPreset.confirmation(
                for: plan, signed: FloatPresetStore.shared.isTrusted(plan.preset))))
        } catch let error as FloatSessionPreset.PlanError {
            return .failure(.init(message: error.message))
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }
}
