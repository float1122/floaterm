import CryptoKit
import Foundation

/// Mobile projection of the existing store. All live access is serialized with the Mac UI on main.
final class FloatMobileTodos {
    static let remembered = 1000
    let store: FloatTodoStore
    let live: () -> [FloatLiveSession]
    let scrub: (String) -> String
    let onMain: Bool
    let recorder: FloatTodoTools.Recorder
    private let lock = NSRecursiveLock()

    init(store: FloatTodoStore, live: @escaping () -> [FloatLiveSession], onMain: Bool = false,
         scrub: @escaping (String) -> String = { $0 },
         recorder: @escaping FloatTodoTools.Recorder = FloatTodoTools.recordEvent) {
        self.recorder = recorder
        self.store = store
        self.live = live
        self.onMain = onMain
        self.scrub = scrub
    }

    private func access<T>(_ body: () -> T) -> T {
        if onMain && !Thread.isMainThread { return DispatchQueue.main.sync { self.access(body) } }
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func row(_ todo: FloatTodo, sessions: [FloatLiveSession]) -> [String: Any] {
        func text(_ raw: String) -> String { FloatMobileText.redact(raw, scrub: scrub).text }
        let holder: String
        switch todo.assignee {
        case .session(let id): holder = sessions.first { $0.sessionID == id }?.name ?? "session"
        case .owner: holder = "owner"
        case .agent(let id): holder = FloatTodoAssignee.agentName(id)
        case .controller, nil: holder = "controller"
        }
        // An app's to-do title is untrusted text: shown wrapped, as tools show it.
        let title = todo.createdBy == .app ? FloatPeerWrap.listedTitle(todo.title, source: todo.source) : todo.title
        return ["id": todo.id, "title": text(title), "holder": text(holder), "owner": todo.createdBy.rawValue,
                "status": todo.status == .done ? "done" : todo.status == .blocked ? "blocked" : "open",
                "createdAt": FloatMobileProtocol.timestamp(todo.createdAt), "updatedAt": FloatMobileProtocol.timestamp(todo.updatedAt),
                "note": todo.note.isEmpty ? NSNull() : text(todo.note) as Any,
                "source": todo.source.map(text) as Any? ?? NSNull()]
    }

    func get(query: [String: String]) -> (status: Int, body: [String: Any]) {
        let status = query["status"] ?? "open"
        let raw = query["limit"] ?? "100"
        guard ["open", "blocked", "done"].contains(status), !raw.isEmpty,
              raw.utf8.allSatisfy({ (48...57).contains($0) }), let limit = Int(raw), (1...500).contains(limit) else {
            return (400, FloatMobileError.badRequest.body)
        }
        return access {
            let sessions = live()
            let list = status == "done" ? store.archived : store.todos.filter { status != "blocked" || $0.status == .blocked }
            let rows = list.prefix(limit).map { row($0, sessions: sessions) }
            let body: [String: Any] = ["todos": rows]
            guard let bytes = try? JSONSerialization.data(withJSONObject: body), bytes.count <= 200 * 1024 else {
                return (413, FloatMobileError.tooLarge.body)
            }
            return (200, body)
        }
    }

    /// The client ID is persisted in the same store commit as the item, including across a crash.
    func post(_ payload: [String: Any], device: String, now: Date) -> (status: Int, body: [String: Any], created: Bool) {
        guard let title = payload["title"] as? String, let holder = payload["holder"] as? String,
              let clientID = payload["clientID"] as? String, UUID(uuidString: clientID) != nil,
              payload["note"] == nil || payload["note"] is String else { return (400, FloatMobileError.badRequest.body, false) }
        return access {
            let sessions = live()
            let key = device + ":" + clientID.lowercased()
            let remembered = (store.todos + store.archived + store.deleted).filter { $0.mobileClientID != nil }
                .sorted { $0.createdAt > $1.createdAt }.prefix(Self.remembered)
            if let old = remembered.first(where: { $0.mobileClientID == key }) {
                var original = old.mobileReceipt.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                for field in ["title", "holder", "note", "source"] {
                    if let text = original?[field] as? String { original?[field] = FloatMobileText.redact(text, scrub: scrub).text }
                }
                return (201, ["todo": original ?? row(old, sessions: sessions)], false)
            }
            let assignee: String
            if holder == "controller" { assignee = holder }
            else {
                // Names can collide: never silently hand work to the wrong pane.
                let matches = sessions.filter { FloatMobileText.redact($0.name, scrub: scrub).text == holder }
                guard matches.count == 1 else { return (400, FloatMobileError.badRequest.body, false) }
                assignee = matches[0].sessionID
            }
            let args: [String: Any] = ["title": title, "note": payload["note"] as? String ?? "",
                                       "source": "app", "assigneeSessionID": assignee]
            var validated = false
            switch FloatTodoTools.add(args, store: store, live: sessions, now: now, mobileClientID: key, recorder: recorder, receipt: {
                validated = true
                return try? JSONSerialization.data(withJSONObject: self.row($0, sessions: sessions))
            }) {
            case .failure: return (validated ? 500 : 400, validated ? FloatMobileError.internalError.body : FloatMobileError.badRequest.body, false)
            case .success:
                guard let todo = store.todos.first(where: { $0.mobileClientID == key }) else {
                    return (500, FloatMobileError.internalError.body, false)
                }
                return (201, ["todo": row(todo, sessions: sessions)], true)
            }
        }
    }

    func fingerprint() -> String {
        access {
            let data = (try? JSONEncoder().encode(store.todos + store.archived)) ?? Data()
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }
}
