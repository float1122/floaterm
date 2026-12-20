import CryptoKit
import XCTest
@testable import FloatermRemote

/// The 「대화」 tab is a room list (컨트롤러 + 알림), newest activity on top like Telegram, the owner's own send bumps
/// its room, 알림 carries its unread count, and an old Mac without `GET /v1/alerts` shows only 컨트롤러.
/// All rows here are fake.
final class RoomListTests: XCTestCase {
    private static func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private func alertRow(_ id: String, ts: String, title: String = "Example alert") -> [String: Any] {
        ["id": id, "ts": ts, "kind": "resource", "severity": "warn", "title": title, "body": "", "count": 1]
    }

    private func controller(_ id: String, ts: String, text: String = "hello") -> RemoteChatMessage {
        RemoteChatMessage(id: id, from: "controller", ts: ts, text: text)
    }

    // MARK: Sort

    func testRoomsSortByLastActivityNewestFirst() {
        let old = Date(timeIntervalSince1970: 1_000)
        let new = Date(timeIntervalSince1970: 2_000)
        let rooms = [RoomSummary(id: .controller, preview: "a", lastAt: old, unread: 0),
                     RoomSummary(id: .alerts, preview: "b", lastAt: new, unread: 0)]
        XCTAssertEqual(RoomList.sorted(rooms).map(\.id), [.alerts, .controller])
        let flipped = [RoomSummary(id: .alerts, preview: "b", lastAt: old, unread: 0),
                       RoomSummary(id: .controller, preview: "a", lastAt: new, unread: 0)]
        XCTAssertEqual(RoomList.sorted(flipped).map(\.id), [.controller, .alerts])
    }

    func testTieKeepsTheFixedOrderControllerThenAlerts() {
        let same = Date(timeIntervalSince1970: 5_000)
        let rooms = [RoomSummary(id: .alerts, preview: "", lastAt: same, unread: 3),
                     RoomSummary(id: .controller, preview: "", lastAt: same, unread: 0)]
        XCTAssertEqual(RoomList.sorted(rooms).map(\.id), [.controller, .alerts])
        // No activity at all is a tie too, and a room with no time sits below one with a time.
        let empty = [RoomSummary(id: .alerts, preview: "", lastAt: nil, unread: 0),
                     RoomSummary(id: .controller, preview: "", lastAt: nil, unread: 0)]
        XCTAssertEqual(RoomList.sorted(empty).map(\.id), [.controller, .alerts])
        let oneDated = [RoomSummary(id: .controller, preview: "", lastAt: nil, unread: 0),
                        RoomSummary(id: .alerts, preview: "", lastAt: same, unread: 0)]
        XCTAssertEqual(RoomList.sorted(oneDated).map(\.id), [.alerts, .controller])
        XCTAssertEqual(RoomID.fixedOrder, [.controller, .alerts])
        XCTAssertEqual(RoomID.controller.title, "컨트롤러")
        XCTAssertEqual(RoomID.alerts.title, "알림")
    }

    // MARK: Preview

    func testPreviewIsCappedAtEightyAndKeptToOneSafeLine() {
        let long = String(repeating: "가", count: 200)
        let preview = RoomList.preview(long)
        XCTAssertLessThanOrEqual(preview.count, RoomList.previewLimit)
        XCTAssertEqual(RoomList.previewLimit, 80)
        XCTAssertTrue(preview.hasPrefix("가가가"))
        // Lines and runs of spaces become one space; bidi overrides and control characters go.
        XCTAssertEqual(RoomList.preview("  first\n\nsecond\tthird  "), "first second third")
        XCTAssertEqual(RoomList.preview("a\u{202E}b\u{0007}c\u{2066}d"), "abcd")
        XCTAssertEqual(RoomList.preview(String(repeating: "x", count: 80)).count, 80)
    }

    func testChatPreviewUsesWhatTheChatListShows() {
        var file = RemoteChatMessage(id: "c2", from: "owner", ts: "2026-12-18T01:02:03Z", text: "")
        file.attachment = RemoteAttachment(name: "photo.jpg", type: "image/jpeg", size: 10)
        XCTAssertEqual(RoomList.chatPreview(file), "photo.jpg")
        let long = controller("c3", ts: "2026-12-18T01:02:03Z", text: String(repeating: "y", count: 500))
        XCTAssertLessThanOrEqual(RoomList.chatPreview(long).count, 80)
    }

