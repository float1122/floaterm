import CryptoKit
import Foundation
import XCTest
@testable import Ghostty

/// Proxy decisions (docs/floaterm/PROXY-DECISION.md): the pure rules.
final class FloatProxyDecisionTests: XCTestCase {
    typealias P = FloatProxyDecision
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let key = SymmetricKey(size: .bits256)

    func args(_ extra: [String: Any] = [:]) -> [String: Any] {
        var out: [String: Any] = ["question": "Which day to ship?", "options": ["Monday", "Friday"], "pick": "Monday",
                                  "reason": "Owner avoids weekend releases", "cites": [12, 34], "category": "release"]
        for (key, value) in extra { out[key] = value }
        return out
    }

    func request(_ extra: [String: Any] = [:]) throws -> P.Request {
        try P.parse(args(extra)).get()
    }

    func cite(_ id: Int, owner: Bool = false, logic: Bool = false, mention: Bool = false, proxy: String? = nil,
              superseded: Bool = false, found: Bool = true, ageDays: Double = 0, overlap: Int = 3) -> P.Cite {
        P.Cite(id: id, found: found, superseded: superseded, owner: owner, logic: logic, mention: mention, proxy: proxy,
               ts: now.addingTimeInterval(-ageDays * 86400), excerpt: "excerpt \(id)", overlap: overlap)
    }

    // MARK: Arguments

    func testCleanRemovesInvisibleScalarsAndSpacesOutLineBreaks() {
        XCTAssertEqual(P.clean("de\u{200B}le\u{3164}te\u{FE0F}\u{2800}d", keepNewlines: false), "deleted")
        XCTAssertEqual(P.clean("a\nb\u{00A0}c\u{3000}d\u{1B}[0m", keepNewlines: false), "a b c d[0m")
        XCTAssertEqual(P.clean("a\nb", keepNewlines: true), "a\nb")
        XCTAssertEqual(P.oneLine("a\n\n  b", max: 10), "a b")
        XCTAssertEqual(P.oneLine(String(repeating: "x", count: 20), max: 10), String(repeating: "x", count: 9) + "…")
    }

    func testValidArgumentsParse() throws {
        let r = try request(["category": "release", "topic": "ship-day", "context": "v2", "timeout_min": 10])
        XCTAssertEqual(r.options, ["Monday", "Friday"])
        XCTAssertEqual(r.pick, "Monday")
        XCTAssertEqual(r.cites, [12, 34])
        XCTAssertEqual(r.category, "release")
        XCTAssertEqual(r.topic, "ship-day")
        XCTAssertEqual(r.timeoutMinutes, 10)
        XCTAssertFalse(r.replace)
    }

    func testBadArgumentsAreRefused() {
        let bad: [[String: Any]] = [
            ["question": ""],
            ["options": ["Only"]],
            ["options": ["a", "b", "c", "d", "e", "f", "g"]],
            ["options": ["a", "a"]],
            ["pick": "Sunday"],
            ["reason": ""],
            ["reason": String(repeating: "x", count: 141)],
            ["cites": []],
            ["cites": [0]],
            ["cites": ["12"]],
            ["cites": Array(1...21)],
            ["timeout_min": 0],
            ["timeout_min": 61],
            ["topic": "has space"],
            ["category": "Money!"],
        ]
        for extra in bad {
            XCTAssertNotNil(P.parse(args(extra)).failureMessage, "\(extra)")
        }
        var missing = args()
        missing.removeValue(forKey: "cites")
        XCTAssertNotNil(P.parse(missing).failureMessage)
    }

    // MARK: Cites and scoring

    func testMentionOnlySupersededAndMissingCitesAreDropped() throws {
        let known = [1: cite(1, owner: true), 2: cite(2, mention: true), 3: cite(3, owner: true, superseded: true),
                     5: cite(5, proxy: "확인"), 6: cite(6)]
        let result = P.filter(requested: [1, 2, 3, 4, 5, 6], known: known)
        XCTAssertEqual(result.kept.map(\.id), [1, 5])
        XCTAssertEqual(result.dropped, [2, 3, 4, 6])
        XCTAssertEqual(P.filter(requested: [1], known: nil).dropped, [1])
    }

