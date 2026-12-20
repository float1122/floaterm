import CryptoKit
import Foundation
import Testing
@testable import Ghostty

// The phone's alerts tab: automated owner alerts go to a separate alerts.jsonl store (never chat), reach the phone
// through GET /v1/alerts, the `alerts` WebSocket topic and push kind `alert`; what the phone did not get is held on
// the Mac for the next push. Everything here lives in temp folders with fake data; nothing reads the user's real
// Application Support, api.json or tokens.

enum AlertFixture {
    /// Markers that must never leave the alerts store (events, peers, remote hosts, logs).
    static let titleMarker = "ALERT-TITLE-MARKER-7731"
    static let bodyMarker = "ALERT-BODY-MARKER-4410"
    /// Fake values the store must mask in bodies (not reject).
    static let fakeIP = "10.1.2.3"
    static var fakeKey: String { MobileFakeSecrets.token }

    static func temp() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("float-alerts-\(UUID().uuidString)", isDirectory: true)
    }

    static func mode(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    static func inode(_ url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    static func text(_ object: Any?) -> String {
        guard let object else { return "" }
        if let data = try? JSONSerialization.data(withJSONObject: object) { return String(decoding: data, as: UTF8.self) }
        return String(describing: object)
    }

    /// The row of a created or deduped post; nil for refused input.
    static func row(_ result: FloatAlerts.PostResult) -> FloatAlerts.Row? {
        switch result {
        case .created(let row), .deduped(let row): row
        case .invalid: nil
        }
    }

    static func isCreated(_ result: FloatAlerts.PostResult) -> Bool {
        if case .created = result { return true }
        return false
    }

    static func isDeduped(_ result: FloatAlerts.PostResult) -> Bool {
        if case .deduped = result { return true }
        return false
    }

    @discardableResult
    static func post(_ store: FloatAlerts, kind: String = "resource", severity: String = "warn", title: String = "Disk low",
                     body: String = "Internal disk free 8.5 GB", dedupKey: String? = nil, source: String? = "test") -> FloatAlerts.PostResult {
        store.post(kind: kind, severity: severity, title: title, body: body, dedupKey: dedupKey, source: source)
    }
}

// MARK: - Store

struct FloatAlertStoreTests {
    typealias F = AlertFixture

    @Test func defaultDirectoryIsTheAppSupportAlertsFolder() {
        // Path only; the real folder is never opened by tests.
        #expect(FloatAlerts.defaultDirectory.path.hasSuffix("/Library/Application Support/FloatTerm/alerts"))
    }

    @Test func limitsMatchTheDesign() {
        #expect(FloatAlerts.maxTitle == 120)
        #expect(FloatAlerts.maxBody == 4000)
        #expect(FloatAlerts.maxRows == 2000)
        #expect(FloatAlerts.maxAge == 30 * 24 * 3600)
        #expect(FloatAlerts.dedupWindow == 10 * 60)
        #expect(FloatAlerts.maxPage == 200)
        #expect(FloatAlerts.kinds == ["resource", "server", "deadman", "codex", "engine", "app"])
        #expect(FloatAlerts.severities == ["info", "warn", "critical"])
    }

    @Test func createsOwnerOnlyDirectoryAndFile() throws {
        let clock = MobileClock()
        let dir = F.temp()
        let store = FloatAlerts(directory: dir, now: { clock.now })
        #expect(store.file == dir.appendingPathComponent("alerts.jsonl"))
        #expect(F.isCreated(F.post(store)))
        #expect(F.mode(dir) == 0o700)
        #expect(F.mode(store.file) == 0o600)
    }

    @Test func rowCarriesTheDesignFields() throws {
        let clock = MobileClock()
        let store = FloatAlerts(directory: F.temp(), now: { clock.now })
        let row = try #require(F.row(F.post(store, kind: "server", severity: "critical", title: "Example API down",
                                            body: "health check failed", dedupKey: "example-api", source: "example-watch")))
        #expect(row.kind == "server")
        #expect(row.severity == "critical")
        #expect(row.title == "Example API down")
        #expect(row.body == "health check failed")
        #expect(row.dedupKey == "example-api")
        #expect(row.source == "example-watch")
        #expect(row.count == 1)
        #expect(row.ts == FloatMobileProtocol.timestamp(clock.now))
        // The id also has to pass the push id rule (1...64 of [A-Za-z0-9_-]).
        #expect((1...64).contains(row.id.count))
        #expect(row.id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 })
        let json = row.json()
        #expect(Set(json.keys).isSuperset(of: ["id", "ts", "kind", "severity", "title", "body", "count"]))
        #expect(Set(json.keys).isSubset(of: ["id", "ts", "kind", "severity", "title", "body", "dedupKey", "source", "count"]))
        // The file line carries the same row.
        let line = try String(contentsOf: store.file, encoding: .utf8).split(separator: "\n").last.map(String.init) ?? ""
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(object["id"] as? String == row.id)
        #expect(object["kind"] as? String == "server")
        #expect(object["severity"] as? String == "critical")
        #expect((object["count"] as? NSNumber)?.intValue == 1)
        #expect(store.rows().map(\.id) == [row.id])
    }

    @Test func badInputIsRefused() throws {
        let clock = MobileClock()
        let store = FloatAlerts(directory: F.temp(), now: { clock.now })
        let refused: [FloatAlerts.PostResult] = [
            F.post(store, kind: "chat"),
            F.post(store, kind: ""),
            F.post(store, kind: "Resource"),
            F.post(store, severity: "error"),
            F.post(store, severity: ""),
            F.post(store, title: ""),
            F.post(store, title: String(repeating: "t", count: FloatAlerts.maxTitle + 1)),
            F.post(store, body: String(repeating: "b", count: FloatAlerts.maxBody + 1)),
        ]
        for (index, result) in refused.enumerated() {
            if case .invalid = result {} else { Issue.record("input \(index) was accepted") }
        }
        #expect(store.rows().isEmpty)
        // Exactly at the limits is fine.
        #expect(F.isCreated(F.post(store, title: String(repeating: "t", count: FloatAlerts.maxTitle),
                                   body: String(repeating: "b", count: FloatAlerts.maxBody))))
    }

    @Test func controlCharactersAreStripped() throws {
        let clock = MobileClock()
        let store = FloatAlerts(directory: F.temp(), now: { clock.now })
        let row = try #require(F.row(F.post(store, title: "Disk\u{07} low\u{1B}[31m\u{00}", body: "free\u{07} 8.5\u{1B}[0m GB\u{00}\u{7F}")))
        let controls: [Character] = ["\u{07}", "\u{1B}", "\u{00}", "\u{7F}"]
        for c in controls {
            #expect(!row.title.contains(c))
            #expect(!row.body.contains(c))
        }
        #expect(!row.title.contains("\n"))
        #expect(row.title.contains("Disk"))
        #expect(row.body.contains("8.5"))
        let raw = try String(contentsOf: store.file, encoding: .utf8)
        #expect(!raw.contains("\u{07}"))
        #expect(!raw.contains("\u{1B}"))
    }

    @Test func bodyIsMaskedNotRejected() throws {
        let clock = MobileClock()
        let store = FloatAlerts(directory: F.temp(), now: { clock.now })
        let body = "probe from \(F.fakeIP) failed; header token \(F.fakeKey) seen"
        let row = try #require(F.row(F.post(store, kind: "server", severity: "critical", title: "Probe failed", body: body)))
        #expect(!row.body.contains(F.fakeIP))
        #expect(!row.body.contains(F.fakeKey))
        #expect(row.body.contains("probe from"))
        let raw = try String(contentsOf: store.file, encoding: .utf8)
        #expect(!raw.contains(F.fakeIP))
        #expect(!raw.contains(F.fakeKey))
        #expect(!store.rows().contains { $0.body.contains(F.fakeIP) || $0.body.contains(F.fakeKey) })
    }

    @Test func appendOnlyKeepsEarlierBytes() throws {
        let clock = MobileClock()
        let store = FloatAlerts(directory: F.temp(), now: { clock.now })
        #expect(F.isCreated(F.post(store, title: "first", dedupKey: "one")))
        let before = try Data(contentsOf: store.file)
        let inode = F.inode(store.file)
        clock.advance(5)
        #expect(F.isCreated(F.post(store, title: "second", dedupKey: "two")))
        let after = try Data(contentsOf: store.file)
        #expect(after.count > before.count)
        #expect(after.prefix(before.count) == before)
        #expect(F.inode(store.file) == inode)
        #expect(store.rows().map(\.title) == ["first", "second"])
    }

    @Test func sameDedupKeyWithinTenMinutesCountsOnTheSameRow() throws {
        let clock = MobileClock()
        let store = FloatAlerts(directory: F.temp(), now: { clock.now })
        let first = F.post(store, title: "Disk low", dedupKey: "disk-internal")
        #expect(F.isCreated(first))
        let id = try #require(F.row(first)?.id)
        clock.advance(9 * 60)
        let second = F.post(store, title: "Disk low", dedupKey: "disk-internal")
        #expect(F.isDeduped(second))
        #expect(F.row(second)?.id == id)
        #expect(F.row(second)?.count == 2)
        #expect(store.rows().count == 1)
        #expect(store.rows().first?.id == id)
        #expect(store.rows().first?.count == 2)
        // A different key is its own row.
        #expect(F.isCreated(F.post(store, title: "Disk low", dedupKey: "disk-external")))
        #expect(store.rows().count == 2)
        // No key: never deduped.
        #expect(F.isCreated(F.post(store, title: "Plain")))
        #expect(F.isCreated(F.post(store, title: "Plain")))
        #expect(store.rows().count == 4)
    }

    @Test func sameDedupKeyAfterTenMinutesIsANewRow() throws {
        let clock = MobileClock()
        let store = FloatAlerts(directory: F.temp(), now: { clock.now })
        let first = try #require(F.row(F.post(store, dedupKey: "disk-internal")))
        clock.advance(10 * 60 + 1)
        let later = F.post(store, dedupKey: "disk-internal")
        #expect(F.isCreated(later))
        #expect(F.row(later)?.id != first.id)
        #expect(F.row(later)?.count == 1)
        #expect(store.rows().count == 2)
    }

    @Test func trimDropsRowsOlderThanThirtyDaysByAtomicRewrite() throws {
        let clock = MobileClock()
        let dir = F.temp()
        let store = FloatAlerts(directory: dir, now: { clock.now })
        #expect(F.isCreated(F.post(store, title: "old")))
        clock.advance(31 * 24 * 3600)
        #expect(F.isCreated(F.post(store, title: "new")))
        let inode = F.inode(store.file)
        #expect(store.trim())
        #expect(store.rows().map(\.title) == ["new"])
        #expect(F.inode(store.file) != inode, "trim must replace the file (atomic rewrite), not edit it in place")
        #expect(F.mode(store.file) == 0o600)
        #expect(F.mode(dir) == 0o700)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        #expect(!left.contains { $0.lowercased().contains("tmp") || $0.hasSuffix(".partial") }, "\(left)")
        // A fresh store on the same folder reads the trimmed file.
        #expect(FloatAlerts(directory: dir, now: { clock.now }).rows().map(\.title) == ["new"])
    }

    @Test func trimKeepsOnlyTheNewestMaxRows() throws {
        let clock = MobileClock()
        let store = FloatAlerts(directory: F.temp(), now: { clock.now }, maxRows: 5)
        for index in 0..<8 {
            #expect(F.isCreated(F.post(store, title: "row \(index)")))
            clock.advance(1)
        }
        #expect(store.trim())
        #expect(store.rows().map(\.title) == (3..<8).map { "row \($0)" })
        #expect(F.mode(store.file) == 0o600)
    }
}

