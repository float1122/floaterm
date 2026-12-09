import CryptoKit
import Foundation
import OSLog

// Auto lists: named tables Floaterm keeps fresh so sessions read them (list_get) instead of looking the same
// things up by hand. One list = one file `~/.config/floaterm/lists/<name>.json` (folder 700, files 600):
//   {"name","generatedAt","source":"builtin|collector:<file>","ttlSec","rows":[{...}],"truncated"}
// Rows are flat (string, number, boolean). A list is a snapshot of collected facts; nobody edits it.
// Built-in lists come from data Floaterm already has (panes, accounts, jobs, todos); collector lists come from
// executables in `~/.config/floaterm/lists.d/` (FloatCollectorRunner rules), one file per list name.

struct FloatListProblem: Error, Equatable {
    /// Short reason, safe for logs and tool answers (never row content).
    let code: String
    init(_ code: String) { self.code = code }
}

enum FloatListRules {
    static let maxRows = 500
    static let maxRowBytes = 2 * 1024
    static let maxFileBytes = 256 * 1024
    static let maxFields = 64
    static let maxKeyLength = 64
    static let defaultTTL = 300
    static let minTTL = 30
    static let maxTTL = 7 * 24 * 3600
    static let builtIn = ["accounts", "jobs", "panes", "todos"]
    /// Built-ins only the controller pane may read or refresh (like panes_list and accounts_rank).
    static let controllerOnly: Set<String> = ["accounts", "panes"]
    /// Names a collector may not take: the built-ins and the define queue folder.
    static let reserved = Set(builtIn + ["pending"])
    /// Field names dropped from every row (case-insensitive substring).
    static let secretFieldWords = ["token", "secret", "password", "key", "cookie"]

    /// `[a-z0-9-]{1,32}`.
    static func isValidName(_ name: String) -> Bool {
        (1...32).contains(name.count) && name.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
    }

    static func clampTTL(_ value: Int?) -> Int {
        guard let value else { return defaultTTL }
        return min(max(value, minTTL), maxTTL)
    }

    static func isSecretField(_ key: String) -> Bool {
        let lower = key.lowercased()
        return secretFieldWords.contains { lower.contains($0) }
    }

    /// One masked line: secret-registry scrub, then FloatRedact, control characters to spaces.
    static func masked(_ text: String, scrub: (String) -> String) -> String {
        let redacted = FloatRedact.redact(scrub(text))
        return String(String.UnicodeScalarView(redacted.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        }))
    }

    /// A flat, masked row, or nil when the row must be dropped (not an object, nested values, a key that
    /// looks like a secret, or a value that still looks like one after masking). Secret-named fields and
    /// nulls are left out.
    static func cleanRow(_ raw: Any, scrub: (String) -> String) -> [String: Any]? {
        guard let object = raw as? [String: Any], object.count <= maxFields else { return nil }
        var row: [String: Any] = [:]
        for (key, value) in object {
            guard !key.isEmpty, key.count <= maxKeyLength else { return nil }
            if isSecretField(key) || value is NSNull { continue }
            guard masked(key, scrub: scrub) == key else { continue }
            if let text = value as? String {
                let clean = masked(text, scrub: scrub)
                guard FloatSecretDetector.rule(clean) == nil else { return nil }
                row[key] = clean
            } else if let number = value as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() {
                    row[key] = number.boolValue
                } else {
                    guard number.doubleValue.isFinite else { return nil }
                    row[key] = number
                }
            } else {
                return nil
            }
        }
        return row
    }

    static func encodedSize(_ object: Any) -> Int? {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))?.count
    }

    struct Built {
        var rows: [[String: Any]]
        var truncated: Bool
        var dropped: Int
    }

    /// Masked rows within the row-count and row-size caps. `truncated` when anything was cut.
    static func build(_ raw: [Any], scrub: (String) -> String) -> Built {
        var rows: [[String: Any]] = []
        var dropped = 0
        var truncated = raw.count > maxRows
        for item in raw.prefix(maxRows) {
            guard let row = cleanRow(item, scrub: scrub) else { dropped += 1; continue }
            guard let size = encodedSize(row), size <= maxRowBytes else {
                dropped += 1
                truncated = true
                continue
            }
            rows.append(row)
        }
        return Built(rows: rows, truncated: truncated, dropped: dropped)
    }

    /// A collector's standard output: one JSON object `{"rows":[...], "name"?, "ttlSec"?}`.
    static func parseCollector(_ data: Data, name: String) -> Result<(rows: [Any], ttlSec: Int?), FloatListProblem> {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(.init("not_json"))
        }
        guard Set(object.keys).isSubset(of: ["name", "ttlSec", "rows"]) else { return .failure(.init("schema")) }
        if let given = object["name"] {
            guard let text = given as? String, text == name else { return .failure(.init("name_mismatch")) }
        }
        var ttl: Int?
        if let raw = object["ttlSec"] {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return .failure(.init("schema")) }
            ttl = number.intValue
        }
        guard let rows = object["rows"] as? [Any] else { return .failure(.init("missing_rows")) }
        return .success((rows, ttl))
    }
}

