import XCTest
import UIKit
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
        XCTAssertEqual(ChatQueue.load(from: url, now: Date(timeIntervalSince1970: 1_800_000_000)), queue)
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

    func testAppMessagesParseAsAppsNotTheController() throws {
        let message = try XCTUnwrap(RemoteChatMessage(["id": "c2", "from": "app", "text": "Build is green", "source": "app:Builder"]))
        XCTAssertTrue(message.isApp)
        XCTAssertFalse(message.isController)
        XCTAssertTrue(message.isIncoming)
        XCTAssertEqual(message.appName, "Builder")
        XCTAssertNil(RemoteChatMessage(["id": "c3", "from": "owner", "text": "x", "source": "app:Builder"])?.source,
                     "only app messages keep a source")
    }

    func testAppMessageDoesNotMarkOwnerMessagesRead() {
        let model = fakeModel(screen: nil)
        model.received(RemoteChatMessage(id: "a300", from: "owner", ts: "", text: "new"), cursor: "9")
        model.received(RemoteChatMessage(id: "c10", from: "app", ts: "", text: "from an app"), cursor: "10")
        XCTAssertEqual(model.messages.first { $0.id == "a300" }?.state, "sent")
    }
}

final class RemoteAttachmentTests: XCTestCase {
    func testLimitsAndBubbleModel() throws {
        XCTAssertTrue(RemoteAttachment.accepts(size: 50 * 1024 * 1024))
        XCTAssertFalse(RemoteAttachment.accepts(size: 50 * 1024 * 1024 + 1))
        XCTAssertFalse(RemoteAttachment.accepts(size: -1))
        let message = try XCTUnwrap(RemoteChatMessage(["id": "a1", "from": "owner", "text": "", "attachment": ["name": "photo.heic", "type": "image/heic", "size": 12]]))
        XCTAssertEqual(message.attachment?.icon, "photo")
        XCTAssertEqual(message.attachment?.name, "photo.heic")
        XCTAssertFalse(message.attachment?.sizeLabel.isEmpty ?? true)
        XCTAssertEqual(RemoteHTTP.responseTimeout(for: Data("POST /v1/chat/files HTTP/1.1\r\n".utf8)), 130)
        XCTAssertEqual(RemoteHTTP.responseTimeout(for: Data("POST /v1/chat/messages HTTP/1.1\r\n".utf8)), 15)
    }

    func testAttachmentQueuePersistenceSuccessAndExpiry() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("attachment-\(UUID().uuidString)/queue.json")
        let now = Date()
        var queue = ChatQueue()
        XCTAssertTrue(queue.addFile(name: "x.txt", type: "text/plain", data: Data("hello".utf8), text: "caption", now: now, clientID: "file-0001"))
        queue.save(to: url)
        var loaded = ChatQueue.load(from: url, now: now)
        XCTAssertEqual(loaded, queue)
        XCTAssertEqual(loaded.items.first?.fileData, Data("hello".utf8))
        loaded.sent("file-0001")
        loaded.save(to: url)
        XCTAssertTrue(ChatQueue.load(from: url, now: now).items.isEmpty)
        queue.save(to: url)
        XCTAssertTrue(ChatQueue.load(from: url, now: now.addingTimeInterval(ChatQueue.staleAfter)).items.isEmpty)
        XCTAssertTrue(ChatQueue.load(from: url, now: now).items.isEmpty)
    }

    func testTotalQueueBudget() {
        var queue = ChatQueue()
        let data = Data(repeating: 120, count: RemoteAttachment.maxSize)
        let now = Date()
        for _ in 0..<4 { XCTAssertTrue(queue.addFile(name: "x.txt", type: "text/plain", data: data, text: "", now: now)) }
        XCTAssertFalse(queue.addFile(name: "x.txt", type: "text/plain", data: Data([120]), text: "", now: now))
        queue.expireFiles(now: now.addingTimeInterval(ChatQueue.staleAfter))
        XCTAssertTrue(queue.items.isEmpty)
    }
}

