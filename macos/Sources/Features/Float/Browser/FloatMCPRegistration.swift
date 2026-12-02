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
    /// The user-scope entry Claude Code has for us.
    struct Entry: Equatable {
        var command: String
        var args: [String]
    }

    /// Our entry in a Claude config file (`~/.claude.json`, or `.claude.json` in a profile's
    /// CLAUDE_CONFIG_DIR), read as a plain file: no `claude` run, no server spawned.
    static func registered(inConfig data: Data) -> Entry? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = object["mcpServers"] as? [String: Any],
              let entry = servers[serverName] as? [String: Any],
              let command = entry["command"] as? String else { return nil }
        return Entry(command: command, args: entry["args"] as? [String] ?? [])
    }

    static func registered(for profile: FloatProfile) -> Entry? {
        (try? Data(contentsOf: profile.accountFile)).flatMap(registered(inConfig:))
    }

    /// nil = already registered with this helper, nothing to run. A different entry is replaced, and when
    /// adding the new one fails the old one is put back, so a failed add never loses the registration.
    static func registerScript(existing: Entry?, helper: String, quote: (String) -> String) -> String? {
        let add = "claude mcp add --scope user \(serverName) -- \(quote(helper))"
        guard let existing else { return add }
        guard existing != Entry(command: helper, args: []) else { return nil }
        let restore = (["claude mcp add --scope user \(serverName) --", quote(existing.command)] + existing.args.map(quote))
            .joined(separator: " ")
        return "claude mcp remove --scope user \(serverName) >/dev/null 2>&1 && { \(add) || { \(restore); false; }; }"
    }

    /// nil = nothing registered, nothing to run.
    static func unregisterScript(existing: Entry?) -> String? {
        existing == nil ? nil : "claude mcp remove --scope user \(serverName)"
    }

    static func register(completion: @escaping (String) -> Void) {
        register { _, _, report in completion(report) }
    }

    /// Same, with whether every login succeeded and whether anything had to change.
    static func register(result: @escaping (_ ok: Bool, _ changed: Bool, _ report: String) -> Void) {
        let helper = helperURL.path
        run(script: { profile, quote in registerScript(existing: registered(for: profile), helper: helper, quote: quote) },
            verb: "등록", completion: result)
    }

    static func unregister(completion: @escaping (String) -> Void) {
        unregister { _, _, report in completion(report) }
    }

    static func unregister(result: @escaping (_ ok: Bool, _ changed: Bool, _ report: String) -> Void) {
        run(script: { profile, _ in unregisterScript(existing: registered(for: profile)) }, verb: "해제", completion: result)
    }

    private static func run(script: @escaping (FloatProfile, (String) -> String) -> String?, verb: String,
                            completion: @escaping (_ ok: Bool, _ changed: Bool, _ report: String) -> Void) {
        guard helperExists else {
            return completion(false, false, "브라우저 도구 파일이 앱에 없어 (\(helperURL.path)). float/build.sh 로 다시 빌드해줘.")
        }
        let profiles = FloatProfileStore.shared.all
        DispatchQueue.global(qos: .utility).async {
            var lines: [String] = []
            var ok = true
            var changed = false
            for profile in profiles {
                try? FloatProfileStore.shared.prepare(profile)
                guard let command = script(profile, FloatClaudeBridge.shellQuoted) else {
                    lines.append("\(profile.name): 이미 됨")
                    continue
                }
                changed = true
                var env = ProcessInfo.processInfo.environment
                env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
                if let dir = profile.configDirectory { env["CLAUDE_CONFIG_DIR"] = dir.path }
                let status = shell(command, environment: env)
                ok = ok && status == 0
                lines.append("\(profile.name): \(status == 0 ? "\(verb) 완료" : "\(verb) 실패 (코드 \(status))")")
            }
            DispatchQueue.main.async { completion(ok, changed, lines.joined(separator: "\n")) }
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
