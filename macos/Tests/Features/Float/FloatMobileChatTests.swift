import CryptoKit
import Foundation
import Testing
@testable import Ghostty

// Stage 3: chat, owner-hand requests, decision cards and the avatar endpoint (MOBILE-PROTOCOL.md §10.8–10.10).
// Every file here lives in the harness's temp folder; nothing touches the user's inbox or config.

extension MobileHarness {
    func fileBytes(_ url: URL) -> Data? { try? Data(contentsOf: url) }
    var inboxBytes: Data? { fileBytes(chatConfig.inbox) }
    var chatBytes: Data? { fileBytes(chatConfig.chat) }

    func inboxLines() -> [[String: Any]] {
        guard let data = inboxBytes else { return [] }
        return data.split(separator: 0x0A).compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }

    /// Every byte the Mac wrote for this harness (inbox, chat log, ack, decisions, event feed) plus the recorded events.
    func everythingWritten() -> String {
        eventLog.flush()
        var out = ""
        if let names = FileManager.default.enumerator(atPath: dir.path) {
            for case let name as String in names {
                if let data = try? Data(contentsOf: dir.appendingPathComponent(name)) { out += String(decoding: data, as: UTF8.self) }
            }
        }
        for (type, fields) in events.all() { out += type + String(describing: fields) }
        return out
    }
}

struct FloatMobileChatTests {
    static func post(_ h: MobileHarness, _ phone: FakePhone, _ target: String, _ json: [String: Any], key: String = "b")
        -> (status: Int, body: [String: Any]?) {
        let response = h.server.handle(phone.request("POST", target, json: json, key: key, now: h.clock.now), remoteIP: phone.ip).response
        return (response.status, phone.open(response, seq: phone.seq))
    }

    static func get(_ h: MobileHarness, _ phone: FakePhone, _ target: String) -> (status: Int, body: [String: Any]?) {
        FloatMobileScreenTests.get(h, phone, target)
    }

    // MARK: Owner messages reach the inbox only with the biometric key

    @Test func ownerMessageLandsInTheInboxAndTheChatLog() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        // An existing line from another writer (a bot) stays byte for byte; app ids continue after the highest a<n>.
        let botLine = #"{"chat_id":"1","message_id":4021,"text":"from the bot","ts":"2026-01-01T00:00:00.000Z"}"# + "\n"
            + #"{"message_id":"a7","source":"app","text":"older","ts":"2026-01-01T00:00:01.000Z"}"# + "\n"
        try FileManager.default.createDirectory(at: h.dir, withIntermediateDirectories: true)
        try Data(botLine.utf8).write(to: h.chatConfig.inbox)
        let (status, body) = Self.post(h, phone, "/v1/chat/messages", ["text": "안녕 controller", "clientID": "client-0001"])
        #expect(status == 201)
        let message = try #require(body?["message"] as? [String: Any])
        #expect(message["id"] as? String == "a8")
        #expect(message["from"] as? String == "owner")
        #expect(message["state"] as? String == "delivered")
        let inbox = try #require(h.inboxBytes)
        #expect(inbox.prefix(botLine.utf8.count) == Data(botLine.utf8))
        let last = try #require(h.inboxLines().last)
        #expect(last["message_id"] as? String == "a8")
        #expect(last["source"] as? String == "app")
        #expect(last["text"] as? String == "안녕 controller")
        #expect((last["ts"] as? String)?.hasSuffix("Z") == true)
        let mode = try FileManager.default.attributesOfItem(atPath: h.chatConfig.chat.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(h.events.all().contains { $0.0 == "mobile_chat_message" && $0.1["length"] as? Int == 13 })
        // A reply quotes what it answers.
        let reply = Self.post(h, phone, "/v1/chat/messages", ["text": "또", "replyTo": "a8"])
        #expect(reply.status == 201)
        #expect(h.inboxLines().last?["reply_to"] as? String == "a8")
        #expect(h.inboxLines().last?["reply_text"] as? String == "안녕 controller")
    }

