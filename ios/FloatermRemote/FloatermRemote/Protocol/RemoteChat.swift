import Foundation

// Stage 3 models and calls: chat (§10.8), owner-hand request cards (§10.9), decision cards (§10.10) and the
// controller avatar (§10.10a).

struct RemoteAttachment: Codable, Equatable {
    static let maxSize = 50 * 1024 * 1024
    static let bodyCap = ((maxSize + 2) / 3) * 4 + 64 * 1024
    let name: String
    let type: String
    let size: Int
    var icon: String { type.hasPrefix("image/") ? "photo" : "doc" }
    var sizeLabel: String { ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) }
    static func accepts(size: Int) -> Bool { (0...maxSize).contains(size) }
    init(name: String, type: String, size: Int) { self.name = name; self.type = type; self.size = size }
    init?(_ object: [String: Any]) {
        guard let name = object["name"] as? String, let type = object["type"] as? String,
              let size = object["size"] as? Int, Self.accepts(size: size) else { return nil }
        self.init(name: name, type: type, size: size)
    }
}

struct RemoteChatMessage: Identifiable, Equatable {
    let id: String
    var from: String
    var ts: String
    var text: String
    var replyTo: String?
    var state: String
    var clientID: String?

    var attachment: RemoteAttachment? = nil

    var isController: Bool { from == "controller" }

    init(id: String, from: String, ts: String, text: String, replyTo: String? = nil, state: String = "sent", clientID: String? = nil) {
        self.id = id
        self.from = from
        self.ts = ts
        self.text = text
        self.replyTo = replyTo
        self.state = state
        self.clientID = clientID
    }

    init?(_ object: [String: Any]) {
        guard let id = object["id"] as? String, let from = object["from"] as? String, from == "owner" || from == "controller",
              let text = object["text"] as? String else { return nil }
        self.init(id: id, from: from, ts: object["ts"] as? String ?? "", text: text, replyTo: object["replyTo"] as? String,
                  state: object["state"] as? String ?? "sent", clientID: object["clientID"] as? String)
        attachment = (object["attachment"] as? [String: Any]).flatMap(RemoteAttachment.init)
    }
}

/// An owner-hand request card. The code typed for it is sent once and never kept.
struct RemoteAsk: Identifiable, Equatable {
    let id: String
    var kind: String
    var title: String
    var detail: String
    var sessionName: String
    var choices: [String]
    var takesCode: Bool
    var image: Data?

    init(id: String, kind: String, title: String, detail: String, sessionName: String, choices: [String], takesCode: Bool, image: Data? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.sessionName = sessionName
        self.choices = choices
        self.takesCode = takesCode
        self.image = image
    }

    init?(_ object: [String: Any]) {
        guard let id = object["id"] as? String, let kind = object["kind"] as? String else { return nil }
        self.init(id: id, kind: kind, title: object["title"] as? String ?? "", detail: object["detail"] as? String ?? "",
                  sessionName: object["sessionName"] as? String ?? "", choices: object["choices"] as? [String] ?? [],
                  takesCode: object["takesCode"] as? Bool ?? false,
                  image: (object["image"] as? String).flatMap { Data(base64Encoded: $0) })
    }
}

struct RemoteDecision: Identifiable, Equatable {
    struct Option: Equatable, Identifiable {
        let id: String
        let label: String
    }

    let id: String
    var title: String
    var from: String
    var options: [Option]
    var recommend: String?

    init(id: String, title: String, from: String, options: [Option], recommend: String?) {
        self.id = id
        self.title = title
        self.from = from
        self.options = options
        self.recommend = recommend
    }

    init?(_ object: [String: Any]) {
        guard let id = object["id"] as? String, let title = object["title"] as? String else { return nil }
        let options = (object["options"] as? [[String: Any]] ?? []).compactMap { o -> Option? in
            guard let id = o["id"] as? String, let label = o["label"] as? String else { return nil }
            return Option(id: id, label: label)
        }
        guard !options.isEmpty else { return nil }
        self.init(id: id, title: title, from: object["from"] as? String ?? "", options: options, recommend: object["recommend"] as? String)
    }
}

