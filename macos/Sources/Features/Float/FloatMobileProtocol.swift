import CryptoKit
import Foundation

/// Floaterm mobile remote, wire protocol v1 (docs/floaterm/MOBILE-PROTOCOL.md). Pure functions only:
/// derivations, signing strings and sealing, so both the server and the tests use the same bytes.
enum FloatMobileProtocol {
    static let version = 1
    static let defaultPort: UInt16 = 47_822
    static let clockSkew: TimeInterval = 60
    static let nonceMemory: TimeInterval = 120
    static let maxNoncesPerDevice = 4096
    static let seqWindow: UInt64 = 64
    static let sessionLifetime: TimeInterval = 12 * 3600
    static let sessionIdle: TimeInterval = 30 * 60
    static let maxSessionsPerDevice = 4
    static let sessionsPerHour = 30
    static let requestsPerMinute = 120
    static let maxDevices = 2
    static let deviceLifetime: TimeInterval = 90 * 86_400
    static let maxHeaderBytes = 8 * 1024
    static let maxBodyBytes = 64 * 1024
    static let maxWSMessage = 256 * 1024
    static let maxDeviceName = 40

    // MARK: Encoding helpers

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func hexData(_ text: String) -> Data? {
        guard text.count % 2 == 0, text.allSatisfy({ $0.isHexDigit }) else { return nil }
        var out = Data(capacity: text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    static func isLowerHex(_ text: String, count: Int) -> Bool {
        text.count == count && text.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: Identity

    /// Device id: first 16 hex of SHA-256(sign public key, X9.63).
    static func deviceID(signKey: Data) -> String { String(hex(sha256(signKey)).prefix(16)) }

    /// Mac fingerprint: first 16 hex of SHA-256(Mac kx public key).
    static func fingerprint(macKx: Data) -> String { String(hex(sha256(macKx)).prefix(16)) }

    static func p256Key(_ data: Data) -> P256.Signing.PublicKey? {
        guard data.count == 65, data.first == 0x04 else { return nil }
        return try? P256.Signing.PublicKey(x963Representation: data)
    }

    static func x25519Key(_ data: Data) -> Curve25519.KeyAgreement.PublicKey? {
        guard data.count == 32 else { return nil }
        return try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: data)
    }

    /// DER ECDSA P-256 / SHA-256 check.
    static func verify(signature: Data, of message: Data, key: P256.Signing.PublicKey) -> Bool {
        guard signature.count <= 80, let sig = try? P256.Signing.ECDSASignature(derRepresentation: signature) else { return false }
        return key.isValidSignature(sig, for: message)
    }

    // MARK: Pairing

    static func normalizedCode(_ code: String) -> String { FloatPeerPairing.normalizedCode(code) }

    static func pairKey(code: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(normalizedCode(code).utf8)),
                               salt: Data("floaterm-mobile-pair-v1".utf8), info: Data("pair".utf8), outputByteCount: 32)
    }

    static func phoneMACMessage(sign: Data, bio: Data, kx: Data, nonce: Data) -> Data {
        Data("floaterm-mobile-pair|P|v1|".utf8) + sign + bio + kx + nonce
    }

    static func macMACMessage(macKx: Data, macNonce: Data, sign: Data, bio: Data, kx: Data, phoneNonce: Data) -> Data {
        Data("floaterm-mobile-pair|M|v1|".utf8) + macKx + macNonce + sign + bio + kx + phoneNonce
    }