// MARK: - Ingest (local API only)

final class FloatAlertIngestTests {
    typealias F = AlertFixture

    @Test func toolsJSONListsAlertPostWithAlertsWriteScope() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        let tool = try #require(registry.tool(named: "alert_post"))
        #expect(tool.scope == "alerts:write")
        #expect(!registry.isDangerous(scope: "alerts:write"))
        #expect(FloatAPIDispatch.handles("alert_post"))
        #expect(FloatAPIDispatch.ownRoutes.contains("alert_post"))
        #expect(FloatAlertTools.handles("alert_post"))
    }

    @Test(.needsSourceTree) func toolsJSONFileHasTheToolAndScope() throws {
        let data = try Data(contentsOf: try FloatTestSource.url("float/api/tools.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let scopes = try #require(object["scopes"] as? [[String: Any]])
        let scope = try #require(scopes.first { $0["name"] as? String == "alerts:write" })
        #expect(scope["danger"] as? Bool == false)
        let tools = try #require(object["tools"] as? [[String: Any]])
        let tool = try #require(tools.first { $0["name"] as? String == "alert_post" })
        #expect(tool["scope"] as? String == "alerts:write")
        let schema = try #require(tool["inputSchema"] as? [String: Any])
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(Set(properties.keys) == ["kind", "severity", "title", "body", "dedupKey"])
        #expect(Set(schema["required"] as? [String] ?? []) == ["kind", "severity", "title"])
    }

    private func fixture(store: FloatAlerts) throws -> FloatAPIFixture {
        let fixture = try FloatAPIFixture()
        fixture.available = FloatAPIDispatch.handles
        fixture.runTool = { _, args, app in FloatAlertTools.reply(args: args, store: store, appName: app.name) }
        return fixture
    }

    private static let args: [String: Any] = ["kind": "resource", "severity": "critical", "title": "Internal disk 8.5 GB free",
                                              "body": "critical line 10 GB", "dedupKey": "disk-internal"]

    @Test func withoutTheScopeTheCallIsRefused() throws {
        let clock = MobileClock()
        let store = FloatAlerts(directory: F.temp(), now: { clock.now })
        let fixture = try fixture(store: store)
        for scopes in [["read"], ["chat"], ["todo:write"]] {
            let (_, token) = try fixture.app(scopes)
            let reply = try #require(fixture.reply(FloatAPIFixture.request("POST", "/v1/tools/alert_post", token: token, json: Self.args)))
            #expect(reply.status == 403)
            #expect(reply.code == "scope_required")
            #expect((reply.json["error"] as? [String: Any])?["scope"] as? String == "alerts:write")
        }
        #expect(fixture.executed.isEmpty)
        #expect(store.rows().isEmpty)
    }

    @Test func withTheScopeTheReplyIsOkIdDeduped() throws {
        let clock = MobileClock()
        let store = FloatAlerts(directory: F.temp(), now: { clock.now })
        let fixture = try fixture(store: store)
        let (_, token) = try fixture.app(["alerts:write"], name: "example-watch")
        func call() throws -> [String: Any] {
            let reply = try #require(fixture.reply(FloatAPIFixture.request("POST", "/v1/tools/alert_post", token: token, json: Self.args)))
            #expect(reply.status == 200)
            #expect(reply.json["ok"] as? Bool == true)
            let text = try #require(reply.json["text"] as? String)
            return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }
        let first = try call()
        #expect(Set(first.keys) == ["ok", "id", "deduped"])
        #expect(first["ok"] as? Bool == true)
        #expect(first["deduped"] as? Bool == false)
        let id = try #require(first["id"] as? String)
        clock.advance(60)
        let second = try call()
        #expect(second["ok"] as? Bool == true)
        #expect(second["deduped"] as? Bool == true)
        #expect(second["id"] as? String == id)
        #expect(store.rows().count == 1)
        #expect(store.rows().first?.count == 2)
        #expect(store.rows().first?.source == "example-watch")
    }

    @Test func badArgumentsAreAToolRefusal() throws {
        let clock = MobileClock()
        let store = FloatAlerts(directory: F.temp(), now: { clock.now })
        let fixture = try fixture(store: store)
        let (_, token) = try fixture.app(["alerts:write"])
        var bad: [[String: Any]] = []
        for (key, value) in [("kind", "chat" as Any), ("severity", "fatal" as Any), ("title", "" as Any),
                             ("title", String(repeating: "t", count: 121) as Any), ("body", String(repeating: "b", count: 4001) as Any),
                             ("kind", 3 as Any)] {
            var args = Self.args
            args[key] = value
            bad.append(args)
        }
        var missing = Self.args
        missing["title"] = nil
        bad.append(missing)
        for args in bad {
            let reply = try #require(fixture.reply(FloatAPIFixture.request("POST", "/v1/tools/alert_post", token: token, json: args)))
            #expect(reply.status == 200)
            #expect(reply.json["ok"] as? Bool == false, "\(args)")
        }
        #expect(store.rows().isEmpty)
    }

    @Test func theTailnetMobileListenerHasNoAlertPostRoute() throws {
        #expect(FloatMobileServer.route(method: "POST", path: "/v1/alerts") == nil)
        #expect(FloatMobileServer.route(method: "PUT", path: "/v1/alerts") == nil)
        #expect(FloatMobileServer.route(method: "POST", path: "/v1/tools/alert_post") == nil)
        #expect(FloatMobileServer.route(method: "POST", path: "/v1/alerts/post") == nil)
        let store = FloatAlerts(directory: F.temp(), now: { Date() })
        let h = MobileHarness.make { env in env.alerts = store }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        for (target, key) in [("/v1/alerts", "b"), ("/v1/alerts", "n"), ("/v1/tools/alert_post", "b")] {
            let response = h.server.handle(phone.request("POST", target, json: Self.args, key: key, now: h.clock.now), remoteIP: phone.ip).response
            #expect(!(200..<300).contains(response.status), "\(target)")
        }
        #expect(store.rows().isEmpty)
    }
}

// MARK: - Phone channel

struct FloatMobileAlertsTests {
    typealias F = AlertFixture

    static func ready() -> (MobileHarness, FakePhone, FloatAlerts) {
        var made: FloatAlerts?
        let h = MobileHarness.make { env in
            let store = FloatAlerts(directory: F.temp(), now: env.now)
            env.alerts = store
            made = store
        }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        return (h, phone, made!)
    }

    static func get(_ h: MobileHarness, _ phone: FakePhone, _ target: String) -> (status: Int, body: [String: Any]?) {
        FloatMobileScreenTests.get(h, phone, target)
    }

    @Test func routesExistWithReadAndAckGrades() throws {
        let list = try #require(FloatMobileServer.route(method: "GET", path: "/v1/alerts"))
        #expect(list.name == "alerts")
        #expect(list.grade == .read)
        #expect(list.implemented)
        let ack = try #require(FloatMobileServer.route(method: "POST", path: "/v1/alerts/ack"))
        #expect(ack.name == "alerts_ack")
        #expect(ack.grade == .chat)
        #expect(ack.implemented)
    }

    @Test func getAlertsPagesWithCursorAndCapsAt200() throws {
        let (h, phone, store) = Self.ready()
        let one = try #require(F.row(F.post(store, title: "one")))
        h.clock.advance(1)
        let two = try #require(F.row(F.post(store, title: "two")))
        let first = Self.get(h, phone, "/v1/alerts")
        #expect(first.status == 200)
        let body = try #require(first.body)
        let rows = try #require(body["alerts"] as? [[String: Any]])
        #expect(rows.map { $0["id"] as? String } == [one.id, two.id])
        #expect(rows.first?["title"] as? String == "one")
        let cursor = try #require(body["cursor"] as? String)
        #expect(UInt64(cursor) != nil)
        // Nothing new after the cursor.
        let empty = Self.get(h, phone, "/v1/alerts?cursor=\(cursor)")
        #expect(empty.status == 200)
        #expect((empty.body?["alerts"] as? [[String: Any]])?.isEmpty == true)
        h.clock.advance(1)
        let three = try #require(F.row(F.post(store, title: "three")))
        let next = Self.get(h, phone, "/v1/alerts?cursor=\(cursor)")
        #expect((next.body?["alerts"] as? [[String: Any]])?.map { $0["id"] as? String } == [three.id])
        // Limit: 200 is the most one page carries.
        #expect(Self.get(h, phone, "/v1/alerts?limit=200").status == 200)
        #expect(Self.get(h, phone, "/v1/alerts?limit=1").body.flatMap { $0["alerts"] as? [[String: Any]] }?.count == 1)
        #expect(Self.get(h, phone, "/v1/alerts?limit=201").status == 400)
        #expect(Self.get(h, phone, "/v1/alerts?limit=0").status == 400)
        #expect(Self.get(h, phone, "/v1/alerts?cursor=abc").status == 400)
    }

    @Test func ackStoresTheReadMarker() throws {
        let (h, phone, store) = Self.ready()
        _ = F.post(store, title: "one")
        let two = try #require(F.row(F.post(store, title: "two")))
        #expect(store.currentAck() == nil)
        let ack = FloatMobileChatTests.post(h, phone, "/v1/alerts/ack", ["upTo": two.id], key: "n")
        #expect(ack.status == 200)
        #expect(store.currentAck() == two.id)
        #expect(FloatMobileChatTests.post(h, phone, "/v1/alerts/ack", [:], key: "n").status == 400)
        #expect(FloatMobileChatTests.post(h, phone, "/v1/alerts/ack", ["upTo": 7], key: "n").status == 400)
        #expect(store.currentAck() == two.id)
    }

    @Test func websocketTopicAlertsDeliversNewRows() throws {
        let (h, phone, store) = Self.ready()
        let session = try #require(mobileWSSession(h, phone))
        _ = h.server.wsTick(session)
        let sub = h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "alerts"]), session: session)
        // No error frame for the topic.
        if let frame = phone.openWS(sub) { #expect(frame["t"] as? String != "error", "\(frame)") }
        let row = try #require(F.row(F.post(store, severity: "critical", title: "Example API down")))
        h.clock.advance(2)
        let frames = h.server.wsTick(session).compactMap { phone.openWS($0) }
        let alertFrames = frames.filter { $0["t"] as? String == "alert" }
        #expect(alertFrames.count == 1)
        let sent = try #require(alertFrames.first?["alert"] as? [String: Any])
        #expect(sent["id"] as? String == row.id)
        #expect(sent["severity"] as? String == "critical")
        #expect(alertFrames.first?["cursor"] as? String != nil)
        // Alerts never arrive as chat frames.
        #expect(!frames.contains { $0["t"] as? String == "chat" })
    }

    @Test func chatAndAlertsNeverMix() throws {
        let (h, phone, store) = Self.ready()
        let chat = FloatMobileChat(config: h.chatConfig, now: { h.clock.now })
        _ = chat.postController(text: "chat-only-marker-551", replyTo: nil)
        _ = F.post(store, title: F.titleMarker, body: F.bodyMarker)
        let chatPage = Self.get(h, phone, "/v1/chat")
        #expect(chatPage.status == 200)
        #expect(!F.text(chatPage.body).contains(F.titleMarker))
        #expect(!F.text(chatPage.body).contains(F.bodyMarker))
        #expect(F.text(chatPage.body).contains("chat-only-marker-551"))
        let search = Self.get(h, phone, "/v1/chat/search?q=\(F.titleMarker)")
        #expect((search.body?["messages"] as? [[String: Any]])?.isEmpty == true)
        let alerts = Self.get(h, phone, "/v1/alerts")
        #expect(alerts.status == 200)
        #expect(F.text(alerts.body).contains(F.titleMarker))
        #expect(!F.text(alerts.body).contains("chat-only-marker-551"))
        // The chat log file never holds an alert.
        let chatFile = (try? String(contentsOf: h.chatConfig.chat, encoding: .utf8)) ?? ""
        #expect(!chatFile.contains(F.titleMarker))
        // And the alerts file never holds chat.
        let alertFile = (try? String(contentsOf: store.file, encoding: .utf8)) ?? ""
        #expect(!alertFile.contains("chat-only-marker-551"))
    }

    @Test func websocketChatTopicNeverCarriesAlertsAndAlertsTopicNeverCarriesChat() throws {
        let (h, phone, store) = Self.ready()
        let session = try #require(mobileWSSession(h, phone))
        _ = h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "chat"]), session: session)
        _ = h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "alerts"]), session: session)
        _ = FloatMobileChat(config: h.chatConfig, now: { h.clock.now }).postController(text: "chat-only-marker-551", replyTo: nil)
        _ = F.post(store, title: F.titleMarker, body: F.bodyMarker)
        h.clock.advance(2)
        let frames = h.server.wsTick(session).compactMap { phone.openWS($0) }
        for frame in frames where frame["t"] as? String == "chat" {
            #expect(!F.text(frame).contains(F.titleMarker))
        }
        for frame in frames where frame["t"] as? String == "alert" {
            #expect(!F.text(frame).contains("chat-only-marker-551"))
        }
        #expect(frames.contains { $0["t"] as? String == "chat" })
        #expect(frames.contains { $0["t"] as? String == "alert" })
    }
}