/// One stored list.
struct FloatList {
    var name: String
    var generatedAt: Date
    var source: String
    var ttlSec: Int
    var rows: [[String: Any]]
    var truncated: Bool

    /// Older than twice its TTL: shown, never deleted; the session decides.
    func isStale(now: Date) -> Bool { now.timeIntervalSince(generatedAt) > TimeInterval(2 * ttlSec) }

    func fileObject() -> [String: Any] {
        ["name": name, "generatedAt": FloatMobileProtocol.timestamp(generatedAt), "source": source,
         "ttlSec": ttlSec, "rows": rows, "truncated": truncated]
    }

    /// lists_all: everything but the rows.
    func summary(now: Date) -> [String: Any] {
        ["name": name, "generatedAt": FloatMobileProtocol.timestamp(generatedAt), "source": source, "ttlSec": ttlSec,
         "stale": isStale(now: now), "rows": rows.count, "truncated": truncated]
    }

    /// list_get: the first `limit` rows.
    func page(now: Date, limit: Int) -> [String: Any] {
        ["name": name, "generatedAt": FloatMobileProtocol.timestamp(generatedAt), "source": source, "ttlSec": ttlSec,
         "stale": isStale(now: now), "truncated": truncated, "total": rows.count, "rows": Array(rows.prefix(limit))]
    }
}

/// The lists folder. Writes go to a temp file in the same folder and are renamed into place, so a reader
/// sees either the old whole file or the new whole file.
final class FloatListStore {
    static var defaultDirectory: URL { FloatPeerPaths.configDirectory.appendingPathComponent("lists", isDirectory: true) }

    let directory: URL
    let scrub: (String) -> String
    private let lock = NSLock()

    init(directory: URL = defaultDirectory, scrub: @escaping (String) -> String = FloatPracticeStore.liveScrub) {
        self.directory = directory
        self.scrub = scrub
    }

    func file(_ name: String) -> URL { directory.appendingPathComponent(name + ".json") }