    @Test func everyAuthFailureLeavesTheInboxUnchanged() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        #expect(Self.post(h, phone, "/v1/chat/messages", ["text": "first"]).status == 201)
        let before = try #require(h.inboxBytes)
        let chatBefore = h.chatBytes
        func unchanged(_ label: String) {
            #expect(h.inboxBytes == before, "inbox changed: \(label)")
            #expect(h.chatBytes == chatBefore, "chat changed: \(label)")
        }
        func send(_ request: FloatMobileRequest) -> FloatMobileResponse { h.server.handle(request, remoteIP: phone.ip).response }

        // 1. A signature from a key that is not the device's.
        let stranger = P256.Signing.PrivateKey()
        var forged = phone.request("POST", "/v1/chat/messages", json: ["text": "forged"], key: "b", now: h.clock.now)
        forged.headers["x-ft-sig"] = (try stranger.signature(for: Data("x".utf8))).derRepresentation.base64EncodedString()
        #expect(mobileErrorCode(send(forged)) == "bad_signature")
        unchanged("bad signature")
        // The body changed after signing.
        let tampered = phone.request("POST", "/v1/chat/messages", json: ["text": "tampered"], key: "b", now: h.clock.now) { body in
            body[body.startIndex] ^= 1
        }
        #expect(mobileErrorCode(send(tampered)) == "bad_signature")
        unchanged("tampered body")
        // Claims the bio key but is signed with the sign key.
        var mixed = phone.request("POST", "/v1/chat/messages", json: ["text": "mixed"], key: "n", now: h.clock.now)
        mixed.headers["x-ft-key"] = "b"
        #expect(mobileErrorCode(send(mixed)) == "bad_signature")
        unchanged("key class swapped")

        // 2. The read (sign) key used for a write.
        let read = send(phone.request("POST", "/v1/chat/messages", json: ["text": "read key"], key: "n", now: h.clock.now))
        #expect(read.status == 403)
        #expect((phone.open(read, seq: phone.seq)?["error"] as? [String: Any])?["code"] as? String == "biometric_required")
        unchanged("read key")

        // 3. Replay of a request that went through once.
        let once = phone.request("POST", "/v1/chat/messages", json: ["text": "once"], key: "b", now: h.clock.now)
        #expect(send(once).status == 201)
        let afterOnce = try #require(h.inboxBytes)
        let chatAfterOnce = h.chatBytes
        #expect(mobileErrorCode(send(once)) == "replay")
        #expect(h.inboxBytes == afterOnce)
        #expect(h.chatBytes == chatAfterOnce)
        #expect(h.inboxLines().filter { $0["text"] as? String == "once" }.count == 1)

