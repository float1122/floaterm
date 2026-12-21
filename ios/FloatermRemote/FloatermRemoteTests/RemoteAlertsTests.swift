import CryptoKit
import XCTest
@testable import FloatermRemote

/// 「알림」 tab: automated owner alerts come from GET /v1/alerts and the `alerts` WebSocket topic, live in their own
/// list (never the chat), show an unread count and 「모두 읽음」 sends POST /v1/alerts/ack. A push with kind
/// `alert` opens the tab. All rows here are fake.
final class RemoteAlertsTests: XCTestCase {
    private var row: [String: Any] {
        ["id": "al-0001", "ts": "2026-12-18T01:02:03Z", "kind": "resource", "severity": "critical",
         "title": "Internal disk 8.5 GB free", "body": "critical line 10 GB", "dedupKey": "disk-internal",
         "source": "example-watch", "count": 1]
    }

    private func row(_ id: String, severity: String = "warn", title: String = "Example alert") -> [String: Any] {
        var object = row
        object["id"] = id
        object["severity"] = severity
        object["title"] = title
        return object
    }

    // MARK: Decoding

    func testAlertRowDecodes() throws {
        let alert = try XCTUnwrap(RemoteAlert(row))
        XCTAssertEqual(alert.id, "al-0001")
        XCTAssertEqual(alert.ts, "2026-12-18T01:02:03Z")
        XCTAssertEqual(alert.kind, "resource")
        XCTAssertEqual(alert.severity, .critical)
        XCTAssertEqual(alert.title, "Internal disk 8.5 GB free")
        XCTAssertEqual(alert.body, "critical line 10 GB")
        XCTAssertEqual(alert.count, 1)
        XCTAssertEqual(RemoteAlert.Severity(rawValue: "warn"), .warn)
        XCTAssertEqual(RemoteAlert.Severity(rawValue: "info"), .info)
    }

    func testUnknownFieldsAreToleratedAndOptionalFieldsMayBeMissing() throws {
        var extra = row
        extra["futureField"] = ["nested": true]
        extra["another"] = 42
        XCTAssertNotNil(RemoteAlert(extra))
        var minimal = row
        minimal["dedupKey"] = nil
        minimal["source"] = nil
        XCTAssertNotNil(RemoteAlert(minimal))
        var noBody = row
        noBody["body"] = nil
        XCTAssertEqual(RemoteAlert(noBody)?.body, "")
    }

    func testBadRowsAreRefused() {
        let bad: [(String, Any?)] = [("id", nil), ("id", ""), ("id", 7), ("severity", "fatal"), ("severity", nil),
                                     ("title", nil), ("title", 3), ("count", "many"), ("ts", nil), ("kind", nil)]
        for (field, value) in bad {
            var invalid = row
            invalid[field] = value
            XCTAssertNil(RemoteAlert(invalid), "\(field)=\(String(describing: value))")
        }
    }

    // MARK: Client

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

    func testListDropsBadRowsAndKeepsTheCursor() async throws {
        let reader = client(response: ["alerts": [row("al-0001"), ["id": "broken"], "not an object", row("al-0002", severity: "info")],
                                       "cursor": "512"]) { request, body in
            XCTAssertTrue(request.line.hasPrefix("GET /v1/alerts"), request.line)
            XCTAssertFalse(request.line.hasPrefix("GET /v1/alerts/"), request.line)
            XCTAssertEqual(request.headers["x-ft-key"], "n")
            XCTAssertTrue(body.isEmpty)
        }
        let page = try await reader.alerts()
        XCTAssertEqual(page.alerts.map(\.id), ["al-0001", "al-0002"])
        XCTAssertEqual(page.cursor, "512")
    }

    func testListAsksForAtMostTwoHundred() async throws {
        let reader = client(response: ["alerts": [], "cursor": "0"]) { request, _ in
            XCTAssertTrue(request.line.contains("limit=200"), request.line)
            XCTAssertTrue(request.line.contains("cursor=64"), request.line)
        }
        _ = try await reader.alerts(cursor: "64")
    }

    func testAckPostsTheReadMarkerWithTheEverydayKey() async throws {
        let writer = client(response: [:]) { request, body in
            XCTAssertEqual(request.line, "POST /v1/alerts/ack HTTP/1.1")
            XCTAssertEqual(request.headers["x-ft-key"], "n")
            XCTAssertEqual(Set(body.keys), ["upTo"])
            XCTAssertEqual(body["upTo"] as? String, "al-0002")
        }
        try await writer.ackAlerts(upTo: "al-0002")
    }

    // MARK: Tab

