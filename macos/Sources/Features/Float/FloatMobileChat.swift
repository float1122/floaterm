import Darwin
import Foundation

/// Where the phone chat keeps its files (`~/.config/floaterm/mobile-chat.json`, all keys optional):
/// `inbox` — JSON lines the controller reads (owner messages are appended here);
/// `chat` — the chat log (owner and controller messages, JSON lines);
/// `decisions` — decision cards (JSON lines, answers appended).
/// A value may start with `~/`. Relative paths and `..` are refused (the default is kept).
struct FloatMobileChatConfig: Equatable {
    var inbox: URL
    var chat: URL
    var decisions: URL

    var ack: URL { chat.deletingLastPathComponent().appendingPathComponent("chat-ack.json") }

    static var file: URL { FloatPeerPaths.configDirectory.appendingPathComponent("mobile-chat.json") }

    static var defaults: FloatMobileChatConfig {
        FloatMobileChatConfig(inbox: FloatPeerPaths.configDirectory.appendingPathComponent("chat-inbox.jsonl"),
                              chat: FloatPaths.supportDirectory.appendingPathComponent("chat/chat.jsonl"),
                              decisions: FloatPeerPaths.configDirectory.appendingPathComponent("decisions.jsonl"))
    }

    static func load(from url: URL = file, home: String = NSHomeDirectory(), defaults: FloatMobileChatConfig = defaults) -> FloatMobileChatConfig {
        guard let data = try? Data(contentsOf: url), data.count <= 16 * 1024,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return defaults }
        var out = defaults
        if let path = path(object["inbox"], home: home) { out.inbox = path }
        if let path = path(object["chat"], home: home) { out.chat = path }
        if let path = path(object["decisions"], home: home) { out.decisions = path }
        return out
    }

    static func path(_ value: Any?, home: String) -> URL? {
        guard var text = value as? String, !text.isEmpty, text.count <= 1024 else { return nil }
        if text.hasPrefix("~/") { text = home + text.dropFirst(1) }
        guard text.hasPrefix("/"), !text.split(separator: "/").contains(".."), !text.contains("\0") else { return nil }
        return URL(fileURLWithPath: text)
    }
}

/// The phone ↔ controller chat (MOBILE-PROTOCOL.md §10.8). Owner messages reach this only after the
/// request passed every signature check with the device's biometric key (the server's job); this type
/// validates the content, appends one line to the inbox the controller reads and one to the chat log.
/// Thread-safe within the process; other programs only append (one write per line).
final class FloatMobileChat {
    static let maxText = 4000
    static let maxReplyQuote = 300
    static let dedupeWindow: TimeInterval = 7 * 24 * 3600
    static let maxPage = 200
    static let maxSearch = 50

    let config: FloatMobileChatConfig
    let now: () -> Date
    let random: () -> String
    private let lock = NSLock()
    private let readLock = NSLock()
    private var cachedMessages: [Message] = []
    private var readOffset: UInt64 = 0
    private var pendingBytes = Data()
    private var observedSize: UInt64 = 0
    private var fileIdentity: UInt64?
    private(set) var fullReads = 0
    private(set) var tailReads = 0

    init(config: FloatMobileChatConfig, now: @escaping () -> Date = { Date() },
         random: @escaping () -> String = { String(format: "%04x", UInt16.random(in: 0...UInt16.max)) }) {
        self.config = config
        self.now = now
        self.random = random
    }

    struct Message: Equatable {
        var id: String
        var from: String
        var ts: String
        var text: String
        var replyTo: String?
        var clientID: String?
        var source: String?
        /// Byte offset just after this line (the chat cursor).
        var end: UInt64

        func json(state: String) -> [String: Any] {
            var out: [String: Any] = ["id": id, "from": from, "ts": ts, "text": text, "state": state]
            out["replyTo"] = replyTo ?? NSNull()
            if let clientID { out["clientID"] = clientID }
            return out
        }
    }

    // MARK: Validation

    static func isValidID(_ id: String) -> Bool {
        guard let first = id.first, first == "a" || first == "c", (2...41).contains(id.count) else { return false }
        return id.dropFirst().allSatisfy { ("0"..."9").contains($0) || ("a"..."z").contains($0) }
    }