extension RemoteAttachmentTests {
    func testFileRequestContainsOnlyProtocolKeysAndUnchangedHEICBytes() throws {
        var queue = ChatQueue()
        let original = Data([0, 0, 0, 24]) + Data("ftypheic".utf8)
        XCTAssertTrue(queue.addFile(name: "photo.heic", type: "image/heic", data: original, text: "", now: Date(), clientID: "request-0001"))
        let body = try XCTUnwrap(queue.items.first).filePayload()
        XCTAssertEqual(Set(body.keys), ["name", "type", "data", "text", "clientID"])
        XCTAssertEqual(body["type"] as? String, "image/heic")
        XCTAssertEqual(Data(base64Encoded: try XCTUnwrap(body["data"] as? String)), original)
        XCTAssertNil(body["replyTo"])
        XCTAssertNil(body["file"])
    }
}

/// The send state machine: pending → failed after the timeout or a send error → 재시도 / 삭제, and no sending
/// while the Mac is not connected.
final class ChatSendStateTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testPendingMessageFailsAfterTheTimeoutAndLeavesTheSendList() {
        var queue = ChatQueue()
        _ = queue.add(text: "앱으로 왔다", replyTo: nil, now: start, clientID: "c1")
        XCTAssertNil(queue.nextTimeout(), "not picked for sending yet")
        XCTAssertNotNil(queue.begin("c1", now: start))
        XCTAssertEqual(queue.nextTimeout(), start.addingTimeInterval(ChatQueue.sendTimeout))

        XCTAssertFalse(queue.failTimedOut(now: start.addingTimeInterval(ChatQueue.sendTimeout - 1)))
        XCTAssertEqual(queue.due(now: start.addingTimeInterval(ChatQueue.sendTimeout - 1)).map(\.clientID), ["c1"])

        let late = start.addingTimeInterval(ChatQueue.sendTimeout)
        XCTAssertTrue(queue.failTimedOut(now: late))
        XCTAssertTrue(queue.items[0].failed)
        XCTAssertEqual(queue.items[0].failReason, .timeout)
        XCTAssertEqual(queue.due(now: late), [])
        XCTAssertEqual(queue.stale(now: late).map(\.clientID), ["c1"])
        XCTAssertNil(queue.nextTimeout())
        // Already failed: nothing changes on the next check.
        XCTAssertFalse(queue.failTimedOut(now: late.addingTimeInterval(1)))
    }

    func testSendErrorFailsOnlyThatMessage() {
        var queue = ChatQueue()
        _ = queue.add(text: "a", replyTo: nil, now: start, clientID: "c1")
        _ = queue.add(text: "b", replyTo: nil, now: start, clientID: "c2")
        queue.fail("c1", now: start)
        XCTAssertEqual(queue.items[0].failReason, .rejected)
        XCTAssertEqual(queue.due(now: start).map(\.clientID), ["c2"])
        XCTAssertEqual(queue.stale(now: start).map(\.clientID), ["c1"])
    }

    func testRetryMakesTheSameMessagePendingAgainAndDeleteIsLocal() {
        var queue = ChatQueue()
        _ = queue.add(text: "a", replyTo: "r1", now: start, clientID: "c1")
        _ = queue.begin("c1", now: start)
        let late = start.addingTimeInterval(ChatQueue.sendTimeout + 5)
        queue.failTimedOut(now: late)

        queue.renew("c1", now: late)
        XCTAssertFalse(queue.items[0].failed)
        XCTAssertEqual(queue.due(now: late).map(\.clientID), ["c1"], "same clientID, so the Mac keeps one copy")
        XCTAssertEqual(queue.items[0].replyTo, "r1")
        XCTAssertNil(queue.items[0].attemptedAt, "the timeout starts again when the retry is picked")
        _ = queue.begin("c1", now: late)
        XCTAssertEqual(queue.nextTimeout(), late.addingTimeInterval(ChatQueue.sendTimeout))

        queue.fail("c1", now: late)
        queue.sent("c1")
        XCTAssertTrue(queue.items.isEmpty)
    }

    func testLoadingShowsAnInterruptedSendFailedAndKeepsUnsentOnesQueued() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("send-\(UUID().uuidString)/chat-queue.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var queue = ChatQueue()
        _ = queue.add(text: "a", replyTo: nil, now: start, clientID: "c1")
        _ = queue.add(text: "b", replyTo: nil, now: start, clientID: "c2")
        _ = queue.begin("c1", now: start)
        queue.save(to: url)
        let later = start.addingTimeInterval(ChatQueue.sendTimeout + 1)
        let loaded = ChatQueue.load(from: url, now: later)
        XCTAssertEqual(loaded.stale(now: later).map(\.clientID), ["c1"], "the app closed mid-send: not 보내는 중 again")
        XCTAssertEqual(loaded.due(now: later).map(\.clientID), ["c2"], "never tried: still goes out on reconnect")
    }

    func testQueueSavedBeforeTheFailedFieldStillLoads() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-\(UUID().uuidString)/chat-queue.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacy = #"[{"clientID":"c1","text":"hi","createdAt":\#(start.timeIntervalSinceReferenceDate)}]"#
        try Data(legacy.utf8).write(to: url)
        let loaded = ChatQueue.load(from: url, now: start)
        XCTAssertEqual(loaded.items.map(\.clientID), ["c1"])
        XCTAssertFalse(loaded.items[0].failed)
    }
}

