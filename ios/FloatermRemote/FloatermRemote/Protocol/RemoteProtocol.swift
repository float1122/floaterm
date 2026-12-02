import CryptoKit
import Foundation

/// The phone side of the Floaterm mobile wire protocol v1 (docs/floaterm/MOBILE-PROTOCOL.md).
/// Pure functions: derivations, signing strings and sealing. Same bytes as the Mac's FloatMobileProtocol.
enum RemoteProtocol {
    static let version = 1
    static let codeAlphabet = Set("ABCDEFGHJKMNPQRSTUVWXYZ23456789")

    // MARK: Encoding

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func hexData(_ text: String) -> Data? {
        guard text.count % 2 == 0, text.allSatisfy(\.isHexDigit) else { return nil }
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

    static func random(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "no system randomness")
        return Data(bytes)
    }

    static func base64URLDecode(_ text: String) -> Data? {
        var base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base.count % 4 != 0 { base.append("=") }
        return Data(base64Encoded: base)
    }

    // MARK: Identity

    static func deviceID(signKey: Data) -> String { String(hex(sha256(signKey)).prefix(16)) }
    static func fingerprint(macKx: Data) -> String { String(hex(sha256(macKx)).prefix(16)) }

    static func p256Key(_ data: Data) -> P256.Signing.PublicKey? {
        guard data.count == 65, data.first == 0x04 else { return nil }
        return try? P256.Signing.PublicKey(x963Representation: data)
    }

    static func x25519Key(_ data: Data) -> Curve25519.KeyAgreement.PublicKey? {
        guard data.count == 32 else { return nil }
        return try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: data)
    }

    // MARK: Pairing (§4)

    static func normalizedCode(_ code: String) -> String {
        code.uppercased().filter { $0 != " " && $0 != "-" }
    }

    static func isValidCode(_ code: String) -> Bool {
        let code = normalizedCode(code)
        return code.count == 8 && code.allSatisfy(codeAlphabet.contains)
    }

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

    static func hmac(_ message: Data, key: SymmetricKey) -> Data { Data(HMAC<SHA256>.authenticationCode(for: message, using: key)) }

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

    // MARK: Session (§5)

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

    static func phoneSessionKeys(phoneStatic: Curve25519.KeyAgreement.PrivateKey, phoneEph: Curve25519.KeyAgreement.PrivateKey,
                                 macKx: Curve25519.KeyAgreement.PublicKey, macEph: Curve25519.KeyAgreement.PublicKey,
                                 transcript: Data) throws -> SessionKeys {
        let es = try phoneEph.sharedSecretFromKeyAgreement(with: macKx)
        let ss = try phoneStatic.sharedSecretFromKeyAgreement(with: macKx)
        let ee = try phoneEph.sharedSecretFromKeyAgreement(with: macEph)
        let se = try phoneStatic.sharedSecretFromKeyAgreement(with: macEph)
        let ikm = [es, ss, ee, se].map { $0.withUnsafeBytes { Data($0) } }.reduce(Data(), +)
        let okm = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: transcript,
                                         info: Data("floaterm-mobile-v1 session keys".utf8), outputByteCount: 64)
        let raw = okm.withUnsafeBytes { Data($0) }
        let m2c = SymmetricKey(data: raw.suffix(32))
        return SessionKeys(c2m: SymmetricKey(data: raw.prefix(32)), m2c: m2c,
                           confirm: hmac(Data("floaterm-mobile-confirm|v1|".utf8) + transcript, key: m2c))
    }

    // MARK: Sealing (§5.3)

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
        return try? ChaChaPoly.open(box, using: key, authenticating: aad(direction: direction, channel: channel, session: session, seq: seq))
    }

    // MARK: Signed requests (§6)

    static func requestSigningBytes(device: String, session: String, method: String, target: String, body: Data,
                                    ts: String, nonce: String, seq: String, key: String) -> Data {
        Data(("floaterm-mobile-req|v1\n\(device)\n\(session)\n\(method)\n\(target)\n\(hex(sha256(body)))\n"
              + "\(ts)\n\(nonce)\n\(seq)\n\(key)\n").utf8)
    }

    /// The §6 headers for one request. `signer` signs the signing string (DER).
    static func signedHeaders(device: String, session: String, method: String, target: String, body: Data,
                              ts: String, nonce: String, seq: UInt64, keyClass: String,
                              sign: (Data) throws -> Data) rethrows -> [(String, String)] {
        let signing = requestSigningBytes(device: device, session: session, method: method, target: target, body: body,
                                          ts: ts, nonce: nonce, seq: String(seq), key: keyClass)
        let signature = try sign(signing)
        return [("X-FT-Device", device), ("X-FT-Session", session), ("X-FT-TS", ts), ("X-FT-Nonce", nonce),
                ("X-FT-Seq", String(seq)), ("X-FT-Key", keyClass), ("X-FT-Sig", signature.base64EncodedString())]
    }

    /// Decimal Unix seconds, no fraction.
    static func timestamp(_ date: Date) -> String { String(Int(date.timeIntervalSince1970)) }
}

/// floaterm://pair?p=<b64url(JSON)> (§3).
struct PairingLink: Equatable {
    let host: String
    let port: UInt16
    let code: String
    let fingerprint: String
    let name: String

    enum Problem: Error, Equatable { case notALink, version, host, port, code, fingerprint, name }

    static func parse(_ text: String) -> Result<PairingLink, Problem> {
        guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == "floaterm", components.host == "pair",
              let payload = components.queryItems?.first(where: { $0.name == "p" })?.value,
              let data = RemoteProtocol.base64URLDecode(payload),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .failure(.notALink) }
        guard (object["v"] as? NSNumber)?.intValue == RemoteProtocol.version else { return .failure(.version) }
        guard let host = object["host"] as? String, isAllowedHost(host) else { return .failure(.host) }
        guard let port = (object["port"] as? NSNumber)?.intValue, (1...65535).contains(port) else { return .failure(.port) }
        guard let code = object["code"] as? String, RemoteProtocol.isValidCode(code) else { return .failure(.code) }
        guard let fp = object["fp"] as? String, RemoteProtocol.isLowerHex(fp, count: 16) else { return .failure(.fingerprint) }
        let name = object["name"] as? String ?? ""
        guard name.count <= 64 else { return .failure(.name) }
        return .success(PairingLink(host: host.lowercased(), port: UInt16(port), code: RemoteProtocol.normalizedCode(code),
                                    fingerprint: fp, name: name))
    }

    /// Only a MagicDNS name (`*.ts.net`) or a tailnet IPv4 address (100.64.0.0/10).
    static func isAllowedHost(_ host: String) -> Bool {
        let host = host.lowercased()
        if host.hasSuffix(".ts.net") {
            let labels = host.split(separator: ".", omittingEmptySubsequences: false)
            return labels.count >= 3 && labels.allSatisfy { label in
                !label.isEmpty && label.count <= 63 && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isNumber), !(part.count > 1 && part.hasPrefix("0")) else { return nil }
            return Int(part).flatMap { $0 <= 255 ? $0 : nil }
        }
        guard octets.count == 4 else { return false }
        return octets[0] == 100 && (64...127).contains(octets[1])
    }
}
