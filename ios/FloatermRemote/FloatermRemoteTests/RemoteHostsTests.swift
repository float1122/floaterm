import CryptoKit
import XCTest
@testable import FloatermRemote

/// The chat's top bar shows the computers from GET /v1/hosts (this Mac first) on the left and a search
/// button on the right; the search field shows only after the button. All rows here are fake.
final class RemoteHostsTests: XCTestCase {
    private let answer: [String: Any] = ["hosts": [
        ["name": "Studio", "os": "macos", "self": true, "online": true],
        ["name": "mini", "os": "macos", "self": false, "online": true],
        ["name": "winbox", "os": "windows", "self": false, "online": false],
    ]]

    // MARK: Decoding

    func testRowsDecodeInOrderAndIgnoreUnknownKeys() throws {
        var rows = try XCTUnwrap(answer["hosts"] as? [[String: Any]])
        rows[1]["future"] = ["nested": 1]
        let hosts = RemoteHost.list(["hosts": rows, "other": 3])
        XCTAssertEqual(hosts.map(\.name), ["Studio", "mini", "winbox"])
        XCTAssertEqual(hosts.map(\.os), ["macos", "macos", "windows"])
        XCTAssertEqual(hosts.map(\.isSelf), [true, false, false])
        XCTAssertEqual(hosts.map(\.online), [true, true, false])
    }

    func testEntriesWithoutNameOrOsAreDropped() {
        let rows: [Any] = [
            ["name": "Studio", "os": "macos", "self": true, "online": true],
            ["os": "linux", "online": true],
            ["name": "", "os": "linux"],
            ["name": "noos"],
            ["name": 7, "os": "linux"],
            ["name": "badOS", "os": 3],
            "not an object",
            ["name": "ok", "os": "linux"],
        ]
        let hosts = RemoteHost.list(["hosts": rows])
        XCTAssertEqual(hosts.map(\.name), ["Studio", "ok"])
        // Missing flags read as false.
        XCTAssertEqual(hosts.last?.isSelf, false)
        XCTAssertEqual(hosts.last?.online, false)
    }

    func testMissingOrBadListIsEmpty() {
        XCTAssertTrue(RemoteHost.list([:]).isEmpty)
        XCTAssertTrue(RemoteHost.list(["hosts": "nope"]).isEmpty)
    }

    func testAtMostEightRows() {
        let rows = (0..<12).map { ["name": "h\($0)", "os": "linux"] as [String: Any] }
        XCTAssertEqual(RemoteHost.list(["hosts": rows]).count, 8)
    }

    // MARK: Chips

    func testChipsKeepTheOrderAndOnlyThisMacIsSelected() {
        let chips = HostChips.chips(RemoteHost.list(answer), pairedName: "Paired")
        XCTAssertEqual(chips.map(\.name), ["Studio", "mini", "winbox"])
        XCTAssertEqual(chips.map(\.selected), [true, false, false])
        XCTAssertEqual(chips.map(\.enabled), [true, false, false])
        XCTAssertEqual(chips.map(\.online), [true, true, false])
        XCTAssertEqual(Set(chips.map(\.id)).count, 3)
    }

    func testFailureOrOldMacShowsOnlyThisMacWithThePairedName() {
        for hosts in [nil, [], [RemoteHost(name: "mini", os: "macos", isSelf: false, online: true)]] as [[RemoteHost]?] {
            let chips = HostChips.chips(hosts, pairedName: "Paired")
            XCTAssertEqual(chips.map(\.name), ["Paired"])
            XCTAssertEqual(chips.first?.selected, true)
            XCTAssertEqual(chips.first?.online, true)
        }
        XCTAssertEqual(HostChips.chips(nil, pairedName: nil).map(\.name), ["Mac"])
    }

