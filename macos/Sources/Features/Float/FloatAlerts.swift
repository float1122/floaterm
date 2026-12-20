import Darwin
import Foundation

/// The phone's alerts tab store: automated owner alerts, kept apart from the chat.
/// `alerts.jsonl` in an owner-only folder (dir 0700, file 0600), one JSON row per line, append-only. A repeat with
/// the same dedup key inside 10 minutes appends the same row again with a higher count (readers keep the last copy
/// per id). `trim` rewrites the file atomically with the last 30 days / `maxRows` rows. Thread-safe.
/// This file never logs and never writes to the event feed: alert text stays in this store.
final class FloatAlerts {
    struct Row: Equatable {
        let id: String
        let ts: String
        let kind: String
        let severity: String
        let title: String
        let body: String
        let dedupKey: String?
        let source: String?
        let count: Int

        func json() -> [String: Any] {
            var out: [String: Any] = ["id": id, "ts": ts, "kind": kind, "severity": severity, "title": title, "body": body,
                                      "count": count]
            if let dedupKey { out["dedupKey"] = dedupKey }
            if let source { out["source"] = source }
            return out
        }

        init(id: String, ts: String, kind: String, severity: String, title: String, body: String, dedupKey: String?,
             source: String?, count: Int) {
            self.id = id
            self.ts = ts
            self.kind = kind
            self.severity = severity
            self.title = title
            self.body = body
            self.dedupKey = dedupKey
            self.source = source
            self.count = count
        }

        init?(_ object: [String: Any]) {
            guard let id = object["id"] as? String, FloatAlerts.isValidID(id), let ts = object["ts"] as? String,
                  let kind = object["kind"] as? String, FloatAlerts.kinds.contains(kind),
                  let severity = object["severity"] as? String, FloatAlerts.severities.contains(severity),
                  let title = object["title"] as? String, let body = object["body"] as? String,
                  let count = (object["count"] as? NSNumber)?.intValue, count >= 1 else { return nil }
            self.init(id: id, ts: ts, kind: kind, severity: severity, title: title, body: body,
                      dedupKey: object["dedupKey"] as? String, source: object["source"] as? String, count: count)
        }

        var date: Date? { FloatMobileChat.date(ts) }
    }

    enum PostResult {
        case created(Row)
        case deduped(Row)
        case invalid
    }

    static let maxTitle = 120
    static let maxBody = 4000
    static let maxRows = 2000
    static let maxAge: TimeInterval = 30 * 24 * 3600
    static let dedupWindow: TimeInterval = 10 * 60
    static let maxPage = 200
    static let maxDedupKey = 120
    static let maxSource = 64
    static let kinds = ["resource", "server", "deadman", "codex", "engine", "app"]
    static let severities = ["info", "warn", "critical"]

    static let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FloatTerm/alerts", isDirectory: true)

    static let shared = FloatAlerts(directory: defaultDirectory)

    let directory: URL
    let file: URL
    private let ackFile: URL
    private let now: () -> Date
    private let rowLimit: Int
    private let lock = NSLock()

    init(directory: URL, now: @escaping () -> Date = Date.init, maxRows: Int = FloatAlerts.maxRows) {
        self.directory = directory
        file = directory.appendingPathComponent("alerts.jsonl")
        ackFile = directory.appendingPathComponent("ack.json")
        self.now = now
        rowLimit = max(1, maxRows)
    }