    /// Masks, caps and stores. Fails only on a bad name or a write error; the old file stays then.
    func write(name: String, rows raw: [Any], source: String, ttlSec: Int, now: Date) -> Result<FloatList, FloatListProblem> {
        guard FloatListRules.isValidName(name) else { return .failure(.init("bad_name")) }
        let built = FloatListRules.build(raw, scrub: scrub)
        var list = FloatList(name: name, generatedAt: now, source: source, ttlSec: FloatListRules.clampTTL(ttlSec),
                             rows: built.rows, truncated: built.truncated)
        guard var data = encode(list) else { return .failure(.init("encode")) }
        if data.count > FloatListRules.maxFileBytes {
            list.truncated = true
            // Keep the longest prefix of rows that fits, then confirm with a real encode.
            let overhead = (encode(FloatList(name: name, generatedAt: now, source: source, ttlSec: list.ttlSec, rows: [], truncated: true))?.count ?? 256) + 64
            var budget = FloatListRules.maxFileBytes - overhead
            var keep = 0
            for row in list.rows {
                let size = (FloatListRules.encodedSize(row) ?? FloatListRules.maxRowBytes) + 1
                guard size <= budget else { break }
                budget -= size
                keep += 1
            }
            list.rows = Array(list.rows.prefix(keep))
            while let encoded = encode(list), encoded.count > FloatListRules.maxFileBytes, !list.rows.isEmpty {
                list.rows.removeLast()
            }
            guard let encoded = encode(list) else { return .failure(.init("encode")) }
            data = encoded
        }
        lock.lock(); defer { lock.unlock() }
        guard writeAtomically(data, to: file(name)) else { return .failure(.init("write")) }
        return .success(list)
    }

    private func encode(_ list: FloatList) -> Data? {
        try? JSONSerialization.data(withJSONObject: list.fileObject(), options: [.sortedKeys])
    }

    private func writeAtomically(_ data: Data, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return false
        }
        chmod(directory.path, 0o700)
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        fchmod(fd, 0o600)
        close(fd)
        guard written == data.count, rename(temp.path, url.path) == 0 else {
            unlink(temp.path)
            return false
        }
        return true
    }

    /// The stored list, nil when missing or not a valid list file.
    func read(_ name: String) -> FloatList? {
        guard FloatListRules.isValidName(name),
              let data = try? Data(contentsOf: file(name)), data.count <= FloatListRules.maxFileBytes + 4096,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["name"] as? String == name,
              let stamp = object["generatedAt"] as? String, let generatedAt = FloatAvatarStore.date(stamp),
              let source = object["source"] as? String,
              let ttl = (object["ttlSec"] as? NSNumber)?.intValue,
              let rows = object["rows"] as? [[String: Any]],
              let truncated = object["truncated"] as? Bool else { return nil }
        return FloatList(name: name, generatedAt: generatedAt, source: source, ttlSec: ttl, rows: rows, truncated: truncated)
    }

    /// Every valid stored list, by name.
    func all() -> [FloatList] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted().compactMap(read)
    }
}

/// Rebuilds lists when their TTL has passed (built-ins directly, collectors by running them), at most one run
/// per list at a time; manual refreshes (list_refresh) at most once per 30 seconds per list.
final class FloatListRefresher {
    struct Limits {
        var timeout: TimeInterval = 20
        var maxOutput = 512 * 1024
    }

    enum Outcome: Equatable {
        case refreshed(rows: Int)
        case alreadyRunning
        case rateLimited(retryAfter: Int)
        case failed(String)
        case unknown
    }

    static let manualInterval: TimeInterval = 30
    static var defaultFolder: URL { FloatPeerPaths.configDirectory.appendingPathComponent("lists.d", isDirectory: true) }
    private static let logger = Logger(subsystem: "do.float.term", category: "lists")

    let store: FloatListStore
    let folder: URL
    let limits: Limits
    let builtIn: (String) -> [[String: Any]]?
    let now: () -> Date
    let uid: uid_t
    private let lock = NSLock()
    private var running: Set<String> = []
    private var lastManual: [String: Date] = [:]
    private var lastAttempt: [String: Date] = [:]

    init(store: FloatListStore, folder: URL = defaultFolder, limits: Limits = Limits(),
         builtIn: @escaping (String) -> [[String: Any]]?, now: @escaping () -> Date = { Date() }, uid: uid_t = getuid()) {
        self.store = store
        self.folder = folder
        self.limits = limits
        self.builtIn = builtIn
        self.now = now
        self.uid = uid
    }

