import Darwin
import Foundation

// The phone reads the message hub (GET /v1/hub) and the owner joins a thread (POST /v1/hub/reply).
// The hub file is FloatHubLog's (messages.jsonl and `.1`); its text was masked when written and is masked again here.

/// Never runs anything: the default for environments without remote hosts (unit tests that do not inject one).
struct FloatMobileNoRemoteRunner: FloatRemoteRunning {
    func run(_ executable: URL, _ arguments: [String], stdin: Data?, timeout: TimeInterval) -> FloatRemoteRunResult {
        .init(status: -1, stdout: Data(), stderr: Data())
    }
}

/// The one strict hub reader. GET /v1/hub (old phones), GET /v1/rooms/sessions, the `hub` WebSocket topic, the
/// room list and the reply name check all read through it.
///
/// messages.jsonl and `.1` are each opened O_NOFOLLOW and fstat'ed: a regular file, owned by `owner`, mode 0600.
/// An unsafe current file fails the read with a code only; an unsafe `.1` is left out and the answer carries
/// `code`. Every name and text is masked again on read (redact + redactInternal). A missing file reads as empty.
enum FloatHubReader {
    /// The most bytes read from each file (its tail); each is about 2 MiB at most by rotation.
    static let maxReadBytes = 4 * 1024 * 1024
    /// The paths the sessions room shows; `chat` (and later `group`) have their own rooms.
    static let sessionsVia: Set<String> = ["pane", "peer", "remote"]
    static let defaultPage = 50
    static let maxPage = 100
    /// Measured on the JSON-encoded answer.
    static let maxBody = 200 * 1024
    static let maxText = 2000
    /// GET /v1/hub keeps the old phones' text cap.
    static let hubMaxText = 4000
    static let maxName = FloatHubLog.maxNameLength
    /// How much of a row's text (times its output cap) reaches redactInternal.
    static let cutFactor = 4
    /// The only `code` value: a fixed string, never a path or a uid.
    static let unsafeCode = "hub_file_unsafe"

    enum Request {
        /// GET /v1/hub: every `via`, newest first, rows older than `before` (a timestamp).
        case hub(before: Date?, limit: Int)
        /// The sessions room's newest rows, oldest first.
        case latest(limit: Int)
        /// Rows after a position, oldest first (live paging and the `hub` topic).
        case after(Position, limit: Int)
        /// Rows before a position, oldest first (older pages).
        case before(Position, limit: Int)
    }

    /// A place in one hub file, named by its inode: rotation renames the file, so a position keeps pointing at the
    /// same bytes after its file became `.1`.
    struct Position: Equatable {
        let inode: UInt64
        let offset: UInt64

        init(inode: UInt64, offset: UInt64) {
            self.inode = inode
            self.offset = offset
        }

        /// The opaque cursor text `<inode>:<offset>`: two runs of 1-20 decimal digits, nothing else.
        init?(text: String) {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  parts.allSatisfy({ part in !part.isEmpty && part.count <= 20 && part.allSatisfy { ("0"..."9").contains($0) } }),
                  let inode = UInt64(parts[0]), let offset = UInt64(parts[1]) else { return nil }
            self.init(inode: inode, offset: offset)
        }

        var text: String { "\(inode):\(offset)" }
    }

    enum Failure: Error, Equatable {
        case badRequest
        case rotationInProgress
        /// A fixed code (`unsafeCode`) only.
        case file(String)
    }

    /// One parsed line, raw (the reader masks what it returns).
    struct Row {
        let ts: String
        let date: Date
        let from: String
        let to: String
        let text: String
        let via: String
        /// The file's inode and the line's byte range in it.
        var inode: UInt64 = 0
        var offset: UInt64 = 0
        var end: UInt64 = 0

        var start: Position { Position(inode: inode, offset: offset) }
        var after: Position { Position(inode: inode, offset: end) }

