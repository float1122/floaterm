import Foundation
import Darwin
import CoreFoundation
import os

/// Owns only fresh exec children; no pane identity, owner-input recording, or retries.
final class FloatClientJobs: @unchecked Sendable {
    static let shared = FloatClientJobs()
    private static let logger = Logger(subsystem: "do.float.term", category: "client-jobs")
    static let names: Set<String> = ["client_exec_start", "client_exec_status", "client_exec_cancel"]
    static let defaultTimeout: TimeInterval = 300
    static let geminiPromptLimit = 131_072
    static let maximumTimeout: TimeInterval = 1800

    /// A request to the model, not a security boundary: page text can talk it out of these rules.
    /// The limits that hold are in `browseArguments` (no approvals, no user config or MCP servers).
    static let browsePreamble = """
    Browse job safety instructions: Do not perform payment, purchase, entering card numbers, sending messages or mail,
    posting, sign-up, or deletion actions. Stop and report any such action as needing human approval.

    """

    /// Browse jobs read untrusted web content, so nothing is approved for them, by a person or by a model,
    /// and they cannot write: `-s read-only` makes the sandbox refuse every write (the model sees
    /// "Operation not permitted" and the turn goes on), and `approval_policy="never"` means nothing is ever
    /// escalated for approval; a refused action is reported back to the model, the job does not stop.
    /// `--ignore-user-config` keeps the user's config.toml, with every MCP server it defines (such as a
    /// logged-in browser), out of the run; auth still comes from CODEX_HOME. Never `--approve-for-me`.
    /// Flags verified against codex-cli 0.173.0 (`exec --help`, and a read-only run refusing `touch`).
    static func browseArguments(cwd: String) -> [String] {
        ["exec", "--json", "--ignore-user-config", "-c", "approval_policy=\"never\"",
         "-s", "read-only", "-C", cwd, "-"]
    }

    static let codeDirectoryRefusal = "cwd must not be /, the home folder, a folder outside home "
        + "(such as /opt/homebrew, /usr/local, /Users/Shared, another user's home or /Volumes), "
        + "a hidden folder directly under home (~/.*), ~/Library, "
        + "or a client launcher folder (~/.local/bin, PATH entries), or anything inside them"

