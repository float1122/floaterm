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

    /// No verified interactive lifecycle contract exists for non-Claude clients yet.
    static func readinessRefusal(for client: FloatClient?) -> String? {
        isNonClaude(client) ? "readiness_unavailable" : nil
    }

    /// Help documents --no-daemon, but does not establish MCP ancestry or launch identity.
    static func mcpRefusal(for client: FloatClient?) -> String? {
        isNonClaude(client)
            ? "client_auth_unavailable: MCP launch identity and direct ancestry are unverified; shared daemon topology is refused"
            : nil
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
                            clientDirectory: (String) -> String? = FloatShell.clientDirectory) -> String {
            let cleanup = "unset $(/usr/bin/env | /usr/bin/sed -n 's/^\\(CLAUDE_[A-Za-z0-9_]*\\)=.*/\\1/p') ANTHROPIC_API_KEY; "
            if case .unknown = client, FloatClaudeCommand.isClaude(command.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return cleanup + "printf '%s\\n' '알 수 없는 클라이언트: Claude 실행 차단'\n"
            }
            let program: String
            switch self {
            case .codex: program = "codex"
            case .gemini:
                let first = (try? Self.arguments(command: command, program: ""))?.first
                if let first, first == "gemini" || first == "agy" {
                    program = first
                } else {
                    program = clientDirectory("agy") != nil ? "agy"
                        : (clientDirectory("gemini") != nil ? "gemini" : "agy")
                }
            default: return cleanup + command + "\n"
            }
            let directory = clientDirectory(program)
            let executable = directory.map { $0 + "/" + program } ?? program
            guard let arguments = try? Self.arguments(command: command, program: program) else {
                return cleanup + "printf '%s\\n' '명령 오류: 따옴표 또는 이스케이프 확인 필요'\n"
            }
            let line = Self.render(executable: executable, arguments: arguments)
            let error = FloatClaudeBridge.shellQuoted("실행 파일 없음: " + program)
            return cleanup + "if command -v " + FloatClaudeBridge.shellQuoted(executable)
                + " >/dev/null 2>&1; then " + line + "; else printf '%s\\n' " + error + "; fi\n"
        }

        static func render(executable: String, arguments: [String]) -> String {
            ([executable] + arguments).map(FloatClaudeBridge.shellQuoted).joined(separator: " ")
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