        /// First 16 hex characters of the hash over the file position, timestamp and displayed names.
        func id(maskedFrom: String, maskedTo: String) -> String {
            let input = "\(inode)|\(ts)|\(maskedFrom)|\(maskedTo)|\(offset)"
            return String(FloatMobileProtocol.hex(FloatMobileProtocol.sha256(Data(input.utf8))).prefix(16))
        }
    }

    struct File {
        let inode: UInt64
        /// fstat size.
        let size: UInt64
        /// Just past the last whole line: a line still being written is read next time.
        let complete: UInt64
        let rows: [Row]

        var end: Position { Position(inode: inode, offset: complete) }
    }

    struct Snapshot {
        var current: File?
        var previous: File?
        var previousUnsafe = false

        /// `.1` then the current file, oldest first.
        var rows: [Row] { (previous?.rows ?? []) + (current?.rows ?? []) }
        /// The live end: just past the last whole line of the newest file held.
        var end: Position { current?.end ?? previous?.end ?? Position(inode: 0, offset: 0) }
    }

    /// One answer: the JSON body, and each message with the position just after its line (the `hub` topic's cursor).
    struct Answer {
        var body: [String: Any]
        var items: [(message: [String: Any], after: Position)] = []
        var more = false
        var cursor = Position(inode: 0, offset: 0)
    }

    static func page(_ hub: FloatHubLog, _ request: Request, scrub: (String) -> String,
                     owner: uid_t = getuid(), didRead: ((URL, Int) -> Void)? = nil) -> Result<[String: Any], Failure> {
        read(hub, request, scrub: scrub, owner: owner, didRead: didRead).map(\.body)
    }

    /// Every row of both files, oldest first, raw. Fails when the current file is unsafe or kept rotating.
    static func rows(_ hub: FloatHubLog, owner: uid_t = getuid(),
                     didRead: ((URL, Int) -> Void)? = nil) -> Result<[Row], Failure> {
        snapshot(hub, owner: owner, didRead: didRead).map(\.rows)
    }

    /// The live end position (where a new `hub` subscription starts).
    static func end(_ hub: FloatHubLog, owner: uid_t = getuid()) -> Result<Position, Failure> {
        snapshot(hub, owner: owner).map(\.end)
    }

