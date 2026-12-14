import CryptoKit
import Foundation
import XCTest
@testable import Ghostty

/// Proxy decisions end to end with a fake owner channel, fake memory and a temporary decisions file:
/// posted → timer (checked again) → one result notice; owner answers; guards; integrity; restart and wake.
final class FloatProxyDecisionCenterTests: XCTestCase {
    typealias P = FloatProxyDecision

    final class FakeChannel: FloatProxyChannel {
        var reachable = true
        var sendSucceeds = true
        var asks: [(id: UUID, text: String, silent: Bool, reply: (String, String) -> Void, lost: () -> Void)] = []
        var cancelled: [UUID] = []
        var isReachable: Bool { reachable }

        func ask(text: String, silent: Bool, sent: @escaping (Bool) -> Void, reply: @escaping (String, String) -> Void,
                 lost: @escaping () -> Void) -> UUID? {
            guard reachable else { return nil }
            let id = UUID()
            asks.append((id, text, silent, reply, lost))
            sent(sendSucceeds)
            return id
        }

        /// Whether each cancel ran on the main thread (the owner bot is main-thread only).
        var cancelledOnMain: [Bool] = []

        func cancel(_ id: UUID) {
            cancelled.append(id)
            cancelledOnMain.append(Thread.isMainThread)
        }

        func reply(_ index: Int, _ text: String, by: String = "telegram") { asks[index].reply(text, by) }
    }

    var dir: URL!
    var file: URL!
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    var settings = P.Settings()
    var channel = FakeChannel()
    var phonePaired = false
    var known: [Int: P.Cite]? = [:]
    var queries: [String] = []
    var typed: [String] = []
    var paneIdle = true
    var memory: [String] = []
    var events: [(String, [String: Any])] = []
    var counter = 0
    var key: SymmetricKey? = SymmetricKey(size: .bits256)
    /// Seconds the Mac slept: the uptime clock follows `clock` minus this.
    var slept: TimeInterval = 0
    var tagTerms: [String] = []
    /// Set when the center read its settings file or sent an event off the main thread.
    var touchedOffMain = false
    var fileReads = 0

    static let notice = "결과 도착 — owner_decide_status로 확인"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pd-center-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("decisions.jsonl")
        settings.enabled = true
        settings.autoCategories = ["schedule", "design"]
        known = [12: logicCite(12), 34: P.Cite(id: 34, found: true, superseded: false, owner: false, logic: false,
                                              mention: true, proxy: nil, ts: clock, excerpt: "mention only", overlap: 5)]
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func logicCite(_ id: Int, overlap: Int = 4, superseded: Bool = false) -> P.Cite {
        P.Cite(id: id, found: true, superseded: superseded, owner: true, logic: true, mention: false, proxy: nil, ts: clock,
               excerpt: "Ship on Monday, never on Friday", overlap: overlap, queryTerms: 4, tagOverlap: 1)
    }

    func center() -> FloatProxyDecisionCenter {
        FloatProxyDecisionCenter(deps: .init(
            file: { [unowned self] in
                if !Thread.isMainThread { self.touchedOffMain = true }
                self.fileReads += 1
                return self.file
            },
            settings: { [unowned self] in self.settings },
            now: { [unowned self] in self.clock },
            uptime: { [unowned self] in self.clock.timeIntervalSince1970 - self.slept },
            channel: channel,
            phonePaired: { [unowned self] in self.phonePaired },
            cites: { [unowned self] _, query, done in
                self.queries.append(query.text)
                self.tagTerms.append(query.tagTerms)
                done(self.known)
            },
            memory: { [unowned self] in self.memory.append($0) },
            deliver: { [unowned self] line in
                guard self.paneIdle else { return false }
                self.typed.append(line)
                return true
            },
            event: { [unowned self] in
                if !Thread.isMainThread { self.touchedOffMain = true }
                self.events.append(($0, $1))
            },
            makeID: { [unowned self] in
                self.counter += 1
                return "pd-\(self.counter)"
            },
            macKey: { [unowned self] in self.key }))
    }

    func args(_ extra: [String: Any] = [:]) -> [String: Any] {
        var out: [String: Any] = ["question": "Which day for the meeting?", "options": ["Monday", "Friday"],
                                  "pick": "Monday", "reason": "Owner avoids weekend meetings", "cites": [12, 34],
                                  "category": "schedule"]
        for (key, value) in extra { out[key] = value }
        return out
    }