    func testEmptyRoomShowsAPlaceholderLine() {
        XCTAssertEqual(RoomID.controller.emptyPreview, "아직 대화 없음")
        XCTAssertEqual(RoomID.alerts.emptyPreview, "알림 없음")
        let empty = RoomSummary(id: .alerts, preview: "", lastAt: nil, unread: 0)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(empty.shownPreview, "알림 없음")
        let none = RoomSummary(id: .controller, preview: "", lastAt: nil, unread: 0)
        XCTAssertEqual(none.shownPreview, "아직 대화 없음")
        let filled = RoomSummary(id: .alerts, preview: "Disk low", lastAt: nil, unread: 0)
        XCTAssertFalse(filled.isEmpty)
        XCTAssertEqual(filled.shownPreview, "Disk low")
    }

    func testDatesParseWithAndWithoutFractionalSeconds() {
        XCTAssertNotNil(RoomList.date("2026-12-18T01:02:03Z"))
        XCTAssertNotNil(RoomList.date("2026-12-18T01:02:03.250Z"))
        XCTAssertNil(RoomList.date("yesterday"))
    }

    // MARK: Screenshot launch (`-Screen`)

    func testScreenLaunchOptionPicksTheOpenRoom() {
        // No option: a normal launch shows the list.
        XCTAssertEqual(RoomID.launchPath(screen: nil), [])
        XCTAssertEqual(RoomID.launchPath(screen: ""), [])
        XCTAssertEqual(RoomID.launchPath(screen: "rooms"), [])
        XCTAssertEqual(RoomID.launchPath(screen: "alerts-room"), [.alerts])
        // Screens that used to open on the chat keep opening on it.
        XCTAssertEqual(RoomID.launchPath(screen: "chat"), [.controller])
        XCTAssertEqual(RoomID.launchPath(screen: "request"), [.controller])
        // Other tabs leave the 「대화」 tab on its list.
        XCTAssertEqual(RoomID.launchPath(screen: "profile"), [])
        XCTAssertEqual(RoomID.launchPath(screen: "dashboard"), [])
    }

