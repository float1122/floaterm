import CryptoKit
import Foundation

/// Codex `notify` chaining. Shared by the app and the bundled helper (float/build.sh compiles it
/// into floatterm-mcp). Reads configuration only: never auth files, never writes, never logs values.
///
/// The `--client-run` supervisor rewrites a Codex child's argv just before spawning it:
///   codex -c 'notify=["<helper>","--client-notify","<user notify argv as JSON>"]' <original argv>
/// Codex appends its JSON payload, so the helper runs as
///   <helper> --client-notify <user notify JSON> <payload>
/// reports the turn completion to the app, then execs the user's own notifier (if any) with the payload.
/// The report carries the launch's notify token (`tokenVariable`), which the supervisor generated, put only in
/// the Codex child's environment and gave to the app in its `started` report; the app accepts a completion
/// only with that token. The token is an extra layer, not a secret from the model (see `tokenVariable`).
enum FloatCodexNotify {
    enum Failure: Error { case invalidConfiguration }

    static let flag = "--client-notify"

    static func json(_ strings: [String]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return String(decoding: try encoder.encode(strings), as: UTF8.self)
    }

    /// JSON arrays of strings are valid TOML arrays of basic strings.
    static func override(helper: String, previous: [String]) throws -> [String] {
        ["-c", "notify=" + (try json([helper, flag, try json(previous)]))]
    }

    /// The Codex argv (without the executable) the supervisor spawns, or nil when the user's notifier
    /// cannot be determined exactly. Nil means: add nothing, so the user's own notify keeps working
    /// natively and this pane simply has no Floaterm completion signal (`notify: false`).
    static func supervisedArguments(_ arguments: [String], helper: String,
                                    environment: [String: String] = ProcessInfo.processInfo.environment,
                                    cwd: String = FileManager.default.currentDirectoryPath,
                                    exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                                    read: (URL) throws -> String? = readConfiguration) -> [String]? {
        try? launchArguments(arguments, helper: helper, environment: environment, cwd: cwd, exists: exists, read: read)
    }

    /// `$CODEX_HOME` (unset or empty → `~/.codex`; relative → refused, it would resolve against the cwd).
    static func codexHome(_ environment: [String: String]) throws -> URL {
        guard let value = environment["CODEX_HOME"], !value.isEmpty else {
            return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        }
        guard value.hasPrefix("/") else { throw Failure.invalidConfiguration }
        return URL(fileURLWithPath: value, isDirectory: true)
    }

    /// Codex layers read here: `$CODEX_HOME/config.toml`, then `-p/--profile <name>` =
    /// `$CODEX_HOME/<name>.config.toml` (codex 0.173.0 `--help`), then explicit `-c notify=...`.
    /// The effective user notifier is the last of these; it is removed from argv and chained instead.
    /// Layers this does not read could hold a notify our override would silently replace, so they
    /// throw instead: a root `profile` key (or `-c profile=...`) without `-p`, and any project
    /// `.codex/config.toml` in the Codex working directory or an ancestor (existence check only).
    static func launchArguments(_ arguments: [String], helper: String,
                                environment: [String: String] = ProcessInfo.processInfo.environment,
                                cwd: String = FileManager.default.currentDirectoryPath,
                                exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                                read: (URL) throws -> String? = readConfiguration) throws -> [String] {
        let home = try codexHome(environment)
        let base = try read(home.appendingPathComponent("config.toml")).map(rootScan(in:))
        var previous = base?.notify ?? []
        var legacyProfile = base?.hasProfile ?? false
        var profile: String?
        var directory: String?
        var overrides: [String] = []
        var retained: [String] = []
        var index = 0
        /// `-x value`, `-x=value`, `-xvalue`, `--long value`, `--long=value`; nil when `arg` is not the option.
        func value(_ arg: String, short: String, long: String) throws -> (String, Int)? {
            if arg == short || arg == long {
                guard index + 1 < arguments.count else { throw Failure.invalidConfiguration }
                return (arguments[index + 1], 2)
            }
            if arg.hasPrefix(long + "=") { return (String(arg.dropFirst(long.count + 1)), 1) }
            if arg.hasPrefix(short), !arg.hasPrefix("--"), arg.count > short.count {
                var attached = arg.dropFirst(short.count)
                if attached.first == "=" { attached = attached.dropFirst() }
                guard !attached.isEmpty else { throw Failure.invalidConfiguration }
                return (String(attached), 1)
            }
            return nil
        }
        while index < arguments.count {
            let arg = arguments[index]
            // Everything after `--` is positional for Codex and kept verbatim.
            if arg == "--" { retained += arguments[index...]; break }
            var used = 1
            if let (config, count) = try value(arg, short: "-c", long: "--config") {
                used = count
                if try isKey("profile", config) { legacyProfile = true }
                if try isNotifyOverride(config, into: &overrides) { index += count; continue }
            } else if let (name, count) = try value(arg, short: "-p", long: "--profile") {
                used = count
                profile = name
            } else if let (path, count) = try value(arg, short: "-C", long: "--cd") {
                used = count
                directory = path
            }
            retained += arguments[index..<(index + used)]
            index += used
        }
        if let profile {
            guard !profile.isEmpty, !profile.contains("/"), profile != ".", profile != ".." else {
                throw Failure.invalidConfiguration
            }
            if let text = try read(home.appendingPathComponent(profile + ".config.toml")),
               let value = try rootScan(in: text).notify { previous = value }
        } else if legacyProfile {
            // A root `profile` selects a layer this reader does not resolve; never replace its notify.
            throw Failure.invalidConfiguration
        }
        let start = directory.map { $0.hasPrefix("/") ? $0 : cwd + "/" + $0 } ?? cwd
        if try projectConfigExists(from: start, home: home, exists: exists) { throw Failure.invalidConfiguration }
        if let last = overrides.last { previous = try array(last) }
        // Other configuration overrides and the user's original argv are preserved in order.
        return try override(helper: helper, previous: previous) + retained
    }