/// Review fixes: the timeout runs per attempt, only the current attempt decides, and timed-out items
/// go out again on reconnect.
final class ChatAttemptTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testItemQueuedBehindASlowSendIsNotFailed() {
        var queue = ChatQueue()
        _ = queue.add(text: "slow", replyTo: nil, now: start, clientID: "c1")
        _ = queue.add(text: "next", replyTo: nil, now: start, clientID: "c2")
        _ = queue.begin("c1", now: start)
        let late = start.addingTimeInterval(ChatQueue.sendTimeout + 30)
        queue.failTimedOut(now: late)
        XCTAssertTrue(queue.items[0].failed)
        XCTAssertFalse(queue.items[1].failed, "never sent, so it cannot time out")
        XCTAssertEqual(queue.due(now: late).map(\.clientID), ["c2"])
    }

    func testTimeoutCountsFromTheAttemptNotFromQueueing() {
        var queue = ChatQueue()
        _ = queue.add(text: "a", replyTo: nil, now: start, clientID: "c1")
        let picked = start.addingTimeInterval(600)
        _ = queue.begin("c1", now: picked)
        XCTAssertEqual(queue.items[0].attemptedAt, picked)
        XCTAssertFalse(queue.failTimedOut(now: picked.addingTimeInterval(ChatQueue.sendTimeout - 1)))
        XCTAssertTrue(queue.failTimedOut(now: picked.addingTimeInterval(ChatQueue.sendTimeout)))
    }

    func testAttachmentTimeoutGrowsWithItsSize() {
        var queue = ChatQueue()
        let data = Data(repeating: 1, count: 5_000_000)
        XCTAssertTrue(queue.addFile(name: "big.pdf", type: "application/pdf", data: data, text: "", now: start, clientID: "f1"))
        _ = queue.begin("f1", now: start)
        let limit = ChatQueue.sendTimeout + 50
        XCTAssertEqual(ChatQueue.timeout(for: queue.items[0]), limit)
        XCTAssertEqual(queue.nextTimeout(), start.addingTimeInterval(limit))
        XCTAssertFalse(queue.failTimedOut(now: start.addingTimeInterval(ChatQueue.sendTimeout + 1)), "still uploading")
        XCTAssertTrue(queue.failTimedOut(now: start.addingTimeInterval(limit)))
    }

    func testLateResultOfAnOldAttemptDoesNotChangeTheRetry() throws {
        var queue = ChatQueue()
        _ = queue.add(text: "a", replyTo: nil, now: start, clientID: "c1")
        let first = try XCTUnwrap(queue.begin("c1", now: start))
        let late = start.addingTimeInterval(ChatQueue.sendTimeout)
        queue.failTimedOut(now: late)
        queue.renew("c1", now: late)
        let second = try XCTUnwrap(queue.begin("c1", now: late))
        XCTAssertNotEqual(first, second)

        queue.fail("c1", attempt: first, reason: .rejected, now: late.addingTimeInterval(1))
        XCTAssertFalse(queue.items[0].failed, "the first attempt's late failure is ignored")
        XCTAssertEqual(queue.items[0].attemptedAt, late)

        queue.fail("c1", attempt: second, reason: .rejected, now: late.addingTimeInterval(2))
        XCTAssertTrue(queue.items[0].failed)
        XCTAssertEqual(queue.items[0].failReason, .rejected)
    }

    func testOneTapRenewsTimedOutItemsButNotRejectedOrDayOldOnes() throws {
        var queue = ChatQueue()
        _ = queue.add(text: "old", replyTo: nil, now: start, clientID: "c0")
        _ = queue.begin("c0", now: start)
        queue.failTimedOut(now: start.addingTimeInterval(ChatQueue.sendTimeout))
        let now = start.addingTimeInterval(ChatQueue.staleAfter + 1)
        _ = queue.add(text: "timed out", replyTo: nil, now: now, clientID: "c1")
        _ = queue.add(text: "refused", replyTo: nil, now: now, clientID: "c2")
        _ = queue.begin("c1", now: now)
        let refused = try XCTUnwrap(queue.begin("c2", now: now))
        queue.fail("c2", attempt: refused, reason: .rejected, now: now)
        queue.failTimedOut(now: now.addingTimeInterval(ChatQueue.sendTimeout))
        XCTAssertEqual(queue.items.map(\.failReason), [.timeout, .timeout, .rejected])
        XCTAssertEqual(queue.resendable(now: now.addingTimeInterval(ChatQueue.sendTimeout + 1)).map(\.clientID), ["c1"],
                       "what the 「다시 보내기」 bar counts")

        XCTAssertTrue(queue.renewTimedOut(now: now.addingTimeInterval(ChatQueue.sendTimeout + 1)))
        XCTAssertFalse(queue.items[1].failed)
        XCTAssertNil(queue.items[1].attemptedAt)
        XCTAssertEqual(queue.items[1].createdAt, now, "keeps its age, so the 24 h limit still applies")
        XCTAssertTrue(queue.items[2].failed, "the Mac refused it: waits for the owner")
        XCTAssertTrue(queue.items[0].failed, "older than a day: waits for the owner")
        XCTAssertFalse(queue.renewTimedOut(now: now.addingTimeInterval(ChatQueue.sendTimeout + 2)))
    }

    func testQueueSavedBeforeTheAttemptFieldsStillLoads() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("legacy2-\(UUID().uuidString)/chat-queue.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let t = start.timeIntervalSinceReferenceDate
        let legacy = #"[{"clientID":"c1","text":"hi","createdAt":\#(t),"failedAt":\#(t)}]"#
        try Data(legacy.utf8).write(to: url)
        var loaded = ChatQueue.load(from: url, now: start)
        XCTAssertTrue(loaded.items[0].failed)
        XCTAssertNil(loaded.items[0].failReason)
        XCTAssertFalse(loaded.renewTimedOut(now: start), "unknown reason: left for the owner")
    }
}

