import Foundation
import Testing
@testable import Ghostty

// The phone's accounts mini app reads `GET /v1/mini/accounts`. Read grade, answered from data the Mac already holds
// (no collector run, no network), never carries an email, token, key path or raw account id, and records only names.

/// Counts reads of the account and pane sources.
final class MiniSourceSpy {
    private let lock = NSLock()
    private(set) var accountReads = 0
    private(set) var paneReads = 0
    func accounts(_ rows: [[String: Any]]) -> [[String: Any]] { lock.lock(); accountReads += 1; lock.unlock(); return rows }
    func panes(_ rows: [[String: Any]]) -> [[String: Any]] { lock.lock(); paneReads += 1; lock.unlock(); return rows }
}

struct FloatMobileMiniTests {
    /// A token-shaped value built at run time (the leak scanner refuses key-shaped literals).
    static let fakeToken = "sk-" + "ant-" + "oat01-" + "secretvalue"

    // MARK: Routes

    @Test func accountsRouteIsReadGradeAndImplemented() {
        let route = FloatMobileServer.route(method: "GET", path: "/v1/mini/accounts")
        #expect(route?.name == "mini_accounts")
        #expect(route?.grade == .read)
        #expect(route?.implemented == true)
    }

    @Test func noOtherMiniRouteExists() {
        let refused: [(String, String)] = [
            ("POST", "/v1/mini/accounts"), ("DELETE", "/v1/mini/accounts"), ("GET", "/v1/mini/stats"),
            ("GET", "/v1/mini"), ("GET", "/v1/mini/"), ("GET", "/v1/mini/chat"), ("GET", "/v1/mini/panes"),
            ("GET", "/v1/mini/todos"), ("GET", "/v1/mini/accounts/x"),
        ]
        for (method, path) in refused {
            #expect(FloatMobileServer.route(method: method, path: path) == nil, "\(method) \(path)")
        }
    }

    @Test func accountsRefusesAnyQueryWithoutReadingSources() {
        let sources = MiniSourceSpy()
        let h = MobileHarness.make { env in
            env.dashboardAccounts = { sources.accounts([]) }
            env.panes = { sources.panes([]) }
        }
        for target in ["/v1/mini/accounts?", "/v1/mini/accounts?x=1", "/v1/mini/accounts#x"] {
            let answer = FloatMobileMini.answer("mini_accounts", target: target, env: h.server.env)
            #expect(answer.status == 400, "\(target)")
        }
        #expect(sources.accountReads == 0)
        #expect(sources.paneReads == 0)
    }

    @Test func errorBodiesAreFixedCodesWithoutPaths() throws {
        let h = MobileHarness.make()
        let answer = FloatMobileMini.answer("mini_accounts", target: "/v1/mini/accounts?x=/Users/someone/.ssh/id_rsa", env: h.server.env)
        #expect(answer.status == 400)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: answer.body), as: UTF8.self)
        #expect(answer.body as NSDictionary == FloatMobileError.badRequest.body as NSDictionary)
        #expect(!text.contains("/"))
        #expect(!text.contains("Users"))
    }

    // MARK: Accounts

    static let accounts: [[String: Any]] = [
        ["profileID": "alpha", "name": "alpha@example.invalid", "remaining5h": 40, "remaining7d": 70,
         "reset5h": "2026-12-18T12:00:00Z", "reset7d": "2026-12-21T15:30:00Z", "email": "alpha@example.invalid",
         "accountUUID": "3f2504e0-4f89-11d3-9a0c-0305e82c3301", "configDirectory": "/Users/someone/.claude-profiles/alpha",
         "token": fakeToken, "rank": 2],
        ["profileID": "default", "name": "기본 계정", "remaining5h": 90, "remaining7d": 55,
         "reset5h": "2026-12-18T10:00:00Z", "reset7d": "2026-12-24T00:00:00Z", "rank": 1],
        ["profileID": "someone@example.invalid", "name": "x", "remaining5h": 10, "remaining7d": 20,
         "reset5h": "2026-12-18T11:00:00Z", "reset7d": "2026-12-23T00:00:00Z"],
        ["profileID": "work", "remaining5h": NSNull(), "remaining7d": NSNull(), "reset5h": NSNull(), "reset7d": NSNull()],
    ]

