import Darwin
import Foundation
import Security

/// Reads a secret for browser_fill_secret. The value goes straight into the page
/// and never into a tool result, a log line, or an event.
enum FloatSecretSource {
    enum Source: Equatable {
        /// An env-style or plain file under ~/.config. `key` picks a `KEY=value` line.
        case file(path: String, key: String?)
        case keychain(service: String, account: String)
    }

    struct Failure: Error, Equatable {
        let message: String
    }

    /// A secret and the only origin it may be filled into.
    struct Secret: Equatable {
        let value: String
        let origin: String
    }

    /// Larger files are not secrets; refuse them instead of reading them.
    static let maxFileBytes = 64 * 1024

    // MARK: Arguments

    /// Exactly one source: `file` (+ optional `key`) or `keychain_service` + `keychain_account`.
    static func parse(_ args: [String: Any]) -> Result<Source, Failure> {
        let file = nonEmpty(args["file"])
        let service = nonEmpty(args["keychain_service"])
        let account = nonEmpty(args["keychain_account"])
        let usesKeychain = service != nil || account != nil
        switch (file, usesKeychain) {
        case (let file?, false):
            return .success(.file(path: file, key: nonEmpty(args["key"])))
        case (nil, true):
            guard let service, let account else {
                return .failure(.init(message: "keychain_service 와 keychain_account 둘 다 필요해"))
            }
            return .success(.keychain(service: service, account: account))
        case (nil, false):
            return .failure(.init(message: "file 또는 keychain_service+keychain_account 중 하나가 필요해"))
        case (.some, true):
            return .failure(.init(message: "file 과 keychain 중 하나만 줘"))
        }
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: Reading

    /// The value plus its allowed origin. File: `<KEY>_ORIGIN=https://host` in the
    /// same file, or for a whole-file secret a sidecar `<file>.origin` (same rules).
    /// Keychain: the item's label must be the origin (e.g. https://host).
    static func read(_ source: Source, home: String = NSHomeDirectory(), uid: uid_t = getuid()) -> Result<Secret, Failure> {
        let secret: Result<Secret, Failure>
        switch source {
        case .file(let path, let key):
            secret = readFileSecret(path, key: key, home: home, uid: uid)
        case .keychain(let service, let account):
            secret = readKeychain(service: service, account: account)
        }
        if case .success(let found) = secret, found.value.isEmpty {
            return .failure(.init(message: "값이 비어 있어"))
        }
        return secret
    }

    static func readFileSecret(_ path: String, key: String?, home: String = NSHomeDirectory(), uid: uid_t = getuid()) -> Result<Secret, Failure> {
        let value: String
        switch readFile(path, key: key, home: home, uid: uid) {
        case .failure(let failure): return .failure(failure)
        case .success(let found): value = found
        }
        let rawOrigin: String
        if let key {
            guard case .success(let found) = readFile(path, key: key + "_ORIGIN", home: home, uid: uid) else {
                return .failure(.init(message: "허용 origin 이 없어: 같은 파일에 \(key)_ORIGIN=https://<host> 줄을 넣어"))
            }
            rawOrigin = found
        } else {
            guard case .success(let found) = readFile(path + ".origin", key: nil, home: home, uid: uid) else {
                return .failure(.init(message: "허용 origin 이 없어: \(path).origin 파일(0600)에 https://<host> 를 적어"))
            }
            rawOrigin = found
        }
        guard let origin = normalizedOrigin(rawOrigin) else {
            return .failure(.init(message: "허용 origin 형식이 틀렸어 (https://<host>[:port])"))
        }
        return .success(.init(value: value, origin: origin))
    }

    // MARK: Origins

    /// `scheme://host[:port]` in lower case, default port dropped. https only,
    /// except http for localhost. Paths, queries and credentials are refused.
    static func normalizedOrigin(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed),
              let scheme = parts.scheme?.lowercased(),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return nil }
        let isLocal = host == "localhost" || host == "127.0.0.1"
        guard scheme == "https" || (scheme == "http" && isLocal) else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = parts.port.flatMap { $0 == defaultPort ? nil : $0 }
        return "\(scheme)://\(host)" + (port.map { ":\($0)" } ?? "")
    }

    static func origin(of url: URL?) -> String? {
        guard let url, let scheme = url.scheme, let host = url.host else { return nil }
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        parts.port = url.port
        return parts.string.flatMap(normalizedOrigin)
    }

    // MARK: Targets

    /// Field kinds a secret may go into, and the fixed tag reported for each.
    /// `email` only ever takes a login ID (`emailFieldAllowed`). date/tel/number take personal details
    /// such as a birth date or phone number.
    static let allowedTags: [String: String] = [
        "password": "input[password]", "text": "input[text]", "email": "input[email]",
        "date": "input[date]", "tel": "input[tel]", "number": "input[number]",
        "textarea": "textarea",
    ]

    /// The form a date field shows for a YYYYMMDD / YYYY.MM.DD secret (YYYY-MM-DD), nil when it is not a date.
    /// Recorded with the value so tool output is scrubbed of either form.
    static func dateForm(_ value: String) -> String? {
        let digits = value.trimmingCharacters(in: .whitespacesAndNewlines).filter { $0 != "-" && $0 != "." && $0 != "/" }
        guard digits.count == 8, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return nil }
        let chars = Array(digits)
        let form = "\(String(chars[0..<4]))-\(String(chars[4..<6]))-\(String(chars[6..<8]))"
        return form == value ? nil : form
    }

    /// Keys that hold a login ID rather than a password: only these may go into input[type=email].
    static let loginIDKeys: Set<String> = ["ACCOUNT", "EMAIL"]

    /// An email field takes only a file secret read by a login-ID key; a password key, a whole-file
    /// secret or a keychain item never lands in one.
    static func emailFieldAllowed(_ source: Source) -> Bool {
        guard case .file(_, let key?) = source else { return false }
        return loginIDKeys.contains(key.uppercased())
    }

    static func tag(forKind kind: String) -> String? {
        allowedTags[kind]
    }

    static func readFile(_ path: String, key: String?, home: String = NSHomeDirectory(), uid: uid_t = getuid()) -> Result<String, Failure> {
        switch openValidated(path, home: home, uid: uid) {
        case .failure(let failure):
            return .failure(failure)
        case .success(let fd):
            defer { close(fd) }
            guard let content = readAll(fd) else {
                return .failure(.init(message: "파일을 읽지 못했어 (UTF-8 텍스트, \(maxFileBytes / 1024)KB 이하만)"))
            }
            guard let key else { return .success(trimTrailingNewlines(content)) }
            guard let value = envValue(content, key: key) else {
                return .failure(.init(message: "파일에 \(key)= 줄이 없어"))
            }
            return .success(value)
        }
    }

    /// Opens the file only when it resolves (symlinks followed) to a regular file
    /// under ~/.config, owned by `uid`, with no permission bits beyond 0600.
    /// The checks run on the opened descriptor, so a swap after the check is caught.
    static func openValidated(_ path: String, home: String = NSHomeDirectory(), uid: uid_t = getuid()) -> Result<Int32, Failure> {
        let expanded = path.hasPrefix("~/") ? home + String(path.dropFirst(1)) : path
        guard expanded.hasPrefix("/") else {
            return .failure(.init(message: "file 은 절대 경로여야 해 (~/.config/ 아래)"))
        }
        guard let root = realPath(home + "/.config") else {
            return .failure(.init(message: "~/.config 폴더가 없어"))
        }
        guard let resolved = realPath(expanded) else {
            return .failure(.init(message: "파일이 없어"))
        }
        guard resolved.hasPrefix(root + "/") else {
            return .failure(.init(message: "~/.config 아래 파일만 쓸 수 있어 (심볼릭 링크를 풀면 밖이야)"))
        }
        let fd = open(resolved, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return .failure(.init(message: "파일을 열지 못했어")) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            return .failure(.init(message: "파일 정보를 읽지 못했어"))
        }
        if let problem = permissionProblem(mode: info.st_mode, owner: info.st_uid, uid: uid) {
            close(fd)
            return .failure(.init(message: problem))
        }
        return .success(fd)
    }

    /// Why a file with this mode and owner may not hold a secret, or nil when it may.
    static func permissionProblem(mode: mode_t, owner: uid_t, uid: uid_t) -> String? {
        guard (mode & S_IFMT) == S_IFREG else { return "일반 파일이 아니야" }
        guard owner == uid else { return "내 계정 소유 파일이 아니야" }
        let extra = mode & 0o7777 & ~mode_t(0o600)
        guard extra == 0 else {
            return "권한이 너무 열려 있어 (\(String(mode & 0o7777, radix: 8))). chmod 600 으로 바꿔"
        }
        return nil
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func readAll(_ fd: Int32) -> String? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 { return nil }
            if n == 0 { break }
            data.append(contentsOf: buffer[0..<n])
            if data.count > maxFileBytes { return nil }
        }
        return String(data: data, encoding: .utf8)
    }

    static func trimTrailingNewlines(_ content: String) -> String {
        var s = Substring(content)
        while let last = s.last, last == "\n" || last == "\r" || last == "\r\n" { s = s.dropLast() }
        return String(s)
    }

    /// Value of `KEY=value` in an env-style file. Skips blank and `#` lines,
    /// accepts an `export ` prefix, and strips one pair of matching quotes.
    static func envValue(_ content: String, key: String) -> String? {
        for rawLine in content.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasSuffix("\r") { line.removeLast() }
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard let eq = line.firstIndex(of: "=") else { continue }
            guard line[..<eq].trimmingCharacters(in: .whitespaces) == key else { continue }
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                value = String(value.dropFirst().dropLast())
            }
            return value
        }
        return nil
    }

    static func readKeychain(service: String, account: String) -> Result<Secret, Failure> {
        guard FloatKeychainGate.allow() else { return .failure(.init(message: "키체인에 그 항목이 없어")) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else {
            if status == errSecItemNotFound { return .failure(.init(message: "키체인에 그 항목이 없어")) }
            return .failure(.init(message: "키체인을 읽지 못했어 (OSStatus \(status))"))
        }
        guard let attributes = item as? [String: Any],
              let data = attributes[kSecValueData as String] as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return .failure(.init(message: "키체인 값이 UTF-8 텍스트가 아니야"))
        }
        guard let label = attributes[kSecAttrLabel as String] as? String, let origin = normalizedOrigin(label) else {
            return .failure(.init(message: "키체인 항목의 label 이 허용 origin 이어야 해 (예: security add-generic-password -s <service> -a <account> -l https://<host> -w)"))
        }
        return .success(.init(value: value, origin: origin))
    }

    // MARK: Result text

    /// The only thing the tool reports about the value: its length and a fixed tag.
    static func resultText(chars: Int, tag: String) -> String {
        "filled \(chars) chars into \(tag)"
    }

    /// Text that never carries any of `secrets` in their plain, percent-encoded,
    /// form-encoded or JSON-escaped form, even if a page echoed one. Other
    /// transforms (base64 and the like) are not caught: the origin binding is
    /// what keeps a secret on its own site; this is a second line.
    static func scrub(_ text: String, secrets: [String]) -> String {
        let forms = Set(secrets.flatMap(encodedForms)).filter { !$0.isEmpty }
        return forms.sorted { $0.count > $1.count }.reduce(text) {
            $0.replacingOccurrences(of: $1, with: "•••")
        }
    }

    static func scrub(_ message: String, secret: String) -> String {
        scrub(message, secrets: [secret])
    }

    /// The secret as it may show up in a URL, a form body or a JSON string.
    static func encodedForms(_ secret: String) -> [String] {
        guard !secret.isEmpty else { return [] }
        // encodeURIComponent's unreserved set.
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        var forms = [secret]
        if let percent = secret.addingPercentEncoding(withAllowedCharacters: unreserved) {
            forms.append(percent)
            forms.append(lowercasedPercentEscapes(percent))
            let form = percent.replacingOccurrences(of: "%20", with: "+")
            forms.append(form)
            forms.append(lowercasedPercentEscapes(form))
        }
        if let data = try? JSONSerialization.data(withJSONObject: [secret], options: [.fragmentsAllowed]),
           let json = String(data: data, encoding: .utf8), json.count >= 4 {
            let inner = String(json.dropFirst(2).dropLast(2))
            forms.append(inner)
            forms.append(inner.replacingOccurrences(of: "\\/", with: "/"))
        }
        return forms
    }

    private static func lowercasedPercentEscapes(_ s: String) -> String {
        var out = ""
        var rest = Substring(s)
        while let range = rest.range(of: "%") {
            out += rest[..<range.lowerBound]
            let hex = rest[range.upperBound...].prefix(2)
            out += "%" + hex.lowercased()
            rest = rest[range.upperBound...].dropFirst(hex.count)
        }
        return out + rest
    }

    /// Drops the query and fragment of every absolute URL in `text`.
    static func stripURLQueries(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "([A-Za-z][A-Za-z0-9+.-]*://[^\\s?#\"'<>]*)[?#][^\\s\"'<>]*") else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
    }
}