/// Second review: which errors resend on reconnect, a late refusal, bounded attempts and saving.
final class ChatFailureReasonTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testOnlyMaybeNotArrivedErrorsAreTimeouts() {
        XCTAssertEqual(ChatQueue.failReason(RemoteTransportError.unreachable), .timeout)
        XCTAssertEqual(ChatQueue.failReason(RemoteTransportError.closed), .timeout)
        XCTAssertEqual(ChatQueue.failReason(ChatQueue.AttemptTimedOut()), .timeout)
        XCTAssertEqual(ChatQueue.failReason(URLError(.timedOut)), .timeout)
        XCTAssertEqual(ChatQueue.failReason(RemoteClientError.server(status: 503, code: "busy")), .timeout)
        XCTAssertEqual(ChatQueue.failReason(RemoteClientError.malformed), .timeout)

        // Face ID cancelled or failed: never re-prompt on reconnect.
        XCTAssertEqual(ChatQueue.failReason(NSError(domain: "com.apple.LocalAuthentication", code: -2)), .rejected)
        XCTAssertEqual(ChatQueue.failReason(NSError(domain: "CryptoTokenKit", code: -9)), .rejected)
        XCTAssertEqual(ChatQueue.failReason(CancellationError()), .rejected)
        XCTAssertEqual(ChatQueue.failReason(RemoteClientError.server(status: 401, code: "unknown_device")), .rejected)
        XCTAssertEqual(ChatQueue.failReason(RemoteClientError.server(status: 400, code: "bad")), .rejected)
        XCTAssertEqual(ChatQueue.failReason(RemoteClientError.refused(status: 409, code: "busy", reason: "x")), .rejected)
        XCTAssertEqual(ChatQueue.failReason(RemoteClientError.wrongMac), .rejected)
        XCTAssertEqual(ChatQueue.failReason(URLError(.userAuthenticationRequired)), .rejected)
    }

    func testFaceIDFailureIsNotResentOnReconnect() throws {
        var queue = ChatQueue()
        _ = queue.add(text: "a", replyTo: nil, now: start, clientID: "c1")
        let attempt = try XCTUnwrap(queue.begin("c1", now: start))
        let faceID = NSError(domain: "com.apple.LocalAuthentication", code: -2)
        queue.fail("c1", attempt: attempt, reason: ChatQueue.failReason(faceID), now: start)
        XCTAssertFalse(queue.renewTimedOut(now: start.addingTimeInterval(1)))
        XCTAssertTrue(queue.items[0].failed)
    }

    func testLateRefusalReplacesATimeoutForTheSameAttempt() throws {
        var queue = ChatQueue()
        _ = queue.add(text: "a", replyTo: nil, now: start, clientID: "c1")
        let attempt = try XCTUnwrap(queue.begin("c1", now: start))
        let late = start.addingTimeInterval(ChatQueue.sendTimeout)
        queue.failTimedOut(now: late)
        XCTAssertEqual(queue.items[0].failReason, .timeout)

        queue.fail("c1", attempt: attempt, reason: .timeout, now: late.addingTimeInterval(1))
        XCTAssertEqual(queue.items[0].failedAt, late, "a late timeout changes nothing")
        queue.fail("c1", attempt: attempt, reason: .rejected, now: late.addingTimeInterval(2))
        XCTAssertEqual(queue.items[0].failReason, .rejected)
        XCTAssertFalse(queue.renewTimedOut(now: late.addingTimeInterval(3)), "refused: not in the one-tap resend")
    }

    func testUnknownFailReasonDoesNotBreakTheSavedQueue() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reason-\(UUID().uuidString)/chat-queue.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let t = start.timeIntervalSinceReferenceDate
        let saved = #"[{"clientID":"c1","text":"hi","createdAt":\#(t),"failedAt":\#(t),"failReason":"later"},{"clientID":"c2","text":"yo","createdAt":\#(t)}]"#
        try Data(saved.utf8).write(to: url)
        var loaded = ChatQueue.load(from: url, now: start)
        XCTAssertEqual(loaded.items.map(\.clientID), ["c1", "c2"])
        XCTAssertEqual(loaded.items[0].failReason, .unknown)
        XCTAssertFalse(loaded.renewTimedOut(now: start))
    }

    func testBackgroundSaveWritesTheSameFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bg-\(UUID().uuidString)/chat-queue.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var queue = ChatQueue()
        XCTAssertTrue(queue.addFile(name: "x.txt", type: "text/plain", data: Data("hello".utf8), text: "", now: start, clientID: "f1"))
        _ = queue.add(text: "a", replyTo: nil, now: start, clientID: "c1")
        let written = expectation(description: "saved")
        queue.saveInBackground(to: url) { written.fulfill() }
        wait(for: [written], timeout: 5)
        XCTAssertEqual(ChatQueue.load(from: url, now: start), queue)
    }
}

