import AppKit
import Foundation
import OSLog

/// Stable role addresses (sessions lost reports because cross-session names changed on every
/// restart or account switch). Claude Code names a session in its registry (`sessions/<pid>.json`, what ListAgents
/// and SendMessage use) from the folder plus a random suffix ("control-room-42"), unless the session was named:
/// `/rename <name>` (or `--name`, `CLAUDE_CODE_SESSION_NAME`) registers it with source "user", and that name is the
/// address. A pane keeps a role here; whenever a new Claude process starts in it (restart, account switch,
/// pane_resume, app relaunch), FloatTerm types `/rename <role>` once that Claude is idle. Pure rules, unit-tested.
enum FloatPaneRoleRules {
    /// The controller pane's role when none was set: a fixed controller address that never changes.
    static let controllerDefault = "control-room"
    static let maxLength = 40

    /// Persisted roles, by uppercase pane ID.
    struct Roles: Codable, Equatable {
        var panes: [String: String] = [:]

        func role(of paneID: String) -> String? {
            panes[paneID.uppercased()]
        }

        /// Sets `role` for the pane; nil clears it.
        mutating func set(_ paneID: String, role: String?) {
            panes[paneID.uppercased()] = role
        }
    }

    /// nil when `role` is a usable address; otherwise why not, in Korean. Letters (any script), digits, `-`, `_`
    /// and `.`; it starts with a letter or digit, so the typed `/rename <role>` is one plain word.
    static func refusal(_ role: String) -> String? {
        guard !role.isEmpty else { return "role 이 비어 있어" }
        guard role.count <= maxLength else { return "role 은 \(maxLength)자까지야" }
        guard let first = role.first, first.isLetter || first.isNumber else { return "role 은 글자나 숫자로 시작해야 해" }
        let allowed = role.allSatisfy { char in
            char.isLetter || char.isNumber || char == "-" || char == "_" || char == "."
        }
        guard allowed, !role.unicodeScalars.contains(where: FloatNudgeGate.isUnsafe) else {
            return "role 은 글자·숫자·-·_·. 만 써 (띄어쓰기 없이)"
        }
        return nil
    }

    /// The pane's role now: the one set for it, else `controllerDefault` for the controller pane.
    static func effective(paneID: String, roles: Roles, controllerPaneID: String?) -> String? {
        if let role = roles.role(of: paneID) { return role }
        guard let controllerPaneID, paneID.caseInsensitiveCompare(controllerPaneID) == .orderedSame else { return nil }
        return controllerDefault
    }

    /// Another pane among `paneIDs` that already answers to `role` (case-insensitive), or nil.
    static func holder(of role: String, except paneID: String, paneIDs: [String], roles: Roles,
                       controllerPaneID: String?) -> String? {
        paneIDs.first { other in
            other.caseInsensitiveCompare(paneID) != .orderedSame
                && effective(paneID: other, roles: roles, controllerPaneID: controllerPaneID)
                    .map { $0.caseInsensitiveCompare(role) == .orderedSame } == true
        }
    }

    /// True when the Claude that started at `claudeStart` (microseconds) has not been named yet.
    static func needsRename(role: String?, claudeStart: Int64?, renamedStart: Int64?) -> Bool {
        guard role != nil, let claudeStart else { return false }
        return renamedStart != claudeStart
    }

    /// The line typed into the pane.
    static func renameLine(_ role: String) -> String {
        "/rename \(role)"
    }
}

/// pane-roles.json and the Claude processes already named. Main thread only.
final class FloatPaneRoleStore {
    static let shared = FloatPaneRoleStore(fileURL: FloatPaths.supportDirectory.appendingPathComponent("pane-roles.json"))

    private static let logger = Logger(subsystem: "do.float.term", category: "roles")

    private(set) var roles: FloatPaneRoleRules.Roles
    /// Pane ID (uppercase) → start (microseconds) of the Claude process that got its `/rename`. Not persisted: an app
    /// restart restarts every pane's Claude anyway.
    private(set) var renamed: [String: Int64] = [:]
    #if DEBUG
    static var automationRole: ((String) -> String?)?
    static var automationRenamed: ((String, Int64) -> Void)?
    #endif