    /// The current file's fstat inode and size, without reading it: the `hub` topic reads only when this changes.
    static func stamp(_ hub: FloatHubLog) -> String {
        guard hub.isEnabled else { return "off" }
        let fd = open(hub.file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return "none:\(errno)" }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return "none" }
        return "\(info.st_ino):\(info.st_size)"
    }

    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    // MARK: Pages

    /// Cut to cutFactor times the output cap after redact and before redactInternal.
    private static func mask(_ raw: String, cap: Int, scrub: (String) -> String) -> (text: String, cut: Bool) {
        let redacted = FloatMobileText.redact(raw, scrub: scrub, keepUUIDs: true).text
        let keep = cap * cutFactor
        let cut = redacted.count > keep
        return (FloatMobileText.redactInternal(cut ? String(redacted.prefix(keep)) : redacted), cut)
    }

    static func maskedName(_ raw: String, scrub: (String) -> String) -> String {
        String(mask(raw, cap: maxName, scrub: scrub).text.prefix(maxName))
    }

    static func read(_ hub: FloatHubLog, _ request: Request, scrub: (String) -> String,
                     owner: uid_t = getuid(), didRead: ((URL, Int) -> Void)? = nil) -> Result<Answer, Failure> {
        let after: Position?
        if case .after(let position, _) = request { after = position } else { after = nil }
        let snap: Snapshot
        switch snapshot(hub, owner: owner, after: after, didRead: didRead) {
        case .failure(let failure): return .failure(failure)
        case .success(let value): snap = value
        }
        func name(_ raw: String) -> String { maskedName(raw, scrub: scrub) }
        func sessionsMessage(_ row: Row) -> [String: Any] {
            let text = mask(row.text, cap: maxText, scrub: scrub)
            let from = name(row.from), to = name(row.to)
            let id = row.id(maskedFrom: from, maskedTo: to)
            var message: [String: Any] = ["id": id, "ts": row.ts, "from": from, "to": to,
                                          "text": String(text.text.prefix(maxText)), "via": row.via]
            if text.cut || text.text.count > maxText { message["truncated"] = true }
            return message
        }
        func hubMessage(_ row: Row) -> [String: Any] {
            ["ts": row.ts, "from": name(row.from), "to": name(row.to),
             "text": String(mask(row.text, cap: hubMaxText, scrub: scrub).text.prefix(hubMaxText)), "via": String(row.via.prefix(16))]
        }
        var base: [String: Any] = [:]
        if snap.previousUnsafe { base["code"] = unsafeCode }

        switch request {
        case .hub(let before, let limit):
            let older = Array(snap.rows.reversed().filter { before == nil || $0.date < before! })
            var count = min(limit, older.count)
            // Rows sharing the last shown timestamp all go on this page: `before` is strict, so a run split across
            // two pages would lose its older part. The page may go over `limit` for it.
            while count > 0, count < older.count, older[count].date == older[count - 1].date { count += 1 }
            var shown = Array(older.prefix(count))
            var messages = shown.map(hubMessage)
            base["more"] = true
            let kept = fit(messages, base: base)
            if kept < shown.count {
                shown.removeLast(shown.count - kept)
                messages.removeLast(messages.count - kept)
                // Cut inside a run: leave the whole run for the next page, unless the run is the whole page (one run
                // over 200 KiB cannot be reached again by a timestamp; the sessions room's cursors can).
                if let last = shown.last, older[kept].date == last.date,
                   let runStart = shown.firstIndex(where: { $0.date == last.date }), runStart > 0 {
                    shown.removeLast(shown.count - runStart)
                    messages.removeLast(messages.count - runStart)
                }
            }
            let more = older.count > shown.count
            base["messages"] = messages
            base["more"] = more
            return .success(Answer(body: base, more: more))

        case .latest(let limit), .before(_, let limit):
            var candidates: [Row]
            var empty = snap.end
            if case .before(let position, _) = request {
                empty = position
                if let current = snap.current, position.inode == current.inode {
                    guard position.offset <= current.size else { return .failure(.badRequest) }
                    candidates = (snap.previous?.rows ?? []) + current.rows.filter { $0.end <= position.offset }
                } else if let previous = snap.previous, position.inode == previous.inode {
                    guard position.offset <= previous.size else { return .failure(.badRequest) }
                    candidates = previous.rows.filter { $0.end <= position.offset }
                } else {
                    // Its file is gone (rotated out twice): every row before it went with it.
                    candidates = []
                }
            } else {
                candidates = snap.rows
            }
            let visible = candidates.filter { sessionsVia.contains($0.via) }
            var shown = Array(visible.suffix(limit))
            var messages = shown.map(sessionsMessage)
            base["more"] = true
            base["cursor"] = snap.end.text
            base["before"] = Self.widestPosition
            let kept = fit(messages.reversed(), base: base)
            // Over the size cap: the oldest rows are cut.
            shown.removeFirst(shown.count - kept)
            messages.removeFirst(messages.count - kept)
            let more = visible.count > shown.count
            base["messages"] = messages
            base["more"] = more
            base["before"] = (shown.first?.start ?? empty).text
            return .success(Answer(body: base, more: more, cursor: snap.end))

        case .after(let position, let limit):
            var candidates: [Row]
            if let current = snap.current, position.inode == current.inode {
                guard position.offset <= current.size else { return .failure(.badRequest) }
                candidates = current.rows.filter { $0.offset >= position.offset }
            } else if let previous = snap.previous, position.inode == previous.inode {
                guard position.offset <= previous.size else { return .failure(.badRequest) }
                candidates = previous.rows.filter { $0.offset >= position.offset } + (snap.current?.rows ?? [])
            } else {
                // A file no longer held: start from the oldest row held.
                candidates = snap.rows
            }
            let visible = candidates.filter { sessionsVia.contains($0.via) }
            var shown = Array(visible.prefix(limit))
            var messages = shown.map(sessionsMessage)
            base["more"] = true
            base["cursor"] = Self.widestPosition
            base["before"] = Self.widestPosition
            let kept = fit(messages, base: base)
            // Over the size cap: the newest rows wait for the next page.
            shown.removeLast(shown.count - kept)
            messages.removeLast(messages.count - kept)
            let more = visible.count > shown.count
            // Past every bad or hidden line when nothing is left; else just after the last row shown.
            let cursor = more ? (shown.last?.after ?? position) : snap.end
            base["messages"] = messages
            base["more"] = more
            base["cursor"] = cursor.text
            base["before"] = (shown.first?.start ?? position).text
            let items = zip(messages, shown).map { (message: $0.0, after: $0.1.after) }
            return .success(Answer(body: base, items: items, more: more, cursor: cursor))
        }
    }

    /// Stands in for any position while sizing a page (the longest a position text can be).
    private static let widestPosition = "\(UInt64.max):\(UInt64.max)"

    /// How many of `messages`, taken in order, fit `base` plus them within `maxBody` when encoded.
    private static func fit<S: Sequence>(_ messages: S, base: [String: Any]) -> Int where S.Element == [String: Any] {
        func size(_ object: Any) -> Int { (try? JSONSerialization.data(withJSONObject: object))?.count ?? Int.max }
        var empty = base
        empty["messages"] = [[String: Any]]()
        var total = size(empty)
        var count = 0
        for message in messages {
            let add = size(message) + (count == 0 ? 0 : 1)
            guard total + add <= maxBody else { break }
            total += add
            count += 1
        }
        return count
    }

    // MARK: Files

    private enum Opened {
        case missing
        case unsafe
        case file(File)

        var inode: UInt64? {
            if case .file(let file) = self { return file.inode }
            return nil
        }
    }

    static func snapshot(_ hub: FloatHubLog, owner: uid_t, after: Position? = nil,
                         didRead: ((URL, Int) -> Void)? = nil) -> Result<Snapshot, Failure> {
        // A disabled hub (unit-test hosts) reads nothing.
        guard hub.isEnabled else { return .success(Snapshot()) }
        let backup = hub.file.appendingPathExtension("1")
        for _ in 0..<2 {
            var snap = Snapshot()
            switch load(hub.file, owner: owner, after: after, didRead: didRead) {
            case .missing: break
            case .unsafe: return .failure(.file(unsafeCode))
            case .file(let file): snap.current = file
            }
            // A cursor in the current file needs no rows from the backup. Still check the backup's safety.
            let cursorInCurrent = after.map { $0.inode == snap.current?.inode } ?? false
            switch load(backup, owner: owner, after: after, metadataOnly: cursorInCurrent, didRead: didRead) {
            case .missing: break
            case .unsafe: snap.previousUnsafe = true
            case .file(let file):
                if !cursorInCurrent, file.inode != snap.current?.inode { snap.previous = file }
            }
            // A rename between the two opens can hide the new current file. Retry the pair once.
            let current = load(hub.file, owner: owner, metadataOnly: true)
            if case .unsafe = current { return .failure(.file(unsafeCode)) }
            if current.inode == snap.current?.inode { return .success(snap) }
        }
        return .failure(.rotationInProgress)
    }

    /// Validates the opened file, then optionally reads whole lines from its bounded tail or cursor.
    private static func load(_ url: URL, owner: uid_t, after: Position? = nil, metadataOnly: Bool = false,
                             didRead: ((URL, Int) -> Void)? = nil) -> Opened {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return errno == ENOENT ? .missing : .unsafe }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == owner,
              (info.st_mode & 0o7777) == 0o600 else { return .unsafe }
        let inode = UInt64(info.st_ino)
        let size = UInt64(max(info.st_size, 0))
        if metadataOnly { return .file(File(inode: inode, size: size, complete: 0, rows: [])) }
        let tailStart = size - min(size, UInt64(maxReadBytes))
        func read(from first: UInt64) -> Data {
            let take = Int(size - first)
            var data = Data(count: take)
            let got = data.withUnsafeMutableBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                var total = 0
                while total < take {
                    let n = pread(fd, base + total, take - total, off_t(first) + off_t(total))
                    if n <= 0 { break }
                    total += n
                }
                return total
            }
            if got > 0 { didRead?(url, got) }
            return data.prefix(got)
        }

        var first = tailStart
        if let after, after.inode == inode, after.offset > tailStart, after.offset <= size {
            // The preceding byte lets the parser keep a line starting right at a valid cursor.
            first = after.offset - 1
        }
        var data = read(from: first)
        if first > tailStart, !data.contains(0x0A) {
            // A client can supply an offset inside an unfinished line. Recover the last complete position.
            first = tailStart
            data = read(from: first)
        }
        var offset = first
        // Started mid-file: drop the cut first line.
        if first > 0 {
            guard let newline = data.firstIndex(of: 0x0A) else { return .file(File(inode: inode, size: size, complete: size, rows: [])) }
            offset += UInt64(newline + 1)
            data = Data(data[data.index(after: newline)...])
        }
        var rows: [Row] = []
        var lineStart = data.startIndex
        while let newline = data[lineStart...].firstIndex(of: 0x0A) {
            let line = data[lineStart..<newline]
            let start = offset + UInt64(lineStart - data.startIndex)
            let end = offset + UInt64(newline + 1 - data.startIndex)
            if var row = parse(line) {
                row.inode = inode
                row.offset = start
                row.end = end
                rows.append(row)
            }
            lineStart = newline + 1
        }
        let complete = offset + UInt64(lineStart - data.startIndex)
        return .file(File(inode: inode, size: size, complete: complete, rows: rows))
    }

    /// A truncated line or bad JSON is skipped (the position still moves past it).
    static func parse(_ line: Data.SubSequence) -> Row? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let ts = object["ts"] as? String, let date = date(ts),
              let from = object["from"] as? String, !from.isEmpty,
              let to = object["to"] as? String, !to.isEmpty,
              let text = object["text"] as? String,
              let via = object["via"] as? String, !via.isEmpty else { return nil }
        return Row(ts: ts, date: date, from: from, to: to, text: text, via: via)
    }
}

