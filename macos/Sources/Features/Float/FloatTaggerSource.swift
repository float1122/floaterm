import Foundation
import OSLog

// Settings ▸ 기억 ▸ 태그 모델 picks where `mem` gets its tags: the embedded tagger (default), a
// tagger the user runs on this Mac, or an outside server with an API key. The choice only decides
// which MEM_TAGGER_URL / MEM_TAGGER_KEY_FILE FloatTerm hands to `mem` — the same road as a user-set
// MEM_TAGGER_URL, which still wins over everything. Pure parts here; FloatTagger applies them.

enum FloatTaggerSourceKind: String, CaseIterable, Identifiable, Sendable {
    case embedded
    case local
    case external

    var id: String { rawValue }

    var label: String {
        switch self {
        case .embedded: "내장"
        case .local: "로컬 태거"
        case .external: "외부 서버"
        }
    }

    /// Anything unknown or unset is the embedded tagger.
    static func parse(_ raw: String?) -> Self {
        raw.flatMap(Self.init(rawValue:)) ?? .embedded
    }
}

/// What the owner picked. Only addresses live in UserDefaults; the external key is in the Keychain.
struct FloatTaggerSourceSettings: Equatable, Sendable {
    var kind: FloatTaggerSourceKind = .embedded
    var localURL = ""
    var externalURL = ""

    static let kindKey = "FloatTaggerSource"
    static let localURLKey = "FloatTaggerLocalURL"
    static let externalURLKey = "FloatTaggerExternalURL"

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        Self(kind: .parse(defaults.string(forKey: kindKey)),
             localURL: defaults.string(forKey: localURLKey) ?? "",
             externalURL: defaults.string(forKey: externalURLKey) ?? "")
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(kind.rawValue, forKey: Self.kindKey)
        defaults.set(localURL, forKey: Self.localURLKey)
        defaults.set(externalURL, forKey: Self.externalURLKey)
    }
}

/// Where tags come from right now, after the user's env override and the settings are weighed.
enum FloatTaggerSourceResolution: Equatable, Sendable {
    /// `launchctl setenv MEM_TAGGER_URL …`: unchanged, wins over the settings.
    case userOverride(String)
    case embedded
    case local(String)
    case external(String)
    /// The picked option has no usable address; nothing is handed to `mem` (no silent fallback).
    case invalid(FloatTaggerSourceKind, String)

    /// Only the embedded choice downloads the model and runs the bundled llama-server.
    var runsEmbeddedServer: Bool { self == .embedded }
}

enum FloatTaggerURLCheck: Equatable, Sendable {
    case valid(String)
    case invalid(String)

    var url: String? {
        if case .valid(let url) = self { return url }
        return nil
    }
}

enum FloatTaggerSource {
    /// The outcome of 「저장」 for the external tagger (pure; `saveKey` stores the key).
    struct ExternalApply: Equatable {
        /// The address to save, when everything checked out.
        var url: String?
        /// What the API key field holds now: emptied only once the key is stored.
        var keyDraft: String
        var keyStored: Bool
        var note: String
        var saved: Bool { url != nil }
        /// Set when a typed key could not be stored ("send failed, text kept").
        var keyFailed = false
    }

    /// Checks the address, stores a typed key, and says what happened. The key field is cleared
    /// only after the key was stored; a bad address or a failed save keep it. The note never
    /// contains the key.
    static func applyExternal(urlDraft: String, keyDraft: String, keyStored: Bool,
                              saveKey: (String) -> Bool) -> ExternalApply {
        let typed = !keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch checkExternal(urlDraft) {
        case .invalid(let reason):
            return ExternalApply(url: nil, keyDraft: keyDraft, keyStored: keyStored,
                                 note: typed ? reason + ". 입력한 키는 그대로 있어요." : reason)
        case .valid(let url):
            var stored = keyStored
            if typed {
                guard saveKey(keyDraft) else {
                    return ExternalApply(url: nil, keyDraft: keyDraft, keyStored: keyStored,
                                         note: "API 키를 저장하지 못했어요 (한 줄로 된 키만 돼요). 입력한 키는 그대로 있어요.",
                                         keyFailed: true)
                }
                stored = true
            }
            guard stored else { return ExternalApply(url: nil, keyDraft: "", keyStored: false, note: "API 키를 넣어 줘.") }
            return ExternalApply(url: url, keyDraft: "", keyStored: true, note: "저장했어.")
        }
    }
    static let loopbackHosts: Set<String> = ["127.0.0.1", "::1", "localhost"]