/// One avatar generation; the drawing passes the same strict check as on the Mac.
struct RemoteAvatar: Identifiable, Equatable {
    var id: Int { gen }
    let gen: Int
    var modelID: String
    var createdAt: String
    var note: String
    var drawing: FloatAvatarShape.Drawing?

    init(gen: Int, modelID: String, createdAt: String, note: String, drawing: FloatAvatarShape.Drawing?) {
        self.gen = gen
        self.modelID = modelID
        self.createdAt = createdAt
        self.note = note
        self.drawing = drawing
    }

    init?(_ object: [String: Any]) {
        guard let gen = (object["gen"] as? NSNumber)?.intValue, let modelID = object["modelID"] as? String else { return nil }
        var drawing: FloatAvatarShape.Drawing?
        if let shape = object["shape"], !(shape is NSNull), case .success(let parsed) = FloatAvatarShape.validate(object: shape) {
            drawing = parsed
        }
        self.init(gen: gen, modelID: modelID, createdAt: object["createdAt"] as? String ?? "", note: object["note"] as? String ?? "",
                  drawing: drawing)
    }
}

extension RemoteClient {
    static func query(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? ""
    }

    func chat(limit: Int = 100) async throws -> (messages: [RemoteChatMessage], cursor: String) {
        let object = try await request("GET", "/v1/chat?limit=\(limit)")
        return ((object["messages"] as? [[String: Any]] ?? []).compactMap(RemoteChatMessage.init), object["cursor"] as? String ?? "")
    }

    func searchChat(_ query: String, limit: Int = 30) async throws -> [RemoteChatMessage] {
        let object = try await request("GET", "/v1/chat/search?q=\(Self.query(query))&limit=\(limit)")
        return (object["messages"] as? [[String: Any]] ?? []).compactMap(RemoteChatMessage.init)
    }

    /// An owner message reaches the controller: the bio key (Face ID).
    func sendChat(_ item: ChatQueue.Item) async throws -> RemoteChatMessage {
        var body: [String: Any] = ["text": item.text, "clientID": item.clientID]
        if let replyTo = item.replyTo { body["replyTo"] = replyTo }
        let target: String
        if let attachment = item.attachment, let data = item.fileData {
            guard RemoteAttachment.accepts(size: data.count), data.count == attachment.size else { throw RemoteClientError.malformed }
            body = try item.filePayload()
            target = "/v1/chat/files"
        } else {
            guard item.attachment == nil else { throw RemoteClientError.malformed }
            target = "/v1/chat/messages"
        }
        let object = try await request("POST", target, json: body, write: true)
        guard let message = (object["message"] as? [String: Any]).flatMap(RemoteChatMessage.init) else { throw RemoteClientError.malformed }
        return message
    }

    func ackChat(upTo: String) async throws {
        _ = try await request("POST", "/v1/chat/ack", json: ["upTo": upTo])
    }

    func asks() async throws -> [RemoteAsk] {
        (try await request("GET", "/v1/asks")["asks"] as? [[String: Any]] ?? []).compactMap(RemoteAsk.init)
    }

    /// `{"code"}`, `{"choice"}` or `{"cancel"}`; the bio key. The code is not kept after this call.
    func answerAsk(_ id: String, body: [String: Any]) async throws {
        _ = try await request("POST", "/v1/asks/\(Self.query(id))/answer", json: body, write: true)
    }

    func decisions() async throws -> [RemoteDecision] {
        (try await request("GET", "/v1/decisions")["decisions"] as? [[String: Any]] ?? []).compactMap(RemoteDecision.init)
    }