// MARK: - Push kind `alert`

final class FloatAlertPushTests {
    typealias F = AlertFixture

    let root = AlertFixture.temp()
    let clock = MobileClock()
    let key = P256.Signing.PrivateKey()
    var requests: [URLRequest] = []
    var response = FloatMobilePush.Response(status: 200)
    let config = FloatMobilePush.Config(keyPath: "/example/key.p8", keyID: "EXAMPLEKEY", teamID: "EXAMPLETEAM", topic: "com.example.floatermremote")
    lazy var sender = FloatMobilePush(file: root.appendingPathComponent("push-devices.json"), config: { self.config },
                                      keyLoader: { _ in self.key },
                                      transport: { request, completion in self.requests.append(request); completion(self.response) },
                                      now: { self.clock.now })

    private func register() {
        #expect(sender.register(device: "phone", body: ["token": String(repeating: "ab", count: 32), "env": "sandbox", "preview": false]) == 200)
    }

    private func payload(_ index: Int) throws -> [String: Any] {
        let body = try #require(requests[index].httpBody)
        return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    private func row(_ severity: String) throws -> FloatAlerts.Row {
        let store = FloatAlerts(directory: F.temp(), now: { self.clock.now })
        return try #require(F.row(F.post(store, severity: severity)))
    }

    @Test func criticalIsUrgentAndWarnInfoArePassive() throws {
        let critical = FloatAlerts.pushItem(try row("critical"))
        #expect(critical.kind == "alert")
        #expect(critical.level == .urgent)
        #expect(!critical.passive)
        for severity in ["warn", "info"] {
            let item = FloatAlerts.pushItem(try row(severity))
            #expect(item.kind == "alert")
            #expect(item.level == .normal)
            #expect(item.passive, "\(severity)")
        }
    }

    @Test func alertKindIsSentWithItsInterruptionLevel() throws {
        register()
        sender.deliver(FloatAlerts.pushItem(try row("critical")), devices: ["phone"])
        #expect(requests.count == 1)
        let first = try payload(0)
        #expect(first["kind"] as? String == "alert")
        #expect((first["aps"] as? [String: Any])?["interruption-level"] as? String == "time-sensitive")
        clock.advance(11)
        sender.deliver(FloatAlerts.pushItem(try row("warn")), devices: ["phone"])
        #expect(requests.count == 2)
        #expect((try payload(1)["aps"] as? [String: Any])?["interruption-level"] as? String == "passive")
        #expect(requests[1].value(forHTTPHeaderField: "apns-priority") == "5")
    }

    @Test func enqueueAcceptsAlertKind() throws {
        register()
        sender.enqueue(FloatAlerts.pushItem(try row("info")), devices: ["phone"])
        sender.flush()
        #expect(requests.count == 1)
    }

    @Test func alertsCoalescePerDevicePerTenSeconds() throws {
        register()
        for _ in 0..<3 {
            sender.deliver(FloatAlerts.pushItem(try row("critical")), devices: ["phone"])
            clock.advance(3)
        }
        #expect(requests.count == 1)
        clock.advance(2)
        sender.deliver(FloatAlerts.pushItem(try row("critical")), devices: ["phone"])
        #expect(requests.count == 2)
    }
}

// MARK: - Held for the phone

/// The fake push path: answers each push with `ok` (APNs accepted) or not.
final class FakeAlertPush {
    var ok = true
    private(set) var items: [FloatMobilePush.Item] = []
    func push(_ item: FloatMobilePush.Item, _ done: @escaping (Bool) -> Void) {
        items.append(item)
        done(ok)
    }
}

struct FloatAlertHoldTests {
    typealias F = AlertFixture