    func decide(_ c: FloatProxyDecisionCenter, _ extra: [String: Any] = [:], without: [String] = []) throws -> [String: Any] {
        var a = args(extra)
        for name in without { a.removeValue(forKey: name) }
        var result: Result<String, P.Refusal>?
        c.decide(args: a) { result = $0 }
        let text = try XCTUnwrap(result).get()
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func refusal(_ c: FloatProxyDecisionCenter, _ extra: [String: Any] = [:]) -> String? {
        var result: Result<String, P.Refusal>?
        c.decide(args: args(extra)) { result = $0 }
        if case .failure(let refusal)? = result { return refusal.message }
        return nil
    }

    func status(_ c: FloatProxyDecisionCenter, _ id: String) throws -> [String: Any] {
        let text = try c.status(args: ["id": id]).get()
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func eventTypes() -> [String] { events.map(\.0) }

    func lines() throws -> [[String: Any]] {
        try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    func appendRaw(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) + Data([0x0A])
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try handle.close()
    }

    // MARK: Flow

    func testPostedThenTimerAutoExecutesAndTypesOneNoticeOnce() throws {
        let c = center()
        let out = try decide(c)
        XCTAssertEqual(out["id"] as? String, "pd-1")
        XCTAssertEqual(out["mode"] as? String, "auto")
        XCTAssertEqual(out["dropped_cites"] as? [Int], [34])
        XCTAssertEqual(out["cites"] as? [Int], [12])
        XCTAssertNotNil(out["deadline"] as? String)
        XCTAssertTrue((out["note"] as? String)?.contains("owner_decide_status") ?? false)
        XCTAssertEqual(queries, ["Which day for the meeting?\nMonday"])
        XCTAssertEqual(channel.asks.count, 1)
        XCTAssertTrue(channel.asks[0].text.hasPrefix("대신 정함: Monday"))
        XCTAssertEqual(FloatMobileDecisions.cards(file: file).first?.kind, "proxy")
        XCTAssertEqual(eventTypes(), ["decision_posted"])
        XCTAssertEqual(events[0].1["confidence"] as? String, "high")
        XCTAssertNil(events[0].1["question"])

        clock = clock.addingTimeInterval(299)
        c.tick()
        XCTAssertTrue(typed.isEmpty)
        clock = clock.addingTimeInterval(1)
        paneIdle = false
        c.tick()
        XCTAssertTrue(typed.isEmpty, "a busy pane gets nothing yet")
        XCTAssertEqual(c.record("pd-1")?.state, .autoExecuted)
        XCTAssertEqual(queries.count, 2, "the cites are read again right before it runs")
        paneIdle = true
        c.tick()
        c.tick()
        XCTAssertEqual(typed, ["[Floaterm 결정 pd-1] " + Self.notice])
        XCTAssertFalse(typed[0].contains("Monday"), "the notice never carries the pick")
        let s = try status(c, "pd-1")
        XCTAssertEqual(s["action"] as? String, "run_pick")
        XCTAssertEqual(s["pick"] as? String, "Monday")
        XCTAssertEqual(eventTypes(), ["decision_posted", "decision_auto_executed"])
        XCTAssertEqual(memory.count, 1)
        XCTAssertTrue(memory[0].contains("\"자동\""))
        XCTAssertTrue(channel.cancelled.isEmpty, "the bot question stays open for a late reply")

        // A restart reads the same file: nothing is typed twice.
        let again = center()
        again.tick()
        XCTAssertEqual(typed.count, 1)
        XCTAssertEqual(again.record("pd-1")?.state, .autoExecuted)
    }

    func testOwnerOkConfirmsAndTextOverrides() throws {
        let c = center()
        _ = try decide(c)
        channel.reply(0, "OK")
        XCTAssertEqual(c.record("pd-1")?.state, .confirmed)
        XCTAssertEqual(c.record("pd-1")?.by, "telegram")
        clock = clock.addingTimeInterval(600)
        c.tick()
        XCTAssertEqual(typed, ["[Floaterm 결정 pd-1] " + Self.notice])
        XCTAssertTrue(memory.last?.contains("\"확인\"") ?? false)
        XCTAssertEqual(channel.cancelled, [channel.asks[0].id])

        _ = try decide(c, ["topic": "other"])
        channel.reply(1, "OK", by: "link")
        XCTAssertEqual(c.record("pd-2")?.state, .pending, "a reply over the external link never counts")
        channel.reply(1, "Friday, not Monday")
        c.tick()
        XCTAssertEqual(c.record("pd-2")?.state, .overridden)
        XCTAssertEqual(c.record("pd-2")?.by, "telegram")
        XCTAssertEqual(typed.last, "[Floaterm 결정 pd-2] " + Self.notice)
        let s = try status(c, "pd-2")
        XCTAssertEqual(s["action"] as? String, "follow_owner_answer")
        XCTAssertEqual(s["answer"] as? String, "Friday, not Monday")
        XCTAssertTrue(eventTypes().contains("decision_overridden"))
        XCTAssertTrue(eventTypes().contains("decision_confirmed"))
    }

    func testChangeWithoutTextHoldsClosesTheOldQuestionAndAsksForTheText() throws {
        let c = center()
        _ = try decide(c)
        channel.reply(0, "바꿔")
        XCTAssertEqual(c.record("pd-1")?.state, .held)
        XCTAssertEqual(channel.asks.count, 2, "a follow-up question asks what to change")
        XCTAssertEqual(channel.cancelled, [channel.asks[0].id], "the old question is closed before asking again")
        clock = clock.addingTimeInterval(3600)
        c.tick()
        XCTAssertTrue(typed.isEmpty, "held: the timer never runs it")
        channel.reply(1, "Wednesday")
        c.tick()
        XCTAssertEqual(typed, ["[Floaterm 결정 pd-1] " + Self.notice])
        XCTAssertEqual(try status(c, "pd-1")["answer"] as? String, "Wednesday")
    }

    func testLateReplyAfterAutoExecution() throws {
        let c = center()
        _ = try decide(c)
        clock = clock.addingTimeInterval(300)
        c.tick()
        channel.reply(0, "No, Friday")
        c.tick()
        XCTAssertEqual(typed.count, 2)
        XCTAssertEqual(typed[1], "[Floaterm 결정 pd-1] 실행 뒤 오너 답 도착 — owner_decide_status로 확인")
        let s = try status(c, "pd-1")
        XCTAssertEqual(s["action"] as? String, "owner_answered_after_run")
        XCTAssertEqual(s["late"] as? String, "No, Friday")
        XCTAssertTrue(eventTypes().contains("decision_overridden_late"))
        XCTAssertTrue(memory.last?.contains("\"변경\"") ?? false)
    }

    func testContentFreeCancelAfterTheRunReachesTheControllerAndMarksTheTopic() throws {
        let c = center()
        _ = try decide(c, ["topic": "ship"])
        clock = clock.addingTimeInterval(300)
        c.tick()
        channel.reply(0, "아니")
        c.tick()
        XCTAssertEqual(typed.last, "[Floaterm 결정 pd-1] 실행 뒤 오너 답 도착 — owner_decide_status로 확인")
        XCTAssertEqual(try status(c, "pd-1")["action"] as? String, "owner_cancelled_after_run")
        XCTAssertTrue(memory.last?.contains("\"변경\"") ?? false, "변경 replaces the 자동 memory row")
        // The owner changed this topic before: the next decision on it waits for a reply.
        let out = try decide(c, ["topic": "ship"])
        XCTAssertEqual(out["mode"] as? String, "hold")
        XCTAssertEqual(out["hold_reason"] as? String, "changed_before")

        // Phone 바꿔 without a note after the run counts too.
        phonePaired = true
        _ = try decide(c, ["topic": "other", "question": "Icon color?", "options": ["Blue", "Green"],
                           "pick": "Blue", "category": "design"])
        clock = clock.addingTimeInterval(300)
        c.tick()
        XCTAssertEqual(c.record("pd-3")?.state, .autoExecuted)
        XCTAssertEqual(c.phoneAnswer(id: "pd-3", option: "change", note: nil), .answered("pd-3"))
        XCTAssertEqual(c.record("pd-3")?.lateText, "")
    }

    func testPhoneAnswersFirstWins() throws {
        phonePaired = true
        let c = center()
        _ = try decide(c)
        XCTAssertEqual(c.phoneAnswer(id: "pd-1", option: "change", note: nil), .answered("pd-1"))
        XCTAssertEqual(c.record("pd-1")?.state, .held)
        XCTAssertNil(FloatMobileDecisions.cards(file: file).first?.answer, "held: the phone card stays open")
        XCTAssertEqual(c.phoneAnswer(id: "pd-1", option: "change", note: "Tuesday"), .answered("pd-1"))
        XCTAssertEqual(c.record("pd-1")?.state, .overridden)
        XCTAssertEqual(c.record("pd-1")?.by, "mobile")
        XCTAssertEqual(c.phoneAnswer(id: "pd-1", option: "ok", note: nil), .notFound)
        channel.reply(0, "OK")
        XCTAssertEqual(c.record("pd-1")?.state, .overridden)
        XCTAssertEqual(c.phoneAnswer(id: "pd-1", option: "maybe", note: nil), .notFound)
        XCTAssertEqual(c.phoneAnswer(id: "nope", option: "ok", note: nil), .notFound)
    }

    func testMobileDecisionsAnswerRoutesProxyCardsToTheCenter() throws {
        phonePaired = true
        let c = center()
        _ = try decide(c)
        let chat = FloatMobileChat(config: .init(inbox: dir.appendingPathComponent("inbox.jsonl"),
                                                 chat: dir.appendingPathComponent("chat.jsonl"), decisions: file))
        FloatMobileDecisions.proxyAnswer = { url, id, option, note in
            url == self.file ? c.phoneAnswer(id: id, option: option, note: note) : .notFound
        }
        defer { FloatMobileDecisions.proxyAnswer = nil }
        XCTAssertEqual(FloatMobileDecisions.answer(id: "pd-1", option: "ok", note: nil, file: file, chat: chat), .answered("pd-1"))
        XCTAssertEqual(c.record("pd-1")?.state, .confirmed)
    }

    func testPhoneAnswerFromAWorkerThreadRunsOnMain() throws {
        // The mobile server answers on its worker queue; the center (owner bot, events) is main-thread only.
        phonePaired = true
        let c = center()
        _ = try decide(c)
        c.start()
        defer { c.stop() }
        let answered = expectation(description: "worker answer")
        var result: FloatMobileDecisions.AnswerResult?
        var states: [String: FloatMobileDecisions.ProxyCardState]?
        let file = self.file!
        DispatchQueue.global().async {
            states = FloatMobileDecisions.proxyStates?(file, ["pd-1"])
            result = FloatMobileDecisions.proxyAnswer?(file, "pd-1", "ok", nil)
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)
        XCTAssertEqual(states?["pd-1"], .open)
        XCTAssertEqual(result, .answered("pd-1"))
        XCTAssertEqual(c.record("pd-1")?.state, .confirmed)
        XCTAssertFalse(channel.cancelledOnMain.isEmpty, "confirming closes the open question")
        XCTAssertEqual(channel.cancelledOnMain, channel.cancelledOnMain.map { _ in true }, "owner bot touched off main")
        XCTAssertFalse(touchedOffMain, "settings and events stay on main")
    }

    func testLatePhoneAnswerFromAWorkerThreadAfterTheTimerRanStaysOnMain() throws {
        let c = center()
        _ = try decide(c)
        c.start()
        defer { c.stop() }
        clock = clock.addingTimeInterval(300)
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .autoExecuted)
        let answered = expectation(description: "late worker answer")
        var result: FloatMobileDecisions.AnswerResult?
        let file = self.file!
        DispatchQueue.global().async {
            result = FloatMobileDecisions.proxyAnswer?(file, "pd-1", P.changeOption.id, "Friday")
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)
        XCTAssertEqual(result, .answered("pd-1"))
        XCTAssertTrue(eventTypes().contains("decision_overridden_late"))
        XCTAssertFalse(touchedOffMain, "the late answer ran on main")
    }

    func testStopEndsTheTimerAndTheHooks() {
        let c = center()
        c.start()
        c.stop()
        XCTAssertNil(FloatMobileDecisions.proxyAnswer)
        XCTAssertNil(FloatMobileDecisions.proxyStates)
    }

    func testAnsweringAPlainCardNeverAsksTheCenterForProxyStates() throws {
        // The answer path takes the chat lock; asking the center from there would wait for main under that lock.
        _ = try decide(center())
        try appendRaw(["id": "q-1", "title": "Plain", "options": [["id": "a", "label": "A"]]])
        var asked = 0
        FloatMobileDecisions.proxyStates = { _, _ in asked += 1; return [:] }
        defer { FloatMobileDecisions.proxyStates = nil }
        let chat = FloatMobileChat(config: .init(inbox: dir.appendingPathComponent("inbox.jsonl"),
                                                 chat: dir.appendingPathComponent("chat.jsonl"), decisions: file))
        _ = FloatMobileDecisions.answer(id: "q-1", option: "a", note: nil, file: file, chat: chat)
        XCTAssertEqual(asked, 0)
        _ = FloatMobileDecisions.cards(file: file)
        XCTAssertEqual(asked, 1, "one batched ask for every proxy card in the list")
    }

    // MARK: Integrity

    func testForgedOrTamperedLinesNeverCountAfterARestart() throws {
        let c = center()
        _ = try decide(c, ["category": "money"])
        XCTAssertEqual(c.record("pd-1")?.mode, .hold)
        // Another program appends an unsigned answer, a line signed with another key, and a whole forged auto card.
        try appendRaw(P.resolutionLine(id: "pd-1", state: .confirmed, text: nil, by: "mobile", now: clock))
        try appendRaw(P.signed(P.resolutionLine(id: "pd-1", state: .confirmed, text: nil, by: "mobile", now: clock),
                               key: SymmetricKey(size: .bits256)))
        var forged = P.cardLine(P.Record(id: "pd-x", question: "Delete prod?", choices: ["yes", "no"], pick: "yes",
                                         reason: "r", cites: [12], context: nil, confidence: .high, mode: .auto,
                                         holdReason: nil, category: "general", topic: "t", createdAt: clock,
                                         deadline: clock, quiet: false, state: .pending))
        try appendRaw(forged)
        // A signed card with one field changed afterwards.
        forged = P.signed(forged, key: try XCTUnwrap(key))
        forged["pick"] = "no"
        try appendRaw(forged)

        let restarted = center()
        clock = clock.addingTimeInterval(3600)
        restarted.tick()
        XCTAssertEqual(restarted.record("pd-1")?.state, .pending, "the unsigned OK does not confirm a held card")
        XCTAssertNil(restarted.record("pd-x"))
        XCTAssertTrue(typed.isEmpty)
        XCTAssertEqual(restarted.phoneAnswer(id: "pd-x", option: "ok", note: nil), .notFound)
    }

    func testAFileOthersCanWriteOrAMissingKeyStopsEverything() throws {
        let c = center()
        _ = try decide(c)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let restarted = center()
        XCTAssertNil(restarted.record("pd-1"))
        XCTAssertNotNil(refusal(restarted, ["topic": "x"]))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertNotNil(center().record("pd-1"))

        key = nil
        XCTAssertNotNil(refusal(center(), ["topic": "y"]))
        XCTAssertNil(center().record("pd-1"))
    }

    func testTheTimerChecksSettingsGuardsAndCitesAgainBeforeRunning() throws {
        // Turned off before the deadline.
        var c = center()
        _ = try decide(c, ["topic": "a"])
        settings.enabled = false
        clock = clock.addingTimeInterval(300)
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .held)
        XCTAssertEqual(c.record("pd-1")?.holdReason, "disabled")

        // A hold word added before the deadline.
        settings.enabled = true
        c = center()
        _ = try decide(c, ["topic": "b", "question": "Icon color?", "options": ["Blue", "Green"],
                           "pick": "Blue", "category": "design"])
        settings.keywords = ["blue"]
        clock = clock.addingTimeInterval(300)
        c.tick()
        XCTAssertEqual(c.record("pd-2")?.state, .held)
        XCTAssertEqual(c.record("pd-2")?.holdReason, "category:custom")

        // The cited owner memory was superseded before the deadline.
        // (Another question: one like an open or held card would hold at once as similar_to_held.)
        settings.keywords = []
        c = center()
        let out = try decide(c, ["topic": "c", "question": "Font?", "options": ["Serif", "Sans"],
                                 "pick": "Serif", "category": "design"])
        XCTAssertEqual(out["mode"] as? String, "auto")
        known?[12] = logicCite(12, superseded: true)
        clock = clock.addingTimeInterval(300)
        c.tick()
        XCTAssertEqual(c.record("pd-3")?.state, .held)
        XCTAssertTrue(typed.isEmpty)
        XCTAssertFalse(eventTypes().contains("decision_auto_executed"))
    }

