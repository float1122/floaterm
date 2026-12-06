import Foundation

/// Per-pane to-do tools: each authenticated pane manages only its own assigned to-dos.
/// The caller is the pane the MCP connection belongs to (kernel-verified in FloatBrowserControl);
/// a sessionID in the arguments is never trusted. Controller tools keep full power (FloatTodoTools).
enum FloatTodoMineTools {
    static let names: Set<String> = ["todo_mine_list", "todo_mine_add", "todo_mine_update"]

    static func handles(_ tool: String) -> Bool {
        names.contains(tool)
    }

    /// Floaterm ownership identity, not necessarily a provider's conversation/session ID.
    /// Non-Claude identities are app-owned pane namespaces until lifecycle adapters exist.
    static func ownershipID(client: FloatClient?, paneID: String, claudeSession: String?) -> String? {
        if !FloatClientAdapters.isNonClaude(client) {
            return claudeSession.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let client, client == .codex || client == .gemini,
              let pane = UUID(uuidString: paneID) else { return nil }
        return "floaterm-pane:\(client.rawValue):\(pane.uuidString)"
    }

    /// Client metadata is read from the app's surface; a stale Claude hook cannot rename another client.
    static func sessionID(forPane paneID: String) -> String? {
        ownershipID(client: FloatControllerTools.surface(paneID)?.floatLaunch?.client, paneID: paneID,
                    claudeSession: FloatUsageMonitor.shared.byPane[paneID]?.sessionID)
    }

    /// Runs a per-pane tool and hands the output to the control completion.
    static func run(tool: String, callerPaneID: String, args: [String: Any],
                    completion: @escaping FloatBrowserControl.Completion) {
        let result = execute(tool: tool, args: args, sessionID: sessionID(forPane: callerPaneID))
        completion(result.map { FloatBrowserControl.Output(text: $0) })
    }

    /// The tool logic for a caller whose session is `sessionID` (nil = no session yet). Pure apart from the store and feed.
    static func execute(tool: String, args: [String: Any], sessionID: String?,
                        store: FloatTodoStore = .shared, live: [FloatLiveSession] = FloatTodoSessions.live(),
                        now: Date = Date()) -> Result<String, FloatBrowserControl.ControlError> {
        guard let sessionID else {
            return refuse("이 패널에 Claude 세션이 아직 안 잡혔어. 세션이 뜬 뒤에 다시 해줘")
        }
        switch tool {
        case "todo_mine_list": return list(sessionID: sessionID, store: store, live: live)
        case "todo_mine_add": return add(args, sessionID: sessionID, store: store, live: live, now: now)
        case "todo_mine_update": return update(args, sessionID: sessionID, store: store, live: live, now: now)
        default: return refuse("알 수 없는 to-do 도구: \(tool)")
        }
    }

    // MARK: Tools

    static func list(sessionID: String, store: FloatTodoStore, live: [FloatLiveSession]) -> Result<String, FloatBrowserControl.ControlError> {
        let rows = store.todos.filter { FloatTodoRules.isOwned($0, bySession: sessionID) }
        return .success(json(["todos": rows.map { FloatTodoTools.row($0, live: live) }]))
    }

    /// A new to-do handed to the caller's own session. Any assignee argument is ignored: a pane cannot hand work elsewhere.
    static func add(_ args: [String: Any], sessionID: String, store: FloatTodoStore, live: [FloatLiveSession],
                    now: Date) -> Result<String, FloatBrowserControl.ControlError> {
        guard let title = FloatTodoRules.validTitle(args["title"] as? String ?? "") else {
            return refuse("title 이 비었거나 \(FloatTodoRules.maxTitle)자를 넘어")
        }
        guard let detail = FloatTodoRules.validText(args["detail"] as? String ?? "", limit: FloatTodoRules.maxDetail) else {
            return refuse("detail 이 \(FloatTodoRules.maxDetail)자를 넘어")
        }
        let todo = FloatTodoRules.make(title: title, detail: detail, assignee: .session(sessionID), source: nil, by: .session, now: now)
        guard store.add(todo) else { return refuse("to-do 목록을 저장하지 못했어") }
        FloatTodoTools.recordEvents(old: nil, new: todo, by: .session, sessionID: sessionID, live: live, now: now)
        return .success(json(["ok": true, "todo": FloatTodoTools.row(todo, live: live)]))
    }

    /// Status and note of a to-do the caller owns. Refused for other sessions' to-dos, and for any reassignment.
    static func update(_ args: [String: Any], sessionID: String, store: FloatTodoStore, live: [FloatLiveSession],
                       now: Date) -> Result<String, FloatBrowserControl.ControlError> {
        guard let id = args["id"] as? String, let current = store.todo(id: id) else {
            return refuse("그 id 의 to-do 가 없어 (todo_mine_list 로 확인)")
        }
        guard FloatTodoRules.isOwned(current, bySession: sessionID) else {
            return refuse("이 to-do 는 네 세션에 맡겨진 게 아니라서 못 바꿔")
        }
        guard args["assigneeSessionID"] == nil else {
            return refuse("담당은 바꿀 수 없어. 담당 변경은 컨트롤러만 해")
        }
        var next = current
        if let raw = args["status"] as? String, !raw.isEmpty {
            guard let status = FloatTodoStatus(rawValue: raw) else { return refuse("status 는 todo, assigned, in_progress, blocked, done 중 하나야") }
            next = FloatTodoRules.setStatus(next, to: status, by: .session, now: now)
        }
        if let raw = args["note"] as? String {
            guard let note = FloatTodoRules.validText(raw, limit: FloatTodoRules.maxNote) else {
                return refuse("note 가 \(FloatTodoRules.maxNote)자를 넘어")
            }
            next = FloatTodoRules.setNote(next, to: note, by: .session, now: now)
        }
        if current.status != .done, next.status == .done,
           let refusal = FloatTodoRules.doneGateRefusal(title: current.title, detail: current.detail,
                                                        note: (args["note"] as? String) ?? current.note) {
            return refuse(refusal)
        }
        guard next != current else { return .success(json(["ok": true, "todo": FloatTodoTools.row(current, live: live)])) }
        guard store.replace(next) else { return refuse("to-do 목록을 저장하지 못했어") }
        FloatTodoTools.recordEvents(old: current, new: next, by: .session, sessionID: sessionID, live: live, now: now)
        return .success(json(["ok": true, "todo": FloatTodoTools.row(next, live: live)]))
    }

    // MARK: Output

    private static func refuse(_ message: String) -> Result<String, FloatBrowserControl.ControlError> {
        .failure(.init(message: message))
    }

    private static func json(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])) ?? Data("null".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
