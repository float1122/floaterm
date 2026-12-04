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
    /// "app:<name>" on a message an app connected to the Mac's local API posted.
    var source: String? = nil

    var isController: Bool { from == "controller" }
    /// Posted by an app connected to the Mac (never the controller): shown with its own label.
    var isApp: Bool { from == "app" }
    /// Shown on the left, as not the owner's.
    var isIncoming: Bool { isController || isApp }
    /// The app's name, from "app:<name>".
    var appName: String? {
        guard isApp, let source, source.hasPrefix("app:") else { return nil }
        return Self.displayName(source.dropFirst(4))
    }

    static let appNameLimit = 32

    /// An app's own name, made safe to show: control, format (bidi overrides and isolates included) and
    /// line/paragraph separator characters removed, outer spaces trimmed, at most `appNameLimit` characters.
    static func displayName<S: StringProtocol>(_ raw: S) -> String? {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: continue
            default: break
            }
            if (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value) { continue }
            scalars.append(scalar)
        }
        let name = String(String(scalars).trimmingCharacters(in: .whitespaces).prefix(appNameLimit))
        return name.isEmpty ? nil : name
    }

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
        guard let id = object["id"] as? String, let from = object["from"] as? String,
              from == "owner" || from == "controller" || from == "app",
              let text = object["text"] as? String else { return nil }
        self.init(id: id, from: from, ts: object["ts"] as? String ?? "", text: text, replyTo: object["replyTo"] as? String,
                  state: object["state"] as? String ?? "sent", clientID: object["clientID"] as? String)
        attachment = (object["attachment"] as? [String: Any]).flatMap(RemoteAttachment.init)
        if from == "app" { source = object["source"] as? String }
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
/// A send attempt that gets no answer within its timeout (counted from when it was picked), or whose send
/// failed, marks the item failed; it waits for the owner to retry or delete it and does not hold back the
/// items after it. A failed item is never sent again without an owner tap: neither a reconnect nor a relaunch
/// renews it, because every send is signed with the Face ID key. Items that only timed out can all be resent
/// with one tap (「못 보낸 글 N개 — 다시 보내기」); each failed item also has its own 재시도.
/// Stored with complete file protection (encrypted while the phone is locked) and excluded from backups.
struct ChatQueue: Equatable {
    static let staleAfter: TimeInterval = 24 * 3600
    /// Longer than one request with a session reopen (two 15 s transport waits) plus a Face ID prompt.
    static let sendTimeout: TimeInterval = 60
    /// Extra time per byte of an attachment (one second per 100 kB).
    static let uploadBytesPerSecond: Double = 100_000

    enum FailReason: String, Codable, Equatable {
        /// No answer in time, the connection broke or the Mac had a passing error: offered in the one-tap
        /// 「다시 보내기」 bar. Never resent without that tap.
        case timeout
        /// The Mac refused it, or Face ID was cancelled or failed: waits for the owner.
        case rejected
        /// A reason this version does not know (written by a newer one): waits for the owner.
        case unknown

