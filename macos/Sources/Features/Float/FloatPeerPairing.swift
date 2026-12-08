import CryptoKit
import Foundation
import OSLog

extension FloatPeerPaths {
    static var stateDirectory: URL { FloatPaths.supportDirectory.appendingPathComponent("peers", isDirectory: true) }
}

// MARK: Identity

/// This install's Ed25519 identity. The private key lives in a self-only login Keychain item (one per
/// bundle id, so a test build never touches the live app's key). Peer id = first 16 hex of SHA-256(public key).
struct FloatPeerIdentity {
    let privateKey: Curve25519.Signing.PrivateKey

    var publicKey: Curve25519.Signing.PublicKey { privateKey.publicKey }
    var publicKeyBase64: String { publicKey.rawRepresentation.base64EncodedString() }
    var peerID: String { Self.peerID(publicKey.rawRepresentation) }

    static func peerID(_ rawPublicKey: Data) -> String {
        SHA256.hash(data: rawPublicKey).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    static func isPeerID(_ text: String) -> Bool {
        text.count == 16 && text.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
    }

    static var keychainService: String { (Bundle.main.bundleIdentifier ?? "do.float.term") + ".peer-identity" }

    static func store(service: String = keychainService) -> FloatSecretStore {
        FloatKeychainSecretStore(service: service, account: "ed25519", label: "Floaterm peer identity")
    }

    /// The stored identity, or a new one saved now. Nil when the Keychain refuses (the messenger stays off).
    static func loadOrCreate(store: FloatSecretStore = store()) -> FloatPeerIdentity? {
        switch store.trustedRead() {
        case .found(let data):
            if let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) { return FloatPeerIdentity(privateKey: key) }
            return nil
        case .missing:
            return reset(store: store)
        case .failed:
            return nil
        }
    }

    /// A fresh key replaces the stored one: every existing pairing stops working (the peers no longer know this key).
    static func reset(store: FloatSecretStore = store()) -> FloatPeerIdentity? {
        let key = Curve25519.Signing.PrivateKey()
        guard store.replace(with: key.rawRepresentation) == .added else { return nil }
        return FloatPeerIdentity(privateKey: key)
    }
}

// MARK: Pins

/// One paired Floaterm. Its public key and Tailscale node key are pinned: a changed key is refused, never re-learned.
struct FloatPeerPin: Codable, Equatable {
    var alias: String
    var id: String
    var publicKey: String
    var nodeKey: String
    /// Tailscale address or MagicDNS name, and the messenger port there.
    var host: String
    var port: UInt16
    var pairedAt: Date
    var expiresAt: Date
    var proto: Int
    /// Received requests go to the owner (not the controller) when true.
    var ownerReview: Bool = false

    var key: Curve25519.Signing.PublicKey? {
        Data(base64Encoded: publicKey).flatMap { try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }
    }

    func isExpired(now: Date) -> Bool { now >= expiresAt }
}

/// `~/.config/floaterm/peers.json`: the listening port and the pins. Local only, mode 600.
struct FloatPeerPinFile: Codable, Equatable {
    var port: UInt16 = FloatPeerProtocol.defaultPort
    var peers: [FloatPeerPin] = []

    func pin(id: String) -> FloatPeerPin? { peers.first { $0.id == id } }

    func pin(alias: String) -> FloatPeerPin? {
        peers.first { $0.alias.caseInsensitiveCompare(alias) == .orderedSame } ?? pin(id: alias)
    }

    static func load(_ url: URL) -> FloatPeerPinFile {
        guard let data = try? Data(contentsOf: url) else { return .init() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(FloatPeerPinFile.self, from: data)) ?? .init()
    }

    func save(_ url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FloatPeerFiles.writePrivate(try encoder.encode(self), to: url)
    }

    static func isValidAlias(_ alias: String) -> Bool {
        alias.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$"#, options: .regularExpression) != nil
    }
}

