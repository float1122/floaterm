import CryptoKit
import Darwin
import Foundation
import OSLog
import Security

/// Checks that an owner reply in the floaterm-alert inbox really came from the relay.
///
/// The inbox (`~/.claude/channels/floaterm/inbox.jsonl`) is a plain file any process of the
/// user can append to, including a Claude in another pane. A reply there can approve a
/// permission dialog (`pane_prompt_ask_owner`) or steer a browser (`browser_owner_reply`),
/// so a line counts only when the relay signed it.
///
/// Protocol (`floaterm-reply-v1`):
/// - FloatTerm creates a per-install key the first time it asks the owner: 32 random bytes,
///   stored as 64 lowercase hex characters in the login Keychain as a generic password
///   (service `do.float.term.owner-reply`, account `floaterm-reply-v1`). The item's access list
///   trusts only FloatTerm itself, so other programs of the same user (shells and agents in
///   panes, `security find-generic-password -w`) get a Keychain prompt or are denied instead of
///   the key. FloatTerm keeps the key in memory after the first read.
/// - The relay signs with the same key. It reads the item itself through the Keychain API
///   (`SecItemCopyMatching` on the service/account above). The first time, macOS asks whether
///   the relay may use it; the owner chooses "Always Allow", which adds that one executable to
///   the item's access list. Setup rules:
///   - The relay must be its own executable (a compiled binary or signed app), not a script run
///     by a shared interpreter: the access list trusts the program that asks, so allowing
///     `node`, `python3`, `bash`, `security` or a terminal would let every pane read the key.
///   - Never choose "Always Allow" for a prompt that names any program other than FloatTerm or
///     the relay binary; choose "Deny".
///   - Rebuilding or replacing the relay binary (or an ad-hoc signed FloatTerm build) changes its
///     code signature, so macOS asks again; allow it again only when you made that change.
/// - For every reply it appends to the inbox, the relay adds
///   `"mac": hex(HMAC-SHA256(key, "floaterm-reply-v1\n<reply_to>\n<message_id>\n<text>"))`
///   where `reply_to` and `message_id` are the decimal integers in the same line and `text`
///   is the reply's UTF-8 text exactly as stored in `"text"`.
/// - The inbox file itself must be the user's own regular file with mode 0600 (no group or
///   other bits); otherwise nothing in it is read.
/// - Lines without a valid `mac`, or whose `reply_to`/`message_id`/`text` differ from what was
///   signed, are ignored (fail closed). A key that cannot be read or created means no reply counts.
///
/// Earlier versions kept the key in `~/Library/Application Support/FloatTerm/owner-reply.key`,
/// which any same-user process could read. That file is no longer read or migrated (its key must
/// be treated as exposed); FloatTerm logs a notice while it exists so it can be removed.
enum FloatOwnerReplyAuth {
    private static let logger = Logger(subsystem: "do.float.term", category: "owner-ask")

    static let version = "floaterm-reply-v1"
    static let keyByteCount = 32

    /// The old key file. Never read; only checked for existence to suggest removing it.
    static var legacyKeyURL: URL {
        FloatPaths.supportDirectory.appendingPathComponent("owner-reply.key")
    }

    // MARK: Key

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cachedKey: SymmetricKey?
    nonisolated(unsafe) private static var lastFailure: Date?
    nonisolated(unsafe) private static var legacyNoticeLogged = false
    /// After a failed read (locked keychain, denied prompt) wait before asking the Keychain again,
    /// so reply polling does not raise a prompt every few seconds.
    static let failureBackoff: TimeInterval = 30

