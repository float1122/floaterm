import Foundation
import Testing
@testable import Ghostty

// /ㄱ (or /계정) typed in the phone chat answers with the scrubbed account usage list right away, without going
// through the controller.

struct FloatMobileAccountsReplyTests {
    @Test func recognisesOnlyTheBareCommand() {
        for text in ["/ㄱ", "/계정", "  /계정  ", "/ㄱ\n", "/계정@example_bot"] {
            #expect(FloatMobileAccountsReply.isCommand(text), "\(text)")
        }
        for text in ["ㄱ", "/ㄱㄱ", "/계정 build", "/계정 build 기본", "계정 보여줘", "/accounts", "", "/"] {
            #expect(!FloatMobileAccountsReply.isCommand(text), "\(text)")
        }
    }

    @Test func formatsOneBlockPerLogin() {
        let accounts: [[String: Any]] = [
            ["profileID": "alpha", "remaining5h": 40, "remaining7d": 70,
             "reset5h": "2026-12-18T12:00:00Z", "reset7d": "2026-12-21T15:30:00Z"],
            ["profileID": "default", "remaining5h": 90, "remaining7d": 55,
             "reset5h": "2026-12-18T10:00:00Z", "reset7d": "2026-12-24T00:00:00Z"],
            ["profileID": "work", "remaining5h": NSNull(), "remaining7d": NSNull(), "reset5h": NSNull(), "reset7d": NSNull()],
        ]
        let panes: [[String: Any]] = [
            ["paneID": "AAAAAAAA-1", "profileID": "default", "role": "control-room", "sessionName": NSNull(), "title": "x"],
            ["paneID": "BBBBBBBB-2", "profileID": "alpha", "role": NSNull(), "sessionName": "site", "title": "x"],
            ["paneID": "CCCCCCCC-3", "profileID": "alpha", "role": NSNull(), "sessionName": NSNull(), "title": "✳ mail work"],
            ["paneID": "DDDDDDDD-4", "profileID": "alpha", "role": NSNull(), "sessionName": NSNull(), "title": ""],
        ]
        let text = FloatMobileAccountsReply.format(accounts: accounts, panes: panes, scrub: { $0 })
        #expect(text == """
        기본 5시간 90% · 주간 55% · control-room
        5시간 초기화 12/18(금) 19시
        주간 초기화 12/24(목) 9시

        alpha 5시간 40% · 주간 70% · site mail work 이름 없음
        5시간 초기화 12/18(금) 21시
        주간 초기화 12/22(화) 0시 30분

        work 주간 ?%
        """)
    }

    @Test func replacesEmailAndPathAccountIDsWithTheirSortedRowNumbers() {
        let emailID = "someone" + "@" + "example.invalid"
        let pathID = "profiles/private-login"
        let accounts: [[String: Any]] = [
            ["profileID": pathID, "remaining5h": 10, "remaining7d": 20],
            ["profileID": emailID, "remaining5h": 40, "remaining7d": 70],
        ]

        let text = FloatMobileAccountsReply.format(accounts: accounts, panes: [], scrub: { $0 })

        #expect(text == "계정 1 5시간 40% · 주간 70%\n\n계정 2 5시간 10% · 주간 20%")
        #expect(!text.contains(emailID))
        #expect(!text.contains(pathID))
        #expect(!text.contains("@"))
    }

    @Test func replacesAPathTitleAndAnAtSignRoleWithUnnamedPanes() {
        let path = "~/Users/someone/secret-project"
        let role = "worker" + "@" + "desk"
        let accounts: [[String: Any]] = [["profileID": "p1", "remaining7d": 20]]
        let panes: [[String: Any]] = [
            ["profileID": "p1", "title": "✳ \(path)"],
            ["profileID": "p1", "role": role],
        ]

        let text = FloatMobileAccountsReply.format(accounts: accounts, panes: panes, scrub: { $0 })

        #expect(text == "p1 주간 20% · 이름 없음 이름 없음")
        #expect(!text.contains(path))
        #expect(!text.contains(role))
    }

    @Test func scrubsBothTheAccountAndPaneName() {
        let privateLabel = "private-label"
        let accounts: [[String: Any]] = [["profileID": privateLabel, "remaining7d": 20]]
        let panes: [[String: Any]] = [["profileID": privateLabel, "role": "pane \(privateLabel)"]]

        let text = FloatMobileAccountsReply.format(accounts: accounts, panes: panes, scrub: {
            $0.replacingOccurrences(of: privateLabel, with: "[REDACTED]")
        })

        let mask = FloatMobileText.mask
        #expect(text == "\(mask) 주간 20% · pane \(mask)")
        #expect(!text.contains(privateLabel))
    }

    @Test func anUnnamedPaneDoesNotExposeItsIDPrefix() {
        let accounts: [[String: Any]] = [["profileID": "p1", "remaining7d": 20]]
        let panes: [[String: Any]] = [["profileID": "p1", "paneID": "DDDDDDDD-4"]]

        let text = FloatMobileAccountsReply.format(accounts: accounts, panes: panes, scrub: { $0 })

        #expect(text == "p1 주간 20% · 이름 없음")
        #expect(!text.contains("DDDDDDDD"))
    }

    @Test func manyPanesShowACount() {
        let accounts: [[String: Any]] = [["profileID": "p1", "remaining5h": 10, "remaining7d": 20]]
        let panes: [[String: Any]] = (1...4).map { ["paneID": "PANE000\($0)", "profileID": "p1", "role": "r\($0)"] }
        #expect(FloatMobileAccountsReply.format(accounts: accounts, panes: panes, scrub: { $0 }) == "p1 5시간 10% · 주간 20% · 4개")
    }

    @Test func noAccountsSaysSo() {
        #expect(FloatMobileAccountsReply.format(accounts: [], panes: [], scrub: { $0 }) == "계정 정보가 아직 없어")
    }

    // MARK: Through the phone chat

    @Test func commandIsAnsweredOnTheMacAndSkipsTheController() throws {
        let h = MobileHarness.make { env in env.accountsText = { _ in "기본 5시간 90% · 주간 55%" } }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        let (status, body) = FloatMobileChatTests.post(h, phone, "/v1/chat/messages", ["text": "/ㄱ", "clientID": "client-0001"])
        #expect(status == 201)
        let message = try #require(body?["message"] as? [String: Any])
        let ownerID = try #require(message["id"] as? String)
        #expect(message["from"] as? String == "owner")
        // Nothing for the controller: the inbox stays empty.
        #expect(h.inboxLines().isEmpty)
        // The answer sits in the chat log as an app message replying to the owner's line.
        let lines = String(decoding: try #require(h.chatBytes), as: UTF8.self).split(separator: "\n")
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        let reply = try #require(lines.last)
        #expect(reply["from"] as? String == "app")
        #expect(reply["source"] as? String == "app:accounts")
        #expect(reply["replyTo"] as? String == ownerID)
        #expect(reply["text"] as? String == "기본 5시간 90% · 주간 55%")
        #expect(h.events.all().contains { $0.0 == "mobile_chat_accounts" })
    }

    @Test func accountsCommandScrubsNamesBeforeWritingTheChatLog() throws {
        let privateLabel = "private-label"
        let accountReads = MobileCounter()
        let h = MobileHarness.make { env in
            env.chatAccounts = {
                accountReads.bump()
                return [["profileID": privateLabel, "remaining7d": 20]]
            }
            env.panes = { [["profileID": privateLabel, "role": "pane \(privateLabel)"]] }
        }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        #expect(accountReads.value == 0)
        h.registry.record(origin: "https://example.invalid", value: privateLabel)
        #expect(FloatMobileChatTests.post(h, phone, "/v1/chat/messages", ["text": "/ㄱ"]).status == 201)
        #expect(accountReads.value == 1)

        let log = String(decoding: try #require(h.chatBytes), as: UTF8.self)
        #expect(!log.contains(privateLabel))
        let lastLine = try #require(log.split(separator: "\n").last)
        let reply = try #require(JSONSerialization.jsonObject(with: Data(lastLine.utf8)) as? [String: Any])
        let mask = FloatMobileText.mask
        #expect(reply["source"] as? String == "app:accounts")
        #expect(reply["text"] as? String == "\(mask) 주간 20% · pane \(mask)")
    }

    @Test func withoutAListTheCommandGoesToTheControllerAsBefore() throws {
        let h = MobileHarness.make()
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        #expect(FloatMobileChatTests.post(h, phone, "/v1/chat/messages", ["text": "/ㄱ"]).status == 201)
        #expect(h.inboxLines().last?["text"] as? String == "/ㄱ")
    }

    @Test func aRepeatedClientIDDoesNotComputeTheListAgain() throws {
        let asked = MobileCounter()
        let h = MobileHarness.make { env in env.accountsText = { _ in asked.bump(); return "LIST" } }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        #expect(FloatMobileChatTests.post(h, phone, "/v1/chat/messages", ["text": "/ㄱ", "clientID": "client-0007"]).status == 201)
        let again = FloatMobileChatTests.post(h, phone, "/v1/chat/messages", ["text": "/ㄱ", "clientID": "client-0007"])
        #expect(again.status == 200)
        #expect(again.body?["duplicate"] as? Bool == true)
        #expect(asked.value == 1)
    }

    @Test func aListThatCannotBePostedSendsTheCommandToTheController() throws {
        // An empty list is refused by the chat log (postApp fails): the owner's /ㄱ must still reach someone.
        let h = MobileHarness.make { env in env.accountsText = { _ in "   " } }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        #expect(FloatMobileChatTests.post(h, phone, "/v1/chat/messages", ["text": "/계정"]).status == 201)
        let line = try #require(h.inboxLines().last)
        #expect(line["text"] as? String == "/계정")
        #expect(line["message_id"] as? String != nil)
        #expect(h.events.all().contains { $0.0 == "mobile_chat_accounts" && $0.1["posted"] as? Bool == false })
    }

    @Test func ordinaryTextNeverAsksForTheList() throws {
        let asked = MobileCounter()
        let h = MobileHarness.make { env in env.accountsText = { _ in asked.bump(); return "LIST" } }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        #expect(FloatMobileChatTests.post(h, phone, "/v1/chat/messages", ["text": "계정 사용량 어때"]).status == 201)
        #expect(asked.value == 0)
        #expect(h.inboxLines().last?["text"] as? String == "계정 사용량 어때")
    }
}

final class MobileCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