    // MARK: Cites

    func testCardAndBotShowExcerptsOfKeptCitesOnly() throws {
        let c = center()
        _ = try decide(c)
        let card = try XCTUnwrap(FloatMobileDecisions.cards(file: file).first)
        XCTAssertTrue(card.title.contains("근거 #12: Ship on Monday, never on Friday"))
        XCTAssertFalse(card.title.contains("mention only"))
        XCTAssertTrue(channel.asks[0].text.contains("#12 「Ship on Monday, never on Friday」"))
        XCTAssertFalse(channel.asks[0].text.contains("#34"))
        XCTAssertEqual(c.record("pd-1")?.cites, [12], "only kept cites are stored")
        let cardLine = try XCTUnwrap(try lines().first)
        XCTAssertEqual(cardLine["cites"] as? [Int], [12])
        channel.reply(0, "OK")
        XCTAssertTrue(memory.last?.contains("\"cites\":[12]") ?? false)
    }

    func testAutoNeedsARelevantOwnerLogicCite() throws {
        known = [12: P.Cite(id: 12, found: true, superseded: false, owner: true, logic: false, mention: false, proxy: nil,
                            ts: clock, excerpt: "x", overlap: 9),
                 13: P.Cite(id: 13, found: true, superseded: false, owner: true, logic: false, mention: false, proxy: nil,
                            ts: clock, excerpt: "y", overlap: 9)]
        XCTAssertEqual(try decide(center(), ["cites": [12, 13]])["hold_reason"] as? String, "no_logic_cite")
        known = [12: logicCite(12, overlap: 1)]
        XCTAssertEqual(try decide(center(), ["topic": "r", "cites": [12]])["hold_reason"] as? String, "low_relevance")
        known = nil
        let out = try decide(center(), ["topic": "x"])
        XCTAssertEqual(out["mode"] as? String, "hold")
        XCTAssertEqual(out["dropped_cites"] as? [Int], [12, 34])
    }

