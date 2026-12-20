import Foundation
import Testing
@testable import Ghostty

// Decision cards on the phone's 3D office: `withdraw` (the owner cancels an open decision) and `note` (the owner's
// own words go to the session that filed the decision):
// - withdraw → `decision resolve -- <id> 오너 취소(폰)` (no CLI change, no new op)
// - note → find the filing session's live pane, send 「[오너 의견 · 결정 <id>] 」 + the owner's text through the same
//   pane_send path as order, then `decision resolve -- <id> 오너 의견으로 답함: <text>`
// - no live pane → hold the text as a to-do for the controller, leave the decision open, answer 200 {ok, held}

extension OfficeFixture {
    static func withdraw(_ id: Any, generatedAt: Any? = actGeneratedAt) -> [String: Any] {
        act("withdraw", ["id": id], generatedAt: generatedAt)
    }

    static func note(_ id: Any, _ text: Any, generatedAt: Any? = actGeneratedAt) -> [String: Any] {
        act("note", ["id": id, "text": text], generatedAt: generatedAt)
    }

    /// An add line filed by `session` (the `decision add --session` value).
    static func addLine(_ id: String, session: String, options: [Any] = ["예", "아니"]) -> [String: Any] {
        addLine(id, options: options).merging(["session": session]) { $1 }
    }
}

// MARK: Parsing

struct FloatMobileOfficeNoteParseTests {
    @Test func withdrawParsesWithExactlyAnID() throws {
        let parsed = try FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.withdraw("q7Hk2m"))).get()
        #expect(parsed.act == .withdraw(id: "q7Hk2m"))
        #expect(parsed.generatedAt == OfficeFixture.actGeneratedAt)
        #expect(FloatMobileOffice.peekKind(OfficeFixture.body(OfficeFixture.withdraw("q7Hk2m"))) == "withdraw")
    }

    @Test func withdrawRefusesExtraKeysAndBadIDs() {
        let bad: [[String: Any]] = [
            OfficeFixture.act("withdraw", ["id": "q7Hk2m", "x": 1]),
            OfficeFixture.act("withdraw", [:] as [String: Any]),
            OfficeFixture.withdraw(7),
            OfficeFixture.withdraw("-h"),
            OfficeFixture.withdraw("--help"),
            OfficeFixture.withdraw("toolong123"),
            OfficeFixture.withdraw("q7 Hk2"),
            OfficeFixture.withdraw("q7Hk2m", generatedAt: nil),
        ]
        for object in bad {
            #expect(FloatMobileOffice.parseAct(OfficeFixture.body(object)) == .failure(.invalid), "\(object)")
        }
    }

    @Test func noteParsesAndTrimsOuterSpaces() throws {
        let parsed = try FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.note("q7Hk2m", "  내일 하자  "))).get()
        #expect(parsed.act == .note(id: "q7Hk2m", text: "내일 하자"))
        #expect(FloatMobileOffice.peekKind(OfficeFixture.body(OfficeFixture.note("q7Hk2m", "x"))) == "note")
    }

    @Test func noteTextIsOneLineOfAtMost500Characters() throws {
        let max = String(repeating: "가", count: 500)
        #expect(try FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.note("q7Hk2m", max))).get().act
                == .note(id: "q7Hk2m", text: max))
        let bad: [Any] = [max + "가", "", "   ", "줄\n바꿈", "줄\r바꿈", "탭\t문자", "esc\u{1B}[31m", "ls\u{2028}", "del\u{7F}", 5]
        for text in bad {
            #expect(FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.note("q7Hk2m", text))) == .failure(.invalid),
                    "\(String(describing: text).debugDescription)")
        }
    }

    @Test func noteRefusesExtraKeysMissingTextAndBadIDs() {
        let bad: [[String: Any]] = [
            OfficeFixture.act("note", ["id": "q7Hk2m", "text": "x", "session": "build"]),
            OfficeFixture.act("note", ["id": "q7Hk2m"]),
            OfficeFixture.note("-h", "x"),
            OfficeFixture.note("", "x"),
        ]
        for object in bad {
            #expect(FloatMobileOffice.parseAct(OfficeFixture.body(object)) == .failure(.invalid), "\(object)")
        }
    }

    @Test func fixedWordsAndHeader() {
        #expect(FloatMobileOffice.withdrawAnswer == "오너 취소(폰)")
        #expect(FloatMobileOffice.noteHeader(id: "q7Hk2m") == "[오너 의견 · 결정 q7Hk2m]")
        #expect(FloatMobileOffice.noteAnswer("내일 하자") == "오너 의견으로 답함: 내일 하자")
    }
}