    static func hmac(_ message: Data, key: SymmetricKey) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
    }

    static func validHMAC(_ mac: Data, for message: Data, key: SymmetricKey) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: message, using: key)
    }

    static func sas(macKx: Data, sign: Data, bio: Data, kx: Data, macNonce: Data, phoneNonce: Data) -> String {
        let digest = Array(sha256(Data("floaterm-mobile-sas|v1|".utf8) + macKx + sign + bio + kx + macNonce + phoneNonce))
        let value = (UInt32(digest[0]) << 24 | UInt32(digest[1]) << 16 | UInt32(digest[2]) << 8 | UInt32(digest[3])) % 1_000_000
        return String(format: "%06u", value)
    }

    static func finishBytes(pairing: String, sas: String) -> Data {
        Data("floaterm-mobile-pair-finish|v1\n\(pairing)\n\(sas)\n".utf8)
    }

    // MARK: Session

    static func sessionBytes(device: String, eph: String, ts: String, nonce: String) -> Data {
        Data("floaterm-mobile-session|v1\n\(device)\n\(eph)\n\(ts)\n\(nonce)\n".utf8)
    }

    static func transcript(device: String, session: String, ts: String, nonce: Data, phoneEph: Data, macEph: Data,
                           phoneKx: Data, macKx: Data) -> Data {
        sha256(Data("floaterm-mobile-session|v1|\(device)|\(session)|\(ts)|".utf8) + nonce + phoneEph + macEph + phoneKx + macKx)
    }

    struct SessionKeys {
        let c2m: SymmetricKey
        let m2c: SymmetricKey
        let confirm: Data
    }

    /// The Mac side of the key schedule: es, ss, ee, se → HKDF → (kc2m, km2c), plus the confirm tag.
    static func macSessionKeys(macStatic: Curve25519.KeyAgreement.PrivateKey, macEph: Curve25519.KeyAgreement.PrivateKey,
                               phoneKx: Curve25519.KeyAgreement.PublicKey, phoneEph: Curve25519.KeyAgreement.PublicKey,
                               transcript: Data) throws -> SessionKeys {
        let es = try macStatic.sharedSecretFromKeyAgreement(with: phoneEph)
        let ss = try macStatic.sharedSecretFromKeyAgreement(with: phoneKx)
        let ee = try macEph.sharedSecretFromKeyAgreement(with: phoneEph)
        let se = try macEph.sharedSecretFromKeyAgreement(with: phoneKx)
        return keys(ikm: [es, ss, ee, se].map(bytes).reduce(Data(), +), transcript: transcript)
    }

    /// The phone side (used by tests and by any client written in Swift).
    static func phoneSessionKeys(phoneStatic: Curve25519.KeyAgreement.PrivateKey, phoneEph: Curve25519.KeyAgreement.PrivateKey,
                                 macKx: Curve25519.KeyAgreement.PublicKey, macEph: Curve25519.KeyAgreement.PublicKey,
                                 transcript: Data) throws -> SessionKeys {
        let es = try phoneEph.sharedSecretFromKeyAgreement(with: macKx)
        let ss = try phoneStatic.sharedSecretFromKeyAgreement(with: macKx)
        let ee = try phoneEph.sharedSecretFromKeyAgreement(with: macEph)
        let se = try phoneStatic.sharedSecretFromKeyAgreement(with: macEph)
        return keys(ikm: [es, ss, ee, se].map(bytes).reduce(Data(), +), transcript: transcript)
    }

    private static func bytes(_ secret: SharedSecret) -> Data { secret.withUnsafeBytes { Data($0) } }

    private static func keys(ikm: Data, transcript: Data) -> SessionKeys {
        let okm = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: transcript,
                                         info: Data("floaterm-mobile-v1 session keys".utf8), outputByteCount: 64)
        let raw = okm.withUnsafeBytes { Data($0) }
        let m2c = SymmetricKey(data: raw.suffix(32))
        return SessionKeys(c2m: SymmetricKey(data: raw.prefix(32)), m2c: m2c,
                           confirm: hmac(Data("floaterm-mobile-confirm|v1|".utf8) + transcript, key: m2c))
    }

    // MARK: Sealing

    enum Direction: String { case c2m, m2c }
    enum Channel: String { case http, ws }

    static func nonce(channel: Channel, seq: UInt64) -> Data {
        var prefix = UInt32(channel == .http ? 0 : 1).bigEndian
        var counter = seq.bigEndian
        return Data(bytes: &prefix, count: 4) + Data(bytes: &counter, count: 8)
    }

    static func aad(direction: Direction, channel: Channel, session: String, seq: UInt64) -> Data {
        Data("floaterm-mobile|v1|\(direction.rawValue)|\(channel.rawValue)|\(session)|\(seq)".utf8)
    }

    static func seal(_ plaintext: Data, key: SymmetricKey, direction: Direction, channel: Channel, session: String, seq: UInt64) -> Data? {
        guard let nonce = try? ChaChaPoly.Nonce(data: nonce(channel: channel, seq: seq)),
              let box = try? ChaChaPoly.seal(plaintext, using: key, nonce: nonce,
                                             authenticating: aad(direction: direction, channel: channel, session: session, seq: seq))
        else { return nil }
        return box.ciphertext + box.tag
    }

    static func open(_ sealed: Data, key: SymmetricKey, direction: Direction, channel: Channel, session: String, seq: UInt64) -> Data? {
        guard sealed.count >= 16, let nonce = try? ChaChaPoly.Nonce(data: nonce(channel: channel, seq: seq)),
              let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: sealed.dropLast(16), tag: sealed.suffix(16)) else { return nil }
        return try? ChaChaPoly.open(box, using: key,
                                    authenticating: aad(direction: direction, channel: channel, session: session, seq: seq))
    }

    // MARK: Requests

    static func requestSigningBytes(device: String, session: String, method: String, target: String, body: Data,
                                    ts: String, nonce: String, seq: String, key: String) -> Data {
        Data(("floaterm-mobile-req|v1\n\(device)\n\(session)\n\(method)\n\(target)\n\(hex(sha256(body)))\n"
              + "\(ts)\n\(nonce)\n\(seq)\n\(key)\n").utf8)
    }

    /// QR payload: floaterm://pair?p=<b64url(JSON)>.
    static func qrURL(host: String, port: UInt16, code: String, fingerprint: String, name: String) -> String {
        let object: [String: Any] = ["v": version, "host": host, "port": Int(port), "code": code, "fp": fingerprint,
                                     "name": String(name.prefix(64))]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return "floaterm://pair?p=" + base64URL(data)
    }

    static func isValidDeviceName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= maxDeviceName
            && name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format }
    }
}

