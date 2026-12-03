import CryptoKit
import Foundation
import LocalAuthentication
import OSLog
import Security

/// Which credential a claude launch gets, and whether the account still needs a /login for cloud.
///
/// Claude Code ranks CLAUDE_CODE_OAUTH_TOKEN (setup-token, inference-only) above /login
/// (docs: authentication precedence, ranks 5 and 7). A stored token therefore hides the
/// account's /login credentials, and cloud features (RemoteTrigger, claude.ai connectors)
/// fail with 401 oauth_scope_insufficient. Rule: /login credentials win. The stored token is
/// only a fallback, so a session still starts when the account has never logged in.
enum FloatClaudeLoginPolicy {
    private static let logger = Logger(subsystem: "do.float.term", category: "login")

    struct Decision: Equatable {
        /// Hand the stored long-lived token to this launch.
        let injectStoredToken: Bool
        /// No /login credentials: the account needs "Claude 클라우드 연결" before cloud features work.
        let cloudLoginNeeded: Bool
    }

    /// `tokenPreferred`: the account's /login failed with an auth error, so its stored token wins
    /// from then on (see FloatClaudeTokenPreference).
    static func decide(hasLoginCredentials: Bool, hasStoredToken: Bool, tokenPreferred: Bool = false) -> Decision {
        if tokenPreferred && hasStoredToken {
            return Decision(injectStoredToken: true, cloudLoginNeeded: true)
        }
        guard !hasLoginCredentials else {
            return Decision(injectStoredToken: false, cloudLoginNeeded: false)
        }
        return Decision(injectStoredToken: hasStoredToken, cloudLoginNeeded: true)
    }

    /// Keychain service Claude Code uses for /login credentials. The default login keeps the bare name;
    /// a CLAUDE_CONFIG_DIR login adds the first 4 bytes (8 hex digits) of SHA-256 over that directory path.
    /// e.g. /Users/you/.claude-profiles/a3 -> "Claude Code-credentials-973fe216".
    static func keychainService(configDirectory: URL?) -> String {
        let base = "Claude Code-credentials"
        guard let configDirectory else { return base }
        let digest = SHA256.hash(data: Data(configDirectory.path.utf8))
        return base + "-" + digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// Where Claude Code keeps this login: the profile's config dir, or ~/.claude for the default login.
    static func configDirectory(for profile: FloatProfile) -> URL {
        profile.configDirectory
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude", isDirectory: true)
    }

    /// What one credentials blob says about /login.
    enum CredentialsCheck: Equatable {
        /// A dictionary with a claudeAiOauth block: a /login.
        case login
        /// A dictionary without a claudeAiOauth block (for example only mcpOAuth): not a /login.
        case noLogin
        /// Not a JSON dictionary: not definitive, so it counts as present.
        case unknown
    }

    /// Only a parsed dictionary without claudeAiOauth is "no login". Values are never returned or logged.
    static func credentialsCheck(_ data: Data) -> CredentialsCheck {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .unknown }
        return object["claudeAiOauth"] is [String: Any] ? .login : .noLogin
    }

    /// Present unless every item parses as a dictionary without a login. No items means no login.
    static func loginPresent(in items: [Data]) -> Bool {
        items.contains { credentialsCheck($0) != .noLogin }
    }

    /// Whether the account has /login credentials. Reads with keychain UI disabled, so nothing prompts.
    /// Any read that is not definitive counts as present, so a locked keychain never makes FloatTerm
    /// inject the stored token over an existing /login.
    static func hasLoginCredentials(_ profile: FloatProfile) -> Bool {
        let file = configDirectory(for: profile).appendingPathComponent(".credentials.json")
        if FileManager.default.fileExists(atPath: file.path) {
            // An unreadable file is not definitive, so it counts as present.
            guard let data = try? Data(contentsOf: file) else { return true }
            if credentialsCheck(data) != .noLogin { return true }
        }
        return keychainHasLogin(service: keychainService(configDirectory: profile.configDirectory))
    }