// MARK: Session → pane

struct FloatMobileOfficeNotePaneTests {
    static let panes: [[String: Any]] = [
        ["paneID": "P1", "role": "builder", "sessionName": "build"],
        ["paneID": "P2", "role": NSNull(), "sessionName": "misc"],
        ["paneID": "P3", "role": "twin", "sessionName": "a"],
        ["paneID": "P4", "role": "twin", "sessionName": "b"],
        ["paneID": "P5", "role": "other", "sessionName": "builder"],
    ]

    @Test func roleMatchWinsThenSessionName() {
        // "builder" is P1's role and P5's session name: the role wins.
        #expect(FloatMobileOffice.paneForSession("builder", panes: Self.panes) == "P1")
        #expect(FloatMobileOffice.paneForSession("misc", panes: Self.panes) == "P2")
    }

    @Test func noMatchOrTwoMatchesIsNil() {
        // Never guess between two panes: the note would land in the wrong session.
        #expect(FloatMobileOffice.paneForSession("twin", panes: Self.panes) == nil)
        for session in ["nobody", "", " builder", "Builder"] {
            #expect(FloatMobileOffice.paneForSession(session, panes: Self.panes) == nil, "\(session.debugDescription)")
        }
    }

    @Test func badPaneIDsAreSkipped() {
        let panes: [[String: Any]] = [["paneID": 7, "role": "builder"], ["role": "builder"],
                                      ["paneID": "P1", "role": "keeper"]]
        #expect(FloatMobileOffice.paneForSession("builder", panes: panes) == nil)
        #expect(FloatMobileOffice.paneForSession("keeper", panes: panes) == "P1")
    }
}

// MARK: Resolver

struct FloatMobileOfficeNoteResolverTests {
    static func resolver(_ url: URL, _ runner: FakeDecisionRunner) -> FloatMobileOffice.DecisionResolver {
        FloatMobileOffice.DecisionResolver(log: url, cli: OfficeFixture.decisionCLI, runner: runner.run)
    }

    static func log(_ lines: [[String: Any]]) throws -> URL {
        try FloatMobileOfficeDecisionTests.log(lines)
    }

