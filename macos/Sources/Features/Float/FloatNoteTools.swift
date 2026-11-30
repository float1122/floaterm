import Foundation

/// note_* tools: a session's own notes in the shared memory DB (`mem note`).
/// task notes belong to the calling pane, carry notes to its role (memory scope);
/// SessionStart prints both back. Values reach the CLI on stdin only, and the CLI
/// refuses anything that looks like a secret.
enum FloatNoteTools {
    static let names: Set<String> = ["note_set", "note_delete", "note_list", "notes_all"]

    static func handles(_ tool: String) -> Bool { names.contains(tool) }

    /// The pane's memory scope, as FloatMemory writes it to mem/panes/<pane id>.
    static func scope(forPane paneID: String) -> String? {
        let url = FloatMemoryPaths.panesDirectory.appendingPathComponent(paneID)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let line = text.split(separator: "\n").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return line.isEmpty ? nil : line
    }

    struct Request: Equatable {
        let arguments: [String]
        let stdin: String?
    }

    /// CLI arguments and stdin for a call, or why it is refused. Pure apart from JSON encoding.
    static func request(tool: String, paneID: String, scope: String?, args: [String: Any], sessionID: String?,
                        isController: Bool, secrets: [String]) -> Result<Request, FloatBrowserControl.ControlError> {
        var target = ["--pane", paneID]
        if let scope { target += ["--scope", scope] }
        switch tool {
        case "notes_all":
            guard isController else { return .failure(.init(message: "notes_all 은 컨트롤러 패널만 쓸 수 있어")) }
            return .success(.init(arguments: ["note", "list-all"], stdin: nil))
        case "note_list":
            return .success(.init(arguments: ["note", "list"] + target, stdin: nil))
        case "note_set", "note_delete":
            guard let slot = args["slot"] as? String, ["task", "carry"].contains(slot) else {
                return .failure(.init(message: "slot 은 task(끝낼 때까지) 또는 carry(다음에도) 야"))
            }
            if slot == "carry" && scope == nil {
                return .failure(.init(message: "이 패널의 역할(scope)을 몰라서 carry 칸을 쓸 수 없어"))
            }
            guard let key = args["key"] as? String, !key.isEmpty else { return .failure(.init(message: "key 필요")) }
            var body: [String: Any] = ["slot": slot, "key": key]
            if tool == "note_set" {
                guard let value = args["value"] as? String, !value.isEmpty else { return .failure(.init(message: "value 필요")) }
                body["value"] = value
                body["secrets"] = secrets
                if let source = args["source"] as? String { body["source"] = source }
                if let sessionID { body["session_id"] = sessionID }
            }
            guard let data = try? JSONSerialization.data(withJSONObject: body) else {
                return .failure(.init(message: "요청을 만들지 못했어"))
            }
            let action = tool == "note_set" ? "set" : "delete"
            return .success(.init(arguments: ["note", action] + target, stdin: String(decoding: data, as: UTF8.self)))
        default:
            return .failure(.init(message: "알 수 없는 도구: \(tool)"))
        }
    }

    static func run(tool: String, callerPaneID: String, args: [String: Any], completion: @escaping FloatBrowserControl.Completion) {
        let built = request(tool: tool, paneID: callerPaneID, scope: scope(forPane: callerPaneID), args: args,
                            sessionID: FloatTodoMineTools.sessionID(forPane: callerPaneID),
                            isController: FloatController.isController(callerPaneID),
                            secrets: FloatSecretRegistry.shared.secrets)
        guard case .success(let req) = built else {
            if case .failure(let error) = built { completion(.failure(error)) }
            return
        }
        // The owner token marks FloatTerm itself; mem refuses pane-less calls without it.
        FloatMemoryCLI.run(req.arguments, stdin: req.stdin, ownerToken: true) { status, data in
            completion(reply(tool: tool, status: status, data: data))
        }
    }

    /// The CLI's JSON answer as tool text.
    static func reply(tool: String, status: Int32, data: Data) -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        guard status == 0, let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(.init(message: "기억 칸 저장소를 열지 못했어 (mem 상태 \(status))"))
        }
        guard json["ok"] as? Bool == true else {
            return .failure(.init(message: json["error"] as? String ?? "거부됐어"))
        }
        switch tool {
        case "note_set":
            return .success(.init(text: json["result"] as? String == "updated" ? "고쳤어" : "넣었어"))
        case "note_delete":
            return .success(.init(text: json["result"] as? String == "deleted" ? "지웠어" : "그런 키가 없어"))
        case "notes_all":
            return .success(.init(text: lines(json["notes"] as? [[String: Any]] ?? [], showOwner: true)))
        default:
            let scope = json["scope"] as? String ?? ""
            return .success(.init(text: "[task — 끝낼 때까지, 이 패널]\n" + lines(json["task"] as? [[String: Any]] ?? [], showOwner: false)
                                    + "\n[carry — 다음에도, 역할 \(scope.isEmpty ? "모름" : scope)]\n" + lines(json["carry"] as? [[String: Any]] ?? [], showOwner: false)))
        }
    }

    private static func lines(_ notes: [[String: Any]], showOwner: Bool) -> String {
        guard !notes.isEmpty else { return "(없음)" }
        return notes.map { note in
            let owner = showOwner ? "[\(note["slot"] as? String ?? "?") \(note["owner"] as? String ?? "?")] " : ""
            let source = (note["source"] as? String).map { " (\($0))" } ?? ""
            return "- \(owner)\(note["key"] as? String ?? ""): \(note["value"] as? String ?? "")\(source)"
        }.joined(separator: "\n")
    }
}
