import Foundation

/// Claude Code CLI options offered in the preset command builder
/// (from `claude --help`, interactive-session options only).
struct FloatClaudeFlag: Identifiable, Hashable {
    enum Value: Hashable {
        /// Flag only, e.g. --continue.
        case none
        /// Free text, with a placeholder.
        case text(String)
        /// Free text but optional (flag alone is valid too).
        case optional(String)
        /// One of fixed choices.
        case choice([String])
    }

    let flag: String
    let summary: String
    let value: Value

    var id: String { flag }

    var takesValue: Bool {
        if case .none = value { return false }
        return true
    }

    var valueIsRequired: Bool {
        switch value {
        case .text, .choice: true
        case .none, .optional: false
        }
    }

    static let all: [FloatClaudeFlag] = [
        .init(flag: "--resume", summary: "세션 이어하기 (세션 ID)", value: .text("세션 ID")),
        .init(flag: "--continue", summary: "이 폴더의 마지막 대화 이어하기", value: .none),
        .init(flag: "--name", summary: "세션 표시 이름", value: .text("이름")),
        .init(flag: "--model", summary: "모델", value: .choice(["opus", "sonnet", "haiku", "fable", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-1"])),
        .init(flag: "--effort", summary: "추론 노력 수준", value: .choice(["low", "medium", "high", "xhigh", "max"])),
        .init(flag: "--permission-mode", summary: "권한 모드", value: .choice(["default", "acceptEdits", "plan", "bypassPermissions"])),
        .init(flag: "--dangerously-skip-permissions", summary: "모든 권한 확인 건너뛰기 (주의)", value: .none),
        .init(flag: "--add-dir", summary: "추가로 접근할 폴더", value: .text("폴더 경로")),
        .init(flag: "--agent", summary: "이 세션에 쓸 에이전트", value: .text("에이전트 이름")),
        .init(flag: "--append-system-prompt", summary: "시스템 프롬프트에 덧붙이기", value: .text("추가 지시")),
        .init(flag: "--system-prompt", summary: "시스템 프롬프트 교체", value: .text("시스템 프롬프트")),
        .init(flag: "--worktree", summary: "새 git worktree에서 시작", value: .optional("worktree 이름 (선택)")),
        .init(flag: "--fork-session", summary: "이어할 때 새 세션 ID로 분기", value: .none),
        .init(flag: "--remote-control", summary: "원격 제어 세션으로 시작", value: .optional("이름 (선택)")),
        .init(flag: "--chrome", summary: "Claude in Chrome 연동 켜기", value: .none),
        .init(flag: "--no-chrome", summary: "Claude in Chrome 연동 끄기", value: .none),
        .init(flag: "--ide", summary: "시작할 때 IDE 자동 연결", value: .none),
        .init(flag: "--mcp-config", summary: "MCP 서버 설정 파일/JSON", value: .text("파일 경로")),
        .init(flag: "--strict-mcp-config", summary: "--mcp-config 의 MCP만 사용", value: .none),
        .init(flag: "--settings", summary: "설정 파일/JSON 추가 로드", value: .text("파일 경로 또는 JSON")),
        .init(flag: "--allowedTools", summary: "확인 없이 허용할 도구", value: .text("예: Bash(git:*) Edit")),
        .init(flag: "--disallowedTools", summary: "막을 도구", value: .text("예: WebFetch")),
        .init(flag: "--fallback-model", summary: "과부하 시 대체 모델", value: .choice(["sonnet", "haiku", "opus"])),
        .init(flag: "--plugin-dir", summary: "플러그인 폴더 로드", value: .text("폴더 경로")),
        .init(flag: "--from-pr", summary: "PR에 연결된 세션 이어하기", value: .optional("PR 번호/URL (선택)")),
        .init(flag: "--teleport", summary: "텔레포트 세션 이어하기", value: .optional("세션 (선택)")),
        .init(flag: "--verbose", summary: "자세한 출력", value: .none),
        .init(flag: "--debug", summary: "디버그 모드", value: .optional("카테고리 (선택)")),
    ]

    /// Appends `flag [value]` to a command line. Starts with `claude` when the
    /// command is empty, separates with single spaces and shell-quotes values
    /// that need it (paths with spaces, prompts...).
    static func append(_ flag: FloatClaudeFlag, value: String, to command: String) -> String {
        var line = command.trimmingCharacters(in: .whitespaces)
        if line.isEmpty { line = "claude" }
        var piece = flag.flag
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if flag.takesValue, !trimmed.isEmpty {
            piece += " " + quoteIfNeeded(trimmed)
        }
        return line + " " + piece
    }

    static func quoteIfNeeded(_ value: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./:=@,+%~"))
        if value.unicodeScalars.allSatisfy({ safe.contains($0) }) { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Rewrites a `claude ...` command line so its session flags follow a session
/// id while every other preset flag is kept. Words are split on spaces outside
/// single quotes and kept raw, so values written by `quoteIfNeeded` or
/// `FloatClaudeBridge.shellQuoted` survive unchanged.
enum FloatClaudeCommand {
    static func isClaude(_ command: String) -> Bool {
        words(command).first == "claude"
    }

    /// The command with any `--resume X`, `-r X`, `--continue` or `-c` removed.
    static func removingSession(_ command: String) -> String {
        var kept: [String] = []
        var skipsValue = false
        for word in words(command) {
            if skipsValue {
                skipsValue = false
                if !word.hasPrefix("-") { continue }
            }
            switch word {
            case "--resume", "-r":
                skipsValue = true
            case "--continue", "-c":
                continue
            default:
                kept.append(word)
            }
        }
        return kept.joined(separator: " ")
    }

    /// `claude` plus the given command's other flags, resuming `sessionID`.
    static func resuming(_ sessionID: String, from command: String?) -> String {
        let base = command.flatMap { isClaude($0) ? removingSession($0) : nil } ?? "claude"
        return base + " --resume " + FloatClaudeBridge.shellQuoted(sessionID)
    }

    /// Splits on spaces that are outside single quotes. Backslash escapes
    /// outside quotes are kept as-is (for the `'\''` sequence).
    static func words(_ line: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inSingleQuotes = false
        var escapesNext = false
        for character in line {
            if escapesNext {
                escapesNext = false
                current.append(character)
            } else if character == "\\" && !inSingleQuotes {
                escapesNext = true
                current.append(character)
            } else if character == "'" {
                inSingleQuotes.toggle()
                current.append(character)
            } else if character == " " && !inSingleQuotes {
                if !current.isEmpty { result.append(current) }
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