        // 4. A body sealed with the wrong key.
        let realKeys = try #require(phone.keys)
        phone.keys = FloatMobileProtocol.SessionKeys(c2m: SymmetricKey(size: .bits256), m2c: realKeys.m2c, confirm: Data())
        let badSeal = send(phone.request("POST", "/v1/chat/messages", json: ["text": "bad seal"], key: "b", now: h.clock.now))
        phone.keys = realKeys
        #expect(badSeal.status == 400)
        #expect(h.inboxBytes == afterOnce)
    }

    @Test func anExpiredDeviceCannotWrite() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        h.clock.advance(FloatMobileProtocol.deviceLifetime + 1)
        let response = h.server.handle(phone.request("POST", "/v1/chat/messages", json: ["text": "late"], key: "b", now: h.clock.now),
                                       remoteIP: phone.ip).response
        #expect(mobileErrorCode(response) == "device_expired")
        #expect(h.inboxBytes == nil)
        #expect(h.chatBytes == nil)
    }

    @Test func aRevokedDeviceCannotWrite() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        #expect(h.server.revoke(phone.device))
        let response = h.server.handle(phone.request("POST", "/v1/chat/messages", json: ["text": "gone"], key: "b", now: h.clock.now),
                                       remoteIP: phone.ip).response
        #expect(mobileErrorCode(response) == "unknown_device")
        #expect(h.inboxBytes == nil)
        #expect(h.chatBytes == nil)
    }

    @Test func badContentIsRefusedWithoutWriting() {
        let (h, phone) = FloatMobileRequestTests.ready()
        for body: [String: Any] in [["text": ""], ["text": "   \n"], ["text": String(repeating: "x", count: FloatMobileChat.maxText + 1)],
                                    ["text": "hi", "extra": 1], ["text": 5], ["text": "hi", "replyTo": "../x"],
                                    ["text": "hi", "clientID": "short"], ["text": "hi", "replyTo": 3]] {
            #expect(Self.post(h, phone, "/v1/chat/messages", body).status == 400, "\(body)")
        }
        #expect(h.inboxBytes == nil)
        #expect(h.chatBytes == nil)
    }

    @Test func aRepeatedClientIDIsStoredOnce() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let first = Self.post(h, phone, "/v1/chat/messages", ["text": "queued", "clientID": "6F9619FF-8B86-D011"])
        let again = Self.post(h, phone, "/v1/chat/messages", ["text": "queued", "clientID": "6F9619FF-8B86-D011"])
        #expect(first.status == 201)
        #expect(again.status == 200)
        #expect(again.body?["duplicate"] as? Bool == true)
        #expect((again.body?["message"] as? [String: Any])?["id"] as? String == (first.body?["message"] as? [String: Any])?["id"] as? String)
        #expect(h.inboxLines().count == 1)
        // After the 7-day window the same id is a new message.
        h.clock.advance(FloatMobileChat.dedupeWindow + 60)
        _ = mobileOpenSession(h, phone)
        #expect(Self.post(h, phone, "/v1/chat/messages", ["text": "queued", "clientID": "6F9619FF-8B86-D011"]).status == 201)
        #expect(h.inboxLines().count == 2)
    }

    // MARK: Reading, controller replies, ack

    @Test func pagesSearchAndStates() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let chat = try #require(h.server.env.chat)
        #expect(Self.post(h, phone, "/v1/chat/messages", ["text": "Deploy the build"]).status == 201)
        #expect(Self.post(h, phone, "/v1/chat/messages", ["text": "and the docs"]).status == 201)
        let page = Self.get(h, phone, "/v1/chat")
        let messages = try #require(page.body?["messages"] as? [[String: Any]])
        #expect(messages.map { $0["state"] as? String } == ["delivered", "delivered"])
        let cursor = try #require(page.body?["cursor"] as? String)
        // The controller answers: both owner messages read.
        let reply = try FloatChatTools.reply(args: ["text": "on it — deploying", "reply_to": "a1"], isController: true, chat: chat).get()
        #expect(reply.text.hasPrefix("보냈어: c"))
        if case .success = FloatChatTools.reply(args: ["text": "x"], isController: false, chat: chat) { Issue.record("non-controller sent") }
        let after = Self.get(h, phone, "/v1/chat?cursor=\(cursor)")
        let newer = try #require(after.body?["messages"] as? [[String: Any]])
        #expect(newer.count == 1)
        #expect(newer[0]["from"] as? String == "controller")
        #expect(newer[0]["replyTo"] as? String == "a1")
        let all = try #require(Self.get(h, phone, "/v1/chat?limit=10").body?["messages"] as? [[String: Any]])
        #expect(all.prefix(2).map { $0["state"] as? String } == ["read", "read"])
        // Search: case-insensitive, newest first, paged.
        let found = try #require(Self.get(h, phone, "/v1/chat/search?q=DEPLOY&limit=1").body)
        #expect((found["messages"] as? [[String: Any]])?.first?["from"] as? String == "controller")
        #expect(found["more"] as? Bool == true)
        let older = try #require(Self.get(h, phone, "/v1/chat/search?q=deploy&before=\(newer[0]["id"] as! String)").body)
        #expect((older["messages"] as? [[String: Any]])?.map { $0["id"] as? String } == ["a1"])
        #expect(Self.get(h, phone, "/v1/chat/search?q=").status == 400)
        #expect(Self.get(h, phone, "/v1/chat?limit=999").status == 400)
        // The controller's reply never goes to the inbox.
        #expect(h.inboxLines().count == 2)
    }

    @Test func ackOnlyMovesForward() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let chat = try #require(h.server.env.chat)
        _ = chat.postController(text: "one", replyTo: nil)
        h.clock.advance(1)
        let two = try #require(chat.postController(text: "two", replyTo: nil)?["id"] as? String)
        let one = try #require(chat.messages().first?.id)
        // The ack needs only the sign key (it never reaches the inbox).
        #expect(Self.post(h, phone, "/v1/chat/ack", ["upTo": two], key: "n").status == 200)
        #expect(chat.currentAck() == two)
        #expect(Self.post(h, phone, "/v1/chat/ack", ["upTo": one], key: "n").status == 200)
        #expect(chat.currentAck() == two)
        #expect(Self.post(h, phone, "/v1/chat/ack", ["upTo": "c999"], key: "n").status == 404)
        let mode = try FileManager.default.attributesOfItem(atPath: h.chatConfig.ack.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(h.inboxBytes == nil)
    }

    @Test func chatTopicPushesNewMessages() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let chat = try #require(h.server.env.chat)
        let session = try #require(mobileWSSession(h, phone))
        _ = chat.postController(text: "before", replyTo: nil)
        #expect(h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "chat"]), session: session) == .none)
        #expect(h.server.wsTick(session).isEmpty)
        _ = chat.postController(text: "after", replyTo: nil)
        h.clock.advance(1)
        let pushed = h.server.wsTick(session).compactMap { phone.openWS($0) }
        #expect(pushed.count == 1)
        #expect(pushed.first?["t"] as? String == "chat")
        #expect((pushed.first?["message"] as? [String: Any])?["text"] as? String == "after")
        h.clock.advance(1)
        #expect(h.server.wsTick(session).isEmpty)
        // A cursor of 0 replays everything.
        _ = h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "chat", "cursor": "0"]), session: session)
        h.clock.advance(1)
        #expect(h.server.wsTick(session).compactMap { phone.openWS($0) }.count == 2)
    }

    @Test func configPathsRefuseRelativeAndDotDot() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chat-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("mobile-chat.json")
        let defaults = FloatMobileChatConfig(inbox: URL(fileURLWithPath: "/d/inbox"), chat: URL(fileURLWithPath: "/d/chat"),
                                             decisions: URL(fileURLWithPath: "/d/decisions"))
        try Data(#"{"inbox":"~/x/inbox.jsonl","chat":"relative/chat.jsonl","decisions":"/a/../b"}"#.utf8).write(to: file)
        let config = FloatMobileChatConfig.load(from: file, home: "/home/test", defaults: defaults)
        #expect(config.inbox.path == "/home/test/x/inbox.jsonl")
        #expect(config.chat == defaults.chat)
        #expect(config.decisions == defaults.decisions)
        #expect(FloatMobileChatConfig.load(from: dir.appendingPathComponent("missing.json"), defaults: defaults) == defaults)
    }

    @Test func inboxNumberScanFindsTheHighestAppID() {
        #expect(FloatMobileChat.maxInboxNumber(#"{"message_id":"a3"} {"message_id":12} {"message_id":"a11"}"#) == 11)
        #expect(FloatMobileChat.maxInboxNumber("nothing") == 0)
    }
}