/// The clientIDs of hub replies that went through, for 7 days, with their answers: a retried request never
/// delivers twice. Reserved before delivery (check and reserve under one lock); a reply nobody got is released.
final class FloatMobileHubReplyBook {
    static let memory: TimeInterval = 7 * 24 * 3600
    static let maxEntries = 512

    enum Reservation {
        case reserved
        case inFlight
        case sent([String: Any])
    }

    private let lock = NSLock()
    private var sent: [String: (at: Date, answer: [String: Any])] = [:]
    private var pending: Set<String> = []

    func reserve(_ key: String, now: Date) -> Reservation {
        lock.lock()
        defer { lock.unlock() }
        sent = sent.filter { now.timeIntervalSince($0.value.at) < Self.memory }
        if let found = sent[key] { return .sent(found.answer) }
        if pending.contains(key) { return .inFlight }
        pending.insert(key)
        return .reserved
    }

    func confirm(_ key: String, answer: [String: Any], now: Date) {
        lock.lock()
        defer { lock.unlock() }
        pending.remove(key)
        if sent.count >= Self.maxEntries, let oldest = sent.min(by: { $0.value.at < $1.value.at }) { sent[oldest.key] = nil }
        sent[key] = (now, answer)
    }

    func release(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        pending.remove(key)
    }
}