    func testAlertsTabSitsRightAfterChat() {
        XCTAssertEqual(AppTab.alerts.rawValue, 4)
        XCTAssertEqual(AppTab.order, [.chat, .alerts, .dashboard, .metaverse, .settings])
        XCTAssertEqual(AppTab.alerts.title, "알림")
        // Existing numbers stay (「설정 열기」 and -Screen use them).
        XCTAssertEqual(AppTab.chat.rawValue, 0)
        XCTAssertEqual(AppTab.dashboard.rawValue, 1)
        XCTAssertEqual(AppTab.settings.rawValue, 2)
        XCTAssertEqual(AppTab.metaverse.rawValue, 3)
    }

    // MARK: Push route

    func testAlertPushRoutesToTheAlertsDestination() throws {
        for level in ["urgent", "normal"] {
            let route = try XCTUnwrap(RemoteNotificationRoute(["kind": "alert", "id": "al-0001", "level": level]))
            XCTAssertEqual(route.destination, .alerts)
            XCTAssertEqual(route.id, "al-0001")
        }
        XCTAssertNil(RemoteNotificationRoute(["kind": "alert", "id": "../../other", "level": "urgent"]))
        // Existing kinds keep their destinations.
        XCTAssertEqual(RemoteNotificationRoute(["kind": "chat", "id": "a1", "level": "normal"])?.destination, .chat)
    }

    #if DEBUG
    @MainActor
    private func model(client: RemoteClient? = nil) throws -> AppModel {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "alerts-tests-\(UUID().uuidString)"))
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults, client: client)
        model.alerts = []
        return model
    }

    @MainActor
    func testTappingAnAlertPushOpensTheAlertsTab() throws {
        let model = try model()
        model.selectedTab = AppTab.dashboard.rawValue
        model.routeNotification(RemoteNotificationRoute(destination: .alerts, id: "al-0001"))
        XCTAssertEqual(model.selectedTab, AppTab.alerts.rawValue)
    }

    @MainActor
    func testUnreadCountAndMarkAllReadSendsAck() async throws {
        final class Box { var acked: [String] = [] }
        let box = Box()
        let writer = client(response: [:]) { request, body in
            XCTAssertEqual(request.line, "POST /v1/alerts/ack HTTP/1.1")
            if let upTo = body["upTo"] as? String { box.acked.append(upTo) }
        }
        let model = try model(client: writer)
        XCTAssertEqual(model.unreadAlerts, 0)
        model.receivedAlert(try XCTUnwrap(RemoteAlert(row("al-0001"))), cursor: "100")
        model.receivedAlert(try XCTUnwrap(RemoteAlert(row("al-0002", severity: "critical"))), cursor: "200")
        XCTAssertEqual(model.alerts.map(\.id), ["al-0001", "al-0002"])
        XCTAssertEqual(model.unreadAlerts, 2)
        // A deduped repeat (same id, higher count) replaces its row instead of adding one.
        var repeated = row("al-0002", severity: "critical")
        repeated["count"] = 2
        model.receivedAlert(try XCTUnwrap(RemoteAlert(repeated)), cursor: "260")
        XCTAssertEqual(model.alerts.map(\.id), ["al-0001", "al-0002"])
        XCTAssertEqual(model.alerts.last?.count, 2)
        await model.markAllAlertsRead()
        XCTAssertEqual(model.unreadAlerts, 0)
        XCTAssertEqual(box.acked, ["al-0002"])
        // A new alert after that is unread again.
        model.receivedAlert(try XCTUnwrap(RemoteAlert(row("al-0003"))), cursor: "300")
        XCTAssertEqual(model.unreadAlerts, 1)
    }

    @MainActor
    func testAlertsNeverEndUpInTheChatList() throws {
        let model = try model()
        let before = model.messages
        model.receivedAlert(try XCTUnwrap(RemoteAlert(row("al-0001", title: "alert-only-marker"))), cursor: "100")
        XCTAssertEqual(model.messages, before)
        XCTAssertFalse(model.messages.contains { $0.text.contains("alert-only-marker") })
        // The row shapes do not cross: an alert row is not a chat message and a chat row is not an alert.
        XCTAssertNil(RemoteChatMessage(row("al-0001")))
        let chatRow: [String: Any] = ["id": "c12", "from": "controller", "ts": "2026-12-18T01:02:03Z", "text": "hello", "state": "sent"]
        XCTAssertNil(RemoteAlert(chatRow))
        // A chat message does not land in the alerts list either.
        if let message = RemoteChatMessage(chatRow) {
            let alertsBefore = model.alerts.map(\.id)
            model.received(message, cursor: "10")
            XCTAssertEqual(model.alerts.map(\.id), alertsBefore)
        }
    }
    #endif
}