// MARK: Owner-hand requests

struct FloatMobileAskTests {
    static let secretCode = "SECRET-CODE-482913"

    final class Box {
        var answers: [FloatOwnerQuestion.Answer] = []
    }

    static func addCard(_ h: MobileHarness, kind: FloatMobileAsks.Kind = .code, box: Box) -> String {
        let spec = FloatMobileAsks.Spec(kind: kind, title: "Sign-in code for example.com", detail: "6 digits", choices: ["Skip"],
                                        takesCode: kind == .code || kind == .captcha, image: Data([0xFF, 0xD8, 0xFF]))
        return h.asks.add(spec, paneID: "P1", sessionName: "build", now: h.clock.now, timeout: 300) { box.answers.append($0) }
    }

    @Test func aCodeGoesToTheWaitingQuestionAndIsNeverWritten() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let box = Box()
        let id = Self.addCard(h, box: box)
        let list = try #require(FloatMobileChatTests.get(h, phone, "/v1/asks").body?["asks"] as? [[String: Any]])
        #expect(list.first?["id"] as? String == id)
        #expect(list.first?["kind"] as? String == "code")
        #expect(list.first?["image"] as? String == Data([0xFF, 0xD8, 0xFF]).base64EncodedString())
        // The sign key cannot answer.
        #expect(FloatMobileChatTests.post(h, phone, "/v1/asks/\(id)/answer", ["code": Self.secretCode], key: "n").status == 403)
        #expect(box.answers.isEmpty)
        let answered = FloatMobileChatTests.post(h, phone, "/v1/asks/\(id)/answer", ["code": Self.secretCode])
        #expect(answered.status == 200)
        #expect(answered.body?["delivered"] as? Bool == true)
        #expect(box.answers == [.typed(Self.secretCode)])
        // First answer wins.
        #expect(FloatMobileChatTests.post(h, phone, "/v1/asks/\(id)/answer", ["code": "000000"]).status == 404)
        #expect(box.answers.count == 1)
        let record = try #require(h.events.all().first { $0.0 == "mobile_ask_answered" })
        #expect(record.1["codeLength"] as? Int == Self.secretCode.count)
        #expect(record.1["kind"] as? String == "code")
        // A CAPTCHA reading is treated the same way.
        let captcha = Self.addCard(h, kind: .captcha, box: box)
        #expect(FloatMobileChatTests.post(h, phone, "/v1/asks/\(captcha)/answer", ["code": "CAPTCHA-ANSWER-77Q"]).status == 200)
        let written = h.everythingWritten()
        #expect(!written.contains(Self.secretCode))
        #expect(!written.contains("482913"))
        #expect(!written.contains("CAPTCHA-ANSWER-77Q"))
        #expect(h.inboxBytes == nil)
        #expect(h.chatBytes == nil)
    }

    @Test func choicesCancelAndBadAnswers() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let box = Box()
        let spec = FloatMobileAsks.Spec(kind: .approve, title: "Approve in the other app", detail: "", choices: ["Done", "Couldn't"],
                                        takesCode: false, choiceAnswers: [.typed("done on phone"), nil])
        let id = h.asks.add(spec, paneID: "P1", sessionName: "build", now: h.clock.now, timeout: 300) { box.answers.append($0) }
        #expect(FloatMobileChatTests.post(h, phone, "/v1/asks/\(id)/answer", ["code": "123"]).status == 400)
        #expect(FloatMobileChatTests.post(h, phone, "/v1/asks/\(id)/answer", ["choice": 5]).status == 400)
        #expect(FloatMobileChatTests.post(h, phone, "/v1/asks/\(id)/answer", ["choice": true]).status == 400)
        #expect(FloatMobileChatTests.post(h, phone, "/v1/asks/\(id)/answer", ["choice": 0, "cancel": true]).status == 400)
        #expect(FloatMobileChatTests.post(h, phone, "/v1/asks/zz/answer", ["choice": 0]).status == 400)
        #expect(FloatMobileChatTests.post(h, phone, "/v1/asks/\(id)/answer", ["choice": 0]).status == 200)
        #expect(box.answers == [.typed("done on phone")])
        let other = h.asks.add(spec, paneID: "P1", sessionName: "build", now: h.clock.now, timeout: 300) { box.answers.append($0) }
        #expect(FloatMobileChatTests.post(h, phone, "/v1/asks/\(other)/answer", ["cancel": true]).status == 200)
        #expect(box.answers.last == .dismissed)
        // An expired card is gone.
        let late = h.asks.add(spec, paneID: "P1", sessionName: "build", now: h.clock.now, timeout: 10) { box.answers.append($0) }
        h.clock.advance(11)
        #expect(FloatMobileChatTests.post(h, phone, "/v1/asks/\(late)/answer", ["choice": 1]).status == 404)
        #expect(box.answers.count == 2)
    }

    @Test func asksTopicSendsTheListWhenItChanges() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let session = try #require(mobileWSSession(h, phone))
        let first = try #require(phone.openWS(h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "asks"]), session: session)))
        #expect(first["t"] as? String == "asks")
        #expect((first["asks"] as? [Any])?.isEmpty == true)
        h.clock.advance(1)
        #expect(h.server.wsTick(session).isEmpty)
        let id = Self.addCard(h, box: Box())
        h.clock.advance(1)
        let pushed = h.server.wsTick(session).compactMap { phone.openWS($0) }
        #expect(((pushed.first?["asks"] as? [[String: Any]])?.first?["id"] as? String) == id)
        h.asks.remove(id)
        h.clock.advance(1)
        #expect((h.server.wsTick(session).compactMap { phone.openWS($0) }.first?["asks"] as? [Any])?.isEmpty == true)
    }

    @Test func replyParsingAndSpecMapping() {
        #expect(FloatMobileAsks.Reply.parse(["code": " 1234 "]) == .code("1234"))
        #expect(FloatMobileAsks.Reply.parse(["code": ""]) == nil)
        #expect(FloatMobileAsks.Reply.parse(["code": "a\u{0007}"]) == nil)
        #expect(FloatMobileAsks.Reply.parse(["choice": 2]) == .choice(2))
        #expect(FloatMobileAsks.Reply.parse(["choice": 1.5]) == nil)
        #expect(FloatMobileAsks.Reply.parse(["cancel": false]) == nil)
        #expect(FloatMobileAsks.Reply.parse([:]) == nil)
        #expect(FloatMobileAsks.Reply.code("123456").recordFields["codeLength"] as? Int == 6)
        #expect(FloatMobileAsks.Reply.code("123456").recordFields.values.allSatisfy { !String(describing: $0).contains("123456") })
        let prompt = FloatMobileAsks.Spec(kind: .prompt, title: "", detail: "", choices: ["1. Yes", "2. No"], takesCode: false)
        #expect(prompt.answer(for: .choice(1)) == .button(1))
        #expect(prompt.answer(for: .code("x")) == nil)
        #expect(prompt.answer(for: .cancel) == .dismissed)
        // The browser question's phone card: Skip maps to the sheet's second button.
        let page = FloatOwnerAsk.mobileSpec(kind: .code, question: "6 digits", host: "example.com", png: Data())
        #expect(page.takesCode)
        #expect(page.answer(for: .choice(0)) == .button(1))
        #expect(page.answer(for: .code("1")) == .typed("1"))
        let approve = FloatOwnerAsk.mobileSpec(kind: .approve, question: "approve", host: nil, png: Data())
        #expect(!approve.takesCode)
        if case .typed = approve.answer(for: .choice(0)) {} else { Issue.record("approve done is not a typed answer") }
    }
}