@MainActor
final class ChatDeadlineTests: XCTestCase {
    func testAnAttemptThatNeverEndsTimesOutAndIsAResendableFailure() async {
        do {
            _ = try await ChatQueue.withDeadline(0.05) { () async throws -> Int in
                // Stands in for a Face ID prompt nobody answers: ignores cancellation.
                await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
                return 1
            }
            XCTFail("should time out")
        } catch {
            XCTAssertTrue(error is ChatQueue.AttemptTimedOut)
            XCTAssertEqual(ChatQueue.failReason(error), .timeout)
        }
    }

    func testAFastAttemptReturnsItsResultOrError() async throws {
        let value = try await ChatQueue.withDeadline(5) { 7 }
        XCTAssertEqual(value, 7)
        do {
            _ = try await ChatQueue.withDeadline(5) { () async throws -> Int in throw RemoteClientError.wrongMac }
            XCTFail("should throw")
        } catch {
            XCTAssertEqual(error as? RemoteClientError, .wrongMac)
        }
    }

    func testALateSuccessStillRunsTheOperationsOwnRecording() async throws {
        var recorded = false
        do {
            _ = try await ChatQueue.withDeadline(0.05) { () async throws -> Int in
                try? await Task.sleep(nanoseconds: 300_000_000)
                recorded = true
                return 1
            }
            XCTFail("should time out")
        } catch {
            XCTAssertTrue(error is ChatQueue.AttemptTimedOut)
        }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertTrue(recorded, "the abandoned attempt finishes and records its own success")
    }
}

