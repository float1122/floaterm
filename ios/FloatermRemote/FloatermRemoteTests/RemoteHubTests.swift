import CryptoKit
import XCTest
@testable import FloatermRemote

/// 「세션끼리」 reads GET /v1/hub (messages sessions send each other) grouped by pair, and 「끼어들기」 posts
/// POST /v1/hub/reply with the Face ID key. All rows here are fake.
final class RemoteHubTests: XCTestCase {
    private func row(_ ts: String, _ from: String, _ to: String, _ text: String = "hello") -> [String: Any] {
        ["ts": ts, "from": from, "to": to, "text": text, "via": "pane"]
    }

    private func message(_ ts: String, _ from: String, _ to: String, _ text: String = "hello") throws -> RemoteHubMessage {
        try XCTUnwrap(RemoteHubMessage(row(ts, from, to, text)))
    }

    // MARK: Decoding

    func testRowDecodesWithExactlyFiveKeys() throws {
        let item = try message("2027-01-15T08:00:00.000Z", "worker", "builder", "build it")
        XCTAssertEqual(item.ts, "2027-01-15T08:00:00.000Z")
        XCTAssertEqual(item.from, "worker")
        XCTAssertEqual(item.to, "builder")
        XCTAssertEqual(item.text, "build it")
        XCTAssertEqual(item.via, "pane")
    }

    func testBadRowsAreRefused() {
        let base = row("2027-01-15T08:00:00.000Z", "a", "b")
        let bad: [(String, Any?)] = [("ts", nil), ("ts", 5), ("ts", ""), ("from", nil), ("from", ""), ("to", nil), ("to", 3),
                                     ("text", nil), ("text", ["x"]), ("via", nil), ("extra", "x")]
        for (field, value) in bad {
            var invalid = base
            invalid[field] = value
            XCTAssertNil(RemoteHubMessage(invalid), "\(field)=\(String(describing: value))")
        }
    }

    // MARK: Grouping

    func testPairsGroupBothDirectionsNewestPairFirstMessagesOldestFirst() throws {
        let rows = [
            try message("2027-01-15T08:00:05.000Z", "builder", "worker", "done"),
            try message("2027-01-15T08:00:04.000Z", "control-room", "tester", "test it"),
            try message("2027-01-15T08:00:03.000Z", "owner", "worker, builder", "owner joins"),
            try message("2027-01-15T08:00:01.000Z", "worker", "builder", "build please"),
        ]
        let threads = RemoteHub.threads(rows)
        XCTAssertEqual(threads.count, 2)
        XCTAssertEqual(threads[0].names, ["builder", "worker"])
        XCTAssertEqual(threads[0].messages.map(\.text), ["build please", "owner joins", "done"])
        XCTAssertEqual(threads[1].names, ["control-room", "tester"])
        XCTAssertNotEqual(threads[0].id, threads[1].id)
    }

    func testReplyTargetsLeaveOutTheOwner() throws {
        let threads = RemoteHub.threads([try message("2027-01-15T08:00:01.000Z", "owner", "control-room", "hi"),
                                         try message("2027-01-15T08:00:02.000Z", "worker", "builder")])
        let ownerThread = try XCTUnwrap(threads.first { $0.names == ["control-room"] })
        XCTAssertEqual(ownerThread.replyTargets, ["control-room"])
        let pair = try XCTUnwrap(threads.first { $0.names == ["builder", "worker"] })
        XCTAssertEqual(pair.replyTargets, ["builder", "worker"])
        XCTAssertFalse(pair.replyTargets.contains("owner"))
    }

    // MARK: Client