// MARK: Decision cards

struct FloatMobileDecisionTests {
    static func addCard(_ h: MobileHarness, id: String = "d4") throws {
        let line: [String: Any] = ["id": id, "title": "Ship the release today?", "from": "release",
                                   "options": [["id": "a", "label": "Ship now"], ["id": "b", "label": "Wait a day"]],
                                   "recommend": "a", "createdAt": "2027-01-15T00:00:00Z"]
        try FileManager.default.createDirectory(at: h.dir, withIntermediateDirectories: true)
        #expect(FloatMobileChat.appendLine(line, to: h.chatConfig.decisions))
    }

    @Test func concurrentDecisionAnswersLandOnlyOnce() throws {
        let h = MobileHarness.make()
        try Self.addCard(h)
        let chat = try #require(h.server.env.chat)
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            _ = FloatMobileDecisions.answer(id: "d4", option: index.isMultiple(of: 2) ? "a" : "b", note: nil,
                                            file: h.chatConfig.decisions, chat: chat)
        }
        #expect(h.inboxLines().count == 1)
        #expect(chat.messages().count == 1)
        let data = try Data(contentsOf: h.chatConfig.decisions)
        let answers = data.split(separator: 0x0A).compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            .filter { $0["answer"] as? String == "d4" }
        #expect(answers.count == 1)
    }

    @Test func failedOwnerPostLeavesDecisionUnanswered() throws {
        for blockInbox in [true, false] {
            let h = MobileHarness.make()
            try Self.addCard(h)
            // A directory at the file path deterministically fails the write, even for privileged test hosts.
            let blocked = blockInbox ? h.chatConfig.inbox : h.chatConfig.chat
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
            let chat = try #require(h.server.env.chat)
            #expect(FloatMobileDecisions.answer(id: "d4", option: "a", note: nil,
                                                file: h.chatConfig.decisions, chat: chat) == .failed)
            #expect(FloatMobileDecisions.cards(file: h.chatConfig.decisions).first?.answer == nil)
        }
    }

    @Test func anAnswerIsRecordedAndReachesTheController() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        try Self.addCard(h)
        let open = try #require(FloatMobileChatTests.get(h, phone, "/v1/decisions").body?["decisions"] as? [[String: Any]])
        #expect(open.count == 1)
        #expect((open.first?["options"] as? [[String: Any]])?.count == 2)
        #expect(FloatMobileChatTests.post(h, phone, "/v1/decisions/d4/answer", ["option": "b"], key: "n").status == 403)
        #expect(FloatMobileChatTests.post(h, phone, "/v1/decisions/d4/answer", ["option": "z"]).status == 400)
        #expect(h.inboxBytes == nil)
        let answered = FloatMobileChatTests.post(h, phone, "/v1/decisions/d4/answer", ["option": "b", "note": "after QA"])
        #expect(answered.status == 200)
        let text = try #require(h.inboxLines().last?["text"] as? String)
        #expect(text.contains("d4") && text.contains("b. Wait a day") && text.contains("after QA"))
        #expect(h.inboxLines().last?["source"] as? String == "app")
        #expect((FloatMobileChatTests.get(h, phone, "/v1/decisions").body?["decisions"] as? [Any])?.isEmpty == true)
        let all = try #require(FloatMobileChatTests.get(h, phone, "/v1/decisions?status=all").body?["decisions"] as? [[String: Any]])
        #expect(all.first?["answer"] as? String == "b")
        #expect(FloatMobileChatTests.post(h, phone, "/v1/decisions/d4/answer", ["option": "a"]).status == 404)
        #expect(h.inboxLines().count == 1)
    }
}