/// Origins a secret was filled into, origins browser_eval ran in, and the values
/// to scrub, for the app session. Lives in Swift, not in the page: page storage
/// outlives a document. One registry for the website data store every pane
/// browser shares, so a pane cannot reach another pane's origin state.
final class FloatSecretRegistry {
    static let shared = FloatSecretRegistry()

    private var filled: Set<String> = []
    private var values: [String] = []
    /// Code eval left (a hook on input events, a service worker, a bfcache'd page,
    /// storage) may outlive the document, so no secret goes into that origin.
    private var evalOrigins: Set<String> = []

    /// Values shorter than this are never remembered or matched. A one-character fill
    /// (a gender digit in phone identity checks) cannot be guarded and would block every
    /// URL and mask every "1" in screen reads and notes (authuser=1, mail/u/1).
    static let minRecordedSecretLength = 2

    /// Values shorter than this (2-3 chars, e.g. the first two card PIN digits) are not
    /// masked in text or notes; they only block a URL whose query/fragment value equals
    /// them exactly (`urlCarriesSecret`).
    static let minMaskedSecretLength = 4

    func record(origin: String, value: String) {
        filled.insert(origin)
        guard value.count >= Self.minRecordedSecretLength, !values.contains(value) else { return }
        values.append(value)
    }