    final class Rig {
        let clock = MobileClock()
        let pushes = FakeAlertPush()
        var hasPushTarget = true
        private(set) var events: [(type: String, fields: [String: Any])] = []
        lazy var store = FloatAlerts(directory: AlertFixture.temp(), now: { self.clock.now })
        lazy var delivery = FloatAlertDelivery(store: store, hasPushTarget: { self.hasPushTarget },
                                               push: { self.pushes.push($0, $1) },
                                               record: { self.events.append(($0, $1)) },
                                               now: { self.clock.now })

        @discardableResult
        func post(_ severity: String, dedupKey: String? = nil, title: String? = nil) -> FloatAlerts.PostResult {
            let result = AlertFixture.post(store, severity: severity, title: title ?? "Alert \(severity)", dedupKey: dedupKey)
            delivery.deliver(result)
            return result
        }
    }

    @Test func criticalAckWindowIsFiveMinutes() {
        #expect(FloatAlertDelivery.criticalAckWindow == 5 * 60)
    }

    /// The hold events: the only fields are the id prefix and a fixed reason word.
    static func holds(_ rig: Rig) -> [[String: Any]] {
        rig.events.filter { $0.type == "alert_held" }.map(\.fields)
    }

    @Test func noPushTargetHoldsTheRowWithoutPushing() throws {
        let rig = Rig()
        rig.hasPushTarget = false
        let row = try #require(F.row(rig.post("warn")))
        #expect(rig.pushes.items.isEmpty)
        #expect(rig.store.rows().map(\.id) == [row.id])
        #expect(rig.store.rows().first == row)
        #expect(rig.delivery.pendingIDs == [row.id])
        let holds = Self.holds(rig)
        #expect(holds.count == 1)
        #expect(holds.first.map { Set($0.keys) } == ["id8", "reason"])
        #expect(holds.first?["id8"] as? String == String(row.id.prefix(8)))
        #expect(holds.first?["reason"] as? String == "no_target")
        #expect(!F.text(rig.events.map(\.fields)).contains("Alert warn"))
    }