// MARK: Avatar endpoint

struct FloatMobileAvatarEndpointTests {
    @Test func currentAndGenerations() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let empty = try #require(FloatMobileChatTests.get(h, phone, "/v1/avatar").body)
        #expect(empty["current"] is NSNull)
        #expect((empty["generations"] as? [Any])?.isEmpty == true)
        _ = try h.avatars.save(modelID: "model-a", note: "first", shape: FakeAvatar.face).get()
        _ = try h.avatars.save(modelID: "model-b", note: "second", shape: FakeAvatar.face).get()
        let body = try #require(FloatMobileChatTests.get(h, phone, "/v1/avatar").body)
        let current = try #require(body["current"] as? [String: Any])
        #expect(current["gen"] as? Int == 2)
        #expect(current["shape"] is [String: Any])
        let rows = try #require(body["generations"] as? [[String: Any]])
        #expect(rows.map { $0["modelID"] as? String } == ["model-b", "model-a"])
        let one = try #require(FloatMobileChatTests.get(h, phone, "/v1/avatar?gen=1").body?["generation"] as? [String: Any])
        #expect(one["note"] as? String == "first")
        #expect(FloatMobileChatTests.get(h, phone, "/v1/avatar?gen=9").status == 404)
        #expect(FloatMobileChatTests.get(h, phone, "/v1/avatar?gen=x").status == 400)
    }
}


