import Foundation
import OSLog

/// A Claude Code login. Each non-default profile is its own CLAUDE_CONFIG_DIR,
/// so it has its own credentials, while settings, hooks, plugins and session
/// history are shared with ~/.claude via symlinks (so `--resume` works across
/// accounts).
struct FloatProfile: Codable, Identifiable, Equatable, Hashable {
    static let defaultID = "default"

    var id: String
    var name: String

    var isDefault: Bool { id == Self.defaultID }

    static let builtInDefaultName = "기본 계정"
    /// UserDefaults key for the built-in login's display name (absent or blank = builtInDefaultName).
    /// Only the shown name changes: the id, ~/.claude and every stored reference stay "default".
    static let defaultNameKey = "FloatDefaultProfileName"

    static var `default`: FloatProfile { FloatProfile(id: defaultID, name: defaultDisplayName(in: .standard)) }

    static let defaultNameMaxLength = 40

    static func defaultDisplayName(in defaults: UserDefaults) -> String {
        let stored = cleanDefaultName(defaults.string(forKey: defaultNameKey) ?? "")
        return stored.isEmpty ? builtInDefaultName : stored
    }

    /// Drops control and format characters (newlines, bidi overrides), trims, and caps the length,
    /// because the name reaches menus, logs, Telegram text and other panes' tool output.
    static func cleanDefaultName(_ raw: String) -> String {
        let scalars = raw.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return false
            default: return true
            }
        }
        let trimmed = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(defaultNameMaxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The directory passed as CLAUDE_CONFIG_DIR, or nil for the default login.
    var configDirectory: URL? {
        isDefault ? nil : FloatProfileStore.profilesRoot.appendingPathComponent(id, isDirectory: true)
    }

    /// Where Claude Code keeps the account info (`oauthAccount`).
    var accountFile: URL {
        if let configDirectory { return configDirectory.appendingPathComponent(".claude.json") }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude.json")
    }
}

struct FloatAccount: Codable, Equatable {
    var email: String
    var organization: String?
    /// The Claude account UUID when Claude Code reports one.
    var accountUuid: String? = nil
    /// The organization the login uses. One person (one account UUID) can log in
    /// to several organizations (personal Max, Team), and each has its own quota.
    var organizationUuid: String? = nil

    /// Same account: the UUIDs when both have one, else the email (case-insensitive).
    /// Logins of one person in different organizations are different accounts.
    func isSameAccount(as other: FloatAccount) -> Bool {
        if let organizationUuid, let otherOrg = other.organizationUuid, organizationUuid != otherOrg { return false }
        if let accountUuid, let otherUUID = other.accountUuid { return accountUuid == otherUUID }
        return email.lowercased() == other.email.lowercased()
    }

    /// Short label for tight places: the part before "@".
    var shortLabel: String {
        email.split(separator: "@").first.map(String.init) ?? email
    }
}

final class FloatProfileStore: ObservableObject {
    static let shared = FloatProfileStore(fileURL: FloatPaths.supportDirectory.appendingPathComponent("profiles.json"))

    private static let logger = Logger(subsystem: "do.float.term", category: "profiles")