    /// Code jobs get a workspace-write sandbox rooted at cwd, so cwd must be a project checkout and never
    /// a folder whose files run or authenticate things later. Allowlist: cwd and its git repository root
    /// sit strictly below the home folder, outside every hidden folder directly under home (~/.*) and
    /// ~/Library, and outside every folder `FloatShell` searches for client launchers (PATH is `searchPath`).
    /// Home and the protected folders are matched by device and inode, so aliases such as the firmlink
    /// /System/Volumes/Data/Users/... cannot slip past a string compare. Symlinks are resolved first; the job
    /// uses the resolved path rebuilt on the resolved home.
    static func codeDirectory(_ path: String, home: String,
                              searchPath: String = ProcessInfo.processInfo.environment["PATH"] ?? "") throws -> String {
        guard path.hasPrefix("/"), !path.contains("\0"), let resolved = realPath(path) else {
            throw InputError.invalid("cwd must be an existing absolute directory")
        }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &directory), directory.boolValue else {
            throw InputError.invalid("cwd must be an existing absolute directory")
        }
        let parts = resolved.split(separator: "/").map(String.init)
        func prefix(_ depth: Int) -> String { "/" + parts.prefix(depth).joined(separator: "/") }
        guard home.hasPrefix("/"), let homeID = fileID(home), let homeDepth = (0...parts.count).reversed()
            .first(where: { fileID(prefix($0)) == homeID }), homeDepth > 0, homeDepth < parts.count else {
            throw InputError.invalid(codeDirectoryRefusal)
        }
        let top = parts[homeDepth]
        let library = fileID(home + "/Library")
        guard !top.hasPrefix("."), top.caseInsensitiveCompare("Library") != .orderedSame,
              library == nil || fileID(prefix(homeDepth + 1)) != library else {
            throw InputError.invalid(codeDirectoryRefusal)
        }
        let launchers = Set(FloatShell.clientSearchDirectories(home: home, path: searchPath).compactMap(fileID))
        guard !((homeDepth + 1)...parts.count).contains(where: { depth in
            fileID(prefix(depth)).map { launchers.contains($0) } == true
        }) else {
            throw InputError.invalid(codeDirectoryRefusal)
        }
        // Pure file checks (no git process, so no repository config runs). The repository root is the
        // nearest folder holding a real .git, searched from cwd up to, never including, home.
        guard !parts[homeDepth...].contains(where: { $0.caseInsensitiveCompare(".git") == .orderedSame }),
              ((homeDepth + 1)...parts.count).reversed().contains(where: { hasGitMarker(prefix($0)) }) else {
            throw InputError.invalid("cwd must be inside a git work tree whose root is below the home folder")
        }
        return (realPath(home) ?? home) + "/" + parts[homeDepth...].joined(separator: "/")
    }

    struct FileID: Hashable {
        let device: Int64
        let inode: UInt64
    }

    /// Device and inode of a path (symlinks followed), or nil when it does not exist.
    static func fileID(_ path: String) -> FileID? {
        var info = Darwin.stat()
        // fstatat, not stat(): in Swift `stat(...)` resolves to the struct initializer.
        guard fstatat(AT_FDCWD, path, &info, 0) == 0 else { return nil }
        return FileID(device: Int64(info.st_dev), inode: UInt64(info.st_ino))
    }

    /// A real repository marker in `folder`: a `.git` directory (not a link) holding HEAD, or a `.git` regular
    /// file whose first line starts with `gitdir:` (worktrees, submodules). An empty file or folder is not one.
    static func hasGitMarker(_ folder: String) -> Bool {
        let git = folder + "/.git"
        guard let type = (try? FileManager.default.attributesOfItem(atPath: git))?[.type] as? FileAttributeType else {
            return false
        }
        if type == .typeDirectory { return FileManager.default.fileExists(atPath: git + "/HEAD") }
        guard type == .typeRegular, let handle = FileHandle(forReadingAtPath: git) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 512)) ?? Data()
        return String(decoding: head, as: UTF8.self).hasPrefix("gitdir:")
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Memory speaker for a job's prompt: the real source, never the controller's or the owner's voice.
    static func promptSpeaker(caller: String?) -> String {
        guard let caller, !caller.isEmpty else { return "exec-job:unknown" }
        guard FloatAPIDispatch.isAPICaller(caller) else { return "exec-job:controller" }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ":._-"))
        var safe = ""
        safe.unicodeScalars.append(contentsOf: caller.unicodeScalars.filter { $0.isASCII && allowed.contains($0) }.prefix(64))
        return "exec-job:" + (safe.isEmpty ? "unknown" : safe)
    }

    /// Item types that are actions Codex performed (recorded for the browse audit trail).
    /// Verified with codex-cli 0.173.0: tool calls emit no separate approval event, only
    /// `item.completed` items such as `mcp_tool_call`.
    static let actionItemTypes: Set<String> = ["mcp_tool_call", "command_execution", "file_change", "web_search"]

    enum State: String { case queued, running, succeeded, failed, blocked, cancelled, timed_out }

    struct Snapshot {
        let id: String
        let client: String
        let cwd: String
        var kind = "code"
        var alternative: String?
        var state: State = .queued
        var startedAt: Date?
        var endedAt: Date?
        var stdout = ""
        var stderr = ""
        var finalMessage = ""
        var message = ""
        var stdoutTruncated = false
        var stderrTruncated = false
        var approvals: [String] = []
        var approvalCount = 0
        var malformedEvents = 0
        var threadID: String?
        var exitStatus: Int32?
        /// Memory speaker for the prompt (`exec-job:<caller>`); never part of the JSON answer.
        var promptSpeaker = "exec-job:unknown"

        var json: String {
            var row: [String: Any] = [
                "job_id": id, "client": client, "cwd": cwd, "kind": kind, "state": state.rawValue,
                "started_at": startedAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
                "ended_at": endedAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
                "stdout": stdout, "stderr": stderr, "final_message": finalMessage, "message": message,
                "stdout_truncated": stdoutTruncated, "stderr_truncated": stderrTruncated,
                "malformed_events": malformedEvents, "exit_status": exitStatus as Any? ?? NSNull(),
                "approvals": approvals, "approval_count": approvalCount,
                "provenance": "agent_output"
            ]
            if let threadID { row["thread_id"] = threadID }
            if let alternative { row["alternative"] = alternative }
            guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return "{}" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private final class Job: @unchecked Sendable {
        var result: Snapshot
        var prompt: Data
        let timeout: TimeInterval
        var process: Process?
        var pending = Data()
        var discardingLine = false
        var errorPending = Data()
        var discardingErrorLine = false
        var stdoutBytes = 0
        var stderrBytes = 0
        var output = Data()
        var errors = Data()
        var blockedMessage: String?
        var eventFailure: String?
        var approvalBytes = 0
        var geminiJSON = Data()
        var geminiOverflow = false
        var sessionsRoot: URL?
        var memoryScheduled = false
        init(client: String, cwd: String, prompt: String, timeout: TimeInterval, kind: String, promptSpeaker: String) {
            result = Snapshot(id: UUID().uuidString, client: client, cwd: cwd)
            result.kind = kind
            result.promptSpeaker = promptSpeaker
            self.prompt = Data((kind == "browse" ? FloatClientJobs.browsePreamble + "\n" + prompt : prompt).utf8)
            self.timeout = timeout
        }
    }

    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    private var queue: [String] = []
    private var active = 0
    private let limit: Int
    private let cap: Int
    private let grace: TimeInterval
    private let executable: @Sendable () -> URL?
    private let geminiExecutable: @Sendable () -> URL?
    private let launcher: @Sendable (Process) throws -> Void
    private let environment: [String: String]
    private let memoryEnabled: @Sendable () -> Bool
    private let memoryRollout: @Sendable (Snapshot, URL) -> URL?
    private let memoryFeed: @Sendable ([String], Bool) -> Void
    private let browseDirectory: @Sendable () throws -> String
    private let home: String

    /// Dedicated empty folder for browse jobs: Codex refuses to run outside a git
    /// repository, and browse work needs no code checkout. Never skips that check.
    static func prepareBrowseDirectory(at url: URL) throws -> String {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = url.standardizedFileURL.path
        try secureBrowseDirectory(path)
        guard !FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) else { return path }
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-q", "-b", "main", path]
        git.standardOutput = FileHandle.nullDevice
        git.standardError = FileHandle.nullDevice
        try git.run()
        git.waitUntilExit()
        guard git.terminationStatus == 0 else { throw InputError.invalid("Could not prepare the browse folder") }
        return path
    }

    /// The browse folder itself (lstat, so a link is refused) must be a directory owned by this user;
    /// its mode is forced to 0700.
    static func secureBrowseDirectory(_ path: String) throws {
        var info = Darwin.stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw InputError.invalid("The browse folder must be a real folder owned by this user")
        }
        if info.st_mode & 0o7777 != 0o700 {
            guard chmod(path, 0o700) == 0 else { throw InputError.invalid("Could not secure the browse folder") }
        }
    }

    /// Names in the browse folder other than its `.git`, such as an AGENTS.md planted for the next job.
    /// Names are shown as data: printable ASCII only, each and the list bounded.
    static func foreignBrowseEntries(_ path: String) throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: path).filter { $0 != ".git" }.sorted()
        let shown: [String] = names.prefix(10).map { name in
            var safe = ""
            safe.unicodeScalars.append(contentsOf: name.unicodeScalars.prefix(64).map { scalar -> Unicode.Scalar in
                scalar.value >= 0x20 && scalar.value < 0x7F ? scalar : "?"
            })
            return safe
        }
        return shown + (names.count > 10 ? ["\(names.count - 10) more"] : [])
    }

    static func defaultBrowseDirectory() throws -> String {
        try prepareBrowseDirectory(at: FloatPaths.supportDirectory.appendingPathComponent("codex-browse", isDirectory: true))
    }

    init(concurrency: Int = 2, outputCap: Int = 262_144, grace: TimeInterval = 1,
         environment: [String: String] = ProcessInfo.processInfo.environment,
         home: String = NSHomeDirectory(),
         executable: @escaping @Sendable () -> URL? = {
             FloatShell.clientDirectory("codex").map { URL(fileURLWithPath: $0).appendingPathComponent("codex") }
         }, launcher: @escaping @Sendable (Process) throws -> Void = { try $0.run() },
         browseDirectory: @escaping @Sendable () throws -> String = { try FloatClientJobs.defaultBrowseDirectory() },
         geminiExecutable: @escaping @Sendable () -> URL? = {
             FloatShell.clientDirectory("agy").map { URL(fileURLWithPath: $0).appendingPathComponent("agy") }
         }, memoryEnabled: @escaping @Sendable () -> Bool = {
             FloatMemory.isEnabled && FloatMemory.cliURL != nil
         }, memoryFeed: @escaping @Sendable ([String], Bool) -> Void = { args, ownerToken in
             FloatMemoryCLI.run(args, ownerToken: ownerToken)
         }, memoryRollout: @escaping @Sendable (Snapshot, URL) -> URL? = { job, root in
             FloatClientJobs.rollout(for: job, sessionsRoot: root)
         }) {
        self.memoryRollout = memoryRollout
        self.memoryEnabled = memoryEnabled
        self.memoryFeed = memoryFeed
        limit = max(1, concurrency)
        cap = max(256, outputCap)
        self.grace = max(0.01, grace)
        self.environment = environment
        self.executable = executable
        self.geminiExecutable = geminiExecutable
        self.launcher = launcher
        self.browseDirectory = browseDirectory
        self.home = home
    }

    enum InputError: LocalizedError {
        case invalid(String)
        var errorDescription: String? { if case .invalid(let message) = self { return message }; return nil }
    }

    func start(client: String, cwd requested: String?, prompt: String, timeout: TimeInterval? = nil,
               kind: String = "code", caller: String? = nil) throws -> Snapshot {
        guard kind == "code" || kind == "browse" else {
            throw InputError.invalid("kind must be code or browse")
        }
        guard client == "codex" || client == "gemini" else { throw InputError.invalid("Unsupported client: \(client)") }
        guard client != "gemini" || kind == "code" else {
            throw InputError.invalid("Gemini supports code jobs only")
        }
        // The Gemini prompt travels as one argv element; stay well under ARG_MAX.
        guard client != "gemini" || prompt.utf8.count <= Self.geminiPromptLimit else {
            throw InputError.invalid("Gemini prompt must be at most \(Self.geminiPromptLimit) UTF-8 bytes")
        }
        // Code jobs work in the caller's checkout (checked by codeDirectory). Browse jobs always use their
        // own folder: a caller-supplied cwd is ignored, so untrusted pages never get a writable home or repo.
        let cwd: String
        if kind == "browse" {
            cwd = try browseDirectory()
            var directory: ObjCBool = false
            guard cwd.hasPrefix("/"), !cwd.contains("\0"),
                  FileManager.default.fileExists(atPath: cwd, isDirectory: &directory), directory.boolValue else {
                throw InputError.invalid("Could not prepare the browse folder")
            }
            try Self.secureBrowseDirectory(cwd)
            // Codex reads instruction files (AGENTS.md and the like) from its cwd; the folder holds only .git.
            // Foreign files are reported, never deleted: the job is refused until someone removes them.
            let foreign = try Self.foreignBrowseEntries(cwd)
            guard foreign.isEmpty else {
                Self.logger.error("browse job refused: foreign files in browse folder: \(foreign.joined(separator: ", "), privacy: .public)")
                throw InputError.invalid("Browse job refused: the browse folder holds files Floaterm did not put there ("
                                         + foreign.joined(separator: ", ") + "). Remove them, then retry.")
            }
        } else {
            guard let requested else { throw InputError.invalid("cwd is required for code jobs") }
            cwd = try Self.codeDirectory(requested, home: home)
        }
        let seconds = timeout ?? Self.defaultTimeout
        guard seconds.isFinite, seconds > 0, seconds <= Self.maximumTimeout else {
            throw InputError.invalid("timeout_seconds must be > 0 and <= 1800")
        }
        guard !prompt.isEmpty, prompt.utf8.count <= 1_048_576 else {
            throw InputError.invalid("prompt must contain 1...1048576 UTF-8 bytes")
        }
        // A code job keeps codeDirectory's realpath as is: standardizedFileURL would turn /private/var back
        // into the /var symlink, so the job would not run in the exact folder that was checked.
        let job = Job(client: client, cwd: kind == "browse" ? URL(fileURLWithPath: cwd).standardizedFileURL.path : cwd,
                      prompt: prompt, timeout: seconds, kind: kind, promptSpeaker: Self.promptSpeaker(caller: caller))
        lock.lock()
        guard jobs.count < 256 else {
            lock.unlock()
            throw InputError.invalid("Job store full (256 jobs); restart the app to clear it")
        }
        jobs[job.result.id] = job
        queue.append(job.result.id)
        let snapshot = job.result
        scheduleLocked()
        lock.unlock()
        return snapshot
    }

    func status(_ id: String) -> Snapshot? {
        lock.lock(); defer { lock.unlock() }
        guard let job = jobs[id] else { return nil }
        var snapshot = job.result
        snapshot.stdout = bounded(String(decoding: job.output, as: UTF8.self))
        snapshot.stderr = bounded(String(decoding: job.errors, as: UTF8.self))
        return snapshot
    }

    @discardableResult func cancel(_ id: String) -> Snapshot? {
        lock.lock(); defer { lock.unlock() }
        guard let job = jobs[id] else { return nil }
        stopLocked(job, state: .cancelled)
        return job.result
    }

    private func scheduleLocked() {
        while active < limit, !queue.isEmpty {
            let id = queue.removeFirst()
            guard let job = jobs[id], job.result.state == .queued else { continue }
            active += 1
            job.result.state = .running
            job.result.startedAt = Date()
            DispatchQueue.global(qos: .utility).async { self.execute(id) }
        }
    }

    private func stopLocked(_ job: Job, state: State) {
        guard job.result.state == .queued || job.result.state == .running else { return }
        job.result.state = state
        job.result.endedAt = Date()
        job.prompt = Data()
        guard let process = job.process, process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) { [self] in
            lock.lock(); defer { lock.unlock() }
            // Never signal a PID after waitUntilExit has reaped this child.
            if job.process === process, process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        }
    }

    private func execute(_ id: String) {
        let process = Process()
        let input = Pipe(), output = Pipe(), errors = Pipe()
        lock.lock()
        guard let job = jobs[id], job.result.state == .running else {
            active -= 1; scheduleLocked(); lock.unlock(); return
        }
        let isGemini = job.result.client == "gemini"
        guard let path = (isGemini ? geminiExecutable() : executable()), path.path.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: path.path) else {
            job.result.message = isGemini ? "Antigravity executable (agy) not found" : "Codex executable not found"
            finishLocked(job, status: nil); lock.unlock(); return
        }
        process.executableURL = path
        process.arguments = job.result.kind == "browse" ? Self.browseArguments(cwd: job.result.cwd)
            : ["exec", "--json", "-C", job.result.cwd, "-s", "workspace-write", "-"]
        if isGemini {
            // Verified with agy 1.5.23: `plan` only drafts a plan and waits for approval, while
            // `accept-edits` with --sandbox edits files and completes in print mode.
            // Text stdin is not documented; keep the prompt as one argv element.
            process.arguments = ["-p", String(decoding: job.prompt, as: UTF8.self),
                                 "--output-format", "json", "--mode", "accept-edits", "--sandbox"]
        }
        process.currentDirectoryURL = URL(fileURLWithPath: job.result.cwd)
        var env = FloatClientAdapters.isolatedEnvironment(environment)
        // Exec children have no authority to impersonate a pane MCP helper.
        for key in env.keys.filter({ $0.hasPrefix("FLOATTERM_") }) { env.removeValue(forKey: key) }
        if isGemini {
            for key in env.keys.filter({ key in
                ["KEY", "TOKEN", "SECRET", "PASSWORD"].contains(where: key.uppercased().contains)
            }) { env.removeValue(forKey: key) }
        }
        process.environment = env
        if !isGemini {
            job.sessionsRoot = URL(fileURLWithPath: env["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex",
                                   relativeTo: process.currentDirectoryURL).appendingPathComponent("sessions", isDirectory: true)
        }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let prompt = isGemini ? Data() : job.prompt
        job.prompt = Data()
        do { try launcher(process) } catch {
            job.result.message = bounded(error.localizedDescription)
            finishLocked(job, status: nil); lock.unlock(); return
        }
        job.process = process
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + job.timeout) { [self] in
            lock.lock(); defer { lock.unlock() }
            if job.process === process { stopLocked(job, state: .timed_out) }
        }
        let readers = DispatchGroup()
        for (pipe, isError) in [(output, false), (errors, true)] {
            readers.enter()
            DispatchQueue.global(qos: .utility).async { [self] in
                let handle = pipe.fileHandleForReading
                let descriptor = handle.fileDescriptor
                _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
                var bytes = [UInt8](repeating: 0, count: 8192)
                var postExitBytes = 0
                var drainDeadline: Date?
                while true {
                    let exited = !process.isRunning
                    if exited {
                        if drainDeadline == nil { drainDeadline = Date().addingTimeInterval(0.25) }
                        // Storage size and drain budget are independent; small tails still see final events.
                        if postExitBytes >= 1_048_576 || drainDeadline.map({ Date() >= $0 }) == true {
                            lock.lock()
                            if isError { job.result.stderrTruncated = true }
                            else { job.result.stdoutTruncated = true }
                            lock.unlock()
                            break
                        }
                    }
                    let count = Darwin.read(descriptor, &bytes, bytes.count)
                    if count > 0 {
                        if exited { postExitBytes += count }
                        lock.lock()
                        consume(Data(bytes.prefix(count)), job: job, isError: isError)
                        lock.unlock()
                    } else if count == 0 { break }
                    else if errno == EAGAIN || errno == EINTR {
                        // Descendants may inherit the pipe; never wait for them after our child exits.
                        if !process.isRunning { break }
                        Thread.sleep(forTimeInterval: 0.01)
                    } else { break }
                }
                try? handle.close()
                readers.leave()
            }
        }
        // A pipe writer may block on large prompts; keep cancellation and draining independent.
        DispatchQueue.global(qos: .utility).async {
            try? input.fileHandleForWriting.write(contentsOf: prompt)
            try? input.fileHandleForWriting.close()
        }
        process.waitUntilExit()
        readers.wait()
        lock.lock()
        if isGemini {
            parseGeminiDocument(job)
        }
        if !job.pending.isEmpty, !job.discardingLine { collectLine(job.pending, job: job, isError: false) }
        if !job.errorPending.isEmpty, !job.discardingErrorLine {
            collectLine(job.errorPending, job: job, isError: true)
        }
        job.pending = Data()
        job.errorPending = Data()
        job.process = nil
        finishLocked(job, status: process.terminationStatus)
        lock.unlock()
    }

    private func finishLocked(_ job: Job, status: Int32?) {
        job.result.exitStatus = status
        job.result.stdout = bounded(String(decoding: job.output, as: UTF8.self))
        job.result.stderr = bounded(String(decoding: job.errors, as: UTF8.self))
        if job.result.state == .running {
            let refusal = job.blockedMessage ?? refusalMessage(job.result.stderr)
            if let refusal {
                job.result.state = .blocked
                job.result.message = bounded(refusal)
                if job.result.kind == "browse" {
                    let prefix = "approval_required: "
                    job.result.message = prefix + bounded(refusal, limit: cap - prefix.utf8.count)
                    job.result.alternative = "open a Codex pane and send the task so a human approves browser prompts"
                }
            } else {
                job.result.state = status == 0 && job.eventFailure == nil ? .succeeded : .failed
                if let failure = job.eventFailure { job.result.message = bounded(failure) }
            }
            job.result.endedAt = Date()
        }
        scheduleMemoryLocked(job)
        active -= 1
        scheduleLocked()
    }

    /// Called only after the child exits and both output pipes have been drained.
    /// Browse jobs are never fed: their output carries untrusted page text.
    private func scheduleMemoryLocked(_ job: Job) {
        guard job.result.client == "codex", job.result.kind == "code", !job.memoryScheduled,
              job.result.threadID != nil, let root = job.sessionsRoot else { return }
        job.memoryScheduled = true
        let snapshot = job.result
        DispatchQueue.global(qos: .utility).async { [self] in
            guard memoryEnabled(), let path = memoryRollout(snapshot, root) else { return }
            memoryFeed(["feed-transcript", "--final", "--client", "codex", "--key",
                        FloatMemoryText.bundleKey(role: "peer", paneID: snapshot.id), "--speaker", "peer",
                        "--prompt-speaker", snapshot.promptSpeaker, path.path], false)
        }
    }

    /// Only this job's exact thread suffix, in its bounded local-date folders.
    static func rollout(for job: Snapshot, sessionsRoot: URL, calendar: Calendar = .current) -> URL? {
        guard let threadID = job.threadID, let start = job.startedAt, let end = job.endedAt,
              let previous = calendar.date(byAdding: .day, value: -1, to: start) else { return nil }
        let root = sessionsRoot.resolvingSymlinksInPath().standardizedFileURL
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy/MM/dd"
        let days = Set([start, end, previous].map { formatter.string(from: $0) })
        var matches: [URL] = []
        for day in days {
            let folder = sessionsRoot.appendingPathComponent(day, isDirectory: true)
            guard folder.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root.path + "/"),
                  let files = try? FileManager.default.contentsOfDirectory(at: folder,
                      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { continue }
            for file in files {
                let name = file.lastPathComponent
                guard name.hasPrefix("rollout-"), name.dropFirst("rollout-".count).hasSuffix("-" + threadID + ".jsonl"),
                      let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                let resolved = file.resolvingSymlinksInPath().standardizedFileURL
                guard resolved.path.hasPrefix(root.path + "/") else { continue }
                matches.append(resolved)
            }
        }
        return matches.count == 1 ? matches.first : nil
    }

    private func bounded(_ text: String, limit: Int? = nil) -> String {
        let budget = limit ?? cap
        var value = String(decoding: Data(FloatRedact.redact(text).utf8).suffix(budget), as: UTF8.self)
        while value.utf8.count > budget { value.removeFirst() }
        return value
    }

    private func consume(_ data: Data, job: Job, isError: Bool) {
        if job.result.client == "gemini", !isError {
            if !job.geminiOverflow, job.geminiJSON.count + data.count <= cap { job.geminiJSON.append(data) }
            else { job.geminiOverflow = true }
        }
        if isError {
            job.stderrBytes = min(cap + 1, job.stderrBytes + data.count)
            job.result.stderrTruncated = job.result.stderrTruncated || job.stderrBytes > cap
        } else {
            job.stdoutBytes = min(cap + 1, job.stdoutBytes + data.count)
            job.result.stdoutTruncated = job.result.stdoutTruncated || job.stdoutBytes > cap
        }
        var pending = isError ? job.errorPending : job.pending
        var discarding = isError ? job.discardingErrorLine : job.discardingLine
        if isError { job.errorPending = Data() } else { job.pending = Data() }
        for byte in data {
            if byte == 10 {
                if !discarding, !pending.isEmpty { collectLine(pending, job: job, isError: isError) }
                pending.removeAll(keepingCapacity: true)
                discarding = false
            } else if !discarding {
                if pending.count < cap { pending.append(byte) }
                else {
                    // Never expose a fragment whose secret prefix may have been dropped.
                    if (isError || job.result.client == "gemini"),
                       (job.result.client == "gemini"
                        ? geminiRefusal(String(decoding: pending, as: UTF8.self))
                        : refusalMessage(String(decoding: pending, as: UTF8.self))) != nil {
                        job.blockedMessage = job.result.client == "gemini"
                            ? "Approval/interaction refusal in overlong line (message truncated)"
                            : "Approval/interaction refusal in overlong stderr line (message truncated)"
                    }
                    pending.removeAll(keepingCapacity: true)
                    discarding = true
                    if isError { job.result.stderrTruncated = true }
                    else { job.result.malformedEvents += 1; job.result.stdoutTruncated = true }
                    appendSafe("[overlong line omitted]", job: job, isError: isError)
                }
            }
        }
        if isError { job.errorPending = pending; job.discardingErrorLine = discarding }
        else { job.pending = pending; job.discardingLine = discarding }
    }

    private func collectLine(_ data: Data, job: Job, isError: Bool) {
        let text = String(decoding: data, as: UTF8.self)
        recordApproval(data, job: job)
        if isError {
            if let refusal = refusalMessage(text) { job.blockedMessage = bounded(refusal) }
        } else if job.result.client != "gemini" { parse(data, job: job) }
        if job.result.client == "gemini",
           (try? JSONSerialization.jsonObject(with: data)) == nil,
           let refusal = geminiRefusal(text) {
            job.blockedMessage = bounded(refusal)
        }
        appendSafe(text, job: job, isError: isError)
    }

    private func appendSafe(_ text: String, job: Job, isError: Bool) {
        let safe = Data((FloatRedact.redact(text) + "\n").utf8)
        if isError {
            job.errors.append(safe); job.errors = Data(job.errors.suffix(cap))
        } else {
            job.output.append(safe); job.output = Data(job.output.suffix(cap))
        }
    }

    private func refusalMessage(_ text: String) -> String? {
        let lower = text.lowercased()
        let markers = ["requires approval", "approval required", "approval_required", "approval policy",
                       "requires interaction", "interactive input", "unsupported interaction", "not a terminal"]
        return markers.contains(where: lower.contains) ? text : nil
    }

    // Exact CLI event names are unverified; inspect nested objects without interpreting decisions.
    private func isApprovalEvent(_ value: Any) -> Bool {
        if let object = value as? [String: Any] {
            for (key, value) in object {
                let field = key.lowercased()
                if ["decision", "approved", "denied"].contains(field) { return true }
                if field == "type", let type = value as? String,
                   ["approval", "review", "guardian"].contains(where: type.lowercased().contains) { return true }
                if isApprovalEvent(value) { return true }
            }
        } else if let array = value as? [Any] {
            return array.contains(where: isApprovalEvent)
        }
        return false
    }

    /// The action itself, verbatim, without its (possibly page-sized) result payload.
    private func actionRecord(_ object: Any) -> String? {
        guard let event = object as? [String: Any], event["type"] as? String == "item.completed",
              let item = event["item"] as? [String: Any], let type = item["type"] as? String,
              Self.actionItemTypes.contains(type) else { return nil }
        var action = item
        action.removeValue(forKey: "result")
        action.removeValue(forKey: "aggregated_output")
        let row: [String: Any] = ["type": "item.completed", "item": action]
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func recordApproval(_ data: Data, job: Job) {
        guard job.result.kind == "browse", let object = try? JSONSerialization.jsonObject(with: data) else { return }
        let raw: String
        if isApprovalEvent(object) { raw = String(decoding: data, as: UTF8.self) }
        else if let action = actionRecord(object) { raw = action }
        else { return }
        job.result.approvalCount += 1
        let line = FloatRedact.redact(raw)
        // Keep complete redacted lines, newest first in retention priority, in arrival order.
        guard line.utf8.count <= cap else { return }
        job.result.approvals.append(line)
        job.approvalBytes += line.utf8.count
        while job.approvalBytes > cap || job.result.approvals.count > 256 {
            job.approvalBytes -= job.result.approvals.removeFirst().utf8.count
        }
    }

    private func geminiRefusal(_ text: String) -> String? {
        if let refusal = refusalMessage(text) { return refusal }
        let lower = text.lowercased()
        let markers = ["permission denied", "permission required", "permission request", "permission prompt",
                       "tool denied", "tool call denied", "shell denied", "not allowed", "do you want to allow", "permission_denied"]
        return markers.contains(where: lower.contains) ? text : nil
    }

    private func parseGeminiDocument(_ job: Job) {
        if !job.geminiOverflow,
           (try? JSONSerialization.jsonObject(with: job.geminiJSON)) is [String: Any] {
            parseGemini(job.geminiJSON, job: job)
        } else {
            for line in job.geminiJSON.split(separator: 10) { parseGemini(Data(line), job: job) }
            if job.geminiOverflow { job.result.malformedEvents += 1 }
        }
        job.geminiJSON = Data()
    }

    // Candidate JSON fields only: installed help documents formats, not the result schema.
    private func parseGemini(_ data: Data, job: Job) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            job.result.malformedEvents += 1; return
        }
        let message = object["message"] as? String ?? (object["error"] as? [String: Any])?["message"] as? String
            ?? object["error"] as? String
        if let text = object["result"] as? String ?? object["response"] as? String {
            job.result.finalMessage = bounded(text)
        }
        if let message, let refusal = geminiRefusal(message) { job.blockedMessage = bounded(refusal) }
        if let denials = object["permission_denials"] as? [Any], !denials.isEmpty {
            job.blockedMessage = bounded(message ?? String(decoding: data, as: UTF8.self))
        }
        // Verified shape (agy 1.5.23 json): {"status":"SUCCESS","response":...}.
        if let status = object["status"] as? String, status != "SUCCESS", job.blockedMessage == nil {
            job.eventFailure = bounded(message ?? "Antigravity status: \(status)")
        }
        if object["is_error"] as? Bool == true || object["error"] != nil {
            job.eventFailure = bounded(message ?? "Antigravity reported an error")
        }
    }

    private func parse(_ data: Data, job: Job) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { job.result.malformedEvents += 1; return }
        if job.result.client == "codex", job.result.threadID == nil, type == "thread.started",
           let threadID = object["thread_id"] as? String,
           threadID.range(of: "[0-9a-fA-F-]{8,64}", options: .regularExpression) == threadID.startIndex..<threadID.endIndex {
            job.result.threadID = threadID
        }
        if type == "item.completed", let item = object["item"] as? [String: Any],
           item["type"] as? String == "agent_message", let text = item["text"] as? String {
            job.result.finalMessage = bounded(text)
        }
        let error = object["error"] as? [String: Any]
        let item = object["item"] as? [String: Any]
        let itemError = item?["error"] as? [String: Any]
        let message = object["message"] as? String ?? error?["message"] as? String
            ?? object["error"] as? String ?? itemError?["message"] as? String
            ?? item?["message"] as? String ?? object["reason"] as? String
        let diagnostic = message ?? item?["aggregated_output"] as? String
        if let diagnostic, let refusal = refusalMessage(diagnostic) { job.blockedMessage = bounded(refusal) }
        if type == "approval_required" || type == "unsupported_interaction" {
            job.blockedMessage = bounded(message ?? type)
        }
        if type == "error" || type == "turn.failed" || item?["type"] as? String == "error" {
            job.eventFailure = bounded(message ?? type)
        }
    }
}