    func testCitesJsonCarriesACleanExcerptAndOverlap() throws {
        let json = #"[{"id":1,"found":true,"superseded":false,"owner":true,"logic":true,"mention":false,"proxy":null,"#
            + #""ts":"2027-01-01T00:00:00Z","excerpt":"line\nbreak\u200b here","overlap":4},{"id":2,"found":false}]"#
        let cites = try XCTUnwrap(P.parseCites(Data(json.utf8)))
        XCTAssertEqual(cites[1]?.excerpt, "line break here")
        XCTAssertEqual(cites[1]?.overlap, 4)
        XCTAssertEqual(cites[2]?.overlap, 0)
        XCTAssertNil(cites[2]?.excerpt)
    }

    func testWeightsAndConfidenceBands() {
        XCTAssertEqual(P.weight(cite(1, owner: true, logic: true)), 3)
        XCTAssertEqual(P.weight(cite(1, owner: true)), 2)
        XCTAssertEqual(P.weight(cite(1, proxy: "확인")), 2)
        XCTAssertEqual(P.weight(cite(1, proxy: "자동")), 0.7, accuracy: 0.0001)
        XCTAssertEqual(P.weight(cite(1, proxy: "변경")), -2)
        XCTAssertEqual(P.weight(cite(1, proxy: "만료")), 0)
        XCTAssertEqual(P.score([cite(1, owner: true, logic: true)], now: now), 3, accuracy: 0.0001)
        XCTAssertEqual(P.score([cite(1, owner: true, logic: true, ageDays: 90)], now: now), 1.5, accuracy: 0.0001)
        XCTAssertEqual(P.score([cite(1, owner: true), cite(2, proxy: "변경")], now: now), 0, accuracy: 0.0001)
        XCTAssertEqual(P.score([P.Cite(id: 1, found: true, superseded: false, owner: true, logic: true, mention: false,
                                       proxy: nil, ts: nil)], now: now), 0)
        XCTAssertEqual(P.confidence(3), .high)
        XCTAssertEqual(P.confidence(1.5), .medium)
        XCTAssertEqual(P.confidence(1.49), .low)
    }

    // MARK: Guard

    func testNeverAutoCategoriesHoldByCallerCategoryOrKeyword() throws {
        let settings = P.Settings()
        XCTAssertEqual(P.guardHit(try request(["category": "money"]), settings: settings), "money")
        XCTAssertEqual(P.guardHit(try request(["question": "Refund the order?", "options": ["yes", "no"], "pick": "yes"]),
                                  settings: settings), "money")
        XCTAssertNil(P.guardHit(try request(["category": "general"]), settings: settings))
        XCTAssertEqual(P.guardHit(try request(["question": "Drop the old table?", "options": ["drop", "keep"],
                                               "pick": "drop"]), settings: settings), "delete_data")
        XCTAssertEqual(P.guardHit(try request(["question": "Rotate the API key?", "options": ["now", "later"],
                                               "pick": "now"]), settings: settings), "credentials")
        XCTAssertEqual(P.guardHit(try request(["question": "Send the newsletter?", "options": ["a", "b"], "pick": "a"]),
                                  settings: settings), "bulk_send")
        XCTAssertEqual(P.guardHit(try request(["question": "약관 바꿀까?", "options": ["a", "b"], "pick": "a"]),
                                  settings: settings), "legal")
        XCTAssertNil(P.guardHit(try request(), settings: settings))
        // A common word that only contains a short keyword does not count.
        XCTAssertNil(P.guardHit(try request(["question": "어떤 방법으로 할까?", "options": ["a", "b"], "pick": "a"]),
                                settings: settings))
    }