    /// Collector list names: entries of lists.d with a valid, non-reserved name (`<name>.conf` and the
    /// pending folder are not lists).
    func collectorNames() -> [String] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return entries.filter { FloatListRules.isValidName($0) && !FloatListRules.reserved.contains($0) }.sorted()
    }

    func names() -> [String] { FloatListRules.builtIn + collectorNames() }

    /// A collector's TTL: `lists.d/<name>.conf` (`ttlSec=<n>`), else the TTL its last output gave, else the default.
    func ttl(for name: String) -> Int {
        if !FloatListRules.builtIn.contains(name), let conf = confTTL(name) { return FloatListRules.clampTTL(conf) }
        return store.read(name)?.ttlSec ?? FloatListRules.defaultTTL
    }

    private func confTTL(_ name: String) -> Int? {
        let url = folder.appendingPathComponent(name + ".conf")
        guard let data = try? Data(contentsOf: url), data.count <= 4096 else { return nil }
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == "ttlSec", let value = Int(parts[1]) { return value }
        }
        return nil
    }

    /// Lists whose file is missing or older than its TTL, and not tried within the TTL.
    func dueNames() -> [String] {
        let time = now()
        lock.lock()
        let attempts = lastAttempt
        lock.unlock()
        return names().filter { name in
            let ttl = TimeInterval(ttl(for: name))
            if let tried = attempts[name], time.timeIntervalSince(tried) < ttl { return false }
            guard let list = store.read(name) else { return true }
            return time.timeIntervalSince(list.generatedAt) >= ttl
        }
    }

    @discardableResult
    func tick() -> [String: Outcome] {
        var outcomes: [String: Outcome] = [:]
        for name in dueNames() { outcomes[name] = refresh(name, manual: false) }
        return outcomes
    }

    /// Rebuilds one list now. Blocks while a collector runs (never call on the main thread for collectors).
    func refresh(_ name: String, manual: Bool) -> Outcome {
        let isBuiltIn = FloatListRules.builtIn.contains(name)
        guard isBuiltIn || collectorNames().contains(name) else { return .unknown }
        let time = now()
        lock.lock()
        if running.contains(name) {
            lock.unlock()
            return .alreadyRunning
        }
        if manual, let last = lastManual[name] {
            let left = Self.manualInterval - time.timeIntervalSince(last)
            if left > 0 {
                lock.unlock()
                return .rateLimited(retryAfter: Int(left.rounded(.up)))
            }
        }
        running.insert(name)
        if manual { lastManual[name] = time }
        lastAttempt[name] = time
        lock.unlock()
        defer {
            lock.lock()
            running.remove(name)
            lock.unlock()
        }

        let outcome: Outcome
        if isBuiltIn {
            guard let rows = builtIn(name) else { return .unknown }
            outcome = save(name, rows: rows, source: "builtin", ttl: FloatListRules.defaultTTL)
        } else {
            outcome = runCollector(name)
        }
        if case .failed(let code) = outcome {
            Self.logger.notice("list refresh failed name=\(name, privacy: .public) reason=\(code, privacy: .public)")
        }
        return outcome
    }

    private func runCollector(_ name: String) -> Outcome {
        guard FloatCollectorRunner.folderIsPrivate(folder, uid: uid) else { return .failed("folder_not_private") }
        let executable: URL
        switch FloatCollectorRunner.runnable(folder.appendingPathComponent(name), uid: uid) {
        case .failure: return .failed("refused")
        case .success(let url): executable = url
        }
        guard let output = FloatCollectorRunner.run(executable, in: folder, timeout: limits.timeout, maxOutput: limits.maxOutput) else {
            return .failed("run_failed")
        }
        switch FloatListRules.parseCollector(output, name: name) {
        case .failure(let problem):
            return .failed(problem.code)
        case .success(let parsed):
            let ttl = FloatListRules.clampTTL(confTTL(name) ?? parsed.ttlSec)
            return save(name, rows: parsed.rows, source: "collector:\(name)", ttl: ttl)
        }
    }

    private func save(_ name: String, rows: [Any], source: String, ttl: Int) -> Outcome {
        switch store.write(name: name, rows: rows, source: source, ttlSec: ttl, now: now()) {
        case .failure(let problem): return .failed(problem.code)
        case .success(let list):
            if list.truncated {
                Self.logger.notice("list truncated name=\(name, privacy: .public) rows=\(list.rows.count, privacy: .public)")
            }
            return .refreshed(rows: list.rows.count)
        }
    }
}