    @Test func refusedPushHoldsTheRow() throws {
        let rig = Rig()
        rig.pushes.ok = false
        let row = try #require(F.row(rig.post("critical")))
        #expect(rig.pushes.items.count == 1)
        #expect(rig.delivery.pendingIDs == [row.id])
        let holds = Self.holds(rig)
        #expect(holds.count == 1)
        #expect(holds.first?["id8"] as? String == String(row.id.prefix(8)))
        #expect(holds.first?["reason"] as? String == "push_refused")
    }

    @Test func criticalUnackedAfterTheWindowSendsNothingMoreAndStaysUnacked() throws {
        let rig = Rig()
        let row = try #require(F.row(rig.post("critical")))
        #expect(rig.pushes.items.count == 1)
        rig.clock.advance(FloatAlertDelivery.criticalAckWindow + 60)
        rig.delivery.tick()
        rig.clock.advance(60 * 60)
        rig.delivery.tick()
        #expect(rig.pushes.items.count == 1)
        #expect(!rig.store.isAcked(row.id))
        #expect(rig.store.rows().map(\.id) == [row.id])
        #expect(rig.delivery.pendingIDs.isEmpty)
    }

    @Test func targetAppearingPushesEachOfThreeOnceSkippingAcked() throws {
        let rig = Rig()
        rig.hasPushTarget = false
        let one = try #require(F.row(rig.post("warn", title: "one")))
        rig.clock.advance(1)
        let two = try #require(F.row(rig.post("info", title: "two")))
        rig.clock.advance(1)
        let three = try #require(F.row(rig.post("critical", title: "three")))
        #expect(rig.delivery.pendingIDs == [one.id, two.id, three.id])
        #expect(rig.store.ack(upTo: one.id))
        rig.delivery.tick()
        #expect(rig.pushes.items.isEmpty)
        rig.hasPushTarget = true
        rig.delivery.tick()
        #expect(rig.pushes.items.map(\.id) == [two.id, three.id])
        #expect(rig.pushes.items.map(\.preview) == [FloatAlerts.pushItem(two).preview, FloatAlerts.pushItem(three).preview])
        #expect(rig.delivery.pendingIDs.isEmpty)
        rig.delivery.tick()
        #expect(rig.pushes.items.count == 2)
    }