    #if DEBUG
    @MainActor
    func testModelOpensTheRoomFromTheScreenOption() throws {
        for (screen, path) in [("chat", [RoomID.controller]), ("rooms", []), ("alerts-room", [RoomID.alerts])] {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: "rooms-screen-\(UUID().uuidString)"))
            defaults.set(true, forKey: "FakeData")
            defaults.set(screen, forKey: "Screen")
            XCTAssertEqual(AppModel(arguments: defaults).roomPath, path, screen)
        }
        let plain = try XCTUnwrap(UserDefaults(suiteName: "rooms-screen-\(UUID().uuidString)"))
        plain.set(true, forKey: "FakeData")
        XCTAssertEqual(AppModel(arguments: plain).roomPath, [])
    }

    @MainActor
    private func model(client: RemoteClient? = nil) throws -> AppModel {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "rooms-tests-\(UUID().uuidString)"))
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults, client: client)
        model.alerts = []
        model.messages = []
        return model
    }

    // MARK: Model

    @MainActor
    func testModelListsControllerAndAlertsWithPreviewAndTime() throws {
        let model = try model()
        model.messages = [controller("c1", ts: "2026-12-18T01:00:00Z", text: "controller line\nsecond")]
        model.receivedAlert(try XCTUnwrap(RemoteAlert(alertRow("al-1", ts: "2026-12-18T02:00:00Z", title: "Disk low"))), cursor: "10")
        let rooms = model.rooms
        XCTAssertEqual(rooms.map(\.id), [.alerts, .controller])
        XCTAssertEqual(rooms[0].preview, "Disk low")
        XCTAssertEqual(rooms[1].preview, "controller line second")
        XCTAssertEqual(rooms[0].lastAt, RoomList.date("2026-12-18T02:00:00Z"))
        XCTAssertEqual(rooms[1].lastAt, RoomList.date("2026-12-18T01:00:00Z"))
        // A newer controller message moves 컨트롤러 back on top.
        model.received(controller("c2", ts: "2026-12-18T03:00:00Z"), cursor: nil)
        XCTAssertEqual(model.rooms.map(\.id), [.controller, .alerts])
    }

    @MainActor
    func testOwnSendBumpsTheControllerRoomToTheTop() throws {
        let model = try model()
        model.messages = [controller("c1", ts: "2026-01-01T00:00:00Z")]
        let recent = Self.stamp(Date().addingTimeInterval(-60))
        model.receivedAlert(try XCTUnwrap(RemoteAlert(alertRow("al-1", ts: recent))), cursor: "10")
        XCTAssertEqual(model.rooms.map(\.id), [.alerts, .controller])
        XCTAssertTrue(model.send("내가 보낸 답장"))
        let rooms = model.rooms
        XCTAssertEqual(rooms.map(\.id), [.controller, .alerts])
        XCTAssertEqual(rooms[0].preview, "내가 보낸 답장")
    }

    @MainActor
    func testUnreadComesFromTheAlertsCounter() throws {
        let model = try model()
        model.messages = [controller("c1", ts: "2026-12-18T01:00:00Z"), controller("c2", ts: "2026-12-18T01:01:00Z")]
        for id in ["al-1", "al-2", "al-3"] {
            model.receivedAlert(try XCTUnwrap(RemoteAlert(alertRow(id, ts: "2026-12-18T00:00:00Z"))), cursor: nil)
        }
        model.alertsReadUpTo = "al-1"
        let rooms = Dictionary(uniqueKeysWithValues: model.rooms.map { ($0.id, $0) })
        XCTAssertEqual(rooms[.alerts]?.unread, 2)
        XCTAssertEqual(rooms[.alerts]?.unread, model.unreadAlerts)
        // The chat keeps no read marker here, so its row shows no count.
        XCTAssertEqual(rooms[.controller]?.unread, 0)
    }

    @MainActor
    func testChatPushStillOpensTheControllerRoom() throws {
        let model = try model()
        model.selectedTab = AppTab.dashboard.rawValue
        model.roomPath = [.alerts]
        model.routeNotification(RemoteNotificationRoute(destination: .chat, id: "c1"))
        XCTAssertEqual(model.selectedTab, AppTab.chat.rawValue)
        XCTAssertEqual(model.roomPath, [.controller])
        XCTAssertEqual(model.chatMode, .talk)
        XCTAssertEqual(model.notificationRoute?.id, "c1")
        // Ask and decision cards live in the same chat.
        model.roomPath = []
        model.routeNotification(RemoteNotificationRoute(destination: .decision, id: "d1"))
        XCTAssertEqual(model.roomPath, [.controller])
        // An alert push keeps opening the bottom 「알림」 tab.
        model.roomPath = []
        model.routeNotification(RemoteNotificationRoute(destination: .alerts, id: "al-1"))
        XCTAssertEqual(model.selectedTab, AppTab.alerts.rawValue)
        XCTAssertEqual(model.roomPath, [])
    }

    @MainActor
    func testOldMacWithoutAlertsRouteShowsOnlyTheController() async throws {
        let model = try model(client: alertsClient(status: 404, response: ["error": "not_found"]))
        model.messages = [controller("c1", ts: "2026-12-18T01:00:00Z")]
        XCTAssertEqual(model.rooms.map(\.id), [.controller, .alerts])
        await model.loadAlerts()
        XCTAssertTrue(model.alertsUnsupported)
        XCTAssertEqual(model.rooms.map(\.id), [.controller])
    }

    @MainActor
    func testOtherAlertErrorsKeepTheAlertsRoom() async throws {
        let model = try model(client: alertsClient(status: 500, response: ["error": "internal"]))
        await model.loadAlerts()
        XCTAssertFalse(model.alertsUnsupported)
        XCTAssertEqual(model.rooms.map(\.id), [.controller, .alerts])
    }

    @MainActor
    func testAlertsRoomComesBackWhenTheMacAnswers() async throws {
        let model = try model(client: alertsClient(status: 200, response: ["alerts": [], "cursor": "0"]))
        model.alertsUnsupported = true
        await model.loadAlerts()
        XCTAssertFalse(model.alertsUnsupported)
        XCTAssertTrue(model.rooms.contains { $0.id == .alerts })
    }

    private func alertsClient(status: Int, response: [String: Any]) -> RemoteClient {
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
            let sealed = try XCTUnwrap(RemoteProtocol.seal(try JSONSerialization.data(withJSONObject: response), key: session.keys.m2c,
                                                         direction: .m2c, channel: .http, session: session.id, seq: seq))
            return RemoteHTTPResponse(status: status, headers: ["content-type": "application/octet-stream", "x-ft-seq": String(seq)], body: sealed)
        }
        return client
    }
    #endif
}