    @MainActor
    func testModelFallsBackToThisMacWhenTheRequestFails() async {
        let defaults = UserDefaults(suiteName: "hosts-test-\(UUID().uuidString)")!
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults)
        model.hosts = RemoteHost.list(answer)
        XCTAssertEqual(model.hostChips.count, 3)
        model.hostsFailed()
        XCTAssertNil(model.hosts)
        XCTAssertEqual(model.hostChips.count, 1)
        XCTAssertTrue(model.hostChips[0].selected)
        XCTAssertEqual(model.hostChips[0].name, model.mac?.name)
    }

    // MARK: Client

    func testClientAsksGetHostsWithTheEverydayKey() async throws {
        let keys = RemoteKeyStore.Keys(sign: SoftwareSigner(key: P256.Signing.PrivateKey()), bio: SoftwareSigner(key: P256.Signing.PrivateKey()),
                                       kx: Curve25519.KeyAgreement.PrivateKey())
        let mac = PairedMac(host: "mac.example-tailnet.ts.net", port: 47822, name: "Example", device: keys.device, macKx: "", expiresAt: "")
        let client = RemoteClient(mac: mac, keys: keys)
        let session = RemoteClient.Session(id: "00112233445566778899aabbccddeeff",
                                          keys: .init(c2m: SymmetricKey(size: .bits256), m2c: SymmetricKey(size: .bits256), confirm: Data()))
        client.session = session
        let response = answer
        client.transport = { _, _, bytes in
            let request = try XCTUnwrap(RemoteCommandTests.parse(bytes))
            XCTAssertEqual(request.line, "GET /v1/hosts HTTP/1.1")
            XCTAssertEqual(request.headers["x-ft-key"], "n")
            let seq = try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))
            let sealed = try XCTUnwrap(RemoteProtocol.seal(try JSONSerialization.data(withJSONObject: response), key: session.keys.m2c,
                                                         direction: .m2c, channel: .http, session: session.id, seq: seq))
            return RemoteHTTPResponse(status: 200, headers: ["content-type": "application/octet-stream", "x-ft-seq": String(seq)], body: sealed)
        }
        let hosts = try await client.hosts()
        XCTAssertEqual(hosts.map(\.name), ["Studio", "mini", "winbox"])
    }

    // MARK: Search

    func testSearchIsHiddenUntilTheButtonAndClosingClearsIt() {
        var search = ChatSearchState()
        XCTAssertFalse(search.isPresented)
        XCTAssertEqual(search.query, "")
        search.buttonTapped()
        XCTAssertTrue(search.isPresented)
        search.query = "배포"
        search.close()
        XCTAssertFalse(search.isPresented)
        XCTAssertEqual(search.query, "")
        // The button toggles: a second tap closes and clears too.
        search.buttonTapped()
        search.query = "x"
        search.buttonTapped()
        XCTAssertFalse(search.isPresented)
        XCTAssertEqual(search.query, "")
    }
}

extension RemoteHostsTests {
    func testHostChatDecoderRefusesBadRowsAndUnexpectedFields() throws {
        let row = ["id": "abc", "from": "controller", "text": "hello", "ts": "2026-12-20T00:00:00Z"]
        XCTAssertEqual(try RemoteHostChat.history(["messages": [row]]).first?.text, "hello")
        for (key, value) in [("from", "app"), ("ts", "yesterday"), ("text", String(repeating: "x", count: 4001)),
                             ("id", "../one"), ("url", "https://example.invalid")] {
            var bad = row
            bad[key] = value
            XCTAssertThrowsError(try RemoteHostChat.history(["messages": [row, bad]]))
        }
        XCTAssertThrowsError(try RemoteHostChat.history(["messages": "bad"]))
        XCTAssertThrowsError(try RemoteHostChat.history(["messages": [row, row]]))
    }