    @Test func withdrawClosesWithTheFixedWord() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m")])
        let before = try Data(contentsOf: url)
        let runner = FakeDecisionRunner()
        #expect(Self.resolver(url, runner).withdraw(id: "q7Hk2m") == .success("오너 취소(폰)"))
        #expect(runner.calls() == [[OfficeFixture.decisionCLI, "resolve", "--", "q7Hk2m", "오너 취소(폰)"]])
        #expect(try Data(contentsOf: url) == before)
    }

    @Test func withdrawWorksOnFreeTextDecisions() throws {
        let url = try Self.log([OfficeFixture.addLine("free01", options: [])])
        let runner = FakeDecisionRunner()
        #expect(Self.resolver(url, runner).withdraw(id: "free01") == .success("오너 취소(폰)"))
    }

    @Test func withdrawRefusals() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m"), OfficeFixture.addLine("dn0001"),
                                OfficeFixture.resolveLine("dn0001")])
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        #expect(resolver.withdraw(id: "zz9999") == .failure(.notFound))
        #expect(resolver.withdraw(id: "q7Hk") == .failure(.notFound))
        #expect(resolver.withdraw(id: "dn0001") == .failure(.notFound))
        #expect(resolver.withdraw(id: "-h") == .failure(.invalid))
        #expect(runner.calls().isEmpty)
        runner.status = 1
        #expect(resolver.withdraw(id: "q7Hk2m") == .failure(.failed))
    }

    @Test func withdrawStopsWhenAnsweredBeforeReplay() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m")])
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        resolver.beforeRead = { OfficeFixture.appendLine(url, OfficeFixture.resolveLine("q7Hk2m")) }
        #expect(resolver.withdraw(id: "q7Hk2m") == .failure(.notFound))
        #expect(runner.calls().isEmpty)
    }

    @Test func noteDeliversToTheFilingSessionThenCloses() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m", session: "builder")])
        let runner = FakeDecisionRunner()
        var asked: [String?] = []
        let result = Self.resolver(url, runner).note(id: "q7Hk2m", text: "-- 내일 하자") { session in
            asked.append(session)
            // The resolve must come after delivery, never before.
            #expect(runner.calls().isEmpty)
            return .sent
        }
        #expect(result == .success(.sent))
        #expect(asked == ["builder"])
        // `--` first: a note that starts with dashes is still the answer.
        #expect(runner.calls() == [[OfficeFixture.decisionCLI, "resolve", "--", "q7Hk2m", "오너 의견으로 답함: -- 내일 하자"]])
    }

    @Test func noteSessionComesFromTheLatestAdd() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m", session: "old"),
                                OfficeFixture.addLine("q7Hk2m", session: "new")])
        var asked: [String?] = []
        _ = Self.resolver(url, FakeDecisionRunner()).note(id: "q7Hk2m", text: "x") { asked.append($0); return .sent }
        #expect(asked == ["new"])
    }

    @Test func noteWithoutASessionStillAsksDeliverWithNil() throws {
        var line = OfficeFixture.addLine("q7Hk2m")
        line["session"] = 42
        let url = try Self.log([line])
        let runner = FakeDecisionRunner()
        var asked: [String?] = ["unset"]
        let result = Self.resolver(url, runner).note(id: "q7Hk2m", text: "x") { asked = [$0]; return .held }
        #expect(asked == [nil])
        #expect(result == .success(.held))
        #expect(runner.calls().isEmpty)
    }

    @Test func heldOrRefusedNoteLeavesTheDecisionOpen() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m", session: "builder")])
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        #expect(resolver.note(id: "q7Hk2m", text: "x") { _ in .held } == .success(.held))
        #expect(resolver.note(id: "q7Hk2m", text: "x") { _ in .refused(.denied) } == .failure(.denied))
        #expect(resolver.note(id: "q7Hk2m", text: "x") { _ in .refused(.failed) } == .failure(.failed))
        #expect(runner.calls().isEmpty)
    }

    @Test func noteRefusalsNeverDeliver() throws {
        let url = try Self.log([OfficeFixture.addLine("dn0001", session: "builder"), OfficeFixture.resolveLine("dn0001")])
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        var delivered = 0
        #expect(resolver.note(id: "dn0001", text: "x") { _ in delivered += 1; return .sent } == .failure(.notFound))
        #expect(resolver.note(id: "zz9999", text: "x") { _ in delivered += 1; return .sent } == .failure(.notFound))
        #expect(resolver.note(id: "-h", text: "x") { _ in delivered += 1; return .sent } == .failure(.invalid))
        #expect(delivered == 0)
        #expect(runner.calls().isEmpty)
    }

    @Test func noteAnsweredBeforeReplayNeverDelivers() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m", session: "builder")])
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        resolver.beforeRead = { OfficeFixture.appendLine(url, OfficeFixture.resolveLine("q7Hk2m")) }
        var delivered = 0
        #expect(resolver.note(id: "q7Hk2m", text: "x") { _ in delivered += 1; return .sent } == .failure(.notFound))
        #expect(delivered == 0)
    }

    @Test func sentNoteWhoseResolveFailsIsFailed() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m", session: "builder")])
        let runner = FakeDecisionRunner()
        runner.status = 1
        #expect(Self.resolver(url, runner).note(id: "q7Hk2m", text: "x") { _ in .sent } == .failure(.failed))
        #expect(runner.calls().count == 1)
    }

    @Test func twoConcurrentNotesDeliverOnce() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m", session: "builder")])
        let runner = FakeDecisionRunner()
        runner.during = { argv in OfficeFixture.appendLine(url, OfficeFixture.resolveLine(fromArgv: argv)) }
        let resolver = Self.resolver(url, runner)
        final class Box {
            let lock = NSLock()
            var delivered = 0
            var results: [Result<FloatMobileOffice.NoteDelivery, FloatMobileOffice.ActError>] = []
        }
        let box = Box()
        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            let result = resolver.note(id: "q7Hk2m", text: "x") { _ in
                box.lock.lock(); box.delivered += 1; box.lock.unlock()
                Thread.sleep(forTimeInterval: 0.2)
                return .sent
            }
            box.lock.lock(); box.results.append(result); box.lock.unlock()
        }
        #expect(box.delivered == 1)
        #expect(runner.calls().count == 1)
        #expect(box.results.filter { $0 == .success(.sent) }.count == 1)
        #expect(box.results.filter { $0 == .failure(.notFound) }.count == 1)
    }
}