    static let panes: [[String: Any]] = [
        ["paneID": "AAAAAAAA-1111-2222-3333-444444444444", "profileID": "default", "role": "control-room", "sessionName": NSNull(),
         "title": "x", "email": "someone@example.invalid", "cwd": "/Users/someone/project", "sessionID": "s-123"],
        ["paneID": "BBBBBBBB-1111-2222-3333-444444444444", "profileID": "alpha", "role": NSNull(), "sessionName": "site", "title": "x"],
        ["paneID": "CCCCCCCC-1111-2222-3333-444444444444", "profileID": "alpha", "role": NSNull(), "sessionName": NSNull(), "title": "✳ mail work"],
        ["paneID": "DDDDDDDD-1111-2222-3333-444444444444", "profileID": "alpha", "role": NSNull(), "sessionName": NSNull(), "title": ""],
        ["paneID": "EEEEEEEE-1111-2222-3333-444444444444", "profileID": "alpha", "role": NSNull(), "sessionName": NSNull(),
         "title": "~/Users/someone/secret-project"],
        ["paneID": "FFFFFFFF-1111-2222-3333-444444444444", "profileID": "alpha", "role": "a@b.invalid", "sessionName": NSNull(), "title": "x"],
    ]

    static func accountsHarness(_ sources: MiniSourceSpy = MiniSourceSpy()) -> MobileHarness {
        MobileHarness.make { env in
            env.dashboardAccounts = { sources.accounts(Self.accounts) }
            env.panes = { sources.panes(Self.panes) }
        }
    }

    @Test func accountsAreSortedMostRemainingFirstWithKSTResets() throws {
        let h = Self.accountsHarness()
        let answer = FloatMobileMini.answer("mini_accounts", target: "/v1/mini/accounts", env: h.server.env)
        #expect(answer.status == 200)
        let rows = try #require(answer.body["accounts"] as? [[String: Any]])
        // Most remaining first (5h, else weekly).
        #expect(rows.compactMap { $0["name"] as? String } == ["기본", "alpha", "계정 3", "work"])
        #expect(rows[0]["remaining5h"] as? Int == 90)
        #expect(rows[0]["remaining7d"] as? Int == 55)
        #expect(rows[0]["reset5h"] as? String == "12/18(금) 19시")
        #expect(rows[0]["reset7d"] as? String == "12/24(목) 9시")
        #expect(rows[0]["panes"] as? [String] == ["control-room"])
        #expect(rows[1]["reset7d"] as? String == "12/22(화) 0시 30분")
        #expect(rows[1]["panes"] as? [String] == ["site", "mail work", "이름 없음", "이름 없음", "이름 없음"])
        #expect(rows[3]["remaining5h"] is NSNull)
        #expect(rows[3]["reset5h"] is NSNull)
        #expect(rows[3]["panes"] as? [String] == [])
        #expect(answer.body["updatedAt"] as? String == FloatMobileProtocol.timestamp(h.clock.now))
    }

