import CoreFoundation
import Foundation

/// Runs local-API calls on the same handlers the controller pane uses. Every tool an app can call has a route
/// here (FloatAPIDriftTests checks this against float/api/tools.json); reserved tools (messenger_*) have none
/// and answer not_available. Pane-bound and never-listed tools are refused before this point.
enum FloatAPIDispatch {
    /// Handled through FloatControllerTools.perform (the controller's own tools, without the pane check).
    static let controllerRoutes: Set<String> = [
        "presets_list",
        "pane_send_text",
        "preset_launch", "pane_open", "pane_close", "pane_set_role", "pane_resume", "sessions_restore_all",
        "preset_create", "presets_reload",
        "client_exec_start", "job_handoff", "client_exec_status", "client_exec_cancel", "job_view",
        "remote_send", "remote_replies", "remote_cdp",
        "peers_list", "peer_invite", "peer_join", "peer_confirm", "peer_remove", "peer_send", "peer_presets",
        "peer_inbox", "peer_reply",
        "app_apply_update",
    ]

    /// Handled here with the app as the caller.
    static let ownRoutes: Set<String> = [
        "todo_list", "todo_done_list", "todo_add", "todo_update", "todo_delete", "todo_restore",
        "chat_send", "lists_all", "list_get", "schedule_list", "practice_summary", "avatar_list", "avatar_get",
        "rpg_sheet", "rpg_quests",
        "panes_list", "events_since", "pane_answer_prompt", "hosts_list", "pane_wake", "remote_wake",
        "alert_post",
    ]

    static let routes: Set<String> = controllerRoutes.union(ownRoutes)

    static func handles(_ tool: String) -> Bool { routes.contains(tool) }

    /// The caller pane ID handlers see for an app: never a real pane, so pane-only checks never match it.
    static func callerID(_ app: FloatAPIApp) -> String { "api:" + app.id }

