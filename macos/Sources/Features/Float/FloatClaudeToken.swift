import Foundation

/// Claude Code's long-lived OAuth token (`claude setup-token`).
///
/// Pure helpers only: parsing the captured CLI output, the shell fragments that
/// hand the token to Claude Code without putting it on a command line, and the
/// labels shown in settings. Storage lives in FloatClaudeTokenStore.
enum FloatClaudeToken {
    /// The environment variable Claude Code reads the token from.
    static let envKey = "CLAUDE_CODE_OAUTH_TOKEN"

    /// Every token starts with this. Checked before a captured token is trusted.
    static let tokenPrefix = "sk-ant-oat"

    /// Printed right after the token. A token counts only when this follows it,
    /// so a half-written capture never yields a truncated token.
    static let storeMarker = "Store this token securely"

    /// Shortest length accepted for a token body (real tokens are much longer).
    private static let minimumLength = 40

    struct Captured: Equatable {
        let token: String
        /// Validity text the CLI printed, e.g. "1 year". Nil when not printed.
        let validFor: String?
    }

    /// Finds the last complete token in a captured `claude setup-token` session.
    ///
    /// The capture is a terminal recording: ANSI sequences, TUI redraws and line
    /// wraps can sit inside the token. So the escapes are stripped and only token
    /// characters are kept between the prefix and the marker.
    static func parseCapture(_ raw: String) -> Captured? {
        let plain = stripTerminalMarkup(raw)
        var result: Captured?
        var searchStart = plain.startIndex
        while let marker = plain.range(of: storeMarker, range: searchStart..<plain.endIndex) {
            searchStart = marker.upperBound
            // The token is the last prefix before the marker; earlier partial frames are skipped.
            guard let prefix = plain.range(of: tokenPrefix, options: .backwards,
                                           range: plain.startIndex..<marker.lowerBound) else { continue }
            let token = String(plain[prefix.lowerBound..<marker.lowerBound].filter(isTokenCharacter))
            guard isWellFormed(token) else { continue }
            result = Captured(token: token, validFor: validFor(before: prefix.lowerBound, in: plain))
        }
        return result
    }

    /// Removes ANSI/OSC escapes and carriage returns from terminal output.
    static func stripTerminalMarkup(_ raw: String) -> String {
        let escapes = [
            "\u{1B}\\[[0-9;?]*[ -/]*[@-~]",               // CSI: colors, cursor moves, erases
            "\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)", // OSC: titles, hyperlinks
            "\u{1B}[@-Z\\\\-_]",                           // two-character escapes
        ]
        var text = raw.replacingOccurrences(of: "\r", with: "")
        for pattern in escapes {
            text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return text
    }

    /// The `valid for <duration>)` text printed just before the token, if any.
    private static func validFor(before index: String.Index, in text: String) -> String? {
        let head = text[..<index]
        guard let match = head.matches(of: /valid for\s+([^)\n]+)\)/).last else { return nil }
        let value = head[match.range].dropFirst("valid for".count)
            .trimmingCharacters(in: CharacterSet(charactersIn: " :)\t\n"))
        return value.isEmpty ? nil : value
    }

    static func isTokenCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
    }

    static func isWellFormed(_ token: String) -> Bool {
        token.hasPrefix(tokenPrefix) && token.count >= minimumLength && token.allSatisfy(isTokenCharacter)
    }

    /// A token the owner pasted by hand: surrounding whitespace is dropped, then it must be well formed.
    static func pasted(_ raw: String) -> String? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return isWellFormed(token) ? token : nil
    }

    // MARK: Shell fragments (never contain the token itself)

    /// Assignment that gives a typed Claude command its token: read from the 0600
    /// mirror file, or explicitly empty so an earlier pane token never leaks through.
    static func assignment(tokenFile: URL?) -> String {
        guard let tokenFile else { return "\(envKey)= " }
        return "\(envKey)=\"$(<\(FloatClaudeBridge.shellQuoted(tokenFile.path)))\" "
    }


    // MARK: Labels

    /// Settings footer: the one trade-off of logging in with a token.
    static let tradeoffNote = "토큰으로 로그인한 세션에서는 claude.ai 커넥터, Claude in Chrome, 원격 제어가 제한될 수 있어."
}