    static func isValidClientID(_ id: String) -> Bool {
        (8...64).contains(id.count) && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }
    }

    /// The text as stored: control characters other than newline and tab dropped, CRLF folded. Nil when
    /// empty or over the limit.
    static func cleanText(_ text: String) -> String? {
        let folded = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let kept = String(String.UnicodeScalarView(folded.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        }))
        guard !kept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, kept.count <= maxText else { return nil }
        return kept
    }

    // MARK: Reading

    /// Every message in the chat log, oldest first. Lines that do not parse are skipped.
    func messages() -> [Message] {
        readLock.lock()
        defer { readLock.unlock() }
        guard let handle = try? FileHandle(forReadingFrom: config.chat) else {
            cachedMessages = []; readOffset = 0; fileIdentity = nil
            pendingBytes = Data(); observedSize = 0
            return []
        }
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_size >= 0 else { return [] }
        let size = UInt64(info.st_size)
        let identity = UInt64(info.st_ino)
        let shrank = size < observedSize
        observedSize = size
        if fileIdentity != identity || shrank {
            cachedMessages = []; readOffset = 0; pendingBytes = Data()
            fileIdentity = identity
            fullReads += 1
        }
        guard size > readOffset else { return cachedMessages }
        do {
            try handle.seek(toOffset: readOffset)
            let data = try handle.read(upToCount: Int(min(size - readOffset, UInt64(Int.max)))) ?? Data()
            if readOffset > 0 { tailReads += 1 }
            readOffset += UInt64(data.count)
            pendingBytes.append(data)
            guard let last = pendingBytes.lastIndex(of: 0x0A) else { return cachedMessages }
            let offset = readOffset - UInt64(pendingBytes.count)
            let complete = Data(pendingBytes[...last])
            cachedMessages += Self.parse(complete).map { message in
                var message = message
                message.end += offset
                return message
            }
            pendingBytes = Data(pendingBytes.dropFirst(complete.count))
            return cachedMessages
        } catch { return [] }
    }

    static func parse(_ data: Data) -> [Message] {
        var out: [Message] = []
        var start = data.startIndex
        while start < data.endIndex {
            let newline = data[start...].firstIndex(of: 0x0A)
            let stop = newline ?? data.endIndex
            let end = newline.map { data.index(after: $0) } ?? data.endIndex
            // A last line without its newline is still being written: leave it for the next read.
            guard newline != nil else { break }
            if let object = (try? JSONSerialization.jsonObject(with: data[start..<stop])) as? [String: Any],
               let id = object["id"] as? String, isValidID(id),
               let from = object["from"] as? String, from == "owner" || from == "controller",
               let ts = object["ts"] as? String, let text = object["text"] as? String {
                out.append(Message(id: id, from: from, ts: ts, text: text,
                                   replyTo: (object["replyTo"] as? String).flatMap { isValidID($0) ? $0 : nil },
                                   clientID: object["clientID"] as? String, source: object["source"] as? String,
                                   end: UInt64(data.distance(from: data.startIndex, to: end))))
            }
            start = end
        }
        return out
    }

    /// Owner messages are `read` once a controller message follows them, else `delivered`.
    static func states(_ list: [Message]) -> [String] {
        var seenController = false
        var out = Array(repeating: "sent", count: list.count)
        for index in list.indices.reversed() {
            if list[index].from == "controller" {
                seenController = true
            } else {
                out[index] = seenController ? "read" : "delivered"
            }
        }
        return out
    }

    /// `GET /v1/chat`: after `cursor` (oldest first), or the last `limit` messages without one.
    func page(cursor: UInt64?, limit: Int) -> (messages: [[String: Any]], cursor: UInt64) {
        let list = messages()
        let states = Self.states(list)
        let size = fileSize(config.chat)
        let indices: [Int]
        if let cursor, cursor <= size {
            indices = Array(list.indices.filter { list[$0].end > cursor }.prefix(limit))
        } else {
            indices = Array(list.indices.suffix(limit))
        }
        let next = indices.last.map { list[$0].end } ?? min(cursor ?? size, size)
        return (indices.map { list[$0].json(state: states[$0]) }, next)
    }

    /// Messages that end after `cursor`, oldest first, each with its own cursor (the WebSocket topic).
    func after(cursor: UInt64, limit: Int) -> [(message: [String: Any], end: UInt64)] {
        let list = messages()
        let states = Self.states(list)
        return list.indices.filter { list[$0].end > cursor }.prefix(limit).map { (list[$0].json(state: states[$0]), list[$0].end) }
    }

    /// `GET /v1/chat/search`: case-insensitive substring, newest first, before the message `before`.
    func search(_ query: String, before: String?, limit: Int) -> (messages: [[String: Any]], more: Bool) {
        let list = messages()
        let states = Self.states(list)
        var upper = list.count
        if let before, let index = list.firstIndex(where: { $0.id == before }) { upper = index }
        var hits: [[String: Any]] = []
        var more = false
        for index in stride(from: upper - 1, through: 0, by: -1)
        where list[index].text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
            if hits.count == limit {
                more = true
                break
            }
            hits.append(list[index].json(state: states[index]))
        }
        return (hits, more)
    }

    // MARK: Writing

    enum PostResult {
        case created([String: Any])
        /// The same `clientID` within 7 days: the stored message, no second copy.
        case existing([String: Any])
        case invalid
        case failed
    }

    /// An owner message from the paired phone. The inbox line is written first; if that fails nothing
    /// is added to the chat log.
    func postOwner(text raw: String, replyTo: String?, clientID: String?) -> PostResult {
        guard let text = Self.cleanText(raw) else { return .invalid }
        if let replyTo, !Self.isValidID(replyTo) { return .invalid }
        if let clientID, !Self.isValidClientID(clientID) { return .invalid }
        lock.lock()
        defer { lock.unlock() }
        return postOwnerLocked(text: text, replyTo: replyTo, clientID: clientID)
    }

    fileprivate func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Caller holds lock; retain the public post path's validation and cleaning.
    fileprivate func postOwnerLocked(text raw: String, replyTo: String?, clientID: String?) -> PostResult {
        guard let text = Self.cleanText(raw) else { return .invalid }
        if let replyTo, !Self.isValidID(replyTo) { return .invalid }
        if let clientID, !Self.isValidClientID(clientID) { return .invalid }
        let list = messages()
        if let clientID, let found = list.last(where: { $0.clientID == clientID && $0.from == "owner" }),
           let date = Self.date(found.ts), now().timeIntervalSince(date) <= Self.dedupeWindow {
            let states = Self.states(list)
            let index = list.lastIndex(of: found) ?? 0
            return .existing(found.json(state: states[index]))
        }
        let id = "a\(nextOwnerNumber(list) + 1)"
        let stamp = now()
        var inbox: [String: Any] = ["ts": Self.inboxTimestamp(stamp), "message_id": id, "source": "app", "text": text]
        if let replyTo {
            inbox["reply_to"] = replyTo
            if let quoted = list.last(where: { $0.id == replyTo }) { inbox["reply_text"] = String(quoted.text.prefix(Self.maxReplyQuote)) }
        }
        guard Self.appendLine(inbox, to: config.inbox) else { return .failed }
        var record: [String: Any] = ["id": id, "from": "owner", "ts": FloatMobileProtocol.timestamp(stamp), "text": text, "source": "app"]
        if let replyTo { record["replyTo"] = replyTo }
        if let clientID { record["clientID"] = clientID }
        guard Self.appendLine(record, to: config.chat) else { return .failed }
        return .created(Message(id: id, from: "owner", ts: record["ts"] as! String, text: text, replyTo: replyTo, clientID: clientID,
                                source: "app", end: 0).json(state: "delivered"))
    }

    /// A controller message (the `chat_send` tool, or another program writing the same line shape).
    func postController(text raw: String, replyTo: String?) -> [String: Any]? {
        guard let text = Self.cleanText(raw) else { return nil }
        if let replyTo, !Self.isValidID(replyTo) { return nil }
        lock.lock()
        defer { lock.unlock() }
        let stamp = now()
        let id = "c\(Int(stamp.timeIntervalSince1970 * 1000))\(random())"
        var record: [String: Any] = ["id": id, "from": "controller", "ts": FloatMobileProtocol.timestamp(stamp), "text": text]
        if let replyTo { record["replyTo"] = replyTo }
        guard Self.appendLine(record, to: config.chat) else { return nil }
        return Message(id: id, from: "controller", ts: record["ts"] as! String, text: text, replyTo: replyTo, clientID: nil,
                       source: nil, end: 0).json(state: "sent")
    }

    /// `POST /v1/chat/ack`: the phone has shown everything up to `upTo`. Only moves forward.
    func ack(upTo: String) -> Bool {
        guard Self.isValidID(upTo) else { return false }
        lock.lock()
        defer { lock.unlock() }
        let list = messages()
        guard let index = list.firstIndex(where: { $0.id == upTo }) else { return false }
        if let current = currentAck(), let old = list.firstIndex(where: { $0.id == current }), old >= index { return true }
        let object: [String: Any] = ["upTo": upTo, "ts": FloatMobileProtocol.timestamp(now())]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return false }
        return (try? FloatPeerFiles.writePrivate(data, to: config.ack)) != nil
    }

    func currentAck() -> String? {
        guard let data = try? Data(contentsOf: config.ack),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return object["upTo"] as? String
    }

    /// The highest `a<n>` used in the chat log or the inbox.
    private func nextOwnerNumber(_ list: [Message]) -> Int {
        var best = list.compactMap { $0.id.hasPrefix("a") ? Int($0.id.dropFirst()) : nil }.max() ?? 0
        if let data = try? Data(contentsOf: config.inbox) {
            best = max(best, Self.maxInboxNumber(String(decoding: data, as: UTF8.self)))
        }
        return best
    }

    static func maxInboxNumber(_ text: String) -> Int {
        var best = 0
        var rest = text[...]
        let marker = "\"message_id\":\"a"
        while let range = rest.range(of: marker) {
            let digits = rest[range.upperBound...].prefix { ("0"..."9").contains($0) }
            if digits.count <= 12, let n = Int(digits) { best = max(best, n) }
            rest = rest[range.upperBound...]
        }
        return best
    }

    // MARK: Files

    /// One JSON line, written with a single append (O_APPEND) and synced. The file is 0600.
    static func appendLine(_ object: [String: Any], to url: URL) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return false }
        data.append(0x0A)
        let folder = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: folder.path) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == data.count else { return false }
        fsync(fd)
        return true
    }

    func fileSize(_ url: URL) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    static func inboxTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}