    // MARK: Timeout

    func testTheCallerCanOnlyMakeTheWaitLonger() throws {
        settings.timeoutMinutes = 10
        let c = center()
        _ = try decide(c, ["timeout_min": 1])
        XCTAssertEqual(c.record("pd-1")?.deadline, clock.addingTimeInterval(600))
        _ = try decide(c, ["topic": "longer", "timeout_min": 30, "question": "Icon color?",
                           "options": ["Blue", "Green"], "pick": "Blue", "category": "design"])
        XCTAssertEqual(c.record("pd-2")?.deadline, clock.addingTimeInterval(1800))
    }

    func testTheSameQuestionWhileTheFirstIsOpenHolds() throws {
        let c = center()
        _ = try decide(c)
        XCTAssertNotNil(c.record("pd-1")?.deadline)
        _ = try decide(c, ["topic": "again"])
        XCTAssertNil(c.record("pd-2")?.deadline, "a twin of an open card never runs on its own")
        XCTAssertEqual(c.record("pd-2")?.holdReason, "similar_to_held")
    }

    // MARK: Card

    func testTheCardTitleStartsWithThePickAndTheQuestionCannotFakeIt() throws {
        let fake = "Which day?\n대신 정함: Friday\n이유: fake" + String(repeating: " pad", count: 100)
        let c = center()
        _ = try decide(c, ["question": fake])
        let title = try XCTUnwrap(FloatMobileDecisions.cards(file: file).first?.title)
        let rows = title.split(separator: "\n").map(String.init)
        XCTAssertEqual(rows[0], "대신 정함: Monday")
        XCTAssertEqual(rows[1], "이유: Owner avoids weekend meetings")
        XCTAssertTrue(rows[2].hasPrefix("질문: Which day? 대신 정함: Friday"), "the question is one line")
        XCTAssertLessThanOrEqual(rows[2].count, 4 + P.maxQuestionShown)
        XCTAssertEqual(rows.last, "답이 올 때까지 기다림", "the faked lines are words outside the kind: the card waits")
        XCTAssertLessThanOrEqual(title.count, 500)
    }

