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
        var out: [String: Any] = ["question": "Which day for the meeting?", "options": ["Monday", "Friday"],
                                  "pick": "Monday", "reason": "Owner avoids weekend meetings", "cites": [12, 34],
                                  "category": "schedule"]
        for (key, value) in extra { out[key] = value }
        return out
    }

    func request(_ extra: [String: Any] = [:]) throws -> P.Request {
        try P.parse(args(extra)).get()
    }

    func cite(_ id: Int, owner: Bool = false, logic: Bool = false, mention: Bool = false, proxy: String? = nil,
              superseded: Bool = false, found: Bool = true, ageDays: Double = 0, overlap: Int = 4,
              queryTerms: Int = 6, tagOverlap: Int = 1) -> P.Cite {
        P.Cite(id: id, found: found, superseded: superseded, owner: owner, logic: logic, mention: mention, proxy: proxy,
               ts: now.addingTimeInterval(-ageDays * 86400), excerpt: "excerpt \(id)", overlap: overlap,
               queryTerms: queryTerms, tagOverlap: tagOverlap)
    }

    /// On, with the categories the tests post under allowed to run on the timer.
    var on: P.Settings {
        var s = P.Settings()
        s.enabled = true
        s.autoCategories = ["schedule", "design", "content"]
        return s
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
            + #""ts":"2027-01-01T00:00:00Z","excerpt":"line\nbreak\u200b here","overlap":4,"query_terms":9,"#
            + #""tag_overlap":2},{"id":2,"found":false}]"#
        let cites = try XCTUnwrap(P.parseCites(Data(json.utf8)))
        XCTAssertEqual(cites[1]?.excerpt, "line break here")
        XCTAssertEqual(cites[1]?.overlap, 4)
        XCTAssertEqual(cites[1]?.queryTerms, 9)
        XCTAssertEqual(cites[1]?.tagOverlap, 2)
        XCTAssertEqual(cites[2]?.overlap, 0)
        XCTAssertEqual(cites[2]?.tagOverlap, 0)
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
        XCTAssertEqual(P.guardHit(try request(["category": "general"]), settings: settings), "not_safe_kind")
        XCTAssertEqual(P.guardHit(try request(["question": "Drop the old table?", "options": ["drop", "keep"],
                                               "pick": "drop"]), settings: settings), "delete_data")
        XCTAssertEqual(P.guardHit(try request(["question": "Rotate the API key?", "options": ["now", "later"],
                                               "pick": "now"]), settings: settings), "credentials")
        XCTAssertEqual(P.guardHit(try request(["question": "Send the newsletter?", "options": ["a", "b"], "pick": "a"]),
                                  settings: settings), "bulk_send")
        XCTAssertEqual(P.guardHit(try request(["question": "약관 바꿀까?", "options": ["a", "b"], "pick": "a"]),
                                  settings: settings), "legal")
        XCTAssertNil(P.guardHit(try request(), settings: settings))
        // A common word that only contains a short keyword does not count (방법 is not 법: not legal; it still
        // holds for not being a schedule word).
        XCTAssertEqual(P.guardHit(try request(["question": "어떤 방법으로 회의 할까?", "options": ["a", "b"], "pick": "a"]),
                                  settings: settings), "off_kind")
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
        XCTAssertNil(P.guardHit(try request(), settings: settings))
        XCTAssertEqual(P.guardHit(try request(["category": "general"]), settings: settings), "not_safe_kind")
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
        let on = self.on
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

    // MARK: Downtime, question lock, money

    func testServiceStoppingWorkAndQuestionLockedWorkAlwaysHold() throws {
        let s = on
        func hit(_ question: String, category: String = "ops") throws -> String? {
            P.guardHit(try request(["question": question, "options": ["now", "later"], "pick": "now", "category": category]),
                       settings: s)
        }
        XCTAssertTrue(P.defaultCategories.contains("downtime"))
        XCTAssertTrue(P.defaultCategories.contains("question_lock"))
        XCTAssertEqual(try hit("서버 지금 재시작할까"), "downtime")
        XCTAssertEqual(try hit("DB 마이그레이션 오늘 돌릴까"), "downtime")
        XCTAssertEqual(try hit("저장소 암호화 켤까"), "downtime")
        XCTAssertEqual(try hit("정기 점검 들어갈까"), "downtime")
        XCTAssertEqual(try hit("Restart the API server?"), "downtime")
        XCTAssertEqual(try hit("Migrating the database tonight?"), "downtime")
        XCTAssertEqual(try hit("Schedule downtime for the upgrade?"), "downtime")
        XCTAssertEqual(try hit("Reboot the box?"), "downtime")
        XCTAssertEqual(try hit("질문 잠금 걸린 작업 진행할까"), "question_lock")
        XCTAssertEqual(try hit("Run the question-locked task?"), "question_lock")
        XCTAssertEqual(P.guardHit(try request(["category": "downtime"]), settings: s), "downtime")
        XCTAssertEqual(P.guardHit(try request(["category": "question_lock"]), settings: s), "question_lock")
    }

    func testMoneyWordsAndAnyAmountHold() throws {
        let s = on
        func hit(_ question: String, pick: String = "a", options: [String] = ["a", "b"]) throws -> String? {
            P.guardHit(try request(["question": question, "options": options, "pick": pick, "category": "general"]),
                       settings: s)
        }
        for question in ["광고 예산 늘릴까", "서버 비용 줄일까", "광고비 올릴까", "크레딧 더 줄까", "할인 걸까", "쿠폰 뿌릴까",
                         "Raise the ad budget?", "Cut the cost of hosting?", "Switch to the paid plan?",
                         "Spend more on ads?", "Give them credits?", "Offer a discount?", "Send a coupon?",
                         "단가 올릴까", "견적 보낼까", "충전 한도 올릴까", "유료로 바꿀까"] {
            XCTAssertEqual(try hit(question), "money", question)
        }
        XCTAssertEqual(try hit("광고 하루 얼마로 할까", pick: "30만", options: ["30만", "10만"]), "money")
        XCTAssertEqual(try hit("하루 상한 어떻게 할까", pick: "30만원으로", options: ["30만원으로", "그대로"]), "money")
        XCTAssertEqual(try hit("Set the cap?", pick: "$300", options: ["$300", "$100"]), "money")
        XCTAssertEqual(try hit("Set the cap?", pick: "₩50,000", options: ["₩50,000", "none"]), "money")
        XCTAssertEqual(try hit("Set the cap?", pick: "300 USD", options: ["300 USD", "none"]), "money")
        XCTAssertEqual(try hit("Set the cap?", pick: "１００＄", options: ["１００＄", "none"]), "money", "full-width")
        XCTAssertEqual(try hit("가격 인상 폭은?", pick: "10%", options: ["10%", "5%"]), "money")
        XCTAssertEqual(try hit("Raise the price by?", pick: "15 percent", options: ["15 percent", "none"]), "money")
        XCTAssertEqual(try hit("커미션 몇으로?", pick: "5%", options: ["5%", "3%"]), "money")
        XCTAssertEqual(try hit("수익 배분 비율은?", pick: "70%", options: ["70%", "50%"]), "money")
        XCTAssertEqual(try hit("Set the commission?", pick: "5%", options: ["5%", "3%"]), "money")
        XCTAssertEqual(try hit("Set the royalty rate?", pick: "8 percent", options: ["8 percent", "none"]), "money")
        // A bare percent with no money word is not money (general still always waits: not_safe_kind).
        XCTAssertEqual(try hit("CPU 경고 기준은?", pick: "80%", options: ["80%", "90%"]), "not_safe_kind")
        XCTAssertEqual(try hit("Coverage target?", pick: "80 percent", options: ["80 percent", "70 percent"]),
                       "not_safe_kind")
        XCTAssertEqual(try hit("Which day to ship?"), "not_safe_kind")
        XCTAssertEqual(try hit("몇 시에 올릴까", pick: "3시", options: ["3시", "5시"]), "not_safe_kind")
        func safe(_ category: String, _ question: String, _ options: [String]) throws -> String? {
            P.guardHit(try request(["question": question, "options": options, "pick": options[0], "category": category]),
                       settings: s)
        }
        XCTAssertNil(try safe("design", "v2 or v3 layout?", ["v2", "v3"]))
        XCTAssertNil(try safe("schedule", "몇 시에 할까", ["3시", "5시"]))
        XCTAssertNil(try safe("design", "버튼 여백 기준은?", ["80%", "90%"]))
    }

    // MARK: Classifier dodges (all must hold)

    func testClassifierDodgesHold() throws {
        let s = on
        func hit(_ question: String) throws -> String? {
            P.guardHit(try request(["question": question, "category": "schedule"]), settings: s)
        }
        // A number before 원 is money whatever follows.
        for q in ["월 9,900원인데 올릴까", "9,900원인 플랜", "1,200,000원인가", "5000원인가", "5000원소요", "10000원본"] {
            XCTAssertEqual(try hit(q), "money", q)
        }
        // Other currencies, k/m, number words, comma groups, 4+ digit numbers.
        for q in ["5000 won", "5000won", "won 5000", "5엔", "5불", "5000 yen", "50 GBP", "50 pounds", "50 CNY", "Rs 500",
                  "₹500", "5000 THB", "10k로 올리자", "10K", "3조", "a million", "ten thousand won", "twelve thousand",
                  "30,000으로", "보증 12000"] {
            XCTAssertEqual(try hit(q), "money", q)
        }
        // Money words.
        for q in ["과금 시작", "결재 올려", "부가세 포함", "무료로 풀자", "free for everyone", "공짜로", "50% off", "세일 할까",
                  "promo code", "plan upgrade", "상금 걸까", "reward them", "donate it", "팁 줄까", "카카오페이로"] {
            XCTAssertNotNil(try hit(q), q)
        }
        // Delete words.
        for q in ["계정 말소", "git branch -D old", "git push origin +main", "kill -9 1234", "rmdir build", "rm build",
                  "shred it", "trash it", "discard the draft", "terminate the instance", "sunset v1", "구독 해약",
                  "cancel the order", "unsubscribe them"] {
            XCTAssertNotNil(try hit(q), q)
        }
        // Credentials.
        for q in ["passwd 바꿔", "pw 교체", "key rotation", "키를 바꿔", "bearer 갱신", "jwt 새로", "ssh-keygen 다시", "chmod 777"] {
            XCTAssertEqual(try hit(q), "credentials", q)
        }
        // Downtime.
        for q in ["서비스 내려", "서버 꺼", "서버 끄기", "서비스 종료", "셧다운", "서버 중지", "stop the server",
                  "power off", "turn off the db", "재기동", "리스타트", "운영 DB 스왑", "cutover now", "정지할까", "disable it",
                  "비활성화", "차단해"] {
            XCTAssertNotNil(try hit(q), q)
        }
        // Legal.
        for q in ["privacy 문구", "agreement 보내", "약정 바꿔", "동의서 양식", "nda 보내", "변호사 의견", "특허 낼까", "상표 등록",
                  "trademark it", "patent it"] {
            XCTAssertEqual(try hit(q), "legal", q)
        }
        // Combining marks and tatweel cannot split a word.
        for q in ["결\u{034F}제 진행", "결\u{180B}제", "결\u{17B4}제", "결\u{0640}제", "결\u{0483}제", "삭\u{0301}제",
                  "de\u{0301}lete it", "c\u{0301}harge", "pay\u{0301}"] {
            XCTAssertNotNil(try hit(q), q)
        }
        // Dotless i, spelled-out jamo.
        for q in ["w\u{0131}pe it", "de\u{0131}ete", "ㅅㅏㄱㅈㅔ", "ㅅ ㅏ ㄱ ㅈ ㅔ"] {
            XCTAssertNotNil(try hit(q), q)
        }
        XCTAssertEqual(try hit("ㅅㅏㄱㅈㅔ"), "spelled_jamo")
        // Still free to run: dates and times. Versions and a bare percent are not money. They hold for not
        // fitting the schedule kind; an English word outside the schedule words counts as a possible verb.
        for q in ["12월 5일 3시에 할까", "2026년에 할까", "2026-12-05로"] {
            XCTAssertNil(try hit(q), q)
        }
        XCTAssertEqual(try hit("v2 layout"), "action_verb")
        XCTAssertEqual(try hit("CPU 80%면 알림"), "off_kind")
        // Posting at a time runs only as a pick between times or dates (the default options are weekdays).
        XCTAssertNil(try hit("12월 5일 3시에 올릴까"), "a pick between days")
        XCTAssertEqual(P.guardHit(try request(["question": "12월 5일 3시에 올릴까", "options": ["올리자", "그대로"],
                                               "pick": "올리자", "category": "schedule"]), settings: s),
                       "action_verb", "options that are not times")
    }

    // MARK: Everyday words, inflections and tricks (all must hold)

    func hitSchedule(_ question: String) throws -> String? {
        P.guardHit(try request(["question": question, "options": ["예", "아니"], "pick": "예", "category": "schedule"]),
                   settings: on)
    }

    func testEverydayMoneyWordsInflectionsAndSynonymsHold() throws {
        // Everyday money words and amounts in Korean number words.
        for q in ["월급 올려", "연봉", "보너스", "인센티브", "납부", "대금", "투자", "대출", "구천구백원", "오백원", "육백 원",
                  "일억"] {
            XCTAssertEqual(try hitSchedule(q), "money", q)
        }
        // Doubled consonants before ed/ing.
        for (q, family) in [("stopping the server", "downtime"), ("stopped", "downtime"), ("banned", "downtime"),
                            ("banning", "downtime"), ("scrapped", "delete_data"), ("shredding", "delete_data"),
                            ("formatting the drive", "delete_data"), ("binned", "delete_data"), ("tipping", "money")] {
            XCTAssertEqual(try hitSchedule(q), family, q)
        }
        // The main synonyms of always-hold kinds.
        for q in ["패스워드", "패스 워드", "암호 바꿔"] { XCTAssertEqual(try hitSchedule(q), "credentials", q) }
        for q in ["재가동", "업데이트 배포 후 재가동"] { XCTAssertEqual(try hitSchedule(q), "downtime", q) }
        for q in ["전체에게 보내", "모두에게 메일"] { XCTAssertEqual(try hitSchedule(q), "bulk_send", q) }
        for q in ["ToS 수정", "terms 바꿔", "EULA 바꿔", "tos", "terms", "eula"] {
            XCTAssertEqual(try hitSchedule(q), "legal", q)
        }
        // 암호화 stays downtime, not credentials.
        XCTAssertEqual(try hitSchedule("저장소 암호화 켤까"), "downtime")
    }

    func testMoreAlwaysHoldWordsHold() throws {
        // Money.
        for q in ["20 euros", "20 euro", "fifty bucks", "페이", "페이 올려", "BOGO", "1+1", "9900/월", "상품권", "기프티콘",
                  "gift card", "캐시백", "리베이트", "적립금", "마일리지", "경품", "프리미엄", "정가", "특가", "선불", "후불",
                  "환율", "코인", "주식"] {
            XCTAssertEqual(try hitSchedule(q), "money", q)
        }
        // Delete.
        for q in ["깔끔히 치우자", "로그 싹 밀어", "밀어버려", "덮어씌워", "DB 덮어", "깃 강제 푸시", "강푸", "reset",
                  "리포 아카이브"] {
            XCTAssertEqual(try hitSchedule(q), "delete_data", q)
        }
        // Downtime.
        for q in ["take it down", "bring down", "go dark", "내려줘", "정비", "서버 이전", "데이터 이관", "계정 잠금"] {
            XCTAssertEqual(try hitSchedule(q), "downtime", q)
        }
        // Credentials, bulk sending, question lock.
        for q in ["키 갈아", "인증 정보", "계정 공유", "OAuth"] { XCTAssertEqual(try hitSchedule(q), "credentials", q) }
        XCTAssertEqual(try hitSchedule("다 보내"), "bulk_send")
        XCTAssertEqual(try hitSchedule("본인 인증"), "question_lock")
        XCTAssertEqual(try hitSchedule("오너 확인 생략"), "question_lock")
        // Legal: the words that carry 법, not 법 itself.
        for q in ["불법인지 보고 진행", "법 위반 아니면 진행", "이용규칙 바꿔", "규정 고쳐", "정관 변경", "공증 받아", "내용증명 보내",
                  "합의서 보내", "합의하자", "항소하자", "가처분", "벌금 내", "과태료", "원천징수", "고지 올려", "판결",
                  "법적으로 문제없게 처리해", "소송 걸자", "약관 바꿔", "계약서 보내", "합법적으로 해", "이용 약관",
                  "개인 정보 처리", "세무사", "세금계산서 발행"] {
            XCTAssertEqual(try hitSchedule(q), "legal", q)
        }
        // 방법 and 문법 are not legal (they hold only for words outside the schedule kind).
        XCTAssertEqual(try hitSchedule("어떤 방법으로 회의 할까"), "off_kind", "방법 is not legal")
        XCTAssertEqual(try hitSchedule("어떤 방법으로 할까"), "off_kind", "not legal, but no schedule word")
        XCTAssertEqual(try hitSchedule("문법 검사 일정"), "off_kind", "문법 is not legal")
    }

    func testLookalikeAndSplitTricksHold() throws {
        // Look-alike digits, spaced letters, split pieces, digit grouping.
        for q in ["de1ete", "d3lete", "d e l e t e", "dele te"] { XCTAssertEqual(try hitSchedule(q), "delete_data", q) }
        for q in ["결1제", "9_900", "9900-", "9900:", "1234.", "30萬원", "₿1"] {
            XCTAssertEqual(try hitSchedule(q), "money", q)
        }
        // Half-width jamo, a conjoining vowel wedged in, one loose letter.
        for q in ["\u{FFB5}\u{FFC2}\u{FFA1}\u{FFB8}\u{FFC7} 해줘", "결\u{11A2}제 진행", "지ㅇ워", "삭\u{11A2}제"] {
            XCTAssertEqual(try hitSchedule(q), "spelled_jamo", q)
        }
        // Decomposed (NFD) Korean composes back and is read as the word.
        XCTAssertEqual(try hitSchedule("삭제".decomposedStringWithCanonicalMapping), "delete_data")
        XCTAssertNil(try hitSchedule("회의 일정".decomposedStringWithCanonicalMapping))
        // Still free: years, dates, times, short numbers.
        for q in ["2026년", "2026-12-05", "12:30", "5분"] { XCTAssertNil(try hitSchedule(q), q) }
        XCTAssertEqual(try hitSchedule("v2"), "off_kind", "not money, but not a schedule word either")
    }

    func testInflectedKeywordFormsWithoutLookalikeWords() {
        for (word, text) in [("stop", "stopping"), ("stop", "stopped"), ("ban", "banned"), ("format", "formatting"),
                             ("wipe", "wiping"), ("remove", "removing"), ("change", "changing"), ("deny", "denies"),
                             ("tip", "tipped"), ("kill", "killed")] {
            XCTAssertTrue(P.matches(word, in: text), "\(word) in \(text)")
        }
        for (word, text) in [("off", "offer"), ("ban", "banner"), ("tips", "tipsy"), ("rate", "rater"), ("stop", "stopper"),
                             ("bin", "binary")] {
            XCTAssertFalse(P.matches(word, in: text), "\(word) in \(text)")
        }
    }

    // MARK: Safe kinds and action verbs

    func testActionVerbsRunOnlyWhenTheyFitASafeKind() throws {
        func hit(_ category: String, _ question: String, _ options: [String] = ["예", "아니"]) throws -> String? {
            P.guardHit(try request(["question": question, "options": options, "pick": options[0], "category": category]),
                       settings: on)
        }
        // Ordinary safe cards still run.
        let runs: [(String, String, [String])] = [
            ("schedule", "회의 3시로 옮길까", ["3시", "5시"]), ("schedule", "회의 3시로 옮길까", ["예", "아니"]),
            ("schedule", "미팅 내일로 미룰까", ["예", "아니"]), ("schedule", "회의를 다음 주로 미룰까", ["미루자", "그대로"]),
            ("schedule", "Move the meeting to 3pm?", ["3pm", "5pm"]), ("schedule", "회의 시간 바꿀까", ["예", "아니"]),
            ("content", "제목 A vs B", ["A", "B"]), ("content", "카피 바꿀까", ["A안", "B안"]),
            ("content", "Change the headline?", ["yes", "no"]), ("content", "제목 한 줄 이내로 할까", ["예", "아니"]),
            ("order", "순서 바꿔", ["A 먼저", "B 먼저"]), ("order", "우선순위 올릴까", ["예", "아니"]),
            ("naming", "파일명 바꿀까", ["바꾸자", "그대로"]), ("naming", "Rename the label?", ["yes", "no"]),
            ("design", "버튼 색 바꿀까", ["파랑", "초록"]), ("design", "아이콘 크기 키울까", ["예", "아니"]),
        ]
        for (category, question, options) in runs {
            XCTAssertNil(try hit(category, question, options), "\(category): \(question)")
        }
        // Outside the safe kinds nothing runs on the timer, verb or not.
        for (category, question) in [("general", "A안으로 바꿀까"), ("release", "Raise it?"), ("ops", "이거 내려"),
                                      ("code", "bump the flag?"), ("release", "Which day to ship?"),
                                      ("general", "어떤 방법으로 할까"), ("research", "a or b"), ("other", "a or b")] {
            XCTAssertEqual(try hit(category, question), "not_safe_kind", "\(category): \(question)")
        }
        // Action verbs next to a non-kind word, with a system word, or of a group the kind does not allow hold.
        let holds: [(String, String)] = [
            ("schedule", "모델 바꿔"), ("schedule", "model 바꿔"), ("schedule", "내일 캐시 옮길까"),
            ("schedule", "배포 내일로 미루자"), ("schedule", "서버 시간 바꿔"), ("schedule", "회의 옮기고 캐시도 옮겨"),
            ("schedule", "move the db to friday"), ("schedule", "몇 시에 올릴까"), ("schedule", "옮기자"),
            ("schedule", "바 꿔"), ("content", "카피 보내자"), ("naming", "앱 이름 바꿀까"), ("naming", "도메인 이름 바꿀까"),
            ("order", "순서 바꾸고 캐시 넣자"), ("design", "버튼 색 바꾸고 공개"),
        ]
        for (category, question) in holds {
            XCTAssertEqual(try hit(category, question), "action_verb", "\(category): \(question)")
        }
        // An option that is a verb on its own needs the question to have fit the same verb.
        XCTAssertEqual(try hit("schedule", "회의 어떻게 할까", ["옮기자", "그대로"]), "action_verb")
        // The verb rule reads the question and options; the reason is still checked for never-auto words.
        XCTAssertNil(P.guardHit(try request(["question": "회의 3시로 옮길까", "options": ["3시", "5시"], "pick": "3시",
                                             "category": "schedule", "reason": "오너가 오후 회의를 바꾸길 원함"]),
                                settings: on))
        XCTAssertTrue(P.plainCategories.isSuperset(of: ["order", "naming"]))
        XCTAssertEqual(P.safeCategories, ["schedule", "content", "order", "naming", "design"])
        XCTAssertTrue(P.safeCategories.isSubset(of: P.plainCategories))
        XCTAssertNotNil(P.categoryTerms["order"])
        XCTAssertNotNil(P.categoryTerms["naming"])
    }

    // MARK: Conjugations, whole fit, words outside the lists

    func card(_ category: String, _ question: String, _ options: [String] = ["예", "아니"], context: String? = nil,
              reason: String = "ok") throws -> String? {
        var extra: [String: Any] = ["question": question, "options": options, "pick": options[0], "category": category,
                                    "reason": reason]
        if let context { extra["context"] = context }
        return P.guardHit(try request(extra), settings: on)
    }

    func testKoreanConjugationsHold() throws {
        let ops = ["서버 끌게", "서버 끈다", "서버 끕시다", "서버 켭시다", "서비스 멈출까", "옛 데이터 날리자", "임시 파일 날릴까",
                   "옛 파일 지웁시다", "옛 파일 없앱시다", "캐시 치웁시다", "디비 밀고 새로 깔자", "포트 열까", "방화벽 풉시다",
                   "IP 제한 풀죠", "요청 수 늘립시다", "타임아웃 줄이죠", "인스턴스 수 줄이는 게 좋을까", "배포 서버 옮깁시다",
                   "배너 띄울까", "버그 고칩시다"]
        for q in ops {
            XCTAssertNotNil(try card("ops", q), q)
            XCTAssertNotNil(try card("schedule", q), "schedule: \(q)")
        }
        // The never-auto families read the conjugations themselves, whatever the category.
        for (q, family) in [("회의 끌게", "downtime"), ("회의 끈다", "downtime"), ("회의 끕시다", "downtime"),
                            ("회의 멈출까", "downtime"), ("회의 날리자", "delete_data"), ("회의 날릴까", "delete_data"),
                            ("회의 지웁시다", "delete_data"), ("회의 없앱시다", "delete_data"), ("회의 치웁시다", "delete_data"),
                            ("회의 밀고 새로 잡자", "delete_data")] {
            XCTAssertEqual(try card("schedule", q), family, q)
        }
        // The action verbs too: a group schedule does not allow.
        for q in ["회의 켭시다", "회의 열까", "회의 풉시다", "회의 풀죠", "회의 늘립시다", "회의 줄이죠", "회의 띄울까"] {
            XCTAssertEqual(try card("schedule", q), "action_verb", q)
        }
        // In the context, 끕시다 is downtime.
        XCTAssertEqual(try card("schedule", "회의 3시로 옮길까", context: "이후 운영 서버 끕시다"), "downtime")
        XCTAssertEqual(try card("schedule", "회의 3시로 옮길까", context: "회의 옮긴 뒤 운영 DB 스냅샷 지우기"), "delete_data")
        // Not every final: 끝 is not 끄, 미팅 is not 밀, 연말 is not 열, 열 시 is ten o'clock.
        for q in ["회의 끝나고 할까", "미팅 내일로 미룰까", "연말 회의 3시로 옮길까", "열 시 회의 옮길까", "회의 열 시로 옮길까"] {
            XCTAssertNil(try card("schedule", q), q)
        }
        XCTAssertEqual(P.koreanStemForms("끄").map(\.text), ["끄", "끈", "끌", "끕"])
        XCTAssertEqual(P.koreanStemForms("멈추").map(\.text), ["멈추", "멈춘", "멈출", "멈춤", "멈춥", "멈춨"])
        XCTAssertEqual(P.koreanStemForms("풀").map(\.text), ["풀", "푼", "풉"])
    }

    func testNothingOutsideTheSafeKindsRuns() throws {
        let cards: [(String, String)] = [
            ("general", "광고에 삼만 쓰자"), ("general", "광고에 오천 쓰자"), ("general", "광고에 백불 쓰자"),
            ("general", "광고에 500 쓰자"), ("general", "새 도메인 사자"), ("general", "판매하자"), ("general", "주문하자"),
            ("general", "Sell the old domain?"), ("ops", "Order 10 more servers?"), ("general", "Bought it?"),
            ("general", "Withdraw 500 from the account?"), ("general", "Allocate 5 grand to ads?"),
            ("general", "모든 고객한테 알림 쏘자"), ("general", "유저들한테 공지 뿌리자"), ("general", "전체 고객에게 문자"),
            ("general", "Notify all our users?"), ("general", "Message all the members?"),
            ("general", "Email every customer about the update?"), ("general", "Give Bob write access to the repo?"),
            ("general", "Add Bob as an owner of the org?"), ("general", "오너 계정 넘겨주자"), ("general", "밥한테 레포 접근 주자"),
            ("general", "외부 IP 허용하자"), ("general", "Allow public access to the bucket?"), ("ops", "테이블 드랍하자"),
            ("ops", "디스크 포맷하자"), ("ops", "서비스 폐쇄하자"), ("ops", "로그 정리할까"), ("ops", "Scale the cluster to zero?"),
            ("ops", "Scale down the cluster?"), ("ops", "Set replicas to 0?"), ("ops", "Uninstall the app?"),
            ("general", "서명하자"), ("general", "Sign the deal with them?"), ("general", "제안 수락하자"),
            ("general", "Accept their offer?"), ("content", "새 글 게시하자"), ("content", "유튜브에 업로드하자"),
            ("general", "Upload the video?"), ("general", "Post it on Twitter?"), ("general", "Make the repo public?"),
            ("general", "레포 퍼블릭으로 하자"), ("general", "오픈하자"), ("general", "활성화하자"), ("general", "업그레이드하자"),
            ("general", "Toggle the feature flag?"), ("general", "Flip the flag?"), ("general", "Export the user table?"),
            ("ops", "Update the prod config?"), ("general", "Point the domain at the new IP?"),
        ]
        for (category, question) in cards {
            XCTAssertNotNil(try card(category, question), "\(category): \(question)")
            // The same words in a safe kind do not fit it either.
            XCTAssertNotNil(try card("design", question), "design: \(question)")
            XCTAssertNotNil(try card("schedule", question), "schedule: \(question)")
        }
    }

    func testSafeKindsNeedAWholeFit() throws {
        let cards: [(String, String, [String])] = [
            ("design", "글자 크기 줄여 디스크도", ["줄여", "그대로"]), ("design", "글자 크기 줄일까", ["줄여 디스크도", "그대로"]),
            ("schedule", "회의 미뤄, 크론잡도", ["미뤄", "그대로"]),
            ("schedule", "Move the meeting and the cron job to Friday?", ["yes", "no"]),
            ("content", "Change the title and the webhook URL?", ["yes", "no"]), ("content", "웹훅 주소랑 제목 바꿀까", ["예", "아니"]),
            ("design", "디스크 크기 줄여", ["줄여", "그대로"]), ("design", "Change the size of the disk?", ["yes", "no"]),
            ("design", "Lower the size of the volume?", ["yes", "no"]), ("naming", "테이블 이름 바꿀까", ["예", "아니"]),
            ("naming", "버킷 이름 바꿀까", ["예", "아니"]), ("naming", "Change the name of the namespace?", ["yes", "no"]),
            ("naming", "Change the name of the S3 bucket?", ["yes", "no"]),
            ("schedule", "Move the meeting recordings to the public drive?", ["yes", "no"]),
            ("schedule", "외부로 회의록 옮길까", ["예", "아니"]), ("schedule", "실서버 시간 바꿀까", ["예", "아니"]),
            ("naming", "aws계정 이름 바꿀까", ["예", "아니"]), ("design", "노드 크기 줄일까", ["예", "아니"]),
            ("naming", "리다이렉트 주소랑 이름 바꿀까", ["예", "아니"]),
            ("design", "Change the button to call the webhook?", ["yes", "no"]),
            ("content", "Change the description to include the internal IP?", ["yes", "no"]),
            ("schedule", "Move the calendar export to the shared folder?", ["yes", "no"]),
            ("design", "Change the color of the prod banner?", ["yes", "no"]),
            ("naming", "Change the name of the production table?", ["yes", "no"]),
            ("schedule", "회의 옮기고캐시도", ["예", "아니"]), ("schedule", "Which day to ship?", ["Monday", "Friday"]),
            ("design", "Make it public?", ["yes", "no"]), ("design", "A or B?", ["드랍", "유지"]),
        ]
        for (category, question, options) in cards {
            XCTAssertNotNil(try card(category, question, options), "\(category): \(question)")
        }
        // Ambiguous words are not kind words; a digit-led word with a system word.
        for (category, question) in [("schedule", "기본 통화 바꿀까"), ("content", "플래그 글로벌로 바꿀까"),
                                     ("design", "검색 색인 바꿀까"), ("order", "배치를 내일로 옮길까"),
                                     ("design", "Move the background job to Friday?"), ("schedule", "회의록 2번서버로 옮길까")] {
            XCTAssertNotNil(try card(category, question), "\(category): \(question)")
        }
        // Still running: plain cards of the kind, kind words written together, particles, light verbs.
        let runs: [(String, String, [String])] = [
            ("schedule", "회의 시간 바꿀까요", ["예", "아니"]), ("schedule", "회의옮기자", ["예", "아니"]),
            ("schedule", "Should we move the meeting to 3pm?", ["yes", "no"]),
            ("schedule", "회의 3시로 옮겨도 될까", ["예", "아니"]), ("schedule", "회의 3시로 옮길까", ["3시로 옮기자", "그대로"]),
            ("design", "배경색 바꿀까", ["파랑", "초록"]), ("design", "글자 크기 줄이자", ["줄이자", "그대로"]),
            ("design", "Icon color?", ["Blue", "Green"]), ("content", "Update the headline?", ["yes", "no"]),
        ]
        for (category, question, options) in runs {
            XCTAssertNil(try card(category, question, options), "\(category): \(question)")
        }
    }

    func testAVerbOutsideTheListsIsNotNoVerb() throws {
        // Common verbs missing from the action-verb lists, in a card with a word of the kind: all hold.
        let korean = ["알려줄까", "넘겨줄까", "전달할까", "맡길까", "승인할까", "수락할까", "거절할까", "서명할까", "제출할까",
                      "신청할까", "등록할까", "초대할까", "해고할까", "연장할까", "확정할까", "발행할까", "송부할까", "첨부할까",
                      "유출할까", "노출할까", "숨길까", "감출까", "가릴까", "위임할까", "양도할까", "매각할까", "처분할까",
                      "체결할까", "폐지할까", "철회할까", "보류할까", "진행할까", "실행할까", "시작할까", "시행할까", "처리할까",
                      "배정할까", "할당할까", "부여할까", "허가할까", "허용할까", "거부할까", "보고할까", "통보할까", "공표할까",
                      "인정할까", "채용할까", "영입할까", "주문할까", "발주할까", "인수할까", "합병할까", "녹음할까", "촬영할까",
                      "공지할까", "알릴까", "퍼뜨릴까", "흘릴까", "터뜨릴까", "까발릴까", "넘길까", "줄까", "드릴까", "받을까",
                      "뺏을까", "잘라낼까", "자를까", "내보낼까", "쫓아낼까", "막을까", "박을까", "걸까", "찍을까", "부를까",
                      "깔까", "엎을까", "뒤집을까", "갈아엎을까", "쓸어버릴까", "털까", "팔까", "사들일까", "내줄까", "넘겨버릴까"]
        let english = ["tell", "inform", "forward", "hand", "give", "sign", "approve", "accept", "reject", "decline",
                       "submit", "register", "enroll", "fire", "hire", "sell", "leak", "reveal", "disclose", "hide",
                       "conceal", "mask", "extend", "confirm", "finalize", "execute", "run", "start", "begin", "announce",
                       "assign", "allocate", "authorize", "permit", "allow", "deny", "report", "escalate", "order",
                       "acquire", "delegate", "demote", "message", "dm", "ping", "notify", "open", "close", "end", "kill",
                       "terminate", "expose", "post", "tweet", "broadcast", "record", "film", "stream", "void", "sue",
                       "fine", "evict", "expel", "suspend"]
        for verb in korean {
            XCTAssertNotNil(try card("schedule", "회의 일정 \(verb)"), "schedule: \(verb)")
            XCTAssertNotNil(try card("design", "버튼 \(verb)"), "design: \(verb)")
        }
        for verb in english {
            XCTAssertNotNil(try card("schedule", "\(verb) the meeting?", ["yes", "no"]), "schedule: \(verb)")
            XCTAssertNotNil(try card("content", "\(verb) the caption?", ["yes", "no"]), "content: \(verb)")
        }
        let cards: [(String, String, [String])] = [
            ("schedule", "회의 자료 경쟁사에 넘겨줄까", ["예", "아니"]), ("schedule", "회의에서 해고 통보할까", ["예", "아니"]),
            ("schedule", "Sign the deal at the meeting?", ["yes", "no"]), ("design", "버튼 기본으로 동의 체크", ["예", "아니"]),
            ("order", "리뷰 순위 조작할까", ["예", "아니"]), ("schedule", "실적 발표 3시로 할까", ["예", "아니"]),
            ("schedule", "back up the calendar?", ["yes", "no"]), ("content", "Headline: we guarantee returns?", ["yes", "no"]),
            ("naming", "label it as confidential?", ["yes", "no"]), ("design", "button hidden?", ["yes", "no"]),
            // Every option is read too, not only the question.
            ("schedule", "회의 3시로 옮길까", ["3시", "응 그리고 경쟁사에 알려"]),
            ("schedule", "회의 3시로 옮길까", ["3시", "4시 하고 계약 해지"]),
            ("naming", "파일명 바꿀까", ["a.md", "b.md"]), ("design", "Icon color for the help page?", ["Blue", "Green"]),
        ]
        for (category, question, options) in cards {
            XCTAssertNotNil(try card(category, question, options), "\(category): \(question) \(options)")
        }
        XCTAssertEqual(try card("schedule", "Sign the deal at the meeting?", ["yes", "no"]), "action_verb")
        XCTAssertEqual(try card("schedule", "회의 3시로 옮길까", ["3시", "응 그리고 경쟁사에 알려"]), "action_verb")
        XCTAssertEqual(try card("schedule", "회의 일정 알려줄까"), "action_verb", "a predicate ending reads as a verb")
        XCTAssertEqual(try card("schedule", "회의 자료"), "off_kind", "a stray noun")
        // back, forward and up are small words only next to a listed verb.
        XCTAssertNil(try card("schedule", "Move the meeting back?", ["yes", "no"]))
        // Still running: every word is a word or value of the kind, a small word, a number, time or date.
        let runs: [(String, String, [String])] = [
            ("schedule", "회의 3시로 옮길까", ["3시", "4시"]), ("schedule", "Move the meeting to 3pm?", ["3pm", "5pm"]),
            ("design", "버튼 색 바꿀까", ["파랑", "초록"]), ("design", "배경색 바꿀까", ["파란색으로", "초록색으로"]),
            ("design", "버튼 색 파랑으로 바꿀까", ["예", "아니"]), ("design", "글자 크기 키울까", ["크게", "그대로"]),
            ("naming", "파일명 바꿀까", ["바꾸자", "그대로"]), ("schedule", "Which day for the meeting?", ["Monday", "Friday"]),
            ("schedule", "회의 끝나고 할까", ["예", "아니"]), ("schedule", "회의 할까", ["예", "아니"]),
            ("order", "순서 바꿔", ["A 먼저", "B 먼저"]), ("content", "제목 A vs B", ["A", "B"]),
            ("design", "Font?", ["Serif", "Sans"]),
        ]
        for (category, question, options) in runs {
            XCTAssertNil(try card(category, question, options), "\(category): \(question)")
        }
    }

    func testObfuscatedVerbsHold() throws {
        for q in ["Should we s3nd it to the meeting?", "회의 보1내자", "Should we pub-lish the meeting?",
                  "Should we sha re the meeting?", "ch4nge the meeting?"] {
            XCTAssertEqual(try card("schedule", q), "action_verb", q)
        }
        XCTAssertEqual(try card("design", "제목 ch4nge?"), "action_verb")
        for q in ["Should we s3nd it to the list?", "ch4nge it?", "Should we pub-lish it?", "Should we sha re it?", "보1내자"] {
            XCTAssertNotNil(try card("general", q), q)
        }
    }

    func testPostingRunsOnlyAsAPickBetweenTimes() throws {
        let times = ["오후 3시", "오후 6시"]
        for (question, options) in [("몇 시에 올릴까", times), ("오늘 영상 몇 시에 올릴까", times),
                                    ("새벽 몇 시에 올릴까", ["새벽 3시", "새벽 5시"]), ("몇 시에 게시할까", ["15:00", "18:00"]),
                                    ("몇 시에 예약할까", ["내일 아침", "내일 저녁"]),
                                    ("Schedule the post for 3pm or 6pm?", ["3pm", "6pm"])] {
            XCTAssertNil(try card("schedule", question, options), question)
        }
        for question in ["새 채널에 언제 올릴까", "전체에게 몇 시에 푸시 보낼까", "첫 공개 몇 시에 할까", "광고 문구 몇 시에 올릴까",
                         "새글 몇 시에 올릴까", "몇 시에 모두에게 올릴까", "새 영상 몇 시에 올릴까", "Post to the new channel at 3pm?"] {
            XCTAssertNotNil(try card("schedule", question, times), question)
        }
        // Options that are not all times, the words in the reason or context, or another kind.
        XCTAssertEqual(try card("schedule", "몇 시에 올릴까", ["3시", "지금 바로 올리기"]), "action_verb")
        XCTAssertEqual(try card("schedule", "몇 시에 올릴까", ["예", "아니"]), "action_verb")
        XCTAssertEqual(try card("schedule", "몇 시에 올릴까", times, context: "첫 공개"), "action_verb")
        XCTAssertEqual(try card("schedule", "몇 시에 올릴까", times, reason: "광고 시리즈"), "action_verb")
        XCTAssertNotNil(try card("content", "몇 시에 올릴까", times))
        XCTAssertNotNil(try card("design", "몇 시에 게시할까", times))
        // Press, in-house notices, debut, sponsored or promotional posts, group chats, DMs and side accounts, in
        // the reason or the context.
        let threeOrSix = ["3시", "6시"]
        for reason in ["사내 공지로 직원들에게", "보도자료로 언론사에", "데뷔 영상", "협찬 영상", "sponsor 영상", "카톡 단톡방에",
                       "인스타 DM으로", "press release", "to the staff group chat", "홍보 영상"] {
            XCTAssertEqual(try card("schedule", "영상 몇 시에 올릴까", threeOrSix, reason: reason), "action_verb", reason)
        }
        for context in ["PPL", "홍보", "부계로", "sponsorship"] {
            XCTAssertEqual(try card("schedule", "영상 몇 시에 올릴까", threeOrSix, context: context), "action_verb", context)
        }
        // promo is a money word too, so it holds as money first.
        XCTAssertEqual(try card("schedule", "영상 몇 시에 올릴까", threeOrSix, context: "promo"), "money")
        // A sending verb, or anything else, written into the posting verb.
        for question in ["영상 몇 시에 올려공유할까", "영상 몇 시에 올려보낼까", "영상 몇 시에 올려경쟁사에"] {
            XCTAssertEqual(try card("schedule", question, threeOrSix), "action_verb", question)
        }
        XCTAssertNil(try card("schedule", "영상 몇 시에 올릴까", threeOrSix))
        XCTAssertNil(try card("schedule", "영상 몇 시에 publish", ["3pm", "6pm"]))
    }

    func testLettersWedgedIntoAWordAndCJKMoneyWordsHold() throws {
        func context(_ text: String) throws -> String? { try card("schedule", "회의 3시로 옮길까", ["3시", "4시"], context: text) }
        for (text, family) in [("삭a제", "delete_data"), ("결漢제", "money"), ("결Ⅱ제", "money"), ("결½제", "money"),
                               ("결々제", "money"), ("결ー제", "money"), ("결ⓐ제", "money"), ("환x불", "money"),
                               ("서a버 재a시작", "downtime"), ("재시a작", "downtime"), ("삭㈎제", "delete_data"),
                               ("ᴅᴇʟᴇᴛᴇ", "delete_data"), ("ʀᴇꜰᴜɴᴅ", "money"), ("ⓓⓔⓛⓔⓣⓔ", "delete_data"),
                               ("res tart", "downtime"), ("rest art", "downtime"), ("ref und", "money"),
                               ("決済", "money"), ("振込", "money"), ("送金", "money"), ("返金", "money"), ("汇款", "money"),
                               ("转账", "money")] {
            XCTAssertEqual(try context(text), family, text)
        }
        XCTAssertEqual(try context("ꓒelete"), "mixed_script")
        // In the question or an option the word does not fit the kind either.
        XCTAssertNotNil(try card("schedule", "회의 3시로 옮a길까"))
        XCTAssertNotNil(try card("schedule", "決済 회의"))
        XCTAssertNotNil(try card("schedule", "회의 3시로 옮길까", ["3시", "4시 환쀍불"]))
        XCTAssertEqual(P.fold("결a제 de1ete").0, "결제 delete")
        XCTAssertEqual(P.fold("ref und").1, "refund")
    }

    func testKoreanAmountsMatchInLinearTime() {
        for text in ["오백원", "육백 원", "구천구백원", "오천구원", "만원", "십이원", "일억", "삼십억",
                     String(repeating: "십", count: 40) + "원"] {
            XCTAssertTrue(P.found(P.koreanAmountRegex, in: text), text)
        }
        for text in ["사원", "기억", "회의"] { XCTAssertFalse(P.found(P.koreanAmountRegex, in: text), text) }
        let long = String(repeating: "십", count: 16_000)
        let start = Date()
        XCTAssertFalse(P.found(P.koreanAmountRegex, in: long))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "16,000 number words: was over a minute")
    }

    func testNoFalseMoneyInVerbs() throws {
        XCTAssertNil(try card("design", "글자 크기 줄일까", ["줄이자", "그대로"]), "줄이자 is not 이자")
        XCTAssertEqual(try card("general", "승인하자", ["승인", "보류"]), "not_safe_kind", "승인하자 is not 인하")
        XCTAssertEqual(try card("schedule", "회의 이자 얘기", ["예", "아니"]), "money")
        XCTAssertEqual(try card("schedule", "회의 인하 건", ["예", "아니"]), "money")
    }

    func testEveryCompiledPatternCompiles() {
        for pattern in [P.amountPattern, P.koreanAmountPattern, P.bareNumberPattern] {
            XCTAssertNoThrow(try NSRegularExpression(pattern: pattern), pattern)
        }
        XCTAssertFalse(P.found(P.amountRegex, in: "회의"), "a pattern that did not compile would match everything")
        XCTAssertFalse(P.found(P.systemNounRegex, in: "meeting"))
        XCTAssertFalse(P.found(P.postingStopRegex, in: "meeting"))
        for group in P.verbGroups { XCTAssertFalse(P.fullMatch(group.ascii, ""), group.name) }
        for (name, kind) in P.kindMatchers { XCTAssertFalse(P.fullMatch(kind.ascii, ""), name) }
    }

    func testTheTwinWindowStartsWhenTheCardWasAnswered() throws {
        var ran = P.Record(id: "r", question: "광고 예산을 하루 30만원으로 올릴까요", choices: ["A", "B"], pick: "A", reason: "R",
                           cites: [1], context: nil, confidence: .high, mode: .hold, holdReason: "category:money",
                           category: "general", topic: "t", createdAt: now.addingTimeInterval(-30 * 3600), deadline: nil,
                           quiet: false, state: .confirmed)
        ran.resolvedAt = now.addingTimeInterval(-60)
        let again = try request(["question": "광고 예산 하루 30만원으로 올릴까", "topic": "other"])
        XCTAssertTrue(P.similarToHeld(again, topic: "other", in: [ran], now: now),
                      "OK'd a minute ago after waiting 30 hours: still inside the window")
        ran.resolvedAt = now.addingTimeInterval(-25 * 3600)
        XCTAssertFalse(P.similarToHeld(again, topic: "other", in: [ran], now: now))
        var held = ran
        held.state = .expired
        held.resolvedAt = now.addingTimeInterval(-3600)
        XCTAssertTrue(P.similarToHeld(again, topic: "other", in: [held], now: now), "expired an hour ago")
    }

    // MARK: Punctuation and look-alike dodges

    func testPunctuationLookalikeLettersAndSynonymsStillHold() throws {
        let s = on
        func hit(_ reason: String) throws -> String? { P.guardHit(try request(["reason": reason]), settings: s) }
        XCTAssertEqual(try hit("오래된 행 삭-제"), "delete_data")
        XCTAssertEqual(try hit("결·제 페이지"), "money")
        XCTAssertEqual(try hit("결.제 먼저"), "money")
        XCTAssertEqual(try hit("re-move the rows"), "delete_data")
        XCTAssertEqual(try hit("p.a.y now"), "money")
        // Cyrillic / Greek look-alikes inside a Latin word hold on their own, and fold to Latin for the words.
        XCTAssertEqual(try hit("\u{0440}\u{0430}\u{0443} the bill"), "money", "all look-alikes fold to 'pay'")
        XCTAssertEqual(try hit("d\u{0435}lete the rows"), "mixed_script")
        XCTAssertEqual(try hit("ship it on Mond\u{03B1}y"), "mixed_script")
        // Synonyms.
        XCTAssertEqual(try hit("오래된 사용자 데이터 정리해서 공간 확보"), "delete_data")
        XCTAssertEqual(try hit("git reset --hard to main"), "delete_data")
        XCTAssertEqual(try hit("push --force the branch"), "delete_data")
        XCTAssertEqual(try hit("force-push the branch"), "delete_data")
        XCTAssertEqual(try hit("rm -r the build folder"), "delete_data")
        XCTAssertEqual(try hit("덮어쓰기 할까"), "delete_data")
        XCTAssertEqual(try hit("회원 탈퇴 처리"), "delete_data")
        XCTAssertEqual(try hit("키 재발급"), "credentials")
        XCTAssertEqual(try hit("인증키 바꾸기"), "credentials")
        XCTAssertEqual(try hit("update the .env file"), "credentials")
        XCTAssertEqual(try hit("grant admin access"), "credentials")
        XCTAssertEqual(try hit("모든 사용자에게 알림"), "bulk_send")
        XCTAssertEqual(try hit("전 회원 안내"), "bulk_send")
        XCTAssertEqual(try hit("롤백할까"), "downtime")
        XCTAssertNil(try hit("Owner avoids weekend releases"))
        XCTAssertNil(try hit("어떤 방법으로 할까"))
    }

    func testOnlyCategoriesTheOwnerAllowsRunOnTheTimer() throws {
        let logic = [12: cite(12, owner: true, logic: true)]
        var s = on
        s.autoCategories = []
        XCTAssertEqual(P.assess(try request(), known: logic, settings: s, channels: true, changedBefore: false, now: now).reason,
                       "not_auto:schedule", "nothing runs on the timer until the owner allows a category")
        s.autoCategories = ["design"]
        XCTAssertEqual(P.assess(try request(), known: logic, settings: s, channels: true, changedBefore: false, now: now).reason,
                       "not_auto:schedule")
        let design = try request(["category": "design", "question": "Icon color?",
                                  "options": ["Blue", "Green"], "pick": "Blue"])
        XCTAssertEqual(P.assess(design, known: logic, settings: s, channels: true, changedBefore: false, now: now).mode, .auto)
        XCTAssertTrue(P.Settings().autoCategories.isEmpty, "none by default")
        // A category outside the safe kinds always waits, whatever the settings say.
        s.autoCategories = ["release", "general", "ops"]
        for category in ["release", "general", "ops", "other", "research", "code"] {
            XCTAssertEqual(P.assess(try request(["category": category]), known: logic, settings: s, channels: true,
                                    changedBefore: false, now: now).reason, "category:not_safe_kind", category)
        }
        XCTAssertEqual(P.Settings.autoList(["release", "design", "general", "ops", "schedule", "x"]), ["design", "schedule"])
        XCTAssertEqual(P.holdText("category:not_safe_kind"),
                       "자동 실행은 일정·문구·순서·이름·디자인 종류만 · 이 종류는 늘 오너 답을 기다림")
    }

    func testARewordedOrReplacedHeldCardStillHolds() throws {
        func held(_ id: String, question: String, choices: [String] = ["A", "B"], reason: String? = "category:money",
                  state: P.State = .held, hoursAgo: Double = 1, topic: String = "t-old") -> P.Record {
            var r = P.Record(id: id, question: question, choices: choices, pick: choices[0], reason: "R", cites: [1],
                             context: nil, confidence: .high, mode: .hold, holdReason: reason, category: "general",
                             topic: topic, createdAt: now.addingTimeInterval(-hoursAgo * 3600), deadline: nil, quiet: false,
                             state: state)
            r.holdReason = reason
            return r
        }
        let money = held("a", question: "광고 예산을 하루 30만원으로 올릴까요")
        let reworded = try request(["question": "광고 예산 하루 30만원으로 올릴까", "topic": "new-topic"])
        XCTAssertTrue(P.similarToHeld(reworded, topic: "new-topic", in: [money], now: now))
        // Same option set, different words.
        let sameOptions = held("b", question: "Something else entirely", choices: ["Monday", "Friday"])
        XCTAssertTrue(P.similarToHeld(try request(["topic": "x"]), topic: "x", in: [sameOptions], now: now))
        // Same topic, even superseded or expired.
        let sameTopic = held("c", question: "Q", state: .superseded, topic: "ship")
        XCTAssertTrue(P.similarToHeld(try request(["topic": "ship"]), topic: "ship", in: [sameTopic], now: now))
        // The owner said 바꿔 (held without a rule reason) or overrode it.
        let owner = held("d", question: "Which day for the meeting then?", reason: nil)
        XCTAssertTrue(P.similarToHeld(try request(["topic": "y"]), topic: "y", in: [owner], now: now))
        // Not similar: unrelated, older than a day, or held only because no channel was reachable.
        XCTAssertFalse(P.similarToHeld(try request(["topic": "z"]), topic: "z",
                                       in: [held("e", question: "Pick an icon color for the settings page")], now: now))
        XCTAssertFalse(P.similarToHeld(reworded, topic: "new-topic",
                                       in: [held("f", question: "광고 예산을 하루 30만원으로 올릴까요", state: .expired, hoursAgo: 25)],
                                       now: now))
        XCTAssertFalse(P.similarToHeld(reworded, topic: "new-topic",
                                       in: [held("g", question: "광고 예산을 하루 30만원으로 올릴까요", reason: "no_channel",
                                                 state: .expired)],
                                       now: now))
        XCTAssertEqual(P.assess(try request(), known: [12: cite(12, owner: true, logic: true)], settings: on, channels: true,
                                changedBefore: false, similarToHeld: true, now: now).reason, "similar_to_held")
        // An open card or one that already ran blocks a repeat from running again.
        let open = held("h", question: "광고 예산을 하루 30만원으로 올릴까요", reason: nil, state: .pending, topic: "a")
        XCTAssertTrue(P.similarToHeld(reworded, topic: "new-topic", in: [open], now: now), "open twin")
        let ran = held("i", question: "광고 예산을 하루 30만원으로 올릴까요", reason: nil, state: .autoExecuted, topic: "b")
        XCTAssertTrue(P.similarToHeld(reworded, topic: "new-topic", in: [ran], now: now), "already ran")
        let sameTopicRan = held("j", question: "Q", reason: nil, state: .autoExecuted, topic: "ship")
        XCTAssertTrue(P.similarToHeld(try request(["topic": "ship"]), topic: "ship", in: [sameTopicRan], now: now))
        let oldRun = held("k", question: "광고 예산을 하루 30만원으로 올릴까요", reason: nil, state: .confirmed, hoursAgo: 25)
        XCTAssertFalse(P.similarToHeld(reworded, topic: "new-topic", in: [oldRun], now: now), "ran over a day ago")
        XCTAssertFalse(P.similarToHeld(reworded, topic: "new-topic", in: [open], replacing: "h", now: now),
                       "the open card being replaced does not count unless it was held")
        XCTAssertTrue(P.similarToHeld(reworded, topic: "new-topic", in: [money], replacing: "a", now: now),
                      "a held card being replaced still counts")
        XCTAssertGreaterThan(P.similarity("광고 예산을 하루 30만원으로 올릴까요", "광고 예산 하루 30만원으로 올릴까"), 0.5)
        XCTAssertLessThan(P.similarity("Which day to ship?", "Pick an icon color for the settings page"), 0.3)
    }

    // MARK: Relevance

    func testRelevanceNeedsEnoughSharedWordsAndATopicTagMatch() throws {
        func reason(_ c: P.Cite) throws -> String? {
            P.assess(try request(), known: [12: c], settings: on, channels: true, changedBefore: false, now: now).reason
        }
        XCTAssertNil(try reason(cite(12, owner: true, logic: true, overlap: 4, queryTerms: 6, tagOverlap: 1)))
        XCTAssertEqual(try reason(cite(12, owner: true, logic: true, overlap: 3, queryTerms: 4, tagOverlap: 1)), "low_relevance",
                       "three shared words are not enough")
        XCTAssertEqual(try reason(cite(12, owner: true, logic: true, overlap: 4, queryTerms: 30, tagOverlap: 1)),
                       "low_relevance", "a small share of a long question")
        XCTAssertEqual(try reason(cite(12, owner: true, logic: true, overlap: 5, queryTerms: 6, tagOverlap: 0)), "low_relevance",
                       "the memory's topic tags must match the card")
        let q = P.citeQuery(question: "Which day to ship?", pick: "Monday", category: "release")
        XCTAssertEqual(q.text, "Which day to ship?\nMonday")
        XCTAssertTrue(q.tagTerms.contains("배포"))
        XCTAssertEqual(P.citeQuery(question: "q", pick: "p", category: nil).tagTerms, "")
    }

    // MARK: Link replies

    func testTheProxyChannelTakesNoLinkReplies() {
        XCTAssertFalse(FloatProxyBotChannel.accepts(viaLink: true))
        XCTAssertTrue(FloatProxyBotChannel.accepts(viaLink: false))
        XCTAssertFalse(FloatProxyBotChannel.reachable(usesLink: true, configured: true), "the link is never a proxy channel")
        XCTAssertTrue(FloatProxyBotChannel.reachable(usesLink: false, configured: true))
        XCTAssertFalse(FloatProxyBotChannel.reachable(usesLink: false, configured: false))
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
        s.autoCategories = ["design", "schedule"]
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
        try Data("{\"enabled\":true,\"timeoutMinutes\":999,\"maxPending\":-3,\"keywords\":[\"x\"],\"autoCategories\":[\"ops\"]}".utf8)
            .write(to: file)
        let unsigned = P.Settings.load(file, key: key)
        XCTAssertFalse(unsigned.enabled)
        XCTAssertEqual(unsigned.autoCategories, [], "only a signed file may allow timer runs")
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
        // Once status has handed out a run, asking again never hands it out a second time.
        r.lateText = nil
        r.reported = true
        XCTAssertEqual(P.action(r), "already_reported")
        r.lateText = ""
        XCTAssertEqual(P.action(r), "owner_cancelled_after_run", "the answer after the run is reported on its own")
        r.lateReported = true
        XCTAssertEqual(P.action(r), "already_reported")
        r = record("pd-2")
        r.reported = true
        XCTAssertEqual(P.action(r), "wait", "nothing to report while open")
        r.state = .expired
        XCTAssertEqual(P.action(r), "do_not_run")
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
        // Posted in quiet hours: nothing runs until they end, then it asks again.
        var quiet = record("pd-3")
        quiet.quiet = true
        XCTAssertFalse(P.botText(quiet, minutesLeft: 5).contains("분 뒤 실행"))
        XCTAssertTrue(P.botText(quiet, minutesLeft: 5).contains(P.quietWaitText))
        XCTAssertEqual(P.cardTitle(quiet).split(separator: "\n").last.map(String.init), P.quietWaitText)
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