// MARK: Decision cards

/// Decision cards (MOBILE-PROTOCOL.md §10.10): any local program appends a card line
/// `{"id","title","from","options":[{"id","label"}],"recommend","createdAt"}`; an answer is appended as
/// `{"answer":"<id>","option":"a","note":"…","ts":"…","by":"mobile"}` and also goes to the controller
/// as an owner chat message.
enum FloatMobileDecisions {
    static let maxCards = 50

    struct Card: Equatable {
        var id: String
        var title: String
        var from: String
        var options: [(id: String, label: String)]
        var recommend: String?
        var createdAt: String
        var answer: String?
        var source: String? = nil

        static func == (a: Card, b: Card) -> Bool {
            a.id == b.id && a.title == b.title && a.answer == b.answer && a.options.map(\.id) == b.options.map(\.id)
        }

        func json() -> [String: Any] {
            var out: [String: Any] = ["id": id, "title": title, "from": from, "createdAt": createdAt,
                                      "options": options.map { ["id": $0.id, "label": $0.label] }]
            out["recommend"] = recommend ?? NSNull()
            if let answer { out["answer"] = answer }
            return out
        }
    }

    static func isValidID(_ id: String) -> Bool {
        (1...40).contains(id.count) && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_".unicodeScalars.contains($0)) }
    }

