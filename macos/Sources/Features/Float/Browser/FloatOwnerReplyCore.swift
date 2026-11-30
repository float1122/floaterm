import CryptoKit
import Darwin
import Foundation
import Security

/// The parts of the owner-reply protocol (`floaterm-reply-v1`) shared by FloatTerm and the
/// bundled signing relay `floatterm-reply-sign`: the signed text, the Keychain item and its
/// access-list check, the inbox file rules and the relay's signing step.
///
/// Foundation/CryptoKit/Security only (no app types, no logging), so `float/build.sh` can
/// compile this file into the relay binary. FloatOwnerReplyAuth is the app-side wrapper.
enum FloatOwnerReplyCore {
    static let version = "floaterm-reply-v1"
    static let keyByteCount = 32

    /// Relay executables allowed in the key's access list, one absolute path per line (`#` comments),
    /// in this file under home. The file must be the user's own and writable by no one else.
    static let relaysListFile = ".config/floaterm/owner-reply-relays"

    // MARK: Signing

    static func signedText(replyTo: Int, messageID: Int, text: String) -> Data {
        Data("\(version)\n\(replyTo)\n\(messageID)\n\(text)".utf8)
    }

    static func mac(replyTo: Int, messageID: Int, text: String, key: SymmetricKey) -> String {
        hex(Data(HMAC<SHA256>.authenticationCode(for: signedText(replyTo: replyTo, messageID: messageID, text: text), using: key)))
    }

    static func isAuthentic(_ entry: [String: Any], key: SymmetricKey) -> Bool {
        guard let replyTo = (entry["reply_to"] as? NSNumber)?.intValue,
              let messageID = (entry["message_id"] as? NSNumber)?.intValue,
              let text = entry["text"] as? String,
              let macHex = entry["mac"] as? String,
              let mac = hexBytes(macHex) else { return false }
        // Constant-time comparison inside CryptoKit.
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: signedText(replyTo: replyTo, messageID: messageID, text: text), using: key)
    }

    /// The key from a stored value: exactly 64 hex characters (a trailing newline is tolerated).
    static func key(fromStored data: Data) -> SymmetricKey? {
        guard let text = String(data: data, encoding: .utf8),
              let bytes = hexBytes(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              bytes.count == keyByteCount else { return nil }
        return SymmetricKey(data: bytes)
    }

    // MARK: Access list

    /// Pure: the key item's access list names its trusted programs explicitly (no entry open to any
    /// application, none empty), each program is `selfApp` or a listed relay, and `selfApp` is
    /// among them. Unknown identity or an unreadable list fails closed.
    static func accessIsTrusted(_ access: FloatOwnerReplyKeyAccess, selfApp: String?, relays: [String]) -> Bool {
        guard let selfApp, !selfApp.isEmpty, case .entries(let entries) = access, !entries.isEmpty else { return false }
        let allowed = Set([selfApp] + relays.map(standardized))
        let allApps = entries.flatMap { $0 }
        return entries.allSatisfy { !$0.isEmpty }
            && allApps.allSatisfy { allowed.contains($0) || allowed.contains(standardized($0)) }
            && allApps.contains(selfApp)
    }

    /// Relay paths from the list's text (pure): absolute, no "..", standardized, no duplicates.
    static func relays(fromList text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let raw = line.trimmingCharacters(in: .whitespaces)
            guard raw.hasPrefix("/"), !raw.split(separator: "/").contains("..") else { return nil }
            let path = standardized(raw)
            return seen.insert(path).inserted ? path : nil
        }
    }

    /// A list file's text when it is the user's own regular file that group/others cannot write.
    static func privateListText(_ url: URL) -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), (info.st_mode & 0o022) == 0 else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    static func standardized(_ path: String) -> String {
        path.hasPrefix("/") ? URL(fileURLWithPath: path).standardizedFileURL.path : path
    }

    /// The access-list identity of the program at `path` (nil: the calling program).
    static func trustedIdentity(path: String?) -> String? {
        var app: SecTrustedApplication?
        let status: OSStatus
        if let path { status = SecTrustedApplicationCreateFromPath(path, &app) } else { status = SecTrustedApplicationCreateFromPath(nil, &app) }
        guard status == errSecSuccess, let app else { return nil }
        return FloatKeychainReplyKeyStore.identity(of: app)
    }

    // MARK: Inbox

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

/// The relay side: turns one reply record into a signed inbox line and appends it.
/// Used by `float/reply-sign/main.swift`; every step fails closed with a `Failure`.
enum FloatOwnerReplySigner {
    /// Largest stdin record accepted (a Telegram message is far smaller).
    static let maxInputBytes = 1 << 20