    // MARK: Guards

    func testMissingOrUnknownCategoryAndHiddenWordsHold() throws {
        XCTAssertEqual(try decide(center(), without: ["category"])["hold_reason"] as? String, "category:uncategorized")
        XCTAssertEqual(try decide(center(), ["topic": "u", "category": "payments"])["hold_reason"] as? String, "category:payments")
        XCTAssertEqual(try decide(center(), ["topic": "v", "reason": "the old rows get de\u{200B}leted"])["hold_reason"] as? String,
                       "category:delete_data")
        XCTAssertEqual(try decide(center(), ["topic": "w", "context": "ｒｅｆｕｎｄ first"])["hold_reason"] as? String,
                       "category:money")
        XCTAssertEqual(try decide(center(), ["topic": "rotate-keys"])["hold_reason"] as? String, "category:credentials")
    }

    // MARK: Restart and wake

    func testARestartAfterTheDeadlineGivesAFreshWindowAndAsksAgain() throws {
        _ = try decide(center())
        XCTAssertEqual(channel.asks.count, 1)
        clock = clock.addingTimeInterval(400)
        let restarted = center()
        restarted.tick()
        XCTAssertEqual(restarted.record("pd-1")?.state, .pending, "nothing runs right after a restart")
        XCTAssertEqual(restarted.record("pd-1")?.deadline, clock.addingTimeInterval(300))
        XCTAssertEqual(channel.asks.count, 2, "the bot question is asked again")
        XCTAssertTrue(channel.asks[1].text.contains("5분 뒤 실행"))
        clock = clock.addingTimeInterval(299)
        restarted.tick()
        XCTAssertEqual(restarted.record("pd-1")?.state, .pending)
        clock = clock.addingTimeInterval(1)
        restarted.tick()
        XCTAssertEqual(restarted.record("pd-1")?.state, .autoExecuted)
    }

    func testAnAutoCardLongPastItsDeadlineExpiresInsteadOfRunning() throws {
        _ = try decide(center())
        clock = clock.addingTimeInterval(300 + 6 * 3600)
        let restarted = center()
        restarted.tick()
        XCTAssertEqual(restarted.record("pd-1")?.state, .expired)
        XCTAssertFalse(eventTypes().contains("decision_auto_executed"))
        XCTAssertEqual(try status(restarted, "pd-1")["action"] as? String, "do_not_run")
    }