    /// Every card, oldest first, with its answer when one was appended.
    static func cards(file: URL) -> [Card] {
        guard let data = try? Data(contentsOf: file), data.count <= 8 * 1024 * 1024 else { return [] }
        var cards: [Card] = []
        var answers: [String: String] = [:]
        for line in data.split(separator: 0x0A) {
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            if let id = object["answer"] as? String, let option = object["option"] as? String {
                if answers[id] == nil { answers[id] = option }
                continue
            }
            guard let id = object["id"] as? String, isValidID(id), let title = object["title"] as? String,
                  let raw = object["options"] as? [Any] else { continue }
            let options = raw.compactMap { item -> (id: String, label: String)? in
                guard let o = item as? [String: Any], let id = o["id"] as? String, isValidID(id), let label = o["label"] as? String else { return nil }
                return (id, String(label.prefix(200)))
            }
            guard (1...8).contains(options.count), !cards.contains(where: { $0.id == id }) else { continue }
            cards.append(Card(id: id, title: String(title.prefix(500)), from: String((object["from"] as? String ?? "").prefix(80)),
                              options: options, recommend: object["recommend"] as? String,
                              createdAt: object["createdAt"] as? String ?? "", source: object["source"] as? String))
        }
        return cards.map { card in
            var card = card
            card.answer = answers[card.id]
            return card
        }
    }

