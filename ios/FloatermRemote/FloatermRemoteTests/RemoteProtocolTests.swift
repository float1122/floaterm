import CryptoKit
import XCTest
import SwiftUI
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

/// Answers to signed requests (§6) and the HTTP framing limits.
final class RemoteResponseTests: XCTestCase {
    let session = RemoteClient.Session(id: "00112233445566778899aabbccddeeff",
                                       keys: RemoteProtocol.SessionKeys(c2m: SymmetricKey(size: .bits256), m2c: SymmetricKey(size: .bits256),
                                                                        confirm: Data()))

    func sealedResponse(status: Int = 200, seq: UInt64, headerSeq: String? = nil, json: String = #"{"ok":true}"#) -> RemoteHTTPResponse {
        let sealed = RemoteProtocol.seal(Data(json.utf8), key: session.keys.m2c, direction: .m2c, channel: .http, session: session.id, seq: seq)!
        return RemoteHTTPResponse(status: status, headers: ["content-type": "application/octet-stream", "x-ft-seq": headerSeq ?? String(seq)],
                                  body: sealed)
    }

    func testSealedAnswerOpens() throws {
        let object = try RemoteClient.openResponse(sealedResponse(seq: 5), session: session, seq: 5)
        XCTAssertEqual(object["ok"] as? Bool, true)
    }