    /// Presence only: does any item exist for the service. Never reads item data.
    ///
    /// Reading data (kSecReturnData) on the legacy file-based keychain decrypts the item and runs its
    /// ACL check, which shows the SecurityAgent prompt even with interactionNotAllowed and
    /// kSecUseAuthenticationUIFail set; on 2026-10-27 that prompt held the main thread for ~5 hours.
    /// Attributes carry nothing that tells a /login item from an mcpOAuth-only one, so an existing item
    /// counts as a login. That errs toward "present", the same side as every non-definitive read here:
    /// the stored token never overrides a real /login. The .credentials.json file is still parsed.
    private static func keychainHasLogin(service: String) -> Bool {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(keychainPresenceQuery(service: service) as CFDictionary, &result)
        switch status {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default:
            // Locked keychain, interaction not allowed, and anything else. Only the status is logged.
            logger.notice("keychain login presence not definitive status=\(status, privacy: .public); treated as present")
            return true
        }
    }

    /// The presence query: attributes only, UI disabled. Internal for the regression test.
    static func keychainPresenceQuery(service: String) -> [String: Any] {
        // kSecUseAuthenticationUI is deprecated, but the LAContext flag alone does not cover the
        // legacy file-keychain ACL, so both are set.
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
            kSecUseAuthenticationContext as String: context,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        ]
    }

    /// A single match comes back as a dictionary, several as an array.
    private static func keychainRows(_ result: CFTypeRef?) -> [[String: Any]] {
        if let rows = result as? [[String: Any]] { return rows }
        if let row = result as? [String: Any] { return [row] }
        return []
    }

    /// When the account's /login was last written: the credentials file or the keychain item,
    /// whichever is newer. Attributes only, never the secret; nil when neither is readable.
    static func credentialsUpdatedAt(_ profile: FloatProfile) -> Date? {
        let file = configDirectory(for: profile).appendingPathComponent(".credentials.json")
        let fileDate = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        let keychainDate = keychainModifiedAt(service: keychainService(configDirectory: profile.configDirectory))
        return [fileDate, keychainDate].compactMap { $0 }.max()
    }

    private static func keychainModifiedAt(service: String) -> Date? {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecUseAuthenticationContext as String: context,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return keychainRows(result).compactMap { $0[kSecAttrModificationDate as String] as? Date }.max()
    }

    /// The mirror file a launch line may read the token from, after the policy.
    /// Nil when the account's /login credentials win, or when no token is stored.
    /// Every launch path (preset, restore, switch, resume, token fallback) comes through here.
    static func launchTokenFile(for profile: FloatProfile,
                                store: FloatClaudeTokenStore = .shared,
                                hasLogin: (FloatProfile) -> Bool = { FloatClaudeLoginCache.shared.hasLogin($0) },
                                tokenPreferred: (FloatProfile) -> Bool = { FloatClaudeTokenPreference.shared.isPreferred($0.id) }) -> URL? {
        let file = store.tokenFile(for: profile.id)
        let preferred = file != nil && tokenPreferred(profile)
        // A preferred account skips the keychain read: its /login is known to fail.
        let decision = decide(hasLoginCredentials: preferred || hasLogin(profile), hasStoredToken: file != nil,
                              tokenPreferred: preferred)
        if decision.cloudLoginNeeded {
            FloatCloudLoginState.shared.markNeeded(profile)
        } else {
            FloatCloudLoginState.shared.markReady(profile)
        }
        return decision.injectStoredToken ? file : nil
    }
}

/// Per-pane record of a token fallback after a login failure. One fallback per failure window:
/// the window closes when the pane finishes a turn, so a failure that comes back during the
/// fallback goes to account switching instead of looping.
struct FloatTokenFallbackLedger {
    enum Action: Equatable {
        /// Relaunch the same session on the same account with the stored token.
        case tokenFallback
        /// Move the pane to another account (the behavior before the fallback existed).
        case switchAccount
    }

    /// Pane ID → when its token fallback started.
    private(set) var triedAt: [String: Date] = [:]

    func action(paneID: String, hasStoredToken: Bool) -> Action {
        hasStoredToken && triedAt[paneID] == nil ? .tokenFallback : .switchAccount
    }

    mutating func record(paneID: String, at date: Date) {
        triedAt[paneID] = date
    }

    mutating func clear(paneID: String) {
        triedAt[paneID] = nil
    }
}

/// Accounts whose /login failed with an auth error (401) while a stored 1-year token exists.
/// Several panes share one profile's /login and rotate its refresh token, so the failure comes back;
/// from the first failure on, every launch of the account takes the stored token instead.
/// Persisted in UserDefaults (profile ID → when it was marked). Cleared only by a fresh login:
/// a login mark newer than the failure (manual or auto login, or a finished "Claude 클라우드 연결").
/// Main thread only. Events: auth_token_preferred, auth_token_preference_cleared.
final class FloatClaudeTokenPreference: ObservableObject {
    static let shared = FloatClaudeTokenPreference()
    static let defaultsKey = "floatTokenPreferredAccounts"
    static let loginFirstKey = "floatLoginFirstAccounts"

