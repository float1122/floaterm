import Darwin
import Foundation
import OSLog

/// Owner-authored instructions only. Registration never launches an engine.
enum FloatAltEngine {
    struct Engine: Codable, Equatable {
        var name: String
        var summary: String
        var howTo: String
        var statusCommand: String?
        var enabled: Bool

        var isValid: Bool {
            (1...40).contains(name.count) && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && summary.count <= 120 && howTo.count <= 600 && (statusCommand?.count ?? 0) <= 200
        }
    }

    struct Suggestion: Equatable {
        var reset: Date?
        var sentAt: Date
    }

    enum ConfigError: Error { case invalidEntry }

    static let lowRemaining = 10
    static let windowDuration: TimeInterval = 5 * 60 * 60
    private static let logger = Logger(subsystem: "do.float.term", category: "alt-engine")
    static var file: URL { FloatPeerPaths.configDirectory.appendingPathComponent("alt-engines.json") }

    static func load(from url: URL = file) -> [Engine] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            let data = try Data(contentsOf: url)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entries = root["engines"] as? [Any] else {
                logger.error("Invalid alternate engine config")
                return []
            }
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
        } catch {
            logger.error("Could not read alternate engine config: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    static func save(_ engines: [Engine], to url: URL = file) throws {
        guard engines.allSatisfy(\.isValid) else { throw ConfigError.invalidEntry }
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

    static func info(engines: [Engine], status: Bool = false,
                     run: (String) -> String = { statusOutput(command: $0) }) -> String {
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
    private static func terminateTree(_ root: pid_t) {
        var visited = Set<pid_t>()
        func stop(_ pid: pid_t) {
            guard pid > 1, visited.insert(pid).inserted else { return }
            _ = kill(pid, SIGSTOP)
            let needed = proc_listchildpids(pid, nil, 0)
            if needed > 0 {
                var children = [pid_t](repeating: 0, count: Int(needed) / MemoryLayout<pid_t>.size + 32)
                let bytes = children.withUnsafeMutableBytes { buffer in
                    proc_listchildpids(pid, buffer.baseAddress, Int32(buffer.count))
                }
                if bytes > 0 {
                    for child in children.prefix(Int(bytes) / MemoryLayout<pid_t>.size) where child > 1 {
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
