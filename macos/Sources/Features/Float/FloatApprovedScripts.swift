import CryptoKit
import Darwin
import Foundation
import Security

/// Where approve_script / run_approved_script look and keep their state. Tests pass temp folders and a clock.
struct FloatApprovedScriptConfig {
    /// Scripts must live below this folder (absolute, no symlink in it).
    var allowedDirectory: String
    /// Private state: approvals.json, snapshots/<nonce>.sh (0400), run-log.jsonl.
    var stateDirectory: URL
    /// Seconds before the script's process group is killed.
    var timeout: TimeInterval
    /// Bytes kept from each of stdout and stderr.
    var outputCap: Int = 64 * 1024
    var gitPath: String = "/usr/bin/git"
    /// Tests only: the shell to start instead of /bin/sh or /bin/bash.
    var shellOverride: String?
    /// Where the allow-listed variables are copied from (the app's environment; tests pass their own).
    var sourceEnvironment: [String: String] = ProcessInfo.processInfo.environment
    /// Masks secrets FloaTerm filled (the secret registry); FloatRedact patterns are applied on top.
    var scrub: (String) -> String = { $0 }
    var now: () -> Date = Date.init
    /// (dedupe key, one-line notice) after a run. No argument values, no script text.
    var notify: (String, String) -> Void = { _, _ in }
}

struct FloatApprovedScriptApproval: Equatable {
    let sha256: String
    let nonce: String
    let expiresAt: Date
}

struct FloatApprovedScriptRun: Equatable {
    /// nil when the run timed out and was killed.
    let exitCode: Int32?
    let timedOut: Bool
    let stdout: String
    let stderr: String
    let stdoutTruncated: Bool
    let stderrTruncated: Bool
}

struct FloatApprovedScriptError: Error, Equatable {
    let message: String
}

/// The controller approves a reviewed script once (path + sha256 + args pinned, bytes snapshotted read-only) and
/// then runs exactly those bytes itself, once. Every check fails closed.
enum FloatApprovedScripts {
    static let maxScriptBytes = 256 * 1024
    static let maxArgs = 64
    static let maxArgBytes = 4096
    static let ttl: TimeInterval = 24 * 3600
    /// Live (unexpired) approvals kept at once.
    static let maxEntries = 200
    static let clockSkew: TimeInterval = 60
    static let gitTimeout: TimeInterval = 10

    private static let lock = NSLock()
    private static let shaPattern = #"\A[0-9a-f]{64}\z"#
    private static let noncePattern = #"\A[0-9a-f]{32}\z"#
    private static let bashShebang = #"\A#![ \t]*(/usr/bin/env[ \t]+bash|/bin/bash|/usr/bin/bash)[ \t]*(\n|\z)"#

    struct Entry: Codable, Equatable {
        let path: String
        let sha256: String
        let args: [String]
        let at: Double
        let nonce: String
        var usedAt: Double?
    }

    // MARK: approve

    static func approve(path: String, sha256: String, args: [String], config: FloatApprovedScriptConfig)
        -> Result<FloatApprovedScriptApproval, FloatApprovedScriptError> {
        do {
            try checkArgs(args)
            guard matches(sha256, shaPattern) else { throw refuse("sha256 은 소문자 16진수 64자리여야 해") }
            let data = try readScript(path: path, allowedDirectory: config.allowedDirectory)
            guard hex(data) == sha256 else { throw refuse("파일 내용이 sha256 과 달라") }
            _ = try scriptText(data)
            try checkCommitted(path: path, data: data, git: config.gitPath, source: config.sourceEnvironment)

            lock.lock()
            defer { lock.unlock() }
            let now = config.now()
            let snapshots = try privateDirectory(config.stateDirectory.appendingPathComponent("snapshots", isDirectory: true),
                                                 parent: config.stateDirectory)
            var entries = try prune(loadEntries(config.stateDirectory), now: now, snapshots: snapshots)
            guard entries.count < maxEntries else { throw refuse("승인 대기 항목이 너무 많아 (\(maxEntries)개)") }
            let nonce = try randomNonce()
            try writeSnapshot(data, nonce: nonce, in: snapshots)
            guard hex(try readSnapshot(nonce: nonce, in: snapshots)) == sha256 else {
                throw refuse("스냅샷이 sha256 과 달라")
            }
            entries.append(Entry(path: path, sha256: sha256, args: args, at: now.timeIntervalSince1970, nonce: nonce))
            try saveEntries(entries, in: config.stateDirectory)
            let name = noticeName((path as NSString).lastPathComponent)
            config.notify("approve|" + nonce, "[FloaTerm] 컨트롤러가 스크립트를 승인했어: \(name) (sha \(sha256.prefix(12)))")
            return .success(.init(sha256: sha256, nonce: nonce, expiresAt: now.addingTimeInterval(ttl)))
        } catch let error as FloatApprovedScriptError {
            return .failure(error)
        } catch {
            return .failure(refuse("승인 처리 중 오류: \(error.localizedDescription)"))
        }
    }