/// list_define / list_approve: a session only queues a request (`lists.d/pending/<name>.json`); the controller
/// approves it, and only then is it installed as an executable (a list definition runs a command on this Mac).
enum FloatListDefine {
    /// One request's command, in UTF-8 bytes.
    static let maxCommandBytes = 4096
    static let maxPending = 50
    static let maxPendingPerRequester = 10
    private static let queueLock = NSLock()

    static func pendingFolder(_ folder: URL) -> URL { folder.appendingPathComponent("pending", isDirectory: true) }

    /// Why a command cannot be queued or installed, or nil. The controller is shown the command exactly as
    /// stored, so nothing may hide text from it (control or format characters other than newline and tab) and
    /// nothing may need masking: collectors read secrets from files at run time.
    static func problem(in command: String, scrub: (String) -> String) -> FloatListProblem? {
        guard !command.isEmpty, command.utf8.count <= maxCommandBytes else { return .init("bad_command") }
        let hidden = CharacterSet.controlCharacters.union(.newlines).union(.illegalCharacters)
        guard !command.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && hidden.contains($0) }) else {
            return .init("bad_command")
        }
        guard FloatSecretDetector.rule(command) == nil, FloatRedact.redact(command) == command, scrub(command) == command else {
            return .init("secret_in_command")
        }
        return nil
    }

    static func request(name: String, command: String, ttlSec: Int?, requestedBy: String, folder: URL,
                        scrub: (String) -> String = FloatPracticeStore.liveScrub, now: Date) -> Result<URL, FloatListProblem> {
        guard FloatListRules.isValidName(name) else { return .failure(.init("bad_name")) }
        guard !FloatListRules.reserved.contains(name) else { return .failure(.init("reserved_name")) }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = problem(in: trimmed, scrub: scrub) { return .failure(problem) }
        guard !FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) else {
            return .failure(.init("already_installed"))
        }
        let by = String(requestedBy.prefix(64))
        queueLock.lock()
        defer { queueLock.unlock() }
        let queued = queuedRequests(folder: folder)
        guard queued.count < maxPending,
              queued.filter({ $0["requestedBy"] as? String == by }).count < maxPendingPerRequester else {
            return .failure(.init("pending_full"))
        }
        let pending = pendingFolder(folder)
        do {
            try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return .failure(.init("write"))
        }
        chmod(pending.path, 0o700)
        let object: [String: Any] = ["name": name, "command": trimmed, "ttlSec": FloatListRules.clampTTL(ttlSec),
                                     "requestedBy": by, "requestedAt": FloatMobileProtocol.timestamp(now)]
        let url = pending.appendingPathComponent(name + ".json")
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return .failure(.init("write"))
        }
        return createOnce(data, at: url)
    }

    /// Writes a whole temp file, then hard-links it to `url`: link(2) fails if `url` exists, so a pending
    /// request is never replaced, and a reader never sees half a file.
    private static func createOnce(_ data: Data, at url: URL) -> Result<URL, FloatListProblem> {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .failure(.init("write")) }
        defer { unlink(temp.path) }
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        fchmod(fd, 0o600)
        close(fd)
        guard written == data.count else { return .failure(.init("write")) }
        guard link(temp.path, url.path) == 0 else { return .failure(.init(errno == EEXIST ? "already_pending" : "write")) }
        return .success(url)
    }

    /// Hex SHA-256 of the command's UTF-8: what the controller reviewed and passes back to list_approve.
    static func hash(_ command: String) -> String {
        SHA256.hash(data: Data(command.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func queuedRequests(folder: URL) -> [[String: Any]] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: pendingFolder(folder).path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted().compactMap { load(String($0.dropLast(5)), folder: folder) }
    }

    /// Queued requests, by name, for the controller: the command exactly as stored and its sha256, which
    /// list_approve must be given back. A file that would now need masking (edited on disk) shows no command,
    /// only the reason, and cannot be approved.
    static func pending(folder: URL, scrub: (String) -> String) -> [[String: Any]] {
        queuedRequests(folder: folder).compactMap { request in
            guard let command = request["command"] as? String else { return nil }
            var entry: [String: Any] = ["name": request["name"] ?? ""]
            if let problem = problem(in: command, scrub: scrub) {
                entry["refused"] = problem.code
            } else {
                entry["command"] = command
                entry["sha256"] = hash(command)
            }
            for key in ["ttlSec", "requestedBy", "requestedAt"] { entry[key] = request[key] }
            return entry
        }
    }

    private static func load(_ name: String, folder: URL) -> [String: Any]? {
        guard FloatListRules.isValidName(name),
              let data = try? Data(contentsOf: pendingFolder(folder).appendingPathComponent(name + ".json")), data.count <= 64 * 1024,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["name"] as? String == name, object["command"] is String else { return nil }
        return object
    }

    /// Installs a queued request as `lists.d/<name>` (mode 700) plus `<name>.conf` with its TTL.
    /// `sha256` is the hash from the pending listing; the command is read once and installed only if its hash
    /// still matches, so a request swapped after review is refused.
    static func approve(name: String, sha256: String?, folder: URL, scrub: (String) -> String = FloatPracticeStore.liveScrub,
                        uid: uid_t = getuid()) -> Result<URL, FloatListProblem> {
        guard let request = load(name, folder: folder), let command = request["command"] as? String else {
            return .failure(.init("no_request"))
        }
        if let problem = problem(in: command, scrub: scrub) { return .failure(problem) }
        guard let reviewed = sha256?.lowercased(), !reviewed.isEmpty else { return .failure(.init("missing_sha256")) }
        guard hash(command) == reviewed else { return .failure(.init("sha256_mismatch")) }
        guard FloatCollectorRunner.folderIsPrivate(folder, uid: uid) else { return .failure(.init("folder_not_private")) }
        let target = folder.appendingPathComponent(name)
        var info = stat()
        guard lstat(target.path, &info) != 0 else { return .failure(.init("already_installed")) }
        let ttl = FloatListRules.clampTTL((request["ttlSec"] as? NSNumber)?.intValue)
        let by = (request["requestedBy"] as? String ?? "").filter { $0.isLetter || $0.isNumber || "-_.".contains($0) }
        let script = "#!/bin/sh\n# Installed by list_approve (requested by \(by)). Prints one JSON list on standard output.\n\(command)\n"
        let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o700)
        guard fd >= 0 else { return .failure(.init("write")) }
        let data = Data(script.utf8)
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        fchmod(fd, 0o700)
        close(fd)
        guard written == data.count else {
            unlink(target.path)
            return .failure(.init("write"))
        }
        try? FloatPeerFiles.writePrivate(Data("ttlSec=\(ttl)\n".utf8), to: folder.appendingPathComponent(name + ".conf"))
        unlink(pendingFolder(folder).appendingPathComponent(name + ".json").path)
        return .success(target)
    }

    static func reject(name: String, folder: URL) -> Result<Void, FloatListProblem> {
        guard load(name, folder: folder) != nil else { return .failure(.init("no_request")) }
        unlink(pendingFolder(folder).appendingPathComponent(name + ".json").path)
        return .success(())
    }
}

