import CryptoKit
import XCTest
@testable import FloatermRemote

/// The phone side against the vectors the Mac tests check too (MOBILE-PROTOCOL.md §13).
final class RemoteProtocolTests: XCTestCase {
    struct Vectors {
        let input: [String: String]
        let output: [String: String]
        let request: [String: String]
        let seals: [[String: Any]]
    }

    func vectors() throws -> Vectors {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "mobile-vectors", withExtension: "json"))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return Vectors(input: try XCTUnwrap(root["inputs"] as? [String: String]), output: try XCTUnwrap(root["outputs"] as? [String: String]),
                       request: try XCTUnwrap(root["request"] as? [String: String]), seals: try XCTUnwrap(root["seals"] as? [[String: Any]]))
    }

    func testPairingDerivationsMatchTheMac() throws {
        let v = try vectors()
        let b = { (key: String) in Data(base64Encoded: v.input[key]!)! }
        let phoneKx = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: RemoteProtocol.hexData(v.input["phoneKxPriv"]!)!)
        let macKx = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: RemoteProtocol.hexData(v.input["macKxPriv"]!)!)
        let kx = phoneKx.publicKey.rawRepresentation, mkx = macKx.publicKey.rawRepresentation
        let sign = b("sign"), bio = b("bio"), phoneNonce = b("phoneNonce"), macNonce = b("macNonce")

        XCTAssertEqual(RemoteProtocol.normalizedCode(v.input["code"]!), v.input["codeNormalized"])
        let pairKey = RemoteProtocol.pairKey(code: v.input["code"]!)
        XCTAssertEqual(pairKey.withUnsafeBytes { RemoteProtocol.hex(Data($0)) }, v.output["K"])
        XCTAssertEqual(kx.base64EncodedString(), v.output["kx"])
        XCTAssertEqual(RemoteProtocol.hmac(RemoteProtocol.phoneMACMessage(sign: sign, bio: bio, kx: kx, nonce: phoneNonce), key: pairKey)
            .base64EncodedString(), v.output["phoneMAC"])
        let macMAC = Data(base64Encoded: v.output["macMAC"]!)!
        XCTAssertTrue(RemoteProtocol.validHMAC(macMAC, for: RemoteProtocol.macMACMessage(macKx: mkx, macNonce: macNonce, sign: sign, bio: bio,
                                                                                          kx: kx, phoneNonce: phoneNonce), key: pairKey))
        XCTAssertEqual(RemoteProtocol.sas(macKx: mkx, sign: sign, bio: bio, kx: kx, macNonce: macNonce, phoneNonce: phoneNonce), v.output["SAS"])
        XCTAssertEqual(RemoteProtocol.fingerprint(macKx: mkx), v.output["fp"])
        XCTAssertEqual(RemoteProtocol.deviceID(signKey: sign), v.output["device"])
    }

    func testSessionKeysAndSealsMatchTheMac() throws {
        let v = try vectors()
        let x = { (key: String) in try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: RemoteProtocol.hexData(v.input[key]!)!) }
        let phoneKx = try x("phoneKxPriv"), macKx = try x("macKxPriv"), phoneEph = try x("phoneEphPriv"), macEph = try x("macEphPriv")
        let transcript = RemoteProtocol.transcript(device: v.output["device"]!, session: v.input["session"]!, ts: v.input["ts"]!,
                                                   nonce: RemoteProtocol.hexData(v.input["nonce"]!)!,
                                                   phoneEph: phoneEph.publicKey.rawRepresentation, macEph: macEph.publicKey.rawRepresentation,
                                                   phoneKx: phoneKx.publicKey.rawRepresentation, macKx: macKx.publicKey.rawRepresentation)
        XCTAssertEqual(RemoteProtocol.hex(transcript), v.output["transcript"])
        let keys = try RemoteProtocol.phoneSessionKeys(phoneStatic: phoneKx, phoneEph: phoneEph, macKx: macKx.publicKey,
                                                       macEph: macEph.publicKey, transcript: transcript)
        XCTAssertEqual(keys.confirm.base64EncodedString(), v.output["confirm"])
        XCTAssertEqual(keys.c2m.withUnsafeBytes { RemoteProtocol.hex(Data($0)) }, v.output["kc2m"])
        XCTAssertEqual(keys.m2c.withUnsafeBytes { RemoteProtocol.hex(Data($0)) }, v.output["km2c"])

        for seal in v.seals {
            let key = seal["key"] as? String == "kc2m" ? keys.c2m : keys.m2c
            let direction = try XCTUnwrap(RemoteProtocol.Direction(rawValue: seal["dir"] as! String))
            let channel = try XCTUnwrap(RemoteProtocol.Channel(rawValue: seal["chan"] as! String))
            let seq = (seal["seq"] as! NSNumber).uint64Value
            let plain = Data((seal["plain"] as! String).utf8)
            let sealed = RemoteProtocol.seal(plain, key: key, direction: direction, channel: channel, session: v.input["session"]!, seq: seq)
            XCTAssertEqual(sealed?.base64EncodedString(), seal["sealed"] as? String)
            XCTAssertEqual(RemoteProtocol.open(sealed!, key: key, direction: direction, channel: channel, session: v.input["session"]!, seq: seq), plain)
            // Wrong seq or direction never opens.
            XCTAssertNil(RemoteProtocol.open(sealed!, key: key, direction: direction, channel: channel, session: v.input["session"]!, seq: seq + 1))
        }
    }

    func testSignedRequestMatchesTheMac() throws {
        let v = try vectors()
        let body = try XCTUnwrap(Data(base64Encoded: v.request["body"]!))
        XCTAssertEqual(RemoteProtocol.hex(RemoteProtocol.sha256(body)), v.request["bodySHA256"])
        let signing = RemoteProtocol.requestSigningBytes(device: v.output["device"]!, session: v.input["session"]!, method: v.request["method"]!,
                                                         target: v.request["target"]!, body: body, ts: v.input["ts"]!, nonce: v.input["nonce"]!,
                                                         seq: v.request["seq"]!, key: v.request["key"]!)
        XCTAssertEqual(String(decoding: signing, as: UTF8.self), v.request["signingString"])

        let pub = try XCTUnwrap(RemoteProtocol.p256Key(Data(base64Encoded: v.request["testSigningKeyPub"]!)!))
        let fixtureSig = try P256.Signing.ECDSASignature(derRepresentation: Data(base64Encoded: v.request["signature"]!)!)
        XCTAssertTrue(pub.isValidSignature(fixtureSig, for: signing))

        // The headers the app sends sign the same string, and the signature verifies with the Mac's check.
        let signer = SoftwareSigner(key: try P256.Signing.PrivateKey(rawRepresentation: RemoteProtocol.hexData(v.request["testSigningKeyPriv"]!)!))
        XCTAssertEqual(signer.publicKey, pub.x963Representation)
        var signed: Data?
        let headers = try RemoteProtocol.signedHeaders(device: v.output["device"]!, session: v.input["session"]!, method: v.request["method"]!,
                                                       target: v.request["target"]!, body: body, ts: v.input["ts"]!, nonce: v.input["nonce"]!,
                                                       seq: UInt64(v.request["seq"]!)!, keyClass: v.request["key"]!) { message in
            signed = message
            return try signer.sign(message)
        }
        XCTAssertEqual(signed, signing)
        let named = Dictionary(uniqueKeysWithValues: headers)
        XCTAssertEqual(named["X-FT-Device"], v.output["device"])
        XCTAssertEqual(named["X-FT-Seq"], v.request["seq"])
        XCTAssertEqual(named["X-FT-Key"], "b")
        let sig = try P256.Signing.ECDSASignature(derRepresentation: XCTUnwrap(Data(base64Encoded: XCTUnwrap(named["X-FT-Sig"]))))
        XCTAssertTrue(pub.isValidSignature(sig, for: signing))
    }

    func testPairingLinkParsing() throws {
        func link(_ object: [String: Any]) -> String {
            let data = try! JSONSerialization.data(withJSONObject: object)
            let b64 = data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "floaterm://pair?p=\(b64)"
        }
        let v = try vectors()
        let good: [String: Any] = ["v": 1, "host": "mac.example-tailnet.ts.net", "port": 47822, "code": v.input["code"]!,
                                   "fp": "0123456789abcdef", "name": "Work Mac"]
        let parsed = try PairingLink.parse(link(good)).get()
        XCTAssertEqual(parsed.host, "mac.example-tailnet.ts.net")
        XCTAssertEqual(parsed.code, v.input["codeNormalized"])
        var bad = good; bad["host"] = "evil.example.com"
        XCTAssertEqual(PairingLink.parse(link(bad)), .failure(.host))
        bad = good; bad["v"] = 2
        XCTAssertEqual(PairingLink.parse(link(bad)), .failure(.version))
        bad = good; bad["fp"] = "XYZ"
        XCTAssertEqual(PairingLink.parse(link(bad)), .failure(.fingerprint))
        XCTAssertEqual(PairingLink.parse("https://example.com"), .failure(.notALink))
        XCTAssertTrue(PairingLink.isAllowedHost("100.64.0.1"))
        XCTAssertTrue(PairingLink.isAllowedHost("100.127.255.255"))
        XCTAssertFalse(PairingLink.isAllowedHost("100.128.0.1"))
        XCTAssertFalse(PairingLink.isAllowedHost("192.168.0.1"))
        XCTAssertFalse(PairingLink.isAllowedHost("100.064.0.1"))
        XCTAssertFalse(PairingLink.isAllowedHost("ts.net"))
    }

    func testHTTPResponseParsingAndRequestBytes() throws {
        let raw = Data("HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}".utf8)
        let response = try XCTUnwrap(RemoteHTTPResponse.parse(raw))
        XCTAssertEqual(response.status, 401)
        XCTAssertEqual(response.body, Data("{}".utf8))
        let bytes = RemoteHTTPResponse.requestBytes(method: "GET", target: "/v1/panes", host: "mac.example-tailnet.ts.net", port: 47822,
                                                    headers: [("X-FT-Seq", "1")], body: Data(), sealed: true)
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("GET /v1/panes HTTP/1.1\r\n"))
        XCTAssertTrue(text.contains("X-FT-Seq: 1\r\n"))
        XCTAssertFalse(text.contains("Content-Type"))
    }
}