extension FloatMobileChatTests {
    @Test func chatReadsOnlyAppendTailAndResetsAfterTruncateOrRotation() throws {
        let h = MobileHarness.make()
        let chat = try #require(h.server.env.chat)
        #expect(chat.postController(text: "first", replyTo: nil) != nil)
        #expect(chat.messages().map(\.text) == ["first"])
        #expect(chat.fullReads == 1)
        #expect(chat.postController(text: "second", replyTo: nil) != nil)
        #expect(chat.messages().map(\.text) == ["first", "second"])
        #expect(chat.fullReads == 1)
        #expect(chat.tailReads >= 1)
        let handle = try FileHandle(forWritingTo: h.chatConfig.chat)
        try handle.truncate(atOffset: 0)
        try handle.close()
        #expect(chat.messages().isEmpty)
        #expect(chat.fullReads == 2)
        #expect(chat.postController(text: "new", replyTo: nil) != nil)
        #expect(chat.messages().map(\.text) == ["new"])
        try Data((#"{"id":"c9","from":"controller","ts":"2026-01-01T00:00:00Z","text":"rotated"}"# + "\n").utf8)
            .write(to: h.chatConfig.chat, options: .atomic)
        #expect(chat.messages().map(\.text) == ["rotated"])
        #expect(chat.fullReads == 3)
    }

    @Test func chatHTTPPageDropsOldestToStayBelowTransportCap() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let chat = try #require(h.server.env.chat)
        for _ in 0..<80 { #expect(chat.postController(text: String(repeating: "한", count: 4000), replyTo: nil) != nil) }
        let response = h.server.handle(phone.request("GET", "/v1/chat?limit=200", now: h.clock.now), remoteIP: phone.ip).response
        #expect(response.status == 200)
        #expect(response.body.count < 256 * 1024)
        let body = try #require(phone.open(response, seq: phone.seq))
        #expect(try JSONSerialization.data(withJSONObject: body).count <= 200 * 1024)
        #expect(body["truncated"] as? Bool == true)
        let rows = try #require(body["messages"] as? [[String: Any]])
        #expect(rows.count < 80)
        #expect(rows.last?["id"] as? String == chat.messages().last?.id)
    }
}


extension FloatMobileChatTests {
    @Test func chatRetainsPartialLineWithoutRereadingIt() throws {
        let h = MobileHarness.make()
        let chat = try #require(h.server.env.chat)
        try FileManager.default.createDirectory(at: h.chatConfig.chat.deletingLastPathComponent(), withIntermediateDirectories: true)
        let prefix = #"{"id":"c1","from":"controller","ts":"2026-01-01T00:00:00Z","text":"partial"}"#
        try Data(prefix.utf8).write(to: h.chatConfig.chat)
        #expect(chat.messages().isEmpty)
        #expect(chat.messages().isEmpty)
        #expect(chat.tailReads == 0)
        let handle = try FileHandle(forWritingTo: h.chatConfig.chat)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n".utf8))
        try handle.close()
        #expect(chat.messages().map(\.text) == ["partial"])
        #expect(chat.fullReads == 1)
        #expect(chat.tailReads == 1)
        #expect(chat.messages().last?.end == UInt64(prefix.utf8.count + 1))
    }
}
