import Foundation

struct RemoteTodo: Identifiable, Equatable {
    let id: String
    let title: String
    let holder: String
    let owner: String
    let status: String
    let createdAt: String
    let updatedAt: String
    let note: String?
    let source: String?

    init?(_ object: [String: Any]) {
        guard let id = object["id"] as? String, !id.isEmpty,
              let title = object["title"] as? String, let holder = object["holder"] as? String,
              let owner = object["owner"] as? String, let status = object["status"] as? String,
              ["open", "blocked", "done"].contains(status),
              let createdAt = object["createdAt"] as? String, let updatedAt = object["updatedAt"] as? String,
              ISO8601DateFormatter().date(from: createdAt) != nil, ISO8601DateFormatter().date(from: updatedAt) != nil,
              object["note"] is NSNull || object["note"] is String,
              object["source"] is NSNull || object["source"] is String else { return nil }
        self.id = id
        self.title = title
        self.holder = holder
        self.owner = owner
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        note = object["note"] as? String
        source = object["source"] as? String
    }
}

struct RemoteTodoAdd {
    let title: String
    let holder: String
    let note: String
    var clientID = UUID().uuidString
    var body: [String: Any] { ["title": title, "holder": holder, "note": note, "clientID": clientID] }
}

extension RemoteClient {
    func todos(status: String = "open", limit: Int = 100) async throws -> [RemoteTodo] {
        guard ["open", "blocked", "done"].contains(status), (1...500).contains(limit) else { throw RemoteClientError.malformed }
        let response = try await request("GET", "/v1/todos?status=\(status)&limit=\(limit)")
        guard let rows = response["todos"] as? [[String: Any]] else { throw RemoteClientError.malformed }
        let todos = rows.compactMap(RemoteTodo.init)
        guard todos.count == rows.count, Set(todos.map(\.id)).count == todos.count else { throw RemoteClientError.malformed }
        return todos
    }

    func addTodo(_ draft: RemoteTodoAdd) async throws -> RemoteTodo {
        let response = try await request("POST", "/v1/todos", json: draft.body, write: true)
        guard let row = response["todo"] as? [String: Any], let todo = RemoteTodo(row) else { throw RemoteClientError.malformed }
        return todo
    }
}
