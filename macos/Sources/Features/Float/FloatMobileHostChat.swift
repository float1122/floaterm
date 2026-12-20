import Darwin
import Foundation

/// The paired phone's text-only conversations with controllers on the existing relay.
final class FloatMobileHostChat {
    static let sender = "owner-phone"
    static let interval: TimeInterval = 20
    static let maxMessages = 50
    private static let historyBytes = 192 * 1024

    private struct Message: Codable {
        let id: String
        let from: String
        let ts: String
        let text: String
        var clientID: String? = nil
        var relayID: String? = nil

        func json(scrub: (String) -> String) -> [String: Any] {
            var row: [String: Any] = ["id": id, "from": from, "ts": ts, "text": FloatMobileHostChat.mask(text, scrub: scrub)]
            if let clientID { row["clientID"] = clientID }
            return row
        }
    }

    private struct RelayReply: Decodable {
        let from: String
        let to: String
        let msg: String
        let ts: String?
    }

    private final class HostLog {
        let lock = NSLock()
        /// Relay delivery succeeded, but the log write needs to be retried.
        var delivered: [String: Message] = [:]
        var polledHost: FloatRemoteHost?
        var cursor = 0
    }

    private let directory: URL
    private let lock = NSLock()
    private var logs: [String: HostLog] = [:]

    init(directory: URL) { self.directory = directory }

    private static func mask(_ text: String, scrub: (String) -> String) -> String {
        String(FloatMobileText.clean(FloatMobileText.redact(text, scrub: scrub).text).prefix(FloatMobileChat.maxText))
    }

    private func log(_ host: FloatRemoteHost) -> HostLog {
        lock.withLock {
            let key = host.name.lowercased()
            if let existing = logs[key] { return existing }
            let created = HostLog()
            logs[key] = created
            return created
        }
    }

    typealias Answer = (status: Int, body: [String: Any])
    private static var failed: Answer { (500, FloatMobileError.internalError.body) }

    func history(_ host: FloatRemoteHost, scrub: (String) -> String) -> Answer {
        let log = log(host)
        return log.lock.withLock {
            do {
                guard let fd = try openLog(host, create: false) else { return (200, ["messages": [] as [[String: Any]]]) }
                defer { close(fd) }
                var latest: [Message] = []
                try scan(fd) { row in
                    if latest.count == Self.maxMessages { latest.removeFirst() }
                    latest.append(row)
                }
                var rows: [[String: Any]] = []
                var budget = Self.historyBytes
                for message in latest.reversed() {
                    let row = message.json(scrub: scrub)
                    let bytes = try JSONSerialization.data(withJSONObject: row).count + 1
                    guard bytes <= budget else { break }
                    budget -= bytes
                    rows.append(row)
                }
                return (200, ["messages": Array(rows.reversed())])
            } catch { return Self.failed }
        }
    }

    func send(_ payload: [String: Any], host: FloatRemoteHost, role: String, env: FloatMobileEnvironment) -> Answer {
        guard Set(payload.keys).isSubset(of: ["text", "clientID"]), let raw = payload["text"] as? String,
              let text = FloatMobileChat.cleanText(raw),
              payload["clientID"] == nil || (payload["clientID"] as? String).map(FloatMobileChat.isValidClientID) == true else {
            return (400, FloatMobileError.badRequest.body)
        }
        guard FloatRemoteTools.secretRefusal(text, secrets: env.remoteSecrets()) == nil else {
            return (400, ["error": ["code": "secret_like"]])
        }
        let log = log(host)
        return log.lock.withLock {
            let now = env.now()
            let clientID = payload["clientID"] as? String
            let message = Message(id: UUID().uuidString.lowercased(), from: "owner", ts: FloatMobileProtocol.timestamp(now),
                                  text: Self.mask(text, scrub: env.scrub), clientID: clientID)
            do {
                guard let fd = try openLog(host, create: true) else { return Self.failed }
                defer { close(fd) }
                if let clientID {
                    var duplicate: Message?
                    try scan(fd) { row in
                        guard row.from == "owner", row.clientID == clientID, let date = FloatMobileChat.date(row.ts),
                              now.timeIntervalSince(date) <= FloatMobileChat.dedupeWindow else { return }
                        duplicate = row
                    }
                    if let duplicate {
                        log.delivered.removeValue(forKey: clientID)
                        return (200, ["message": duplicate.json(scrub: env.scrub), "duplicate": true])
                    }
                    if let delivered = log.delivered[clientID] {
                        try append(delivered, to: fd)
                        log.delivered.removeValue(forKey: clientID)
                        return (200, ["message": delivered.json(scrub: env.scrub), "duplicate": true])
                    }
                }

                let (result, _) = FloatRemoteTools.deliver(text, to: role, on: host, from: Self.sender, now: now,
                                                           runner: env.remoteRunner, timeout: 10)
                guard result.status == 0 else { return (503, ["error": ["code": "host_unreachable"]]) }
                if let clientID { log.delivered[clientID] = message }
                env.hub.record(from: Self.sender, to: role, text: text, via: .remote, scrub: env.scrub)
                try append(message, to: fd)
                if let clientID { log.delivered.removeValue(forKey: clientID) }
                return (201, ["message": message.json(scrub: env.scrub)])
            } catch { return Self.failed }
        }
    }