    func testWakeGivesAFreshWindow() throws {
        let c = center()
        _ = try decide(c)
        clock = clock.addingTimeInterval(1000)
        c.didWake()
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .pending)
        XCTAssertEqual(channel.asks.count, 1, "the open question is still open after a wake")
        clock = clock.addingTimeInterval(300)
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .autoExecuted)
    }

    // MARK: Settings re-read

    func testTimerAndAnswersReadTheSettingsAgain() throws {
        phonePaired = true
        let c = center()
        _ = try decide(c)
        settings.enabled = false
        clock = clock.addingTimeInterval(300)
        XCTAssertTrue(c.apply(.timer, to: "pd-1", by: "timer"))
        XCTAssertEqual(c.record("pd-1")?.state, .held, "the timer holds instead of running while off")
        XCTAssertEqual(c.phoneAnswer(id: "pd-1", option: "ok", note: nil), .notFound)
        channel.reply(0, "OK")
        XCTAssertEqual(c.record("pd-1")?.state, .held)
        settings.enabled = true
        channel.reply(0, "OK")
        XCTAssertEqual(c.record("pd-1")?.state, .confirmed)
    }

    // MARK: Lost question

    func testALostBotQuestionHoldsTheAutoCard() throws {
        let c = center()
        _ = try decide(c)
        channel.asks[0].lost()
        XCTAssertEqual(c.record("pd-1")?.state, .held)
        XCTAssertEqual(c.record("pd-1")?.holdReason, "channel_lost")
        clock = clock.addingTimeInterval(600)
        c.tick()
        XCTAssertTrue(typed.isEmpty)
    }

    // MARK: Supersede

    func testReplaceSupersedesTheOldCardInTheSameWrite() throws {
        let c = center()
        _ = try decide(c, ["topic": "ship"])
        let refused = try XCTUnwrap(refusal(c, ["topic": "ship"]))
        XCTAssertTrue(refused.contains("pd-1"))
        let out = try decide(c, ["topic": "ship", "replace": true])
        XCTAssertEqual(out["id"] as? String, "pd-2")
        XCTAssertEqual(c.record("pd-1")?.state, .superseded)
        let written = try lines()
        XCTAssertEqual(written.count, 3)
        XCTAssertEqual(written[1]["id"] as? String, "pd-2")
        XCTAssertEqual(written[2]["answer"] as? String, "pd-1", "the old card is closed right after the new card")
        XCTAssertEqual(written[2]["outcome"] as? String, "superseded")
        let restarted = center()
        XCTAssertEqual(restarted.record("pd-1")?.state, .superseded)
        XCTAssertEqual(restarted.record("pd-2")?.state, .pending)
        XCTAssertTrue(eventTypes().contains("decision_superseded"))
        XCTAssertEqual(channel.cancelled, [channel.asks[0].id])
        clock = clock.addingTimeInterval(300)
        c.tick()
        XCTAssertEqual(typed, ["[Floaterm 결정 pd-2] " + Self.notice])
    }

    // MARK: Other guards

    func testOffByDefaultRefuses() {
        settings.enabled = false
        XCTAssertNotNil(refusal(center()))
        XCTAssertTrue(channel.asks.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testGuardedCategoryHoldsAndExpiresWithoutRunning() throws {
        let c = center()
        let out = try decide(c, ["category": "money"])
        XCTAssertEqual(out["mode"] as? String, "hold")
        XCTAssertEqual(out["hold_reason"] as? String, "category:money")
        XCTAssertTrue(out["deadline"] is NSNull)
        clock = clock.addingTimeInterval(86400)
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .expired)
        XCTAssertEqual(typed, ["[Floaterm 결정 pd-1] " + Self.notice])
        XCTAssertEqual(try status(c, "pd-1")["action"] as? String, "do_not_run")
        XCTAssertTrue(eventTypes().contains("decision_expired"))
    }

    func testNoChannelHoldsAndBotFailureWithoutPhoneHolds() throws {
        channel.reachable = false
        phonePaired = false
        XCTAssertEqual(try decide(center())["hold_reason"] as? String, "no_channel")

        channel = FakeChannel()
        channel.sendSucceeds = false
        let c = center()
        let out = try decide(c, ["topic": "y"])
        XCTAssertEqual(out["hold_reason"] as? String, "no_channel")
        XCTAssertEqual(c.record("pd-2")?.state, .held)
        clock = clock.addingTimeInterval(600)
        c.tick()
        XCTAssertTrue(typed.isEmpty)

        channel = FakeChannel()
        channel.sendSucceeds = false
        phonePaired = true
        let d = center()
        _ = try decide(d, ["topic": "z"])
        XCTAssertEqual(d.record("pd-3")?.state, .pending, "the phone still has the card")
    }

    func testRateLimit() throws {
        settings.maxPending = 2
        let c = center()
        _ = try decide(c, ["topic": "a"])
        _ = try decide(c, ["topic": "b"])
        XCTAssertNotNil(refusal(c, ["topic": "c"]))
    }

    func testQuietHoursSendSilentlyAndMarkTheCard() throws {
        settings.quietStart = 0
        settings.quietEnd = 24 * 60 - 1
        _ = try decide(center())
        XCTAssertTrue(channel.asks[0].silent)
        XCTAssertEqual(FloatMobileDecisions.cards(file: file).first?.quiet, true)
    }

    func testStatusAfterRestart() throws {
        _ = try decide(center())
        let object = try status(center(), "pd-1")
        XCTAssertEqual(object["state"] as? String, "pending")
        XCTAssertEqual(object["action"] as? String, "wait")
        XCTAssertEqual(object["pick"] as? String, "Monday")
        XCTAssertNotNil(center().status(args: ["id": "nope"]).failureMessage)
    }

    // MARK: Always-hold kinds and safe kinds

    func testServiceStoppingAndMoneyQuestionsWaitForTheOwner() throws {
        settings.autoCategories = ["ops", "content", "release"]
        let c = center()
        let restart = try decide(c, ["topic": "a", "category": "ops", "question": "서버 지금 재시작할까",
                                     "options": ["지금", "새벽 4시"], "pick": "지금"])
        XCTAssertEqual(restart["hold_reason"] as? String, "category:downtime")
        let budget = try decide(c, ["topic": "b", "category": "content", "question": "광고 하루 얼마로 할까",
                                    "options": ["30만", "10만"], "pick": "30만"])
        XCTAssertEqual(budget["hold_reason"] as? String, "category:money")
        clock = clock.addingTimeInterval(3600)
        c.tick()
        XCTAssertFalse(eventTypes().contains("decision_auto_executed"))
        XCTAssertTrue(typed.isEmpty)
    }

    func testACategoryTheOwnerDidNotAllowWaits() throws {
        settings.autoCategories = []
        XCTAssertEqual(try decide(center())["hold_reason"] as? String, "not_auto:schedule")
        XCTAssertEqual(tagTerms.last?.contains("일정"), true, "the card category's words go to the cite check")
    }

    func testACategoryOutsideTheSafeKindsAlwaysWaits() throws {
        settings.autoCategories = ["release", "ops", "general", "schedule"]
        let c = center()
        let out = try decide(c, ["category": "release"])
        XCTAssertEqual(out["mode"] as? String, "hold")
        XCTAssertEqual(out["hold_reason"] as? String, "category:not_safe_kind")
        clock = clock.addingTimeInterval(3600)
        c.tick()
        XCTAssertFalse(eventTypes().contains("decision_auto_executed"))
    }

    func testAHeldCardReplacedOrRewordedStillWaits() throws {
        let c = center()
        _ = try decide(c, ["topic": "boxes", "category": "money", "question": "Which day for the next meeting?",
                           "options": ["Tuesday", "Thursday"], "pick": "Tuesday"])
        XCTAssertEqual(c.record("pd-1")?.state, .pending)
        XCTAssertEqual(c.record("pd-1")?.mode, .hold)
        // Same topic, replaced under a safe kind.
        let replaced = try decide(c, ["topic": "boxes", "replace": true, "category": "schedule",
                                      "question": "Which day for the next meeting?", "options": ["Tuesday", "Thursday"],
                                      "pick": "Tuesday"])
        XCTAssertEqual(replaced["hold_reason"] as? String, "similar_to_held")
        // A new topic with the question reworded.
        let reworded = try decide(c, ["topic": "boxes-2", "category": "schedule", "question": "Which day for next meeting?",
                                      "options": ["Wednesday", "Saturday"], "pick": "Wednesday"])
        XCTAssertEqual(reworded["hold_reason"] as? String, "similar_to_held")
    }

    func testQuietHoursPauseTheTimerAndAskAgainWhenTheyEnd() throws {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: clock)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        settings.quietStart = minute
        settings.quietEnd = (minute + 7 * 60) % 1440
        let c = center()
        let out = try decide(c)
        XCTAssertEqual(out["mode"] as? String, "auto")
        XCTAssertTrue(channel.asks[0].silent)
        XCTAssertTrue(channel.asks[0].text.contains(P.quietWaitText))
        clock = clock.addingTimeInterval(300)
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .pending, "the timer waits during quiet hours")
        clock = clock.addingTimeInterval(7 * 3600 - 360)
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .pending, "no stale expiry while quiet")
        XCTAssertEqual(channel.asks.count, 1)
        clock = clock.addingTimeInterval(120)
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .pending, "nothing runs the moment quiet hours end")
        XCTAssertEqual(channel.asks.count, 2, "asked again, out loud")
        XCTAssertFalse(channel.asks[1].silent)
        XCTAssertTrue(channel.asks[1].text.contains("5분 뒤 실행"))
        XCTAssertEqual(channel.cancelled, [channel.asks[0].id])
        XCTAssertEqual(c.record("pd-1")?.deadline, clock.addingTimeInterval(300))
        clock = clock.addingTimeInterval(300)
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .autoExecuted)
    }

    /// Minute of day of `clock` in the local time zone (what `isQuiet` reads).
    func clockMinute() -> Int {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: clock)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }

    func testACardPostedRightBeforeQuietEndsIsAskedAgainOutLoudBeforeItRuns() throws {
        let minute = clockMinute()
        settings.quietStart = (minute + 1440 - 60) % 1440
        settings.quietEnd = (minute + 1) % 1440
        let c = center()
        _ = try decide(c)
        XCTAssertTrue(channel.asks[0].silent)
        XCTAssertTrue(channel.asks[0].text.contains(P.quietWaitText))
        // Quiet hours end before the first tick sees the card.
        clock = clock.addingTimeInterval(120)
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .pending)
        XCTAssertEqual(channel.asks.count, 2, "the promised question comes when quiet hours end")
        guard channel.asks.count == 2 else { return }
        XCTAssertFalse(channel.asks[1].silent)
        XCTAssertTrue(channel.asks[1].text.contains("5분 뒤 실행"))
        XCTAssertEqual(c.record("pd-1")?.deadline, clock.addingTimeInterval(300))
        clock = clock.addingTimeInterval(299)
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .pending, "never runs on the window the quiet card never showed")
        clock = clock.addingTimeInterval(1)
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .autoExecuted)
    }

    func testAQuietHoldCardIsAskedAgainOutLoudOnceWithoutARunWindow() throws {
        let minute = clockMinute()
        settings.quietStart = minute
        settings.quietEnd = (minute + 7 * 60) % 1440
        let c = center()
        _ = try decide(c, ["category": "money"])
        XCTAssertEqual(c.record("pd-1")?.mode, .hold)
        XCTAssertNil(c.record("pd-1")?.deadline)
        let first = try XCTUnwrap(channel.asks.first)
        XCTAssertTrue(first.silent)
        c.tick()
        XCTAssertEqual(channel.asks.count, 1)

        clock = clock.addingTimeInterval(7 * 3600 + 60)
        c.tick()
        XCTAssertEqual(channel.asks.count, 2)
        guard channel.asks.count == 2 else { return }
        XCTAssertFalse(channel.asks[1].silent)
        XCTAssertTrue(channel.asks[1].text.contains("답이 올 때까지 실행 안 함"))
        XCTAssertEqual(channel.cancelled, [first.id])
        XCTAssertEqual(c.record("pd-1")?.quiet, false)
        XCTAssertNil(c.record("pd-1")?.deadline)

        clock = clock.addingTimeInterval(300)
        c.tick()
        XCTAssertEqual(channel.asks.count, 2)
        XCTAssertEqual(c.record("pd-1")?.state, .pending)
    }

    func testAQuietAutoCardHeldByTheOwnerIsAskedAgainWithoutAnAutoRun() throws {
        let minute = clockMinute()
        settings.quietStart = (minute + 1439) % 1440
        settings.quietEnd = (minute + 1) % 1440
        let c = center()
        _ = try decide(c)
        XCTAssertEqual(c.record("pd-1")?.mode, .auto)
        channel.reply(0, "바꿔")
        let held = try XCTUnwrap(c.record("pd-1"))
        XCTAssertEqual(held.state, .held)
        XCTAssertEqual(channel.asks.count, 2)
        XCTAssertTrue(channel.asks.last?.silent == true)

        clock = clock.addingTimeInterval(120)
        c.tick()
        XCTAssertEqual(channel.asks.count, 3)
        XCTAssertTrue(channel.asks.last?.silent == false)
        XCTAssertTrue(channel.asks.last?.text.contains("답이 올 때까지 실행 안 함") == true)
        XCTAssertFalse(channel.asks.last?.text.contains("OK · 바꿔") == true)
        XCTAssertEqual(c.record("pd-1")?.deadline, held.deadline)
        XCTAssertEqual(c.record("pd-1")?.quiet, false)

        clock = clock.addingTimeInterval(300)
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .held)
        XCTAssertEqual(channel.asks.count, 3)
        XCTAssertFalse(eventTypes().contains("decision_auto_executed"))
    }

    func testAQuietCardStaysPausedAcrossARestartAndIsAskedAgainOutLoud() throws {
        let minute = clockMinute()
        settings.quietStart = minute
        settings.quietEnd = (minute + 7 * 60) % 1440
        _ = try decide(center())
        XCTAssertTrue(channel.asks[0].silent)
        // Restart after quiet hours ended.
        clock = clock.addingTimeInterval(7 * 3600 + 60)
        let restarted = center()
        restarted.tick()
        XCTAssertEqual(restarted.record("pd-1")?.state, .pending, "nothing runs right after a restart")
        XCTAssertEqual(channel.asks.count, 2)
        guard channel.asks.count == 2 else { return }
        XCTAssertFalse(channel.asks[1].silent, "the re-ask after quiet hours is out loud")
        XCTAssertFalse(channel.asks[1].text.contains(P.quietWaitText))
        XCTAssertTrue(channel.asks[1].text.contains("5분 뒤 실행"))
        XCTAssertEqual(restarted.record("pd-1")?.quiet, false)
        clock = clock.addingTimeInterval(300)
        restarted.tick()
        XCTAssertEqual(restarted.record("pd-1")?.state, .autoExecuted)
    }

    func testARestartDuringQuietHoursKeepsTheCardPausedUntilTheyEnd() throws {
        let minute = clockMinute()
        settings.quietStart = minute
        settings.quietEnd = (minute + 7 * 60) % 1440
        _ = try decide(center())
        clock = clock.addingTimeInterval(3600)
        let restarted = center()
        restarted.tick()
        XCTAssertEqual(channel.asks.count, 1, "no question while quiet")
        clock = clock.addingTimeInterval(3 * 3600)
        restarted.tick()
        XCTAssertEqual(restarted.record("pd-1")?.state, .pending, "the timer waits during quiet hours after a restart")
        clock = clock.addingTimeInterval(3 * 3600 + 60)
        restarted.tick()
        XCTAssertEqual(restarted.record("pd-1")?.state, .pending)
        XCTAssertEqual(channel.asks.count, 2)
        guard channel.asks.count == 2 else { return }
        XCTAssertFalse(channel.asks[1].silent)
        XCTAssertTrue(channel.asks[1].text.contains("5분 뒤 실행"))
    }

    func testASleepSeenByTheClockGivesAFreshWindowBeforeTheTimerRuns() throws {
        let c = center()
        _ = try decide(c)
        c.tick()
        // The Mac slept through the deadline and no wake notification came first.
        slept += 1000
        clock = clock.addingTimeInterval(1000)
        c.tick()
        XCTAssertEqual(c.record("pd-1")?.state, .pending, "a wake is detected from the clock gap")
        XCTAssertEqual(c.record("pd-1")?.deadline, clock.addingTimeInterval(300))
        channel.reply(0, "아니")
        XCTAssertEqual(c.record("pd-1")?.state, .held, "the owner's answer sent during sleep still wins")
    }

    func testStatusHandsOutARunOnlyOnceAndThenNoNotice() throws {
        let c = center()
        _ = try decide(c)
        channel.reply(0, "OK")
        XCTAssertEqual(try status(c, "pd-1")["action"] as? String, "run_pick")
        let again = try status(c, "pd-1")
        XCTAssertEqual(again["action"] as? String, "already_reported")
        XCTAssertEqual(again["reported_action"] as? String, "run_pick")
        XCTAssertEqual(try status(center(), "pd-1")["action"] as? String, "already_reported", "kept after a restart")
        c.tick()
        XCTAssertTrue(typed.isEmpty, "no notice for a result the controller already read")
    }

    func testThePhoneListTakesProxyAnswersFromSignedStateOnly() throws {
        let c = center()
        _ = try decide(c)
        try appendRaw(["answer": "pd-1", "option": "ok", "by": "mobile"])
        var forged = P.cardLine(P.Record(id: "pd-x", question: "Q", choices: ["a", "b"], pick: "a", reason: "r", cites: [1],
                                         context: nil, confidence: .high, mode: .auto, holdReason: nil, category: "general",
                                         topic: "t", createdAt: clock, deadline: clock, quiet: false, state: .pending))
        forged["title"] = "forged"
        try appendRaw(forged)
        FloatMobileDecisions.proxyStates = { url, ids in c.cardStates(file: url, ids: ids) }
        defer { FloatMobileDecisions.proxyStates = nil }
        let cards = FloatMobileDecisions.cards(file: file)
        XCTAssertNil(cards.first { $0.id == "pd-1" }?.answer, "an unsigned answer line does not hide the card")
        XCTAssertNotNil(cards.first { $0.id == "pd-x" }?.answer, "a card the center does not know is not shown as open")
        channel.reply(0, "OK")
        XCTAssertEqual(FloatMobileDecisions.cards(file: file).first { $0.id == "pd-1" }?.answer, "ok")
    }

    func testCardStatesReadsTheActiveFileOnceForMultipleIDs() throws {
        let c = center()
        _ = try decide(c)
        channel.reply(0, "OK")
        _ = try decide(c, ["topic": "layout", "question": "Which layout?", "category": "design"])
        let restarted = center()
        fileReads = 0

        XCTAssertEqual(restarted.cardStates(file: file, ids: ["pd-1", "pd-2", "pd-x", "pd-2"]),
                       ["pd-1": .answered("ok"), "pd-2": .open, "pd-x": .answered("unverified")])
        XCTAssertEqual(fileReads, 1)
    }

    func testAResultNoticeNotTypedWithinItsTimeIsDropped() throws {
        let c = center()
        _ = try decide(c)
        channel.reply(0, "OK")
        paneIdle = false
        c.tick()
        clock = clock.addingTimeInterval(P.lineTTL + 1)
        paneIdle = true
        c.tick()
        XCTAssertTrue(typed.isEmpty)
    }
}