    // MARK: run

    static func run(path: String, sha256: String, nonce: String, args: [String], config: FloatApprovedScriptConfig)
        -> Result<FloatApprovedScriptRun, FloatApprovedScriptError> {
        do {
            try checkArgs(args)
            guard matches(sha256, shaPattern), matches(nonce, noncePattern) else {
                throw refuse("sha256 은 16진수 64자리, nonce 는 16진수 32자리여야 해")
            }
            guard isNormalisedAbsolute(path) else { throw refuse("path 는 정규화된 절대 경로여야 해") }

            // Use the approval up before anything runs: a failure below never leaves it reusable.
            let snapshots: URL
            do {
                lock.lock()
                defer { lock.unlock() }
                let now = config.now()
                snapshots = try privateDirectory(config.stateDirectory.appendingPathComponent("snapshots", isDirectory: true),
                                                 parent: config.stateDirectory)
                var entries = try prune(loadEntries(config.stateDirectory), now: now, snapshots: snapshots)
                guard let index = entries.firstIndex(where: { $0.nonce == nonce }),
                      entries[index].path == path, entries[index].sha256 == sha256, entries[index].args == args,
                      entries[index].usedAt == nil else {
                    throw refuse("맞는 승인이 없어 (path·sha256·nonce·args 가 다르거나, 이미 썼거나, 만료됐어)")
                }
                entries[index].usedAt = now.timeIntervalSince1970
                try saveEntries(entries, in: config.stateDirectory)
            }

            let data = try readSnapshot(nonce: nonce, in: snapshots)
            guard hex(data) == sha256 else { throw refuse("스냅샷이 승인한 sha256 과 달라서 실행 안 했어") }
            let text = try scriptText(data)
            let shell = config.shellOverride ?? (matches(text, bashShebang) ? "/bin/bash" : "/bin/sh")
            let name = noticeName((path as NSString).lastPathComponent)
            let row = LogRow(path: path, sha256: sha256, nonce: nonce, started: config.now(), argc: args.count)

            // The start row is written before the child exists: a run that takes everything down still leaves it.
            // No start row, no run. Notices are fire-and-forget and never block.
            guard appendLog(config.stateDirectory, row.fields(event: "start")) else {
                config.notify("refused|" + nonce, "[FloaTerm] 실행 기록을 못 써서 승인된 스크립트를 실행 안 했어: \(name)")
                throw refuse("실행 기록을 쓸 수 없어서 실행 안 했어")
            }
            config.notify("start|" + nonce, "[FloaTerm] 컨트롤러가 승인한 스크립트를 실행 시작했어: \(name) (인자 \(args.count)개)")

            let child = FloatChildProcess.run(executable: shell, arguments: ["-c", text, path] + args,
                                              environment: childEnvironment(config.sourceEnvironment),
                                              timeout: config.timeout, cap: config.outputCap)
            let result: FloatChildResult
            switch child {
            case .success(let finished):
                result = finished
            case .failure(let failure):
                var fields = row.fields(event: "end")
                fields["exitCode"] = NSNull()
                fields["timedOut"] = false
                fields["error"] = failure.errnoName
                appendLog(config.stateDirectory, fields)
                config.notify("end|" + nonce, "[FloaTerm] 승인된 스크립트를 시작하지 못했어: \(name) (\(failure.errnoName))")
                throw refuse("스크립트를 시작하지 못했어 (\(failure.errnoName))")
            }
            var end = row.fields(event: "end")
            end["exitCode"] = result.exitCode.map { Int($0) as Any } ?? NSNull()
            end["timedOut"] = result.timedOut
            appendLog(config.stateDirectory, end)
            let outcome = result.timedOut ? "시간 초과로 중단" : "exit \(result.exitCode.map(String.init) ?? "?")"
            config.notify("end|" + nonce, "[FloaTerm] 컨트롤러가 승인한 스크립트를 실행했어: \(name) (\(outcome), 인자 \(args.count)개)")
            // Same masking as other tool output (alt_engine_info): filled secrets, then key-shaped text.
            // Applied after the cap, so the truncation flags describe the captured bytes.
            let redact = { (bytes: Data) in
                FloatMobileText.redact(String(decoding: bytes, as: UTF8.self), scrub: config.scrub).text
            }
            return .success(.init(exitCode: result.exitCode, timedOut: result.timedOut,
                                  stdout: redact(result.stdout), stderr: redact(result.stderr),
                                  stdoutTruncated: result.stdoutTruncated, stderrTruncated: result.stderrTruncated))
        } catch let error as FloatApprovedScriptError {
            return .failure(error)
        } catch {
            return .failure(refuse("실행 처리 중 오류: \(error.localizedDescription)"))
        }
    }