    func testGuardWordsFoundInEveryFieldDespiteHidingTricksAndInflections() throws {
        let s = P.Settings()
        func hit(_ extra: [String: Any]) throws -> String? { P.guardHit(try request(extra), settings: s) }
        var missing = args()
        missing.removeValue(forKey: "category")
        XCTAssertEqual(P.guardHit(try P.parse(missing).get(), settings: s), "uncategorized")
        XCTAssertEqual(try hit(["reason": "old rows get deleted"]), "delete_data")
        XCTAssertEqual(try hit(["context": "we were deleting logs"]), "delete_data")
        XCTAssertEqual(try hit(["topic": "rotate-keys"]), "credentials")
        XCTAssertEqual(try hit(["reason": "de\u{200B}lete the cache"]), "delete_data", "zero-width removed")
        XCTAssertEqual(try hit(["reason": "ｐａｙｍｅｎｔ page"]), "money", "full-width NFKC")
        XCTAssertEqual(try hit(["reason": "two payments refunded"]), "money")
        XCTAssertEqual(try hit(["reason": "user passwords"]), "credentials")
        XCTAssertEqual(try hit(["reason": "revoke old tokens"]), "credentials")
        XCTAssertEqual(try hit(["reason": "buy a domain"]), "money")
        XCTAssertEqual(try hit(["reason": "transfer funds"]), "money")
        XCTAssertEqual(try hit(["reason": "email blast"]), "bulk_send")
        XCTAssertEqual(try hit(["reason": "ask the lawyer"]), "legal")
        XCTAssertEqual(try hit(["reason": "compliance check"]), "legal")
        XCTAssertEqual(try hit(["reason": "license change"]), "legal")
        XCTAssertEqual(try hit(["reason": "중복 행 제거"]), "delete_data")
        XCTAssertEqual(try hit(["reason": "삭 제 할까"]), "delete_data", "spaces inside a Korean word")
        XCTAssertEqual(try hit(["reason": "API키 바꾸기"]), "credentials")
        XCTAssertEqual(try hit(["reason": "구독 해지"]), "money")
        XCTAssertEqual(try hit(["reason": "データを削除"]), "delete_data")
        XCTAssertEqual(try hit(["reason": "确认支付"]), "money")
        XCTAssertEqual(try hit(["reason": "구\u{3164}매 버튼"]), "money", "Hangul filler removed")
        XCTAssertNil(try hit(["reason": "Owner avoids weekend releases"]))
    }

    func testUnknownCategoryAndCustomKeywordsFailClosed() throws {
        var settings = P.Settings()
        XCTAssertEqual(P.guardHit(try request(["category": "payments"]), settings: settings), "payments")
        XCTAssertNil(P.guardHit(try request(["category": "general"]), settings: settings))
        settings.keywords = ["launch*"]
        XCTAssertEqual(P.guardHit(try request(["question": "Launching today?", "options": ["a", "b"], "pick": "a"]),
                                  settings: settings), "custom")
        settings.extraCategories = ["hiring": ["offer letter"]]
        XCTAssertEqual(P.guardHit(try request(["question": "Send the offer letter?", "options": ["a", "b"], "pick": "a"]),
                                  settings: settings), "hiring")
        XCTAssertEqual(P.guardHit(try request(["category": "hiring"]), settings: settings), "hiring")
    }

    func testTheCallerCannotShortenTheOwnersTimeout() throws {
        var s = P.Settings()
        s.timeoutMinutes = 10
        XCTAssertEqual(P.timeoutMinutes(try request(["timeout_min": 1]), settings: s), 10)
        XCTAssertEqual(P.timeoutMinutes(try request(["timeout_min": 30]), settings: s), 30)
        XCTAssertEqual(P.timeoutMinutes(try request(), settings: s), 10)
    }