/// Rows of the built-in lists: only the fields named here, from the sources the controller tools use.
enum FloatListBuiltIns {
    static let paneFields = ["paneID", "role", "title", "windowTitle", "isController", "sessionName", "cwd", "profileID",
                             "profileName", "state", "subagents", "busy", "claude_running", "crashed", "authFailing"]
    static let accountFields = ["profileID", "name", "remaining5h", "remaining7d", "resetsAt", "source", "authFailing"]
    static let jobFields = ["kind", "paneID", "role", "count", "id", "target", "text", "nextAt", "everyMinutes"]
    static let todoFields = ["id", "title", "status", "assignee", "updatedAt"]

    static func pick(_ rows: [[String: Any]], _ fields: [String]) -> [[String: Any]] {
        rows.map { row in row.filter { fields.contains($0.key) && !($0.value is NSNull) } }
    }

    static func panes(_ rows: [[String: Any]]) -> [[String: Any]] { pick(rows, paneFields) }
    static func accounts(_ rows: [[String: Any]]) -> [[String: Any]] { pick(rows, accountFields) }
    static func todos(_ rows: [[String: Any]]) -> [[String: Any]] { pick(rows, todoFields) }

    /// Running subagents per pane, then the schedules.
    static func jobs(panes: [[String: Any]], schedules: [[String: Any]]) -> [[String: Any]] {
        let subagents: [[String: Any]] = panes.compactMap { pane in
            guard let count = (pane["subagents"] as? NSNumber)?.intValue, count > 0 else { return nil }
            return ["kind": "subagents", "paneID": pane["paneID"] ?? NSNull(), "role": pane["role"] ?? NSNull(), "count": count]
        }
        return pick(subagents + schedules.map { $0.merging(["kind": "schedule"]) { $1 } }, jobFields)
    }