    /// Profile ID → when its /login failed and the token took over.
    @Published private(set) var preferredAt: [String: Date]
    /// Profiles set to "일반 로그인 우선": turning it on drops the token mark, so /login (which cloud
    /// features need) gets another try. A /login 401 after that marks the account again like any other:
    /// a broken /login gives no cloud either, and staying on it only repeats the API error
    /// (otherwise a pane keeps hitting API errors instead of using its long-lived token).
    @Published private(set) var loginFirst: Set<String>

    private let defaults: UserDefaults
    /// When the account last finished a fresh login (FloatAuthHealthStore login mark).
    private let loginMark: (String) -> Date?

    init(defaults: UserDefaults = .standard,
         loginMark: @escaping (String) -> Date? = { FloatAuthHealthStore.shared.loginMarkDate($0) }) {
        self.defaults = defaults
        self.loginMark = loginMark
        let stored = defaults.dictionary(forKey: Self.defaultsKey) as? [String: Double] ?? [:]
        preferredAt = stored.mapValues { Date(timeIntervalSince1970: $0) }
        loginFirst = Set(defaults.stringArray(forKey: Self.loginFirstKey) ?? [])
    }

    func setLoginFirst(_ profile: FloatProfile, _ on: Bool) {
        guard loginFirst.contains(profile.id) != on else { return }
        if on { loginFirst.insert(profile.id) } else { loginFirst.remove(profile.id) }
        defaults.set(loginFirst.sorted(), forKey: Self.loginFirstKey)
        FloatEvents.record("auth_login_first", paneID: "", profile: profile, fields: ["on": on])
        if on { clear(profile) }
    }

    /// Only a failure of the /login itself marks the account: a launch that already carried the
    /// token failed on the token, and an account without a stored token has nothing to prefer.
    static func shouldMark(hasStoredToken: Bool, launchCarriedToken: Bool) -> Bool {
        hasStoredToken && !launchCarriedToken
    }

    /// A login finished after the mark is a fresh one, so the mark no longer holds.
    static func stillPreferred(markedAt: Date, lastLogin: Date?) -> Bool {
        guard let lastLogin else { return true }
        return lastLogin <= markedAt
    }

    /// True when newly marked. A later failure keeps the first timestamp.
    @discardableResult
    func mark(_ profile: FloatProfile, at date: Date = Date()) -> Bool {
        guard !isPreferred(profile.id) else { return false }
        preferredAt[profile.id] = date
        save()
        FloatEvents.record("auth_token_preferred", paneID: "", profile: profile, now: date)
        return true
    }

    /// Read-only, so a view can ask during its update. `prune` drops marks a fresh login ended.
    #if DEBUG
    static var automationPreferred: ((String) -> Bool)?
    #endif

    func isPreferred(_ profileID: String) -> Bool {
        #if DEBUG
        if let automationPreferred = Self.automationPreferred { return automationPreferred(profileID) }
        #endif
        guard let markedAt = preferredAt[profileID] else { return false }
        return Self.stillPreferred(markedAt: markedAt, lastLogin: loginMark(profileID))
    }

    func clear(_ profile: FloatProfile) {
        guard preferredAt[profile.id] != nil else { return }
        preferredAt[profile.id] = nil
        save()
        FloatEvents.record("auth_token_preference_cleared", paneID: "", profile: profile)
    }

    /// Removes the marks of accounts that logged in again since their failure. Returns their profile IDs.
    @discardableResult
    func prune() -> [String] {
        let ended = preferredAt.keys.filter { !isPreferred($0) }.sorted()
        guard !ended.isEmpty else { return [] }
        for id in ended {
            preferredAt[id] = nil
            // A deleted profile must not be logged as the default login: name it by ID only.
            let profile = FloatProfileStore.shared.all.first { $0.id == id }
            FloatEvents.record("auth_token_preference_cleared", paneID: "", profile: profile,
                               fields: profile == nil ? ["profileID": id] : [:])
        }
        save()
        return ended
    }

    private func save() {
        defaults.set(preferredAt.mapValues(\.timeIntervalSince1970), forKey: Self.defaultsKey)
    }
}