    // MARK: Checks

    private static func refuse(_ message: String) -> FloatApprovedScriptError { .init(message: message) }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func checkArgs(_ args: [String]) throws {
        guard args.count <= maxArgs else { throw refuse("args 는 \(maxArgs)개까지야") }
        for arg in args {
            guard !arg.contains("\0"), arg.utf8.count <= maxArgBytes else {
                throw refuse("args 항목에 NUL 이 있거나 \(maxArgBytes)바이트를 넘어")
            }
        }
    }

    /// Absolute, no NUL, no empty / "." / ".." components, no trailing slash.
    static func isNormalisedAbsolute(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.count > 1, !path.contains("\0"), !path.hasSuffix("/") else { return false }
        return !path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The script's bytes when every path and file rule holds.
    private static func readScript(path: String, allowedDirectory dir: String) throws -> Data {
        guard isNormalisedAbsolute(dir), realPath(dir) == dir else {
            throw refuse("허용 폴더가 없거나 정규화된 실제 경로가 아니야 (심볼릭 링크 불가)")
        }
        var dirInfo = stat()
        guard lstat(dir, &dirInfo) == 0, (dirInfo.st_mode & S_IFMT) == S_IFDIR, dirInfo.st_uid == getuid(),
              dirInfo.st_mode & 0o022 == 0 else {
            throw refuse("허용 폴더가 내 소유가 아니거나 다른 사용자가 쓸 수 있어")
        }
        guard isNormalisedAbsolute(path), path.hasPrefix(dir + "/") else {
            throw refuse("스크립트는 허용 폴더 안의 정규화된 절대 경로여야 해")
        }
        guard realPath(path) == path else { throw refuse("경로에 심볼릭 링크가 있어") }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw refuse("스크립트를 열 수 없어") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o022 == 0, info.st_nlink == 1 else {
            throw refuse("스크립트가 내 소유의 일반 파일이 아니거나 다른 사용자가 쓸 수 있어")
        }
        let data = try readAll(fd, limit: maxScriptBytes)
        return data
    }

    private static func readAll(_ fd: Int32, limit: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw refuse("파일을 읽을 수 없어")
            }
            if n == 0 { break }
            data.append(buffer, count: n)
            guard data.count <= limit else { throw refuse("스크립트가 \(limit / 1024) KiB 를 넘어") }
        }
        return data
    }

    private static func scriptText(_ data: Data) throws -> String {
        guard data.count <= maxScriptBytes else { throw refuse("스크립트가 너무 커") }
        guard !data.contains(0) else { throw refuse("스크립트에 NUL 바이트가 있어") }
        guard let text = String(data: data, encoding: .utf8) else { throw refuse("스크립트가 UTF-8 이 아니야") }
        return text
    }

    // MARK: Git

    /// Inside a git work tree (a .git entry in some parent folder), the bytes must be HEAD's blob with nothing
    /// staged. Outside any repository there is nothing to check. Any git error refuses.
    private static func checkCommitted(path: String, data: Data, git: String, source: [String: String]) throws {
        let runGit = { (directory: String, args: [String]) throws -> Data in
            try Self.runGit(git, directory, args, source: source)
        }
        var directory = (path as NSString).deletingLastPathComponent
        var inRepo = false
        while true {
            var info = stat()
            if lstat(directory + "/.git", &info) == 0 { inRepo = true; break }
            if directory == "/" || directory.isEmpty { break }
            directory = (directory as NSString).deletingLastPathComponent
        }
        guard inRepo else { return }
        let parent = (path as NSString).deletingLastPathComponent
        let topData = try runGit(parent, ["rev-parse", "--show-toplevel"])
        guard let topLine = String(data: topData, encoding: .utf8), topLine.hasSuffix("\n") else {
            throw refuse("git 저장소 위치를 못 읽었어")
        }
        let top = String(topLine.dropLast())
        guard isNormalisedAbsolute(top), !top.contains("\n"), let realTop = realPath(top),
              path.hasPrefix(realTop + "/") else {
            throw refuse("스크립트가 git 저장소 밖이야")
        }
        // The repository git answers for must be the one whose .git entry the walk found.
        guard let realFound = realPath(directory), realFound == realTop else {
            throw refuse("git 저장소 최상위가 찾은 .git 폴더와 달라")
        }
        let relative = String(path.dropFirst(realTop.count + 1))
        guard try runGit(realTop, ["cat-file", "blob", "HEAD:" + relative]) == data else {
            throw refuse("스크립트가 HEAD 에 커밋된 내용과 달라 (커밋 먼저)")
        }
        // Plumbing only: no external diff, no pager. A staged change counts as uncommitted.
        _ = try runGit(realTop, ["diff-index", "--cached", "--quiet", "--no-ext-diff", "HEAD", "--", relative])
    }

    /// Variables copied from the source environment into every child (script and git); nothing else is inherited.
    static let allowedEnvironmentKeys = ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "SHELL"]
    static let childPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// A fresh environment: the allow-listed variables when present, and a fixed PATH.
    static func childEnvironment(_ source: [String: String]) -> [String: String] {
        var environment: [String: String] = [:]
        for key in allowedEnvironmentKeys {
            if let value = source[key] { environment[key] = value }
        }
        environment["PATH"] = childPath
        return environment
    }

    /// A file name safe for a one-line notice: only [A-Za-z0-9._-] (anything else becomes `_`), at most 64 chars.
    static func noticeName(_ name: String) -> String {
        let safe = name.map { character -> Character in
            guard character.isASCII, let scalar = character.unicodeScalars.first,
                  CharacterSet.alphanumerics.contains(scalar) || character == "." || character == "_" || character == "-" else {
                return "_"
            }
            return character
        }
        return String(String(safe).prefix(64))
    }

    /// Start rows with no end row (same nonce) mean a run that never finished recording: the app or the child's
    /// process group went down mid-run. Each gets one notice and an end row {exitCode null, error NO_END}, so it is
    /// reported once. Returns how many were found. Reads files: call it off the main thread.
    @discardableResult
    static func recoverOrphans(config: FloatApprovedScriptConfig) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let url = config.stateDirectory.appendingPathComponent("run-log.jsonl")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return 0 }
        var info = stat()
        let ok = fstat(fd, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_uid == getuid()
        let data = ok ? (try? readAll(fd, limit: 16 * 1024 * 1024)) : nil
        close(fd)
        guard let data else { return 0 }
        var starts: [String: [String: Any]] = [:]
        var order: [String] = []
        var ended = Set<String>()
        for line in data.split(separator: 0x0A) {
            guard let row = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let nonce = row["nonce"] as? String, matches(nonce, noncePattern) else { continue }
            switch row["event"] as? String {
            case "start":
                if starts[nonce] == nil { order.append(nonce) }
                starts[nonce] = row
            case "end":
                ended.insert(nonce)
            default:
                continue
            }
        }
        var found = 0
        for nonce in order where !ended.contains(nonce) {
            guard let start = starts[nonce] else { continue }
            var end = start
            end["event"] = "end"
            end["exitCode"] = NSNull()
            end["timedOut"] = false
            end["error"] = "NO_END"
            // Only report what is recorded as handled, so a failed write is retried at the next launch.
            guard appendLog(config.stateDirectory, end) else { continue }
            let name = noticeName(((start["path"] as? String ?? "") as NSString).lastPathComponent)
            let sha = (start["sha256"] as? String ?? "").prefix(12)
            config.notify("orphan|" + nonce, "[FloaTerm] 끝 기록 없이 멈춘 승인 스크립트: \(name) (sha \(sha))")
            found += 1
        }
        return found
    }

    private static func runGit(_ git: String, _ directory: String, _ args: [String], source: [String: String]) throws -> Data {
        var environment = childEnvironment(source)
        environment["LC_ALL"] = "C"
        // Only the repository's own config: no system or global config (hooks such as fsmonitor live there too).
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        // A partial clone must never fetch a missing blob (through a remote helper) during the check.
        environment["GIT_NO_LAZY_FETCH"] = "1"
        let argv = ["-C", directory, "-c", "core.fsmonitor=false", "-c", "protocol.allow=never", "--no-pager"] + args
        let result = FloatChildProcess.run(executable: git, arguments: argv, environment: environment,
                                           timeout: gitTimeout, cap: maxScriptBytes + 1)
        guard case .success(let output) = result, output.exitCode == 0, !output.timedOut, !output.stdoutTruncated else {
            throw refuse("git 확인 실패 (커밋 안 됐거나, 스테이징된 변경이 있거나, git 오류)")
        }
        return output.stdout
    }

    // MARK: State

    /// Creates (0700) or checks a private folder: a real directory, mine, no group/other access.
    @discardableResult
    private static func privateDirectory(_ url: URL, parent: URL? = nil) throws -> URL {
        if let parent { try privateDirectory(parent) }
        let path = url.path
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            // The parent may be missing (first run): create the chain, then check the leaf.
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0 else {
            throw refuse("상태 폴더가 안전하지 않아")
        }
        return url
    }

    private static func loadEntries(_ state: URL) throws -> [Entry] {
        try privateDirectory(state)
        let path = state.appendingPathComponent("approvals.json").path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return [] }
            throw refuse("승인 기록을 열 수 없어")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else {
            throw refuse("승인 기록 파일이 안전하지 않아")
        }
        let data = try readAll(fd, limit: 4 * 1024 * 1024)
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            throw refuse("승인 기록을 읽을 수 없어")
        }
        return entries
    }

    private static func saveEntries(_ entries: [Entry], in state: URL) throws {
        let data = try JSONEncoder().encode(entries)
        let final = state.appendingPathComponent("approvals.json").path
        let temp = state.appendingPathComponent("approvals.\(try randomNonce()).tmp").path
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw refuse("승인 기록을 쓸 수 없어") }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let synced = fsync(fd) == 0
        close(fd)
        guard written == data.count, synced, rename(temp, final) == 0 else {
            unlink(temp)
            throw refuse("승인 기록을 쓸 수 없어")
        }
    }

    /// Drops expired (or future-dated) approvals and their snapshots.
    private static func prune(_ entries: [Entry], now: Date, snapshots: URL) -> [Entry] {
        let current = now.timeIntervalSince1970
        return entries.filter { entry in
            let live = entry.at > current - ttl && entry.at <= current + clockSkew
            if !live, matches(entry.nonce, noncePattern) {
                unlink(snapshots.appendingPathComponent(entry.nonce + ".sh").path)
            }
            return live
        }
    }

    private static func randomNonce() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw refuse("난수를 만들 수 없어")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func writeSnapshot(_ data: Data, nonce: String, in snapshots: URL) throws {
        let path = snapshots.appendingPathComponent(nonce + ".sh").path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o400)
        guard fd >= 0 else { throw refuse("스냅샷을 만들 수 없어") }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let ok = written == data.count && fchmod(fd, 0o400) == 0 && fsync(fd) == 0
        close(fd)
        guard ok else { throw refuse("스냅샷을 쓸 수 없어") }
    }

    private static func readSnapshot(nonce: String, in snapshots: URL) throws -> Data {
        let fd = open(snapshots.appendingPathComponent(nonce + ".sh").path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw refuse("스냅샷이 없어") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o777 == 0o400 else {
            throw refuse("스냅샷 파일이 안전하지 않아")
        }
        return try readAll(fd, limit: maxScriptBytes)
    }

    /// The fields every run-log row carries. Never argument values or script text.
    private struct LogRow {
        let path: String
        let sha256: String
        let nonce: String
        let started: Date
        let argc: Int

        func fields(event: String) -> [String: Any] {
            ["event": event, "path": path, "sha256": sha256, "nonce": nonce,
             "startedAt": ISO8601DateFormatter().string(from: started), "argc": argc]
        }
    }

    /// Appends one JSON line to run-log.jsonl. True only when the whole line was written.
    @discardableResult
    private static func appendLog(_ state: URL, _ row: [String: Any]) -> Bool {
        guard var line = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return false }
        line.append(0x0A)
        let fd = open(state.appendingPathComponent("run-log.jsonl").path,
                      O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let written = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        return written == line.count && fsync(fd) == 0
    }
}

