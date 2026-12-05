import AppKit
import Foundation
import Security
import Testing
@testable import Ghostty

/// The owner bot: the app asks the owner through its own Telegram bot and takes only the
/// registered owner's private replies to its own questions.
struct FloatOwnerBotFilterTests {
    static let owner: Int64 = 4242
    static let token = "123456789:AAH-test_token_value_0123456789abcdefXYZ"

    static func update(_ id: Int64, chat: Int64 = owner, chatType: String = "private", from: Int64? = owner,
                       isBot: Bool = false, replyTo: Int? = 77, text: String? = "1", key: String = "message") -> Data {
        var message: [String: Any] = ["message_id": 900 + Int(id), "date": 1_700_000_000,
                                      "chat": ["id": chat, "type": chatType]]
        if let from { message["from"] = ["id": from, "is_bot": isBot, "first_name": "Owner"] }
        if let replyTo { message["reply_to_message"] = ["message_id": replyTo, "date": 1, "chat": ["id": chat, "type": chatType]] }
        if let text { message["text"] = text }
        return try! JSONSerialization.data(withJSONObject: ["update_id": id, key: message])
    }

    static func updates(_ items: [Data]) throws -> [FloatTelegram.Update] {
        let joined = "{\"ok\":true,\"result\":[" + items.map { String(decoding: $0, as: UTF8.self) }.joined(separator: ",") + "]}"
        return try FloatTelegram.decode([FloatTelegram.Update].self, data: Data(joined.utf8), status: 200).get()
    }

    private func answer(_ data: Data, pending: Set<Int> = [77]) throws -> FloatOwnerBotAnswer? {
        let update = try #require(try Self.updates([data]).first)
        return FloatOwnerBotFilter.answer(in: update, ownerID: Self.owner, pending: pending)
    }

    @Test func onlyTheOwnersPrivateReplyToAPendingQuestionIsAccepted() throws {
        #expect(try answer(Self.update(1)) == FloatOwnerBotAnswer(questionMessageID: 77, text: "1"))
        // Wrong chat (someone else's private chat with the bot).
        #expect(try answer(Self.update(2, chat: 999, from: 999)) == nil)
        // Owner's id as chat but another sender (cannot happen in a private chat, still refused).
        #expect(try answer(Self.update(3, from: 999)) == nil)
        // No sender at all.
        #expect(try answer(Self.update(4, from: nil)) == nil)
        // Not a reply.
        #expect(try answer(Self.update(5, replyTo: nil)) == nil)
        // A reply to a message that is not one of our pending questions.
        #expect(try answer(Self.update(6, replyTo: 78)) == nil)
        #expect(try answer(Self.update(6, replyTo: 77), pending: []) == nil)
        // A group or supergroup or channel, even from the owner.
        #expect(try answer(Self.update(7, chatType: "group")) == nil)
        #expect(try answer(Self.update(8, chatType: "supergroup")) == nil)
        #expect(try answer(Self.update(9, chatType: "channel")) == nil)
        // Edited messages are not answers.
        #expect(try answer(Self.update(10, key: "edited_message")) == nil)
        // A bot account, or no text (sticker, photo).
        #expect(try answer(Self.update(11, isBot: true)) == nil)
        #expect(try answer(Self.update(12, text: nil)) == nil)
        #expect(try answer(Self.update(13, text: "   ")) == nil)
    }

    @Test func replyTextIsKeptAsDataAndCapped() throws {
        let long = String(repeating: "가", count: 10_000)
        let got = try #require(try answer(Self.update(1, text: "  $(rm x); `y` \n")))
        #expect(got.text == "$(rm x); `y`")
        let capped = try #require(try answer(Self.update(2, text: long)))
        #expect(capped.text.count == FloatOwnerBotFilter.maxReplyLength)
    }

    @Test func registrationTakesOnlyAPrivateStartWithTheCodeBeforeItExpires() throws {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let registration = FloatOwnerBotRegistration(code: "K7P2QX9M", startedAt: start)
        #expect(registration.expiresAt == start.addingTimeInterval(FloatOwnerBotRegistration.lifetime))
        #expect(FloatOwnerBotRegistration.lifetime == 600)
        func sender(_ data: Data, at now: Date = start.addingTimeInterval(5)) throws -> Int64? {
            let update = try #require(try Self.updates([data]).first)
            return registration.sender(in: update, now: now)?.id
        }
        #expect(try sender(Self.update(1, chat: 555, from: 555, replyTo: nil, text: "/start K7P2QX9M")) == 555)
        #expect(try sender(Self.update(2, chat: 555, from: 555, replyTo: nil, text: " /start@my_bot  k7p2qx9m ")) == 555)
        // Wrong or missing code, extra words, other commands.
        for text in ["/start", "/start K7P2QX9N", "/start K7P2QX9M now", "/startx K7P2QX9M", "K7P2QX9M", "/start  "] {
            #expect(try sender(Self.update(3, chat: 555, from: 555, replyTo: nil, text: text)) == nil, "\(text)")
        }
        // Expired: the right code after ten minutes is refused.
        #expect(try sender(Self.update(4, chat: 555, from: 555, replyTo: nil, text: "/start K7P2QX9M"),
                           at: registration.expiresAt) == nil)
        #expect(registration.isExpired(now: registration.expiresAt))
        #expect(!registration.isExpired(now: start.addingTimeInterval(599)))
        // Group, bot sender, edited message, chat that is not the sender's own.
        for data in [
            Self.update(5, chat: -100, chatType: "group", from: 555, replyTo: nil, text: "/start K7P2QX9M"),
            Self.update(6, chat: 555, from: 555, isBot: true, replyTo: nil, text: "/start K7P2QX9M"),
            Self.update(7, chat: 555, from: 555, replyTo: nil, text: "/start K7P2QX9M", key: "edited_message"),
            Self.update(8, chat: 556, from: 555, replyTo: nil, text: "/start K7P2QX9M"),
        ] {
            #expect(try sender(data) == nil)
        }
    }

    @Test func registrationCodesAreRandomAndEasyToType() {
        let codes = (0..<20).map { _ in FloatOwnerBotRegistration.makeCode() }
        #expect(Set(codes).count == codes.count)
        for code in codes {
            #expect(code.count == FloatOwnerBotRegistration.codeLength)
            #expect(code.allSatisfy { FloatOwnerBotRegistration.alphabet.contains($0) })
        }
        #expect(!FloatOwnerBotRegistration.alphabet.contains("O") && !FloatOwnerBotRegistration.alphabet.contains("0"))
    }

    @Test func theOwnerConfirmWindowDefaultsToNo() {
        let buttons = FloatOwnerBot.confirmButtons
        #expect(buttons.count == 2)
        // Return presses "No"; "Yes" has no key at all.
        #expect(buttons[0].title.hasPrefix("아니에요"))
        #expect(buttons[0].keyEquivalent == "\r")
        #expect(buttons[1].title.hasPrefix("맞아요"))
        #expect(buttons[1].keyEquivalent.isEmpty)
        #expect(!FloatOwnerBot.isConfirmed(.alertFirstButtonReturn))
        #expect(FloatOwnerBot.isConfirmed(.alertSecondButtonReturn))
        #expect(!FloatOwnerBot.isConfirmed(.abort))
        #expect(FloatSafeAlert.armDelay >= 1)
    }
}

