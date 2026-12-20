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

    enum PaneAddResult: Equatable {
        case created
        /// No live session in that pane.
        case notFound
        /// The shared to-do rules refused the text.
        case invalid
        case failed
    }

    /// The office page's `todo` act: the same `FloatTodoTools.add` path as `post`, held by the pane's session.
    func add(title: String, forPane paneID: String, device: String, now: Date) -> PaneAddResult {
        access {
            let sessions = live()
            let matches = sessions.filter { $0.paneID == paneID }
            guard matches.count == 1 else { return .notFound }
            return addHeld(["title": title, "note": "", "source": "app", "assigneeSessionID": matches[0].sessionID],
                           sessions: sessions, device: device, now: now)
        }
    }

    /// A note the owner sent to a session that is not live, held as a to-do for `assignee` (the controller, the
    /// owner, an outside assistant or a live session) through the same `FloatTodoTools.add` path as
    /// `add(title:forPane:)`. nil = controller.
    func hold(title: String, detail: String, for assignee: FloatTodoAssignee?, device: String, now: Date) -> PaneAddResult {
        let target: String
        switch assignee {
        case .controller?, nil: target = FloatTodoSessions.controllerKeyword
        case .owner?: target = FloatTodoAssignee.owner.stored
        case .agent(let id)?: target = FloatTodoAssignee.agentPrefix + id
        case .session(let id)?: target = id
        }
        return access {
            addHeld(["title": title, "detail": detail, "note": "", "source": "app", "assigneeSessionID": target],
                    sessions: live(), device: device, now: now)
        }
    }

    /// Runs inside `access`.
    private func addHeld(_ args: [String: Any], sessions: [FloatLiveSession], device: String, now: Date) -> PaneAddResult {
        let key = device + ":" + UUID().uuidString.lowercased()
        var validated = false
        switch FloatTodoTools.add(args, store: store, live: sessions, now: now, mobileClientID: key, recorder: recorder, receipt: {
            validated = true
            return try? JSONSerialization.data(withJSONObject: self.row($0, sessions: sessions))
        }) {
        case .failure: return validated ? .failed : .invalid
        case .success: return .created
        }
    }

    enum BlockedLookup: Equatable {
        /// An open to-do with exactly this id and status blocked; its assignee as stored.
        case found(FloatTodoAssignee?)
        case notFound
    }

    /// An open (not archived, not deleted) to-do with exactly `id` and status blocked, not the owner's own.
    /// Read only: nothing about the to-do changes.
    func blocked(id: String) -> BlockedLookup {
        guard FloatMobileOffice.isValidTodoID(id) else { return .notFound }
        return access {
            guard let todo = store.todos.first(where: { $0.id == id }), todo.status == .blocked,
                  todo.assignee != .owner else { return .notFound }
            return .found(todo.assignee)
        }
    }

    /// The one live pane holding `assignee` now: its session or the controller pane. nil when none or more than one
    /// answers (never guess), and for the owner and outside assistants.
    func livePane(for assignee: FloatTodoAssignee?, controllerPaneID: String? = FloatController.paneID) -> String? {
        access {
            let sessions = live()
            let matches: [FloatLiveSession]
            switch assignee {
            case .session(let id)?: matches = sessions.filter { $0.sessionID == id }
            case .controller?, nil:
                guard let controllerPaneID else { return nil }
                matches = sessions.filter { $0.paneID.caseInsensitiveCompare(controllerPaneID) == .orderedSame }
            case .owner?, .agent?: return nil
            }
            return matches.count == 1 ? matches[0].paneID : nil
        }
    }

    func fingerprint() -> String {
        access {
            let data = (try? JSONEncoder().encode(store.todos + store.archived)) ?? Data()
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }
}
