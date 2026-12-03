import CryptoKit
import XCTest
@testable import FloatermRemote

final class RemoteSettingsTests: XCTestCase {
    private var schema: [String: Any] {
        ["schemaVersion": 1, "revision": 12, "groups": [
            ["id": "terminal", "title": "Terminal", "items": [
                ["key": "showPaneHeader", "type": "bool", "value": true, "writable": true],
                ["key": "scrollbackLines", "type": "int", "value": 10000, "range": [0, 1000000], "writable": true],
                ["key": "fontFamily", "type": "string", "value": "Menlo", "writable": true],
                ["key": "fontSize", "type": "enum", "value": "default", "options": ["default", "18"], "writable": true],
                ["key": "accountsSignedIn", "type": "int", "value": 3, "writable": false],
                ["key": "future", "type": "future-type", "value": ["ignored": true], "writable": true],
            ]],
        ]]
    }

    func testSchemaDecodesEveryTypeAndIgnoresUnknownType() throws {
        let bytes = try JSONSerialization.data(withJSONObject: schema)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let settings = try XCTUnwrap(RemoteSettings(object))
        XCTAssertEqual(settings.revision, 12)
        let items = try XCTUnwrap(settings.groups.first?.items)
        XCTAssertEqual(items.count, 5)
        XCTAssertEqual(items.map(\.value), [.bool(true), .int(10000), .string("Menlo"), .string("default"), .int(3)])
        XCTAssertEqual(items[1].range, 0...1000000)
        XCTAssertEqual(items[3].options, ["default", "18"])
        XCTAssertFalse(items[4].writable)
        XCTAssertFalse(items.contains { $0.key == "future" })
    }

    func testStrictValueTypesAndMalformedSchemaAreRefused() {
        for (type, value) in [("int", true as Any), ("bool", 1 as Any), ("int", 1.5 as Any), ("string", 3 as Any)] {
            XCTAssertNil(RemoteSetting(["key": "x", "type": type, "value": value, "writable": true]))
        }
        XCTAssertNil(RemoteSetting(["key": "x", "type": "enum", "value": "bad", "options": ["ask"], "writable": true]))
        XCTAssertNil(RemoteSetting(["key": "x", "type": "int", "value": 8, "range": [0, 4], "writable": true]))
        for (field, value) in [("schemaVersion", 2 as Any), ("revision", true as Any), ("revision", -1 as Any), ("groups", "bad" as Any)] {
            var bad = schema
            bad[field] = value
            XCTAssertNil(RemoteSettings(bad))
        }
    }

    private func client(status: Int, body: [String: Any], sent: @escaping (RemoteCommandTests.SentRequest, RemoteClient.Session) throws -> Void = { _, _ in }) -> RemoteClient {
        let keys = RemoteKeyStore.Keys(sign: SoftwareSigner(key: P256.Signing.PrivateKey()), bio: SoftwareSigner(key: P256.Signing.PrivateKey()),
                                       kx: Curve25519.KeyAgreement.PrivateKey())
        let mac = PairedMac(host: "mac.example-tailnet.ts.net", port: 47822, name: "Example", device: keys.device, macKx: "", expiresAt: "")
        let client = RemoteClient(mac: mac, keys: keys)
        let session = RemoteClient.Session(id: "00112233445566778899aabbccddeeff",
                                          keys: .init(c2m: SymmetricKey(size: .bits256), m2c: SymmetricKey(size: .bits256), confirm: Data()))
        client.session = session
        client.transport = { _, _, bytes in
            let request = try XCTUnwrap(RemoteCommandTests.parse(bytes))
            try sent(request, session)
            let seq = try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))
            let sealed = try XCTUnwrap(RemoteProtocol.seal(try JSONSerialization.data(withJSONObject: body), key: session.keys.m2c,
                                                         direction: .m2c, channel: .http, session: session.id, seq: seq))
            return RemoteHTTPResponse(status: status, headers: ["content-type": "application/octet-stream", "x-ft-seq": String(seq)], body: sealed)
        }
        return client
    }

    func testPatchSendsOneBiometricBatchAndIfMatch() async throws {
        var count = 0
        let client = client(status: 200, body: ["revision": 13]) { request, session in
            count += 1
            XCTAssertEqual(request.line, "PATCH /v1/settings HTTP/1.1")
            XCTAssertEqual(request.headers["if-match"], "12")
            XCTAssertEqual(request.headers["x-ft-key"], "b")
            let seq = try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))
            let plain = try XCTUnwrap(RemoteProtocol.open(request.body, key: session.keys.c2m, direction: .c2m, channel: .http, session: session.id, seq: seq))
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: plain) as? [String: Any])
            XCTAssertEqual(Set(object.keys), ["ifMatch", "changes"])
            XCTAssertEqual(object["ifMatch"] as? Int, 12)
            let changes = try XCTUnwrap(object["changes"] as? [String: Any])
            XCTAssertEqual(changes["showPaneHeader"] as? Bool, false)
            XCTAssertEqual(changes["scrollbackLines"] as? Int, 20000)
        }
        let revision = try await client.patchSettings(revision: 12, changes: ["showPaneHeader": .bool(false), "scrollbackLines": .int(20000)])
        XCTAssertEqual(revision, 13)
        XCTAssertEqual(count, 1)
    }

    @MainActor func testConflictPreservesLatestForUIAndDoesNotRetry() async throws {
        var count = 0
        let latest = try XCTUnwrap(RemoteSettings(schema))
        let client = client(status: 409, body: ["error": ["code": "conflict", "message": "changed meanwhile"], "latest": schema]) { _, _ in count += 1 }
        do {
            _ = try await client.patchSettings(revision: 11, changes: ["scrollbackLines": .int(20000)])
            XCTFail("expected conflict")
        } catch RemoteClientError.settingsConflict(let received) {
            XCTAssertEqual(received, latest)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: "RemoteSettingsTests.\(UUID().uuidString)"))
            defaults.set(true, forKey: "FakeData")
            let model = AppModel(arguments: defaults)
            model.settingsConflicted(received)
            XCTAssertEqual(model.settings, latest)
            XCTAssertEqual(model.settingsProblem, "맥에서 바뀌었어, 다시 확인해 줘")
        }
        XCTAssertEqual(count, 1)
    }

    @MainActor func testFakeSettingsLoadAndApplyWithoutMacOrKeys() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "RemoteSettingsTests.\(UUID().uuidString)"))
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults)
        await model.loadSettings()
        XCTAssertEqual(model.settings, FakeData.settings)
        let old = try XCTUnwrap(model.settings?.revision)
        let result = await model.saveSettings(revision: old, changes: ["showPaneHeader": .bool(false)])
        XCTAssertNil(result)
        XCTAssertEqual(model.settings?.revision, old + 1)
        XCTAssertEqual(model.settings?.groups.first?.items.first { $0.key == "showPaneHeader" }?.value, .bool(false))
        await model.loadSettings()
        XCTAssertEqual(model.settings?.revision, old + 1)
        let stale = await model.saveSettings(revision: old, changes: ["showPaneHeader": .bool(true)])
        XCTAssertEqual(stale, RemoteSettings.conflictMessage)
    }
}
