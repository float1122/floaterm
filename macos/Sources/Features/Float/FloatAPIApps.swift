import CryptoKit
import Foundation
import OSLog

/// One app the owner connected in Settings ▸ 연결된 앱. Only a salted SHA-256 of its token secret is kept.
struct FloatAPIApp: Codable, Equatable, Identifiable {
    struct Secret: Codable, Equatable {
        /// Base64 of 16 random bytes.
        var salt: String
        /// Hex SHA-256 of salt bytes + the token secret (UTF-8).
        var hash: String
        /// Set on the previous secret after a rotation: it keeps working until then.
        var validUntil: Date?
    }

    /// 8 lowercase hex characters; also the middle part of the token.
    var id: String
    var name: String
    var scopes: [String]
    /// Dangerous scopes whose every call asks the owner first.
    var askScopes: [String]
    /// Origins (scheme://host[:port]) a browser page may call from. Empty: any request with an Origin is refused.
    var allowedOrigins: [String]
    var createdAt: Date
    var expiresAt: Date?
    var secret: Secret
    var previous: Secret?
    var lastUsedAt: Date?
    /// Hex HMAC-SHA256 of this entry (encoded with `mac` nil), keyed by a Keychain secret. An entry whose MAC does
    /// not match — edited by another program of this user — is dropped on load.
    var mac: String?
    /// Internet app (api_app_issue): only these tools, even inside its scopes, and panes_list without the
    /// account email and working directory. nil = every tool of its scopes (Settings apps, unchanged). Kept
    /// last and left out of the file when nil, so entries saved before it keep their MAC.
    var tools: [String]? = nil
    /// An outside assistant (Settings ▸ 외부 AI 비서 연결): todo_list shows only the to-dos handed to it
    /// ("agent:<id>") or made by it, and list_get never gives the to-do list. nil (apps made before it, and
    /// api_app_issue apps) = unchanged. Left out of the file when nil, like `tools`, so older entries keep their MAC.
    var ownTodosOnly: Bool? = nil

    var id8: String { id }
    var isAssistant: Bool { ownTodosOnly == true }

    /// The only tools an internet app may ever have: what they return is fit to leave the Mac (panes_list
    /// trimmed by FloatAPIService.internetText). A tool joins only with its own output filter. todo_add (scope
    /// todo:write) is the one write: only for an app given that scope, with a fixed source and only id and title
    /// back (FloatTodoTools.Caller, FloatAPIService.internetText).
    static let internetTools: Set<String> = ["list_get", "lists_all", "panes_list", "schedule_list", "todo_add", "todo_list"]

    /// True when this app may call (and list) the tool; its scopes are checked separately. An internet app's
    /// saved list is cut to `internetTools` here too, so an entry holding anything else never reaches it.
    func allows(tool: String) -> Bool {
        tools.map { $0.contains(tool) && Self.internetTools.contains(tool) } ?? true
    }

    func isExpired(now: Date) -> Bool { expiresAt.map { $0 <= now } ?? false }
}

extension FloatAPIRegistry {
    /// True when a call of this scope must be confirmed by the owner first (forced, or chosen in Settings).
    static func mustAsk(scope: String, app: FloatAPIApp) -> Bool {
        forcedAsk.contains(scope) || app.askScopes.contains(scope)
    }

    /// The same for one call: also true for a peer write (isForcedAsk), whatever the app chose for the peer scope.
    static func mustAsk(tool: FloatAPITool, args: [String: Any], app: FloatAPIApp) -> Bool {
        isForcedAsk(tool: tool.name, scope: tool.scope, args: args) || app.askScopes.contains(tool.scope)
    }
}

/// api-apps.json (mode 600) in ~/.config/floaterm. Thread-safe.
final class FloatAPIAppStore {
    static let shared = FloatAPIAppStore(file: FloatPeerPaths.configDirectory.appendingPathComponent("api-apps.json"))