    @Test func accountsCarryNoEmailTokenPathOrID() throws {
        let h = Self.accountsHarness()
        let answer = FloatMobileMini.answer("mini_accounts", target: "/v1/mini/accounts", env: h.server.env)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: answer.body), as: UTF8.self)
        #expect(!text.contains("@"))
        for marker in ["sk-", "secretvalue", "/Users", "~/", ".claude", "3f2504e0", "AAAAAAAA", "s-123", "example.invalid",
                       "secret-project"] {
            #expect(!text.contains(marker), "\(marker)")
        }
        #expect(Set(answer.body.keys) == ["accounts", "updatedAt"])
        let rows = try #require(answer.body["accounts"] as? [[String: Any]])
        for row in rows {
            #expect(Set(row.keys) == ["name", "remaining5h", "remaining7d", "reset5h", "reset7d", "panes"])
            for key in row.keys {
                let lower = key.lowercased()
                for word in ["id", "email", "token", "key", "path", "cwd", "dir"] {
                    #expect(!lower.contains(word), "\(key)")
                }
            }
        }
    }

    @Test func accountsNamesGoThroughTheSecretScrub() throws {
        let h = MobileHarness.make { env in
            env.dashboardAccounts = { [["profileID": "private-label", "remaining5h": 1, "remaining7d": 2]] }
            env.panes = { [["paneID": "P", "profileID": "private-label", "role": "private-label"]] }
            env.scrub = { $0.replacingOccurrences(of: "private-label", with: "[REDACTED]") }
        }
        let answer = FloatMobileMini.answer("mini_accounts", target: "/v1/mini/accounts", env: h.server.env)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: answer.body), as: UTF8.self)
        #expect(!text.contains("private-label"))
    }

    @Test func entriesKeepSourceOrderOnTies() {
        let entries = FloatMobileAccountsReply.entries(accounts: Self.accounts, panes: Self.panes)
        #expect(entries.map(\.id) == ["default", "alpha", "someone@example.invalid", "work"])
    }

    @Test func accountsTextReplyKeepsSharedRowOrderAndUsesSafeNames() throws {
        let panes = Array(Self.panes.prefix(4))
        let text = FloatMobileAccountsReply.format(accounts: Self.accounts, panes: panes, scrub: { $0 })
        #expect(text == """
        기본 5시간 90% · 주간 55% · control-room
        5시간 초기화 12/18(금) 19시
        주간 초기화 12/24(목) 9시

        alpha 5시간 40% · 주간 70% · site mail work 이름 없음
        5시간 초기화 12/18(금) 21시
        주간 초기화 12/22(화) 0시 30분

        계정 3 5시간 10% · 주간 20%
        5시간 초기화 12/18(금) 20시
        주간 초기화 12/23(수) 9시

        work 주간 ?%
        """)
        #expect(!text.contains("@"))
        #expect(!text.contains("DDDDDDDD"))
        // The text reply and the mini JSON name the same rows the same way.
        let mini = FloatMobileMini.accountsBody(accounts: Self.accounts, panes: panes, scrub: { $0 }, now: Date())
        let names = try #require(mini["accounts"] as? [[String: Any]]).compactMap { $0["name"] as? String }
        let blocks = text.components(separatedBy: "\n\n")
        try #require(names.count == blocks.count)
        for (name, block) in zip(names, blocks) {
            #expect(block.hasPrefix("\(name) "))
        }
    }

    @Test func eachReadRecordsOnlyTheRouteName() {
        let h = Self.accountsHarness()
        _ = FloatMobileMini.answer("mini_accounts", target: "/v1/mini/accounts", env: h.server.env)
        let reads = h.events.all().filter { $0.0 == "mobile_mini_read" }.map(\.1)
        #expect(reads.count == 1)
        #expect(reads.first as NSDictionary? == ["route": "accounts"] as NSDictionary)
    }

    // MARK: Through the server

    @Test func signedReadWorksWithTheEverydayKey() throws {
        let sources = MiniSourceSpy()
        let h = Self.accountsHarness(sources)
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))

        let accounts = h.server.handle(phone.request("GET", "/v1/mini/accounts", now: h.clock.now), remoteIP: phone.ip).response
        #expect(accounts.status == 200)
        let accountsBody = try #require(phone.open(accounts, seq: phone.seq))
        #expect((accountsBody["accounts"] as? [[String: Any]])?.count == 4)

        let bad = h.server.handle(phone.request("GET", "/v1/mini/accounts?x=1", now: h.clock.now), remoteIP: phone.ip).response
        #expect(bad.status == 400)
        let badBody = try #require(phone.open(bad, seq: phone.seq))
        #expect(badBody as NSDictionary == FloatMobileError.badRequest.body as NSDictionary)
    }
}