/// Called only behind FloatControllerTools' authenticated controller gate.
enum FloatClientExecTools {
    /// `caller`: the authenticated caller (controller pane ID or `api:<id>`); it labels the prompt in memory.
    static func run(tool: String, args: [String: Any], jobs: FloatClientJobs = .shared, caller: String? = nil)
        -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        do {
            let snapshot: FloatClientJobs.Snapshot
            if tool == "client_exec_start" {
                guard let client = args["client"] as? String, let prompt = args["prompt"] as? String else {
                    throw FloatClientJobs.InputError.invalid("client and prompt are required")
                }
                if let value = args["cwd"], !(value is String) {
                    throw FloatClientJobs.InputError.invalid("cwd must be a string")
                }
                let cwd = args["cwd"] as? String
                if let value = args["timeout_seconds"],
                   !(value is NSNumber) || CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() {
                    throw FloatClientJobs.InputError.invalid("timeout_seconds must be a number")
                }
                if let kind = args["kind"], !(kind is String) {
                    throw FloatClientJobs.InputError.invalid("kind must be code or browse")
                }
                snapshot = try jobs.start(client: client, cwd: cwd, prompt: prompt,
                                          timeout: (args["timeout_seconds"] as? NSNumber)?.doubleValue,
                                          kind: args["kind"] as? String ?? "code", caller: caller)
            } else {
                guard let id = args["job_id"] as? String,
                      let found = tool == "client_exec_cancel" ? jobs.cancel(id) : jobs.status(id) else {
                    throw FloatClientJobs.InputError.invalid("Unknown job_id")
                }
                snapshot = found
            }
            return .success(.init(text: snapshot.json))
        } catch FloatClientJobs.InputError.invalid(let message) {
            // Our own fixed refusal texts.
            return .failure(.init(message: message))
        } catch {
            // Fixed text: a system error's description can carry file paths.
            return .failure(.init(message: "Could not start or read the job"))
        }
    }
}
