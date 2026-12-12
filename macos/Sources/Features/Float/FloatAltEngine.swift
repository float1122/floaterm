import Darwin
import Foundation
import OSLog

/// Owner-authored alternate engine configuration.
enum FloatAltEngine {
    struct Engine: Codable, Equatable {
        var name: String
        var summary: String
        var howTo: String
        var statusCommand: String?
        var enabled: Bool
        var attachArgv: [String]?
        var jobArgv: [String]?
        var verifyArgv: [String]?

        var isValid: Bool {
            (1...40).contains(name.count) && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && summary.count <= 120 && howTo.count <= 600 && (statusCommand?.count ?? 0) <= 200
        }
    }

    struct Suggestion: Equatable {
        var reset: Date?
        var sentAt: Date
    }

    enum ConfigError: LocalizedError {
        case invalidEntry
        case unsafeFile
        case unconfirmed
        case invalidExecutable
        case invalidArgument

        var errorDescription: String? {
            switch self {
            case .invalidEntry: "alt_engine_invalid_config"
            case .unsafeFile: "alt_engine_unsafe_file"
            case .unconfirmed: "alt_engine_unconfirmed: 엔진 설정이 바뀌었어. 설정 ▸ 대체 엔진에서 확인해줘"
            case .invalidExecutable: "alt_engine_invalid_executable"
            case .invalidArgument: "alt_engine_invalid_argument"
            }
        }
    }

    static let lowRemaining = 10
    static let windowDuration: TimeInterval = 5 * 60 * 60
    private static let logger = Logger(subsystem: "do.float.term", category: "alt-engine")
    static var file: URL { FloatPeerPaths.configDirectory.appendingPathComponent("alt-engines.json") }