    static func list(file: URL, includeAnswered: Bool) -> [[String: Any]] {
        Array(cards(file: file).filter { includeAnswered || $0.answer == nil }.suffix(maxCards)).map { $0.json() }
    }

    enum AnswerResult: Equatable {
        case answered(String)
        case notFound
        case invalid
        case failed
    }

    /// Records the owner's choice and hands it to the controller as a chat message.
    static func answer(id: String, option: String, note: String?, file: URL, chat: FloatMobileChat) -> AnswerResult {
        guard isValidID(id), isValidID(option) else { return .invalid }
        let cleanNote = note.flatMap { FloatMobileChat.cleanText($0) }.map { String($0.prefix(1000)) }
        if let note, !note.isEmpty, cleanNote == nil { return .invalid }
        return chat.withLock {
            guard let card = cards(file: file).first(where: { $0.id == id }), card.answer == nil else { return .notFound }
            guard let picked = card.options.first(where: { $0.id == option }) else { return .invalid }
            var line: [String: Any] = ["answer": id, "option": option, "ts": FloatMobileProtocol.timestamp(chat.now()), "by": "mobile"]
            if let cleanNote { line["note"] = cleanNote }
            var text = "[결정 \(id)] \(card.title)\n→ \(picked.id). \(picked.label)"
            if let cleanNote { text += "\n메모: " + cleanNote }
            if case .created(let message) = chat.postOwnerLocked(text: String(text.prefix(FloatMobileChat.maxText)), replyTo: nil, clientID: nil),
               let messageID = message["id"] as? String {
                guard FloatMobileChat.appendLine(line, to: file) else { return .failed }
                return .answered(messageID)
            }
            return .failed
        }
    }
}

/// `chat_send` for the controller pane: a reply in the phone chat.
enum FloatChatTools {
    static func handles(_ tool: String) -> Bool { tool == "chat_send" }

    /// Pure apart from the chat files.
    static func reply(args: [String: Any], isController: Bool, chat: FloatMobileChat) -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        guard isController else { return .failure(.init(message: "chat_send 는 컨트롤러 패널만 쓸 수 있어")) }
        guard let text = args["text"] as? String else { return .failure(.init(message: "text 가 필요해")) }
        let replyTo = args["reply_to"] as? String
        guard let message = chat.postController(text: text, replyTo: replyTo) else {
            return .failure(.init(message: "보내지 못했어 (빈 글, \(FloatMobileChat.maxText)자 초과, 잘못된 reply_to 또는 파일 오류)"))
        }
        return .success(.init(text: "보냈어: \(message["id"] as? String ?? "")"))
    }

    static func run(callerPaneID: String, args: [String: Any], completion: @escaping FloatBrowserControl.Completion) {
        completion(reply(args: args, isController: FloatController.isController(callerPaneID),
                         chat: FloatMobileChat(config: FloatMobileChatConfig.load())))
    }
}