// MARK: Child process

struct FloatChildResult {
    let exitCode: Int32?
    let timedOut: Bool
    let stdout: Data
    let stderr: Data
    let stdoutTruncated: Bool
    let stderrTruncated: Bool
}

/// Runs one program (no shell of ours) in its own process group, stdin /dev/null, stdout and stderr captured up to
/// `cap` bytes each (the rest is read and dropped). On timeout the whole group gets SIGTERM, then SIGKILL.
enum FloatChildProcess {
    static let killGrace: TimeInterval = 2
    /// After the child exits, how long to wait for descendants that still hold the pipes.
    static let drainGrace: TimeInterval = 2

    /// The child never started. `errnoName` is the symbolic errno only (e.g. "E2BIG").
    struct SpawnError: Error, Equatable {
        let errnoName: String
    }

    static func errnoName(_ code: Int32) -> String {
        let names: [Int32: String] = [
            E2BIG: "E2BIG", ENOENT: "ENOENT", EACCES: "EACCES", ENOEXEC: "ENOEXEC", ENOMEM: "ENOMEM",
            EAGAIN: "EAGAIN", EPERM: "EPERM", ENOTDIR: "ENOTDIR", ELOOP: "ELOOP", ENAMETOOLONG: "ENAMETOOLONG",
            ETXTBSY: "ETXTBSY", EMFILE: "EMFILE", ENFILE: "ENFILE", EFAULT: "EFAULT", EINVAL: "EINVAL",
            EIO: "EIO", EBADF: "EBADF", EBADARCH: "EBADARCH", EBADEXEC: "EBADEXEC", EBADMACHO: "EBADMACHO",
        ]
        return names[code] ?? "ERRNO_\(code)"
    }

