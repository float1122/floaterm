import Foundation

/// Values saved for browser_fill_secret and other local env files, so a page that already shows one (a settings
/// form keeps it in a plain text field) never prints it in a tool result. A browser_snapshot of a console
/// page could print a stored auth value otherwise, so this is enforced in code, not in prompts. Only secret-like keys of `minLength` or more characters count, so login
/// IDs and short words are not masked. Reads `<key>=<value>` lines; `*_ORIGIN` lines are origins, not secrets.
/// Folders: `.config/logins` plus any extra folders listed (one home-relative path per line, `#` comments) in
/// `.config/floaterm/secret-folders`. Cached until a file in the folders changes. Thread-safe.
final class FloatStoredSecrets {
    static let shared = FloatStoredSecrets()

    static let defaultFolders = [".config/logins"]
    static let extraFoldersList = ".config/floaterm/secret-folders"
    static let minLength = 8
    static let secretKey = try! NSRegularExpression(pattern: "(PASS|SECRET|TOKEN|KEY|VALUE|AUTH|PIN|CREDENTIAL)",
                                                                         options: [.caseInsensitive])

    private let lock = NSLock()
    private var cachedStamp: [String: Date] = [:]
    private var cachedValues: [String] = []

    /// Secret values in one env-style file's text (pure).
    static func values(fromEnv text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let eq = trimmed.firstIndex(of: "=") else { return nil }
            var key = String(trimmed[..<eq])
            if key.hasPrefix("export ") { key = String(key.dropFirst(7)) }
            guard !key.uppercased().hasSuffix("_ORIGIN"),
                  secretKey.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)) != nil else { return nil }
            var value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == value.last, first == "\"" || first == "'" {
                value = String(value.dropFirst().dropLast())
            }
            return value.count >= minLength ? value : nil
        }
    }

    /// Every stored secret value, read from the folders under `home`.
    func values(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        let files = Self.files(home: home)
        let stamp = Dictionary(uniqueKeysWithValues: files.map { ($0.path, Self.modified($0) ?? .distantPast) })
        lock.lock()
        defer { lock.unlock() }
        if stamp == cachedStamp { return cachedValues }
        var seen = Set<String>()
        cachedValues = files.flatMap { url -> [String] in
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
            return Self.values(fromEnv: text)
        }.filter { seen.insert($0).inserted }
        cachedStamp = stamp
        return cachedValues
    }

    /// Extra folders from the list file's text (pure): home-relative paths only, no `..`, no duplicates.
    static func extraFolders(fromList text: String) -> [String] {
        var seen = Set(defaultFolders)
        return text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let path = line.trimmingCharacters(in: .whitespaces)
            guard !path.isEmpty, !path.hasPrefix("#"), !path.hasPrefix("/"), !path.hasPrefix("~"),
                  !path.split(separator: "/").contains("..") else { return nil }
            return seen.insert(path).inserted ? path : nil
        }
    }

    /// The default folders plus the extra ones listed under `home`.
    static func folders(home: URL) -> [String] {
        let list = home.appendingPathComponent(extraFoldersList)
        guard let text = try? String(contentsOf: list, encoding: .utf8) else { return defaultFolders }
        return defaultFolders + extraFolders(fromList: text)
    }

    /// Regular files (no links) directly in the folders.
    private static func files(home: URL) -> [URL] {
        let fm = FileManager.default
        return folders(home: home).flatMap { folder -> [URL] in
            let dir = home.appendingPathComponent(folder, isDirectory: true)
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])) ?? []
            return items.filter { url in
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                return values?.isRegularFile == true && values?.isSymbolicLink != true
            }.sorted { $0.path < $1.path }
        }
    }

    private static func modified(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}

/// Cuts the page scripts leave to Swift, so text is masked first and shortened after (a cut made in
/// the page could keep the first part of a stored secret, which the exact-match scrub then misses). The page wraps
/// text it would shorten as `open <limit>,<cut>,<note> mid <text> close`: <text> holds up to `limit + pad`
/// characters, <cut> is 1 when the page dropped the rest, and <note> 1 adds "… (truncated)" when shortened.
enum FloatTextCuts {
    static let pad = 512
    static let truncatedNote = "\n… (truncated)"
    private static let part = try! NSRegularExpression(pattern: "\u{E000}(\\d+),([01]),([01])\u{E001}([^\u{E000}-\u{E002}]*)\u{E002}")
    private static let stray = try! NSRegularExpression(pattern: "[\u{E000}-\u{E002}]")

    /// `text` with every wrapped part masked by `clean` and then cut to its limit. When the page cut a part, its
    /// last `tail` characters go too: a secret of up to `tail` characters cut there could otherwise show its start.
    static func finish(_ text: String, tail: Int = 0, clean: (String) -> String = { $0 }) -> String {
        let ns = text as NSString
        var out = ""
        var at = 0
        for match in part.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: at, length: match.range.location - at))
            let limit = Int(ns.substring(with: match.range(at: 1))) ?? 0
            let pageCut = ns.substring(with: match.range(at: 2)) == "1"
            let note = ns.substring(with: match.range(at: 3)) == "1"
            let masked = clean(ns.substring(with: match.range(at: 4)))
            let usable = pageCut ? String(masked.dropLast(tail)) : masked
            out += String(usable.prefix(limit))
            if note && (pageCut || usable.count > limit) { out += truncatedNote }
            at = match.range.location + match.range.length
        }
        out += ns.substring(from: at)
        // A marker the page script did not write (pages cannot: it strips them) never reaches the output.
        return stray.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: (out as NSString).length), withTemplate: "")
    }
}