extension FloatMobileServer {
    static let hubDefaultPage = FloatHubReader.defaultPage
    static let hubMaxPage = FloatHubReader.maxPage
    static let hubMaxNames = 3
    /// A reply may only go to a name seen in the hub within this window.
    static let hubRecentWindow: TimeInterval = 24 * 3600
    /// The relay's own hub line is not written for a reply: the reply is recorded once, from "owner".
    private static let silentHub = FloatHubLog(file: URL(fileURLWithPath: "/dev/null"), enabled: false)

    /// `GET /v1/hub?before=<ts>&limit=N` (old phones): newest first, every `via`, re-masked (redact + redactInternal),
    /// text ≤ 4000, at most 200 KiB; rows sharing the last timestamp stay on one page. Through the strict reader: an
    /// unsafe current file is 500 with a code only, an unsafe `.1` adds `code`. No event line.
    func hubAnswer(query: [String: String]) -> (status: Int, body: [String: Any]) {
        let bad = (400, FloatMobileError.badRequest.body)
        guard let limitValue = Self.decimal(query["limit"], maxDigits: 3) else { return bad }
        let limit = limitValue.map { Int($0) } ?? Self.hubDefaultPage
        guard (1...Self.hubMaxPage).contains(limit) else { return bad }
        var before: Date?
        if let raw = query["before"] {
            guard let date = FloatHubReader.date(raw) else { return bad }
            before = date
        }
        return Self.hubReply(FloatHubReader.page(env.hub, .hub(before: before, limit: limit), scrub: env.scrub, owner: env.hubOwner))
    }

