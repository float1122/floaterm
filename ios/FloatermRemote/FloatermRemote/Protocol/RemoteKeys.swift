import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Something that signs with a P-256 key and gives DER signatures (MOBILE-PROTOCOL.md §1).
protocol RemoteSigner {
    /// X9.63 uncompressed public key, 65 bytes.
    var publicKey: Data { get }
    func sign(_ message: Data) throws -> Data
}

/// A software key: tests only. The app keeps its keys in the Secure Enclave.
struct SoftwareSigner: RemoteSigner {
    let key: P256.Signing.PrivateKey
    var publicKey: Data { key.publicKey.x963Representation }
    func sign(_ message: Data) throws -> Data { try key.signature(for: message).derRepresentation }
}

/// A Secure Enclave key. The bio key asks for Face ID on every use.
struct EnclaveSigner: RemoteSigner {
    let key: SecureEnclave.P256.Signing.PrivateKey
    var publicKey: Data { key.publicKey.x963Representation }
    func sign(_ message: Data) throws -> Data { try key.signature(for: message).derRepresentation }
}

enum RemoteKeyError: Error, Equatable {
    case enclaveUnavailable
    case keychain(OSStatus)
    case missing
}

/// The phone's three keys (§2): sign (Secure Enclave, no biometry), bio (Secure Enclave, `.biometryCurrentSet`),
/// kx (X25519 in the Keychain, this device only). Secure Enclave keys are stored as their opaque
/// `dataRepresentation`, which only this device's enclave can use.
struct RemoteKeyStore {
    static let service = "floaterm-remote.keys"

    struct Keys {
        let sign: RemoteSigner
        let bio: RemoteSigner
        let kx: Curve25519.KeyAgreement.PrivateKey
        var device: String { RemoteProtocol.deviceID(signKey: sign.publicKey) }
    }

    /// The keys, or nil when this phone has none yet.
    static func load(context: LAContext? = nil) throws -> Keys? {
        guard let signData = try read("sign"), let bioData = try read("bio"), let kxData = try read("kx") else { return nil }
        let sign = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: signData)
        let bio = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: bioData, authenticationContext: context)
        let kx = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: kxData)
        return Keys(sign: EnclaveSigner(key: sign), bio: EnclaveSigner(key: bio), kx: kx)
    }

    /// Makes a fresh set (a new pairing), replacing any old one.
    static func create() throws -> Keys {
        guard SecureEnclave.isAvailable else { throw RemoteKeyError.enclaveUnavailable }
        var error: Unmanaged<CFError>?
        guard let plain = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage], &error),
              let biometric = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                              [.privateKeyUsage, .biometryCurrentSet], &error) else {
            throw RemoteKeyError.enclaveUnavailable
        }
        let sign = try SecureEnclave.P256.Signing.PrivateKey(accessControl: plain)
        let bio = try SecureEnclave.P256.Signing.PrivateKey(accessControl: biometric)
        let kx = Curve25519.KeyAgreement.PrivateKey()
        try write("sign", sign.dataRepresentation)
        try write("bio", bio.dataRepresentation)
        try write("kx", kx.rawRepresentation)
        return Keys(sign: EnclaveSigner(key: sign), bio: EnclaveSigner(key: bio), kx: kx)
    }

    static func forget() {
        for account in ["sign", "bio", "kx"] {
            SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account] as CFDictionary)
        }
    }

    // MARK: Keychain

    static func read(_ account: String, service: String = service) throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
                                          kSecReturnData: true] as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw RemoteKeyError.keychain(status) }
        return result as? Data
    }

    static func write(_ account: String, _ data: Data, service: String = service) throws {
        let query = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account] as CFDictionary
        SecItemDelete(query)
        let status = SecItemAdd([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
                                 kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly, kSecValueData: data] as CFDictionary, nil)
        guard status == errSecSuccess else { throw RemoteKeyError.keychain(status) }
    }
}

/// The paired Mac, pinned at pairing. Kept in the Keychain (this device only).
struct PairedMac: Codable, Equatable {
    var host: String
    var port: UInt16
    var name: String
    var device: String
    /// The Mac's X25519 key, base64 (its fingerprint was checked against the QR code).
    var macKx: String
    var expiresAt: String

    private static let account = "paired-mac"

    static func load() -> PairedMac? {
        guard let data = try? RemoteKeyStore.read(account) else { return nil }
        return try? JSONDecoder().decode(PairedMac.self, from: data)
    }

    func save() throws { try RemoteKeyStore.write(Self.account, try JSONEncoder().encode(self)) }

    static func forget() {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: RemoteKeyStore.service,
                       kSecAttrAccount: account] as CFDictionary)
    }
}