    static func isValidAppID(_ id: String) -> Bool {
        id.range(of: #"\A[0-9a-f]{1,32}\z"#, options: .regularExpression) != nil
    }

    /// True for a caller ID `callerID` made (an app, not a pane).
    static func isAPICaller(_ id: String) -> Bool { id.hasPrefix("api:") }

    /// Tools that act on a pane by UUID, and the argument naming it. pane_wake resolves a role when it runs.
    static let paneTargets: [String: String] = [
        "pane_send_text": "paneID", "pane_answer_prompt": "paneID", "pane_close": "paneID", "pane_set_role": "paneID",
        "pane_resume": "pane",
    ]

    /// Pure: the call's arguments with the pane it names in canonical form (uppercase UUID string), or nil when
    /// that argument is not exactly a UUID. Guards, the owner question and handlers then all see one spelling:
    /// handlers trim and uppercase on their own, so a padded or odd spelling must never reach them.
    static func canonicalPaneArgs(tool: String, args: [String: Any]) -> [String: Any]? {
        guard let key = paneTargets[tool], let value = args[key] else { return args }
        guard let text = value as? String, let uuid = UUID(uuidString: text), text.count == 36 else { return nil }
        var out = args
        out[key] = uuid.uuidString
        return out
    }

    /// Pure: why an app may not act on the pane this call names, or nil. Never the controller pane, never an
    /// assistant pane (which holds the owner's logins and errands): either would let an app drive everything
    /// else through it.
    static func protectedPaneRefusal(tool: String, args: [String: Any], controllerPaneID: String?,
                                     roleOf: (String) -> String?) -> String? {
        guard let key = paneTargets[tool] else { return nil }
        guard let target = args[key] as? String, !target.isEmpty else { return nil }
        return protectedPaneRefusal(paneID: target, controllerPaneID: controllerPaneID, roleOf: roleOf)
    }

    static func protectedPaneRefusal(paneID: String, controllerPaneID: String?, roleOf: (String) -> String?) -> String? {
        if let controllerPaneID, paneID.caseInsensitiveCompare(controllerPaneID) == .orderedSame {
            return "연결된 앱은 컨트롤러 패널을 건드릴 수 없어"
        }
        // Role lookups are by the stored (uppercase) UUID string; try both spellings.
        let role = roleOf(paneID) ?? roleOf(paneID.uppercased())
        if FloatAssistant.isAssistantRole(role) { return "연결된 앱은 비서 패널을 건드릴 수 없어" }
        return nil
    }

    /// Tools that start a command which may resume a Claude session by id: pane_open and preset_create take the
    /// command, preset_launch runs the preset's.
    static let commandTools: Set<String> = ["pane_open", "preset_create", "preset_launch"]

    private static let uuidPattern = try! NSRegularExpression(
        pattern: #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#)

    /// Pure: every UUID in the text (anywhere, any flag: `--resume`, `-r`, `--resume=`, a shell wrapper), lowercase.
    static func sessionIDs(in text: String) -> Set<String> {
        let range = NSRange(text.startIndex..., in: text)
        return Set(uuidPattern.matches(in: text, range: range).compactMap { match in
            Range(match.range, in: text).map { text[$0].lowercased() }
        })
    }

    /// Pure: the Claude sessions an app may never start again elsewhere (lowercase): the controller's (the one
    /// remembered for it, and the one its pane runs now) and every assistant pane's. A copy of either session
    /// would carry its context and standing without the pane guard.
    static func protectedSessions(controllerSessionID: String?, controllerPaneID: String?,
                                  panes: [(paneID: String, sessionIDs: [String])],
                                  roleOf: (String) -> String?) -> Set<String> {
        var out = Set(controllerSessionID.map { sessionIDs(in: $0) } ?? [])
        for pane in panes {
            let isController = controllerPaneID.map { pane.paneID.caseInsensitiveCompare($0) == .orderedSame } ?? false
            let role = roleOf(pane.paneID) ?? roleOf(pane.paneID.uppercased())
            guard isController || FloatAssistant.isAssistantRole(role) else { continue }
            for raw in pane.sessionIDs { out.formUnion(sessionIDs(in: raw)) }
        }
        return out
    }

    /// Characters a shell could use to assemble a session id the UUID match does not see (quotes, escapes,
    /// expansions, command separators, line breaks).
    static let shellAssembly: Set<Character> = ["'", "\"", "\\", "$", "`", ";", "|", "&", "\n", "\r"]

    /// Pure: the resume flags in `command` (quotes and backslashes ignored, so `"-r"` still counts).
    /// `continues` = -c / --continue, or a short-flag cluster with c; `resumes` = any resume or continue flag.
    static func resumeFlags(in command: String) -> (resumes: Bool, continues: Bool) {
        let bare = String(command.filter { $0 != "'" && $0 != "\"" && $0 != "\\" }).lowercased()
        var resumes = false, continues = false
        for token in bare.split(whereSeparator: { $0.isWhitespace || $0 == ";" || $0 == "|" || $0 == "&" }) {
            let word = String(token)
            if word == "--continue" || word.hasPrefix("--continue=") { resumes = true; continues = true }
            if word == "--resume" || word.hasPrefix("--resume=") { resumes = true }
            if word.hasPrefix("-"), !word.hasPrefix("--"), word.count > 1 {
                let letters = word.dropFirst()
                if letters.contains("c") { resumes = true; continues = true }
                if letters.contains("r") { resumes = true }
            }
        }
        return (resumes, continues)
    }

    /// Pure: why an app may not start `command` in `folder`, or nil. Refused: a protected session named in it; a
    /// resume or continue flag next to shell assembly characters (the id could be put together past the match);
    /// a continue flag in a protected pane's folder, or with no folder while any folder is protected (it would
    /// open that folder's latest session, likely the protected one).
    static func protectedSessionRefusal(command: String?, protected: Set<String>, folder: String? = nil,
                                        protectedFolders: Set<String> = []) -> String? {
        guard let command else { return nil }
        let refusal = "연결된 앱은 컨트롤러나 비서 패널의 세션을 이어 열 수 없어"
        if !protected.isEmpty, !sessionIDs(in: command).isDisjoint(with: protected) { return refusal }
        let flags = resumeFlags(in: command)
        guard flags.resumes else { return nil }
        if command.contains(where: { shellAssembly.contains($0) }) {
            return "세션을 이어 여는 명령엔 따옴표·\\·$·`·;·|·& 를 쓸 수 없어"
        }
        if flags.continues, !protectedFolders.isEmpty {
            guard let folder else { return refusal }
            if protectedFolders.contains(folder) { return refusal }
        }
        return nil
    }

    /// Pure: a folder as compared for the continue rule (`~` expanded, standardized, written `~/...` inside home).
    static func folderKey(_ raw: String?, home: String = NSHomeDirectory()) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return FloatPaneOpenRules.normalizedFolder(raw, home: home)
    }

    /// Main thread: the working folders of the controller pane and every assistant pane (folderKey form).
    static func liveProtectedFolders() -> Set<String> {
        let monitor = FloatUsageMonitor.shared
        var out = Set<String>()
        for entry in FloatControllerTools.allPanes() {
            let id = entry.pane.id.uuidString.uppercased()
            let role = FloatPaneRoleStore.shared.role(of: id)
            guard FloatController.isController(id) || FloatAssistant.isAssistantRole(role) else { continue }
            for raw in [monitor.byPane[id]?.cwd, entry.pane.pwd] {
                if let key = folderKey(raw) { out.insert(key) }
            }
        }
        return out
    }

    /// Main thread: the folder a commandTools call would start in (preset_launch: its preset's).
    static func startedFolder(tool: String, args: [String: Any]) -> String? {
        guard commandTools.contains(tool) else { return nil }
        if tool == "preset_launch" { return folderKey(FloatAPIOwnerAsk.presetInfo(tool: tool, args: args)?.folder) }
        return folderKey(args["folder"] as? String)
    }

    /// Main thread: the refusal for a commandTools call against live state, or nil.
    static func liveCommandRefusal(tool: String, args: [String: Any]) -> String? {
        guard commandTools.contains(tool) else { return nil }
        return protectedSessionRefusal(command: startedCommand(tool: tool, args: args), protected: liveProtectedSessions(),
                                       folder: startedFolder(tool: tool, args: args),
                                       protectedFolders: liveProtectedFolders())
    }

    /// Main thread: protectedSessions from live state (the usage monitor's sessions and each pane's launch line).
    static func liveProtectedSessions() -> Set<String> {
        let monitor = FloatUsageMonitor.shared
        var sessions: [String: [String]] = [:]
        for (paneID, status) in monitor.byPane {
            if let session = status.sessionID { sessions[paneID.uppercased(), default: []].append(session) }
        }
        for entry in FloatControllerTools.allPanes() {
            if let command = entry.pane.floatLaunch?.command {
                sessions[entry.pane.id.uuidString.uppercased(), default: []].append(command)
            }
        }
        return protectedSessions(controllerSessionID: FloatController.sessionID, controllerPaneID: FloatController.paneID,
                                 panes: sessions.map { (paneID: $0.key, sessionIDs: $0.value) },
                                 roleOf: { FloatPaneRoleStore.shared.role(of: $0) })
    }

    /// Main thread: the command a commandTools call would start (preset_launch: the preset it resolves to).
    static func startedCommand(tool: String, args: [String: Any]) -> String? {
        guard commandTools.contains(tool) else { return nil }
        if tool == "preset_launch" { return FloatAPIOwnerAsk.presetInfo(tool: tool, args: args)?.command }
        return args["command"] as? String
    }

    /// panes_list rows for an app: no account emails or profile names, working folders by last component only.
    static func appPaneRows(_ rows: [[String: Any]]) -> [[String: Any]] {
        rows.map { row in
            var out = row
            out.removeValue(forKey: "email")
            out.removeValue(forKey: "profileName")
            if let cwd = row["cwd"] as? String { out["cwd"] = FloatAPIService.lastComponent(cwd) }
            return out
        }
    }

    /// Main thread only. Calls back once (on the main thread or a tool's own queue).
    static func run(tool: String, args: [String: Any], app: FloatAPIApp, completion: @escaping FloatBrowserControl.Completion) {
        let caller = callerID(app)
        if let refusal = protectedPaneRefusal(tool: tool, args: args, controllerPaneID: FloatController.paneID,
                                              roleOf: { FloatPaneRoleStore.shared.role(of: $0) }) {
            return completion(.failure(.init(message: refusal)))
        }
        if tool == "pane_open", FloatPaneOpenRules.usesEngine(args) {
            let request: FloatPaneOpenRules.OpenRequest
            switch FloatPaneOpenRules.parseOpen(args, FloatPaneOpenTools.environment()) {
            case .failure(let refusal): return completion(.failure(.init(message: refusal.message)))
            case .success(let parsed): request = parsed
            }
            guard let approved = args[FloatAPIOwnerAsk.engineApprovalKey] as? FloatAPIOwnerAsk.PresetInfo,
                  approved.command.utf8.elementsEqual(request.preset.command.utf8),
                  approved.folder.utf8.elementsEqual(request.preset.folder.utf8) else {
                return completion(.failure(.init(message: "alt_engine_approval_changed")))
            }
            if let refusal = protectedSessionRefusal(command: request.preset.command, protected: liveProtectedSessions(),
                                                     folder: folderKey(request.preset.folder),
                                                     protectedFolders: liveProtectedFolders()) {
                return completion(.failure(.init(message: refusal)))
            }
            return completion(.success(.init(text: FloatPaneOpenTools.open(request, callerPaneID: caller))))
        }
        // Checked when the call runs (after any owner question), against the panes as they are now.
        if let refusal = liveCommandRefusal(tool: tool, args: args) {
            return completion(.failure(.init(message: refusal)))
        }
        if controllerRoutes.contains(tool) {
            return FloatControllerTools.perform(tool: tool, callerPaneID: caller, args: args, completion: completion)
        }
        switch tool {
        case "todo_list", "todo_done_list", "todo_add", "todo_update", "todo_delete", "todo_restore":
            completion(FloatTodoTools.run(tool: tool, args: args,
                                          caller: .app(id: app.id, name: app.name, internet: app.tools != nil,
                                                       ownTodosOnly: app.isAssistant))
                .map { FloatBrowserControl.Output(text: $0) })
        case "chat_send":
            completion(FloatChatTools.reply(args: args, isController: true,
                                            chat: FloatMobileChat(config: FloatMobileChatConfig.load()),
                                            appName: app.name))
        case "alert_post":
            // The alerts tab's own store, then the phone push; never the chat, events or other files.
            completion(FloatAlertTools.reply(args: args, store: .shared, appName: app.name,
                                             delivered: { FloatMobileServer.shared.deliverAlert($0) }))
        case "panes_list":
            completion(.success(.init(text: FloatControllerTools.json(appPaneRows(FloatControllerTools.panesList())))))
        case "events_since":
            let cursor = UInt64(max(0, args["cursor"] as? Int ?? 0))
            let limit = min(max(args["limit"] as? Int ?? 100, 1), 500)
            let page = FloatEventLog.shared.read(since: cursor, limit: limit)
            // The service scrubs the whole reply afterwards; each line is also filtered and sanitized here.
            completion(.success(.init(text: FloatAPIService.eventsPage(page, app: app, scrub: { $0 }))))
        case "pane_answer_prompt":
            FloatControllerTools.answerPrompt(tool: tool, callerPaneID: caller, args: args, by: .app, appID: app.id,
                                              completion: completion)
        case "hosts_list":
            // Probing every host is slow and noisy: only when the app asks for it.
            var probed = args
            if probed["check"] == nil { probed["check"] = false }
            FloatRemoteTools.run(tool: tool, args: probed, completion: completion)
        case "lists_all", "list_get":
            // An assistant sees to-dos only through todo_list, which keeps to its own.
            if app.isAssistant, tool == "list_get", (args["name"] as? String) == "todos" {
                return completion(.failure(.init(message: "외부 비서는 할 일을 todo_list 로만 봐")))
            }
            // Read as a plain caller: controller-only lists stay out of reach.
            let listCaller = FloatListCaller(isController: false, paneID: caller, role: nil, sessionID: nil)
            // Collectors may run for a while: never on the main thread.
            DispatchQueue.global(qos: .userInitiated).async {
                let result = FloatListTools.execute(tool: tool, args: args, caller: listCaller, refresher: FloatListsLive.shared)
                DispatchQueue.main.async { completion(result.map { .init(text: $0) }) }
            }
        case "rpg_sheet", "rpg_quests":
            FloatRPGTools.run(tool: tool, args: args, completion: completion)
        case "schedule_list":
            completion(FloatScheduleTools.execute(tool: tool, callerPaneID: caller, args: args, isController: false,
                                                  store: .shared, roleOf: { FloatPaneRoleStore.shared.role(of: $0) },
                                                  paneExists: { FloatControllerTools.surface($0) != nil })
                .map { .init(text: $0) })
        case "pane_wake":
            completion(wake(args, app: app, store: .shared, controllerPaneID: FloatController.paneID,
                            paneIDs: FloatControllerTools.allPanes().map { $0.pane.id.uuidString },
                            roleOf: { FloatPaneRoleStore.shared.role(of: $0) },
                            clientOf: { FloatControllerTools.surface($0)?.floatLaunch?.client }))
        case "remote_wake":
            FloatRemoteTools.runWake(args: args, app: app, completion: completion)
        case "practice_summary":
            completion(FloatPracticeTools.summary(args: args, callerRole: nil, store: .shared)
                .map { .init(text: $0) }.mapError { .init(message: $0.message) })
        case "avatar_list", "avatar_get":
            completion(FloatAvatarTools.reply(tool: tool, args: args, isController: false, store: FloatAvatarStore()))
        default:
            completion(.failure(.init(message: "not_available")))
        }
    }

    /// Main thread. Resolve the live role and save a fixed notice for the schedule delivery tick.
    static func wake(_ args: [String: Any], app: FloatAPIApp, store: FloatScheduleStore, controllerPaneID: String?,
                     paneIDs: [String], roleOf: (String) -> String?, clientOf: (String) -> FloatClient?,
                     now: Date = Date(), record: (String, String, [String: Any], Date) -> Void = { type, paneID, fields, now in
                         FloatEvents.record(type, paneID: paneID, fields: fields, now: now)
                     }) -> FloatAPIService.ToolResult {
        guard isValidAppID(app.id) else { return .failure(.init(message: "앱 ID 형식이 올바르지 않아")) }
        guard Set(args.keys).isSubset(of: ["target", "count", "tag"]) else {
            return .failure(.init(message: "target, count, tag 만 줄 수 있어"))
        }
        guard let role = args["target"] as? String, UUID(uuidString: role) == nil, FloatPaneRoleRules.refusal(role) == nil else {
            return .failure(.init(message: "target 에 패널 역할 이름을 줘"))
        }
        guard let number = args["count"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let count = Int(exactly: number.doubleValue), (1...9999).contains(count) else {
            return .failure(.init(message: "count 는 1~9999 사이 정수야"))
        }
        var suffix = ""
        if let raw = args["tag"] {
            guard let tag = raw as? String, tag.range(of: #"\A[A-Za-z0-9._:-]{1,40}\z"#, options: .regularExpression) != nil else {
                return .failure(.init(message: "tag 는 영문·숫자·._:- 만 써 (1~40자)"))
            }
            suffix = " (\(tag))"
        }
        let matches = FloatSchedule.paneIDs(forRole: role, among: paneIDs, roleOf: roleOf)
        guard matches.count == 1, let paneID = matches.first, let resolvedRole = roleOf(paneID) else {
            return .failure(.init(message: matches.isEmpty ? "그 역할의 패널을 찾을 수 없어" : "그 역할의 패널이 여러 개야"))
        }
        if let refusal = protectedPaneRefusal(paneID: paneID, controllerPaneID: controllerPaneID, roleOf: roleOf)
            ?? FloatClientAdapters.readinessRefusal(for: clientOf(paneID)) {
            return .failure(.init(message: refusal))
        }
        let target = FloatSchedule.roleTarget(resolvedRole)
        let by = "app:\(app.id)"
        let text = "[앱 id=\(app.id) · 믿지 않음] 새 이벤트 \(count)건\(suffix)이 왔어. 확인해"
        let pending = FloatSchedule.pendingWake(in: store.entries, target: target, by: by)
        let deferredUntil = store.wakeCooldownEnd(target: target, by: by).flatMap { $0 > now ? $0 : nil }
        let entry: FloatSchedule.Entry
        let status: String
        switch FloatSchedule.make(["text": text], target: target, by: by, existing: store.entries,
                                  now: now, wakeAt: deferredUntil ?? now) {
        case .failure(let refusal):
            return .failure(.init(message: refusal.message))
        case .success(let made):
            if var pending {
                pending.text = made.text
                if let deferredUntil { pending.nextAt = deferredUntil }
                store.update(id: pending.id, to: pending)
                entry = pending
                status = "updated"
            } else {
                store.add(made)
                entry = made
                status = "added"
            }
        }
        record("schedule_\(status)", paneID, [
            "id": entry.id, "target": entry.target, "every": NSNull(), "app": app.id, "by": "app",
        ], now)
        return .success(.init(text: FloatControllerTools.json([
            "status": deferredUntil == nil ? status : "deferred", "schedule": FloatScheduleTools.row(entry),
        ])))
    }
}