    /// The install's reply key from the Keychain, created when missing; cached once read.
    /// nil (fail closed) when the Keychain cannot be read or written, or holds a bad value.
    static func loadOrCreateKey() -> SymmetricKey? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cachedKey { return cachedKey }
        if let lastFailure, Date().timeIntervalSince(lastFailure) < failureBackoff { return nil }
        noteLegacyKeyFile()
        guard let key = loadOrCreateKey(from: FloatKeychainReplyKeyStore()) else {
            lastFailure = Date()
            return nil
        }
        cachedKey = key
        lastFailure = nil
        return key
    }

    /// Uncached: reads the key from `store`, or creates and stores a new random one when the
    /// store has none. A stored value that is not a 64-hex key is refused, never replaced.
    static func loadOrCreateKey(from store: FloatOwnerReplyKeyStore) -> SymmetricKey? {
        switch store.read() {
        case .found(let data):
            return key(fromStored: data)
        case .failed(let status):
            logger.error("owner reply key unreadable from Keychain (status \(status, privacy: .public))")
            return nil
        case .missing:
            break
        }
        var bytes = [UInt8](repeating: 0, count: keyByteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        switch store.add(Data(hex(Data(bytes)).utf8)) {
        case .added, .duplicate:
            // Read back: on a race (duplicate) the item that won is the key.
            if case .found(let data) = store.read() { return key(fromStored: data) }
            logger.error("owner reply key not readable right after it was stored")
            return nil
        case .failed(let status):
            logger.error("owner reply key could not be stored in Keychain (status \(status, privacy: .public))")
            return nil
        }
    }

    /// The key from a stored value: exactly 64 hex characters (a trailing newline is tolerated).
    static func key(fromStored data: Data) -> SymmetricKey? {
        guard let text = String(data: data, encoding: .utf8),
              let bytes = hexBytes(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              bytes.count == keyByteCount else {
            logger.error("owner reply key refused (Keychain value is not a 64-hex key)")
            return nil
        }
        return SymmetricKey(data: bytes)
    }

    private static func noteLegacyKeyFile() {
        guard !legacyNoticeLogged else { return }
        legacyNoticeLogged = true
        if FileManager.default.fileExists(atPath: legacyKeyURL.path) {
            logger.notice("old owner-reply.key file in the support folder is no longer used; remove it")
        }
    }

    // MARK: Signing (pure, tested)

    static func signedText(replyTo: Int, messageID: Int, text: String) -> Data {
        Data("\(version)\n\(replyTo)\n\(messageID)\n\(text)".utf8)
    }

    /// The `mac` value the relay writes for this reply.
    static func mac(replyTo: Int, messageID: Int, text: String, key: SymmetricKey) -> String {
        hex(Data(HMAC<SHA256>.authenticationCode(for: signedText(replyTo: replyTo, messageID: messageID, text: text), using: key)))
    }

    /// True when the inbox entry carries a valid `mac` over its reply_to, message_id and text.
    static func isAuthentic(_ entry: [String: Any], key: SymmetricKey) -> Bool {
        guard let replyTo = (entry["reply_to"] as? NSNumber)?.intValue,
              let messageID = (entry["message_id"] as? NSNumber)?.intValue,
              let text = entry["text"] as? String,
              let macHex = entry["mac"] as? String,
              let mac = hexBytes(macHex) else { return false }
        // Constant-time comparison inside CryptoKit.
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: signedText(replyTo: replyTo, messageID: messageID, text: text), using: key)
    }

    // MARK: Inbox

    /// The inbox text, or "" when the file is missing or not private to the user.
    static func readInbox(at url: URL = FloatOwnerAsk.inboxURL) -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "" }
        guard isPrivateFile(url) else {
            logger.error("owner reply inbox ignored: not a private (0600) file of this user")
            return ""
        }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    /// A regular file (not a symlink) owned by this user with no group/other permission bits.
    static func isPrivateFile(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG && info.st_uid == getuid() && (info.st_mode & 0o077) == 0
    }

    // MARK: Hex

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func hexBytes(_ text: String) -> Data? {
        let chars = Array(text.utf8)
        guard !chars.isEmpty, chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var index = 0
        while index < chars.count {
            guard let high = nibble(chars[index]), let low = nibble(chars[index + 1]) else { return nil }
            out.append(high << 4 | low)
            index += 2
        }
        return out
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

/// Where the reply key lives. The app uses the Keychain; tests use a fake.
protocol FloatOwnerReplyKeyStore {
    func read() -> FloatOwnerReplyKeyRead
    func add(_ secret: Data) -> FloatOwnerReplyKeyAdd
}

enum FloatOwnerReplyKeyRead: Equatable {
    case found(Data)
    case missing
    case failed(OSStatus)
}

enum FloatOwnerReplyKeyAdd: Equatable {
    case added
    case duplicate
    case failed(OSStatus)
}

/// The reply key as a generic password in the login (file-based) Keychain, whose access list
/// trusts only the app that created it (FloatTerm). Other programs get a prompt or are denied.
struct FloatKeychainReplyKeyStore: FloatOwnerReplyKeyStore {
    static let defaultService = "do.float.term.owner-reply"
    static let defaultAccount = FloatOwnerReplyAuth.version
    static let label = "FloatTerm owner reply key"

    var service = defaultService
    var account = defaultAccount

    var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // The file-based login keychain is the one with per-app access lists (SecAccess).
            kSecUseDataProtectionKeychain as String: false,
        ]
    }

    func read() -> FloatOwnerReplyKeyRead {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { return .failed(errSecDecode) }
            return .found(data)
        case errSecItemNotFound:
            return .missing
        default:
            return .failed(status)
        }
    }

    func add(_ secret: Data) -> FloatOwnerReplyKeyAdd {
        // Without an explicit self-only access list the item is not created (fail closed).
        guard let access = Self.selfOnlyAccess() else { return .failed(errSecParam) }
        var query = baseQuery
        query[kSecValueData as String] = secret
        query[kSecAttrLabel as String] = Self.label
        query[kSecAttrAccess as String] = access
        let status = SecItemAdd(query as CFDictionary, nil)
        switch status {
        case errSecSuccess: return .added
        case errSecDuplicateItem: return .duplicate
        default: return .failed(status)
        }
    }

    /// An access list whose only trusted application is the calling app.
    static func selfOnlyAccess() -> SecAccess? {
        var app: SecTrustedApplication?
        guard SecTrustedApplicationCreateFromPath(nil, &app) == errSecSuccess, let app else { return nil }
        var access: SecAccess?
        guard SecAccessCreate(label as CFString, [app] as CFArray, &access) == errSecSuccess else { return nil }
        return access
    }
}