// MARK: Through the signed server

struct FloatMobileOfficeNoteServerTests {
    typealias S = FloatMobileOfficeServerTests

    static func answered(_ h: MobileHarness) -> [[String: Any]] { S.answeredEvents(h) }

    @Test func withdrawClosesAndRecordsOnlyFixedWords() throws {
        let decisions = S.Decisions()
        let (h, phone, _) = try S.ready(decisions: decisions)
        try S.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m")])
        let result = S.act(h, phone, OfficeFixture.withdraw("q7Hk2m"))
        #expect(result.status == 200)
        #expect(result.body?["ok"] as? Bool == true)
        #expect(decisions.runner.calls() == [[OfficeFixture.decisionCLI, "resolve", "--", "q7Hk2m", "오너 취소(폰)"]])
        #expect(h.commands.calls().isEmpty)
        let event = try #require(S.officeEvents(h).last)
        #expect(event["kind"] as? String == "withdraw")
        #expect(event["target"] as? String == "q7Hk2m")
        #expect(event["result"] as? String == "ok")
        let answered = Self.answered(h)
        #expect(answered.count == 1)
        #expect(answered.first?["source"] as? String == "phone-3d")
        #expect(answered.first?["choice"] as? String == "오너 취소(폰)")
    }

    @Test func withdrawNeedsTheBioKeyAndAFreshOffice() throws {
        let decisions = S.Decisions()
        let (h, phone, _) = try S.ready(decisions: decisions)
        try S.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m")])
        let plain = S.act(h, phone, OfficeFixture.withdraw("q7Hk2m"), key: "n")
        #expect(plain.status == 403)
        let old = OfficeFixture.iso(OfficeFixture.clockStart.addingTimeInterval(-3600))
        #expect(S.errorCode(S.act(h, phone, OfficeFixture.withdraw("q7Hk2m", generatedAt: old)).body) == "stale")
        #expect(S.errorCode(S.act(h, phone, OfficeFixture.withdraw("zz9999")).body) == "not_found")
        #expect(decisions.runner.calls().isEmpty)
    }

    @Test func noteGoesToTheFilingPaneWithTheHeaderThenCloses() throws {
        let decisions = S.Decisions()
        let (h, phone, _) = try S.ready(decisions: decisions)
        try S.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m", session: "builder")])
        let text = "NOTE-MARKER-TEXT 내일 하자"
        let result = S.act(h, phone, OfficeFixture.note("q7Hk2m", text))
        #expect(result.status == 200)
        #expect(result.body?["ok"] as? Bool == true)
        #expect(result.body?["held"] == nil)
        // P1 is the pane whose role is "builder"; the owner's words go as-is after the header.
        #expect(h.commands.calls() == ["send:P1:[오너 의견 · 결정 q7Hk2m] " + text])
        #expect(decisions.runner.calls() == [[OfficeFixture.decisionCLI, "resolve", "--", "q7Hk2m", "오너 의견으로 답함: " + text]])
        let event = try #require(S.officeEvents(h).last)
        #expect(event["kind"] as? String == "note")
        #expect(event["target"] as? String == "q7Hk2m")
        #expect(event["result"] as? String == "ok")
        #expect(Self.answered(h).first?["choice"] as? String == "오너 의견으로 답함")
        // Audit and event lines never carry the owner's text.
        let everything = String(describing: h.events.all())
        #expect(!everything.contains("NOTE-MARKER-TEXT"))
    }