    static var profilesRoot: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude-profiles", isDirectory: true)
    }

    static var sharedClaudeDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude", isDirectory: true)
    }

    /// Entries in ~/.claude that must NOT be shared between logins.
    private static let unsharedEntries: Set<String> = [".credentials.json", ".claude.json", ".claude.json.lock", "backups"]

    /// UserDefaults key for the designated default login (absent = built-in ~/.claude).
    static let defaultProfileKey = "floatDefaultProfileID"

    @Published private(set) var custom: [FloatProfile] = []
    @Published private(set) var accounts: [String: FloatAccount] = [:]
    /// Stored ID of the designated default login; nil = built-in ~/.claude.
    @Published private(set) var defaultProfileID: String?
    /// Profile ID → the new login email, for logins that changed account (warning on the row).
    @Published private(set) var loginChanges: [String: String] = [:]

    let fileURL: URL
    private let defaults: UserDefaults
    private var accountStamps: [String: Date] = [:]
    /// Profile ID → the account it was last seen with (survives restarts).
    private var knownAccounts: [String: FloatAccount] = [:]

    var all: [FloatProfile] { [.default] + custom }

    /// The designated default: what an unset (nil) profile ID resolves to.
    var designated: FloatProfile {
        guard let defaultProfileID, let profile = custom.first(where: { $0.id == defaultProfileID }) else { return .default }
        return profile
    }

    init(fileURL: URL, defaults: UserDefaults = .standard) {
        self.fileURL = fileURL
        self.defaults = defaults
        self.defaultProfileID = defaults.string(forKey: Self.defaultProfileKey)
        if let known = try? Data(contentsOf: Self.knownAccountsURL(beside: fileURL)),
           let decoded = try? JSONDecoder().decode(KnownAccounts.self, from: known) {
            knownAccounts = decoded.accounts
            loginChanges = decoded.changes
        }
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([FloatProfile].self, from: data) {
            custom = decoded.filter { !$0.isDefault }
        }
        refreshAccounts()
    }

    /// nil (unset) means the designated default; "default" is always the built-in ~/.claude.
    /// The profile with exactly this ID, nil when there is none. Unlike `profile(id:)`, never falls back
    /// to the default login, so a request for a named account cannot silently run another one.
    func exactProfile(id: String) -> FloatProfile? {
        all.first { $0.id == id }
    }

    func profile(id: String?) -> FloatProfile {
        guard let id else { return designated }
        guard id != FloatProfile.defaultID else { return .default }
        return custom.first { $0.id == id } ?? .default
    }

    /// Makes `profile` the designated default. The built-in one is stored as nil.
    func setDesignated(_ profile: FloatProfile) {
        let next: String? = profile.isDefault ? nil : profile.id
        guard next != defaultProfileID else { return }
        defaultProfileID = next
        if let next {
            defaults.set(next, forKey: Self.defaultProfileKey)
        } else {
            defaults.removeObject(forKey: Self.defaultProfileKey)
        }
    }

    /// Profile whose config dir matches a CLAUDE_CONFIG_DIR value.
    func profile(configDirectory path: String?) -> FloatProfile {
        guard let path, !path.isEmpty else { return .default }
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        return custom.first { $0.configDirectory?.standardizedFileURL.path == standardized } ?? .default
    }

    @discardableResult
    func add(name: String) -> FloatProfile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = FloatProfile(id: Self.slug(for: trimmed, existing: Set(custom.map(\.id))), name: trimmed.isEmpty ? "계정" : trimmed)
        commit(custom + [profile])
        try? prepare(profile)
        return profile
    }

    func rename(_ profile: FloatProfile, to name: String) {
        guard !profile.isDefault else {
            // The built-in login has no profiles.json entry; its display name lives in UserDefaults.
            let trimmed = FloatProfile.cleanDefaultName(name)
            if trimmed.isEmpty {
                defaults.removeObject(forKey: FloatProfile.defaultNameKey)
            } else {
                defaults.set(trimmed, forKey: FloatProfile.defaultNameKey)
            }
            objectWillChange.send()
            return
        }
        commit(custom.map { $0.id == profile.id ? FloatProfile(id: profile.id, name: name) : $0 })
    }

    /// Removes the profile from FloatTerm. The directory is kept (the login
    /// still lives in the keychain); the user can log out first if wanted.
    func remove(_ profile: FloatProfile) {
        guard !profile.isDefault else { return }
        commit(custom.filter { $0.id != profile.id })
        if defaultProfileID == profile.id { setDesignated(.default) }
        // Its saved limits go too, so usage and the account rank stop listing it.
        FloatLimitStore.shared.prune(profiles: Set(all.map { $0.configDirectory?.path ?? "" }),
                                     live: Set(FloatUsageMonitor.shared.accounts.keys))
    }

    /// Creates the profile directory and (re)links shared ~/.claude entries.
    /// Safe to call before every launch so new entries in ~/.claude get linked.
    #if DEBUG
    static var automationRefreshAccounts: (() -> Void)?
    static var automationPrepare: ((FloatProfile) -> Void)?
    #endif

    func prepare(_ profile: FloatProfile) throws {
        #if DEBUG
        if let automationPrepare = Self.automationPrepare { return automationPrepare(profile) }
        #endif
        guard let dir = profile.configDirectory else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let shared = Self.sharedClaudeDirectory
        let entries = (try? fm.contentsOfDirectory(atPath: shared.path)) ?? []
        for entry in entries where !Self.unsharedEntries.contains(entry) {
            let link = dir.appendingPathComponent(entry)
            relinkIfReplaced(link, entry: entry)
            // Never replace a real file/dir the profile created itself.
            if (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil { continue }
            if fm.fileExists(atPath: link.path) { continue }
            try fm.createSymbolicLink(at: link, withDestinationURL: shared.appendingPathComponent(entry))
        }

        // Seed the account-independent parts of ~/.claude.json (MCP servers,
        // trusted folders...) once, without the login itself.
        let accountFile = profile.accountFile
        if !fm.fileExists(atPath: accountFile.path),
           let data = try? Data(contentsOf: FloatProfile.default.accountFile),
           var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for key in ["oauthAccount", "primaryApiKey", "userID", "customApiKeyResponses"] {
                object.removeValue(forKey: key)
            }
            let seeded = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted])
            try seeded.write(to: accountFile, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: accountFile.path)
        }
    }

    /// Files that must stay shared. If Claude Code rewrote one in place
    /// (tmp+rename turns our symlink into a real file), back it up and relink
    /// so hooks/settings don't silently diverge between accounts.
    private static let mustStayShared: Set<String> = ["settings.json", "CLAUDE.md"]

    private func relinkIfReplaced(_ link: URL, entry: String) {
        let fm = FileManager.default
        guard Self.mustStayShared.contains(entry),
              (try? fm.destinationOfSymbolicLink(atPath: link.path)) == nil,
              fm.fileExists(atPath: link.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = link.deletingLastPathComponent().appendingPathComponent("\(entry).profile-\(stamp).bak")
        do {
            try fm.moveItem(at: link, to: backup)
            Self.logger.warning("relinked \(entry, privacy: .public); previous copy at \(backup.path, privacy: .public)")
        } catch {
            Self.logger.error("could not relink \(entry, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Re-reads the signed-in account for each profile (only files that changed).
    /// Detects a designated login that logged out (succession) and a login that changed account.
    func refreshAccounts() {
        #if DEBUG
        if let automationRefreshAccounts = Self.automationRefreshAccounts { return automationRefreshAccounts() }
        #endif
        let designatedID = designated.id
        let lostAccount = accounts[designatedID]
        var next = accounts
        var needsSave = false
        for profile in all {
            let url = profile.accountFile
            let stamp = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let stamp, accountStamps[profile.id] == stamp { continue }
            accountStamps[profile.id] = stamp
            let account = Self.readAccount(url)
            next[profile.id] = account
            if let account, observeLogin(profile, account) { needsSave = true }
        }
        let validIDs = Set(all.map(\.id))
        next = next.filter { validIDs.contains($0.key) }
        if next != accounts { accounts = next }
        if needsSave { saveKnownAccounts() }

        if let lostAccount, next[designatedID] == nil {
            succeedDesignated(from: designatedID, lostAccount: lostAccount)
        }
    }

    /// Records the account a profile was seen with. Returns true when the record changed.
    /// A different account than last time drops that login's saved limits and marks the row.
    private func observeLogin(_ profile: FloatProfile, _ account: FloatAccount) -> Bool {
        switch FloatLoginChange.observe(known: knownAccounts[profile.id], current: account) {
        case .unchanged:
            return false
        case .first, .refreshed:
            knownAccounts[profile.id] = account
            return true
        case .changed:
            knownAccounts[profile.id] = account
            loginChanges[profile.id] = account.email
            FloatLimitStore.shared.remove(key: profile.configDirectory?.path ?? "")
            return true
        }
    }

    /// The row's warning is resolved: the login is kept under this name (renamed to match it) or acknowledged.
    func renameToLogin(_ profile: FloatProfile) {
        guard !profile.isDefault, let email = loginChanges[profile.id] else { return }
        rename(profile, to: FloatLoginChange.suggestedName(for: email))
        acknowledgeLogin(profile)
    }

    func acknowledgeLogin(_ profile: FloatProfile) {
        guard loginChanges[profile.id] != nil else { return }
        loginChanges[profile.id] = nil
        saveKnownAccounts()
    }

    /// Logins sharing `profile`'s account (itself included).
    func sameAccountIDs(as profile: FloatProfile) -> [String] {
        FloatAccountGroup.ids(of: profile.id, in: all.map { ($0.id, accounts[$0.id]) })
    }

    func isSameAccount(_ a: FloatProfile, _ b: FloatProfile) -> Bool {
        guard let x = accounts[a.id], let y = accounts[b.id] else { return false }
        return x.isSameAccount(as: y)
    }

    /// Quota of the account behind `profile`: every login of the same account counts as one.
    func quota(for profile: FloatProfile, paneLive: FloatClaudeStatus? = nil, now: Date = Date()) -> FloatQuota? {
        let monitor = FloatUsageMonitor.shared
        let saved = FloatLimitStore.shared
        let keys = sameAccountIDs(as: profile).map { id in all.first { $0.id == id }?.configDirectory?.path ?? "" }
        let live = paneLive.map { [$0] } ?? keys.compactMap { monitor.accounts[$0] }
        return FloatAccountGroup.quota(live: live, saved: keys.compactMap { saved.entries[$0] }, now: now)
    }

    /// Remaining % shown for the account behind `profile`; nil when unknown.
    func remainingPercent(for profile: FloatProfile, now: Date = Date()) -> Int? {
        let quota = quota(for: profile, now: now)
        return FloatUsageStyle.batteryLevel(fiveHour: quota?.fiveHour, sevenDay: quota?.sevenDay, now: now)
    }

    /// The designated login lost its account: pick the next default (most quota) and say so.
    private func succeedDesignated(from lostID: String, lostAccount: FloatAccount) {
        let lostName = all.first { $0.id == lostID }?.name ?? "기본 계정"
        let candidates = all.filter { $0.id != lostID }.map { candidate in
            FloatDefaultSuccession.Candidate(
                id: candidate.id,
                loggedIn: accounts[candidate.id] != nil,
                remaining: remainingPercent(for: candidate),
                sameAccount: accounts[candidate.id]?.isSameAccount(as: lostAccount) == true)
        }
        guard let nextID = FloatDefaultSuccession.pick(candidates: candidates),
              let next = all.first(where: { $0.id == nextID }) else {
            Self.logger.notice("default login \(lostName, privacy: .public) logged out; no other login")
            FloatNotifier.postApp(
                id: "default-succession",
                title: "기본 계정이 로그아웃됐어",
                body: "\(lostName) 로그아웃. 로그인된 다른 계정이 없어 — 설정 ▸ Claude 계정에서 로그인해줘.")
            return
        }
        setDesignated(next)
        Self.logger.notice("default login moved to \(next.name, privacy: .public)")
        FloatNotifier.postApp(
            id: "default-succession",
            title: "기본 계정이 \(next.name)으로 바뀌었어",
            body: "\(lostName) 로그아웃 → 새 기본은 \(next.name)이야.")
    }

    private struct KnownAccounts: Codable {
        var accounts: [String: FloatAccount]
        var changes: [String: String]
    }

    private static func knownAccountsURL(beside fileURL: URL) -> URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("known-accounts.json")
    }

    private func saveKnownAccounts() {
        let url = Self.knownAccountsURL(beside: fileURL)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(KnownAccounts(accounts: knownAccounts, changes: loginChanges)).write(to: url, options: .atomic)
        } catch {
            Self.logger.error("failed to save known accounts: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func readAccount(_ url: URL) -> FloatAccount? {
        guard let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let oauth = object["oauthAccount"] as? [String: Any],
              let email = oauth["emailAddress"] as? String, !email.isEmpty else { return nil }
        return FloatAccount(
            email: email,
            organization: oauth["organizationName"] as? String,
            accountUuid: oauth["accountUuid"] as? String,
            organizationUuid: oauth["organizationUuid"] as? String)
    }

    static func slug(for name: String, existing: Set<String>) -> String {
        let allowed = name.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? Character($0) : "-" }
        var base = String(allowed).split(separator: "-").joined(separator: "-")
        if base.isEmpty || base == FloatProfile.defaultID { base = "account" }
        var candidate = base
        var n = 2
        while existing.contains(candidate) {
            candidate = "\(base)-\(n)"
            n += 1
        }
        return candidate
    }

    private func commit(_ next: [FloatProfile]) {
        custom = next
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(next).write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error("failed to save profiles: \(error.localizedDescription, privacy: .public)")
        }
        refreshAccounts()
    }
}
