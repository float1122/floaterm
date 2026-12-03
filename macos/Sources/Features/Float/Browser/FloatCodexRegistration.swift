import Foundation
import Darwin

/// Opt-in only. A profile selects a CODEX_HOME, never a TOML profile or an account.
/// No startup callers, CLI execution, directory enumeration or credential access.
enum FloatCodexRegistration {
    static let marker = "# Floaterm MCP registration v1"
    static let serverName = "floatterm-browser"
    static var defaultHome: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex") }
    private static let lock = NSLock()
    private static let backupName = ".floaterm-mcp-rollback.plist"

    enum Failure: Error {
        case unsafeTOML, unownedEntry, unsafePath, invalidHelper, concurrentChange, invalidBackup
    }

    private struct Snapshot: Codable, Equatable {
        let bytes: Data?
        let mode: Int
    }

    private struct Backup: Codable {
        let previous: Snapshot
        let installed: Snapshot
    }

    @discardableResult
    static func apply(helperPath: String, home: URL = defaultHome) throws -> Bool {
        guard helperPath.hasPrefix("/"), !helperPath.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw Failure.invalidHelper
        }
        let block = marker + "\n[mcp_servers.\(serverName)]\ncommand = \(quoted(helperPath))\nargs = []\n"
        return try edit(home: home, block: block)
    }

    @discardableResult
    static func remove(home: URL = defaultHome) throws -> Bool {
        try edit(home: home, block: nil)
    }

    /// One-level rollback. Refuses to overwrite edits made after our last mutation.
    @discardableResult
    static func rollback(home: URL = defaultHome) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        try checkPaths(home)
        let backupURL = home.appendingPathComponent(backupName)
        guard FileManager.default.fileExists(atPath: backupURL.path) else { return false }
        let backup = try PropertyListDecoder().decode(Backup.self, from: Data(contentsOf: backupURL))
        guard backup.previous.mode & ~0o7777 == 0, backup.installed.mode & ~0o7777 == 0 else {
            throw Failure.invalidBackup
        }
        let config = home.appendingPathComponent("config.toml")
        guard try snapshot(config) == backup.installed else { throw Failure.concurrentChange }
        if let bytes = backup.previous.bytes {
            try atomicWrite(bytes, to: config, mode: backup.previous.mode)
        } else {
            try FileManager.default.removeItem(at: config)
        }
        try FileManager.default.removeItem(at: backupURL)
        return true
    }

    private static func edit(home: URL, block: String?) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        try checkPaths(home)
        let config = home.appendingPathComponent("config.toml")
        let previous = try snapshot(config)
        let original = previous.bytes ?? Data()
        let bytes = try merged(original, block: block)
        guard bytes != original else { return false }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let installed = Snapshot(bytes: bytes, mode: previous.mode)
        let backup = Backup(previous: previous, installed: installed)
        guard try snapshot(config) == previous else { throw Failure.concurrentChange }
        try atomicWrite(PropertyListEncoder().encode(backup), to: home.appendingPathComponent(backupName), mode: 0o600)
        guard try snapshot(config) == previous else { throw Failure.concurrentChange }
        try atomicWrite(bytes, to: config, mode: previous.mode)
        return true
    }

    /// Conservative TOML subset, not a general TOML serializer. Unsupported syntax
    /// is refused even outside our table: ambiguous boundaries must never lose bytes.
    /// Comments/blank lines are retained verbatim, including inside the owned table.
    private static func merged(_ data: Data, block: String?) throws -> Data {
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.unsafeTOML }
        var lines: [String] = []
        // Split UTF-8 bytes: Swift treats CRLF as one Character, so searching
        // Characters for a standalone LF would miss Windows line endings.
        let bytes = Array(data)
        var start = 0
        for index in bytes.indices where bytes[index] == 10 {
            lines.append(String(decoding: bytes[start...index], as: UTF8.self))
            start = index + 1
        }
        if start < bytes.count { lines.append(String(decoding: bytes[start...], as: UTF8.self)) }
        var table: [String] = []
        var tables = Set<String>()
        var keys = Set<String>()
        var owned = Set<Int>()
        var rootIndex: Int?
        var markers: [Int] = []
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == marker { markers.append(index); continue }
            var parser = LineParser(trimmed)
            let code = try parser.withoutComment()
            if code.isEmpty { continue }
            if code.hasPrefix("[") {
                guard code.hasSuffix("]"), !code.hasPrefix("[[") else { throw Failure.unsafeTOML }
                let name = String(code.dropFirst().dropLast())
                let parts = name.components(separatedBy: ".").map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.allSatisfy(bareKey) else { throw Failure.unsafeTOML }
                let path = parts.joined(separator: ".")
                guard tables.insert(path).inserted,
                      !keys.contains(where: { path == $0 || path.hasPrefix($0 + ".") }) else { throw Failure.unsafeTOML }
                table = parts
                if parts == ["mcp_servers", serverName] { rootIndex = index }
                if isOwned(parts) { owned.insert(index) }
            } else {
                guard let equal = code.firstIndex(of: "=") else { throw Failure.unsafeTOML }
                let key = String(code[..<equal]).trimmingCharacters(in: .whitespaces)
                guard bareKey(key) else { throw Failure.unsafeTOML }
                let path = (table + [key]).joined(separator: ".")
                guard keys.insert(path).inserted,
                      !tables.contains(where: { $0 == path || $0.hasPrefix(path + ".") }) else { throw Failure.unsafeTOML }
                var value = LineParser(String(code[code.index(after: equal)...]))
                try value.value()
                value.space()
                guard value.atEnd else { throw Failure.unsafeTOML }
                if isOwned(table) { owned.insert(index) }
            }
        }
        let target = "mcp_servers." + serverName
        guard !keys.contains(where: { $0 == "mcp_servers" || $0 == target }) else {
            throw Failure.unsafeTOML
        }
        if !owned.isEmpty {
            guard let rootIndex, markers == [rootIndex - 1] else { throw Failure.unownedEntry }
            owned.insert(rootIndex - 1)
        } else if !markers.isEmpty { throw Failure.unownedEntry }
        if owned.isEmpty {
            guard let block else { return data }
            return Data((text + (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + block).utf8)
        }
        let insertion = owned.min()!
        var output = ""
        for (index, line) in lines.enumerated() {
            if index == insertion { output += block ?? "" }
            if !owned.contains(index) { output += line }
        }
        return Data(output.utf8)
    }

    private static func isOwned(_ path: [String]) -> Bool {
        path.count >= 2 && path[0] == "mcp_servers" && path[1] == serverName
    }

    private static func bareKey(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0)
            || (48...57).contains($0) || $0 == 95 || $0 == 45 }
    }

    private static func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func checkPaths(_ home: URL) throws {
        guard home.isFileURL, home.path != "/" else { throw Failure.unsafePath }
        // The home itself must not be a link: an injected home must not redirect into
        // another profile. System-level ancestors (e.g. /var -> /private/var) are allowed.
        if let attributes = try? FileManager.default.attributesOfItem(atPath: home.standardizedFileURL.path),
           attributes[.type] as? FileAttributeType == .typeSymbolicLink { throw Failure.unsafePath }
        for name in ["config.toml", backupName] {
            let path = home.appendingPathComponent(name).path
            if let attributes = try? FileManager.default.attributesOfItem(atPath: path) {
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      (attributes[.referenceCount] as? NSNumber)?.intValue == 1 else { throw Failure.unsafePath }
            }
        }
    }

    private static func snapshot(_ url: URL) throws -> Snapshot {
        guard FileManager.default.fileExists(atPath: url.path) else { return Snapshot(bytes: nil, mode: 0o600) }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return Snapshot(bytes: try Data(contentsOf: url), mode: (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o600)
    }

    /// Same-directory temporary file and POSIX rename; chmod before publication.
    private static func atomicWrite(_ bytes: Data, to url: URL, mode: Int) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".floaterm-mcp-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else { throw Failure.unsafePath }
        try bytes.write(to: temporary)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: temporary.path)
        guard Darwin.rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private struct LineParser {
        var chars: [Character]
        var position = 0
        init(_ text: String) { chars = Array(text) }
        var atEnd: Bool { position == chars.count }
        mutating func space() { while !atEnd && (chars[position] == " " || chars[position] == "\t") { position += 1 } }

        mutating func withoutComment() throws -> String {
            while !atEnd {
                let char = chars[position]
                if char == "#" { return String(chars[..<position]).trimmingCharacters(in: .whitespaces) }
                if char == "\"" || char == "'" { try string() } else {
                    guard char.unicodeScalars.allSatisfy({ $0.value >= 32 || $0.value == 9 }) else { throw Failure.unsafeTOML }
                    position += 1
                }
            }
            return String(chars).trimmingCharacters(in: .whitespaces)
        }

        mutating func string() throws {
            let quote = chars[position]
            position += 1
            while !atEnd {
                let char = chars[position]
                position += 1
                if char == quote { return }
                guard char.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 || $0.value == 9 }) else {
                    throw Failure.unsafeTOML
                }
                if char == "\\" && quote == "\"" {
                    guard !atEnd else { throw Failure.unsafeTOML }
                    let escape = chars[position]
                    position += 1
                    if escape == "u" || escape == "U" {
                        let count = escape == "u" ? 4 : 8
                        guard position + count <= chars.count else { throw Failure.unsafeTOML }
                        let hex = String(chars[position..<(position + count)])
                        guard hex.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                              let number = UInt32(hex, radix: 16), UnicodeScalar(number) != nil else { throw Failure.unsafeTOML }
                        position += count
                    } else if !["b", "t", "n", "f", "r", "\"", "\\"].contains(escape) { throw Failure.unsafeTOML }
                }
            }
            throw Failure.unsafeTOML
        }

        mutating func value(depth: Int = 0) throws {
            guard depth < 32 else { throw Failure.unsafeTOML }
            space()
            guard !atEnd else { throw Failure.unsafeTOML }
            if chars[position] == "\"" || chars[position] == "'" { try string(); return }
            if chars[position] == "[" {
                position += 1
                space()
                while !atEnd && chars[position] != "]" {
                    try value(depth: depth + 1)
                    space()
                    if !atEnd && chars[position] == "," { position += 1; space() } else { break }
                }
                guard !atEnd && chars[position] == "]" else { throw Failure.unsafeTOML }
                position += 1
                return
            }
            let start = position
            while !atEnd && ![" ", "\t", ",", "]"].contains(chars[position]) { position += 1 }
            let token = String(chars[start..<position])
            let number = #"^[+-]?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#
            guard token == "true" || token == "false" || token.range(of: number, options: .regularExpression) != nil else {
                throw Failure.unsafeTOML
            }
        }
    }
}
