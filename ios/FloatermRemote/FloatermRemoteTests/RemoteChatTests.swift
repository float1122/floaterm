import XCTest
@testable import FloatermRemote

/// Stage 3 on the phone: the offline queue, the card and message models, and the avatar check.
final class ChatQueueTests: XCTestCase {
    func testDueKeepsOrderAndStaleItemsWaitForTheOwner() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var queue = ChatQueue()
        let old = queue.add(text: "old", replyTo: nil, now: start, clientID: "c-old")
        let new = queue.add(text: "new", replyTo: "a1", now: start.addingTimeInterval(ChatQueue.staleAfter), clientID: "c-new")
        let now = start.addingTimeInterval(ChatQueue.staleAfter + 60)
        XCTAssertEqual(queue.due(now: now).map(\.clientID), [new.clientID])
        XCTAssertEqual(queue.stale(now: now).map(\.clientID), [old.clientID])

        // Resend keeps the same clientID so the Mac drops a repeat.
        queue.renew("c-old", now: now)
        XCTAssertEqual(queue.due(now: now).map(\.clientID), ["c-old", "c-new"])
        queue.sent("c-old")
        XCTAssertEqual(queue.items.map(\.clientID), ["c-new"])
        XCTAssertEqual(queue.items.first?.replyTo, "a1")
    }

    func testQueueSurvivesSaveAndLoad() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queue-\(UUID().uuidString)/chat-queue.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var queue = ChatQueue()
        _ = queue.add(text: "hello", replyTo: nil, now: Date(timeIntervalSince1970: 1_800_000_000), clientID: "c1")
        queue.save(to: url)
        XCTAssertEqual(ChatQueue.load(from: url), queue)
        // Junk on disk is an empty queue, not a crash.
        try Data("nope".utf8).write(to: url)
        XCTAssertEqual(ChatQueue.load(from: url).items, [])
    }
}

final class RemoteChatModelTests: XCTestCase {
    func testMessagesParseAndRefuseUnknownSenders() {
        let owner = RemoteChatMessage(["id": "a5", "from": "owner", "text": "hi", "ts": "2027-01-01T00:00:00Z", "clientID": "x", "state": "read"])
        XCTAssertEqual(owner?.isController, false)
        XCTAssertEqual(owner?.state, "read")
        XCTAssertEqual(RemoteChatMessage(["id": "c1", "from": "controller", "text": "ok"])?.isController, true)
        XCTAssertNil(RemoteChatMessage(["id": "z", "from": "someone", "text": "x"]))
        XCTAssertNil(RemoteChatMessage(["id": "z", "from": "owner"]))
    }

    func testAsksAndDecisionsParse() {
        let ask = RemoteAsk(["id": "q1", "kind": "code", "title": "코드", "takesCode": true, "choices": ["a"],
                             "image": Data([1, 2, 3]).base64EncodedString()])
        XCTAssertEqual(ask?.takesCode, true)
        XCTAssertEqual(ask?.image, Data([1, 2, 3]))
        XCTAssertNil(RemoteAsk(["title": "no id"]))

        let decision = RemoteDecision(["id": "d1", "title": "t", "recommend": "b",
                                       "options": [["id": "a", "label": "A"], ["id": "b", "label": "B"], ["bad": 1]]])
        XCTAssertEqual(decision?.options.map(\.id), ["a", "b"])
        XCTAssertEqual(decision?.recommend, "b")
        XCTAssertNil(RemoteDecision(["id": "d2", "title": "t", "options": []]))
    }

    func testAvatarDrawingMustPassTheStrictCheck() {
        XCTAssertEqual(FakeData.avatars.count, 2)
        XCTAssertTrue(FakeData.avatars.allSatisfy { $0.drawing != nil })
        let bad = RemoteAvatar(["gen": 3, "modelID": "m", "shape": ["v": 1, "viewBox": [0, 0, 64, 64],
                                                                     "elements": [["type": "image", "href": "https://example.invalid"]]]])
        XCTAssertNotNil(bad)
        XCTAssertNil(bad?.drawing)
        XCTAssertNil(RemoteAvatar(["modelID": "m"]))
    }

    func testQueryEscapesEverythingButUnreserved() {
        XCTAssertEqual(RemoteClient.query("a b&c=d/한"), "a%20b%26c%3Dd%2F%ED%95%9C")
    }
}

@MainActor
final class AppModelChatTests: XCTestCase {
    private func fakeModel(screen: String?) -> AppModel {
        let defaults = UserDefaults(suiteName: "chat-test-\(UUID().uuidString)")!
        defaults.set(true, forKey: "FakeData")
        if let screen { defaults.set(screen, forKey: "Screen") }
        return AppModel(arguments: defaults)
    }

    func testFakeScreensFillOnlyTheirCards() {
        XCTAssertFalse(fakeModel(screen: "chat").decisions.isEmpty)
        XCTAssertTrue(fakeModel(screen: "chat").asks.isEmpty)
        XCTAssertFalse(fakeModel(screen: "request").asks.isEmpty)
    }

    func testSendQueuesTrimmedTextAndAnsweringRemovesTheCard() async {
        let model = fakeModel(screen: "request")
        model.send("   ")
        XCTAssertTrue(model.queue.items.isEmpty)
        model.send("  hello  ", replyTo: "a101")
        XCTAssertEqual(model.queue.items.map(\.text), ["hello"])
        XCTAssertEqual(model.queue.items.first?.replyTo, "a101")

        let ask = model.asks[0]
        model.answer(ask, code: "123456")
        XCTAssertFalse(model.asks.contains(ask))
        let results = await model.search("테스트")
        XCTAssertEqual(results.count, 1)
    }

    func testControllerMessageMarksOwnerMessagesRead() {
        let model = fakeModel(screen: nil)
        model.received(RemoteChatMessage(id: "a200", from: "owner", ts: "", text: "new"), cursor: "9")
        XCTAssertEqual(model.messages.last?.state, "sent")
        model.received(RemoteChatMessage(id: "c9", from: "controller", ts: "", text: "got it"), cursor: "10")
        XCTAssertTrue(model.messages.filter { !$0.isController }.allSatisfy { $0.state == "read" })
    }
}