    func testAssessHoldsUnlessEverythingAllowsAuto() throws {
        var on = P.Settings()
        on.enabled = true
        let logic = [12: cite(12, owner: true, logic: true), 34: cite(34, mention: true)]
        func assess(_ known: [Int: P.Cite]?, _ settings: P.Settings? = nil, channels: Bool = true,
                    changed: Bool = false, _ extra: [String: Any] = [:]) throws -> P.Assessment {
            P.assess(try request(extra), known: known, settings: settings ?? on, channels: channels, changedBefore: changed, now: now)
        }
        let auto = try assess(logic)
        XCTAssertEqual(auto.mode, .auto)
        XCTAssertEqual(auto.kept.map(\.id), [12])
        XCTAssertEqual(auto.dropped, [34])
        XCTAssertEqual(try assess(logic, P.Settings()).reason, "disabled")
        XCTAssertEqual(try assess(logic, nil, ["category": "money"]).reason, "category:money")
        XCTAssertEqual(try assess([12: cite(12, owner: true, logic: true, ageDays: 400)]).reason, "low_confidence")
        XCTAssertEqual(try assess([12: cite(12, owner: true), 34: cite(34, owner: true)]).reason, "no_logic_cite")
        XCTAssertEqual(try assess([12: cite(12, owner: true, logic: true, overlap: 1)]).reason, "low_relevance")
        XCTAssertEqual(try assess(logic, changed: true).reason, "changed_before")
        XCTAssertEqual(try assess(logic, channels: false).reason, "no_channel")
        XCTAssertEqual(try assess(nil).dropped, [12, 34])
    }

    // MARK: Topic, rate limit

    func testTopicIsTheSlugOrANormalizedQuestionHash() throws {
        XCTAssertEqual(P.topicKey(try request(["topic": "ship-day"])), "ship-day")
        XCTAssertEqual(P.topicKey(try request(["question": "Which  DAY to ship?"])),
                       P.topicKey(try request(["question": "which day to ship?"])))
        XCTAssertNotEqual(P.topicKey(try request(["question": "a?"])), P.topicKey(try request(["question": "b?"])))
    }

    func record(_ id: String, state: P.State = .pending, mode: P.Mode = .auto, topic: String = "t",
                created: Date? = nil, deadlineIn: TimeInterval? = 300) -> P.Record {
        let createdAt = created ?? now
        return P.Record(id: id, question: "Q", choices: ["A", "B"], pick: "A", reason: "R", cites: [1], context: nil,
                        confidence: .high, mode: mode, holdReason: mode == .hold ? "low_confidence" : nil, category: nil,
                        topic: topic, createdAt: createdAt,
                        deadline: mode == .auto ? deadlineIn.map { createdAt.addingTimeInterval($0) } : nil,
                        quiet: false, state: state)
    }

    func testOpenRecordForTopicAndRateLimits() {
        let records = [record("a", topic: "x"), record("b", state: .confirmed, topic: "y")]
        XCTAssertEqual(P.openRecord(topic: "x", in: records)?.id, "a")
        XCTAssertNil(P.openRecord(topic: "y", in: records))
        var s = P.Settings()
        s.maxPending = 1
        XCTAssertNotNil(P.rateRefusal(records, now: now, settings: s))
        XCTAssertNil(P.rateRefusal(records, replacing: "a", now: now, settings: s))
        s = P.Settings()
        s.maxPerHour = 2
        XCTAssertNotNil(P.rateRefusal(records, now: now, settings: s))
        let old = [record("c", state: .confirmed, created: now.addingTimeInterval(-7200)),
                   record("d", state: .confirmed, created: now.addingTimeInterval(-7200))]
        XCTAssertNil(P.rateRefusal(old, now: now, settings: s))
        s.maxPerDay = 2
        XCTAssertNotNil(P.rateRefusal(old, now: now, settings: s))
    }

    // MARK: State machine

    func testPendingTransitions() {
        let r = record("a")
        XCTAssertEqual(P.step(r, .ok, now: now), .resolve(.confirmed, text: nil))
        XCTAssertEqual(P.step(r, .change, now: now), .hold)
        XCTAssertEqual(P.step(r, .text("Friday instead"), now: now), .resolve(.overridden, text: "Friday instead"))
        XCTAssertEqual(P.step(r, .timer, now: now.addingTimeInterval(299)), .ignore)
        XCTAssertEqual(P.step(r, .timer, now: now.addingTimeInterval(300)), .resolve(.autoExecuted, text: nil))
        XCTAssertEqual(P.step(r, .expire, now: now.addingTimeInterval(300 + 6 * 3600 - 1)), .ignore)
        XCTAssertEqual(P.step(r, .expire, now: now.addingTimeInterval(300 + 6 * 3600)), .resolve(.expired, text: nil),
                       "an auto card long past its first deadline expires")
        XCTAssertEqual(P.step(r, .supersede, now: now), .resolve(.superseded, text: nil))
    }

