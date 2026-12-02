import Foundation
import OSLog

/// Registers the `floatterm-browser` MCP server with Claude Code (user scope)
/// for the default login and every profile, using Claude's own CLI so its
/// config file locking is respected.
enum FloatMCPRegistration {
    static let serverName = "floatterm-browser"
    private static let logger = Logger(subsystem: "do.float.term", category: "mcp")
    private static let shellTimeout: TimeInterval = 30

    static var helperURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/floatterm-mcp")
    }

    static var helperExists: Bool {
        FileManager.default.isExecutableFile(atPath: helperURL.path)
    }

    /// Runs in the background; `completion` gets a short per-login report on main.
    static func register(completion: @escaping (String) -> Void) {
        register { _, report in completion(report) }
    }

    /// Same, with whether every login succeeded.
    static func register(result: @escaping (_ ok: Bool, _ report: String) -> Void) {
        run(script: { quote in
            "claude mcp remove --scope user \(serverName) >/dev/null 2>&1; claude mcp add --scope user \(serverName) -- \(quote(helperURL.path))"
        }, verb: "등록", completion: result)
    }

    static func unregister(completion: @escaping (String) -> Void) {
        unregister { _, report in completion(report) }
    }

    static func unregister(result: @escaping (_ ok: Bool, _ report: String) -> Void) {
        run(script: { _ in "claude mcp remove --scope user \(serverName)" }, verb: "해제", completion: result)
    }

    private static func run(script: @escaping ((String) -> String) -> String, verb: String,
                            completion: @escaping (_ ok: Bool, _ report: String) -> Void) {
        guard helperExists else {
            return completion(false, "브라우저 도구 파일이 앱에 없어 (\(helperURL.path)). float/build.sh 로 다시 빌드해줘.")
        }
        let profiles = FloatProfileStore.shared.all
        DispatchQueue.global(qos: .utility).async {
            var lines: [String] = []
            var ok = true
            for profile in profiles {
                try? FloatProfileStore.shared.prepare(profile)
                var env = ProcessInfo.processInfo.environment
                env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
                if let dir = profile.configDirectory { env["CLAUDE_CONFIG_DIR"] = dir.path }
                let status = shell(script(FloatClaudeBridge.shellQuoted), environment: env)
                ok = ok && status == 0
                lines.append("\(profile.name): \(status == 0 ? "\(verb) 완료" : "\(verb) 실패 (코드 \(status))")")
            }
            DispatchQueue.main.async { completion(ok, lines.joined(separator: "\n")) }
        }
    }

    /// Login shell so `claude` is found on the user's PATH.
    private static func shell(_ command: String, environment: [String: String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", FloatShell.prefixed(script: command, directory: FloatShell.claudeDirectory)]
        process.environment = FloatShell.environment(environment, directory: FloatShell.claudeDirectory)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            // A login shell that prompts or hangs must not stall us forever.
            let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + shellTimeout, execute: killer)
            process.waitUntilExit()
            killer.cancel()
            return process.terminationStatus
        } catch {
            logger.error("mcp shell failed: \(error.localizedDescription, privacy: .public)")
            return -1
        }
    }
}