    /// True when `<dir>/.codex/config.toml` exists in `start` or any ancestor up to `/`,
    /// other than the user's own `$CODEX_HOME`. Existence only; the file is never read.
    static func projectConfigExists(from start: String, home: URL, exists: (String) -> Bool) throws -> Bool {
        guard start.hasPrefix("/") else { throw Failure.invalidConfiguration }
        let homePath = home.standardizedFileURL.resolvingSymlinksInPath().path
        var directory = URL(fileURLWithPath: start, isDirectory: true).standardizedFileURL
        for _ in 0..<256 {
            let codex = directory.appendingPathComponent(".codex", isDirectory: true)
            if codex.standardizedFileURL.resolvingSymlinksInPath().path != homePath,
               exists(codex.appendingPathComponent("config.toml").path) { return true }
            let parent = directory.deletingLastPathComponent().standardizedFileURL
            if parent.path == directory.path { return false }
            directory = parent
        }
        throw Failure.invalidConfiguration
    }

    private static func isKey(_ name: String, _ value: String) throws -> Bool {
        guard let equal = value.firstIndex(of: "=") else { return false }
        let key = value[..<equal].trimmingCharacters(in: .whitespaces)
        return key == name || key == "\"" + name + "\"" || key == "'" + name + "'"
    }

    private static func isNotifyOverride(_ value: String, into overrides: inout [String]) throws -> Bool {
        guard try isKey("notify", value), let equal = value.firstIndex(of: "=") else { return false }
        let raw = String(value[value.index(after: equal)...])
        _ = try array(raw)
        overrides.append(raw)
        return true
    }

    static func readConfiguration(_ url: URL) throws -> String? {
        // Only this named config file is read; no enumeration, includes, credentials or auth files.
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= 8 * 1024 * 1024, let text = String(data: data, encoding: .utf8) else {
            throw Failure.invalidConfiguration
        }
        return text
    }

    static func notify(in text: String) throws -> [String] { try optionalNotify(in: text) ?? [] }

    static func optionalNotify(in text: String) throws -> [String]? { try rootScan(in: text).notify }

    /// A lexical root-key reader, not a TOML rewriter. It skips quoted/multiline values and nested
    /// arrays/inline tables before recognizing a root `notify` (and notes a root `profile` key);
    /// table-scoped keys are never read. Anything it does not understand throws (the caller then
    /// adds no override at all).
    static func rootScan(in text: String) throws -> (notify: [String]?, hasProfile: Bool) {
        var parser = Parser(text)
        var result: [String]?
        var hasProfile = false
        while true {
            parser.space()
            if parser.end || parser.peek == "[" { return (result, hasProfile) }
            let key = try parser.key()
            parser.horizontal()
            guard parser.take("=") else { throw Failure.invalidConfiguration }
            if key == "profile" { hasProfile = true }
            if key == "notify" {
                guard result == nil else { throw Failure.invalidConfiguration }
                result = try parser.stringArray()
                parser.horizontal()
                if parser.peek == "#" { parser.comment() }
                guard parser.end || parser.atNewline else { throw Failure.invalidConfiguration }
            } else { try parser.skipValue() }
        }
    }

