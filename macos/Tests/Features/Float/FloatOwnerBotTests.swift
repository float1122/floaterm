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

        func perform(_ request: URLRequest, completion: @escaping (Result<(Data, Int), Error>) -> Void) {
            requests.append(request)
            let method = request.url?.lastPathComponent ?? ""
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
        var shown: [FloatTelegram.User] = []
        var answers = [false, true]
        let bot = bot(secrets, transport) { user, answer in
            shown.append(user)
            answer(answers.removeFirst())
        }
        // A malformed token is refused before any request.
        bot.connect(token: "nope")
        #expect(transport.requests.isEmpty)
        #expect(secrets.storedToken == nil)
        transport.updateBatches = [
            // A bare /start and a wrong code are not even shown.
            Self.batch([FloatOwnerBotFilterTests.update(1, chat: 888, from: 888, replyTo: nil, text: "/start"),
                        FloatOwnerBotFilterTests.update(2, chat: 889, from: 889, replyTo: nil, text: "/start AAAAAAAA"),
                        FloatOwnerBotFilterTests.update(3, chat: 777, from: 777, replyTo: nil, text: "/start K7P2QX9M")]),
            Self.batch([FloatOwnerBotFilterTests.update(4, chat: 777, from: 777, replyTo: nil, text: "/start K7P2QX9M"),
                        FloatOwnerBotFilterTests.update(5, chat: 4242, from: 4242, replyTo: nil, text: "/start K7P2QX9M")]),
        ]
        bot.connect(token: FloatOwnerBotFilterTests.token)
        await waitUntil { bot.state != .checking }
        #expect(bot.state == .waitingForStart(bot: "owner_test_bot", code: "K7P2QX9M"))
        await waitUntil { secrets.storedChat != nil }
        #expect(secrets.storedToken == FloatOwnerBotFilterTests.token)
        #expect(transport.calls("getMe").count == 1)
        // The declined sender is not asked about again; the owner is confirmed.
        #expect(shown.map(\.id) == [777, 4242])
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