    static let tokenPrefix = "ftk_"
    static let maxApps = 32
    static let maxName = 60
    static let maxOrigins = 8
    /// After a rotation the old token keeps working this long, so the app can switch without downtime.
    static let rotationGrace: TimeInterval = 10 * 60
    /// lastUsedAt is written at most this often per app.
    static let touchEvery: TimeInterval = 60

    enum Problem: Error, Equatable {
        case badName
        case unknownScope(String)
        case noScopes
        case dangerNotConfirmed([String])
        case badOrigin(String)
        /// A scope that a token with allowed origins can never hold (FloatAPIRegistry.noOriginScopes).
        case scopeWithOrigins(String)
        /// An allowlisted tool that is unknown, never callable over the API, or outside the app's scopes.
        case badTool(String)
        case tooMany
        case notFound
        case saveFailed
    }

    enum Auth: Equatable {
        /// `secretHash`: the stored hash of the secret that matched (current or previous), so a stream can end
        /// when that secret stops working.
        case ok(FloatAPIApp, secretHash: String)
        case malformed
        case unknown(id8: String)
        case expired(id8: String)
    }

    let file: URL
    private let lock = NSLock()
    private let now: () -> Date
    private let random: (Int) -> Data
    private let macKeySource: () -> SymmetricKey?
    private var macKey: SymmetricKey??
    private let generationStore: FloatAPIAppsGeneration
    /// The generation read with the file (kept outside it); the next save writes one more.
    private var generation: FloatAPIAppsGeneration.Read?
    private var cache: [FloatAPIApp]?
    // Recover the last trusted list if the Keychain confirms either side of an interrupted save.
    private var pendingSave: (previous: FloatAPIAppsGeneration.Read, attempted: UInt64, apps: [FloatAPIApp], revoking: String?)?
    private let revocationJournal: FloatAPIAppsRevocationJournal
    // A nil set means the journal could not be read. No apps are trusted until it can be read.
    private var pendingRevocations: Set<String>?
    private var observers: [() -> Void] = []
    private var reportedDrop = false
    private static let logger = Logger(subsystem: "do.float.term", category: "api")

    /// `macKey`: the integrity key (FloatAPIAppsKey: a self-only Keychain item). Nil = no key: nothing loads and
    /// nothing saves (fails closed). Read once, on first use. `generation`: the save counter kept outside the file
    /// (a self-only Keychain item), so an older copy of the file put back is refused.
    init(file: URL, now: @escaping () -> Date = Date.init, random: @escaping (Int) -> Data = FloatAPIAppStore.secureRandom,
         macKey: @escaping () -> SymmetricKey? = { FloatAPIAppsKey.loadOrCreate() },
         generation: FloatAPIAppsGeneration = .keychain) {
        self.file = file
        self.now = now
        self.random = random
        self.macKeySource = macKey
        self.generationStore = generation
        let journal = FloatAPIAppsRevocationJournal(folder: file.deletingLastPathComponent())
        self.revocationJournal = journal
        self.pendingRevocations = journal.read()
    }