        /// Lenient, so one unknown value never makes the whole saved queue unreadable.
        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = FailReason(rawValue: raw) ?? .unknown
        }
    }

    /// Whichever of the attempt and its timer finishes first resumes the caller; the other is dropped.
    private final class DeadlineGate { var done = false }

    /// One attempt ran past its time limit (see `timeout(for:)`).
    struct AttemptTimedOut: Error, Equatable {}

    /// Only errors that say "it may not have arrived, try again later" are `.timeout`: transport failures,
    /// network errors, an attempt past its limit, a 5xx from the Mac, and an unreadable answer (the Mac may
    /// have stored it; the clientID drops a repeat). Everything else — 4xx, refusals, Face ID cancel or
    /// failure, a wrong Mac — is `.rejected`. Either way the item stays failed until the owner taps: a
    /// `.timeout` item may be resent from the one-tap bar, a `.rejected` one only by its own 재시도.
    static func failReason(_ error: Error) -> FailReason {
        switch error {
        case is RemoteTransportError, is AttemptTimedOut: return .timeout
        case RemoteClientError.server(let status, _) where status >= 500: return .timeout
        case RemoteClientError.malformed: return .timeout
        case let error as URLError:
            switch error.code {
            case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
                 .cannotFindHost, .dnsLookupFailed: return .timeout
            default: return .rejected
            }
        default: return .rejected
        }
    }

    /// Runs one send attempt with an upper bound, so a request that never ends (a Face ID prompt left open,
    /// a stuck connection) does not hold the queue. The late result of an abandoned attempt is dropped here;
    /// `operation` itself must record a late success.
    @MainActor
    static func withDeadline<T>(_ seconds: TimeInterval, _ operation: @escaping @MainActor () async throws -> T) async throws -> T {
        let gate = DeadlineGate()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            var timer: Task<Void, Never>?
            let work = Task { @MainActor in
                let result: Result<T, Error>
                do { result = .success(try await operation()) } catch { result = .failure(error) }
                guard !gate.done else { return }
                gate.done = true
                timer?.cancel()
                continuation.resume(with: result)
            }
            timer = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                guard !gate.done else { return }
                gate.done = true
                work.cancel()
                continuation.resume(throwing: AttemptTimedOut())
            }
        }
    }

    struct Item: Codable, Equatable, Identifiable {
        var id: String { clientID }
        let clientID: String
        let text: String
        let replyTo: String?
        var createdAt: Date
        var attachment: RemoteAttachment? = nil
        var fileData: Data? = nil
        /// Set when the send failed or timed out; such an item is not sent again until the owner retries.
        var failedAt: Date? = nil
        /// Why it failed. Optional so queues saved before this field still load (nil: unknown).
        var failReason: FailReason? = nil
        /// When the current send attempt started; the timeout counts from here. Nil: not tried yet.
        var attemptedAt: Date? = nil
        /// Token of the current attempt; only that attempt's result may mark the item failed.
        var attempt: String? = nil

        var failed: Bool { failedAt != nil }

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

    /// What may go out now, oldest first (never the stale or failed ones).
    func due(now: Date) -> [Item] { items.filter { !$0.failed && now.timeIntervalSince($0.createdAt) < Self.staleAfter } }

    /// Waiting for the owner to resend or drop: failed, timed out or older than a day.
    func stale(now: Date) -> [Item] { items.filter { $0.failed || now.timeIntervalSince($0.createdAt) >= Self.staleAfter } }

    mutating func sent(_ clientID: String) { items.removeAll { $0.clientID == clientID } }

    mutating func fail(_ clientID: String, now: Date, reason: FailReason = .rejected) {
        if let index = items.firstIndex(where: { $0.clientID == clientID && !$0.failed }) {
            items[index].failedAt = now
            items[index].failReason = reason
        }
    }

    /// The result of one attempt: ignored unless it is still the item's current attempt. A refusal for that
    /// attempt replaces a timeout already set by `failTimedOut`, so a refused message is not resent on reconnect.
    mutating func fail(_ clientID: String, attempt: String, reason: FailReason, now: Date) {
        guard let index = items.firstIndex(where: { $0.clientID == clientID && $0.attempt == attempt }) else { return }
        if items[index].failed {
            if reason == .rejected { items[index].failReason = .rejected }
        } else {
            items[index].failedAt = now
            items[index].failReason = reason
        }
    }

    /// Starts a send attempt: the timeout counts from now. Returns the attempt's token.
    mutating func begin(_ clientID: String, now: Date) -> String? {
        guard let index = items.firstIndex(where: { $0.clientID == clientID }) else { return nil }
        let token = UUID().uuidString
        items[index].attemptedAt = now
        items[index].attempt = token
        return token
    }

    /// How long one attempt may take: `sendTimeout`, plus upload time for an attachment.
    static func timeout(for item: Item) -> TimeInterval {
        sendTimeout + Double(item.fileData?.count ?? 0) / uploadBytesPerSecond
    }

    /// Marks every item whose attempt ran past its timeout as failed. Returns whether anything changed.
    @discardableResult
    mutating func failTimedOut(now: Date) -> Bool {
        var changed = false
        for index in items.indices where !items[index].failed {
            guard let attemptedAt = items[index].attemptedAt,
                  now.timeIntervalSince(attemptedAt) >= Self.timeout(for: items[index]) else { continue }
            items[index].failedAt = now
            items[index].failReason = .timeout
            changed = true
        }
        return changed
    }

    /// When the earliest running attempt times out, if any.
    func nextTimeout() -> Date? {
        items.compactMap { item in
            guard !item.failed, let attemptedAt = item.attemptedAt else { return nil }
            return attemptedAt.addingTimeInterval(Self.timeout(for: item))
        }.min()
    }

    /// The owner chose to resend a failed or stale item: it gets a fresh time and is pending again
    /// (same clientID, so the Mac drops a duplicate).
    mutating func renew(_ clientID: String, now: Date) {
        guard let index = items.firstIndex(where: { $0.clientID == clientID }) else { return }
        items[index].createdAt = now
        Self.clearAttempt(&items[index])
    }

    /// Failed items that only timed out and are younger than a day: what the 「다시 보내기」 bar offers.
    func resendable(now: Date) -> [Item] {
        items.filter { $0.failReason == .timeout && now.timeIntervalSince($0.createdAt) < Self.staleAfter }
    }

    /// Only after the owner taps 「다시 보내기」: every `resendable` item is pending again (age kept, so the
    /// 24 h limit still applies). Refused items and unknown reasons stay failed. Returns whether anything changed.
    @discardableResult
    mutating func renewTimedOut(now: Date) -> Bool {
        let ids = Set(resendable(now: now).map(\.clientID))
        for index in items.indices where ids.contains(items[index].clientID) { Self.clearAttempt(&items[index]) }
        return !ids.isEmpty
    }

    private static func clearAttempt(_ item: inout Item) {
        item.failedAt = nil
        item.failReason = nil
        item.attemptedAt = nil
        item.attempt = nil
    }

    static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("chat-queue.json")
    }

    static func load(from url: URL = file, now: Date = Date()) -> ChatQueue {
        guard let data = try? Data(contentsOf: url), let items = try? JSONDecoder().decode([Item].self, from: data) else { return ChatQueue() }
        var queue = ChatQueue(items: items)
        queue.expireFiles(now: now)
        // An app that was closed mid-send must not show "sending" again on the next launch once that attempt's
        // time is up; items never tried stay pending and go out on reconnect.
        queue.failTimedOut(now: now)
        queue.save(to: url)
        return queue
    }

    func save(to url: URL = file) {
        Self.write(items, to: url)
    }

    /// One serial queue, so background saves land in the order they were made.
    private static let saveQueue = DispatchQueue(label: "floaterm-remote.chat-queue.save", qos: .utility)

    /// Saves a snapshot off the calling thread: with attachments the file can be hundreds of MB, too slow
    /// to encode and write on the main actor. Same file and format as `save(to:)`.
    func saveInBackground(to url: URL = file, completion: (@Sendable () -> Void)? = nil) {
        let snapshot = items
        Self.saveQueue.async {
            Self.write(snapshot, to: url)
            completion?()
        }
    }

    private static func write(_ items: [Item], to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
        // Unsent messages and attachment bytes stay on this phone only: set after every write, since an
        // atomic write replaces the file and its resource values.
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
    }
}