    /// Called on the polling worker; the pairing check runs before each SSH read and again before storing replies.
    func poll(hosts: [FloatRemoteHost], env: FloatMobileEnvironment, devices: () -> Set<String>, push: FloatMobilePush) {
        for host in hosts {
            guard let role = host.chatRole else { continue }
            guard !devices().isEmpty else { return }
            let log = log(host)
            if log.polledHost != host { log.polledHost = host; log.cursor = 0 }
            let limit = FloatRemoteRelay.defaultReplyLimit
            guard case .success(let output) = FloatRemoteTools.read(host, skip: log.cursor, limit: limit, runner: env.remoteRunner),
                  let batch = FloatRemoteRelay.replyLines(output, skip: log.cursor, limit: limit) else { continue }
            if batch.rotated { log.cursor = 0; continue }
            let paired = devices()
            guard !paired.isEmpty else { return }
            let replies = batch.lines.compactMap { line -> Message? in
                let data = Data(line.utf8)
                guard let reply = try? JSONDecoder().decode(RelayReply.self, from: data),
                      reply.to == Self.sender, reply.from == role else { return nil }
                let text = Self.mask(reply.msg, scrub: env.scrub)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let stamp = reply.ts.flatMap(FloatMobileChat.date) ?? env.now()
                return Message(id: UUID().uuidString.lowercased(), from: "controller", ts: FloatMobileProtocol.timestamp(stamp),
                               text: text, relayID: FloatMobileProtocol.hex(FloatMobileProtocol.sha256(data)))
            }
            do {
                if !replies.isEmpty {
                    try log.lock.withLock {
                        guard let fd = try openLog(host, create: true) else { throw CocoaError(.fileWriteUnknown) }
                        defer { close(fd) }
                        let ids = Set(replies.compactMap(\.relayID))
                        var seen = Set<String>()
                        try scan(fd) { row in
                            if let id = row.relayID, ids.contains(id) { seen.insert(id) }
                        }
                        for reply in replies {
                            guard let id = reply.relayID, seen.insert(id).inserted else { continue }
                            try append(reply, to: fd)
                            env.hub.record(from: role, to: Self.sender, text: reply.text, via: .remote, scrub: env.scrub)
                            push.enqueue(.init(kind: "chat", id: reply.id, level: .normal, preview: reply.text, host: host.name),
                                         devices: paired)
                        }
                    }
                }
                log.cursor = batch.next
            } catch {
                env.record("mobile_host_chat_store_failed", [:])
            }
        }
    }

    /// Open both path components without following links. Only private, user-owned regular files are accepted.
    private func openLog(_ host: FloatRemoteHost, create: Bool) throws -> Int32? {
        guard FloatRemoteHosts.isValidName(host.name) else { throw CocoaError(.fileReadInvalidFileName) }
        if create {
            try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            if mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw CocoaError(.fileWriteUnknown) }
        }
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if folder < 0, !create, errno == ENOENT { return nil }
        guard folder >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            throw CocoaError(.fileReadNoPermission)
        }
        let flags = (create ? O_RDWR | O_CREAT | O_APPEND : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        let fd = openat(folder, host.name + ".jsonl", flags, mode_t(0o600))
        if fd < 0, !create, errno == ENOENT { return nil }
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_mode & 0o777 == 0o600 else {
            close(fd)
            throw CocoaError(.fileReadNoPermission)
        }
        return fd
    }

    private func scan(_ fd: Int32, consume: (Message) -> Void) throws {
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let decoder = JSONDecoder()
        var buffer = Data()
        while let chunk = try handle.read(upToCount: 32 * 1024), !chunk.isEmpty {
            buffer.append(chunk)
            if let end = buffer.lastIndex(of: 0x0A) {
                for line in buffer[..<end].split(separator: 0x0A) {
                    if let row = try? decoder.decode(Message.self, from: line) { consume(row) }
                }
                buffer = Data(buffer[buffer.index(after: end)...])
            }
            guard buffer.count <= FloatMobileProtocol.maxBodyBytes * 2 else { throw CocoaError(.fileReadCorruptFile) }
        }
    }

    private func append(_ message: Message, to fd: Int32) throws {
        var data = try JSONEncoder().encode(message)
        data.append(0x0A)
        let end = lseek(fd, 0, SEEK_END)
        guard end >= 0 else { throw CocoaError(.fileWriteUnknown) }
        if end > 0 {
            var last: UInt8 = 0
            guard pread(fd, &last, 1, end - 1) == 1 else { throw CocoaError(.fileWriteUnknown) }
            // Keep an incomplete append invalid even if only its newline was missing.
            if last != 0x0A { data.insert(contentsOf: [0x21, 0x0A], at: 0) }
        }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
    }
}