    @Test func noteFindsThePaneBySessionNameToo() throws {
        let decisions = S.Decisions()
        let (h, phone, _) = try S.ready(decisions: decisions)
        try S.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m", session: "misc")])
        #expect(S.act(h, phone, OfficeFixture.note("q7Hk2m", "x")).status == 200)
        #expect(h.commands.calls() == ["send:P2:[오너 의견 · 결정 q7Hk2m] x"])
    }

    @Test func noteToAGoneSessionIsHeldForTheControllerAndTheDecisionStaysOpen() throws {
        let decisions = S.Decisions()
        let todos = S.Todos()
        let (h, phone, _) = try S.ready(todos: todos, decisions: decisions)
        try S.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m", session: "release")])
        let result = S.act(h, phone, OfficeFixture.note("q7Hk2m", "배포는 내일"))
        #expect(result.status == 200)
        #expect(result.body?["ok"] as? Bool == true)
        #expect(result.body?["held"] as? Bool == true)
        #expect(h.commands.calls().isEmpty)
        #expect(decisions.runner.calls().isEmpty)
        let store = try #require(todos.store)
        #expect(store.todos.count == 1)
        let todo = try #require(store.todos.first)
        #expect(todo.title == "[오너 의견 · 결정 q7Hk2m]")
        #expect(todo.detail == "배포는 내일")
        #expect(todo.assignee == .controller)
        #expect(Self.answered(h).isEmpty)
        let event = try #require(S.officeEvents(h).last)
        #expect(event["kind"] as? String == "note")
        #expect(event["result"] as? String == "held")
    }

    @Test func noteWithNoWayToHoldItIsFailed() throws {
        // No to-do store wired and no live pane: nothing is lost silently.
        let decisions = S.Decisions()
        let (h, phone, _) = try S.ready(decisions: decisions)
        try S.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m", session: "release")])
        let result = S.act(h, phone, OfficeFixture.note("q7Hk2m", "x"))
        #expect(S.errorCode(result.body) == "failed")
        #expect(decisions.runner.calls().isEmpty)
    }

    @Test func noteRefusalsNeverSendOrClose() throws {
        let decisions = S.Decisions()
        let (h, phone, _) = try S.ready(decisions: decisions)
        try S.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m", session: "builder"),
                                   OfficeFixture.addLine("dn0001", session: "builder"), OfficeFixture.resolveLine("dn0001")])
        #expect(S.errorCode(S.act(h, phone, OfficeFixture.note("dn0001", "x")).body) == "not_found")
        #expect(S.errorCode(S.act(h, phone, OfficeFixture.note("q7Hk2m", "a\nb")).body) == "invalid")
        #expect(S.act(h, phone, OfficeFixture.note("q7Hk2m", "x"), key: "n").status == 403)
        #expect(h.commands.calls().isEmpty)
        #expect(decisions.runner.calls().isEmpty)
    }

    @Test func noteWhosePaneVanishesBeforeTheSendIsHeldNotLost() throws {
        // The pane was found but is gone by the time pane_send runs (404): the owner's words are kept as a to-do.
        let decisions = S.Decisions()
        let todos = S.Todos()
        let (h, phone, _) = try S.ready(todos: todos, decisions: decisions)
        try S.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m", session: "builder")])
        h.commands.outcome = .notFound
        let result = S.act(h, phone, OfficeFixture.note("q7Hk2m", "배포는 내일"))
        #expect(result.status == 200)
        #expect(result.body?["held"] as? Bool == true)
        #expect(decisions.runner.calls().isEmpty)
        let store = try #require(todos.store)
        let todo = try #require(store.todos.first)
        #expect(store.todos.count == 1)
        #expect(todo.title == "[오너 의견 · 결정 q7Hk2m]")
        #expect(todo.detail == "배포는 내일")
        #expect(todo.assignee == .controller)
        #expect(S.officeEvents(h).last?["result"] as? String == "held")
    }

    @Test func noteThePaneRefusesLeavesTheDecisionOpen() throws {
        let decisions = S.Decisions()
        let (h, phone, _) = try S.ready(decisions: decisions)
        try S.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m", session: "builder")])
        h.commands.outcome = .refused("busy")
        let result = S.act(h, phone, OfficeFixture.note("q7Hk2m", "x"))
        #expect(S.errorCode(result.body) == "denied")
        #expect(decisions.runner.calls().isEmpty)
    }
}