enum FloatPeerFiles {
    /// Atomic write, then owner-only permissions (600) on the file and 700 on its folder.
    static func writePrivate(_ data: Data, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        chmod(url.path, 0o600)
    }
}

// MARK: Pairing

/// Code + HMAC + SAS. The code is never sent: both sides prove they know it with HMACs over their keys and
/// nonces (B first, then A, constant-time checks). Then both screens show a 6-digit number derived from both
/// keys and nonces, and each owner (or controller) types the other side's number before the pin is saved.
enum FloatPeerPairing {
    static let codeLifetime: TimeInterval = 10 * 60
    /// Wrong codes from one address before that address is locked out (the invite stays open for others).
    static let maxWrongCodes = 5
    /// Wrong codes in all before the invite is thrown away (bounds guessing across many addresses).
    static let maxWrongTotal = 20
    static let hourlyAttempts = 10
    static let lockout: TimeInterval = 3600

    static func makeCode() -> String { FloatOwnerBotRegistration.makeCode() }

    static func normalizedCode(_ code: String) -> String {
        code.uppercased().filter { !$0.isWhitespace && $0 != "-" }
    }

    static func isWellFormedCode(_ code: String) -> Bool {
        let normalized = normalizedCode(code)
        return normalized.count == FloatOwnerBotRegistration.codeLength
            && normalized.allSatisfy { FloatOwnerBotRegistration.alphabet.contains($0) }
    }

    static func key(code: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(normalizedCode(code).utf8)),
                               salt: Data("floaterm-peer-pair-v\(FloatPeerProtocol.version)".utf8),
                               info: Data("pair".utf8), outputByteCount: 32)
    }

    static func joinerMAC(key: SymmetricKey, pubB: Data, nonceB: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data("B|v\(FloatPeerProtocol.version)|".utf8) + pubB + nonceB, using: key))
    }

    static func inviterMAC(key: SymmetricKey, pubA: Data, nonceA: Data, pubB: Data, nonceB: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data("A|v\(FloatPeerProtocol.version)|".utf8) + pubA + nonceA + pubB + nonceB, using: key))
    }

    /// Constant-time HMAC check.
    static func validMAC(_ mac: Data, for message: Data, key: SymmetricKey) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: message, using: key)
    }

    static func validJoinerMAC(_ mac: Data, key: SymmetricKey, pubB: Data, nonceB: Data) -> Bool {
        validMAC(mac, for: Data("B|v\(FloatPeerProtocol.version)|".utf8) + pubB + nonceB, key: key)
    }

    static func validInviterMAC(_ mac: Data, key: SymmetricKey, pubA: Data, nonceA: Data, pubB: Data, nonceB: Data) -> Bool {
        validMAC(mac, for: Data("A|v\(FloatPeerProtocol.version)|".utf8) + pubA + nonceA + pubB + nonceB, key: key)
    }

    /// The 6-digit number both screens show: SHA-256(pubA‖pubB‖nonceA‖nonceB), first 4 bytes mod 10^6.
    static func sas(pubA: Data, pubB: Data, nonceA: Data, nonceB: Data) -> String {
        let digest = Array(SHA256.hash(data: pubA + pubB + nonceA + nonceB))
        let value = (UInt32(digest[0]) << 24 | UInt32(digest[1]) << 16 | UInt32(digest[2]) << 8 | UInt32(digest[3])) % 1_000_000
        return String(format: "%06u", value)
    }

    /// Compares typed digits to the SAS without an early exit.
    static func sasMatches(_ typed: String, _ sas: String) -> Bool {
        let a = Array(typed.filter(\.isNumber).utf8)
        let b = Array(sas.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func nonce() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<16).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }
}

/// The inviter's open code: one use, 10 minutes. An address with 5 wrong codes is locked out; 20 wrong codes in
/// all throw the invite away, so no single tailnet node can burn someone else's invite.
struct FloatPeerInvite: Equatable {
    let code: String
    let alias: String
    let startedAt: Date
    var wrong = 0
    var wrongBy: [String: Int] = [:]

