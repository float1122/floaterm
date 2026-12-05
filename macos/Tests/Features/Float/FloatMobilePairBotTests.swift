import CryptoKit
import Foundation
import Testing
@testable import Ghostty

/// The owner-bot approval of a waiting phone pairing: only the owner's reply, in the owner's private chat,
/// to the bot's own question reaches `ownerConfirm`. Fake transport only: nothing reaches Telegram.
@MainActor
struct FloatMobilePairBotTests {
    typealias Fake = FloatOwnerBotRuntimeTests.FakeTransport

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<300 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    private func connectedBot(_ transport: Fake, configured: Bool = true) -> FloatOwnerBot {
        let secrets = FloatOwnerBotRuntimeTests.MemorySecrets()
        if configured {
            secrets.storedToken = FloatOwnerBotFilterTests.token
            secrets.storedChat = FloatOwnerBotFilterTests.owner
        }
        return FloatOwnerBot(secrets: secrets, transport: transport, confirmOwner: { _, answer in answer(false) },
                             pollGap: 0.01, event: { _, _ in })
    }

    /// An open invite and a phone that sent pair/start: one pairing waits for the owner.
    private func waitingPairing() throws -> (MobileHarness, FakePhone) {
        let h = MobileHarness.make()
        _ = h.server.makeInvite()
        let phone = FakePhone()
        #expect(phone.readPairStart(h.server.handle(phone.pairStart(code: "K7P2QX9M"), remoteIP: phone.ip).response,
                                    macKx: h.macKey.publicKey.rawRepresentation))
        _ = try #require(phone.pairing)
        return (h, phone)
    }

    private func reply(_ id: Int64, to question: Int, _ text: String, chat: Int64 = FloatOwnerBotFilterTests.owner) -> String {
        FloatOwnerBotRuntimeTests.batch([FloatOwnerBotFilterTests.update(id, chat: chat, from: chat, replyTo: question, text: text)])
    }

    @Test func digitsAcceptOnlySixAsciiDigits() {
        #expect(FloatMobilePairBot.digits("123456") == "123456")
        #expect(FloatMobilePairBot.digits(" 123 456 ") == "123456")
        #expect(FloatMobilePairBot.digits("123-456") == "123456")
        for bad in ["12345", "1234567", "abcdef", "１２３４５６", "", "123456 ok", "12 34 5"] {
            #expect(FloatMobilePairBot.digits(bad) == nil)
        }
    }

    @Test func theOwnersReplyApprovesAndOtherChatsAreIgnored() async throws {
        let (h, phone) = try waitingPairing()
        let sas = try #require(phone.sas)
        let transport = Fake()
        let bot = connectedBot(transport)
        let pairBot = FloatMobilePairBot(server: h.server, bot: bot, now: { h.clock.now })
        pairBot.sync()
        await waitUntil { transport.calls("sendMessage").count == 1 && bot.isPolling }
        // The question went to the owner chat as message 501 and carries no digits.
        let question = try #require(transport.calls("sendMessage").first.map(transport.json))
        #expect((question["chat_id"] as? NSNumber)?.int64Value == FloatOwnerBotFilterTests.owner)
        #expect((question["text"] as? String)?.contains(sas) == false)
        // It says where the request came from: Tailscale node name, OS and IP.
        #expect((question["text"] as? String)?.contains("node-20 · iOS · 100.64.0.20") == true)
        #expect(pairBot.asked?.pairing == phone.pairing)
        // The right digits from another chat (someone else messaging the bot) do nothing.
        transport.updateBatches = [reply(1, to: 501, sas, chat: 999)]
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(h.server.pendingPairings().first?.ownerSaysSame == nil)
        // Not six digits from the owner: the question stays open, nothing is spent.
        transport.updateBatches = [reply(2, to: 501, "yes")]
        await waitUntil { transport.calls("sendMessage").count == 2 }
        #expect(h.server.pendingPairings().first?.ownerSaysSame == nil)
        #expect(!h.events.types().contains("mobile_pair_failed"))
        // The owner's reply with the digits approves, like the settings tab's 「같아」.
        transport.updateBatches = [reply(3, to: 501, String(sas.prefix(3)) + " " + String(sas.suffix(3)))]
        await waitUntil { h.server.pendingPairings().first?.ownerSaysSame == true }
        #expect(h.server.pendingPairings().first?.ownerSaysSame == true)
        #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 200)
        // The digits never reach the event sink.
        #expect(!String(describing: h.events.all()).contains(sas))
    }

    @Test func theQuestionShowsTheNodeAndNeverTheDigits() {
        let text = FloatMobilePairBot.question(deviceName: "Phone", source: FloatMobileServer.sourceLine(name: "my-iphone", os: "iOS", address: "100.64.0.20"))
        #expect(text.contains("my-iphone · iOS · 100.64.0.20"))
        #expect(text.contains("기기 이름: Phone"))
        #expect(text.range(of: #"\d{6}"#, options: .regularExpression) == nil)
        // A node that is not the phone is visible as such.
        let other = FloatMobilePairBot.question(deviceName: "Phone", source: FloatMobileServer.sourceLine(name: "build-box", os: "linux", address: "100.64.0.31"))
        #expect(other.contains("build-box · linux · 100.64.0.31"))
    }

    @Test func aWrongReplyKeepsTheQuestionOpenThenTheRightOneApproves() async throws {
        let (h, phone) = try waitingPairing()
        let sas = try #require(phone.sas)
        let bad = String(sas.map { $0 == "0" ? "1" : "0" })
        let transport = Fake()
        let bot = connectedBot(transport)
        let pairBot = FloatMobilePairBot(server: h.server, bot: bot, now: { h.clock.now })
        pairBot.sync()
        await waitUntil { transport.calls("sendMessage").count == 1 && bot.isPolling }
        transport.updateBatches = [reply(1, to: 501, bad)]
        await waitUntil { transport.calls("sendMessage").count == 2 }
        let notice = transport.calls("sendMessage").dropFirst().first.map { transport.json($0)["text"] as? String } ?? nil
        #expect(notice?.contains(FloatMobilePairBot.wrongHint(left: FloatMobileServer.maxWrongSAS - 1)) == true)
        #expect(h.server.pendingPairings().first?.ownerSaysSame == nil)
        transport.updateBatches = [reply(2, to: 501, sas)]
        await waitUntil { h.server.pendingPairings().first?.ownerSaysSame == true }
        #expect(h.server.pendingPairings().first?.ownerSaysSame == true)
    }

    @Test func answeringOnTheMacClosesTheBotQuestion() async throws {
        let (h, phone) = try waitingPairing()
        let transport = Fake()
        let bot = connectedBot(transport)
        let pairBot = FloatMobilePairBot(server: h.server, bot: bot, now: { h.clock.now })
        pairBot.sync()
        await waitUntil { pairBot.asked != nil && bot.isPolling }
        #expect(h.server.ownerAnswer(pairing: try #require(phone.pairing), same: true))
        pairBot.sync()
        #expect(pairBot.asked == nil)
        // Asked once per pairing: a later sync does not ask again.
        pairBot.sync()
        #expect(transport.calls("sendMessage").count == 1)
    }

    @Test func noBotMeansNoQuestion() throws {
        let (h, _) = try waitingPairing()
        let transport = Fake()
        let pairBot = FloatMobilePairBot(server: h.server, bot: connectedBot(transport, configured: false), now: { h.clock.now })
        pairBot.sync()
        #expect(pairBot.asked == nil)
        #expect(transport.calls("sendMessage").isEmpty)
    }

    /// No path from a pane, tool or the local API reaches the owner-bot approval.
    @Test func onlyTheAppStartsIt() throws {
        let source = try String(contentsOf: try FloatTestSource.url("macos/Sources/Features/Float/FloatMobilePairBot.swift"), encoding: .utf8)
        #expect(source.contains("guard !bot.usesLink, bot.isConfigured else { return }"))
        #expect(!FloatControllerTools.handles("mobile_pair_bot"))
        let tools = try String(contentsOf: try FloatTestSource.url("macos/Sources/Features/Float/FloatMobileTools.swift"), encoding: .utf8)
        #expect(!tools.contains("ownerConfirm("))
    }
}