    /// 로컬 태거: http(s) on this Mac only (127.0.0.1, ::1, localhost). Returns the base URL without a
    /// trailing slash; `mem` appends /v1/completions.
    static func checkLocal(_ text: String) -> FloatTaggerURLCheck {
        switch parse(text) {
        case .failure(let error): return .invalid(error.reason)
        case .success(let parts):
            guard parts.scheme == "http" || parts.scheme == "https" else {
                return .invalid("http:// 또는 https:// 로 시작하는 주소를 넣어 줘")
            }
            guard loopbackHosts.contains(parts.host) else {
                return .invalid("로컬 태거는 이 맥 주소(127.0.0.1, ::1, localhost)만 돼")
            }
            guard parts.path.isEmpty else { return .invalid("로컬 태거는 주소와 포트만 넣어 줘 (예: http://127.0.0.1:8081)") }
            return .valid(parts.base.lowercased())
        }
    }

    /// 외부 서버: https only, so the key never travels in the clear. A base path is allowed.
    static func checkExternal(_ text: String) -> FloatTaggerURLCheck {
        switch parse(text) {
        case .failure(let error): return .invalid(error.reason)
        case .success(let parts):
            guard parts.scheme == "https" else { return .invalid("외부 서버는 https:// 주소만 돼") }
            return .valid(parts.base)
        }
    }

    private struct Parts {
        let scheme: String
        let host: String
        let path: String
        let base: String
    }

