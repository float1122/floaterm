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
///     FloatTerm ships one: `FloatTerm.app/Contents/MacOS/floatterm-reply-sign` (reads a reply
///     record as JSON on stdin, appends it signed; see `float/reply-sign/main.swift`). A bridge
///     written in any language pipes its replies through it instead of holding the key.
///   - List the relay binary's absolute path in `~/.config/floaterm/owner-reply-relays` (one per
///     line, a file only you can write). FloatTerm checks the item's access list every time it loads
///     the key and refuses the key (fails closed, logs how to recover) when the list is open to any
///     application or trusts any program other than FloatTerm and the listed relays: an item another
///     program pre-created with a permissive list is never trusted. To recover, delete the item in
///     Keychain Access; FloatTerm creates a new self-only one, then allow the relay again.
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

    static let version = FloatOwnerReplyCore.version
    static let keyByteCount = FloatOwnerReplyCore.keyByteCount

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
    /// A stored item is used only when its access list trusts FloatTerm (`selfApp`) and nothing
    /// beyond the configured relays (`relays`; nil reads the relay list file), see `accessIsTrusted`.
    static func loadOrCreateKey(from store: FloatOwnerReplyKeyStore, selfApp: String? = selfApp,
                                relays: [String]? = nil) -> SymmetricKey? {
        let relays = relays ?? configuredRelays()
        switch store.read() {
        case .found(let data):
            return trustedKey(data, store: store, selfApp: selfApp, relays: relays)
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
            // Read back: on a race (duplicate) the item that won is the key, and it must pass the
            // same access-list check (another process may have planted it first).
            if case .found(let data) = store.read() { return trustedKey(data, store: store, selfApp: selfApp, relays: relays) }
            logger.error("owner reply key not readable right after it was stored")
            return nil
        case .failed(let status):
            logger.error("owner reply key could not be stored in Keychain (status \(status, privacy: .public))")
            return nil
        }
    }

    /// The stored key, only when the item's access list passes `accessIsTrusted`.
    private static func trustedKey(_ data: Data, store: FloatOwnerReplyKeyStore, selfApp: String?,
                                   relays: [String]) -> SymmetricKey? {
        let access = store.access()
        guard accessIsTrusted(access, selfApp: selfApp, relays: relays) else {
            logger.error("""
                owner reply key refused: its Keychain item (service \(FloatKeychainReplyKeyStore.defaultService, privacy: .public), \
                account \(FloatKeychainReplyKeyStore.defaultAccount, privacy: .public)) can be read by programs other than FloatTerm \
                and the relays listed in ~/\(relaysListFile, privacy: .public). It may have been planted by another program: \
                delete the item in Keychain Access so FloatTerm creates a new one, then allow the relay again
                """)
            return nil
        }
        return key(fromStored: data)
    }

    /// Pure: the access list of the key item is FloatTerm's own. Every entry that can decrypt names
    /// its trusted programs explicitly (none open to any application, none empty, which would let any
    /// program ask), each program is FloatTerm itself or a relay listed in the relay file, and
    /// FloatTerm is among them. Unknown own identity or an unreadable list fails closed.
    ///
    /// This refuses an item another program pre-created with an open or wider list. It cannot tell
    /// an item a planter created with a list naming only FloatTerm (the planter then knows the key);
    /// the Keychain offers no creator record a same-user program cannot also set.
    static func accessIsTrusted(_ access: FloatOwnerReplyKeyAccess, selfApp: String?, relays: [String]) -> Bool {
        FloatOwnerReplyCore.accessIsTrusted(access, selfApp: selfApp, relays: relays)
    }

    /// This app's identity as an access-list entry names it, nil when it cannot be read.
    static let selfApp: String? = FloatOwnerReplyCore.trustedIdentity(path: nil)

    /// Relay executables allowed in the key's access list, one absolute path per line (`#` comments),
    /// in this file under home. The file must be the user's own and writable by no one else.
    static let relaysListFile = FloatOwnerReplyCore.relaysListFile

    /// Relay paths from the list's text (pure): absolute, no "..", standardized, no duplicates.
    static func relays(fromList text: String) -> [String] {
        FloatOwnerReplyCore.relays(fromList: text)
    }

    /// The listed relays under `home`; [] when the file is missing or others can change it. For the
    /// user's real home only content the owner confirmed in the app counts (FloatListGuard).
    static func configuredRelays(home: String = NSHomeDirectory()) -> [String] {
        if home == NSHomeDirectory() { return relays(fromList: FloatListGuard.replyRelays.current()) }
        return FloatWorkRoots.privateListText(URL(fileURLWithPath: home).appendingPathComponent(relaysListFile))
            .map(relays(fromList:)) ?? []
    }

    /// The key from a stored value: exactly 64 hex characters (a trailing newline is tolerated).
    static func key(fromStored data: Data) -> SymmetricKey? {
        guard let key = FloatOwnerReplyCore.key(fromStored: data) else {
            logger.error("owner reply key refused (Keychain value is not a 64-hex key)")
            return nil
        }
        return key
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
        FloatOwnerReplyCore.signedText(replyTo: replyTo, messageID: messageID, text: text)
    }

    /// The `mac` value the relay writes for this reply.
    static func mac(replyTo: Int, messageID: Int, text: String, key: SymmetricKey) -> String {
        FloatOwnerReplyCore.mac(replyTo: replyTo, messageID: messageID, text: text, key: key)
    }

    /// True when the inbox entry carries a valid `mac` over its reply_to, message_id and text.
    static func isAuthentic(_ entry: [String: Any], key: SymmetricKey) -> Bool {
        FloatOwnerReplyCore.isAuthentic(entry, key: key)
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
        FloatOwnerReplyCore.isPrivateFile(url)
    }

    // MARK: Hex

    static func hex(_ data: Data) -> String { FloatOwnerReplyCore.hex(data) }

    static func hexBytes(_ text: String) -> Data? { FloatOwnerReplyCore.hexBytes(text) }
}