    /// `GET /v1/rooms/sessions?cursor=<c>|before=<c>&limit=N` (read): the sessions room through the same reader.
    func roomsSessionsAnswer(query: [String: String]) -> (status: Int, body: [String: Any]) {
        let bad = (400, FloatMobileError.badRequest.body)
        guard let limitValue = Self.decimal(query["limit"], maxDigits: 3) else { return bad }
        let limit = limitValue.map { Int($0) } ?? FloatHubReader.defaultPage
        guard (1...FloatHubReader.maxPage).contains(limit) else { return bad }
        let request: FloatHubReader.Request
        switch (query["cursor"], query["before"]) {
        case (nil, nil):
            request = .latest(limit: limit)
        case (let text?, nil):
            guard let position = FloatHubReader.Position(text: text) else { return bad }
            request = .after(position, limit: limit)
        case (nil, let text?):
            guard let position = FloatHubReader.Position(text: text) else { return bad }
            request = .before(position, limit: limit)
        default:
            return bad
        }
        return Self.hubReply(FloatHubReader.page(env.hub, request, scrub: env.scrub, owner: env.hubOwner, didRead: env.hubReads))
    }

    private static func hubReply(_ result: Result<[String: Any], FloatHubReader.Failure>) -> (status: Int, body: [String: Any]) {
        switch result {
        case .success(let body): return (200, body)
        case .failure(.badRequest): return (400, FloatMobileError.badRequest.body)
        case .failure(.rotationInProgress): return (503, FloatMobileError.unavailable.body)
        case .failure(.file(let code)): return (500, ["error": ["code": code]])
        }
    }

    /// Names (pane roles, remote roles, "owner", "api:<id>") seen as `from` or `to` within the last 24 h. An owner
    /// reply's `to` lists several names joined by ", ".
    func hubRecentNames(now: Date) -> Set<String> {
        var names: Set<String> = []
        for row in (try? FloatHubReader.rows(env.hub, owner: env.hubOwner).get()) ?? [] where now.timeIntervalSince(row.date) <= Self.hubRecentWindow {
            names.insert(row.from)
            for part in row.to.components(separatedBy: ", ") { names.insert(part) }
        }
        return names
    }