    static func isValidID(_ id: String) -> Bool {
        (1...64).contains(id.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    // MARK: Post

    func post(kind: String, severity: String, title: String, body: String, dedupKey: String?, source: String?) -> PostResult {
        guard Self.kinds.contains(kind), Self.severities.contains(severity),
              title.count <= Self.maxTitle, body.count <= Self.maxBody else { return .invalid }
        let cleanTitle = String(Self.mask(Self.clean(title, keepLines: false)).trimmingCharacters(in: .whitespaces).prefix(Self.maxTitle))
        guard !cleanTitle.isEmpty else { return .invalid }
        let cleanBody = String(Self.mask(Self.clean(body, keepLines: true)).prefix(Self.maxBody))
        let key = dedupKey.map { String(Self.clean($0, keepLines: false).trimmingCharacters(in: .whitespaces).prefix(Self.maxDedupKey)) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let from = source.map { String(Self.mask(Self.clean($0, keepLines: false)).trimmingCharacters(in: .whitespaces).prefix(Self.maxSource)) }
            .flatMap { $0.isEmpty ? nil : $0 }

        lock.lock()
        defer { lock.unlock() }
        let stamp = now()
        let lines = readLines()
        let current = Self.merge(lines.map(\.row))
        if let key, let previous = current.last(where: { $0.dedupKey == key }), let date = previous.date,
           stamp.timeIntervalSince(date) <= Self.dedupWindow {
            let repeated = Row(id: previous.id, ts: previous.ts, kind: previous.kind, severity: previous.severity,
                               title: previous.title, body: previous.body, dedupKey: previous.dedupKey,
                               source: previous.source, count: previous.count + 1)
            guard append(repeated) else { return .invalid }
            trimIfLarge(lineCount: lines.count + 1, rows: current, stamp: stamp)
            return .deduped(repeated)
        }
        let row = Row(id: Self.makeID(), ts: FloatMobileProtocol.timestamp(stamp), kind: kind, severity: severity,
                      title: cleanTitle, body: cleanBody, dedupKey: key, source: from, count: 1)
        guard append(row) else { return .invalid }
        trimIfLarge(lineCount: lines.count + 1, rows: current + [row], stamp: stamp)
        return .created(row)
    }

    private static func makeID() -> String {
        "al-" + FloatMobileProtocol.random(6).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Read

    /// Every row once (the last copy of each id), oldest first.
    func rows() -> [Row] {
        lock.lock()
        defer { lock.unlock() }
        return Self.merge(readLines().map(\.row))
    }

    /// `GET /v1/alerts`: rows written after the byte `cursor` (from the start without one), oldest first, at most
    /// `limit` rows and about `maxBytes` of JSON. A repeat of a row already on the page replaces it in place.
    func page(cursor: UInt64?, limit: Int, maxBytes: Int = 200 * 1024) -> (rows: [Row], cursor: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        let (lines, start) = linesAfter(cursor ?? 0)
        var out: [Row] = []
        var bytes = 0
        var next = start
        for line in lines {
            if let index = out.firstIndex(where: { $0.id == line.row.id }) {
                out[index] = line.row
            } else {
                let size = (try? JSONSerialization.data(withJSONObject: line.row.json()).count) ?? 0
                guard out.count < limit, out.isEmpty || bytes + size <= maxBytes else { break }
                bytes += size
                out.append(line.row)
            }
            next = line.end
        }
        return (out, next)
    }

    /// Each row line after `cursor` with its own end cursor (the WebSocket topic). A repeat comes again with its new count.
    func after(cursor: UInt64, limit: Int) -> [(row: Row, end: UInt64)] {
        lock.lock()
        defer { lock.unlock() }
        return linesAfter(cursor).lines.prefix(limit).map { ($0.row, $0.end) }
    }

    /// The file's current end (a WebSocket subscription without a cursor starts here).
    func end() -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    // MARK: Ack

    /// `POST /v1/alerts/ack`: the phone has shown everything up to `upTo`. Only moves forward.
    func ack(upTo: String) -> Bool {
        guard Self.isValidID(upTo) else { return false }
        lock.lock()
        defer { lock.unlock() }
        let list = Self.merge(readLines().map(\.row))
        guard let index = list.firstIndex(where: { $0.id == upTo }) else { return false }
        if let current = readAck(), let old = list.firstIndex(where: { $0.id == current }), old >= index { return true }
        let object: [String: Any] = ["upTo": upTo, "ts": FloatMobileProtocol.timestamp(now())]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return false }
        return writeAtomically(data, to: ackFile)
    }

    func currentAck() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return readAck()
    }

    /// True when the read marker is at or past `id`.
    func isAcked(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let marker = readAck() else { return false }
        let list = Self.merge(readLines().map(\.row))
        guard let row = list.firstIndex(where: { $0.id == id }) else { return false }
        guard let acked = list.firstIndex(where: { $0.id == marker }) else { return false }
        return acked >= row
    }

    private func readAck() -> String? {
        guard let data = Self.readPrivate(ackFile),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return object["upTo"] as? String
    }

    // MARK: Trim

    /// Keeps rows of the last 30 days, newest `maxRows`, by an atomic rewrite (temp file + rename). False on failure.
    @discardableResult
    func trim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return rewrite(Self.merge(readLines().map(\.row)), stamp: now())
    }

    /// Caller holds the lock. Rewrites once the file carries far more lines than rows to keep, or old rows.
    private func trimIfLarge(lineCount: Int, rows: [Row], stamp: Date) {
        let tooMany = lineCount > rowLimit + rowLimit / 2
        let tooOld = rows.first?.date.map { stamp.timeIntervalSince($0) > Self.maxAge + 24 * 3600 } ?? false
        guard tooMany || tooOld else { return }
        _ = rewrite(Self.merge(readLines().map(\.row)), stamp: stamp)
    }

    /// Caller holds the lock.
    private func rewrite(_ rows: [Row], stamp: Date) -> Bool {
        let kept = rows.filter { row in row.date.map { stamp.timeIntervalSince($0) <= Self.maxAge } ?? false }.suffix(rowLimit)
        var data = Data()
        for row in kept {
            guard let line = try? JSONSerialization.data(withJSONObject: row.json(), options: [.sortedKeys, .withoutEscapingSlashes])
            else { return false }
            data.append(line)
            data.append(0x0A)
        }
        return writeAtomically(data, to: file)
    }

    // MARK: Files

    private struct Line {
        let row: Row
        let end: UInt64
    }

    /// Last copy per id, in the order each id first appeared.
    private static func merge(_ rows: [Row]) -> [Row] {
        var order: [String] = []
        var latest: [String: Row] = [:]
        for row in rows {
            if latest[row.id] == nil { order.append(row.id) }
            latest[row.id] = row
        }
        return order.compactMap { latest[$0] }
    }

    private func readLines() -> [Line] { linesAfter(0).lines }

    /// Complete lines after byte `cursor`. A cursor past the end (the file was rewritten) starts over; one inside a
    /// line skips to the next line.
    private func linesAfter(_ cursor: UInt64) -> (lines: [Line], start: UInt64) {
        guard let data = Self.readPrivate(file, limit: 64 * 1024 * 1024) else { return ([], 0) }
        var start = Int(clamping: cursor)
        if start > data.count { start = 0 }
        if start > 0, data[data.startIndex + start - 1] != 0x0A {
            guard let newline = data[(data.startIndex + start)...].firstIndex(of: 0x0A) else { return ([], UInt64(start)) }
            start = newline - data.startIndex + 1
        }
        var lines: [Line] = []
        var position = data.startIndex + start
        while position < data.endIndex, let newline = data[position...].firstIndex(of: 0x0A) {
            let slice = data[position..<newline]
            position = newline + 1
            guard let object = (try? JSONSerialization.jsonObject(with: slice)) as? [String: Any], let row = Row(object) else { continue }
            lines.append(Line(row: row, end: UInt64(position - data.startIndex)))
        }
        return (lines, UInt64(start))
    }

    private func ensureDirectory() -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return false }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return false }
        if info.st_mode & 0o777 != 0o700 { chmod(directory.path, 0o700) }
        return true
    }

    /// One JSON line with a single O_APPEND write, synced. Never follows a link.
    private func append(_ row: Row) -> Bool {
        guard ensureDirectory(),
              var data = try? JSONSerialization.data(withJSONObject: row.json(), options: [.sortedKeys, .withoutEscapingSlashes])
        else { return false }
        data.append(0x0A)
        let fd = open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { return false }
        if info.st_mode & 0o777 != 0o600 { fchmod(fd, 0o600) }
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard written == data.count else { return false }
        fsync(fd)
        return true
    }

    /// Temp file (0600, exclusive) in the same folder, synced, then renamed over `url`.
    private func writeAtomically(_ data: Data, to url: URL) -> Bool {
        guard ensureDirectory() else { return false }
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).new-\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        let written = data.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return 0 }
            return Darwin.write(fd, base, buffer.count)
        }
        fsync(fd)
        close(fd)
        guard written == data.count, rename(temp.path, url.path) == 0 else {
            unlink(temp.path)
            return false
        }
        return true
    }

    /// Owner's own regular file only (no links, no group/other bits).
    private static func readPrivate(_ url: URL, limit: Int = 64 * 1024) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, info.st_size <= limit else { return nil }
        return (try? handle.readToEnd()) ?? Data()
    }

    // MARK: Text

    private static let ansi = try! NSRegularExpression(pattern: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]")

    /// ANSI sequences and control characters out. `keepLines` keeps line breaks and tabs (bodies); titles get spaces.
    static func clean(_ text: String, keepLines: Bool) -> String {
        let plain = ansi.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        var scalars = String.UnicodeScalarView()
        for scalar in plain.unicodeScalars {
            switch scalar {
            case "\n", "\t":
                scalars.append(keepLines ? scalar : " ")
            case "\r":
                if !keepLines { scalars.append(" ") }
            default:
                let category = scalar.properties.generalCategory
                // Format characters (bidi overrides, invisible marks) go too; the emoji joiner stays.
                if category == .control || (category == .format && scalar != "\u{200D}")
                    || category == .lineSeparator || category == .paragraphSeparator {
                    continue
                }
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    /// The alerts' own older patterns, kept on top of the rooms' set: broader than it on purpose (any dotted run of
    /// four 1-3 digit groups, e.g. `1.2.3.400` or a part of `1.2.3.4.5`), so nothing they masked before leaks now.
    private static let ipv4 = try! NSRegularExpression(pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#)
    private static let email = try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)

    /// FloatRedact (keys, tokens, cards), then the rooms' internal-address set (IP addresses, emails, private host
    /// names, local URLs, home paths), then the alerts' older IP and email patterns: the union of both sets, masked,
    /// never refused. The stored mask stays FloatRedact's.
    static func mask(_ text: String) -> String {
        let internalMasked = FloatMobileText.redactInternal(FloatRedact.redact(text), mask: FloatRedact.mask)
        return [ipv4, email].reduce(internalMasked) { current, regex in
            regex.stringByReplacingMatches(in: current, range: NSRange(current.startIndex..., in: current),
                                           withTemplate: NSRegularExpression.escapedTemplate(for: FloatRedact.mask))
        }
    }
}
