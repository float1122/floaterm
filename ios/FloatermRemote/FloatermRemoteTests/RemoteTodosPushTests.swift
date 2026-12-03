import CryptoKit
import XCTest
@testable import FloatermRemote

final class RemoteTodosPushTests: XCTestCase {
    private var row: [String: Any] {
        ["id": "example-todo", "title": "Example task", "holder": "controller", "owner": "controller", "status": "open",
         "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-01T00:00:00Z", "note": NSNull(), "source": "app"]
    }

    func testTodosDecodeAndAddShape() throws {
        let todo = try XCTUnwrap(RemoteTodo(row))
        XCTAssertEqual(todo.holder, "controller")
        XCTAssertNil(todo.note)
        for (field, value) in [("status", "unknown"), ("updatedAt", "not-a-date")] {
            var invalid = row
            invalid[field] = value
            XCTAssertNil(RemoteTodo(invalid))
        }
        let add = RemoteTodoAdd(title: "Example task", holder: "controller", note: "Example note")
        XCTAssertEqual(Set(add.body.keys), ["title", "holder", "note", "clientID"])
        XCTAssertNotNil(UUID(uuidString: add.clientID))
        XCTAssertEqual(add.body["note"] as? String, "Example note")
    }

    private func client(response: [String: Any], status: Int = 200,
                        inspect: @escaping (RemoteCommandTests.SentRequest, [String: Any]) throws -> Void) -> RemoteClient {
        let keys = RemoteKeyStore.Keys(sign: SoftwareSigner(key: P256.Signing.PrivateKey()), bio: SoftwareSigner(key: P256.Signing.PrivateKey()),
                                       kx: Curve25519.KeyAgreement.PrivateKey())
        let mac = PairedMac(host: "mac.example-tailnet.ts.net", port: 47822, name: "Example", device: keys.device, macKx: "", expiresAt: "")
        let client = RemoteClient(mac: mac, keys: keys)
        let session = RemoteClient.Session(id: "00112233445566778899aabbccddeeff",
                                          keys: .init(c2m: SymmetricKey(size: .bits256), m2c: SymmetricKey(size: .bits256), confirm: Data()))
        client.session = session
        client.transport = { _, _, bytes in
            let request = try XCTUnwrap(RemoteCommandTests.parse(bytes))
            let seq = try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))
            let body: [String: Any]
            if request.body.isEmpty { body = [:] }
            else {
                let opened = try XCTUnwrap(RemoteProtocol.open(request.body, key: session.keys.c2m, direction: .c2m, channel: .http,
                                                              session: session.id, seq: seq))
                body = try XCTUnwrap(try JSONSerialization.jsonObject(with: opened) as? [String: Any])
            }
            try inspect(request, body)
            let sealed = try XCTUnwrap(RemoteProtocol.seal(try JSONSerialization.data(withJSONObject: response), key: session.keys.m2c,
                                                         direction: .m2c, channel: .http, session: session.id, seq: seq))
            return RemoteHTTPResponse(status: status, headers: ["content-type": "application/octet-stream", "x-ft-seq": String(seq)], body: sealed)
        }
        return client
    }

    func testTodoAndPushWritesUseBiometricKey() async throws {
        let draft = RemoteTodoAdd(title: "Example task", holder: "controller", note: "Example note")
        let addClient = client(response: ["todo": row]) { request, body in
            XCTAssertEqual(request.line, "POST /v1/todos HTTP/1.1")
            XCTAssertEqual(request.headers["x-ft-key"], "b")
            XCTAssertEqual(body["clientID"] as? String, draft.clientID)
            XCTAssertEqual(body["holder"] as? String, "controller")
        }
        _ = try await addClient.addTodo(draft)
        let registration = RemotePushRegistration(token: RemotePushRegistration.hex(Data(repeating: 0xab, count: 32)), environment: "sandbox", preview: false)
        let pushClient = client(response: [:]) { request, body in
            XCTAssertEqual(request.line, "POST /v1/push/register HTTP/1.1")
            XCTAssertEqual(request.headers["x-ft-key"], "b")
            XCTAssertEqual(Set(body.keys), ["token", "env", "preview"])
            XCTAssertEqual(body["preview"] as? Bool, false)
        }
        try await pushClient.registerPush(registration)
    }

    func testTokenHexAndRegisterOnlyOnChange() {
        XCTAssertEqual(RemotePushRegistration.hex(Data([0, 1, 15, 16, 255])), "00010f10ff")
        let mac = PairedMac(host: "mac.example-tailnet.ts.net", port: 47822, name: "Example", device: "example-device", macKx: "example", expiresAt: "")
        let first = RemotePushRegistration(token: "example-token", environment: "sandbox", preview: false)
        var book = RemotePushBook()
        XCTAssertTrue(book.needsRegistration(first, mac: mac))
        book.accepted(first, mac: mac)
        XCTAssertFalse(book.needsRegistration(first, mac: mac))
        XCTAssertTrue(book.needsRegistration(.init(token: "changed-token", environment: "sandbox", preview: false), mac: mac))
        XCTAssertTrue(book.needsRegistration(.init(token: "example-token", environment: "sandbox", preview: true), mac: mac))
        let restart = RemotePushBook(registered: book.registered)
        XCTAssertFalse(restart.needsRegistration(first, mac: mac))
    }

    func testNotificationPayloadRouting() throws {
        for (kind, destination) in [("chat", "chat"), ("ask", "ask"), ("decision", "decision"), ("pane", "screens")] {
            let route = try XCTUnwrap(RemoteNotificationRoute(["kind": kind, "id": "example-1", "level": "urgent"]))
            XCTAssertEqual(route.destination.rawValue, destination)
            XCTAssertEqual(route.id, "example-1")
        }
        XCTAssertNil(RemoteNotificationRoute(["kind": "unknown", "id": "example-1", "level": "normal"]))
        XCTAssertNil(RemoteNotificationRoute(["kind": "chat", "id": "../../other", "level": "normal"]))
    }

    private var deviceRow: [String: Any] {
        ["id": "0123456789abcdef", "name": "Example phone", "pairedAt": "2026-01-01T00:00:00Z",
         "expiresAt": "2027-03-01T00:00:00Z", "lastSeen": NSNull(), "self": true]
    }

    func testDeviceDecodeAndReadUsesEverydayKey() async throws {
        let own = try XCTUnwrap(RemoteDevice(deviceRow))
        XCTAssertTrue(own.isSelf)
        XCTAssertNil(own.lastSeen)
        var other = deviceRow
        other["id"] = "fedcba9876543210"
        other["self"] = false
        other["lastSeen"] = "2026-12-04T00:00:00Z"
        XCTAssertFalse(try XCTUnwrap(RemoteDevice(other)).isSelf)
        XCTAssertEqual(RemoteDevice(other)?.lastSeen, "2026-12-04T00:00:00Z")
        let reader = client(response: ["devices": [deviceRow, other]]) { request, body in
            XCTAssertEqual(request.line, "GET /v1/devices HTTP/1.1")
            XCTAssertEqual(request.headers["x-ft-key"], "n")
            XCTAssertTrue(body.isEmpty)
        }
        let devices = try await reader.devices()
        XCTAssertEqual(devices.map(\.id), [own.id, "fedcba9876543210"])
        for (field, value) in [("id", "not-an-id"), ("pairedAt", "not-a-date"), ("expiresAt", "not-a-date"),
                               ("lastSeen", "not-a-date"), ("self", "true")] {
            var invalid = deviceRow
            invalid[field] = value
            XCTAssertNil(RemoteDevice(invalid), field)
        }
        var invalid = deviceRow
        invalid["self"] = 1
        XCTAssertNil(RemoteDevice(invalid))
        invalid = deviceRow
        invalid["lastSeen"] = nil
        XCTAssertNil(RemoteDevice(invalid))
    }

    func testDeviceListRefusesMalformedRowsAndDuplicateIDs() async throws {
        var invalid = deviceRow
        invalid["id"] = "bad"
        for rows in [[invalid], [deviceRow, deviceRow]] {
            let reader = client(response: ["devices": rows]) { _, _ in }
            do {
                _ = try await reader.devices()
                XCTFail("Malformed device list accepted")
            } catch RemoteClientError.malformed { }
        }
    }

    #if DEBUG
    /// A memory-only stand-in for local pairing/key storage; tests never touch the Keychain.
    private final class MemoryPairingStore {
        var hasKeys = true
        var forgetCount = 0
        func forget() { hasKeys = false; forgetCount += 1 }
    }

    @MainActor
    func testSelfUnpairUsesBiometricKeyAndClearsInjectedKeyStore() async throws {
        let store = MemoryPairingStore()
        let writer = client(response: [:]) { request, _ in
            XCTAssertEqual(request.line, "DELETE /v1/devices/0123456789abcdef HTTP/1.1")
            XCTAssertEqual(request.headers["x-ft-key"], "b")
            XCTAssertTrue(store.hasKeys, "Local keys must survive until authenticated success")
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "unpair-tests-\(UUID().uuidString)"))
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults, client: writer)
        model.forgetStored = { store.forget() }
        XCTAssertFalse(model.devices.isEmpty)
        await model.unpairMac()
        XCTAssertFalse(store.hasKeys)
        XCTAssertEqual(store.forgetCount, 1)
        XCTAssertNil(model.mac)
        XCTAssertNil(model.client)
        XCTAssertEqual(model.link, .unpaired)
        XCTAssertTrue(model.devices.isEmpty)
    }

    @MainActor
    func testUnpairRefusalKeepsInjectedKeysAndPairing() async throws {
        let store = MemoryPairingStore()
        let writer = client(response: ["error": ["code": "forbidden"]], status: 403) { _, _ in }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "unpair-refused-tests-\(UUID().uuidString)"))
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults, client: writer)
        model.forgetStored = { store.forget() }
        await model.unpairMac()
        XCTAssertTrue(store.hasKeys)
        XCTAssertEqual(store.forgetCount, 0)
        XCTAssertNotNil(model.mac)
        XCTAssertNotNil(model.settingsProblem)
    }
    #endif
}
