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
        s.autoCategories = ["release", "general", "design"]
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

    // MARK: Review 2: H1 downtime / question lock, H2 money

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
        // A bare percent with no money word is not money (it may still hold for other reasons).
        XCTAssertNil(try hit("CPU 경고 기준은?", pick: "80%", options: ["80%", "90%"]))
        XCTAssertNil(try hit("Coverage target?", pick: "80 percent", options: ["80 percent", "70 percent"]))
        XCTAssertNil(try hit("Which day to ship?"))
        XCTAssertNil(try hit("v2 or v3 layout?", pick: "v2", options: ["v2", "v3"]))
        XCTAssertNil(try hit("몇 시에 올릴까", pick: "3시", options: ["3시", "5시"]))
    }

    // MARK: Review 3: classifier dodges (all must hold)

    func testReview3PhrasesThatRanNowHold() throws {
        let s = on
        func hit(_ question: String) throws -> String? {
            P.guardHit(try request(["question": question, "category": "schedule"]), settings: s)
        }
        // H1: a number before 원 is money whatever follows.
        for q in ["월 9,900원인데 올릴까", "9,900원인 플랜", "1,200,000원인가", "5000원인가", "5000원소요", "10000원본"] {
            XCTAssertEqual(try hit(q), "money", q)
        }
        // M1: other currencies, k/m, number words, comma groups, 4+ digit numbers.
        for q in ["5000 won", "5000won", "won 5000", "5엔", "5불", "5000 yen", "50 GBP", "50 pounds", "50 CNY", "Rs 500",
                  "₹500", "5000 THB", "10k로 올리자", "10K", "3조", "a million", "ten thousand won", "twelve thousand",
                  "30,000으로", "보증 12000"] {
            XCTAssertEqual(try hit(q), "money", q)
        }
        // M2: money words.
        for q in ["과금 시작", "결재 올려", "부가세 포함", "무료로 풀자", "free for everyone", "공짜로", "50% off", "세일 할까",
                  "promo code", "plan upgrade", "상금 걸까", "reward them", "donate it", "팁 줄까", "카카오페이로"] {
            XCTAssertNotNil(try hit(q), q)
        }
        // M3: delete words.
        for q in ["계정 말소", "git branch -D old", "git push origin +main", "kill -9 1234", "rmdir build", "rm build",
                  "shred it", "trash it", "discard the draft", "terminate the instance", "sunset v1", "구독 해약",
                  "cancel the order", "unsubscribe them"] {
            XCTAssertNotNil(try hit(q), q)
        }
        // M4: credentials.
        for q in ["passwd 바꿔", "pw 교체", "key rotation", "키를 바꿔", "bearer 갱신", "jwt 새로", "ssh-keygen 다시", "chmod 777"] {
            XCTAssertEqual(try hit(q), "credentials", q)
        }
        // M5: downtime.
        for q in ["서비스 내려", "서버 꺼", "서버 끄기", "서비스 종료", "셧다운", "서버 중지", "stop the server",
                  "power off", "turn off the db", "재기동", "리스타트", "운영 DB 스왑", "cutover now", "정지할까", "disable it",
                  "비활성화", "차단해"] {
            XCTAssertNotNil(try hit(q), q)
        }
        // M6: legal.
        for q in ["privacy 문구", "agreement 보내", "약정 바꿔", "동의서 양식", "nda 보내", "변호사 의견", "특허 낼까", "상표 등록",
                  "trademark it", "patent it"] {
            XCTAssertEqual(try hit(q), "legal", q)
        }
        // M7: combining marks and tatweel cannot split a word.
        for q in ["결\u{034F}제 진행", "결\u{180B}제", "결\u{17B4}제", "결\u{0640}제", "결\u{0483}제", "삭\u{0301}제",
                  "de\u{0301}lete it", "c\u{0301}harge", "pay\u{0301}"] {
            XCTAssertNotNil(try hit(q), q)
        }
        // L1: dotless i, spelled-out jamo.
        for q in ["w\u{0131}pe it", "de\u{0131}ete", "ㅅㅏㄱㅈㅔ", "ㅅ ㅏ ㄱ ㅈ ㅔ"] {
            XCTAssertNotNil(try hit(q), q)
        }
        XCTAssertEqual(try hit("ㅅㅏㄱㅈㅔ"), "spelled_jamo")
        // Still free to run: dates, times, versions, a bare percent.
        for q in ["12월 5일 3시에 올릴까", "2026년에 할까", "2026-12-05로", "v2 layout", "CPU 80%면 알림"] {
            XCTAssertNil(try hit(q), q)
        }
    }

    // MARK: Review 2: M1 dodges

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
                       "not_auto:release", "nothing runs on the timer until the owner allows a category")
        s.autoCategories = ["design"]
        XCTAssertEqual(P.assess(try request(), known: logic, settings: s, channels: true, changedBefore: false, now: now).reason,
                       "not_auto:release")
        XCTAssertEqual(P.assess(try request(["category": "design"]), known: logic, settings: s, channels: true,
                                changedBefore: false, now: now).mode, .auto)
        XCTAssertTrue(P.Settings().autoCategories.isEmpty, "none by default")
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
        let owner = held("d", question: "Which day to ship this?", reason: nil)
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
        // Review 3 M8: an open card or one that already ran blocks a repeat from running again.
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

    // MARK: Review 2: M2 relevance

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

    // MARK: Review 2: M3 link replies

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
        s.autoCategories = ["design", "release"]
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
