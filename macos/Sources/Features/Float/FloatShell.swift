import Foundation
import OSLog

/// Makes `claude` findable for the scripts FloatTerm runs through `/bin/zsh -l`.
/// A GUI launch (launchd, after a self-update) has a minimal PATH, and the
/// PATH export that puts ~/.local/bin on it lives in ~/.zshrc, which `zsh -l`
/// does not read. So the directory is resolved once and prepended explicitly.
enum FloatShell {
    private static let logger = Logger(subsystem: "do.float.term", category: "shell")
    private static let lookupTimeout: TimeInterval = 5

    /// Where Claude Code's launcher usually lives, most specific first.
    static func candidateDirectories(home: String) -> [String] {
        [
            "\(home)/.local/bin",
            "\(home)/.claude/local",
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
    }

    /// First candidate that has an executable `claude`. Pure file checks.
    static func firstDirectory(home: String, containing isExecutable: (String) -> Bool) -> String? {
        candidateDirectories(home: home).first { isExecutable("\($0)/claude") }
    }

    /// Prepends `export PATH=<dir>:"$PATH";` to a script. Without a directory the script is returned as is.
    static func prefixed(script: String, directory: String?) -> String {
        guard let directory else { return script }
        return "export PATH=\(FloatClaudeBridge.shellQuoted(directory)):\"$PATH\"; \(script)"
    }

    /// Process environment with the directory first on PATH.
    static func environment(_ base: [String: String], directory: String?) -> [String: String] {
        guard let directory else { return base }
        var env = base
        let current = base["PATH"] ?? ""
        env["PATH"] = current.isEmpty ? directory : "\(directory):\(current)"
        return env
    }

    private static let lock = NSLock()
    private static var cachedDirectory: String?

    /// Resolved claude directory. Synchronous file checks first; the slow
    /// login-shell lookup only runs from `warmUp()` in the background.
    static var claudeDirectory: String? {
        lock.lock()
        defer { lock.unlock() }
        if let cachedDirectory { return cachedDirectory }
        return firstDirectory(home: NSHomeDirectory(), containing: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    /// The login-shell PATH. Used only by the exec code-job launcher-folder check
    /// (`FloatClientJobs.launcherSearchPath`), which refuses code jobs while it is unknown.
    static let loginPath = FloatLoginPathCache(lookup: { lookupWithLoginShell().path })

    /// PATH of the user's interactive login shell (what pane shells end up with), once a lookup has
    /// succeeded; nil while unknown (not loaded yet, or the lookup failed or timed out). Never runs a shell.
    static var loginShellPath: String? { loginPath.path }

    /// Starts a new login-shell PATH lookup in the background unless one is running or the PATH is known.
    static func refreshLoginPathIfNeeded() { loginPath.refreshIfNeeded() }

    /// Off main. Asks an interactive login shell for its PATH (for the exec code-job launcher check) and,
    /// when no fixed folder holds claude, for the claude folder. Runs at launch and on onboarding re-checks.
    static func warmUp() {
        loginPath.beginExternalLookup()
        DispatchQueue.global(qos: .utility).async {
            let lookup = lookupWithLoginShell()
            let found = firstDirectory(home: NSHomeDirectory(), containing: { FileManager.default.isExecutableFile(atPath: $0) })
                ?? lookup.directory
            lock.lock()
            cachedDirectory = found
            lock.unlock()
            loginPath.record(lookup.path)
            logger.notice("claude directory: \(found ?? "not found", privacy: .public)")
            if lookup.path == nil { logger.error("login shell PATH lookup failed or timed out; code jobs refused until it succeeds") }
        }
    }

    /// Marks the PATH line in the login-shell lookup output.
    static let loginPathMarker = "FLOATTERM_LOGIN_PATH="

    /// Pure: the claude folder (from the last plain line, an absolute `command -v` answer) and the PATH
    /// (from the last marker line) in the login-shell lookup output. Other lines (rc noise) are ignored.
    static func parseLoginShellOutput(_ text: String) -> (directory: String?, path: String?) {
        let lines = text.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }
        let path = lines.last { $0.hasPrefix(loginPathMarker) }.map { String($0.dropFirst(loginPathMarker.count)) }
        let answer = lines.last { !$0.hasPrefix(loginPathMarker) } ?? ""
        let directory = answer.hasPrefix("/") ? (answer as NSString).deletingLastPathComponent : nil
        return (directory, path.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// Resolve client launchers like Claude, then let the pane's login shell use command -v.
    static func clientDirectory(_ executable: String) -> String? {
        firstClientDirectory(executable, home: NSHomeDirectory(),
                             path: ProcessInfo.processInfo.environment["PATH"] ?? "",
                             isExecutable: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    /// Pure: system locations first, then absolute PATH entries (empty and relative entries would
    /// resolve against the current folder), and the user-writable `~/.local/bin` only last.
    static func firstClientDirectory(_ executable: String, home: String, path: String,
                                     isExecutable: (String) -> Bool) -> String? {
        clientSearchDirectories(home: home, path: path).first { isExecutable($0 + "/" + executable) }
    }

    /// Pure: every folder `firstClientDirectory` searches, in search order.
    static func clientSearchDirectories(home: String, path: String) -> [String] {
        let local = home + "/.local/bin"
        return ["/opt/homebrew/bin", "/usr/local/bin"]
            + path.components(separatedBy: ":").filter { $0.hasPrefix("/") && $0 != local && $0 != local + "/" }
            + [local]
    }

    private static func lookupWithLoginShell() -> (directory: String?, path: String?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lic", "command -v claude; print -r -- \"\(loginPathMarker)$PATH\""]
        process.standardError = FileHandle.nullDevice
        guard let result = runCollectingOutput(process, timeout: lookupTimeout) else { return (nil, nil) }
        return loginLookupResult(output: String(decoding: result.output, as: UTF8.self), timedOut: result.timedOut)
    }

    /// Runs `process` with stdout on a pipe and collects it until the process itself exits; past `timeout`
    /// it is terminated (`timedOut` is then true). Nil when it cannot start. It waits for the process, never
    /// for end-of-file: a daemon started from an rc file (ssh-agent, gpg-agent) inherits stdout and can hold
    /// the pipe open forever, which used to leave the login PATH `loading` for good. The pipe is read while
    /// the process runs, so output larger than the pipe buffer never blocks it.
    static func runCollectingOutput(_ process: Process, timeout: TimeInterval) -> (output: Data, timedOut: Bool)? {
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try process.run() } catch { return nil }
        let reader = pipe.fileHandleForReading
        defer { try? reader.close() }
        let fd = reader.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var output = Data()
        let size = 16_384
        var buffer = [UInt8](repeating: 0, count: size)
        /// Reads what is in the pipe now; true at end-of-file.
        func drain() -> Bool {
            while true {
                let count = read(fd, &buffer, size)
                if count > 0 { output.append(buffer, count: count); continue }
                if count < 0 && errno == EINTR { continue }
                return count == 0
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        var terminatedAt: Date?
        var killed = false
        var atEnd = false
        while process.isRunning {
            if atEnd {
                usleep(100_000)
            } else {
                var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                _ = poll(&poller, 1, 100)
                atEnd = drain()
            }
            if let terminatedAt {
                // An interactive shell may ignore SIGTERM; it must still end so the lookup can be retried.
                if !killed && Date().timeIntervalSince(terminatedAt) >= 1 {
                    kill(process.processIdentifier, SIGKILL)
                    killed = true
                }
            } else if Date() >= deadline {
                process.terminate()
                terminatedAt = Date()
            }
        }
        // Exited: everything it wrote is already in the pipe; whoever still holds the pipe is ignored.
        if !atEnd { _ = drain() }
        process.waitUntilExit()
        return (output, process.terminationReason == .uncaughtSignal)
    }

    /// Pure: the lookup answer. A shell stopped by a signal (the timeout) never yields a PATH, since its
    /// output may be cut short; its claude folder answer is still used.
    static func loginLookupResult(output: String, timedOut: Bool) -> (directory: String?, path: String?) {
        let parsed = parseLoginShellOutput(output)
        return (parsed.directory, timedOut ? nil : parsed.path)
    }
}

/// The login-shell PATH, fail-closed: `path` is nil until a lookup succeeds. A failed or timed-out lookup
/// leaves it unknown and can be retried (`refreshIfNeeded`); a known PATH is kept and not looked up again.
final class FloatLoginPathCache: @unchecked Sendable {
    enum State: Equatable { case unknown, loading, loaded(String), failed }

    private let lock = NSLock()
    private var current: State = .unknown
    private let lookup: @Sendable () -> String?
    private let run: @Sendable (@escaping @Sendable () -> Void) -> Void

    init(lookup: @escaping @Sendable () -> String?,
         run: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = {
             DispatchQueue.global(qos: .utility).async(execute: $0)
         }) {
        self.lookup = lookup
        self.run = run
    }

    var state: State { lock.lock(); defer { lock.unlock() }; return current }

    var path: String? {
        guard case .loaded(let path) = state else { return nil }
        return path
    }

    /// Starts a lookup when the PATH is unknown or the last lookup failed; false when one is running or
    /// the PATH is already known.
    @discardableResult func refreshIfNeeded() -> Bool {
        lock.lock()
        switch current {
        case .loading, .loaded:
            lock.unlock()
            return false
        case .unknown, .failed:
            current = .loading
            lock.unlock()
        }
        run { [self] in record(lookup()) }
        return true
    }

    /// A lookup started elsewhere (`FloatShell.warmUp`) is running; it reports through `record`.
    func beginExternalLookup() {
        lock.lock(); defer { lock.unlock() }
        if case .loaded = current { return }
        current = .loading
    }

    /// A lookup answer: a non-empty PATH is kept; nil or empty marks a failure unless a PATH is already known.
    func record(_ path: String?) {
        lock.lock(); defer { lock.unlock() }
        if let path, !path.isEmpty {
            current = .loaded(path)
        } else if case .loaded = current {
            return
        } else {
            current = .failed
        }
    }
}