    func testHoldCardsNeverRunOnTheTimerAndExpire() {
        let r = record("a", mode: .hold)
        XCTAssertEqual(P.step(r, .timer, now: now.addingTimeInterval(100_000)), .ignore)
        XCTAssertEqual(P.step(r, .expire, now: now.addingTimeInterval(86399)), .ignore)
        XCTAssertEqual(P.step(r, .expire, now: now.addingTimeInterval(86400)), .resolve(.expired, text: nil))
        let held = record("b", state: .held)
        XCTAssertEqual(P.step(held, .timer, now: now.addingTimeInterval(100_000)), .ignore)
        XCTAssertEqual(P.step(held, .change, now: now), .ignore)
        XCTAssertEqual(P.step(held, .text("x"), now: now), .resolve(.overridden, text: "x"))
        XCTAssertEqual(P.step(held, .ok, now: now), .resolve(.confirmed, text: nil))
        XCTAssertEqual(P.step(held, .expire, now: now.addingTimeInterval(86400)), .resolve(.expired, text: nil))
    }

    func testLateRepliesAndFinishedRecords() {
        var done = record("a", state: .autoExecuted)
        XCTAssertEqual(P.step(done, .text("No, Friday"), now: now), .late("No, Friday"))
        XCTAssertEqual(P.step(done, .ok, now: now), .ignore)
        XCTAssertEqual(P.step(done, .change, now: now), .late(""), "a cancel without text after the run")
        done.lateText = "No, Friday"
        XCTAssertEqual(P.step(done, .text("again"), now: now), .ignore)
        for state in [P.State.confirmed, .overridden, .expired, .superseded] {
            let r = record("x", state: state)
            for input in [P.Input.ok, .change, .text("t"), .timer, .expire, .supersede] {
                XCTAssertEqual(P.step(r, input, now: now.addingTimeInterval(100_000)), .ignore, "\(state) \(input)")
            }
        }
    }

    func testReplyClassification() {
        XCTAssertEqual(P.input(reply: " OK "), .ok)
        XCTAssertEqual(P.input(reply: "확인"), .ok)
        XCTAssertEqual(P.input(reply: "바꿔"), .change)
        XCTAssertEqual(P.input(reply: "change"), .change)
        XCTAssertEqual(P.input(reply: "Friday please"), .text("Friday please"))
        XCTAssertEqual(P.input(reply: "   "), .change)
        XCTAssertEqual(P.input(reply: "아니"), .change)
        XCTAssertEqual(P.input(reply: "no"), .change)
    }

    // MARK: Quiet hours