    @Test func moreThanThreePendingSendOneSummaryPush() throws {
        let rig = Rig()
        rig.hasPushTarget = false
        for index in 0..<5 {
            rig.post("warn", title: "Row-text-\(index)")
            rig.clock.advance(1)
        }
        #expect(rig.delivery.pendingIDs.count == 5)
        rig.hasPushTarget = true
        rig.delivery.tick()
        #expect(rig.pushes.items.count == 1)
        let item = try #require(rig.pushes.items.first)
        #expect(item.kind == "alert")
        #expect(item.preview == "알림 5개")
        let registration = FloatMobilePush.Registration(token: String(repeating: "a", count: 64), env: "sandbox", preview: true)
        let payload = FloatMobilePush.payload(item, registration: registration, scrub: { $0 })
        let text = F.text(payload)
        #expect(text.contains("알림 5개"))
        #expect(!text.contains("Row-text"))
        #expect(!text.contains("Disk low"))
        #expect(rig.delivery.pendingIDs.isEmpty)
    }

    @Test func pendingIsCappedAtFiftyAndDedupedByID() throws {
        let rig = Rig()
        rig.hasPushTarget = false
        var ids: [String] = []
        for index in 0..<51 {
            ids.append(try #require(F.row(rig.post("info", title: "cap \(index)"))).id)
        }
        #expect(rig.delivery.pendingIDs == Array(ids.dropFirst()))
        let last = try #require(rig.store.rows().last)
        rig.delivery.deliver(.created(last))
        #expect(rig.delivery.pendingIDs.count == 50)
        #expect(rig.delivery.pendingIDs.filter { $0 == last.id }.count == 1)
    }

    @Test func ackedRowLeavesPending() throws {
        let (h, phone, store) = FloatMobileAlertsTests.ready()
        let row = try #require(F.row(F.post(store, title: "held")))
        h.server.deliverAlert(.created(row))
        _ = FloatMobileChatTests.post(h, phone, "/v1/alerts/ack", ["upTo": row.id], key: "n")
        #expect(h.server.alertDelivery?.pendingIDs.isEmpty == true)
    }

    @Test(.needsSourceTree) func alertDeliveryHasNoTelegramPath() throws {
        let root = try FloatTestSource.url("macos/Sources")
        let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("alertTelegram"), "\(file.lastPathComponent)")
        }
        let delivery = try #require(files.first { $0.lastPathComponent == "FloatAlertDelivery.swift" })
        let text = try String(contentsOf: delivery, encoding: .utf8)
        #expect(!text.contains("telegram"))
        #expect(!text.contains("Telegram"))
    }