/// Presence checks for /login credentials, one per account, reused for a short time.
/// Callers may be on the main thread, so the check itself runs on a background queue and a caller
/// waits at most `timeout`. A check that does not finish in time (a Security call stuck behind a
/// prompt) answers with the last known value, or "present" when there is none, and keeps running;
/// its result fills the cache when it lands. At most one check per account is in flight.
final class FloatClaudeLoginCache {
    static let shared = FloatClaudeLoginCache()
    private static let logger = Logger(subsystem: "do.float.term", category: "login")

    /// Seconds a presence answer is reused before the keychain is asked again.
    static let ttl: TimeInterval = 60
    /// Longest a caller waits for one check.
    static let defaultTimeout: TimeInterval = 2

    private let lock = NSLock()
    private var entries: [String: (value: Bool, checkedAt: Date)] = [:]
    private var inFlight: Set<String> = []
    private let check: (FloatProfile) -> Bool
    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "do.float.term.login-check", qos: .utility, attributes: .concurrent)

    init(check: @escaping (FloatProfile) -> Bool = FloatClaudeLoginPolicy.hasLoginCredentials,
         timeout: TimeInterval = FloatClaudeLoginCache.defaultTimeout) {
        self.check = check
        self.timeout = timeout
    }

    #if DEBUG
    static var automationLogin: ((FloatProfile) -> Bool)?
    #endif

    func hasLogin(_ profile: FloatProfile, now: Date = Date()) -> Bool {
        #if DEBUG
        if let automationLogin = Self.automationLogin { return automationLogin(profile) }
        #endif
        lock.lock()
        let entry = entries[profile.id]
        lock.unlock()
        if let entry, now.timeIntervalSince(entry.checkedAt) < Self.ttl {
            return entry.value
        }
        return refresh(profile, now: now)
    }

    /// Asks again, ignoring the cache (used while waiting for a /login to finish).
    @discardableResult
    func refresh(_ profile: FloatProfile, now: Date = Date()) -> Bool {
        let id = profile.id
        lock.lock()
        // Not definitive until a check answers, so it counts as present.
        let fallback = entries[id]?.value ?? true
        guard inFlight.insert(id).inserted else {
            lock.unlock()
            return fallback
        }
        lock.unlock()

        let done = DispatchSemaphore(value: 0)
        let check = self.check
        queue.async { [weak self] in
            let value = check(profile)
            if let self {
                self.lock.lock()
                self.entries[id] = (value, now)
                self.inFlight.remove(id)
                self.lock.unlock()
            }
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else {
            Self.logger.notice("login presence check timed out profile=\(id, privacy: .public); using \(fallback, privacy: .public)")
            return fallback
        }
        lock.lock()
        defer { lock.unlock() }
        return entries[id]?.value ?? fallback
    }
}

/// Accounts whose launch fell back to the stored token because no /login exists.
/// The pane header shows the badge for them. One event per account until it is ready again.
final class FloatCloudLoginState: ObservableObject {
    static let shared = FloatCloudLoginState()

    /// Guards `storage`: callers are main-thread code in the app, but parallel tests (and any
    /// background path) mark and clear at once, and an unguarded Set write aborts the process.
    private let lock = NSLock()
    private var storage: Set<String> = []

    /// Profile IDs that need "Claude 클라우드 연결".
    var needed: Set<String> { lock.withLock { storage } }

    func markNeeded(_ profile: FloatProfile) {
        guard lock.withLock({ storage.insert(profile.id).inserted }) else { return }
        publishChange()
        FloatEvents.record("pane_cloud_login_needed", paneID: "", profile: profile)
    }

    func markReady(_ profile: FloatProfile) {
        guard lock.withLock({ storage.remove(profile.id) != nil }) else { return }
        publishChange()
    }

    /// Observers (the pane header) re-read `needed` on the main thread.
    private func publishChange() {
        if Thread.isMainThread {
            objectWillChange.send()
        } else {
            DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
        }
    }

    /// Badge rule for one pane: the pane's account (live usage first, then the launch's account).
    func needsLogin(paneID: String, launchProfileID: String?) -> Bool {
        let store = FloatProfileStore.shared
        let profile: FloatProfile
        if let status = FloatUsageMonitor.shared.byPane[paneID] {
            profile = store.profile(configDirectory: status.configDirectory)
        } else {
            profile = store.profile(id: launchProfileID)
        }
        return needed.contains(profile.id)
    }
}