    // MARK: Live sources (main thread)

    static func live(_ name: String) -> [[String: Any]]? {
        let work = { () -> [[String: Any]]? in
            switch name {
            case "panes": return panes(FloatControllerTools.panesList())
            case "accounts": return accounts(accountRows())
            case "jobs": return jobs(panes: FloatControllerTools.panesList(), schedules: scheduleRows())
            case "todos": return todos(todoRows())
            default: return nil
            }
        }
        return Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
    }

    private static func accountRows(now: Date = Date()) -> [[String: Any]] {
        let store = FloatProfileStore.shared
        return store.all.map { profile in
            var row = FloatEvents.quotaFields(store.quota(for: profile, now: now), now: now)
            row["profileID"] = profile.id
            row["name"] = profile.name
            row["authFailing"] = FloatAuthHealthStore.shared.isFailing(profileID: profile.id)
            return row
        }
    }

    private static func scheduleRows() -> [[String: Any]] {
        FloatScheduleStore.shared.entries.map { entry in
            ["id": entry.id, "target": entry.target, "text": entry.text, "nextAt": FloatMobileProtocol.timestamp(entry.nextAt),
             "everyMinutes": entry.everyMinutes.map { $0 as Any } ?? NSNull()]
        }
    }

    private static func todoRows() -> [[String: Any]] {
        FloatTodoStore.shared.todos.map { todo in
            // An app's or peer's title is marked untrusted, as in todo_list (review MED-2).
            ["id": todo.id, "title": todoTitle(todo), "status": todo.status.rawValue,
             "assignee": todo.assignee?.stored ?? NSNull(), "updatedAt": FloatMobileProtocol.timestamp(todo.updatedAt)]
        }
    }

    static func todoTitle(_ todo: FloatTodo) -> String {
        todo.createdBy.isUntrusted ? FloatPeerWrap.listedTitle(todo.title, source: todo.source) : todo.title
    }
}

/// The live refresher and its 30-second clock.
enum FloatListsLive {
    static let shared = FloatListRefresher(store: FloatListStore(), builtIn: FloatListBuiltIns.live)
    static let tickInterval: TimeInterval = TimeInterval(FloatListRules.minTTL)
    private static var timer: Timer?
    private static var ticking = false

    /// Main thread. First pass shortly after launch, then every `tickInterval` (each list follows its own TTL).
    static func start() {
        guard timer == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { tick() }
        timer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { _ in tick() }
    }

    private static func tick() {
        guard !ticking else { return }
        ticking = true
        DispatchQueue.global(qos: .utility).async {
            shared.tick()
            DispatchQueue.main.async { ticking = false }
        }
    }
}
