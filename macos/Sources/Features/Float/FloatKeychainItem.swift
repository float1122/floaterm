import Foundation
import OSLog
import Security

/// Whether code may call SecItem* on the real login Keychain.
///
/// Debug/test builds are ad-hoc signed, so "Always Allow" on a Keychain prompt binds to that
/// build's cdhash and every rebuild prompts again. The XCTest host therefore never touches the
/// real Keychain: every SecItem call site checks `allow()` and, when it says no, behaves as
/// "not found / not stored" without writing anything. Tests that need the real Keychain opt in
/// with FLOATTERM_REAL_KEYCHAIN_TESTS=1 (TEST_RUNNER_FLOATTERM_REAL_KEYCHAIN_TESTS=1 via
/// xcodebuild). The live app is unaffected.
enum FloatKeychainGate {
    nonisolated(unsafe) static var realKeychainAllowed: Bool = defaultAllowed(ProcessInfo.processInfo.environment)

    /// SecItem calls that passed the gate. Tests check it stays put while the gate is closed.
    nonisolated(unsafe) private(set) static var passedCalls = 0

    /// Pure: open outside XCTest, closed inside it unless the real-Keychain opt-in is set.
    static func defaultAllowed(_ environment: [String: String]) -> Bool {
        environment["XCTestConfigurationFilePath"] == nil || environment["FLOATTERM_REAL_KEYCHAIN_TESTS"] == "1"
    }

    /// Call right before a SecItem call; false means skip it.
    static func allow() -> Bool {
        guard realKeychainAllowed else { return false }
        passedCalls += 1
        return true
    }
}

/// A secret FloatTerm keeps in the login Keychain as a generic password whose access list trusts
/// only FloatTerm itself. Other programs of the same user (shells and agents in panes,
/// `security find-generic-password -w`) get a Keychain prompt or are denied instead of the value.
///
/// Used for the trust-list pins (FloatListGuard) and the owner bot's token and chat
/// (FloatOwnerBotSecrets). Every read checks the item's access list (`accessIsTrusted`), so an item
/// another program pre-created with a wider list is never trusted; delete it in Keychain Access and
/// FloatTerm creates a new self-only one.
enum FloatKeychainAccessCheck {
    /// Pure: the access list is FloatTerm's own. Every entry that can decrypt names its trusted
    /// programs explicitly (none open to any application, none empty, which would let any program
    /// ask), each program is FloatTerm itself, and FloatTerm is among them. Unknown own identity or
    /// an unreadable list fails closed.
    ///
    /// This refuses an item another program pre-created with an open or wider list. It cannot tell
    /// an item a planter created with a list naming only FloatTerm (the planter then knows the value);
    /// the Keychain offers no creator record a same-user program cannot also set.
    static func accessIsTrusted(_ access: FloatSecretAccess, selfApp: String?) -> Bool {
        guard let selfApp, !selfApp.isEmpty, case .entries(let entries) = access, !entries.isEmpty else { return false }
        let allApps = entries.flatMap { $0 }
        return entries.allSatisfy { !$0.isEmpty }
            && allApps.allSatisfy { $0 == selfApp || standardized($0) == selfApp }
            && allApps.contains(selfApp)
    }

    /// This app's identity as an access-list entry names it, nil when it cannot be read.
    static let selfApp: String? = {
        var app: SecTrustedApplication?
        guard SecTrustedApplicationCreateFromPath(nil, &app) == errSecSuccess, let app else { return nil }
        return FloatKeychainSecretStore.identity(of: app)
    }()

    private static func standardized(_ path: String) -> String {
        path.hasPrefix("/") ? URL(fileURLWithPath: path).standardizedFileURL.path : path
    }
}

/// Where a secret lives. The app uses the Keychain; tests use a fake or a throwaway service.
protocol FloatSecretStore {
    func read() -> FloatSecretRead
    func add(_ secret: Data) -> FloatSecretAdd
    func access() -> FloatSecretAccess
    @discardableResult func delete() -> OSStatus
    /// Changes the value of the existing item in place (its access list stays), or adds it when there is none.
    /// No moment without an item, unlike `replace`. True when stored.
    func update(_ secret: Data) -> Bool
}

/// Who the item's access list lets decrypt without asking.
enum FloatSecretAccess: Equatable {
    /// One list of trusted programs (identities) per access-list entry that can decrypt.
    case entries([[String]])
    /// Some entry that can decrypt is open to any application.
    case anyApp
    case unreadable(OSStatus)
}

enum FloatSecretRead: Equatable {
    case found(Data)
    case missing
    case failed(OSStatus)
}

enum FloatSecretAdd: Equatable {
    case added
    case duplicate
    case failed(OSStatus)
}

extension FloatSecretStore {
    /// The value, only when the item's access list is FloatTerm's own (`FloatKeychainAccessCheck`).
    func trustedRead(selfApp: String? = FloatKeychainAccessCheck.selfApp) -> FloatSecretRead {
        let value = read()
        guard case .found = value else { return value }
        return FloatKeychainAccessCheck.accessIsTrusted(access(), selfApp: selfApp) ? value : .failed(errSecInvalidOwnerEdit)
    }

    /// Stores `secret` in a fresh self-only item: an existing item (possibly someone else's, with a
    /// wider access list) is deleted first, never updated in place.
    func replace(with secret: Data) -> FloatSecretAdd {
        delete()
        return add(secret)
    }

    /// Stores that have no in-place change fall back to `replace`.
    func update(_ secret: Data) -> Bool {
        replace(with: secret) == .added
    }
}

/// A generic password in the login (file-based) Keychain, whose access list trusts only the app
/// that created it (FloatTerm). Other programs get a prompt or are denied.
struct FloatKeychainSecretStore: FloatSecretStore {
    var service: String
    var account: String
    var label: String

    var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // The file-based login keychain is the one with per-app access lists (SecAccess).
            kSecUseDataProtectionKeychain as String: false,
        ]
    }

    func read() -> FloatSecretRead {
        guard FloatKeychainGate.allow() else { return .missing }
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
    func access() -> FloatSecretAccess {
        guard FloatKeychainGate.allow() else { return .unreadable(errSecNotAvailable) }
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

    func add(_ secret: Data) -> FloatSecretAdd {
        // Without an explicit self-only access list the item is not created (fail closed).
        guard FloatKeychainGate.allow() else { return .failed(errSecNotAvailable) }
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

    @discardableResult
    func delete() -> OSStatus {
        guard FloatKeychainGate.allow() else { return errSecItemNotFound }
        return SecItemDelete(baseQuery as CFDictionary)
    }

    /// SecItemUpdate keeps the item and its access list; call it only on an item `trustedRead` accepted.
    func update(_ secret: Data) -> Bool {
        guard FloatKeychainGate.allow() else { return false }
        let status = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: secret] as CFDictionary)
        if status == errSecItemNotFound { return add(secret) == .added }
        return status == errSecSuccess
    }

    /// An access list whose only trusted application is the calling app.
    static func selfOnlyAccess(label: String) -> SecAccess? {
        var app: SecTrustedApplication?
        guard SecTrustedApplicationCreateFromPath(nil, &app) == errSecSuccess, let app else { return nil }
        var access: SecAccess?
        guard SecAccessCreate(label as CFString, [app] as CFArray, &access) == errSecSuccess else { return nil }
        return access
    }
}