    var expiresAt: Date { startedAt.addingTimeInterval(FloatPeerPairing.codeLifetime) }
    func isExpired(now: Date) -> Bool { now >= expiresAt }
}

/// Pairing attempts in the last hour; more than `hourlyAttempts` locks pairing for an hour.
struct FloatPeerAttempts: Equatable {
    var stamps: [Date] = []
    var lockedUntil: Date?

    func isLocked(now: Date) -> Bool { lockedUntil.map { now < $0 } ?? false }

    mutating func record(now: Date) {
        stamps = stamps.filter { now.timeIntervalSince($0) < 3600 } + [now]
        if stamps.count > FloatPeerPairing.hourlyAttempts { lockedUntil = now.addingTimeInterval(FloatPeerPairing.lockout) }
    }
}

/// Pairing attempts kept per source: "local" for this install's own invite and join calls, "ip:<address>" for
/// pair1 frames from the tailnet. One noisy node locks only itself, never pairing for everyone.
struct FloatPeerAttemptBook: Equatable {
    static let local = "local"
    static func remote(_ address: String) -> String { "ip:" + address }

    private(set) var bySource: [String: FloatPeerAttempts] = [:]

    func isLocked(_ source: String, now: Date) -> Bool { bySource[source]?.isLocked(now: now) ?? false }

    mutating func record(_ source: String, now: Date) {
        prune(now: now)
        bySource[source, default: FloatPeerAttempts()].record(now: now)
    }

    mutating func lock(_ source: String, now: Date) {
        bySource[source, default: FloatPeerAttempts()].lockedUntil = now.addingTimeInterval(FloatPeerPairing.lockout)
    }

    /// Forgets sources with no attempt in the last hour and no lock.
    mutating func prune(now: Date) {
        bySource = bySource.filter { _, value in
            value.isLocked(now: now) || value.stamps.contains { now.timeIntervalSince($0) < 3600 }
        }
    }
}
/// A pairing whose code matched, waiting for the owner to type the other side's number.
struct FloatPeerPending: Equatable {
    let alias: String
    let publicKey: Data
    let nodeKey: String
    let host: String
    let port: UInt16
    let sas: String
    let expiresAt: Date
    let proto: Int

    var peerID: String { FloatPeerIdentity.peerID(publicKey) }

    func pin(now: Date) -> FloatPeerPin {
        FloatPeerPin(alias: alias, id: peerID, publicKey: publicKey.base64EncodedString(), nodeKey: nodeKey, host: host,
                     port: port, pairedAt: now, expiresAt: now.addingTimeInterval(FloatPeerProtocol.pairLifetime), proto: proto)
    }
}

/// Remote-influenced text (host, peer id) as shown on the owner's screen: control, format (bidi, zero-width),
/// line/paragraph separator, private-use and unassigned scalars are dropped, other whitespace becomes a plain
/// space, and the result is capped so it cannot push the 6-digit number off the row.
enum FloatPeerDisplay {
    static let hostLimit = 64
    static let shortIDLength = 8

    static func sanitize(_ text: String, limit: Int) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            // Combining marks stack without limit on one base and can draw over the number line above or below.
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate,
                 .nonspacingMark, .enclosingMark:
                continue
            case .spaceSeparator:
                scalars.append(" ")
            default:
                scalars.append(scalar)
            }
        }
        let clean = String(scalars).trimmingCharacters(in: .whitespaces)
        guard clean.count > limit else { return clean.isEmpty ? "?" : clean }
        return String(clean.prefix(max(limit - 1, 0))) + "…"
    }

    static func host(_ host: String) -> String { sanitize(host, limit: hostLimit) }
    static func shortID(_ peerID: String) -> String { sanitize(String(peerID.prefix(shortIDLength)), limit: shortIDLength) }
}