    /// `POST /v1/hub/reply {to, text, clientID}` (write grade, bio key). Each name gets the text with the header
    /// `[오너 → a, b]`: a local pane by role through the phone's pane send (the controller through its chat inbox),
    /// a remote role through the relay. One hub line from "owner"; the event never carries text.
    func hubReplyAnswer(payload: [String: Any], device: String) -> (status: Int, body: [String: Any]) {
        var reason = "bad_request"
        var accepted = false
        defer {
            if !accepted { env.record("mobile_denied", ["route": "hub_reply", "reason": reason]) }
        }
        let bad = (400, FloatMobileError.badRequest.body)
        guard Set(payload.keys) == ["to", "text", "clientID"], let names = payload["to"] as? [String],
              let raw = payload["text"] as? String, let clientID = payload["clientID"] as? String,
              FloatMobileChat.isValidClientID(clientID),
              (1...Self.hubMaxNames).contains(names.count), Set(names).count == names.count,
              names.allSatisfy({ !$0.isEmpty && $0.count <= FloatHubLog.maxNameLength && $0 != "owner" }),
              let text = FloatMobileChat.cleanText(raw) else { return bad }
        let now = env.now()
        let key = device + "|" + clientID
        switch hubReplies.reserve(key, now: now) {
        case .sent(let answer):
            accepted = true
            return (200, answer.merging(["duplicate": true]) { $1 })
        case .inFlight:
            reason = "in_flight"
            return (409, FloatMobileError.conflict.body)
        case .reserved:
            break
        }
        var delivered: [String] = []
        defer { if delivered.isEmpty { hubReplies.release(key) } }
        let recent = hubRecentNames(now: now)
        guard names.allSatisfy({ recent.contains($0) }) else {
            reason = "unknown_name"
            return bad
        }
        // The same detector as remote_send and notes, plus values filled this session (the registry scrub).
        guard FloatSecretDetector.rule(text) == nil, env.scrub(text) == text else {
            reason = "secret_like"
            return (400, ["error": ["code": "secret_like"]])
        }
        let header = "[오너 → " + names.joined(separator: ", ") + "]"
        let panes = env.panes()
        let config = env.remoteHosts()
        var failed: [String] = []
        for name in names {
            let ok: Bool
            if let paneID = panes.first(where: { $0["role"] as? String == name })?["paneID"] as? String {
                ok = deliverHubLocal(paneID: paneID, header: header, text: text)
            } else if let host = config.host(forRole: name) {
                ok = host.hasRelay && deliverHubRemote(role: name, header: header, text: text, config: config, now: now)
            } else {
                ok = false
            }
            if ok { delivered.append(name) } else { failed.append(name) }
        }
        guard !delivered.isEmpty else {
            reason = "delivery_failed"
            return (503, FloatMobileError.unavailable.body.merging(["delivered": [String](), "failed": failed]) { $1 })
        }
        accepted = true
        let answer: [String: Any] = ["delivered": delivered, "failed": failed]
        hubReplies.confirm(key, answer: answer, now: now)
        env.hub.record(from: "owner", to: delivered.joined(separator: ", "), text: text, via: .chat, scrub: env.scrub)
        env.record("mobile_hub_reply", ["by": "mobile:" + device.prefix(8), "to": names, "count": delivered.count,
                                        "failed": failed.count])
        return (200, answer)
    }

    /// A pane takes one plain line (FloatNudgeGate): header, a space, the text with line breaks as spaces.
    private func deliverHubLocal(paneID: String, header: String, text: String) -> Bool {
        if env.isController(paneID) {
            guard let chat = env.chat else { return false }
            switch chat.postOwner(text: header + " " + text, replyTo: nil, clientID: nil) {
            case .created, .existing: return true
            case .invalid, .failed: return false
            }
        }
        let flat = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        let line = header + " " + flat
        guard FloatNudgeGate.validate(line) == nil else { return false }
        return env.sendText(paneID, line) == .ok
    }

    /// remote_send's delivery (secret checks already passed), from "owner", header on its own first line.
    func deliverHubRemote(role: String, header: String, text: String, config: FloatRemoteHostsConfig, now: Date) -> Bool {
        let result = FloatRemoteTools.send(["role": role, "msg": header + "\n" + text], config: config, runner: env.remoteRunner,
                                           secrets: [], now: now, from: "owner", hub: Self.silentHub)
        if case .success = result { return true }
        return false
    }
}