    func answerDecision(_ id: String, option: String, note: String?) async throws {
        var body: [String: Any] = ["option": option]
        if let note, !note.isEmpty { body["note"] = note }
        _ = try await request("POST", "/v1/decisions/\(Self.query(id))/answer", json: body, write: true)
    }

    func avatar() async throws -> (current: RemoteAvatar?, generations: [RemoteAvatar]) {
        let object = try await request("GET", "/v1/avatar")
        return ((object["current"] as? [String: Any]).flatMap(RemoteAvatar.init),
                (object["generations"] as? [[String: Any]] ?? []).compactMap(RemoteAvatar.init))
    }
}

/// The offline send queue (§10.8): each message gets a clientID when the owner presses send and is sent in
/// order when the Mac is reachable; the Mac drops repeats. Items older than 24 h are not sent silently.
/// Stored with complete file protection (encrypted while the phone is locked).
struct ChatQueue: Equatable {
    static let staleAfter: TimeInterval = 24 * 3600

    struct Item: Codable, Equatable, Identifiable {
        var id: String { clientID }
        let clientID: String
        let text: String
        let replyTo: String?
        let createdAt: Date
        var attachment: RemoteAttachment? = nil
        var fileData: Data? = nil

        func filePayload() throws -> [String: Any] {
            guard let attachment, let fileData, RemoteAttachment.accepts(size: fileData.count),
                  fileData.count == attachment.size else { throw RemoteClientError.malformed }
            return ["name": attachment.name, "type": attachment.type, "data": fileData.base64EncodedString(),
                    "text": text, "clientID": clientID]
        }

    }

    private(set) var items: [Item] = []

    mutating func add(text: String, replyTo: String?, now: Date, clientID: String = UUID().uuidString) -> Item {
        let item = Item(clientID: clientID, text: text, replyTo: replyTo, createdAt: now)
        items.append(item)
        return item
    }

    static let maxQueuedBytes = 200 * 1024 * 1024

    mutating func addFile(name: String, type: String, data: Data, text: String, now: Date,
                          clientID: String = UUID().uuidString) -> Bool {
        expireFiles(now: now)
        guard RemoteAttachment.accepts(size: data.count), text.count <= 4000,
              items.reduce(0, { $0 + ($1.fileData?.count ?? 0) }) + data.count <= Self.maxQueuedBytes else { return false }
        items.append(Item(clientID: clientID, text: text, replyTo: nil, createdAt: now,
                          attachment: RemoteAttachment(name: name, type: type, size: data.count), fileData: data))
        return true
    }

    mutating func expireFiles(now: Date) {
        items.removeAll { $0.attachment != nil && now.timeIntervalSince($0.createdAt) >= Self.staleAfter }
    }

    /// What may go out now, oldest first (never the stale ones).
    func due(now: Date) -> [Item] { items.filter { now.timeIntervalSince($0.createdAt) < Self.staleAfter } }

    /// Waiting for the owner to resend or drop.
    func stale(now: Date) -> [Item] { items.filter { now.timeIntervalSince($0.createdAt) >= Self.staleAfter } }

    mutating func sent(_ clientID: String) { items.removeAll { $0.clientID == clientID } }

    /// The owner chose to resend a stale item: it gets a fresh time (same clientID, so no duplicate).
    mutating func renew(_ clientID: String, now: Date) {
        items = items.map { $0.clientID == clientID ? Item(clientID: $0.clientID, text: $0.text, replyTo: $0.replyTo, createdAt: now, attachment: $0.attachment, fileData: $0.fileData) : $0 }
    }

    static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("chat-queue.json")
    }

    static func load(from url: URL = file, now: Date = Date()) -> ChatQueue {
        guard let data = try? Data(contentsOf: url), let items = try? JSONDecoder().decode([Item].self, from: data) else { return ChatQueue() }
        var queue = ChatQueue(items: items)
        queue.expireFiles(now: now)
        queue.save(to: url)
        return queue
    }

    func save(to url: URL = file) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
    }
}