/// Security review: no send (so no Face ID prompt) without an owner tap, backups, app names.
@MainActor
final class ChatOwnerTapTests: XCTestCase {
    private var files: [URL] = []

    override func tearDown() {
        files.forEach { try? FileManager.default.removeItem(at: $0.deletingLastPathComponent()) }
        super.tearDown()
    }

    /// A real (not fake-data) model whose sends are counted instead of signed, saving to a temp file.
    private func model(sent: @escaping (String) -> Void) -> AppModel {
        let defaults = UserDefaults(suiteName: "owner-tap-\(UUID().uuidString)")!
        let model = AppModel(arguments: defaults)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tap-\(UUID().uuidString)/chat-queue.json")
        files.append(url)
        model.queueFile = url
        model.queue = ChatQueue()
        model.link = .connected
        model.sendChatItem = { item in
            sent(item.clientID)
            return RemoteChatMessage(id: "a-" + item.clientID, from: "owner", ts: "", text: item.text, clientID: item.clientID)
        }
        return model
    }

    func testReconnectNeverSendsTimedOutItemsUntilTheOwnerTaps() async throws {
        var sent: [String] = []
        let model = model { sent.append($0) }
        let now = Date()
        _ = model.queue.add(text: "timed out", replyTo: nil, now: now, clientID: "c1")
        _ = model.queue.add(text: "refused", replyTo: nil, now: now, clientID: "c2")
        _ = model.queue.begin("c1", now: now)
        let refused = try XCTUnwrap(model.queue.begin("c2", now: now))
        model.queue.fail("c2", attempt: refused, reason: .rejected, now: now)
        model.checkSendTimeouts(now: now.addingTimeInterval(ChatQueue.sendTimeout + 1))
        XCTAssertEqual(model.queue.items[0].failReason, .timeout)

        await model.resumeQueueAfterReconnect()
        await model.resumeQueueAfterReconnect()
        XCTAssertEqual(sent, [], "a reconnect never signs and sends a failed item on its own")
        XCTAssertTrue(model.queue.items.allSatisfy(\.failed))

        await model.resendTimedOut()
        XCTAssertEqual(sent, ["c1"], "the owner's tap sends the timed-out one only")
        XCTAssertEqual(model.queue.items.map(\.clientID), ["c2"])
        XCTAssertTrue(model.queue.items[0].failed, "refused: only its own 재시도 sends it")
    }

    func testReconnectStillSendsWhatWasNeverTried() async {
        var sent: [String] = []
        let model = model { sent.append($0) }
        _ = model.queue.add(text: "queued", replyTo: nil, now: Date(), clientID: "c1")
        await model.resumeQueueAfterReconnect()
        XCTAssertEqual(sent, ["c1"])
        XCTAssertTrue(model.queue.items.isEmpty)
    }