/// The error codes of MOBILE-PROTOCOL.md §8 with their HTTP status.
enum FloatMobileError: String, Error, Equatable {
    case badRequest = "bad_request", badSeal = "bad_seal", version
    case nodeMismatch = "node_mismatch", unknownDevice = "unknown_device", sessionUnknown = "session_unknown"
    case sessionExpired = "session_expired", staleTS = "stale_ts", replay, badSeq = "bad_seq"
    case badSignature = "bad_signature", badCode = "bad_code"
    case biometricRequired = "biometric_required", forbidden, deviceLimit = "device_limit"
    case pairRejected = "pair_rejected", notTailnet = "not_tailnet", selfPairing = "self_pairing", notPhone = "not_phone"
    case notFound = "not_found", noInvite = "no_invite", methodNotAllowed = "method_not_allowed"
    case conflict, busy, pairExpired = "pair_expired", deviceExpired = "device_expired"
    case tooLarge = "too_large", locked, rateLimited = "rate_limited"
    case internalError = "internal", notImplemented = "not_implemented", unavailable

    var status: Int {
        switch self {
        case .badRequest, .badSeal, .version: 400
        case .nodeMismatch, .unknownDevice, .sessionUnknown, .sessionExpired, .staleTS, .replay, .badSeq, .badSignature, .badCode: 401
        case .biometricRequired, .forbidden, .deviceLimit, .pairRejected, .notTailnet, .selfPairing, .notPhone: 403
        case .notFound, .noInvite: 404
        case .methodNotAllowed: 405
        case .conflict, .busy: 409
        case .pairExpired, .deviceExpired: 410
        case .tooLarge: 413
        case .locked: 423
        case .rateLimited: 429
        case .internalError: 500
        case .notImplemented: 501
        case .unavailable: 503
        }
    }

    var body: [String: Any] { ["error": ["code": rawValue, "message": message]] }

    var message: String {
        switch self {
        case .badRequest: "malformed request"
        case .badSeal: "body did not open"
        case .version: "unsupported protocol version"
        case .nodeMismatch: "tailscale node does not match the paired device"
        case .unknownDevice: "device is not paired"
        case .sessionUnknown: "unknown session"
        case .sessionExpired: "session expired"
        case .staleTS: "timestamp outside the allowed window"
        case .replay: "nonce already used"
        case .badSeq: "sequence number refused"
        case .badSignature: "signature did not verify"
        case .badCode: "pairing code is wrong"
        case .biometricRequired: "this request needs the biometric key"
        case .forbidden: "not allowed from a phone"
        case .deviceLimit: "two devices are already paired"
        case .pairRejected: "the owner rejected this pairing"
        case .notTailnet: "only tailnet addresses may connect"
        case .selfPairing: "a phone cannot pair from this Mac itself"
        case .notPhone: "only an iPhone or iPad tailnet node may pair"
        case .notFound: "not found"
        case .noInvite: "no open invite"
        case .methodNotAllowed: "method not allowed"
        case .conflict: "changed meanwhile"
        case .busy: "busy"
        case .pairExpired: "pairing expired"
        case .deviceExpired: "device pairing expired"
        case .tooLarge: "too large"
        case .locked: "pairing is locked for this address"
        case .rateLimited: "too many requests"
        case .internalError: "internal error"
        case .notImplemented: "not implemented yet"
        case .unavailable: "unavailable"
        }
    }
}