    private func client(response: [String: Any], status: Int = 200,
                        inspect: @escaping (RemoteCommandTests.SentRequest, [String: Any]) throws -> Void = { _, _ in }) -> RemoteClient {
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
            var body: [String: Any] = [:]
            if !request.body.isEmpty {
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

    func testHubPageDropsBadRowsAndPagesWithBefore() async throws {
        let reader = client(response: ["messages": [row("2027-01-15T08:00:02.000Z", "a", "b"), ["ts": "x"], "nope"], "more": true]) { request, body in
            XCTAssertTrue(request.line.hasPrefix("GET /v1/hub?"), request.line)
            XCTAssertTrue(request.line.contains("before=2027-01-15T08%3A00%3A03.000Z"), request.line)
            XCTAssertEqual(request.headers["x-ft-key"], "n")
            XCTAssertTrue(body.isEmpty)
        }
        let page = try await reader.hub(before: "2027-01-15T08:00:03.000Z")
        XCTAssertEqual(page.messages.count, 1)
        XCTAssertTrue(page.more)
    }

    func testReplyPostsNamesTextAndClientIDWithTheFaceIDKey() async throws {
        let writer = client(response: ["delivered": ["worker"], "failed": ["builder"]]) { request, body in
            XCTAssertEqual(request.line, "POST /v1/hub/reply HTTP/1.1")
            XCTAssertEqual(request.headers["x-ft-key"], "b")
            XCTAssertEqual(Set(body.keys), ["to", "text", "clientID"])
            XCTAssertEqual(body["to"] as? [String], ["builder", "worker"])
            XCTAssertEqual(body["text"] as? String, "stop")
        }
        let result = try await writer.hubReply(to: ["builder", "worker"], text: "stop", clientID: "client-0001")
        XCTAssertEqual(result.delivered, ["worker"])
        XCTAssertEqual(result.failed, ["builder"])
    }

    #if DEBUG
    @MainActor
    private func model(client: RemoteClient?) throws -> AppModel {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "hub-tests-\(UUID().uuidString)"))
        defaults.set(true, forKey: "FakeData")
        return AppModel(arguments: defaults, client: client)
    }

    @MainActor
    func testAnOldMacWithoutTheHubHidesTheSegment() async throws {
        let old = client(response: ["error": ["code": "not_found"]], status: 404)
        let model = try model(client: old)
        await model.loadHub()
        XCTAssertEqual(model.hubAvailable, false)
        XCTAssertFalse(model.showsHubSegment)
    }

    @MainActor
    func testAWorkingHubShowsTheSegment() async throws {
        let reader = client(response: ["messages": [row("2027-01-15T08:00:02.000Z", "a", "b")], "more": false])
        let model = try model(client: reader)
        await model.loadHub()
        XCTAssertEqual(model.hubAvailable, true)
        XCTAssertTrue(model.showsHubSegment)
        XCTAssertEqual(model.hubThreads.count, 1)
    }

    @MainActor
    func testAllFailedNamesAreShown() async throws {
        let writer = client(response: ["error": ["code": "unavailable"], "delivered": [String](), "failed": ["builder", "worker"]],
                            status: 503)
        let model = try model(client: writer)
        let thread = try XCTUnwrap(RemoteHub.threads([try message("2027-01-15T08:00:01.000Z", "worker", "builder")]).first)
        let problem = await model.sendHubReply(thread, text: "anyone?")
        let shown = try XCTUnwrap(problem)
        XCTAssertTrue(shown.contains("builder") && shown.contains("worker"), shown)
    }

    @MainActor
    func testSomeFailedNamesAreShown() async throws {
        let writer = client(response: ["delivered": ["worker"], "failed": ["builder"]])
        let model = try model(client: writer)
        let thread = try XCTUnwrap(RemoteHub.threads([try message("2027-01-15T08:00:01.000Z", "worker", "builder")]).first)
        let problem = await model.sendHubReply(thread, text: "anyone?")
        let shown = try XCTUnwrap(problem)
        XCTAssertTrue(shown.contains("builder"), shown)
        XCTAssertFalse(shown.contains("worker"), shown)
    }

    @MainActor
    func testARetryCarriesTheGivenClientID() async throws {
        // A delivered reply re-reads the hub (GET, no body): only the POST carries the clientID.
        let writer = client(response: ["delivered": ["worker"], "failed": [String]()]) { request, body in
            guard request.line.hasPrefix("POST ") else { return }
            XCTAssertEqual(body["clientID"] as? String, "retry-0001")
        }
        let model = try model(client: writer)
        let thread = try XCTUnwrap(RemoteHub.threads([try message("2027-01-15T08:00:01.000Z", "worker", "builder")]).first)
        let outcome = await model.hubReply(thread, text: "again", clientID: "retry-0001")
        XCTAssertTrue(outcome.deliveredAny)
    }
    #endif
}