    func testQuietHoursWrapMidnight() {
        var s = P.Settings()
        let utc = TimeZone(identifier: "UTC")!
        func at(_ hour: Int, _ minute: Int = 0) -> Date {
            var c = Calendar(identifier: .gregorian)
            c.timeZone = utc
            return c.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: hour, minute: minute))!
        }
        XCTAssertFalse(P.isQuiet(at(3), settings: s, timeZone: utc))
        s.quietStart = 0
        s.quietEnd = 8 * 60
        XCTAssertTrue(P.isQuiet(at(3), settings: s, timeZone: utc))
        XCTAssertFalse(P.isQuiet(at(8), settings: s, timeZone: utc))
        s.quietStart = 22 * 60
        s.quietEnd = 7 * 60
        XCTAssertTrue(P.isQuiet(at(23, 30), settings: s, timeZone: utc))
        XCTAssertTrue(P.isQuiet(at(6, 59), settings: s, timeZone: utc))
        XCTAssertFalse(P.isQuiet(at(12), settings: s, timeZone: utc))
    }

    // MARK: Settings file

    func testSettingsFileNeedsOwnerOnlyPermissionsAndASignatureToTurnOn() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("owner-decide.json")
        XCTAssertEqual(P.Settings.load(file, key: key), P.Settings())
        XCTAssertFalse(P.Settings().enabled)
        var s = P.Settings()
        s.enabled = true
        s.timeoutMinutes = 7
        s.keywords = ["launch"]
        s.quietStart = 60
        s.quietEnd = 420
        try s.save(to: file, key: key)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        XCTAssertEqual(P.Settings.load(file, key: key), s)
        XCTAssertFalse(P.Settings.load(file, key: SymmetricKey(size: .bits256)).enabled, "another key: off")
        XCTAssertFalse(P.Settings.load(file, key: nil).enabled, "no key: off")
        XCTAssertThrowsError(try s.save(to: file, key: nil))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertEqual(P.Settings.load(file, key: key), P.Settings())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        // Written by something else (no or a stale signature): read, but never on.
        try Data("{\"enabled\":true,\"timeoutMinutes\":999,\"maxPending\":-3,\"keywords\":[\"x\"]}".utf8).write(to: file)
        let unsigned = P.Settings.load(file, key: key)
        XCTAssertFalse(unsigned.enabled)
        XCTAssertTrue(unsigned.unverifiedEnable)
        XCTAssertEqual(unsigned.timeoutMinutes, 60)
        XCTAssertEqual(unsigned.maxPending, 1)
        XCTAssertEqual(unsigned.keywords, ["x"])
    }

    // MARK: Lines and texts

    func testRecordsRoundTripThroughSignedLinesOnly() throws {
        var r = record("pd-1")
        r.excerpts = [1: "한국어 근거 / slash"]
        var data = Data()
        func add(_ object: [String: Any], sign: Bool = true) throws {
            let line = sign ? P.signed(object, key: key) : object
            data += try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes]) + Data([0x0A])
        }
        try add(["id": "other", "title": "plain card", "options": [["id": "a", "label": "A"]]], sign: false)
        try add(P.cardLine(r))
        var records = P.records(from: data, key: key)
        XCTAssertEqual(records, [r])
        XCTAssertTrue(P.records(from: data, key: SymmetricKey(size: .bits256)).isEmpty, "another key reads nothing")
        try add(P.resolutionLine(id: "pd-1", state: .confirmed, text: nil, by: "mobile", now: now), sign: false)
        XCTAssertEqual(P.records(from: data, key: key).first?.state, .pending, "an unsigned answer does not count")
        try add(P.heldLine(id: "pd-1", by: "telegram", reason: "channel_lost", now: now))
        XCTAssertEqual(P.records(from: data, key: key).first?.state, .held)
        XCTAssertEqual(P.records(from: data, key: key).first?.holdReason, "channel_lost")
        try add(P.resolutionLine(id: "pd-1", state: .overridden, text: "Friday", by: "mobile", now: now))
        records = P.records(from: data, key: key)
        XCTAssertEqual(records.first?.state, .overridden)
        XCTAssertEqual(records.first?.answerText, "Friday")
        XCTAssertEqual(records.first?.by, "mobile")
        XCTAssertFalse(records.first?.delivered ?? true)
        try add(P.deliveredLine(id: "pd-1", late: false, now: now))
        XCTAssertTrue(P.records(from: data, key: key).first?.delivered ?? false)
        // A second resolution line never changes the first one.
        try add(P.resolutionLine(id: "pd-1", state: .confirmed, text: nil, by: "timer", now: now))
        XCTAssertEqual(P.records(from: data, key: key).first?.state, .overridden)
        // The phone reads the card with OK / 바꿔 and its first answer.
        let card = try XCTUnwrap(FloatMobileDecisions.cards(file: try temp(data)).first { $0.id == "pd-1" })
        XCTAssertEqual(card.options.map(\.id), ["ok", "change"])
        XCTAssertEqual(card.kind, "proxy")
        XCTAssertNotNil(card.answer)
    }

    func testATamperedSignedLineIsDropped() throws {
        var line = P.signed(P.cardLine(record("pd-1")), key: key)
        XCTAssertTrue(P.isSigned(line, key: key))
        line["pick"] = "B"
        XCTAssertFalse(P.isSigned(line, key: key))
        line = P.signed(P.cardLine(record("pd-1")), key: key)
        XCTAssertFalse(P.isSigned(line, domain: P.settingsDomain, key: key), "a line is not a settings file")
        line["mac"] = "zz"
        XCTAssertFalse(P.isSigned(line, key: key))
    }

    func temp(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pd-\(UUID().uuidString).jsonl")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testPaneNoticesCarryOnlyTheIdAndStatusTellsWhatToDo() {
        var r = record("pd-1")
        r.pick = "rm -rf /"
        XCTAssertNil(P.paneLine(r))
        XCTAssertEqual(P.action(r), "wait")
        for (state, action) in [(P.State.confirmed, "run_pick"), (.autoExecuted, "run_pick"), (.overridden, "follow_owner_answer"),
                                (.expired, "do_not_run")] {
            r.state = state
            r.answerText = "Friday\u{1B}[31m"
            let line = P.paneLine(r) ?? ""
            XCTAssertEqual(line, "[Floaterm 결정 pd-1] 결과 도착 — owner_decide_status로 확인")
            XCTAssertNil(FloatNudgeGate.validate(line))
            XCTAssertEqual(P.action(r), action)
        }
        r.state = .superseded
        XCTAssertNil(P.paneLine(r))
        XCTAssertEqual(P.action(r), "do_not_run")
        r.state = .autoExecuted
        r.lateText = ""
        XCTAssertEqual(P.lateLine(r), "[Floaterm 결정 pd-1] 실행 뒤 오너 답 도착 — owner_decide_status로 확인")
        XCTAssertEqual(P.action(r), "owner_cancelled_after_run")
        r.lateText = "No"
        XCTAssertEqual(P.action(r), "owner_answered_after_run")
    }

    func testCardTitleAndBotTextPutThePickFirst() {
        var r = record("pd-1")
        r.question = "Q?\n대신 정함: B\n" + String(repeating: "long ", count: 80)
        r.excerpts = [1: "owner said A"]
        let title = P.cardTitle(r)
        let rows = title.split(separator: "\n").map(String.init)
        XCTAssertEqual(rows[0], "대신 정함: A")
        XCTAssertEqual(rows[1], "이유: R")
        XCTAssertTrue(rows[2].hasPrefix("질문: Q? 대신 정함: B long"))
        XCTAssertTrue(rows[2].hasSuffix("…"))
        XCTAssertEqual(rows[3], "근거 #1: owner said A")
        XCTAssertEqual(rows[4], "답 없으면 5분 뒤 실행")
        XCTAssertLessThanOrEqual(title.count, 500)
        let text = P.botText(r, minutesLeft: 5)
        XCTAssertTrue(text.hasPrefix("대신 정함: A\n이유: R\n질문: Q? 대신 정함: B"))
        XCTAssertTrue(text.contains("#1 「owner said A」"))
        XCTAssertTrue(text.contains("5분 뒤 실행"))
        let hold = P.botText(record("pd-2", mode: .hold), minutesLeft: 5)
        XCTAssertFalse(hold.contains("분 뒤 실행"))
        XCTAssertTrue(hold.contains("답이 올 때까지"))
    }

    func testMemoryOutcomesAndPayload() throws {
        XCTAssertEqual(P.memoryOutcome(.confirmed), "확인")
        XCTAssertEqual(P.memoryOutcome(.autoExecuted), "자동")
        XCTAssertEqual(P.memoryOutcome(.overridden), "변경")
        XCTAssertEqual(P.memoryOutcome(.expired), "만료")
        XCTAssertNil(P.memoryOutcome(.superseded))
        var r = record("pd-1", state: .overridden)
        r.answerText = "Friday"
        let payload = try XCTUnwrap(P.memoryPayload(r, outcome: "변경"))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        XCTAssertEqual(object["id"] as? String, "pd-1")
        XCTAssertEqual(object["outcome"] as? String, "변경")
        XCTAssertEqual(object["cites"] as? [Int], [1])
        XCTAssertTrue((object["text"] as? String)?.contains("Friday") ?? false)
        var late = record("pd-2", state: .autoExecuted)
        late.lateText = ""
        XCTAssertTrue(P.memoryPayload(late, outcome: "변경")?.contains("취소") ?? false)
    }
}

private extension Result {
    var failureMessage: String? {
        if case .failure(let error) = self { return "\(error)" }
        return nil
    }
}