struct FloatOwnerBotProtocolTests {
    @Test func offsetMovesPastEveryUpdateAndNeverBack() throws {
        let updates = try FloatOwnerBotFilterTests.updates([
            FloatOwnerBotFilterTests.update(10),
            FloatOwnerBotFilterTests.update(12, chatType: "group"),
            FloatOwnerBotFilterTests.update(11, key: "edited_message"),
        ])
        #expect(FloatOwnerBotOffset.next(after: nil, updates: updates) == 13)
        #expect(FloatOwnerBotOffset.next(after: 20, updates: updates) == 20)
        #expect(FloatOwnerBotOffset.next(after: 5, updates: []) == 5)
        #expect(FloatOwnerBotOffset.next(after: nil, updates: []) == nil)
    }

    @Test func responsesAreValidatedStrictly() throws {
        func decodeUpdates(_ text: String) -> Result<[FloatTelegram.Update], FloatOwnerBotError> {
            FloatTelegram.decode([FloatTelegram.Update].self, data: Data(text.utf8), status: 200)
        }
        #expect(throws: (any Error).self) { try decodeUpdates(#"{"ok":false,"description":"Unauthorized","error_code":401}"#).get() }
        #expect(throws: (any Error).self) { try decodeUpdates(#"{"ok":true}"#).get() }
        #expect(throws: (any Error).self) { try decodeUpdates(#"{"ok":true,"result":{}}"#).get() }
        #expect(throws: (any Error).self) { try decodeUpdates(#"{"ok":true,"result":[{"update_id":"1"}]}"#).get() }
        #expect(throws: (any Error).self) { try decodeUpdates("not json").get() }
        #expect(throws: (any Error).self) { try decodeUpdates(#"[1,2]"#).get() }
        // An update whose message has an unexpected shape still counts for the offset, without a message.
        let odd = try decodeUpdates(#"{"ok":true,"result":[{"update_id":5,"message":{"message_id":"x"}}]}"#).get()
        #expect(odd.count == 1)
        #expect(odd.first?.updateID == 5)
        #expect(odd.first?.message == nil)
        // Oversized bodies are refused before parsing.
        let huge = Data(repeating: 0x20, count: FloatTelegram.maxResponseBytes + 1)
        #expect(throws: (any Error).self) { try FloatTelegram.decode([FloatTelegram.Update].self, data: huge, status: 200).get() }
        // Rate limited: retry_after is kept.
        let limited = FloatTelegram.decode(Int.self, data: Data(#"{"ok":false,"error_code":429,"parameters":{"retry_after":7}}"#.utf8), status: 429)
        #expect(limited == .failure(.rateLimited(retryAfter: 7)))
        let conflict = FloatTelegram.decode(Int.self, data: Data(#"{"ok":false,"error_code":409,"description":"Conflict"}"#.utf8), status: 409)
        #expect(conflict == .failure(.conflict))
        let unauthorized = FloatTelegram.decode(Int.self, data: Data(#"{"ok":false,"error_code":401}"#.utf8), status: 401)
        #expect(unauthorized == .failure(.unauthorized))
    }

    @Test func requestsGoOnlyToTheBotAPIOverHTTPS() throws {
        let token = FloatOwnerBotFilterTests.token
        let request = try #require(FloatTelegramRequest.make(token: token, method: "sendMessage",
                                                             fields: ["chat_id": 1, "text": "hi"], timeout: 10))
        let url = try #require(request.url)
        #expect(url.scheme == "https")
        #expect(url.host == "api.telegram.org")
        #expect(url.path == "/bot\(token)/sendMessage")
        #expect(request.httpMethod == "POST")
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(!body.contains(token))
        #expect(body.contains("\"text\":\"hi\""))
        // Malformed tokens and methods build nothing (no path tricks).
        for bad in ["", "abc", "123:short", "123456789:AAH/../x_0123456789abcdefghijklmnopq", "123456789:AAH?x=0123456789abcdefghijklmnopqr",
                    " 123456789:AAH-test_token_value_0123456789abcdef"] {
            #expect(FloatTelegramRequest.make(token: bad, method: "getMe", fields: [:], timeout: 10) == nil, "\(bad)")
        }
        #expect(FloatTelegramRequest.make(token: token, method: "../getMe", fields: [:], timeout: 10) == nil)
        let photo = try #require(FloatTelegramRequest.photo(token: token, chatID: 1, caption: "q", png: Data([1, 2, 3])))
        #expect(photo.url?.host == "api.telegram.org")
        #expect(photo.url?.path == "/bot\(token)/sendPhoto")
        #expect(photo.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
        #expect(!String(decoding: try #require(photo.httpBody), as: UTF8.self).contains(token))
    }

    @Test func pendingQuestionsAreTrackedByTheirMessages() {
        var pending = FloatOwnerBotPending()
        let a = UUID(), b = UUID()
        let now = Date(timeIntervalSince1970: 1000)
        pending.add(ask: a, messageIDs: [10, 11], until: now.addingTimeInterval(60))
        pending.add(ask: b, messageIDs: [20], until: now.addingTimeInterval(5))
        #expect(pending.messageIDs == [10, 11, 20])
        #expect(pending.resolve(messageID: 99) == nil)
        // Answering any message of a question closes the whole question.
        #expect(pending.resolve(messageID: 11) == a)
        #expect(pending.messageIDs == [20])
        #expect(pending.resolve(messageID: 10) == nil)
        #expect(pending.expire(now: now.addingTimeInterval(4)) == [])
        #expect(pending.expire(now: now.addingTimeInterval(6)) == [b])
        #expect(pending.isEmpty)
        pending.add(ask: a, messageIDs: [30], until: now.addingTimeInterval(60))
        pending.cancel(ask: a)
        #expect(pending.isEmpty)
        #expect(pending.resolve(messageID: 30) == nil)
    }

    @Test func withoutABotQuestionsStayInTheApp() {
        #expect(FloatOwnerChannels.plan(botConfigured: false, inAppAvailable: true) == .inAppOnly)
        #expect(FloatOwnerChannels.plan(botConfigured: true, inAppAvailable: true) == .inAppAndBot)
        #expect(FloatOwnerChannels.plan(botConfigured: true, inAppAvailable: false) == .botOnly)
        #expect(FloatOwnerChannels.plan(botConfigured: false, inAppAvailable: false) == .none)
        #expect(!FloatOwnerChannels.inAppOnly.usesBot)
        #expect(FloatOwnerChannels.inAppAndBot.usesBot && FloatOwnerChannels.inAppAndBot.usesInApp)
    }

    @Test func sendsAreRateLimited() {
        var limit = FloatOwnerBotRateLimit(limit: 3, window: 60)
        let t0 = Date(timeIntervalSince1970: 0)
        var got: [Bool] = []
        for second in [0.0, 1, 2, 3, 61] { got.append(limit.allow(now: t0.addingTimeInterval(second))) }
        #expect(got == [true, true, true, false, true])
        limit.block(until: t0.addingTimeInterval(100))
        let blocked = limit.allow(now: t0.addingTimeInterval(99))
        let after = limit.allow(now: t0.addingTimeInterval(130))
        #expect(!blocked)
        #expect(after)
    }

    @Test func noToolOrStatusTextCarriesTheToken() {
        let token = FloatOwnerBotFilterTests.token
        let leaky = "request to https://api.telegram.org/bot\(token)/getUpdates failed; token \(token)"
        let otherToken = "987654321:BBx_another-token-value_0123456789abcdef"
        #expect(!FloatOwnerBotText.redact(leaky, token: token).contains(token))
        #expect(!FloatOwnerBotText.redact(leaky, token: nil).contains(token))
        #expect(!FloatOwnerBotText.redact("x \(otherToken) y", token: token).contains(otherToken))
        let errors: [FloatOwnerBotError] = [.network(leaky), .http(500, leaky), .invalidResponse, .unauthorized, .conflict,
                                           .rateLimited(retryAfter: 3), .notConfigured, .badToken, .rateLimitedLocally]
        for error in errors {
            #expect(!FloatOwnerBotText.describe(error).contains(token))
            for channels in [FloatOwnerChannels.inAppOnly, .inAppAndBot, .botOnly, .none] {
                for text in [FloatOwnerBotText.askedPrompt(channels: channels, botError: error),
                             FloatOwnerBotText.askedPage(channels: channels, botError: error, width: 10, height: 10),
                             FloatOwnerBotText.askedConfirm(channels: channels, botError: error)] {
                    #expect(!text.contains(token), "\(text)")
                    #expect(!text.contains("bot123456789"), "\(text)")
                }
            }
        }
        for state in [FloatOwnerBot.State.off, .checking, .waitingForStart(bot: "my_bot", code: "K7P2QX9M"), .connected(bot: "my_bot"),
                      .connected(bot: nil), .failed(leaky)] {
            #expect(!FloatOwnerBotText.status(state).contains(token))
        }
    }
}

/// Runs the app side against a fake Telegram (no network).
@MainActor
struct FloatOwnerBotRuntimeTests {
    final class FakeTransport: FloatOwnerBotTransport, @unchecked Sendable {
        var requests: [URLRequest] = []
        var updateBatches: [String] = []
        var nextMessageID = 500
        var refuseGetMe = false

        func perform(_ request: URLRequest, completion: @escaping (Result<(Data, Int), Error>) -> Void) {
            requests.append(request)
            let method = request.url?.lastPathComponent ?? ""
            if refuseGetMe, method == "getMe" {
                return completion(.success((Data(#"{"ok":false,"error_code":401}"#.utf8), 401)))
            }
            let body: String
            switch method {
            case "getMe":
                body = #"{"ok":true,"result":{"id":1,"is_bot":true,"first_name":"Bot","username":"owner_test_bot"}}"#
            case "sendMessage", "sendPhoto":
                nextMessageID += 1
                body = #"{"ok":true,"result":{"message_id":\#(nextMessageID),"date":1,"chat":{"id":4242,"type":"private"}}}"#
            case "getUpdates":
                body = updateBatches.isEmpty ? #"{"ok":true,"result":[]}"# : updateBatches.removeFirst()
            default:
                body = #"{"ok":false,"error_code":404}"#
            }
            completion(.success((Data(body.utf8), 200)))
        }

        func calls(_ method: String) -> [URLRequest] { requests.filter { $0.url?.lastPathComponent == method } }
        func json(_ request: URLRequest) -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        }
    }

    final class MemorySecrets: FloatOwnerBotSecrets {
        var storedToken: String?
        var storedChat: Int64?
        func token() -> String? { storedToken }
        func setToken(_ token: String) -> Bool { storedToken = token; return true }
        func ownerChatID() -> Int64? { storedChat }
        func setOwnerChatID(_ id: Int64) -> Bool { storedChat = id; return true }
        func clear() { storedToken = nil; storedChat = nil }
    }

    static func batch(_ items: [Data]) -> String {
        "{\"ok\":true,\"result\":[" + items.map { String(decoding: $0, as: UTF8.self) }.joined(separator: ",") + "]}"
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    private func bot(_ secrets: MemorySecrets, _ transport: FakeTransport,
                     confirm: @escaping FloatOwnerBot.ConfirmOwner = { _, answer in answer(true) }) -> FloatOwnerBot {
        FloatOwnerBot(secrets: secrets, transport: transport, confirmOwner: confirm, pollGap: 0.01, makeCode: { "K7P2QX9M" })
    }

    @Test func withoutABotNothingIsSent() {
        let transport = FakeTransport()
        let bot = bot(MemorySecrets(), transport)
        #expect(!bot.isConfigured)
        let id = bot.ask(text: "q", photo: nil, timeout: 60, sent: { _ in }, reply: { _ in })
        #expect(id == nil)
        #expect(transport.requests.isEmpty)
    }

    @Test func theOwnersReplyToTheQuestionIsDeliveredAndOthersAreAcked() async throws {
        let secrets = MemorySecrets()
        secrets.storedToken = FloatOwnerBotFilterTests.token
        secrets.storedChat = 4242
        let transport = FakeTransport()
        let bot = bot(secrets, transport)
        #expect(bot.isConfigured)
        var sent: Result<Void, FloatOwnerBotError>?
        var replies: [String] = []
        let id = bot.ask(text: "[질문] 해도 돼?", photo: nil, timeout: 60, sent: { sent = $0 }, reply: { replies.append($0) })
        #expect(id != nil)
        await waitUntil { sent != nil }
        let send = try #require(transport.calls("sendMessage").first)
        #expect(transport.json(send)["chat_id"] as? Int == 4242)
        #expect(transport.json(send)["text"] as? String == "[질문] 해도 돼?")
        // Question is message 501. A stranger's reply, a group reply, and then the owner's.
        transport.updateBatches = [
            Self.batch([FloatOwnerBotFilterTests.update(30, chat: 9, from: 9, replyTo: 501, text: "예"),
                        FloatOwnerBotFilterTests.update(31, chatType: "group", replyTo: 501, text: "예")]),
            Self.batch([FloatOwnerBotFilterTests.update(32, replyTo: 501, text: "아니")]),
        ]
        await waitUntil { !replies.isEmpty }
        #expect(replies == ["아니"])
        let polls = transport.calls("getUpdates")
        // The ignored updates were acked: the poll after them asks from 32 on.
        let offsets = polls.map { transport.json($0)["offset"] as? Int }
        #expect(offsets.last == 32)
        #expect(offsets.compactMap { $0 }.allSatisfy { $0 == 32 })
        // Answered: polling stops while nothing is pending.
        await waitUntil { !bot.isPolling }
        #expect(!bot.isPolling)
    }

    @Test func cancelledQuestionsIgnoreLateReplies() async throws {
        let secrets = MemorySecrets()
        secrets.storedToken = FloatOwnerBotFilterTests.token
        secrets.storedChat = 4242
        let transport = FakeTransport()
        let bot = bot(secrets, transport)
        var replies: [String] = []
        var sent = false
        let id = try #require(bot.ask(text: "q", photo: nil, timeout: 60, sent: { _ in sent = true }, reply: { replies.append($0) }))
        await waitUntil { sent }
        bot.cancel(id)
        transport.updateBatches = [Self.batch([FloatOwnerBotFilterTests.update(40, replyTo: 501, text: "예")])]
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(replies.isEmpty)
    }

    @Test func registrationAsksInTheAppBeforeStoringTheOwner() async throws {
        let secrets = MemorySecrets()
        let transport = FakeTransport()
        // The in-app question is held open until the test answers it, so every state checked
        // below is one the bot cannot leave on its own (no race with the poll loop).
        let (asked, ask) = AsyncStream.makeStream(of: (user: FloatTelegram.User, answer: (Bool) -> Void).self)
        let bot = bot(secrets, transport) { user, answer in ask.yield((user, answer)) }
        var questions = asked.makeAsyncIterator()
        // A malformed token is refused before any request.
        bot.connect(token: "nope")
        #expect(transport.requests.isEmpty)
        #expect(secrets.storedToken == nil)
        // No updates yet: the bot stays waiting for /start until the test queues them.
        bot.connect(token: FloatOwnerBotFilterTests.token)
        await waitUntil { bot.state != .checking }
        #expect(bot.state == .waitingForStart(bot: "owner_test_bot", code: "K7P2QX9M"))
        #expect(secrets.storedToken == FloatOwnerBotFilterTests.token)
        #expect(transport.calls("getMe").count == 1)
        transport.updateBatches = [
            // A bare /start and a wrong code are not even shown.
            Self.batch([FloatOwnerBotFilterTests.update(1, chat: 888, from: 888, replyTo: nil, text: "/start"),
                        FloatOwnerBotFilterTests.update(2, chat: 889, from: 889, replyTo: nil, text: "/start AAAAAAAA"),
                        FloatOwnerBotFilterTests.update(3, chat: 777, from: 777, replyTo: nil, text: "/start K7P2QX9M")]),
            Self.batch([FloatOwnerBotFilterTests.update(4, chat: 777, from: 777, replyTo: nil, text: "/start K7P2QX9M"),
                        FloatOwnerBotFilterTests.update(5, chat: 4242, from: 4242, replyTo: nil, text: "/start K7P2QX9M")]),
        ]
        // While the app is asking, nothing about the owner is stored.
        let first = try #require(await questions.next())
        #expect(first.user.id == 777)
        #expect(secrets.storedChat == nil)
        #expect(bot.state == .waitingForStart(bot: "owner_test_bot", code: "K7P2QX9M"))
        first.answer(false)
        #expect(secrets.storedChat == nil)
        // The declined sender is not asked about again; the next one is.
        let second = try #require(await questions.next())
        #expect(second.user.id == 4242)
        #expect(secrets.storedChat == nil)
        #expect(bot.state == .waitingForStart(bot: "owner_test_bot", code: "K7P2QX9M"))
        second.answer(true)
        ask.finish()
        #expect(secrets.storedChat == 4242)
        #expect(bot.state == .connected(bot: "owner_test_bot"))
        bot.disconnect()
        #expect(secrets.storedToken == nil && secrets.storedChat == nil)
        #expect(bot.state == .off)
        #expect(!bot.isConfigured)
    }

    @Test func registrationExpiresAfterTenMinutes() async throws {
        let secrets = MemorySecrets()
        let transport = FakeTransport()
        var clock = Date(timeIntervalSince1970: 2_000_000)
        var shown = 0
        let bot = FloatOwnerBot(secrets: secrets, transport: transport, confirmOwner: { _, answer in shown += 1; answer(true) },
                                pollGap: 0.01, now: { clock }, makeCode: { "K7P2QX9M" })
        bot.connect(token: FloatOwnerBotFilterTests.token)
        await waitUntil { bot.state != .checking }
        #expect(bot.state == .waitingForStart(bot: "owner_test_bot", code: "K7P2QX9M"))
        clock = clock.addingTimeInterval(FloatOwnerBotRegistration.lifetime + 1)
        transport.updateBatches = [
            Self.batch([FloatOwnerBotFilterTests.update(1, chat: 4242, from: 4242, replyTo: nil, text: "/start K7P2QX9M")]),
        ]
        await waitUntil { !bot.isPolling }
        #expect(shown == 0)
        #expect(secrets.storedChat == nil)
        #expect(secrets.storedToken == nil)
        guard case .failed = bot.state else {
            Issue.record("expected failed, got \(bot.state)")
            return
        }
        #expect(!bot.isConfigured)
    }
}

/// A message from the owner that is not taken as an answer is never dropped in silence: the owner
/// hears why on Telegram (rate limited), the feed gets a kind and a question id, and strangers get
/// nothing.
@MainActor
struct FloatOwnerBotNoticeTests {
    typealias Fake = FloatOwnerBotRuntimeTests.FakeTransport
    final class Events {
        var items: [(type: String, fields: [String: Any])] = []
        var kinds: [String] { items.filter { $0.type == "owner_reply_not_accepted" }.compactMap { $0.fields["kind"] as? String } }
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<300 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    private func connected(_ transport: Fake, events: Events, now: @escaping () -> Date = Date.init) -> FloatOwnerBot {
        let secrets = FloatOwnerBotRuntimeTests.MemorySecrets()
        secrets.storedToken = FloatOwnerBotFilterTests.token
        secrets.storedChat = FloatOwnerBotFilterTests.owner
        return FloatOwnerBot(secrets: secrets, transport: transport, confirmOwner: { _, answer in answer(false) },
                             pollGap: 0.01, now: now, event: { events.items.append(($0, $1)) })
    }

    /// The bot's messages after the questions (the notices), oldest first.
    private func notices(_ transport: Fake, questions: Int) -> [[String: Any]] {
        transport.calls("sendMessage").dropFirst(questions).map { transport.json($0) }
    }

    private func update(_ id: Int64, replyTo: Int?, text: String?, chat: Int64 = FloatOwnerBotFilterTests.owner,
                        key: String = "message") -> Data {
        FloatOwnerBotFilterTests.update(id, chat: chat, from: chat, replyTo: replyTo, text: text, key: key)
    }

    @Test func verdictsSortEveryOwnerMessage() throws {
        func verdict(_ data: Data, pending: Set<Int> = [77], closed: [Int: FloatOwnerBotMiss] = [:]) throws -> FloatOwnerBotFilter.Verdict {
            let update = try #require(try FloatOwnerBotFilterTests.updates([data]).first)
            return FloatOwnerBotFilter.verdict(in: update, ownerID: FloatOwnerBotFilterTests.owner, pending: pending, closed: { closed[$0] })
        }
        if case .answer(let answer, _) = try verdict(update(1, replyTo: 77, text: " 1 ")) {
            #expect(answer.text == "1")
        } else {
            Issue.record("no answer")
        }
        func kind(_ verdict: FloatOwnerBotFilter.Verdict) -> FloatOwnerBotMiss? {
            if case .missed(let missed) = verdict { return missed.kind }
            return nil
        }
        #expect(kind(try verdict(update(2, replyTo: nil, text: "응"))) == .notReply)
        #expect(kind(try verdict(update(3, replyTo: nil, text: nil))) == .noText)
        #expect(kind(try verdict(update(4, replyTo: 77, text: nil))) == .noText)
        #expect(kind(try verdict(update(5, replyTo: 77, text: "1", key: "edited_message"))) == .edited)
        #expect(kind(try verdict(update(6, replyTo: 12, text: "1"))) == .notQuestion)
        #expect(kind(try verdict(update(7, replyTo: 12, text: "1"), closed: [12: .expired])) == .expired)
        #expect(kind(try verdict(update(8, replyTo: 12, text: "1"), closed: [12: .closed])) == .closed)
        // Strangers, groups and bots are ignored: never answered, never notified.
        #expect(try verdict(update(9, replyTo: 77, text: "1", chat: 9)) == .ignore)
        #expect(try verdict(FloatOwnerBotFilterTests.update(10, chatType: "group", replyTo: nil, text: "x")) == .ignore)
        #expect(try verdict(FloatOwnerBotFilterTests.update(11, isBot: true, replyTo: nil, text: "x")) == .ignore)
        #expect(try verdict(update(12, replyTo: nil, text: "1", chat: 9, key: "edited_message")) == .ignore)
    }

    @Test func everyNoticeSaysWhyAndHowToResend() {
        // .refused carries only the asker's reason (no prefix); checked below.
        for kind in FloatOwnerBotMiss.allCases where kind != .refused {
            let text = FloatOwnerBotText.notice(kind, hint: "번호만 다시 보내 주세요: 1, 2")
            #expect(text.contains("전달 안") || text.contains("받지 않아요") || text.contains("받아요"), "\(kind)")
            #expect(text.hasSuffix("요.") || text.hasSuffix("2"), "\(kind): \(text)")
        }
        #expect(FloatOwnerBotText.notice(.unclear, hint: "번호만 다시 보내 주세요: 1, 2").hasSuffix("1, 2"))
        #expect(FloatOwnerBotText.notice(.notReply).contains("답장(reply)"))
        #expect(FloatOwnerBotText.notice(.expired).contains("시간이 지나"))
        #expect(FloatOwnerBotText.notice(.closed).contains("앱에서 답했거나"))
        // A refused (clear but not allowed) answer: the reason alone, never the unclear-answer prefix.
        #expect(FloatOwnerBotText.notice(.refused, hint: "가려진 내용이 있어서 승인 못 해") == "가려진 내용이 있어서 승인 못 해")
        #expect(!FloatOwnerBotText.notice(.refused).contains("알아듣지"))
        #expect(FloatOwnerBotText.notice(.unclear, hint: "x").hasPrefix("답을 알아듣지 못해서"))
    }

    @Test func aRefusedAnswerTellsOnlyTheReasonAndKeepsTheQuestionOpen() async throws {
        let transport = Fake()
        let events = Events()
        let bot = connected(transport, events: events)
        var replies: [String] = []
        var sent = false
        let check: (String) -> FloatOwnerReplyCheck = { $0 == "1" ? .refuse("가려진 내용이 있어서 승인 못 해") : .accept }
        _ = try #require(bot.askReply(text: "q", photo: nil, timeout: 600, check: check, sent: { _ in sent = true },
                                      reply: { replies.append($0.text) }))
        await waitUntil { sent }
        transport.updateBatches = [Self.batch([update(85, replyTo: 501, text: "1")])]
        await waitUntil { events.kinds == ["refused"] }
        await waitUntil { notices(transport, questions: 1).count == 1 }
        #expect(notices(transport, questions: 1).first?["text"] as? String == "가려진 내용이 있어서 승인 못 해")
        #expect(replies.isEmpty)
        // Still open: a denial goes through.
        transport.updateBatches = [Self.batch([update(86, replyTo: 501, text: "3")])]
        await waitUntil { replies == ["3"] }
        #expect(replies == ["3"])
    }

    @Test func unmatchedOwnerMessagesAreAnsweredAndStrangersAreNot() async throws {
        let transport = Fake()
        let events = Events()
        let bot = connected(transport, events: events)
        var replies: [String] = []
        var sent = false
        _ = try #require(bot.ask(text: "q", photo: nil, timeout: 600, sent: { _ in sent = true }, reply: { replies.append($0) }))
        await waitUntil { sent }
        // The question is message 501.
        transport.updateBatches = [
            Self.batch([update(50, replyTo: nil, text: "예", chat: 9),
                        update(51, replyTo: nil, text: "예"),
                        update(52, replyTo: 501, text: nil),
                        update(53, replyTo: 501, text: "예", key: "edited_message"),
                        update(54, replyTo: 400, text: "예")]),
        ]
        await waitUntil { events.kinds.count == 4 }
        #expect(events.kinds == ["not_reply", "no_text", "edited", "not_question"])
        await waitUntil { notices(transport, questions: 1).count == 4 }
        let sentNotices = notices(transport, questions: 1)
        #expect(sentNotices.count == 4)
        // Only the owner's chat, each threaded under the owner's own message.
        #expect(sentNotices.allSatisfy { $0["chat_id"] as? Int == 4242 })
        #expect(sentNotices.compactMap { ($0["reply_parameters"] as? [String: Any])?["message_id"] as? Int } == [951, 952, 953, 954])
        #expect((sentNotices[0]["text"] as? String)?.contains("답장(reply)으로 다시 보내") == true)
        // The feed carries kinds and ids, never the owner's text.
        for item in events.items { #expect(!item.fields.values.contains { ($0 as? String) == "예" }) }
        #expect(replies.isEmpty)
        #expect(bot.isPolling)
    }

    @Test func noticesAreRateLimited() async throws {
        let transport = Fake()
        let events = Events()
        let bot = connected(transport, events: events)
        var sent = false
        _ = try #require(bot.ask(text: "q", photo: nil, timeout: 600, sent: { _ in sent = true }, reply: { _ in }))
        await waitUntil { sent }
        transport.updateBatches = [Self.batch((60..<70).map { update(Int64($0), replyTo: nil, text: "hi \($0)") })]
        await waitUntil { events.kinds.count == 10 }
        try? await Task.sleep(nanoseconds: 50_000_000)
        // The same kind is told once; every miss is still recorded.
        #expect(notices(transport, questions: 1).count == 1)
        #expect(events.items.filter { $0.fields["notified"] as? Bool == true }.count == 1)
        #expect(events.kinds.count == 10)
    }

    @Test func aRefusedSendDoesNotUseUpTheNoticeKey() {
        var limit = FloatOwnerBotNoticeLimit()
        let now = Date(timeIntervalSince1970: 5_000_000)
        let missed = FloatOwnerBotMissed(kind: .notReply, question: nil, messageID: 1)
        let first = limit.allow(missed, now: now)
        limit.undo(missed)
        // The send was refused elsewhere: the next one may still tell the owner.
        let retried = limit.allow(missed, now: now)
        let repeated = limit.allow(missed, now: now)
        #expect(first)
        #expect(retried)
        #expect(!repeated)
    }

    @Test func aFailedReconnectKeepsTheOpenQuestions() async throws {
        let transport = Fake()
        let events = Events()
        let bot = connected(transport, events: events)
        var lost: [String] = []
        var replies: [String] = []
        var sent = false
        _ = try #require(bot.askReply(text: "q", photo: nil, timeout: 600, sent: { _ in sent = true },
                                      reply: { replies.append($0.text) }, lost: { lost.append($0) }))
        await waitUntil { sent }
        transport.refuseGetMe = true
        bot.connect(token: "987654321:BBH-other_token_value_0123456789abcdefXYZ")
        await waitUntil { if case .failed = bot.state { true } else { false } }
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(lost.isEmpty)
        // The old bot still answers the open question.
        transport.updateBatches = [Self.batch([update(99, replyTo: 501, text: "예")])]
        await waitUntil { !replies.isEmpty }
        #expect(replies == ["예"])
    }

    @Test func aDroppedQuestionHearsItWasClosed() async throws {
        let transport = Fake()
        let events = Events()
        let bot = connected(transport, events: events)
        var sent = 0
        _ = try #require(bot.askReply(text: "q", photo: nil, timeout: 600, sent: { _ in sent += 1 }, reply: { _ in }, lost: { _ in }))
        await waitUntil { sent == 1 }
        // Dropped questions count as closed, so a late reply hears that rather than "not a question".
        bot.disconnect()
        #expect(bot.closedReason(for: 501) == .closed)
    }

    @Test func lateRepliesHearTheQuestionClosedOrExpired() async throws {
        let transport = Fake()
        let events = Events()
        var clock = Date(timeIntervalSince1970: 3_000_000)
        let bot = connected(transport, events: events, now: { clock })
        var sent = 0
        var replies: [String] = []
        // 501 stays open (keeps polling); 502 is answered in the app; 503 expires.
        _ = try #require(bot.ask(text: "keep", photo: nil, timeout: 6000, sent: { _ in sent += 1 }, reply: { replies.append($0) }))
        let inApp = try #require(bot.ask(text: "app", photo: nil, timeout: 6000, sent: { _ in sent += 1 }, reply: { replies.append($0) }))
        _ = try #require(bot.ask(text: "short", photo: nil, timeout: 60, sent: { _ in sent += 1 }, reply: { replies.append($0) }))
        await waitUntil { sent == 3 }
        bot.cancel(inApp)
        clock = clock.addingTimeInterval(61)
        transport.updateBatches = [Self.batch([update(70, replyTo: 502, text: "예"), update(71, replyTo: 503, text: "예")])]
        await waitUntil { events.kinds.count == 2 }
        #expect(events.kinds == ["closed", "expired"])
        #expect(events.items.compactMap { $0.fields["question"] as? Int } == [502, 503])
        await waitUntil { notices(transport, questions: 3).count == 2 }
        let texts = notices(transport, questions: 3).compactMap { $0["text"] as? String }
        #expect(texts.first?.contains("이미 닫혔어요") == true)
        #expect(texts.last?.contains("시간이 지나") == true)
        #expect(replies.isEmpty)
        // A second reply to an answered question says so.
        transport.updateBatches = [Self.batch([update(72, replyTo: 501, text: "1"), update(73, replyTo: 501, text: "2")])]
        await waitUntil { replies == ["1"] }
        _ = bot.ask(text: "more", photo: nil, timeout: 6000, sent: { _ in sent += 1 }, reply: { _ in })
        await waitUntil { events.kinds.count == 3 }
        #expect(events.kinds.last == "answered")
    }

    @Test func anUnclearAnswerKeepsTheQuestionOpenAndAsksAgain() async throws {
        let transport = Fake()
        let events = Events()
        let bot = connected(transport, events: events)
        var replies: [String] = []
        var sent = false
        let check: (String) -> FloatOwnerReplyCheck = { Int($0) != nil ? .accept : .retry("번호만 다시 보내 주세요: 1, 2, 3") }
        _ = try #require(bot.askReply(text: "q", photo: nil, timeout: 600, check: check, sent: { _ in sent = true },
                                      reply: { replies.append($0.text) }))
        await waitUntil { sent }
        transport.updateBatches = [Self.batch([update(80, replyTo: 501, text: "1번 눌러줘")])]
        await waitUntil { events.kinds == ["unclear"] }
        await waitUntil { notices(transport, questions: 1).count == 1 }
        let notice = try #require(notices(transport, questions: 1).first)
        #expect((notice["text"] as? String)?.hasSuffix("번호만 다시 보내 주세요: 1, 2, 3") == true)
        #expect(replies.isEmpty)
        #expect(bot.isPolling)
        // Still open: the clear answer goes through.
        transport.updateBatches = [Self.batch([update(81, replyTo: 501, text: "2")])]
        await waitUntil { replies == ["2"] }
        #expect(replies == ["2"])
    }

    @Test func disconnectingTellsTheAskerInsteadOfDroppingTheQuestion() async throws {
        let transport = Fake()
        let events = Events()
        let bot = connected(transport, events: events)
        var lost: [String] = []
        var sent = 0
        _ = try #require(bot.askReply(text: "q", photo: nil, timeout: 600, sent: { _ in sent += 1 }, reply: { _ in },
                                      lost: { lost.append($0) }))
        await waitUntil { sent == 1 }
        bot.connect(token: FloatOwnerBotFilterTests.token)
        await waitUntil { lost == ["reconnect"] }
        #expect(lost == ["reconnect"])
        bot.disconnect()
        try? await Task.sleep(nanoseconds: 30_000_000)
        // Told once: the reconnect already dropped it.
        #expect(lost == ["reconnect"])
    }

    @Test func anOwnerQuestionWithOnlyTheBotEndsWhenTheBotDropsIt() async throws {
        let transport = Fake()
        let events = Events()
        let bot = connected(transport, events: events)
        var answers: [FloatOwnerQuestion.Answer?] = []
        var asked: FloatOwnerChannels?
        FloatOwnerQuestion.ask(paneID: nil, inApp: .init(title: "t", message: "m", buttons: ["a"]), botText: "q", timeout: 600,
                               bot: bot, asked: { channels, _ in asked = channels }, done: { answers.append($0) })
        await waitUntil { asked != nil }
        #expect(asked == .botOnly)
        bot.disconnect()
        await waitUntil { !answers.isEmpty }
        #expect(answers == [nil])
    }

    @Test func aPermissionQuestionStaysOpenOnAnUnclearAnswer() async throws {
        let transport = Fake()
        let events = Events()
        let bot = connected(transport, events: events)
        let options = [FloatPermissionPrompt.Option(number: 1, label: "Yes"),
                       FloatPermissionPrompt.Option(number: 2, label: "Yes, and don't ask again"),
                       FloatPermissionPrompt.Option(number: 3, label: "No")]
        var answers: [FloatOwnerQuestion.Answer?] = []
        var asked = false
        FloatOwnerQuestion.ask(paneID: nil, inApp: .init(title: "t", message: "m", buttons: ["1"]), botText: "q", timeout: 600, bot: bot,
                               check: { FloatPromptAnswer.replyCheck($0, options: options) },
                               asked: { _, _ in asked = true }, done: { answers.append($0) })
        await waitUntil { asked }
        transport.updateBatches = [Self.batch([update(90, replyTo: 501, text: "1번 눌러줘")])]
        await waitUntil { events.kinds == ["unclear"] }
        await waitUntil { notices(transport, questions: 1).count == 1 }
        #expect((notices(transport, questions: 1).first?["text"] as? String)?.contains("번호만 다시 보내 주세요: 1, 2, 3") == true)
        #expect(answers.isEmpty)
        transport.updateBatches = [Self.batch([update(91, replyTo: 501, text: "3")])]
        await waitUntil { !answers.isEmpty }
        #expect(answers == [.bot("3")])
    }

    @Test func anAssistantConfirmAsksAgainOnUnclearAndDeniesOnNo() async throws {
        let transport = Fake()
        let events = Events()
        let bot = connected(transport, events: events)
        var answers: [FloatOwnerQuestion.Answer?] = []
        var asked = false
        FloatOwnerQuestion.ask(paneID: nil, inApp: FloatAssistantTools.confirmSheet(kind: .send, summary: "메일"), botText: "q",
                               timeout: 600, bot: bot, check: FloatAssistantTools.replyCheck,
                               asked: { _, _ in asked = true }, done: { answers.append($0) })
        await waitUntil { asked }
        transport.updateBatches = [Self.batch([update(95, replyTo: 501, text: "음 글쎄")])]
        await waitUntil { events.kinds == ["unclear"] }
        await waitUntil { notices(transport, questions: 1).count == 1 }
        #expect((notices(transport, questions: 1).first?["text"] as? String)?.hasSuffix(FloatAssistantTools.unclearHint) == true)
        #expect(answers.isEmpty)
        transport.updateBatches = [Self.batch([update(96, replyTo: 501, text: "아니")])]
        await waitUntil { !answers.isEmpty }
        #expect(answers == [.bot("아니")])
        #expect(FloatAssistantTools.plan(answers[0], kind: .send) == .deny)
    }

    static func batch(_ items: [Data]) -> String { FloatOwnerBotRuntimeTests.batch(items) }
}

/// The token and owner chat live in a self-only Keychain item (a throwaway TEST service here).
struct FloatOwnerBotKeychainTests {
    @Test(.enabled(if: FloatKeychainGate.realKeychainAllowed && ProcessInfo.processInfo.environment["FLOATTERM_SKIP_KEYCHAIN_TESTS"] == nil))
    func secretsRoundTripInASelfOnlyItem() throws {
        let service = "do.float.term.owner-bot.test-\(UUID().uuidString)"
        let secrets = FloatKeychainOwnerBotSecrets(service: service)
        defer { secrets.clear() }
        #expect(secrets.token() == nil)
        #expect(secrets.ownerChatID() == nil)
        #expect(secrets.setToken(FloatOwnerBotFilterTests.token))
        #expect(secrets.setOwnerChatID(4242))
        #expect(secrets.token() == FloatOwnerBotFilterTests.token)
        #expect(secrets.ownerChatID() == 4242)
        // Replacing keeps one self-only item.
        #expect(secrets.setOwnerChatID(4343))
        #expect(secrets.ownerChatID() == 4343)
        let item = FloatKeychainSecretStore(service: service, account: FloatKeychainOwnerBotSecrets.tokenAccount, label: "t")
        #expect(FloatKeychainAccessCheck.accessIsTrusted(item.access(), selfApp: FloatKeychainAccessCheck.selfApp))
        secrets.clear()
        #expect(secrets.token() == nil)
        #expect(secrets.ownerChatID() == nil)
        #expect(FloatKeychainOwnerBotSecrets.defaultService != service)
    }
}