    func testPlainSuccessIsRejected() {
        for type in ["application/json", "text/plain", ""] {
            let response = RemoteHTTPResponse(status: 200, headers: ["content-type": type, "x-ft-seq": "5"], body: Data(#"{"panes":[]}"#.utf8))
            XCTAssertThrowsError(try RemoteClient.openResponse(response, session: session, seq: 5)) {
                XCTAssertEqual($0 as? RemoteClientError, .wrongMac)
            }
        }
    }

    func testWrongSeqIsRejected() {
        // Header says another seq.
        XCTAssertThrowsError(try RemoteClient.openResponse(sealedResponse(seq: 5, headerSeq: "6"), session: session, seq: 5)) {
            XCTAssertEqual($0 as? RemoteClientError, .wrongMac)
        }
        // Sealed under another seq (replayed answer) with a matching header.
        XCTAssertThrowsError(try RemoteClient.openResponse(sealedResponse(seq: 4, headerSeq: "5"), session: session, seq: 5)) {
            XCTAssertEqual($0 as? RemoteClientError, .wrongMac)
        }
        // Sealed with some other key.
        let other = RemoteProtocol.seal(Data("{}".utf8), key: SymmetricKey(size: .bits256), direction: .m2c, channel: .http, session: session.id, seq: 5)!
        let forged = RemoteHTTPResponse(status: 200, headers: ["content-type": "application/octet-stream", "x-ft-seq": "5"], body: other)
        XCTAssertThrowsError(try RemoteClient.openResponse(forged, session: session, seq: 5))
    }

    func testPlainErrorIsReadAsAnError() {
        let response = RemoteHTTPResponse(status: 401, headers: ["content-type": "application/json"],
                                          body: Data(#"{"error":{"code":"session_expired"}}"#.utf8))
        XCTAssertThrowsError(try RemoteClient.openResponse(response, session: session, seq: 5)) {
            XCTAssertEqual($0 as? RemoteClientError, .server(status: 401, code: "session_expired"))
        }
        // A sealed error opens and reports its code.
        XCTAssertThrowsError(try RemoteClient.openResponse(sealedResponse(status: 404, seq: 5, json: #"{"error":{"code":"not_found"}}"#),
                                                           session: session, seq: 5)) {
            XCTAssertEqual($0 as? RemoteClientError, .server(status: 404, code: "not_found"))
        }
    }

    func testBadContentLengthIsRejected() {
        func response(_ length: String, body: String = "{}") -> Data {
            Data("HTTP/1.1 200 OK\r\nContent-Length: \(length)\r\n\r\n\(body)".utf8)
        }
        XCTAssertNotNil(RemoteHTTPResponse.parse(response("2")))
        for bad in ["-1", "-0", "abc", "2x", "+2", " ", "0x2", "99999999999999999999", String(RemoteHTTPResponse.maxBody + 1)] {
            XCTAssertNil(RemoteHTTPResponse.parse(response(bad)), bad)
        }
        // No Content-Length and a body over the limit.
        let big = Data("HTTP/1.1 200 OK\r\n\r\n".utf8) + Data(repeating: 0x61, count: RemoteHTTPResponse.maxBody + 1)
        XCTAssertNil(RemoteHTTPResponse.parse(big))
    }
}

/// An unauthenticated "unknown device" answer must not delete the pairing.
@MainActor
final class AppModelRepairTests: XCTestCase {
    func model() -> (AppModel, () -> Int) {
        let defaults = UserDefaults(suiteName: "repair-tests-\(UUID().uuidString)")!
        let model = AppModel(arguments: defaults)
        var forgotten = 0
        model.forgetStored = { forgotten += 1 }
        model.mac = PairedMac(host: "mac.example-tailnet.ts.net", port: 47822, name: "Work Mac", device: "0123456789abcdef", macKx: "",
                              expiresAt: "2027-03-01T00:00:00Z")
        return (model, { forgotten })
    }

    func testDeviceErrorsKeepTheKeysUntilTheUserConfirms() {
        for (status, code) in [(401, "unknown_device"), (410, "device_expired")] {
            let (model, forgotten) = model()
            model.connectFailed(RemoteClientError.server(status: status, code: code))
            XCTAssertEqual(forgotten(), 0, code)
            XCTAssertNotNil(model.mac, code)
            XCTAssertTrue(model.isNeedsRepair, code)
            // Going to the background does not hide the repair state either.
            model.disconnect()
            XCTAssertTrue(model.isNeedsRepair, code)
            // Only the user's confirmation deletes.
            model.forgetMac()
            XCTAssertEqual(forgotten(), 1, code)
            XCTAssertNil(model.mac, code)
            XCTAssertEqual(model.link, .unpaired)
        }
    }

    func testOtherErrorsAreJustUnreachable() {
        let (model, forgotten) = model()
        model.connectFailed(RemoteTransportError.unreachable)
        XCTAssertEqual(forgotten(), 0)
        XCTAssertEqual(model.link, .unreachable(AppModel.describe(RemoteTransportError.unreachable)))
    }
}

/// Stage 7: injected storage contains made-up bytes only; these tests never open device keys.
final class RemotePairingKeySwapTests: XCTestCase {
    private final class MemoryStore {
        var values: [String: Data] = [:]
        var failingAccount: String?
        var storage: RemoteKeyStore.Storage {
            .init(read: { self.values[$0] }, write: { account, data in
                if account == self.failingAccount { throw RemoteKeyError.keychain(-1) }
                self.values[account] = data
            })
        }
        func stage(_ prefix: String) {
            for name in ["sign", "bio", "kx"] { values[prefix + name] = Data((prefix + name).utf8) }
        }
    }

    private let old = "pending-00000000-0000-0000-0000-000000000001."
    private let fresh = "pending-00000000-0000-0000-0000-000000000002."
    private var mac: PairedMac {
        PairedMac(host: "mac.example-tailnet.ts.net", port: 47822, name: "Example", device: "fake-device", macKx: "fake-public", expiresAt: "")
    }

    func testStagingAndFailedPairingPreserveActiveKeys() throws {
        let store = MemoryStore()
        store.stage(old)
        try RemoteKeyStore.activate(prefix: old, mac: mac, storage: store.storage)
        let before = store.values
        store.stage(fresh)
        XCTAssertEqual(try RemoteKeyStore.activePrefix(storage: store.storage), old)
        for account in ["paired-mac", "active-key-set"] {
            store.failingAccount = account == "paired-mac" ? fresh + account : account
            XCTAssertThrowsError(try RemoteKeyStore.activate(prefix: fresh, mac: mac, storage: store.storage))
            XCTAssertEqual(try RemoteKeyStore.activePrefix(storage: store.storage), old)
            for name in ["sign", "bio", "kx", "paired-mac"] { XCTAssertEqual(store.values[old + name], before[old + name]) }
        }
    }

    func testPairedCommitPublishesAllKeysAndMacTogether() throws {
        let store = MemoryStore()
        store.values["sign"] = Data("legacy-sign".utf8)
        XCTAssertEqual(try RemoteKeyStore.activePrefix(storage: store.storage), "")
        store.stage(fresh)
        try RemoteKeyStore.activate(prefix: fresh, mac: mac, storage: store.storage)
        XCTAssertEqual(try RemoteKeyStore.activePrefix(storage: store.storage), fresh)
        let data = try XCTUnwrap(store.values[fresh + "paired-mac"])
        XCTAssertEqual(try JSONDecoder().decode(PairedMac.self, from: data), mac)
        XCTAssertEqual(store.values["sign"], Data("legacy-sign".utf8))
        XCTAssertNotNil(store.values[fresh + "sign"])
        XCTAssertNotNil(store.values[fresh + "bio"])
        XCTAssertNotNil(store.values[fresh + "kx"])
    }

    func testIncompletePendingKeysCannotReplaceLegacyKeys() {
        let store = MemoryStore()
        store.values["sign"] = Data("legacy-sign".utf8)
        XCTAssertThrowsError(try RemoteKeyStore.activate(prefix: fresh, mac: mac, storage: store.storage))
        XCTAssertNil(store.values["active-key-set"])
    }

    @MainActor func testPrivacyCoverIncludesInactiveAndBackground() {
        XCTAssertFalse(PrivacyCover.shouldCover(.active))
        XCTAssertTrue(PrivacyCover.shouldCover(.inactive))
        XCTAssertTrue(PrivacyCover.shouldCover(.background))
    }

    @MainActor func testConnectionFailurePublishesOnlyNumericCode() {
        let error = NSError(domain: "fake-private-host.invalid", code: -1009, userInfo: [NSLocalizedDescriptionKey: "fake-private-detail"])
        XCTAssertEqual(AppModel.connectionFailureCode(error), -1009)
    }

    // Compile-time release floor: AppModel's #else unconditionally assigns fakeData = false.
    // Neither -fake nor UserDefaults FakeData is read in that branch.
}
