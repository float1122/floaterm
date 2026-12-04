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
        "client_exec_start", "client_exec_status", "client_exec_cancel",
        "remote_send", "remote_replies", "remote_cdp",
        "peers_list", "peer_invite", "peer_join", "peer_confirm", "peer_remove", "peer_send", "peer_presets",
        "peer_inbox", "peer_reply",
        "app_apply_update",
    ]

    /// Handled here with the app as the caller.
    static let ownRoutes: Set<String> = [
        "todo_list", "todo_done_list", "todo_add", "todo_update", "todo_delete", "todo_restore",
        "chat_send", "lists_all", "list_get", "schedule_list", "practice_summary", "avatar_list", "avatar_get",
        "panes_list", "events_since", "pane_answer_prompt", "hosts_list",
    ]

    static let routes: Set<String> = controllerRoutes.union(ownRoutes)

    static func handles(_ tool: String) -> Bool { routes.contains(tool) }

    /// The caller pane ID handlers see for an app: never a real pane, so pane-only checks never match it.
    static func callerID(_ app: FloatAPIApp) -> String { "api:" + app.id }

    /// True for a caller ID `callerID` made (an app, not a pane).
    static func isAPICaller(_ id: String) -> Bool { id.hasPrefix("api:") }

    /// Tools that act on a pane, and the argument naming it.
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
        if let controllerPaneID, target.caseInsensitiveCompare(controllerPaneID) == .orderedSame {
            return "연결된 앱은 컨트롤러 패널을 건드릴 수 없어"
        }
        // Role lookups are by the stored (uppercase) UUID string; try both spellings.
        let role = roleOf(target) ?? roleOf(target.uppercased())
        if FloatAssistant.isAssistantRole(role) { return "연결된 앱은 비서 패널을 건드릴 수 없어" }
        return nil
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
        if controllerRoutes.contains(tool) {
            return FloatControllerTools.perform(tool: tool, callerPaneID: caller, args: args, completion: completion)
        }
        switch tool {
        case "todo_list", "todo_done_list", "todo_add", "todo_update", "todo_delete", "todo_restore":
            completion(FloatTodoTools.run(tool: tool, args: args, caller: .app(id: app.id, name: app.name))
                .map { FloatBrowserControl.Output(text: $0) })
        case "chat_send":
            completion(FloatChatTools.reply(args: args, isController: true,
                                            chat: FloatMobileChat(config: FloatMobileChatConfig.load()),
                                            appName: app.name))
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
            // Read as a plain caller: controller-only lists stay out of reach.
            let listCaller = FloatListCaller(isController: false, paneID: caller, role: nil, sessionID: nil)
            // Collectors may run for a while: never on the main thread.
            DispatchQueue.global(qos: .userInitiated).async {
                let result = FloatListTools.execute(tool: tool, args: args, caller: listCaller, refresher: FloatListsLive.shared)
                DispatchQueue.main.async { completion(result.map { .init(text: $0) }) }
            }
        case "schedule_list":
            completion(FloatScheduleTools.execute(tool: tool, callerPaneID: caller, args: args, isController: false,
                                                  store: .shared, roleOf: { FloatPaneRoleStore.shared.role(of: $0) },
                                                  paneExists: { FloatControllerTools.surface($0) != nil })
                .map { .init(text: $0) })
        case "practice_summary":
            completion(FloatPracticeTools.summary(args: args, callerRole: nil, store: .shared)
                .map { .init(text: $0) }.mapError { .init(message: $0.message) })
        case "avatar_list", "avatar_get":
            completion(FloatAvatarTools.reply(tool: tool, args: args, isController: false, store: FloatAvatarStore()))
        default:
            completion(.failure(.init(message: "not_available")))
        }
    }
}