    private static func parse(_ text: String) -> Result<Parts, ParseError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(ParseError("주소를 넣어 줘")) }
        // `mem` reads commas as a host list; one address only.
        guard !trimmed.contains(","), !trimmed.contains(where: \.isWhitespace) else {
            return .failure(ParseError("주소 하나만 넣어 줘"))
        }
        guard let components = URLComponents(string: trimmed), let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty else {
            return .failure(ParseError("주소 형식이 아니야 (예: http://127.0.0.1:8081)"))
        }
        guard components.user == nil, components.password == nil else {
            return .failure(ParseError("주소에 아이디·비밀번호는 넣지 마"))
        }
        guard components.query == nil, components.fragment == nil else {
            return .failure(ParseError("주소에 ?·# 뒤 값은 넣지 마"))
        }
        // `mem` matches the scheme (and the loopback host) case-sensitively.
        var base = scheme + trimmed.dropFirst(scheme.count)
        while base.hasSuffix("/") { base.removeLast() }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        let bareHost = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        return .success(Parts(scheme: scheme, host: bareHost, path: path, base: base))
    }

    private struct ParseError: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    /// User env first (unchanged behavior), then the settings, embedded by default.
    static func resolve(processEnv: [String: String], settings: FloatTaggerSourceSettings) -> FloatTaggerSourceResolution {
        if let url = FloatTaggerServer.userOverride(processEnv) { return .userOverride(url) }
        switch settings.kind {
        case .embedded:
            return .embedded
        case .local:
            switch checkLocal(settings.localURL) {
            case .valid(let url): return .local(url)
            case .invalid(let reason): return .invalid(.local, reason)
            }
        case .external:
            switch checkExternal(settings.externalURL) {
            case .valid(let url): return .external(url)
            case .invalid(let reason): return .invalid(.external, reason)
            }
        }
    }

    /// What FloatMemoryCLI adds to `mem`'s environment. `mem` only takes its key from a file and
    /// will not call a tagger without one. The embedded server's tagger.key goes only to the
    /// embedded server; a local listener gets its own throwaway random key file (it guards nothing);
    /// the external choice its own file (FloatTaggerExternalKey writes it from the Keychain while
    /// that option is active).
    static func environment(_ resolution: FloatTaggerSourceResolution, processEnv: [String: String], embeddedURL: String?,
                            keyFile: String, localKeyFile: String, externalKeyFile: String) -> [String: String] {
        switch resolution {
        case .userOverride(let url):
            var env = [FloatTaggerServer.urlKey: url]
            if let key = processEnv[FloatTaggerServer.keyFileKey], !key.isEmpty { env[FloatTaggerServer.keyFileKey] = key }
            return env
        case .embedded:
            guard let embeddedURL else { return [:] }
            return [FloatTaggerServer.urlKey: embeddedURL, FloatTaggerServer.keyFileKey: keyFile]
        case .local(let url):
            return [FloatTaggerServer.urlKey: url, FloatTaggerServer.keyFileKey: localKeyFile]
        case .external(let url):
            return [FloatTaggerServer.urlKey: url, FloatTaggerServer.keyFileKey: externalKeyFile]
        case .invalid:
            return [:]
        }
    }

    /// One log line per resolution, with scheme://host:port only: a user-set MEM_TAGGER_URL may
    /// carry userinfo, a path or query tokens, and none of that reaches the log.
    static func logLine(_ resolution: FloatTaggerSourceResolution) -> String {
        switch resolution {
        case .userOverride(let url): "tagger: MEM_TAGGER_URL override \(originList(url))"
        case .embedded: "tagger: embedded"
        case .local(let url): "tagger: local tagger \(originList(url))"
        case .external(let url): "tagger: external server \(originList(url))"
        case .invalid(let kind, _): "tagger: \(kind.rawValue) has no usable address"
        }
    }

    /// scheme://host[:port] of a URL, nil when it has no scheme and host.
    static func origin(_ url: String) -> String? {
        guard let components = URLComponents(string: url.trimmingCharacters(in: .whitespaces)),
              let scheme = components.scheme?.lowercased(), let host = components.host, !host.isEmpty else { return nil }
        let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(shownHost)" + (components.port.map { ":\($0)" } ?? "")
    }

    /// `mem` reads MEM_TAGGER_URL as a comma-separated list; each entry reduced to its origin.
    private static func originList(_ value: String) -> String {
        value.split(separator: ",").map { origin(String($0)) ?? "(unparsed)" }.joined(separator: ",")
    }

    // MARK: 연결 확인

    /// GET <base>/health, with the key as a Bearer header for the external server.
    static func healthRequest(baseURL: String, key: String?) -> URLRequest? {
        guard let url = URL(string: baseURL + "/health") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        request.setValue("floaterm", forHTTPHeaderField: "User-Agent")
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return request
    }

    static func healthText(status: Int?) -> String {
        switch status {
        case 200: "연결됨 (HTTP 200)"
        case .some(let code): "연결 실패 (HTTP \(code))"
        case nil: "연결 실패 (응답 없음)"
        }
    }

    /// Calls back with the HTTP status on an arbitrary queue. Redirects are refused so the key never
    /// follows to another host.
    static func checkHealth(baseURL: String, key: String?, done: @escaping @Sendable (Int?) -> Void) {
        guard let request = healthRequest(baseURL: baseURL, key: key) else {
            done(nil)
            return
        }
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        session.dataTask(with: request) { _, response, _ in
            session.finishTasksAndInvalidate()
            done((response as? HTTPURLResponse)?.statusCode)
        }.resume()
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

/// The external server's API key: a self-only login Keychain item (FloatKeychainSecretStore, like the
/// owner bot token), never UserDefaults or logs.
///
/// `mem` reads its tagger key only from a 0600 file (MEM_TAGGER_KEY_FILE), so while 외부 서버 is the
/// active choice FloatTagger writes the key to `tagger-external.key` in the memory folder (0700),
/// the same way the embedded server's `tagger.key` lives there. Switching to another choice, turning
/// memory off or quitting empties that file again.
struct FloatTaggerExternalKey {
    static let service = "do.float.term.tagger-key"
    static let account = "api-key"
    static let maxLength = 4096
    private static let logger = Logger(subsystem: "do.float.term", category: "tagger")

    let store: FloatSecretStore
    let file: URL
    let selfApp: String?

    init(store: FloatSecretStore = FloatKeychainSecretStore(service: service, account: account,
                                                            label: "Floaterm tagger API key"),
         file: URL = FloatTaggerFiles.externalKeyFile,
         selfApp: String? = FloatKeychainAccessCheck.selfApp) {
        self.store = store
        self.file = file
        self.selfApp = selfApp
    }

    /// Printable, one line, not empty, not huge (it ends up in an HTTP header).
    static func normalized(_ key: String) -> String? {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxLength,
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f }) else { return nil }
        return trimmed
    }

    /// Replaces the stored key with a fresh self-only item.
    func save(_ key: String) -> Bool {
        guard let value = Self.normalized(key) else { return false }
        return store.replace(with: Data(value.utf8)) == .added
    }

    var isStored: Bool { read() != nil }

    func read() -> String? {
        switch store.trustedRead(selfApp: selfApp) {
        case .found(let data):
            return String(data: data, encoding: .utf8).flatMap(Self.normalized)
        case .missing:
            return nil
        case .failed(let status):
            Self.logger.error("tagger key item unreadable or not FloatTerm's own (status \(status, privacy: .public)); save the key again")
            return nil
        }
    }

    /// Writes the stored key to the 0600 file `mem` reads. False when there is no key to write.
    @discardableResult
    func writeFile() -> Bool {
        guard let key = read() else {
            clearFile()
            return false
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            if !fm.fileExists(atPath: file.path) {
                guard fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            // Tighten before the key goes in, in case the file was created wider by someone else.
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data(key.utf8))
            return true
        } catch {
            Self.logger.error("tagger key file not written: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Empties the file (it stays, 0600 and empty); `mem` then tags nothing with it.
    func clearFile() {
        guard FileManager.default.fileExists(atPath: file.path),
              let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        try? handle.truncate(atOffset: 0)
    }
}
