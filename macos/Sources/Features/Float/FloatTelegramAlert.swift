import Darwin
import Foundation
import OSLog

/// Owner-facing alert lines. Names and pane labels only: no session IDs, tokens, emails or paths beyond a folder name.
enum FloatTelegramAlertText {
    static func authExpired(account: String, pane: String?) -> String {
        let location = pane.map { " (패널: \($0))" } ?? ""
        return "[Floaterm] \(account) 로그인이 풀렸어. 재로그인이 필요해\(location)"
    }

    /// The /login expired but the account's 1-year token keeps the same session running. No account switch.
    static func authTokenFallback(account: String, pane: String?) -> String {
        let location = pane.map { " (패널: \($0))" } ?? ""
        return "[Floaterm] \(account) /login이 만료돼서 1년짜리 토큰으로 이어서 실행 중이야. 계정은 그대로 둠. 클라우드 기능은 재로그인 전까지 안 될 수 있어\(location)"
    }

    static func resumeFailed(pane: String, afterSwitch: Bool) -> String {
        if afterSwitch {
            return "[Floaterm] \(pane) 계정 전환 뒤 Claude가 다시 안 켜졌어. 확인 필요"
        }
        return "[Floaterm] \(pane) Claude가 비정상 종료한 뒤 다시 안 켜졌어. 확인 필요"
    }

    static func trustRequired(pane: String) -> String {
        "[Floaterm] \(pane) 계정 전환 뒤 폴더 신뢰 확인이 필요해"
    }

    /// One Claude session runs in several panes. Nothing is stopped automatically.
    static func sessionDuplicate(panes: [String]) -> String {
        "[Floaterm] 같은 Claude 세션이 패널 \(panes.count)개에서 동시에 돌고 있어 (패널: \(panes.joined(separator: ", "))). 자동으로 끄지 않았어 — 하나를 /exit 해줘"
    }

    /// The pane's Claude session name, else its folder name. Never the full path.
    static func paneLabel(sessionName: String?, cwd: String?) -> String? {
        if let sessionName, !sessionName.isEmpty { return sessionName }
        guard let cwd, !cwd.isEmpty else { return nil }
        let folder = (cwd as NSString).lastPathComponent
        return folder.isEmpty ? nil : folder
    }
}

/// One alert per key per window. Keys are "kind|target".
struct FloatAlertDedupe {
    static let window: TimeInterval = 30 * 60

    private var lastSent: [String: Date] = [:]

    mutating func shouldSend(key: String, now: Date) -> Bool {
        if let last = lastSent[key], now.timeIntervalSince(last) < Self.window { return false }
        lastSent[key] = now
        return true
    }
}

/// Sends one alert line to the owner through the floaterm-alert relay (`floaterm-alert send`, message on STDIN only).
/// Main thread for `send`; the process runs on a background queue. Tests inject `run`.
final class FloatTelegramAlert {
    static let shared = FloatTelegramAlert(
        // Any executable that takes `send` and reads the message on STDIN (e.g. a Telegram bot script).
        binary: ProcessInfo.processInfo.environment["FLOATTERM_ALERT_BIN"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/floaterm-alert"),
        run: FloatTelegramAlert.launch)

    private static let logger = Logger(subsystem: "do.float.term", category: "alert")

    let binary: URL
    private let run: (URL, String) -> Void
    private var dedupe = FloatAlertDedupe()

    init(binary: URL, run: @escaping (URL, String) -> Void) {
        self.binary = binary
        self.run = run
    }

    /// True when the message was handed to the runner. Skips (with a log) when the binary is missing or the alert was sent recently.
    @discardableResult
    func send(kind: String, target: String, paneID: String, message: String, now: Date = Date()) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            Self.logger.notice("floaterm-alert not found; alert skipped kind=\(kind, privacy: .public)")
            return false
        }
        guard dedupe.shouldSend(key: kind + "|" + target, now: now) else { return false }
        FloatEvents.record("alert_sent", paneID: paneID, fields: ["kind": kind, "target": target])
        run(binary, message)
        return true
    }

    /// How the relay is started. The app has no shell PATH, so a `#!/usr/bin/env node` script would exit 127.
    struct LaunchPlan: Equatable {
        let executable: URL
        let arguments: [String]
        let environment: [String: String]
        /// The script wants node but none of `nodeCandidates` exists; it is run directly and will likely fail.
        let nodeMissing: Bool
    }

    static let nodeCandidates = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
    static let childPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

    /// Pure: a node script runs as `<node> <script> send`, anything else as `<binary> send`. The message is never an argument.
    static func launchPlan(binary: URL, shebang: String?, isExecutable: (String) -> Bool) -> LaunchPlan {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = childPath
        let wantsNode = shebang.flatMap(shebangInterpreter) == "node"
        guard wantsNode else {
            return LaunchPlan(executable: binary, arguments: ["send"], environment: environment, nodeMissing: false)
        }
        guard let node = nodeCandidates.first(where: isExecutable) else {
            return LaunchPlan(executable: binary, arguments: ["send"], environment: environment, nodeMissing: true)
        }
        return LaunchPlan(executable: URL(fileURLWithPath: node), arguments: [binary.path, "send"],
                          environment: environment, nodeMissing: false)
    }

    /// The interpreter's name in a `#!` line: the last path component of the first word, or for `env`
    /// the first word after it that is not an option (`#!/usr/bin/env -S node` → "node"). Nil for no shebang.
    static func shebangInterpreter(_ line: String) -> String? {
        guard line.hasPrefix("#!") else { return nil }
        let words = line.dropFirst(2).split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let first = words.first else { return nil }
        let name = (first as NSString).lastPathComponent
        guard name == "env" else { return name }
        return words.dropFirst().first { !$0.hasPrefix("-") }.map { ($0 as NSString).lastPathComponent }
    }

    /// The first line of `url` when it starts with `#!`, read from at most 256 bytes.
    static func shebang(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 256),
              let text = String(data: data, encoding: .utf8), text.hasPrefix("#!") else { return nil }
        return text.split(separator: "\n", maxSplits: 1).first.map(String.init)
    }

    /// Runs `floaterm-alert send` off the main thread. The message is written to STDIN; it never reaches argv.
    static func launch(_ binary: URL, _ message: String) {
        DispatchQueue.global(qos: .utility).async {
            let plan = launchPlan(binary: binary, shebang: shebang(of: binary)) {
                FileManager.default.isExecutableFile(atPath: $0)
            }
            if plan.nodeMissing {
                logger.error("node not found for floaterm-alert; tried \(nodeCandidates.joined(separator: ","), privacy: .public)")
            }
            let process = Process()
            process.executableURL = plan.executable
            process.arguments = plan.arguments
            process.environment = plan.environment
            let input = Pipe()
            process.standardInput = input
            do {
                try process.run()
            } catch {
                logger.error("floaterm-alert did not start: \(error.localizedDescription, privacy: .public)")
                return
            }
            let writer = input.fileHandleForWriting
            // A relay that exits early must not signal FloatTerm; the write just fails.
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? writer.write(contentsOf: Data(message.utf8))
            try? writer.close()
            process.waitUntilExit()
            if process.terminationStatus != 0 {
                logger.error("floaterm-alert exited with status \(process.terminationStatus, privacy: .public)")
            }
        }
    }
}