    struct Failure: Error, Equatable {
        enum Kind: Equatable { case input, key, access, inbox }
        let kind: Kind
        let message: String

        /// Process exit status for the CLI.
        var exitCode: Int32 {
            switch kind {
            case .input: return 2
            case .key: return 3
            case .access: return 4
            case .inbox: return 5
            }
        }
    }

    // MARK: Record

    /// A reply record checked for signing: the JSON object plus the three signed fields.
    struct Record {
        let fields: [String: Any]
        let replyTo: Int
        let messageID: Int
        let text: String
    }

    /// Parses stdin: one JSON object with integer `reply_to` and `message_id` and a string `text`.
    static func record(from input: Data) throws -> Record {
        guard input.count <= maxInputBytes else { throw Failure(kind: .input, message: "input is larger than \(maxInputBytes) bytes") }
        guard let object = try? JSONSerialization.jsonObject(with: input), let fields = object as? [String: Any] else {
            throw Failure(kind: .input, message: "input is not one JSON object")
        }
        guard let replyTo = integer(fields["reply_to"]) else { throw Failure(kind: .input, message: "reply_to must be an integer") }
        guard let messageID = integer(fields["message_id"]) else { throw Failure(kind: .input, message: "message_id must be an integer") }
        guard let text = fields["text"] as? String else { throw Failure(kind: .input, message: "text must be a string") }
        return Record(fields: fields, replyTo: replyTo, messageID: messageID, text: text)
    }

    /// The record with `mac` added, as one JSON line ending in "\n"; other fields are kept.
    /// The line is parsed back and verified before it is returned.
    static func signedLine(_ record: Record, key: SymmetricKey) throws -> Data {
        var fields = record.fields
        fields["mac"] = FloatOwnerReplyCore.mac(replyTo: record.replyTo, messageID: record.messageID, text: record.text, key: key)
        guard let line = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes]),
              let back = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              FloatOwnerReplyCore.isAuthentic(back, key: key) else {
            throw Failure(kind: .input, message: "record could not be encoded so that it verifies")
        }
        return line + Data("\n".utf8)
    }

    static func signedLine(input: Data, key: SymmetricKey) throws -> Data {
        try signedLine(record(from: input), key: key)
    }

    /// A JSON integer (not a bool or a fraction) that fits in Int.
    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number) else { return nil }
        return number.intValue
    }

    // MARK: Key

    /// The reply key when the item exists, its access list passes the same check FloatTerm makes
    /// (with one of `appIdentities` as FloatTerm) and `selfPath` is a listed relay. Never creates
    /// the item: only FloatTerm does. Reading may raise the macOS "allow" prompt the first time.
    static func trustedKey(store: FloatOwnerReplyKeyStore, appIdentities: [String], relays: [String],
                           selfPath: String) throws -> SymmetricKey {
        guard relays.contains(FloatOwnerReplyCore.standardized(selfPath)) else {
            throw Failure(kind: .access, message: """
                this relay (\(selfPath)) is not listed in ~/\(FloatOwnerReplyCore.relaysListFile); add it there \
                and allow it in FloatTerm before letting it read the key
                """)
        }
        let access = store.access()
        if case .unreadable(let status) = access, status == errSecItemNotFound {
            throw Failure(kind: .key, message: "no reply key in the Keychain yet; FloatTerm creates it the first time it asks the owner")
        }
        guard appIdentities.contains(where: { FloatOwnerReplyCore.accessIsTrusted(access, selfApp: $0, relays: relays) }) else {
            throw Failure(kind: .access, message: """
                the reply key's Keychain access list is open or trusts programs other than FloatTerm and the \
                listed relays; refusing it (delete the item in Keychain Access so FloatTerm creates a new one)
                """)
        }
        switch store.read() {
        case .found(let data):
            guard let key = FloatOwnerReplyCore.key(fromStored: data) else {
                throw Failure(kind: .key, message: "the Keychain value is not a 64-hex key")
            }
            return key
        case .missing:
            throw Failure(kind: .key, message: "no reply key in the Keychain yet; FloatTerm creates it the first time it asks the owner")
        case .failed(let status):
            throw Failure(kind: .key, message: "the reply key could not be read (Keychain status \(status); denied or locked?)")
        }
    }

    // MARK: Inbox

    /// Appends `line` to the inbox in one write. The inbox is created 0600 when missing; an
    /// existing one must be the user's own regular file with no group/other bits (no symlink),
    /// the same rule FloatTerm applies before reading it. Nothing is chmod-ed or replaced.
    static func append(_ line: Data, to inbox: URL) throws {
        let fd = open(inbox.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw Failure(kind: .inbox, message: "cannot open the inbox \(inbox.path): \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              (info.st_mode & 0o077) == 0 else {
            throw Failure(kind: .inbox, message: "the inbox \(inbox.path) is not a private (0600) regular file of this user")
        }
        let written = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == line.count else {
            throw Failure(kind: .inbox, message: "could not write the whole line to the inbox")
        }
    }
}