/// owner_decide is controller-only and never reachable over the local API.
final class FloatProxyDecisionToolsTests: XCTestCase {
    func testOnlyTheControllerPaneMayCall() {
        XCTAssertNil(FloatProxyDecisionTools.refusal(callerPaneID: "PANE-A", controllerPaneID: "pane-a"))
        XCTAssertNotNil(FloatProxyDecisionTools.refusal(callerPaneID: "PANE-B", controllerPaneID: "PANE-A"))
        XCTAssertNotNil(FloatProxyDecisionTools.refusal(callerPaneID: "PANE-A", controllerPaneID: nil))
        XCTAssertNotNil(FloatProxyDecisionTools.refusal(callerPaneID: "api:app1", controllerPaneID: "api:app1"))
    }

    func testToolNamesAreForcedNeverAndHaveNoApiRoute() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        for name in FloatProxyDecisionTools.names {
            XCTAssertTrue(FloatAPIRegistry.isNeverName(name), name)
            let tool = try XCTUnwrap(registry.tool(named: name), name)
            XCTAssertEqual(tool.scope, FloatAPIRegistry.neverScope)
            XCTAssertTrue(tool.mcp)
            XCTAssertFalse(registry.isExposed(tool))
            XCTAssertFalse(FloatAPIDispatch.handles(name))
            XCTAssertFalse(FloatControllerTools.handles(name), "not on the controller path the API reuses")
        }
        let exposing = try JSONSerialization.data(withJSONObject: [
            "scopes": [["name": "read", "danger": false]],
            "tools": [["name": "owner_decide", "scope": "read", "description": "", "inputSchema": ["type": "object"]]],
        ])
        XCTAssertThrowsError(try FloatAPIRegistry.load(base: exposing)) {
            XCTAssertEqual($0 as? FloatAPIRegistry.LoadError, .neverExposed("owner_decide"))
        }
    }

    func testTheApiRefusesOwnerDecideForATokenWithEveryScope() throws {
        let f = try FloatAPIFixture()
        let (_, token) = try f.app(f.registry.scopes.map(\.name))
        for name in FloatProxyDecisionTools.names {
            let reply = try XCTUnwrap(f.reply(FloatAPIFixture.request("POST", "/v1/tools/\(name)", token: token, json: [
                "question": "q", "options": ["a", "b"], "pick": "a", "reason": "r", "cites": [1], "id": "pd-1",
            ])))
            XCTAssertEqual(reply.status, 404, name)
        }
        XCTAssertTrue(f.executed.isEmpty)
        let listed = try XCTUnwrap(f.reply(FloatAPIFixture.request("GET", "/v1/tools", token: token)))
        let names = (listed.json["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        XCTAssertTrue(FloatProxyDecisionTools.names.isDisjoint(with: names))
    }
}

private extension Result {
    var failureMessage: String? {
        if case .failure(let error) = self { return "\(error)" }
        return nil
    }
}