    /// Remembered values a URL check may match (whole query value below `minSubstringSecretLength`).
    private var urlMatchable: [String] {
        values.filter { $0.count >= Self.minRecordedSecretLength }
    }

    /// Remembered values long enough to mask in text; every text match site reads through this.
    private var matchable: [String] {
        values.filter { $0.count >= Self.minMaskedSecretLength }
    }

    func recordEval(origin: String) {
        evalOrigins.insert(origin)
    }

    func evalRan(origin: String) -> Bool {
        evalOrigins.contains(origin)
    }

    func hasFilled(origin: String?) -> Bool {
        guard let origin else { return false }
        return filled.contains(origin)
    }

    /// Origins browser_eval must not run in.
    var filledOrigins: [String] { filled.sorted() }

    var secrets: [String] { matchable }

    /// Every encoded form of the known secrets (handed to page scripts that mask text).
    var maskForms: [String] {
        Array(Set(matchable.flatMap(FloatSecretSource.encodedForms)))
    }

    /// Whether `text` holds a remembered secret (plain, percent- or form-encoded,
    /// JSON-escaped). Answers yes or no only; the value never leaves the registry.
    func containsSecret(_ text: String) -> Bool {
        Self.contains(text, secrets: matchable)
    }

    /// Below this length a secret (a PIN) only counts as a whole query value:
    /// as a substring it would cancel unrelated URLs (`?page=12345`).
    static let minSubstringSecretLength = 8