    static func run(executable: String, arguments: [String], environment: [String: String],
                    timeout: TimeInterval, cap: Int) -> Result<FloatChildResult, SpawnError> {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0 else { return .failure(.init(errnoName: errnoName(errno))) }
        guard pipe(&errPipe) == 0 else {
            let code = errno
            close(outPipe[0]); close(outPipe[1])
            return .failure(.init(errnoName: errnoName(code)))
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                     | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGPIPE, SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGCHLD, SIGALRM, SIGUSR1, SIGUSR2] {
            sigaddset(&defaults, signal)
        }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        close(outPipe[1])
        close(errPipe[1])
        guard spawned == 0 else {
            close(outPipe[0]); close(errPipe[0])
            return .failure(.init(errnoName: errnoName(spawned)))
        }
        defer { close(outPipe[0]); close(errPipe[0]) }
        _ = fcntl(outPipe[0], F_SETFL, O_NONBLOCK)
        _ = fcntl(errPipe[0], F_SETFL, O_NONBLOCK)

        var streams = [Stream(fd: outPipe[0]), Stream(fd: errPipe[0])]
        let deadline = Date().addingTimeInterval(timeout)
        var exitStatus: Int32?
        var exited = false
        var timedOut = false
        var killAt: Date?
        var drainUntil: Date?
        var buffer = [UInt8](repeating: 0, count: 16384)

        while true {
            if !exited {
                var status: Int32 = 0
                let reaped = waitpid(pid, &status, WNOHANG)
                if reaped == pid {
                    exited = true
                    exitStatus = decode(status)
                    if timedOut { kill(-pid, SIGKILL) }
                    drainUntil = Date().addingTimeInterval(drainGrace)
                } else if reaped < 0, errno != EINTR {
                    exited = true
                    drainUntil = Date()
                }
            }
            if exited, streams.allSatisfy({ !$0.open }) { break }
            if let drainUntil, Date() >= drainUntil { break }
            if !exited, !timedOut, Date() >= deadline {
                timedOut = true
                kill(-pid, SIGTERM)
                killAt = Date().addingTimeInterval(killGrace)
            }
            if !exited, let at = killAt, Date() >= at {
                kill(-pid, SIGKILL)
                killAt = nil
            }
            var fds = streams.filter(\.open).map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) }
            _ = poll(&fds, nfds_t(fds.count), 100)
            for index in streams.indices where streams[index].open {
                streams[index].drain(&buffer, cap: cap)
            }
        }
        if !exited {
            // Never leave a child behind: kill the group and reap it.
            kill(-pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        }
        return .success(.init(exitCode: timedOut ? nil : exitStatus, timedOut: timedOut,
                              stdout: streams[0].data, stderr: streams[1].data,
                              stdoutTruncated: streams[0].truncated, stderrTruncated: streams[1].truncated))
    }

    private struct Stream {
        let fd: Int32
        var data = Data()
        var truncated = false
        var open = true

        init(fd: Int32) { self.fd = fd }

        mutating func drain(_ buffer: inout [UInt8], cap: Int) {
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n > 0 {
                    let room = max(0, cap - data.count)
                    if n > room { truncated = true }
                    if room > 0 { data.append(buffer, count: min(n, room)) }
                    continue
                }
                if n == 0 { open = false }
                if n < 0, errno == EINTR { continue }
                if n < 0, errno != EAGAIN { open = false }
                return
            }
        }
    }

    /// wait(2) status: the exit code, or 128 + signal for a signalled child.
    private static func decode(_ status: Int32) -> Int32 {
        let signal = status & 0x7F
        return signal == 0 ? (status >> 8) & 0xFF : 128 + signal
    }
}