    private static let placeholders = try! NSRegularExpression(pattern: #"\{[^{}]*\}"#)

    /// Substitutions are single-pass. A value inserted for a placeholder is kept verbatim.
    static func substituteArgv(_ argv: [String], folder: String, ticket: String? = nil) -> [String] {
        argv.map { argument in
            let original = argument as NSString
            let result = NSMutableString(string: argument)
            for match in placeholders.matches(in: argument, range: NSRange(location: 0, length: original.length)).reversed() {
                switch original.substring(with: match.range) {
                case "{folder}": result.replaceCharacters(in: match.range, with: folder)
                case "{ticket}":
                    if let ticket { result.replaceCharacters(in: match.range, with: ticket) }
                default: break
                }
            }
            return result as String
        }
    }

    static func renderArgv(_ argv: [String], folder: String, ticket: String? = nil) throws -> [String] {
        let rendered = substituteArgv(argv, folder: folder, ticket: ticket)
        guard !rendered.contains(where: { $0.utf8.contains(0) }) else { throw ConfigError.invalidArgument }
        var info = stat()
        guard let executable = rendered.first, executable.hasPrefix("/"),
              stat(executable, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              access(executable, X_OK) == 0 else { throw ConfigError.invalidExecutable }
        return rendered
    }

    static func load(from url: URL = file) -> [Engine] {
        do {
            return try loadChecked(from: url)
        } catch {
            logger.error("Could not read alternate engine config")
            return []
        }
    }

    /// Checks and reads the same open file, even if its path is concurrently replaced.
    static func loadChecked(from url: URL = file) throws -> [Engine] {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return [] }
            throw ConfigError.unsafeFile
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid() else { throw ConfigError.unsafeFile }
        guard let data = try handle.readToEnd(),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = root["engines"] as? [Any] else { throw ConfigError.invalidEntry }
        return entries.compactMap { entry in
            do {
                let data = try JSONSerialization.data(withJSONObject: entry, options: .fragmentsAllowed)
                let engine = try JSONDecoder().decode(Engine.self, from: data)
                guard engine.isValid else {
                    logger.error("Skipping invalid alternate engine entry")
                    return nil
                }
                return engine
            } catch {
                logger.error("Skipping malformed alternate engine entry")
                return nil
            }
        }
    }

    static func save(_ engines: [Engine], to url: URL = file) throws {
        guard engines.allSatisfy(\.isValid) else { throw ConfigError.invalidEntry }
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { throw ConfigError.unsafeFile }
        } else if errno != ENOENT {
            throw ConfigError.unsafeFile
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        struct Config: Encodable { let engines: [Engine] }
        // Set permissions before rename so even the temporary file is owner-only.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".alt-engines-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                                            attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        try JSONEncoder().encode(Config(engines: engines)).write(to: temporary)
        guard rename(temporary.path, url.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    static func instructions(engines: [Engine]) -> String {
        let enabled = engines.filter(\.enabled)
        guard !enabled.isEmpty else { return "" }
        let labels = enabled.map { oneLine($0.name) + " — " + oneLine($0.summary) }.joined(separator: "; ")
        return "\nAlternate engine available when tokens/limits run low: \(labels). Call alt_engine_info for how to use it; ask the owner/controller before switching."
    }

    static func oneLine(_ text: String) -> String {
        text.components(separatedBy: .controlCharacters).joined(separator: " ")
    }

    /// Pure decision: unknown quotas never count as available capacity.
    static func shouldAsk(remaining: Int?, others: [Int?], hasEngines: Bool,
                          reset: Date?, previous: Suggestion?, now: Date) -> Bool {
        guard hasEngines, let remaining, remaining <= lowRemaining,
              !others.compactMap({ $0 }).contains(where: { $0 > lowRemaining }) else { return false }
        guard let previous else { return true }
        if let reset, let old = previous.reset { return reset != old }
        return now.timeIntervalSince(previous.sentAt) >= windowDuration
    }

    static func info(engines: [Engine], status: Bool = false, run: (String) -> String) -> String {
        let rows: [[String: String]] = engines.filter(\.enabled).map { engine in
            var row = ["name": engine.name, "summary": engine.summary, "howTo": engine.howTo]
            if status, let command = engine.statusCommand, !command.isEmpty { row["status"] = run(command) }
            return row
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["engines": rows], options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Drain continuously with bounded memory; never wait for EOF from a background child.
    static func statusOutput(command: String, timeout: TimeInterval = 10,
                             redact: (String) -> String = { $0 }) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let reader = pipe.fileHandleForReading
        var bytes = Data()
        do { try process.run() } catch { return "Status command could not start." }
        let descriptor = reader.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false
        while true {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = read(descriptor, &buffer, buffer.count)
            if count > 0 {
                bytes.append(contentsOf: buffer.prefix(count))
                bytes = Data(bytes.suffix(8192))
            }
            if Date() >= deadline { timedOut = process.isRunning; break }
            if !process.isRunning && count <= 0 { break }
            if count <= 0 { Thread.sleep(forTimeInterval: 0.01) }
        }
        if timedOut {
            terminateTree(process.processIdentifier)
        }
        try? reader.close()
        try? pipe.fileHandleForWriting.close()
        let masked = redact(String(decoding: bytes, as: UTF8.self))
        let prefix = timedOut ? "Status command timed out.\n" : ""
        return prefix + boundedOutput(masked, maxBytes: 4096 - prefix.utf8.count, maxLines: timedOut ? 19 : 20)
    }

    /// Stop parents before enumerating so a waiting shell cannot launch its next command.
    static func terminateTree(_ root: pid_t) {
        var visited = Set<pid_t>()
        func stop(_ pid: pid_t) {
            guard pid > 1, visited.insert(pid).inserted else { return }
            _ = kill(pid, SIGSTOP)
            // proc_listchildpids returns a PID count, not a byte count (see FloatProcessTable.children).
            let needed = proc_listchildpids(pid, nil, 0)
            if needed > 0 {
                var children = [pid_t](repeating: 0, count: Int(needed) + 32)
                let count = children.withUnsafeMutableBytes { buffer in
                    proc_listchildpids(pid, buffer.baseAddress, Int32(buffer.count))
                }
                if count > 0 {
                    for child in children.prefix(min(Int(count), children.count)) where child > 1 {
                        stop(child)
                    }
                }
            }
            _ = kill(pid, SIGKILL)
        }
        stop(root)
    }

    static func boundedOutput(_ text: String, maxBytes: Int = 4096, maxLines: Int = 20) -> String {
        var output = text.split(separator: "\n", omittingEmptySubsequences: false).suffix(maxLines).joined(separator: "\n")
        while output.utf8.count > maxBytes { output.removeFirst() }
        return output
    }
}