    static func array(_ text: String) throws -> [String] {
        var parser = Parser(text)
        let strings = try parser.stringArray()
        parser.space()
        guard parser.end else { throw Failure.invalidConfiguration }
        return strings
    }

    /// The user's notifier argv plus the payload as its last argument (Codex's own contract).
    /// Argument boundaries and payload bytes are preserved; there is no shell evaluation.
    /// Without a payload argument the user's notifier still runs with its own argv only.
    static func chainedArguments(encoded: String, payload: String?) throws -> [String] {
        guard let data = encoded.data(using: .utf8),
              let previous = try JSONSerialization.jsonObject(with: data) as? [String],
              previous.allSatisfy({ !$0.contains("\0") }), previous.first?.isEmpty != true else {
            throw Failure.invalidConfiguration
        }
        return previous.isEmpty ? [] : previous + (payload.map { [$0] } ?? [])
    }

    // MARK: Turn correlation (no message text leaves the helper)

    /// SHA-256 hex of the whitespace-trimmed text. Used only to match a completed turn's inputs
    /// with the text Floaterm itself sent; never an identity.
    static func digest(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return SHA256.hash(data: Data(trimmed.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static let maxInputs = 64

    // MARK: Per-launch notify token (supervisor → Codex env → notifier → app)

    /// Environment variable the supervisor sets for the Codex child only. Codex hands its own environment to
    /// the notify program it runs. The notifier unsets it before it execs the user's own notifier.
    ///
    /// The token is NOT secret from the model. Under Codex's default configuration the commands the model
    /// runs inherit this variable (Codex drops `*TOKEN*` names only with `ignore_default_excludes = false` set
    /// explicitly or `inherit = "core"`), and even without it a sandboxed command can read the parent Codex
    /// process's whole environment through sysctl `KERN_PROCARGS2`. What stops a forged report under the
    /// default sandbox is that it refuses unix-socket connects; with `network_access = true` or
    /// `danger-full-access` a model-run command can connect and present the token.
    ///
    /// So the token is one extra layer (it keeps out processes that are not in this Codex's environment), not
    /// the boundary. A forged completion only yields `done`, and every Codex send in `done` still passes the
    /// fresh screen check before the paste and the paste confirmation before Enter
    /// (`FloatClientState.forcedSendRefusal` / `pastedSubmitRefusal`). That screen check is the real gate.
    static let tokenVariable = "FLOATERM_NOTIFY_TOKEN"

    /// 32 random bytes, hex. A new one for every supervised Codex launch.
    static func makeToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }

    static func isToken(_ value: String) -> Bool { isDigest(value) }

    /// Constant time over equal-length tokens; false for anything that is not a token.
    static func tokensMatch(_ offered: String?, _ expected: String?) -> Bool {
        guard let offered, let expected, isToken(offered), isToken(expected) else { return false }
        return zip(offered.utf8, expected.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// The child environment for the supervised Codex: the supervisor's own, with the token set (or a stale
    /// inherited one removed when there is no token). Pure.
    static func childEnvironment(_ environment: [String: String], token: String?) -> [String: String] {
        var out = environment
        out[tokenVariable] = token
        return out
    }

    /// Digests of the turn's input messages, or nil when the payload is not an `agent-turn-complete`.
    /// Thread/turn IDs and cwd in the payload are ignored: the pane comes from the socket's peer check.
    static func turnDigests(payload: String) -> [String]? {
        guard let data = payload.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["type"] as? String == "agent-turn-complete" else { return nil }
        let inputs = (object["input-messages"] as? [Any] ?? []).compactMap { $0 as? String }
        return inputs.suffix(maxInputs).map(digest)
    }

    // MARK: TOML lexer (Unicode scalars, so CRLF is two scalars, not one grapheme)

    private struct Parser {
        let chars: [Unicode.Scalar]
        var position = 0
        init(_ text: String) { chars = Array(text.unicodeScalars) }
        var end: Bool { position >= chars.count }
        var peek: Unicode.Scalar? { end ? nil : chars[position] }
        var atNewline: Bool { peek == "\n" || peek == "\r" }
        static func isSpace(_ c: Unicode.Scalar?) -> Bool { c == " " || c == "\t" }
        static func isBlank(_ c: Unicode.Scalar?) -> Bool { isSpace(c) || c == "\n" || c == "\r" }
        mutating func take(_ c: Unicode.Scalar) -> Bool {
            guard peek == c else { return false }; position += 1; return true
        }
        mutating func horizontal() { while Self.isSpace(peek) { position += 1 } }
        mutating func comment() { while !end && !atNewline { position += 1 } }
        mutating func space() {
            while !end {
                if peek == "#" { comment() }
                else if Self.isBlank(peek) { position += 1 }
                else { break }
            }
        }
        mutating func key() throws -> String {
            if peek == "\"" || peek == "'" { return try string() }
            let start = position
            while !end && peek != "=" && !Self.isBlank(peek) { position += 1 }
            guard position > start else { throw Failure.invalidConfiguration }
            var key = ""
            key.unicodeScalars.append(contentsOf: chars[start..<position])
            return key
        }
        mutating func stringArray() throws -> [String] {
            space()
            guard take("[") else { throw Failure.invalidConfiguration }
            space()
            var strings: [String] = []
            if take("]") { return [] }
            while !end {
                let value = try string()
                guard !value.contains("\0"), strings.count < 1024 else { throw Failure.invalidConfiguration }
                strings.append(value); space()
                if take("]") { return strings }
                guard take(",") else { throw Failure.invalidConfiguration }
                space()
                if take("]") { return strings }
            }
            throw Failure.invalidConfiguration
        }
        mutating func string() throws -> String {
            guard let quote = peek, quote == "\"" || quote == "'" else { throw Failure.invalidConfiguration }
            position += 1
            let multiline = position + 1 < chars.count && chars[position] == quote && chars[position + 1] == quote
            if multiline {
                position += 2
                // A newline immediately after the opening delimiter is trimmed.
                if peek == "\r" { position += 1 }
                if peek == "\n" { position += 1 }
            }
            var output = String.UnicodeScalarView()
            while let char = peek {
                position += 1
                if char == quote {
                    if !multiline { return String(output) }
                    if position + 1 < chars.count && chars[position] == quote && chars[position + 1] == quote {
                        position += 2
                        // TOML allows one or two quote characters immediately before the closing delimiter.
                        while peek == quote { output.append(quote); position += 1 }
                        return String(output)
                    }
                }
                if char == "\\", quote == "\"" {
                    guard let escape = peek else { throw Failure.invalidConfiguration }
                    position += 1
                    let escapes: [Unicode.Scalar: Unicode.Scalar] = [
                        "b": "\u{08}", "t": "\t", "n": "\n", "f": "\u{0c}", "r": "\r", "\"": "\"", "\\": "\\",
                    ]
                    if let decoded = escapes[escape] { output.append(decoded) }
                    else if escape == "u" || escape == "U" {
                        let count = escape == "u" ? 4 : 8
                        guard position + count <= chars.count else { throw Failure.invalidConfiguration }
                        var hex = ""
                        hex.unicodeScalars.append(contentsOf: chars[position..<(position + count)])
                        guard let number = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(number) else {
                            throw Failure.invalidConfiguration
                        }
                        output.append(scalar); position += count
                    } else if multiline && Self.isBlank(escape) {
                        // Line-ending backslash: trim all following whitespace and newlines.
                        while Self.isBlank(peek) { position += 1 }
                    } else { throw Failure.invalidConfiguration }
                } else {
                    guard multiline || (char != "\n" && char != "\r") else { throw Failure.invalidConfiguration }
                    output.append(char)
                }
            }
            throw Failure.invalidConfiguration
        }
        mutating func skipValue() throws {
            var depth = 0
            while let char = peek {
                if char == "\"" || char == "'" { _ = try string() }
                else if char == "#" { comment() }
                else if (char == "\n" || char == "\r") && depth == 0 { position += 1; return }
                else {
                    if char == "[" || char == "{" { depth += 1 }
                    if char == "]" || char == "}" { depth -= 1 }
                    guard depth >= 0 else { throw Failure.invalidConfiguration }
                    position += 1
                }
            }
            guard depth == 0 else { throw Failure.invalidConfiguration }
        }
    }
}