// MARK: Tools

/// approve_script / run_approved_script. Reached only through FloatControllerTools (controller pane; API callers
/// are refused there). Work runs off the main thread; the completion is called on the main thread.
enum FloatApprovedScriptTools {
    static let names: Set<String> = ["approve_script", "run_approved_script"]
    /// UserDefaults: the folder scripts must live in (a `~/` prefix is expanded).
    static let allowedDirectoryKey = "approvedScriptsDirectory"
    /// UserDefaults: script timeout in seconds when the call gives no timeout_ms.
    static let timeoutKey = "approvedScriptTimeoutSeconds"
    static let defaultTimeout: TimeInterval = 15
    static let maxTimeout: TimeInterval = 600

    static var defaultAllowedDirectory: String {
        NSHomeDirectory() + "/.config/floaterm/scripts"
    }

    static func allowedDirectory(_ defaults: UserDefaults = .standard) -> String {
        guard let raw = defaults.string(forKey: allowedDirectoryKey), !raw.isEmpty else { return defaultAllowedDirectory }
        return (raw as NSString).expandingTildeInPath
    }

    static func timeout(_ defaults: UserDefaults = .standard) -> TimeInterval {
        let value = defaults.double(forKey: timeoutKey)
        guard value > 0 else { return defaultTimeout }
        return min(value, maxTimeout)
    }