    private let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(FloatPaneRoleRules.Roles.self, from: data) {
            roles = decoded
        } else {
            roles = .init()
        }
    }

    func role(of paneID: String) -> String? {
        #if DEBUG
        if let automationRole = Self.automationRole { return automationRole(paneID) }
        #endif
        return FloatPaneRoleRules.effective(paneID: paneID, roles: roles, controllerPaneID: FloatController.paneID)
    }

    /// Sets or clears a pane's role; the running Claude is renamed again at the next idle moment.
    func set(_ paneID: String, role: String?) {
        roles.set(paneID, role: role)
        renamed[paneID.uppercased()] = nil
        save()
    }

    func noteRenamed(_ paneID: String, claudeStart: Int64) {
        #if DEBUG
        if let automationRenamed = Self.automationRenamed { return automationRenamed(paneID, claudeStart) }
        #endif
        renamed[paneID.uppercased()] = claudeStart
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(roles).write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error("roles save failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Controller-only pane_set_role.
enum FloatPaneRoleTools {
    static let names: Set<String> = ["pane_set_role"]

    static func run(_ args: [String: Any], callerPaneID: String, now: Date = Date()) -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        guard let rawID = args["paneID"] as? String, !rawID.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .failure(.init(message: "paneID 가 필요해 (panes_list 의 paneID)"))
        }
        let paneID = rawID.trimmingCharacters(in: .whitespaces).uppercased()
        guard FloatControllerTools.surface(paneID) != nil else {
            return .failure(.init(message: "패널을 찾을 수 없어 (paneID 확인, panes_list)"))
        }
        let store = FloatPaneRoleStore.shared
        let raw = (args["role"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let role: String? = raw.isEmpty ? nil : raw
        if let role {
            if let reason = FloatPaneRoleRules.refusal(role) { return .failure(.init(message: reason)) }
            let open = FloatControllerTools.allPanes().map { $0.pane.id.uuidString }
            if let holder = FloatPaneRoleRules.holder(of: role, except: paneID, paneIDs: open, roles: store.roles,
                                                      controllerPaneID: FloatController.paneID) {
                return .failure(.init(message: "그 role 은 다른 패널(\(holder))이 쓰고 있어. 그쪽을 먼저 바꾸거나 지워"))
            }
        }
        store.set(paneID, role: role)
        let effective = store.role(of: paneID)
        FloatEvents.record("pane_role_set", paneID: callerPaneID, fields: [
            "target": paneID, "role": effective.map { $0 as Any } ?? NSNull(),
        ], now: now)
        return .success(.init(text: FloatControllerTools.json([
            "status": role == nil ? "cleared" : "set",
            "paneID": paneID,
            "role": effective.map { $0 as Any } ?? NSNull(),
            "note": effective == nil ? "역할이 없어서 이름을 바꾸지 않아"
                : "그 패널의 Claude가 쉴 때 /rename \(effective!) 를 쳐 줘. 재시작·계정 교체 뒤에도 다시 쳐",
        ])))
    }
}

/// Types `/rename <role>` into each role pane once per Claude process, when that Claude is idle. The process scan
/// runs off the main thread every `tick`. Main thread only.
final class FloatPaneRoleRenamer {
    static let shared = FloatPaneRoleRenamer()
    static let tick: TimeInterval = 10

    private static let logger = Logger(subsystem: "do.float.term", category: "roles")

    private var timer: Timer?
    private var scanning = false
    private let queue = DispatchQueue(label: "do.float.term.roles", qos: .utility)

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in self?.check() }
    }

    private func check() {
        guard !scanning else { return }
        let store = FloatPaneRoleStore.shared
        var targets: [String: (role: String, root: FloatPaneRoot)] = [:]
        for entry in FloatControllerTools.allPanes() {
            let id = entry.pane.id.uuidString
            guard let role = store.role(of: id), let root = FloatPaneRoots.shared.root(for: id) else { continue }
            targets[id] = (role, root)
        }
        guard !targets.isEmpty else { return }
        scanning = true
        queue.async {
            let candidates = FloatProcessTable.candidates()
            let trusted = FloatPeerAuth.trustedClaudeExecutables()
            let starts = targets.reduce(into: [String: Int64]()) { result, entry in
                result[entry.key] = FloatPeerAuth.liveClaudeStartMicros(paneID: entry.key, root: entry.value.root,
                                                                       trusted: trusted, in: candidates)
            }
            DispatchQueue.main.async { self.apply(targets.mapValues(\.role), starts: starts) }
        }
    }

    #if DEBUG
    func automationApply(_ roles: [String: String], starts: [String: Int64], now: Date) {
        apply(roles, starts: starts, now: now)
    }
    #endif

    private func apply(_ roles: [String: String], starts: [String: Int64], now: Date = Date()) {
        scanning = false
        let store = FloatPaneRoleStore.shared
        let monitor = FloatUsageMonitor.shared
        for (paneID, role) in roles {
            // The role may have changed while the scan ran.
            guard store.role(of: paneID) == role, let start = starts[paneID],
                  FloatPaneRoleRules.needsRename(role: role, claudeStart: start, renamedStart: store.renamed[paneID.uppercased()]),
                  let surface = FloatControllerTools.surface(paneID) else { continue }
            guard FloatClientAdapters.readinessRefusal(for: surface.floatLaunch?.client) == nil else { continue }
            let started = Date(timeIntervalSince1970: TimeInterval(start) / 1_000_000)
            // `/rename` is a local command (no model turn), so subagents or background shells do not hold it back;
            // only an idle prompt written by this very Claude does.
            guard FloatNudgeGate.refusal(state: monitor.states[paneID], claudeStartedAt: started,
                                         subagents: 0, backgroundBusy: false) == nil else { continue }
            store.noteRenamed(paneID, claudeStart: start)
            FloatControllerTools.typeAndSubmit(FloatPaneRoleRules.renameLine(role), to: surface)
            FloatEvents.record("pane_role_renamed", paneID: paneID, fields: ["role": role], now: now)
            Self.logger.notice("renamed pane=\(paneID, privacy: .public)")
        }
    }
}