    func testOneTapResendWaitsForAConnection() async {
        var sent: [String] = []
        let model = model { sent.append($0) }
        _ = model.queue.add(text: "a", replyTo: nil, now: Date(), clientID: "c1")
        _ = model.queue.begin("c1", now: Date())
        model.checkSendTimeouts(now: Date().addingTimeInterval(ChatQueue.sendTimeout + 1))
        model.link = .unreachable("x")
        await model.resendTimedOut()
        XCTAssertEqual(sent, [])
        XCTAssertTrue(model.queue.items[0].failed)
    }

    func testQueueFileIsExcludedFromBackupOnBothSavePaths() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var queue = ChatQueue()
        _ = queue.add(text: "a", replyTo: nil, now: start, clientID: "c1")
        let sync = FileManager.default.temporaryDirectory.appendingPathComponent("bk-\(UUID().uuidString)/chat-queue.json")
        let background = FileManager.default.temporaryDirectory.appendingPathComponent("bk-\(UUID().uuidString)/chat-queue.json")
        files += [sync, background]
        queue.save(to: sync)
        let written = expectation(description: "saved")
        queue.saveInBackground(to: background) { written.fulfill() }
        wait(for: [written], timeout: 5)
        for url in [sync, background] {
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        }
    }

    func testAppNameIsShortAndFreeOfControlAndBidiCharacters() throws {
        func name(_ source: String) -> String? {
            RemoteChatMessage(["id": "c1", "from": "app", "text": "x", "source": source])?.appName
        }
        XCTAssertEqual(name("app:Builder"), "Builder")
        XCTAssertEqual(name("app:Evil\u{202E}rellortnoc"), "Evilrellortnoc")
        XCTAssertEqual(name("app:\u{2066}A\u{2069}\u{202A}B\u{202C}\u{200B}C"), "ABC")
        XCTAssertEqual(name("app:line\none\rtwo\u{2028}three\u{2029}four\u{0007}"), "lineonetwothreefour")
        XCTAssertEqual(name("app:" + String(repeating: "가", count: 40))?.count, RemoteChatMessage.appNameLimit)
        XCTAssertNil(name("app:\u{202E}\n "), "nothing left to show")
        XCTAssertNil(name("app:"))
    }
}

@MainActor
final class AppModelQueueReviewTests: XCTestCase {
    private func fakeModel() -> AppModel {
        let defaults = UserDefaults(suiteName: "queue-review-\(UUID().uuidString)")!
        defaults.set(true, forKey: "FakeData")
        return AppModel(arguments: defaults)
    }

    func testDeliveredOwnerMessageClearsItsQueuedCopy() throws {
        let model = fakeModel()
        XCTAssertTrue(model.send("hello"))
        XCTAssertTrue(model.send("second"))
        let id = try XCTUnwrap(model.queue.items.first?.clientID)
        _ = model.queue.begin(id, now: Date())
        model.checkSendTimeouts(now: Date().addingTimeInterval(ChatQueue.sendTimeout + 1))
        XCTAssertTrue(model.queue.items[0].failed)

        model.received(RemoteChatMessage(id: "c50", from: "controller", ts: "", text: "x", clientID: id), cursor: nil)
        XCTAssertEqual(model.queue.items.count, 2, "only the owner's own message replaces the copy")
        model.received(RemoteChatMessage(id: "a50", from: "owner", ts: "", text: "hello", clientID: id), cursor: nil)
        XCTAssertEqual(model.queue.items.map(\.text), ["second"])
        XCTAssertTrue(model.messages.contains { $0.id == "a50" })
    }

    func testDeliveredCopiesOnAChatPageClearTheQueue() throws {
        let model = fakeModel()
        XCTAssertTrue(model.send("hello"))
        let id = try XCTUnwrap(model.queue.items.first?.clientID)
        model.dropDelivered([RemoteChatMessage(id: "a51", from: "owner", ts: "", text: "hello", clientID: id)])
        XCTAssertTrue(model.queue.items.isEmpty)
    }

    func testInFlightItemCannotBeDeleted() throws {
        let model = fakeModel()
        XCTAssertTrue(model.send("hello"))
        let id = try XCTUnwrap(model.queue.items.first?.clientID)
        model.inFlight = id
        XCTAssertFalse(model.canDrop(id))
        model.drop(id)
        XCTAssertEqual(model.queue.items.count, 1)
        model.inFlight = nil
        XCTAssertTrue(model.canDrop(id))
        model.drop(id)
        XCTAssertTrue(model.queue.items.isEmpty)
    }
}