    /// The app's live settings, state folder and owner notice.
    static func liveConfig(callerPaneID: String) -> FloatApprovedScriptConfig {
        FloatApprovedScriptConfig(
            allowedDirectory: allowedDirectory(),
            stateDirectory: FloatPaths.supportDirectory.appendingPathComponent("approved-scripts", isDirectory: true),
            timeout: timeout(),
            // The registry is main-thread state; runs happen on a background queue.
            scrub: { text in
                Thread.isMainThread ? FloatSecretRegistry.shared.scrub(text)
                    : DispatchQueue.main.sync { FloatSecretRegistry.shared.scrub(text) }
            },
            notify: { nonce, message in
                DispatchQueue.main.async {
                    FloatTelegramAlert.shared.send(kind: "approved_script_run", target: nonce, paneID: callerPaneID,
                                                   message: message)
                }
            })
    }

    /// Once at app start: report runs whose end row never got written (the app quit or crashed mid-run).
    /// Reads the run log, so it runs off the main thread.
    static func recoverAtLaunch() {
        let config = liveConfig(callerPaneID: "")
        DispatchQueue.global(qos: .utility).async {
            FloatApprovedScripts.recoverOrphans(config: config)
        }
    }

    static func run(tool: String, args: [String: Any], config: @escaping () -> FloatApprovedScriptConfig,
                    completion: @escaping FloatBrowserControl.Completion) {
        let refuse: (String) -> Void = { completion(.failure(.init(message: $0))) }
        guard let path = args["path"] as? String, let sha256 = args["sha256"] as? String else {
            return refuse("path 와 sha256 이 필요해")
        }
        let scriptArgs: [String]
        if let raw = args["args"] {
            guard let list = raw as? [Any], let strings = list as? [String], strings.count == list.count else {
                return refuse("args 는 문자열 배열이어야 해")
            }
            scriptArgs = strings
        } else {
            scriptArgs = []
        }
        switch tool {
        case "approve_script":
            let cfg = config()
            background(completion) {
                FloatApprovedScripts.approve(path: path, sha256: sha256, args: scriptArgs, config: cfg).map { approval in
                    FloatControllerTools.json([
                        "sha256": approval.sha256, "nonce": approval.nonce,
                        "expiresAt": ISO8601DateFormatter().string(from: approval.expiresAt),
                    ])
                }
            }
        case "run_approved_script":
            guard let nonce = args["nonce"] as? String else { return refuse("nonce 가 필요해") }
            var cfg = config()
            if let raw = args["timeout_ms"] {
                guard let ms = raw as? Int, (1000...Int(maxTimeout * 1000)).contains(ms) else {
                    return refuse("timeout_ms 는 1000~\(Int(maxTimeout * 1000)) 사이 정수야")
                }
                cfg.timeout = TimeInterval(ms) / 1000
            }
            background(completion) {
                FloatApprovedScripts.run(path: path, sha256: sha256, nonce: nonce, args: scriptArgs, config: cfg).map { run in
                    FloatControllerTools.json([
                        "exitCode": run.exitCode.map { Int($0) as Any } ?? NSNull(), "timedOut": run.timedOut,
                        "stdout": run.stdout, "stderr": run.stderr,
                        "stdoutTruncated": run.stdoutTruncated, "stderrTruncated": run.stderrTruncated,
                    ])
                }
            }
        default:
            refuse("알 수 없는 승인 스크립트 도구: \(tool)")
        }
    }

    private static func background(_ completion: @escaping FloatBrowserControl.Completion,
                                   _ work: @escaping () -> Result<String, FloatApprovedScriptError>) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
            DispatchQueue.main.async {
                switch result {
                case .success(let text): completion(.success(.init(text: text)))
                case .failure(let error): completion(.failure(.init(message: error.message)))
                }
            }
        }
    }
}
