import Foundation

/// Unknown wire values survive saves, but never select Claude integrations.
enum FloatClient: Hashable, Codable {
    case claude
    case codex
    case gemini
    case custom
    case unknown(String)

    var rawValue: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .gemini: return "gemini"
        case .custom: return "custom"
        case .unknown(let value): return value
        }
    }

    var effectiveClient: FloatClient {
        if case .unknown = self { return .custom }
        return self
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        switch value {
        case "claude": self = .claude
        case "codex": self = .codex
        case "gemini": self = .gemini
        case "custom": self = .custom
        default: self = .unknown(value)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Describes one independently verified integration, not overall client readiness.
struct FloatClientCapability: Equatable {
    enum Availability: Equatable {
        case supported
        case unavailable(reason: String)
    }

    var availability: Availability
    var version: String?
}

/// Nil is the unmodified legacy path,
/// including human-created arbitrary commands; it is not command auto-detection.
enum FloatClientAdapters {
    static func isNonClaude(_ client: FloatClient?) -> Bool {
        client != nil && client?.effectiveClient != .claude
    }

    /// The program an app-owned launch runs under the `--client-run` supervisor (codex or agy);
    /// nil for Claude, custom/unknown clients and standalone gemini, which keep their old paths.
    static func supervisedProgram(_ launch: FloatLaunch?,
                                  clientDirectory: (String) -> String? = FloatShell.clientDirectory) -> String? {
        switch launch?.client {
        case .codex?: return "codex"
        case .gemini?:
            let program = LaunchAdapter.geminiProgram(command: launch?.command ?? "", clientDirectory: clientDirectory)
            return program == "agy" ? "agy" : nil
        default: return nil
        }
    }

    /// No verified interactive lifecycle contract exists for non-Claude clients yet.
    static func readinessRefusal(for client: FloatClient?) -> String? {
        isNonClaude(client) ? "readiness_unavailable" : nil
    }

    /// Supported adapters still require kernel peer authentication at the socket boundary.
    static func mcpRefusal(for client: FloatClient?) -> String? {
        switch client?.effectiveClient {
        case nil, .claude, .codex, .gemini: return nil
        default: return "client_auth_unavailable: no MCP identity adapter for this client"
        }
    }

    static func isolatedEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.filter { !$0.key.hasPrefix("CLAUDE_") && $0.key != "ANTHROPIC_API_KEY" }
    }

    /// Surface boundary policy; the core consumes this marker after merging inherited env.
    static func surfaceEnvironment(_ environment: [String: String], client: FloatClient?) -> [String: String] {
        var result = environment
        if isNonClaude(client) {
            result = isolatedEnvironment(result)
            result["FLOATTERM_ISOLATE_CLAUDE"] = "1"
        } else {
            FloatPresetLauncher.addDesignatedLogin(to: &result)
        }
        return result
    }

    enum LaunchAdapter {
        case claude
        case codex
        case gemini
        case custom

        func initialInput(command: String, profile: FloatProfile, designated: FloatProfile,
                          tokenFile: URL?, autoMemoryOff: Bool) -> String? {
            if case .claude = self {
                return FloatPresetLauncher.initialInput(for: command, profile: profile, designated: designated,
                                                        tokenFile: tokenFile, autoMemoryOff: autoMemoryOff)
            }
            return nonClaudeInput(command: command)
        }

        /// Typed argv are quoted once; custom shell programs retain their exact bytes.
        func nonClaudeInput(command: String, client: FloatClient? = nil,
                            clientDirectory: (String) -> String? = FloatShell.clientDirectory,
                            paneID: String = "", helper: String = FloatMCPRegistration.helperURL.path) -> String {
            let cleanup = "unset $(/usr/bin/env | /usr/bin/sed -n 's/^\\(CLAUDE_[A-Za-z0-9_]*\\)=.*/\\1/p') ANTHROPIC_API_KEY; "
            if case .unknown = client, FloatClaudeCommand.isClaude(command.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return cleanup + "printf '%s\\n' '알 수 없는 클라이언트: Claude 실행 차단'\n"
            }
            let program: String
            switch self {
            case .codex: program = "codex"
            case .gemini: program = Self.geminiProgram(command: command, clientDirectory: clientDirectory)
            default: return cleanup + command + "\n"
            }
            let directory = clientDirectory(program)
            let executable = directory.map { $0 + "/" + program } ?? program
            guard let arguments = try? Self.arguments(command: command, program: program) else {
                return cleanup + "printf '%s\\n' '명령 오류: 따옴표 또는 이스케이프 확인 필요'\n"
            }
            let mcp = Self.mcpArguments(program: program, paneID: paneID, helper: helper)
            // Global options precede resume subcommands and positional prompts.
            let line: String
            if program == "codex" || program == "agy" {
                line = Self.render(executable: helper, arguments: ["--client-run", executable] + mcp + arguments)
            } else {
                line = Self.render(executable: executable, arguments: mcp + arguments)
            }
            let error = FloatClaudeBridge.shellQuoted("실행 파일 없음: " + program)
            return cleanup + "if command -v " + FloatClaudeBridge.shellQuoted(executable)
                + " >/dev/null 2>&1; then " + line + "; else printf '%s\\n' " + error + "; fi\n"
        }

        /// Which Gemini-family executable an explicit gemini launch runs (agy preferred).
        static func geminiProgram(command: String, clientDirectory: (String) -> String?) -> String {
            let first = (try? arguments(command: command, program: ""))?.first
            if let first, first == "gemini" || first == "agy" { return first }
            return clientDirectory("agy") != nil ? "agy"
                : (clientDirectory("gemini") != nil ? "gemini" : "agy")
        }

        /// JSON strings are also valid TOML basic strings. Encode before shell quoting.
        static func mcpArguments(program: String, paneID: String, helper: String) -> [String] {
            func json<T: Encodable>(_ value: T) -> String {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                // These inputs contain only strings and string dictionaries.
                return String(decoding: try! encoder.encode(value), as: UTF8.self)
            }
            let serverName = UUID(uuidString: paneID).map {
                FloatMCPRegistration.serverName + "-" + $0.uuidString.lowercased()
            } ?? FloatMCPRegistration.serverName
            if program == "codex" {
                // Codex deep-merges overrides; a pane UUID avoids foreign same-name URL/tool filters.
                return ["--no-daemon", "-c", "mcp_servers." + serverName + "={command=" + json(helper)
                        + ",args=[],env={FLOATTERM_PANE_ID=" + json(paneID) + "},enabled=true}"]
            }
            // agy 1.5.23 rejects mcpServers in --settings. Its documented MCP
            // locations are global or plugin-owned; neither is per-launch.
            return []
        }

        static func render(executable: String, arguments: [String], literalPrefixCount: Int = 0) -> String {
            ([executable] + arguments).enumerated().map { index, word in
                if index < literalPrefixCount, !word.isEmpty, word.utf8.allSatisfy({
                    switch $0 {
                    case 43, 45...57, 65...90, 95, 97...122: true // +, -./, digits, letters, _
                    default: false
                    }
                }) {
                    return word
                }
                return FloatClaudeBridge.shellQuoted(word)
            }.joined(separator: " ")
        }

        /// Parse shell words without evaluating substitutions, globbing, or operators.
        enum ArgumentError: Error { case incompleteWord }

        static func arguments(command: String, program: String) throws -> [String] {
            var words: [String] = []
            var word = ""
            var quote: Character?
            var escaped = false
            var started = false
            for char in command {
                if escaped {
                    if quote == "\"", char != "$", char != "`", char != "\"", char != "\\", char != "\n" {
                        word.append("\\")
                    }
                    if char != "\n" { word.append(char) }
                    escaped = false; started = true; continue
                }
                if char == "\\", quote != "'" { escaped = true; started = true; continue }
                if let active = quote {
                    if char == active { quote = nil } else { word.append(char) }
                    started = true
                } else if char == "'" || char == "\"" {
                    quote = char; started = true
                } else if char.isWhitespace {
                    if started { words.append(word); word = ""; started = false }
                } else { word.append(char); started = true }
            }
            guard quote == nil, !escaped else { throw ArgumentError.incompleteWord }
            if started { words.append(word) }
            if words.first == program { words.removeFirst() }
            return words
        }

        func applyProfile(_ profileID: String?, store: FloatProfileStore,
                          to config: inout Ghostty.SurfaceConfiguration) {
            if case .claude = self { FloatPresetLauncher.applyProfile(profileID, store: store, to: &config) }
        }
    }

    static func launch(for client: FloatClient?) -> LaunchAdapter? {
        switch client?.effectiveClient {
        case nil, .claude: return .claude
        case .codex: return .codex
        case .gemini: return .gemini
        default: return .custom
        }
    }

    static func launchCapability(for client: FloatClient?) -> FloatClientCapability {
        FloatClientCapability(
            availability: launch(for: client) == nil
                ? .unavailable(reason: "Launch adapter not implemented") : .supported,
            version: nil)
    }
}