    /// Whether `url`'s query or fragment carries a remembered secret.
    func urlCarriesSecret(_ url: URL) -> Bool {
        let s = url.absoluteString
        let values = urlMatchable
        guard !values.isEmpty, let start = s.firstIndex(where: { $0 == "?" || $0 == "#" }) else { return false }
        let tail = String(s[s.index(after: start)...])
        let long = values.filter { $0.count >= Self.minSubstringSecretLength }
        if Self.contains(tail, secrets: long) { return true }
        let short = Set(values.filter { $0.count < Self.minSubstringSecretLength })
        guard !short.isEmpty else { return false }
        return tail.split(whereSeparator: { "&#;".contains($0) }).contains { pair in
            let raw = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).last ?? pair
            return short.contains(Self.formDecoded(String(raw)))
        }
    }

    private static func formDecoded(_ text: String) -> String {
        let plus = text.replacingOccurrences(of: "+", with: " ")
        return plus.removingPercentEncoding ?? plus
    }

    private static func contains(_ text: String, secrets: [String]) -> Bool {
        guard !secrets.isEmpty, !text.isEmpty else { return false }
        let forms = Set(secrets.flatMap(FloatSecretSource.encodedForms))
        if forms.contains(where: { !$0.isEmpty && text.contains($0) }) { return true }
        // Form-decode too, so mixed or partial escaping still matches.
        let decoded = formDecoded(text)
        return secrets.contains { decoded.contains($0) }
    }

    /// Scrubs `text`: encoded secrets (4+ chars), and URL queries/fragments while any secret is known.
    func scrub(_ text: String) -> String {
        guard !urlMatchable.isEmpty else { return text }
        return FloatSecretSource.scrub(FloatSecretSource.stripURLQueries(text), secrets: matchable)
    }
}
