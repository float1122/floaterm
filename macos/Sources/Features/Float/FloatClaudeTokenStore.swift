import Foundation
import OSLog
import Security

/// Where the token bytes are kept. Production uses the login Keychain; tests use a dictionary.
protocol FloatTokenVault {
    func write(_ token: String, account: String) throws
    func read(account: String) -> String?
    func delete(account: String)
}

/// Login Keychain, generic password items under one service name, one account per login profile.
struct FloatKeychainVault: FloatTokenVault {
    static let service = "FloatTerm Claude token"

    enum VaultError: Error {
        case keychain(OSStatus)
    }

    func write(_ token: String, account: String) throws {
        guard FloatKeychainGate.allow() else { throw VaultError.keychain(errSecNotAvailable) }
        let data = Data(token.utf8)
        let status = SecItemUpdate(baseQuery(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw VaultError.keychain(status) }
        var item = baseQuery(account)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw VaultError.keychain(added) }
    }

    func read(account: String) -> String? {
        guard FloatKeychainGate.allow() else { return nil }
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func delete(account: String) {
        guard FloatKeychainGate.allow() else { return }
        SecItemDelete(baseQuery(account) as CFDictionary)
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
    }
}

/// Long-lived Claude tokens, one per login profile.
///
/// The Keychain holds the bytes. A 0600 mirror file next to them exists only so a
/// typed command can read the token with `$(<file)`: the token never goes into typed
/// text, argv or logs. Non-secret metadata (issue date) lives beside them. Main thread only.
final class FloatClaudeTokenStore: ObservableObject {
    static let shared = FloatClaudeTokenStore(
        vault: FloatKeychainVault(),
        directory: FloatPaths.supportDirectory)

    struct Record: Codable, Equatable {
        var issuedAt: Date
        var validFor: String?
    }

    private static let logger = Logger(subsystem: "do.float.term", category: "claudetoken")

    /// Profile ID → metadata of the stored token.
    @Published private(set) var records: [String: Record]

    private let vault: FloatTokenVault
    private let directory: URL

    init(vault: FloatTokenVault, directory: URL) {
        self.vault = vault
        self.directory = directory
        if let data = try? Data(contentsOf: directory.appendingPathComponent("claude-tokens.json")),
           let decoded = try? JSONDecoder().decode([String: Record].self, from: data) {
            records = decoded
        } else {
            records = [:]
        }
    }

    // MARK: Use

    /// The token to inject into a pane's environment. Nil when none is stored.
    func token(for profileID: String) -> String? {
        guard records[profileID] != nil else { return nil }
        return vault.read(account: profileID)
    }

    /// The mirror file for typed lines. Nil when none is stored.
    func tokenFile(for profileID: String) -> URL? {
        guard records[profileID] != nil else { return nil }
        let file = mirrorURL(profileID)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    // MARK: Store / remove

    /// Replaces the stored token for a profile. The Keychain write comes first; metadata
    /// only changes once the token is safely stored.
    func save(_ captured: FloatClaudeToken.Captured, profileID: String, issuedAt: Date = Date()) throws {
        try vault.write(captured.token, account: profileID)
        try writeMirror(captured.token, profileID: profileID)
        records[profileID] = Record(issuedAt: issuedAt, validFor: captured.validFor)
        persistRecords()
        Self.logger.notice("long-lived token stored for profile \(profileID, privacy: .public)")
    }

    /// Removes the Keychain item, the mirror file and the metadata for a profile.
    func remove(_ profileID: String) {
        vault.delete(account: profileID)
        FloatSecureDelete.remove(mirrorURL(profileID))
        guard records[profileID] != nil else { return }
        records[profileID] = nil
        persistRecords()
    }

    // MARK: Files

    private func mirrorURL(_ profileID: String) -> URL {
        directory
            .appendingPathComponent("claude-tokens", isDirectory: true)
            .appendingPathComponent("\(profileID).token")
    }

    private func writeMirror(_ token: String, profileID: String) throws {
        let file = mirrorURL(profileID)
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try? fm.removeItem(at: file)
        guard fm.createFile(atPath: file.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func persistRecords() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("claude-tokens.json")
            try JSONEncoder().encode(records).write(to: url, options: .atomic)
        } catch {
            Self.logger.error("token metadata save failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

extension FloatClaudeToken {
    /// Pane shells never carry a token: every process in the pane (and `ps -E`) could
    /// read it. The value is always empty so nothing inherited leaks either; launch
    /// lines hand the token to the claude process alone (see `assignment(tokenFile:)`).
    static func applyEnvironment(
        for profile: FloatProfile,
        to environment: inout [String: String],
        store: FloatClaudeTokenStore = .shared
    ) {
        environment[envKey] = ""
        // Panes run on the account's /login or token, never on an API key the app happened to inherit:
        // a key would take over from /login (billing and cloud features follow it).
        environment[apiKeyEnv] = ""
    }

    static let apiKeyEnv = "ANTHROPIC_API_KEY"
}

/// Overwrites a file with zeros before unlinking it. Best effort; used for capture and mirror files.
enum FloatSecureDelete {
    static func remove(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 0,
           let handle = try? FileHandle(forWritingTo: url) {
            try? handle.write(contentsOf: Data(count: size))
            try? handle.synchronize()
            try? handle.close()
        }
        try? fm.removeItem(at: url)
    }
}
