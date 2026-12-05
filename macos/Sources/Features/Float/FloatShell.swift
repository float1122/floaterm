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

    private static var cachedLoginPath: String?

    /// PATH of the user's interactive login shell (what pane shells end up with), cached by `warmUp()`;
    /// nil until that lookup has finished. Read only, never runs a shell.
    static var loginShellPath: String? {
        lock.lock()
        defer { lock.unlock() }
        return cachedLoginPath
    }

    /// Call once at launch (off main). Asks an interactive login shell once for its PATH (kept for the exec
    /// job launcher check) and, when no fixed folder holds claude, for the claude folder.
    static func warmUp() {
        DispatchQueue.global(qos: .utility).async {
            let lookup = lookupWithLoginShell()
            let found = firstDirectory(home: NSHomeDirectory(), containing: { FileManager.default.isExecutableFile(atPath: $0) })
                ?? lookup.directory
            lock.lock()
            cachedDirectory = found
            if let path = lookup.path { cachedLoginPath = path }
            lock.unlock()
            logger.notice("claude directory: \(found ?? "not found", privacy: .public)")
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
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return (nil, nil) }
        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + lookupTimeout, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        return parseLoginShellOutput(String(decoding: data, as: UTF8.self))
    }
}