    func testHostHistoryUsesSignKeyAndSendUsesBioKey() async throws {
        let keys = RemoteKeyStore.Keys(sign: SoftwareSigner(key: P256.Signing.PrivateKey()), bio: SoftwareSigner(key: P256.Signing.PrivateKey()),
                                       kx: Curve25519.KeyAgreement.PrivateKey())
        let mac = PairedMac(host: "mac.example.invalid", port: 47822, name: "Example", device: keys.device, macKx: "", expiresAt: "")
        let client = RemoteClient(mac: mac, keys: keys)
        let session = RemoteClient.Session(id: "00112233445566778899aabbccddeeff",
                                          keys: .init(c2m: SymmetricKey(size: .bits256), m2c: SymmetricKey(size: .bits256), confirm: Data()))
        client.session = session
        client.transport = { _, _, bytes in
            let request = try XCTUnwrap(RemoteCommandTests.parse(bytes))
            let seq = try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))
            let answer: [String: Any]
            switch request.line {
            case "GET /v1/hosts/mini/chat HTTP/1.1":
                XCTAssertEqual(request.headers["x-ft-key"], "n")
                answer = ["messages": []]
            case "POST /v1/hosts/mini/messages HTTP/1.1":
                XCTAssertEqual(request.headers["x-ft-key"], "b")
                answer = ["message": ["id": "chat-one", "from": "owner", "text": "hello",
                                      "ts": "2026-12-20T00:00:00Z", "clientID": "client-id"]]
            default:
                XCTFail("Unexpected request: \(request.line)")
                throw RemoteClientError.malformed
            }
            let sealed = try XCTUnwrap(RemoteProtocol.seal(try JSONSerialization.data(withJSONObject: answer), key: session.keys.m2c,
                                                         direction: .m2c, channel: .http, session: session.id, seq: seq))
            return RemoteHTTPResponse(status: 200, headers: ["content-type": "application/octet-stream", "x-ft-seq": String(seq)], body: sealed)
        }
        let history = try await client.hostChat("mini")
        XCTAssertTrue(history.isEmpty)
        let sent = try await client.sendHostChat("mini", text: "hello", clientID: "client-id")
        XCTAssertEqual(sent.id, "chat-one")
    }

    func testHostPushRoutesOnlyValidChatHosts() {
        let route = RemoteNotificationRoute(["kind": "chat", "id": "chat-one", "level": "normal", "host": "mini"])
        XCTAssertEqual(route?.host, "mini")
        XCTAssertNil(RemoteNotificationRoute(["kind": "chat", "id": "chat-one", "level": "normal", "host": "../bad"]))
        XCTAssertNil(RemoteNotificationRoute(["kind": "ask", "id": "ask-one", "level": "normal", "host": "mini"]))
    }

    @MainActor
    func testPushForHostNotInListOpensOnlyTheControllerRoom() throws {
        let defaults = UserDefaults(suiteName: "host-push-unknown-\(UUID().uuidString)")!
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults)
        model.hosts = [.init(name: "Studio", os: "macos", isSelf: true, online: true),
                       .init(name: "mini", os: "macos", isSelf: false, online: true, chat: true)]
        model.selectedTab = AppTab.dashboard.rawValue
        model.roomPath = []
        let route = try XCTUnwrap(RemoteNotificationRoute(["kind": "chat", "id": "chat-one", "level": "normal", "host": "ghost"]))
        model.routeNotification(route)
        XCTAssertEqual(model.selectedTab, AppTab.chat.rawValue)
        XCTAssertEqual(model.roomPath, [.controller])
        XCTAssertEqual(model.chatMode, .talk)
        XCTAssertNil(model.selectedChatHost)
        XCTAssertNil(model.notificationRoute)
        XCTAssertNil(model.pendingHostNotification)
        // A listed host still opens its conversation.
        let listed = try XCTUnwrap(RemoteNotificationRoute(["kind": "chat", "id": "chat-two", "level": "normal", "host": "mini"]))
        model.routeNotification(listed)
        XCTAssertEqual(model.selectedChatHost, "mini")
        XCTAssertEqual(model.notificationRoute?.id, "chat-two")
    }

    @MainActor
    func testPushForHostNotInListClosesAnOpenHostChat() throws {
        let defaults = UserDefaults(suiteName: "host-push-unknown-open-\(UUID().uuidString)")!
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults)
        model.hosts = [.init(name: "Studio", os: "macos", isSelf: true, online: true),
                       .init(name: "mini", os: "macos", isSelf: false, online: true, chat: true)]
        model.selectChatHost(model.hostChips[1])
        XCTAssertEqual(model.selectedChatHost, "mini")
        model.roomPath = []
        let route = try XCTUnwrap(RemoteNotificationRoute(["kind": "chat", "id": "chat-one", "level": "normal", "host": "ghost"]))
        model.routeNotification(route)
        XCTAssertNil(model.selectedChatHost)
        XCTAssertEqual(model.roomPath, [.controller])
        XCTAssertNil(model.notificationRoute)
        XCTAssertNil(model.pendingHostNotification)
    }

    /// A push that came before the hosts list waits; when the list has no such host, it
    /// opens only the 컨트롤러 room, also over another host's open chat.
    @MainActor
    func testPushBeforeTheListForAnUnknownHostClosesAnOpenHostChat() throws {
        let defaults = UserDefaults(suiteName: "host-push-pending-\(UUID().uuidString)")!
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults)
        let list: [RemoteHost] = [.init(name: "Studio", os: "macos", isSelf: true, online: true),
                                  .init(name: "mini", os: "macos", isSelf: false, online: true, chat: true)]
        model.hosts = nil
        model.selectedChatHost = "mini"
        model.roomPath = []
        let route = try XCTUnwrap(RemoteNotificationRoute(["kind": "chat", "id": "chat-one", "level": "normal", "host": "ghost"]))
        model.routeNotification(route)
        XCTAssertEqual(model.pendingHostNotification?.id, "chat-one", "waits for the hosts list")

        model.applyHosts(list)
        XCTAssertNil(model.selectedChatHost)
        XCTAssertNil(model.notificationRoute)
        XCTAssertNil(model.pendingHostNotification)
        XCTAssertEqual(model.roomPath, [.controller])
    }

    @MainActor
    func testPushBeforeTheListForAListedHostOpensItWhenTheListArrives() throws {
        let defaults = UserDefaults(suiteName: "host-push-pending-listed-\(UUID().uuidString)")!
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults)
        model.hosts = nil
        let route = try XCTUnwrap(RemoteNotificationRoute(["kind": "chat", "id": "chat-two", "level": "normal", "host": "mini"]))
        model.routeNotification(route)
        model.applyHosts([.init(name: "Studio", os: "macos", isSelf: true, online: true),
                          .init(name: "mini", os: "macos", isSelf: false, online: true, chat: true)])
        XCTAssertEqual(model.selectedChatHost, "mini")
        XCTAssertEqual(model.notificationRoute?.id, "chat-two")
        XCTAssertNil(model.pendingHostNotification)
    }

    @MainActor
    func testChipChangesConversationAndUnavailableChipsCannotSelect() throws {
        let defaults = UserDefaults(suiteName: "host-chat-\(UUID().uuidString)")!
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults)
        model.hosts = [
            .init(name: "Studio", os: "macos", isSelf: true, online: true),
            .init(name: "mini", os: "macos", isSelf: false, online: true, chat: true),
            .init(name: "offline", os: "linux", isSelf: false, online: false, chat: true),
            .init(name: "windows", os: "windows", isSelf: false, online: true, chat: true),
            .init(name: "nochat", os: "linux", isSelf: false, online: true)
        ]
        let chips = model.hostChips
        XCTAssertEqual(chips.map(\.enabled), [true, true, false, false, false])
        model.selectChatHost(chips[1])
        XCTAssertEqual(model.selectedChatHost, "mini")
        XCTAssertTrue(model.hostChips[1].selected)
        model.selectChatHost(chips[2])
        XCTAssertEqual(model.selectedChatHost, "mini")
        model.selectChatHost(chips[0])
        XCTAssertNil(model.selectedChatHost)
    }

    @MainActor
    func testHostSend503StaysFailedUntilExplicitRetry() async throws {
        let defaults = UserDefaults(suiteName: "host-chat-send-\(UUID().uuidString)")!
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults)
        model.hosts = [.init(name: "Studio", os: "macos", isSelf: true, online: true),
                       .init(name: "mini", os: "macos", isSelf: false, online: true, chat: true)]
        model.selectChatHost(model.hostChips[1])
        var calls: [String] = []
        model.sendHostChatItem = { host, text, id in
            XCTAssertEqual(host, "mini")
            XCTAssertEqual(text, "hello")
            calls.append(id)
            if calls.count == 1 { throw RemoteClientError.server(status: 503, code: "host_unreachable") }
            return try RemoteHostChat.message(["id": "remote-id", "from": "owner", "text": text,
                                               "ts": "2026-12-20T00:00:00Z", "clientID": id])
        }
        await model.sendHostChat("hello", to: "mini")
        let pending = try XCTUnwrap(model.hostChatPending["mini"])
        XCTAssertEqual(pending.state, .failed)
        XCTAssertEqual(pending.state.label, "못 보냈어")
        await model.retryHostChat("mini")
        XCTAssertEqual(calls, [pending.clientID, pending.clientID])
        XCTAssertNil(model.hostChatPending["mini"])
        XCTAssertEqual(model.hostChatMessages["mini"]?.first?.text, "hello")
    }
}