@MainActor
final class AppModelSendStateTests: XCTestCase {
    private func fakeModel() -> AppModel {
        let defaults = UserDefaults(suiteName: "send-test-\(UUID().uuidString)")!
        defaults.set(true, forKey: "FakeData")
        return AppModel(arguments: defaults)
    }

    func testSendIsBlockedWhileTheMacIsNotConnected() {
        let model = fakeModel()
        let blocked: [(AppModel.Link, AppModel.SendBlock)] = [
            (.unpaired, .unpaired), (.needsRepair("x"), .needsRepair), (.connecting, .connecting), (.unreachable("x"), .unreachable),
        ]
        for (link, block) in blocked {
            model.link = link
            XCTAssertEqual(model.sendBlock, block)
            XCTAssertFalse(block.hint.isEmpty)
            XCTAssertFalse(model.send("hello"), "\(link)")
            XCTAssertFalse(model.sendFile(name: "a.txt", type: "text/plain", data: Data("a".utf8), caption: ""))
        }
        XCTAssertTrue(model.queue.items.isEmpty, "nothing waits in sending with nowhere to go")

        model.link = .connected
        XCTAssertNil(model.sendBlock)
        XCTAssertTrue(model.send("hello"))
        XCTAssertEqual(model.queue.items.map(\.text), ["hello"])
    }

    func testTimeoutCheckFailsTheMessageAndRetryNeedsAConnection() throws {
        let model = fakeModel()
        XCTAssertTrue(model.send("hello"))
        let id = try XCTUnwrap(model.queue.items.first?.clientID)
        _ = model.queue.begin(id, now: Date())
        model.checkSendTimeouts(now: Date().addingTimeInterval(ChatQueue.sendTimeout + 1))
        XCTAssertTrue(model.queue.items[0].failed)

        model.link = .unreachable("x")
        model.resend(id)
        XCTAssertTrue(model.queue.items[0].failed, "retry waits for a connection")

        model.link = .connected
        model.resend(id)
        XCTAssertFalse(model.queue.items[0].failed)
        XCTAssertEqual(model.queue.items[0].clientID, id)

        model.drop(id)
        XCTAssertTrue(model.queue.items.isEmpty)
    }

    func testTapOutsideKeepsTheKeyboardOnlyForTextInputsAndKeepZones() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 600))
        let field = UITextField(frame: CGRect(x: 10, y: 500, width: 200, height: 40))
        let inner = UIView(frame: field.bounds)
        field.addSubview(inner)
        let editor = UITextView(frame: CGRect(x: 10, y: 100, width: 200, height: 80))
        let zone = UIView(frame: CGRect(x: 0, y: 480, width: 300, height: 120))
        let row = UIView(frame: CGRect(x: 0, y: 200, width: 300, height: 60))
        [zone, field, editor, row].forEach(window.addSubview)

        XCTAssertTrue(KeyboardDismisser.keepsKeyboard(touched: inner, at: CGPoint(x: 20, y: 510), in: window, zones: []))
        XCTAssertTrue(KeyboardDismisser.keepsKeyboard(touched: editor, at: CGPoint(x: 20, y: 110), in: window, zones: []))
        XCTAssertTrue(KeyboardDismisser.keepsKeyboard(touched: zone, at: CGPoint(x: 290, y: 590), in: window, zones: [zone]),
                      "the send button next to the field")
        XCTAssertFalse(KeyboardDismisser.keepsKeyboard(touched: row, at: CGPoint(x: 20, y: 220), in: window, zones: [zone]))
        XCTAssertFalse(KeyboardDismisser.keepsKeyboard(touched: nil, at: CGPoint(x: 20, y: 20), in: window, zones: [zone]))
        zone.isHidden = true
        XCTAssertFalse(KeyboardDismisser.keepsKeyboard(touched: zone, at: CGPoint(x: 290, y: 590), in: window, zones: [zone]))
    }
}