/// Where the reply key lives. The app uses the Keychain; tests use a fake.
protocol FloatOwnerReplyKeyStore {
    func read() -> FloatOwnerReplyKeyRead
    func add(_ secret: Data) -> FloatOwnerReplyKeyAdd
    func access() -> FloatOwnerReplyKeyAccess
}

/// Who the key item's access list lets decrypt without asking.
enum FloatOwnerReplyKeyAccess: Equatable {
    /// One list of trusted programs (identities) per access-list entry that can decrypt.
    case entries([[String]])
    /// Some entry that can decrypt is open to any application.
    case anyApp
    case unreadable(OSStatus)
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
    static let defaultAccount = FloatOwnerReplyCore.version
    static let label = "FloatTerm owner reply key"

    var service = defaultService
    var account = defaultAccount
    var label = FloatKeychainReplyKeyStore.label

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

    /// The item's access list: for each entry that grants decrypt, its trusted programs. Exactly one
    /// matching item may exist in the keychain search list; with more, `read()` and this check could
    /// see different items, so it fails closed.
    func access() -> FloatOwnerReplyKeyAccess {
        var query = baseQuery
        query[kSecReturnRef as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return .unreadable(status) }
        let refs = (result as? [AnyObject]) ?? (result.map { [$0] } ?? [])
        guard refs.count == 1, let ref = refs.first, CFGetTypeID(ref) == SecKeychainItemGetTypeID() else {
            return .unreadable(errSecDuplicateItem)
        }
        let item = unsafeBitCast(ref, to: SecKeychainItem.self)
        var access: SecAccess?
        let accessStatus = SecKeychainItemCopyAccess(item, &access)
        guard accessStatus == errSecSuccess, let access else { return .unreadable(accessStatus) }
        var list: CFArray?
        let listStatus = SecAccessCopyACLList(access, &list)
        guard listStatus == errSecSuccess, let acls = list as? [SecACL] else { return .unreadable(listStatus) }
        var entries: [[String]] = []
        for acl in acls {
            let tags = SecACLCopyAuthorizations(acl) as? [String] ?? []
            guard tags.contains(kSecACLAuthorizationDecrypt as String) || tags.contains(kSecACLAuthorizationAny as String) else { continue }
            var apps: CFArray?
            var description: CFString?
            var selector = SecKeychainPromptSelector()
            let contentStatus = SecACLCopyContents(acl, &apps, &description, &selector)
            guard contentStatus == errSecSuccess else { return .unreadable(contentStatus) }
            guard let trusted = apps as? [SecTrustedApplication] else { return .anyApp }
            entries.append(trusted.map { Self.identity(of: $0) ?? "" })
        }
        return .entries(entries)
    }

    /// The program an access-list entry names (its path for path-based entries), NULs trimmed.
    static func identity(of app: SecTrustedApplication) -> String? {
        var data: CFData?
        guard SecTrustedApplicationCopyData(app, &data) == errSecSuccess, let data = data as Data? else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        return text.isEmpty ? nil : text
    }

    func add(_ secret: Data) -> FloatOwnerReplyKeyAdd {
        // Without an explicit self-only access list the item is not created (fail closed).
        guard let access = Self.selfOnlyAccess(label: label) else { return .failed(errSecParam) }
        var query = baseQuery
        query[kSecValueData as String] = secret
        query[kSecAttrLabel as String] = label
        query[kSecAttrAccess as String] = access
        let status = SecItemAdd(query as CFDictionary, nil)
        switch status {
        case errSecSuccess: return .added
        case errSecDuplicateItem: return .duplicate
        default: return .failed(status)
        }
    }

    /// An access list whose only trusted application is the calling app.
    static func selfOnlyAccess(label: String = label) -> SecAccess? {
        var app: SecTrustedApplication?
        guard SecTrustedApplicationCreateFromPath(nil, &app) == errSecSuccess, let app else { return nil }
        var access: SecAccess?
        guard SecAccessCreate(label as CFString, [app] as CFArray, &access) == errSecSuccess else { return nil }
        return access
    }
}