    @Test func deliveredInfoAndWarnArePushed() throws {
        let rig = Rig()
        rig.post("info")
        rig.post("warn")
        #expect(rig.pushes.items.count == 2)
    }

    @Test func dedupedRepeatIsNotPushedAgain() throws {
        let rig = Rig()
        #expect(F.isCreated(rig.post("warn", dedupKey: "disk-internal")))
        rig.clock.advance(60)
        #expect(F.isDeduped(rig.post("warn", dedupKey: "disk-internal")))
        #expect(rig.pushes.items.count == 1)
    }

    @Test func refusedInputSendsNothing() throws {
        let rig = Rig()
        let result = rig.post("fatal")
        if case .invalid = result {} else { Issue.record("bad severity accepted") }
        #expect(rig.pushes.items.isEmpty)
    }
}

// MARK: - No leak

struct FloatAlertNoLeakTests {
    typealias F = AlertFixture

    @Test func eventsAndServerFilesNeverCarryAlertText() throws {
        var made: FloatAlerts?
        let h = MobileHarness.make { env in
            let store = FloatAlerts(directory: F.temp(), now: env.now)
            env.alerts = store
            made = store
        }
        let store = try #require(made)
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        _ = F.post(store, kind: "server", severity: "critical", title: F.titleMarker, body: F.bodyMarker, dedupKey: "leak-check")
        // The phone reads them, subscribes and acks: every path that touches alerts on the server.
        let page = FloatMobileAlertsTests.get(h, phone, "/v1/alerts")
        #expect(page.status == 200)
        #expect(F.text(page.body).contains(F.titleMarker))
        let id = try #require((page.body?["alerts"] as? [[String: Any]])?.first?["id"] as? String)
        #expect(FloatMobileChatTests.post(h, phone, "/v1/alerts/ack", ["upTo": id], key: "n").status == 200)
        let session = try #require(mobileWSSession(h, phone))
        _ = h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "alerts", "cursor": "0"]), session: session)
        h.clock.advance(2)
        _ = h.server.wsTick(session)
        // Events: counts only, never the title, body or dedup key.
        for (type, fields) in h.events.all() {
            #expect(!F.text(fields).contains(F.titleMarker), "\(type)")
            #expect(!F.text(fields).contains(F.bodyMarker), "\(type)")
            #expect(!F.text(fields).contains("leak-check"), "\(type)")
        }
        h.eventLog.flush()
        let logged = (try? String(contentsOf: h.eventLog.file, encoding: .utf8)) ?? ""
        #expect(!logged.contains(F.titleMarker))
        #expect(!logged.contains(F.bodyMarker))
        // Nothing the server writes next to its device list carries the alert either.
        let written = FileManager.default.enumerator(at: h.dir, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        for url in written where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            let text = String(decoding: (try? Data(contentsOf: url)) ?? Data(), as: UTF8.self)
            #expect(!text.contains(F.titleMarker), "\(url.lastPathComponent)")
            #expect(!text.contains(F.bodyMarker), "\(url.lastPathComponent)")
        }
    }

    // MARK: Source fences

    private static let tokens = ["FloatAlerts", "FloatAlertDelivery", "FloatAlertTools", "alerts.jsonl"]

    /// Alerts reach only their own files, the phone server and the local API dispatch: no peer, remote host or
    /// event source names them.
    @Test(.needsSourceTree) func onlyAlertServerAndAPISourcesKnowTheAlerts() throws {
        let root = try FloatTestSource.url("macos/Sources")
        let allowedNames: Set<String> = ["FloatMobileServer.swift", "FloatAPIDispatch.swift"]
        let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        var users: Set<String> = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            if Self.tokens.contains(where: { text.contains($0) }) { users.insert(file.lastPathComponent) }
        }
        #expect(users.contains { $0.hasPrefix("FloatAlert") })
        let outside = users.filter { !$0.hasPrefix("FloatAlert") && !allowedNames.contains($0) }
        #expect(outside.isEmpty, "\(outside)")
    }

    @Test(.needsSourceTree) func alertStoreSourceNeverLogsOrRecords() throws {
        let root = try FloatTestSource.url("macos/Sources")
        let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.lastPathComponent == "FloatAlerts.swift" }
        let file = try #require(files.first)
        let text = try String(contentsOf: file, encoding: .utf8)
        for banned in ["Logger", "os_log", "OSLog", "print(", "NSLog", "FloatEvents", "FloatEventLog", "record(",
                       "NSUbiquitousKeyValueStore"] {
            #expect(!text.contains(banned), "\(banned)")
        }
    }
}