    static func secureRandom(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "no secure random bytes")
        return Data(bytes)
    }

    /// Runs on the main thread after every change.
    func observe(_ block: @escaping () -> Void) {
        lock.lock()
        observers.append(block)
        lock.unlock()
    }

    var apps: [FloatAPIApp] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked() ?? []
    }

    var pendingRevocationIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return pendingRevocations?.sorted() ?? []
    }

    func app(id: String) -> FloatAPIApp? { apps.first { $0.id == id } }

    // MARK: Owner actions (Settings only)

    /// Creates an app and returns it with its token, shown once. Dangerous scopes need `confirmedDangerous`
    /// (the Settings confirmation): there is no other way to grant them.
    func create(name rawName: String, scopes: [String], askScopes: [String] = [], allowedOrigins: [String] = [],
                expiresAt: Date? = nil, tools: [String]? = nil, ownTodosOnly: Bool = false, registry: FloatAPIRegistry,
                confirmedDangerous: Bool) -> Result<(app: FloatAPIApp, token: String), Problem> {
        // Only an internet app can be an assistant: the filter rides on its fixed tool list.
        guard !ownTodosOnly || tools != nil else { return .failure(.badTool("")) }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= Self.maxName, !name.contains(where: { $0.isNewline }) else { return .failure(.badName) }
        let wanted = Array(Set(scopes)).sorted()
        guard !wanted.isEmpty else { return .failure(.noScopes) }
        if let unknown = wanted.first(where: { registry.scope(named: $0) == nil }) { return .failure(.unknownScope(unknown)) }
        let dangerous = wanted.filter { registry.isDangerous(scope: $0) }
        guard dangerous.isEmpty || confirmedDangerous else { return .failure(.dangerNotConfirmed(dangerous)) }
        let origins: [String]
        switch Self.normalizedOrigins(allowedOrigins) {
        case .failure(let problem): return .failure(problem)
        case .success(let list): origins = list
        }
        if !origins.isEmpty, let scope = wanted.first(where: { FloatAPIRegistry.noOriginScopes.contains($0) }) {
            return .failure(.scopeWithOrigins(scope))
        }
        var allowlist: [String]?
        if let tools {
            let list = Array(Set(tools)).sorted()
            guard !list.isEmpty else { return .failure(.badTool("")) }
            if let bad = list.first(where: { name in
                guard FloatAPIApp.internetTools.contains(name), let tool = registry.tool(named: name) else { return true }
                return !registry.isExposed(tool) || FloatAPIRegistry.isNeverName(name) || !wanted.contains(tool.scope)
            }) {
                return .failure(.badTool(bad))
            }
            allowlist = list
        }
        lock.lock()
        defer { lock.unlock() }
        guard var list = loadLocked() else { return .failure(.saveFailed) }
        guard list.count < Self.maxApps else { return .failure(.tooMany) }
        var id = Self.hex(random(4))
        while pendingRevocations?.contains(id) == true || list.contains(where: { $0.id == id }) { id = Self.hex(random(4)) }
        let secret = Self.makeSecret(random(32))
        let app = FloatAPIApp(id: id, name: name, scopes: wanted,
                              // Forced-ask scopes always ask (FloatAPIRegistry.forcedAsk); shown so in Settings.
                              askScopes: Array(Set(askScopes).union(FloatAPIRegistry.forcedAsk))
                                  .filter { dangerous.contains($0) }.sorted(),
                              allowedOrigins: origins, createdAt: now(), expiresAt: expiresAt,
                              secret: hashed(secret), previous: nil, lastUsedAt: nil, mac: nil, tools: allowlist,
                              ownTodosOnly: ownTodosOnly ? true : nil)
        list.append(app)
        guard saveLocked(list) else { return .failure(.saveFailed) }
        notify()
        return .success((app, Self.token(id: id, secret: secret)))
    }

    /// Removes the app: its tokens stop working at once.
    @discardableResult
    func revoke(id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasPending = pendingRevocations?.contains(id) == true
        guard var list = loadLocked(), var pending = pendingRevocations else { return false }
        if wasPending, !pending.contains(id) { return true } // Recovery saved this revoke while loading.
        guard pending.contains(id) || list.contains(where: { $0.id == id }) else {
            return false
        }
        pending.insert(id)
        pendingRevocations = pending
        // Record intent before the counter write, whose failure can leave either generation in place.
        if !revocationJournal.write(pending) {
            Self.logger.error("The pending API app revocation could not be recorded")
        }
        list.removeAll { $0.id == id }
        defer { notify() }
        guard saveLocked(list, revoking: id) else {
            cache?.removeAll { $0.id == id }
            return false
        }
        return clearPendingRevokeLocked(id)
    }

    /// A new token for the app; the old one keeps working for `rotationGrace`.
    func rotate(id: String) -> Result<String, Problem> {
        lock.lock()
        defer { lock.unlock() }
        guard var list = loadLocked() else { return .failure(.saveFailed) }
        guard let index = list.firstIndex(where: { $0.id == id }) else { return .failure(.notFound) }
        let secret = Self.makeSecret(random(32))
        var old = list[index].secret
        old.validUntil = now().addingTimeInterval(Self.rotationGrace)
        list[index].previous = old
        list[index].secret = hashed(secret)
        guard saveLocked(list) else { return .failure(.saveFailed) }
        notify()
        return .success(Self.token(id: id, secret: secret))
    }

    // MARK: Requests

    /// Checks a bearer token. Never logs or keeps the token.
    func authenticate(_ token: String) -> Auth {
        guard let parts = Self.parse(token) else { return .malformed }
        let at = now()
        lock.lock()
        defer { lock.unlock() }
        guard let app = loadLocked()?.first(where: { $0.id == parts.id }) else { return .unknown(id8: parts.id) }
        let current = Self.matches(parts.secret, app.secret)
        let previous = app.previous.map { old in Self.matches(parts.secret, old) && (old.validUntil.map { at < $0 } ?? false) } ?? false
        guard current || previous else { return .unknown(id8: parts.id) }
        guard !app.isExpired(now: at) else { return .expired(id8: parts.id) }
        return .ok(app, secretHash: current ? app.secret.hash : app.previous?.hash ?? "")
    }

    /// True while the secret with this stored hash still opens the app (current, or previous within its grace).
    func isSecretLive(appID: String, secretHash: String) -> Bool {
        let at = now()
        guard let app = app(id: appID), !app.isExpired(now: at), !secretHash.isEmpty else { return false }
        if app.secret.hash == secretHash { return true }
        guard let old = app.previous, old.hash == secretHash, let until = old.validUntil else { return false }
        return at < until
    }

    /// Records the last use (at most once a minute per app, so requests do not keep rewriting the file).
    func touch(id: String) {
        let at = now()
        lock.lock()
        defer { lock.unlock() }
        guard var list = loadLocked(), pendingRevocations?.isEmpty == true,
              let index = list.firstIndex(where: { $0.id == id }) else { return }
        if let last = list[index].lastUsedAt, at.timeIntervalSince(last) < Self.touchEvery { return }
        list[index].lastUsedAt = at
        // Expired rotation leftovers go at the same time.
        if let until = list[index].previous?.validUntil, until <= at { list[index].previous = nil }
        // In memory first, then the file at the same generation: a request never writes the Keychain counter, so a
        // failed write here can never leave the counter ahead of the file and lock every app out.
        cache = list
        _ = saveLocked(list, bumpGeneration: false)
    }

    // MARK: Pure helpers

    static func token(id: String, secret: String) -> String { tokenPrefix + id + "_" + secret }

    /// `ftk_<8 hex>_<43 base64url>` → its parts; nil for anything else.
    static func parse(_ token: String) -> (id: String, secret: String)? {
        guard token.hasPrefix(tokenPrefix), token.utf8.count == tokenPrefix.utf8.count + 8 + 1 + 43 else { return nil }
        let body = token.dropFirst(tokenPrefix.count)
        let id = String(body.prefix(8))
        let rest = body.dropFirst(8)
        guard rest.first == "_", isHex8(id) else { return nil }
        let secret = String(rest.dropFirst())
        guard secret.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        return (id, secret)
    }

    static func isHex8(_ text: String) -> Bool {
        text.count == 8 && text.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    static func makeSecret(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func digest(salt: Data, secret: String) -> Data {
        Data(SHA256.hash(data: salt + Data(secret.utf8)))
    }

    private func hashed(_ secret: String) -> FloatAPIApp.Secret {
        let salt = random(16)
        return .init(salt: salt.base64EncodedString(), hash: Self.hex(Self.digest(salt: salt, secret: secret)), validUntil: nil)
    }

    /// Constant-time comparison of the stored hash with the presented secret's.
    static func matches(_ secret: String, _ stored: FloatAPIApp.Secret) -> Bool {
        guard let salt = Data(base64Encoded: stored.salt), let expected = unhex(stored.hash), expected.count == 32 else { return false }
        let actual = digest(salt: salt, secret: secret)
        var difference: UInt8 = 0
        for (a, b) in zip(actual, expected) { difference |= a ^ b }
        return difference == 0
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func unhex(_ text: String) -> Data? {
        guard text.count % 2 == 0 else { return nil }
        var out = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    /// `scheme://host[:port]`, lowercased, http(s) only; "null" and paths are refused.
    static func normalizedOrigins(_ raw: [String]) -> Result<[String], Problem> {
        var out: [String] = []
        for entry in raw {
            let text = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !text.isEmpty else { continue }
            guard let url = URL(string: text), let scheme = url.scheme, scheme == "http" || scheme == "https",
                  let host = url.host, !host.isEmpty, url.path.isEmpty, url.query == nil, url.fragment == nil,
                  url.user == nil, url.password == nil else { return .failure(.badOrigin(entry)) }
            let origin = "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
            guard origin == text else { return .failure(.badOrigin(entry)) }
            if !out.contains(origin) { out.append(origin) }
        }
        guard out.count <= maxOrigins else { return .failure(.badOrigin("too many")) }
        return .success(out)
    }

    // MARK: File

    /// Version 2: the whole file carries one MAC (`mac`, over the body without it) and the save `generation`,
    /// which must equal the one kept in the Keychain next to the MAC key. Its entries carry no MAC of their own,
    /// so none can be lifted into a version-1 file. Version 1 (one MAC per entry, no generation) is read only
    /// while the Keychain item holds the key alone, i.e. until the first version-2 save; that item cannot be put
    /// back to its key-only form without reading the key (review M7/M-A2).
    struct FileBody: Codable {
        var version = 2
        var generation: UInt64?
        var apps: [FloatAPIApp]
        var mac: String?
    }

    private func keyLocked() -> SymmetricKey? {
        if let macKey { return macKey }
        let key = macKeySource()
        macKey = .some(key)
        return key
    }

    private func generationLocked() -> FloatAPIAppsGeneration.Read {
        if let generation, generation != .failed { return generation }
        let read = generationStore.read()
        generation = read
        if read == .failed { cache = nil }
        return read
    }

    private func loadLocked() -> [FloatAPIApp]? {
        if pendingRevocations == nil { pendingRevocations = revocationJournal.read() }
        guard let pendingRevocations else { return nil }
        if let cache { return cache }
        if generation == .failed, generationLocked() == .failed { return nil }
        if let pending = pendingSave {
            guard generation == pending.previous || generation == .value(pending.attempted) else {
                generation = .failed
                return nil
            }
            let apps = pending.apps.filter { !pendingRevocations.contains($0.id) }
            cache = apps
            // The counter took the attempted value, so the file is behind it: write the trusted list (revocations
            // applied, nothing new) at that value. Until it is written, a restart trusts nothing (fail closed).
            if generation == .value(pending.attempted), saveLocked(apps, bumpGeneration: false),
               let id = pending.revoking, clearPendingRevokeLocked(id) {
                notify()
            }
            return cache
        }
        var verified: [FloatAPIApp]?
        if let data = try? Data(contentsOf: file) {
            // Owner-only, whatever happened to the file in between.
            chmod(file.path, 0o600)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let body = try? decoder.decode(FileBody.self, from: data) {
                let key = keyLocked()
                let read = generationLocked()
                guard read != .failed else { return nil }
                verified = Self.verifiedApps(body, key: key, generation: read)
                let count = verified?.count ?? 0
                if count != body.apps.count, !reportedDrop {
                    reportedDrop = true
                    // Counts only: never names, ids or hashes.
                    Self.logger.error("api-apps.json: \(body.apps.count - count, privacy: .public) entries failed the integrity check and were ignored")
                }
            }
        }
        // After a restart, the counter may be ahead of the file. A retry must never seal an untrusted
        // list as empty and overwrite the connected apps.
        guard let list = verified ?? (pendingRevocations.isEmpty ? [] : nil) else { return nil }
        let active = list.filter { !pendingRevocations.contains($0.id) }
        cache = active
        return active
    }

    private func clearPendingRevokeLocked(_ id: String) -> Bool {
        guard var pending = pendingRevocations else { return false }
        pending.remove(id)
        guard revocationJournal.write(pending) else {
            Self.logger.error("The saved API app revocation could not be cleared from the journal")
            return false
        }
        pendingRevocations = pending
        return true
    }

    /// Pure: the apps a file body may be trusted with. No key or an unreadable generation: none. Version 2:
    /// all or none — the file MAC must match and its generation must be the stored one (an older copy put back
    /// to restore a revoked app or an old secret has a lower one). Version 1: only while no generation was ever
    /// stored next to the key, entries whose own MAC matches.
    static func trusted(_ body: FileBody, key: SymmetricKey?, generation: FloatAPIAppsGeneration.Read) -> [FloatAPIApp] {
        verifiedApps(body, key: key, generation: generation) ?? []
    }

    private static func verifiedApps(_ body: FileBody, key: SymmetricKey?, generation: FloatAPIAppsGeneration.Read) -> [FloatAPIApp]? {
        guard let key else { return nil }
        let apps = body.apps.filter { isHex8($0.id) }
        switch generation {
        case .failed:
            return nil
        case .missing:
            return body.version == 1 ? apps.filter { verify($0, key: key) } : nil
        case .value(let stored):
            guard body.version >= 2, body.generation == stored, verify(body, key: key) else { return nil }
            return apps
        }
    }

    /// `bumpGeneration` false (a use being recorded): the file is rewritten at the stored generation and the
    /// Keychain is not written; only owner actions (create, revoke, rotate) move the counter.
    private func saveLocked(_ list: [FloatAPIApp], bumpGeneration: Bool = true, revoking: String? = nil) -> Bool {
        guard let key = keyLocked() else { return false }
        let next: UInt64
        let previous = generationLocked()
        switch previous {
        case .failed: return false
        case .missing:
            // A version-1 file is upgraded by an owner save only.
            guard bumpGeneration else { return false }
            next = 1
        case .value(let stored):
            next = bumpGeneration ? stored &+ 1 : stored
        }
        // No per-entry MAC in version 2: the file MAC covers every entry.
        let sealed = list.map { app -> FloatAPIApp in
            var copy = app
            copy.mac = nil
            return copy
        }
        var body = FileBody(generation: next, apps: sealed)
        body.mac = Self.mac(of: body, key: key)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(body) else { return false }
        // The counter first, then the file. A failed file write then leaves the Keychain one
        // ahead of the file, which trusts nothing (fail-closed); the other order left the file ahead and the
        // stored generation behind, so an older copy put back after a restart matched it again.
        if bumpGeneration {
            guard generationStore.write(next) else {
                // The write may have landed. Either result retains the last trusted apps.
                if let cache { pendingSave = (previous, next, cache, revoking) }
                generation = .failed
                cache = nil
                return false
            }
            generation = .value(next)
        }
        guard (try? FloatPeerFiles.writePrivate(data, to: file)) != nil else {
            // Keep the previously trusted apps after a failed create or rotation. Revocations keep the reduced list.
            if bumpGeneration, let retained = revoking == nil ? cache : list {
                cache = retained
                pendingSave = (.value(next), next, retained, revoking)
            }
            return false
        }
        pendingSave = nil
        // The cache holds what a reload would give (dates at whole seconds, like the file).
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        cache = (try? decoder.decode(FileBody.self, from: data))?.apps ?? sealed
        return true
    }

    // MARK: Integrity

    /// The bytes an entry's MAC covers: the entry without `mac`, sorted keys, ISO-8601 dates (as in the file).
    static func canonical(_ app: FloatAPIApp) -> Data {
        var copy = app
        copy.mac = nil
        return encodeCanonical(copy)
    }

    /// The bytes the file MAC covers: the body without `mac`, same encoding.
    static func canonical(_ body: FileBody) -> Data {
        var copy = body
        copy.mac = nil
        return encodeCanonical(copy)
    }

    private static func encodeCanonical<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)) ?? Data()
    }

    static func mac(of app: FloatAPIApp, key: SymmetricKey) -> String {
        hex(Data(HMAC<SHA256>.authenticationCode(for: canonical(app), using: key)))
    }

    static func mac(of body: FileBody, key: SymmetricKey) -> String {
        hex(Data(HMAC<SHA256>.authenticationCode(for: canonical(body), using: key)))
    }

    /// Constant-time check of the entry's MAC.
    static func verify(_ app: FloatAPIApp, key: SymmetricKey) -> Bool {
        guard let stored = app.mac.flatMap(unhex), stored.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(stored, authenticating: canonical(app), using: key)
    }

    /// Constant-time check of the file MAC.
    static func verify(_ body: FileBody, key: SymmetricKey) -> Bool {
        guard let stored = body.mac.flatMap(unhex), stored.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(stored, authenticating: canonical(body), using: key)
    }

    /// Called with the lock held; observers run after it is released.
    private func notify() {
        let blocks = observers
        DispatchQueue.main.async { blocks.forEach { $0() } }
    }
}

/// Write-ahead ids only. Directory-relative operations keep reads and writes on the opened directory.
private struct FloatAPIAppsRevocationJournal {
    private static let name = "api-apps-pending-revocations.json"
    private static let maxBytes = 64 * 1024
    let folder: URL

    private func openFolder() -> Int32 {
        let path = folder.path
        // Darwin exposes the system temporary directories through these aliases.
        let absolute = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        return open(absolute, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    }

    private func hasNoExtendedACL(_ fd: Int32) -> Bool {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            return errno == ENOENT || errno == ENOTSUP
        }
        acl_free(UnsafeMutableRawPointer(acl))
        return false
    }

    func read() -> Set<String>? {
        let directory = openFolder()
        guard directory >= 0 else { return errno == ENOENT ? [] : nil }
        defer { close(directory) }
        let fd = openat(directory, Self.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? [] : nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              hasNoExtendedACL(directory),
              fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1, hasNoExtendedACL(fd),
              info.st_size <= Self.maxBytes,
              let data = try? handle.read(upToCount: Self.maxBytes + 1), data.count <= Self.maxBytes,
              let ids = try? JSONDecoder().decode([String].self, from: data),
              ids.allSatisfy(FloatAPIAppStore.isHex8) else { return nil }
        return Set(ids)
    }

    func write(_ ids: Set<String>) -> Bool {
        guard let data = try? JSONEncoder().encode(ids.sorted()), data.count <= Self.maxBytes else { return false }
        let directory = openFolder()
        guard directory >= 0 else { return false }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o700 == 0o700,
              hasNoExtendedACL(directory),
              fchmod(directory, 0o700) == 0 else { return false }
        let temp = ".\(Self.name).\(UUID().uuidString)"
        let fd = openat(directory, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        // renameat replaces the name itself if it is a link.
        guard fchmod(fd, 0o600) == 0, hasNoExtendedACL(fd), (try? handle.write(contentsOf: data)) != nil, fsync(fd) == 0,
              renameat(directory, temp, directory, Self.name) == 0 else {
            unlinkat(directory, temp, 0)
            return false
        }
        return true
    }
}

/// The api-apps.json integrity key: 32 random bytes in a self-only login Keychain item (like the peer and mobile
/// keys), created on first use. After the first version-2 save the same item also holds the save generation
/// (8 more bytes, `FloatAPIAppsGeneration.keychain`). Nil when the Keychain refuses or holds an item another
/// program made; the store then loads and saves nothing.
enum FloatAPIAppsKey {
    static let keyLength = 32
    static let withGenerationLength = keyLength + 8

    static var service: String { (Bundle.main.bundleIdentifier ?? "do.float.term") + ".api-apps" }

    static func store() -> FloatSecretStore {
        FloatKeychainSecretStore(service: service, account: "hmac", label: "Floaterm connected apps integrity key")
    }

    static func loadOrCreate(store: FloatSecretStore = store(),
                             selfApp: String? = FloatKeychainAccessCheck.selfApp) -> SymmetricKey? {
        switch store.trustedRead(selfApp: selfApp) {
        case .found(let data):
            guard data.count == keyLength || data.count == withGenerationLength else { return nil }
            return SymmetricKey(data: data.prefix(keyLength))
        case .missing:
            let bytes = FloatAPIAppStore.secureRandom(keyLength)
            return store.replace(with: bytes) == .added ? SymmetricKey(data: bytes) : nil
        case .failed:
            return nil
        }
    }
}

/// The api-apps.json save counter, kept outside the file: in the app, 8 big-endian bytes after the MAC key in its
/// Keychain item. Every save writes one more; a file whose generation differs is refused. Sharing the key's item
/// means the counter cannot be deleted on its own to reopen the version-1 path: deleting the item loses the key,
/// and no old entry verifies under the new one (review M-A2).
struct FloatAPIAppsGeneration {
    enum Read: Equatable {
        case value(UInt64)
        case missing
        case failed
    }

    var read: () -> Read
    var write: (UInt64) -> Bool

    static var keychain: FloatAPIAppsGeneration {
        withKey(in: FloatAPIAppsKey.store(),
                legacy: FloatKeychainSecretStore(service: FloatAPIAppsKey.service, account: "generation",
                                                 label: "Floaterm connected apps generation"))
    }

    /// The counter in the key's item: key only = none stored yet (`.missing`), key + 8 bytes = that value.
    /// Writing changes the item in place (`update`), so the key is never gone for a moment. `legacy`: the item an
    /// earlier build kept the counter in on its own; a key-only item takes its value over once, then it is removed.
    static func withKey(in store: FloatSecretStore, legacy: FloatSecretStore? = nil,
                        selfApp: String? = FloatKeychainAccessCheck.selfApp) -> FloatAPIAppsGeneration {
        let keyLength = FloatAPIAppsKey.keyLength
        func write(_ value: UInt64) -> Bool {
            guard case .found(let data) = store.trustedRead(selfApp: selfApp),
                  data.count == keyLength || data.count == FloatAPIAppsKey.withGenerationLength else { return false }
            return store.update(data.prefix(keyLength) + counterBytes(value))
        }
        return FloatAPIAppsGeneration(
            read: {
                switch store.trustedRead(selfApp: selfApp) {
                case .found(let data) where data.count == keyLength:
                    guard let legacy else { return .missing }
                    switch legacy.trustedRead(selfApp: selfApp) {
                    case .missing:
                        return .missing
                    case .found(let old) where old.count == 8:
                        let value = counter(old)
                        guard write(value) else { return .failed }
                        legacy.delete()
                        return .value(value)
                    case .found, .failed:
                        return .failed
                    }
                case .found(let data) where data.count == FloatAPIAppsKey.withGenerationLength:
                    return .value(counter(data.suffix(8)))
                case .found, .failed:
                    return .failed
                case .missing:
                    return .missing
                }
            },
            write: write)
    }

    static func counter(_ bytes: Data) -> UInt64 { bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }

    static func counterBytes(_ value: UInt64) -> Data {
        Data((0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> (UInt64($0) * 8)) })
    }
}
