import Combine
import CryptoKit
import LocalAuthentication
import WebKit
import XCTest
@testable import FloatermRemote

private let agent = "mac-0123abcd"
/// `generatedAt` of `fetchedOffice`.
private let fetchedGeneratedAt = "2026-12-17T10:00:00Z"

/// office.json as the app fetched it (shape of MOBILE-PROTOCOL §10.15 and the collector): agents carry `name`,
/// quests carry `optionIds` (a–z = position in the decision record; "b" was an empty slot here).
private let fetchedOffice: [String: Any] = [
    "schemaVersion": 1,
    "generatedAt": "2026-12-17T10:00:00Z",
    "offices": [
        ["id": "main", "agents": [["id": agent, "name": "빌드 세션"], ["id": "mac-99887766", "name": "docs"]]] as [String: Any],
        ["id": "win", "agents": [["id": "mac-0000aaaa", "name": "윈도우"]]] as [String: Any],
    ] as [[String: Any]],
    "quests": [
        ["id": "q7Hk2m", "session": "release", "title": "오늘 배포할까?", "options": ["지금 배포", "내일"],
         "optionIds": ["a", "c"]] as [String: Any],
    ] as [[String: Any]],
]

/// (a) Bridge message parsing and the app-side pre-check of `act(kind, payload)`.
final class OfficeBridgeParseTests: XCTestCase {
    func testValidActionsParseTrimmed() {
        let cases: [(String, [String: Any], OfficeAction)] = [
            ("order", ["agentId": agent, "session": "docs", "text": "  make test  "], .order(agentID: agent, session: "docs", text: "make test")),
            ("todo", ["agentId": agent, "session": "docs", "title": "릴리스 노트 쓰기"], .todo(agentID: agent, session: "docs", title: "릴리스 노트 쓰기")),
            ("decide", ["id": "a1B2-c3D", "choice": "  승인 "], .decide(id: "a1B2-c3D", choice: "승인")),
            ("order", ["agentId": agent, "session": "docs", "text": String(repeating: "가", count: 500)],
             .order(agentID: agent, session: "docs", text: String(repeating: "가", count: 500))),
            ("decide", ["id": "a-------", "choice": String(repeating: "x", count: 30)], .decide(id: "a-------", choice: String(repeating: "x", count: 30))),
            // decide id is 1–8 chars (real ids are 6); choice is normally a position letter.
            ("decide", ["id": "a1B2c3", "choice": "b"], .decide(id: "a1B2c3", choice: "b")),
            ("decide", ["id": "z", "choice": "a"], .decide(id: "z", choice: "a")),
            // choice is trimmed before the length check: 32 raw, 30 after trimming.
            ("decide", ["id": "abcdefgh", "choice": " " + String(repeating: "x", count: 30) + " "],
             .decide(id: "abcdefgh", choice: String(repeating: "x", count: 30))),
            // session is trimmed, up to 100.
            ("todo", ["agentId": agent, "session": "  docs  ", "title": "t"], .todo(agentID: agent, session: "docs", title: "t")),
            ("todo", ["agentId": agent, "session": "docs", "title": String(repeating: "t", count: 200)],
             .todo(agentID: agent, session: "docs", title: String(repeating: "t", count: 200))),
            ("order", ["agentId": agent, "session": String(repeating: "s", count: 100), "text": "t"],
             .order(agentID: agent, session: String(repeating: "s", count: 100), text: "t")),
            ("order", ["agentId": agent, "session": "  " + String(repeating: "s", count: 100) + "  ", "text": "t"],
             .order(agentID: agent, session: String(repeating: "s", count: 100), text: "t")),
        ]
        for (kind, payload, expected) in cases {
            XCTAssertEqual(try? OfficeBridge.parseAction(kind: kind, payload: payload).get(), expected, "\(kind) \(payload)")
        }
    }

    func testEverythingElseIsInvalid() {
        let order: [String: Any] = ["agentId": agent, "session": "docs", "text": "ok"]
        func with(_ base: [String: Any], _ key: String, _ value: Any?) -> [String: Any] {
            var copy = base
            copy[key] = value
            return copy
        }
        let cases: [(String, Any?, Any?)] = [
            ("unknown kind", "delete", order),
            ("kind not a string", 1, order),
            ("kind missing", nil, order),
            ("kind wrong case", "Order", order),
            ("payload not an object", "order", "text"),
            ("payload missing", "order", nil),
            ("agentId uppercase hex", "order", with(order, "agentId", "mac-0123ABCD")),
            ("agentId short", "order", with(order, "agentId", "mac-0123abc")),
            ("agentId long", "order", with(order, "agentId", "mac-0123abcde")),
            ("agentId prefix", "order", with(order, "agentId", "pc-0123abcd")),
            ("agentId padded", "order", with(order, "agentId", " mac-0123abcd")),
            ("agentId missing", "order", with(order, "agentId", nil)),
            ("session missing", "order", with(order, "session", nil)),
            ("session number", "order", with(order, "session", 3)),
            ("session too long", "order", with(order, "session", String(repeating: "s", count: 101))),
            ("session newline", "order", with(order, "session", "do\ncs")),
            ("session tab", "order", with(order, "session", "do\tcs")),
            ("session escape", "order", with(order, "session", "do\u{1B}cs")),
            ("todo session too long", "todo", ["agentId": agent, "session": String(repeating: "s", count: 101), "title": "t"]),
            ("text missing", "order", with(order, "text", nil)),
            ("text empty", "order", with(order, "text", "")),
            ("text blank", "order", with(order, "text", "   ")),
            ("text too long", "order", with(order, "text", String(repeating: "a", count: 501))),
            ("text newline", "order", with(order, "text", "two\nlines")),
            ("text CR", "order", with(order, "text", "a\rb")),
            ("text tab", "order", with(order, "text", "a\tb")),
            ("text escape", "order", with(order, "text", "esc\u{1B}[0m")),
            ("text number", "order", with(order, "text", 42)),
            ("text bool", "order", with(order, "text", true)),
            ("text object", "order", with(order, "text", ["x": "y"])),
            ("extra field", "order", with(order, "extra", "x")),
            ("order with title", "order", ["agentId": agent, "session": "docs", "title": "ok"]),
            ("todo with text", "todo", ["agentId": agent, "session": "docs", "text": "ok"]),
            ("todo title newline", "todo", ["agentId": agent, "session": "docs", "title": "a\nb"]),
            // The Mac's to-do store keeps titles up to 200 characters.
            ("todo title too long", "todo", ["agentId": agent, "session": "docs", "title": String(repeating: "t", count: 201)]),
            ("decide id empty", "decide", ["id": "", "choice": "y"]),
            ("decide id padded", "decide", ["id": " abc12", "choice": "y"]),
            ("decide id long", "decide", ["id": "abcdefghi", "choice": "y"]),
            ("decide id bad char", "decide", ["id": "abcd_efg", "choice": "y"]),
            ("decide id non-ascii", "decide", ["id": "abcdefg가", "choice": "y"]),
            ("decide choice empty", "decide", ["id": "abcdefgh", "choice": ""]),
            ("decide choice too long", "decide", ["id": "abcdefgh", "choice": String(repeating: "x", count: 31)]),
            ("decide choice blank", "decide", ["id": "abcdefgh", "choice": "   "]),
            ("decide choice too long after trim", "decide", ["id": "abcdefgh", "choice": " " + String(repeating: "x", count: 31) + " "]),
            ("decide choice number", "decide", ["id": "abcdefgh", "choice": 1]),
            ("decide with agentId", "decide", ["id": "abcdefgh", "choice": "y", "agentId": agent]),
        ]
        for (name, kind, payload) in cases {
            switch OfficeBridge.parseAction(kind: kind, payload: payload) {
            case .success(let action): XCTFail("\(name): accepted \(action)")
            case .failure(let error): XCTAssertEqual(error, .invalid, name)
            }
        }
    }

    func testMessagesFromTheInjectedScript() {
        XCTAssertEqual(try? OfficeBridge.parseMessage(["op": "getOffice"]).get(), .getOffice)
        XCTAssertEqual(try? OfficeBridge.parseMessage(["op": "act", "kind": "decide", "payload": ["id": "abcdefgh", "choice": "y"]]).get(),
                       .act(.decide(id: "abcdefgh", choice: "y")))
        let bad: [(String, Any)] = [
            ("not an object", "getOffice"),
            ("no op", ["kind": "order"]),
            ("unknown op", ["op": "eval"]),
            ("op not a string", ["op": 1]),
            ("act without payload", ["op": "act", "kind": "order"]),
            ("act with bad payload", ["op": "act", "kind": "order", "payload": ["agentId": "x", "session": "s", "text": "t"]]),
        ]
        for (name, body) in bad {
            switch OfficeBridge.parseMessage(body) {
            case .success(let request): XCTFail("\(name): accepted \(request)")
            case .failure(let error): XCTAssertEqual(error, .invalid, name)
            }
        }
    }

    /// Like the Mac: a decision id never starts with `-`, so it can never read as a CLI option.
    func testDecisionIDWithALeadingDashIsInvalid() {
        for bad in ["-", "-h", "--help", "--------", "-a1B2c", "--"] {
            XCTAssertFalse(OfficeBridge.isDecisionID(bad), bad)
            XCTAssertNil(try? OfficeBridge.parseAction(kind: "decide", payload: ["id": bad, "choice": "a"]).get(), bad)
        }
        for good in ["a-------", "a1B2-c3D", "q7Hk2m"] {
            XCTAssertTrue(OfficeBridge.isDecisionID(good), good)
        }
    }

    func testConfirmSheetShowsWhatWillBeSent() {
        let long = String(repeating: "x", count: 480) + " tail-marker"
        let order = OfficeAction.order(agentID: agent, session: "docs", text: long)
        XCTAssertEqual(order.confirmTitle, "이 지시를 보낼까?")
        let todo = OfficeAction.todo(agentID: agent, session: "docs", title: "릴리스 노트 쓰기")
        XCTAssertFalse(todo.confirmTitle.isEmpty)
        XCTAssertNotEqual(todo.confirmTitle, order.confirmTitle)
        let decide = OfficeAction.decide(id: "abcdefgh", choice: "승인")
        XCTAssertFalse(decide.confirmTitle.isEmpty)
    }
}

/// The confirm sheet shows the app's own fetched office data, never the page's payload text.
final class OfficeConfirmModelTests: XCTestCase {
    func testOrderAndTodoShowTheFetchedAgentNameNotThePageSession() throws {
        let order = OfficeAction.order(agentID: agent, session: "PAGE-SAID-THIS", text: "make test")
        let model = try XCTUnwrap(OfficeConfirmModel.make(act: order, office: fetchedOffice))
        XCTAssertEqual(model.action, order)
        XCTAssertEqual(model.target, "빌드 세션")
        XCTAssertEqual(model.preview, "make test")
        XCTAssertEqual(model.headline, order.confirmTitle)
        XCTAssertNil(model.decisionTitle)
        XCTAssertNil(model.choiceLabel)

        // An agent in another room of the same snapshot.
        let todo = OfficeAction.todo(agentID: "mac-0000aaaa", session: "", title: "릴리스 노트 쓰기")
        let todoModel = try XCTUnwrap(OfficeConfirmModel.make(act: todo, office: fetchedOffice))
        XCTAssertEqual(todoModel.target, "윈도우")
        XCTAssertEqual(todoModel.preview, "릴리스 노트 쓰기")
    }

    func testDecideShowsTheFetchedTitleAndTheChosenOption() throws {
        let first = OfficeAction.decide(id: "q7Hk2m", choice: "a")
        let model = try XCTUnwrap(OfficeConfirmModel.make(act: first, office: fetchedOffice))
        XCTAssertEqual(model.action, first)
        XCTAssertNil(model.target)
        XCTAssertEqual(model.decisionTitle, "오늘 배포할까?")
        XCTAssertEqual(model.choiceLabel, "지금 배포")
        XCTAssertTrue(model.preview.contains("오늘 배포할까?"))
        XCTAssertTrue(model.preview.contains("지금 배포"))
        // The option id, not the shown position: "c" is the second shown option.
        let second = try XCTUnwrap(OfficeConfirmModel.make(act: .decide(id: "q7Hk2m", choice: "c"), office: fetchedOffice))
        XCTAssertEqual(second.choiceLabel, "내일")
    }

    func testAnythingNotExactlyOnceInTheFetchedOfficeIsNil() {
        let order = OfficeAction.order(agentID: agent, session: "docs", text: "t")
        XCTAssertNil(OfficeConfirmModel.make(act: order, office: nil), "nothing fetched yet")
        XCTAssertNil(OfficeConfirmModel.make(act: order, office: [:]))
        XCTAssertNil(OfficeConfirmModel.make(act: .order(agentID: "mac-deadbeef", session: "빌드 세션", text: "t"), office: fetchedOffice),
                     "unknown agent, even with a known name in session")
        XCTAssertNil(OfficeConfirmModel.make(act: .todo(agentID: "mac-deadbeef", session: "docs", title: "t"), office: fetchedOffice))

        func office(agents: [[String: Any]]) -> [String: Any] {
            ["generatedAt": fetchedGeneratedAt, "offices": [["id": "main", "agents": agents] as [String: Any]]]
        }
        XCTAssertNotNil(OfficeConfirmModel.make(act: order, office: office(agents: [["id": agent, "name": "A"]])), "baseline")
        let names: [(String, Any?)] = [("missing", nil), ("empty", ""), ("blank", "   "), ("control", "빌드\n세션"),
                                       ("bidi", "빌드\u{202E}세션"), ("not a string", 7)]
        for (label, name) in names {
            var entry: [String: Any] = ["id": agent]
            if let name { entry["name"] = name }
            XCTAssertNil(OfficeConfirmModel.make(act: order, office: office(agents: [entry])), "name \(label)")
        }
        let twice: [String: Any] = ["generatedAt": fetchedGeneratedAt,
                                    "offices": [["id": "main", "agents": [["id": agent, "name": "A"]]] as [String: Any],
                                                ["id": "win", "agents": [["id": agent, "name": "B"]]] as [String: Any]]]
        XCTAssertNil(OfficeConfirmModel.make(act: order, office: twice), "same agent id twice: ambiguous")

        let decides: [(String, String, String)] = [
            ("unknown id", "zz9999", "a"),
            ("prefix of a real id", "q7Hk", "a"),
            ("other case", "Q7HK2M", "a"),
            ("empty slot letter", "q7Hk2m", "b"),
            ("letter not in optionIds", "q7Hk2m", "z"),
            ("label instead of an option id", "q7Hk2m", "지금 배포"),
        ]
        for (label, id, choice) in decides {
            XCTAssertNil(OfficeConfirmModel.make(act: .decide(id: id, choice: choice), office: fetchedOffice), label)
        }

        func quests(_ quest: [String: Any], twice: Bool = false) -> [String: Any] {
            ["generatedAt": fetchedGeneratedAt, "quests": twice ? [quest, quest] : [quest]]
        }
        let base: [String: Any] = ["id": "q7Hk2m", "title": "오늘 배포할까?", "options": ["지금 배포", "내일"], "optionIds": ["a", "c"]]
        func with(_ key: String, _ value: Any?) -> [String: Any] {
            var quest = base
            quest[key] = value
            return quest
        }
        let pick = OfficeAction.decide(id: "q7Hk2m", choice: "c")
        XCTAssertNotNil(OfficeConfirmModel.make(act: pick, office: quests(base)), "baseline")
        XCTAssertNil(OfficeConfirmModel.make(act: pick, office: quests(base, twice: true)), "same decision id twice")
        XCTAssertNil(OfficeConfirmModel.make(act: pick, office: quests(with("optionIds", nil))), "no optionIds")
        XCTAssertNil(OfficeConfirmModel.make(act: pick, office: quests(with("optionIds", ["a", "c", "c"]))), "duplicate option id")
        XCTAssertNil(OfficeConfirmModel.make(act: pick, office: quests(with("options", ["지금 배포"]))), "option id past the options")
        XCTAssertNil(OfficeConfirmModel.make(act: pick, office: quests(with("options", ["지금 배포", ""]))), "empty option label")
        XCTAssertNil(OfficeConfirmModel.make(act: pick, office: quests(with("options", ["지금 배포", "내\u{0007}일"]))), "control in label")
        XCTAssertNil(OfficeConfirmModel.make(act: pick, office: quests(with("title", nil))), "no title")
        XCTAssertNil(OfficeConfirmModel.make(act: pick, office: quests(with("title", " "))), "blank title")
    }

    /// Replaces the old OfficeAction.confirmPreview check: a long order is shown whole on the sheet, nothing cut.
    func testLongOrderTextAppearsWholeInThePreview() throws {
        let long = String(repeating: "x", count: 480) + " tail-marker"
        let order = OfficeAction.order(agentID: agent, session: "docs", text: long)
        let model = try XCTUnwrap(OfficeConfirmModel.make(act: order, office: fetchedOffice))
        XCTAssertEqual(model.preview, long)
        XCTAssertTrue(model.preview.hasSuffix(" tail-marker"))
        let todo = try XCTUnwrap(OfficeConfirmModel.make(act: .todo(agentID: agent, session: "docs", title: "릴리스 노트 쓰기"),
                                                         office: fetchedOffice))
        XCTAssertEqual(todo.preview, "릴리스 노트 쓰기")
    }

    // The sheet remembers which office it was built from.
    func testModelCarriesTheFetchedOfficeGeneratedAt() throws {
        let order = try XCTUnwrap(OfficeConfirmModel.make(act: .order(agentID: agent, session: "docs", text: "t"), office: fetchedOffice))
        XCTAssertEqual(order.generatedAt, fetchedGeneratedAt)
        let decide = try XCTUnwrap(OfficeConfirmModel.make(act: .decide(id: "q7Hk2m", choice: "c"), office: fetchedOffice))
        XCTAssertEqual(decide.generatedAt, fetchedGeneratedAt)
        // Other ISO 8601 forms the collector may write.
        for form in ["2026-12-17T10:00:00.123Z", "2026-12-17T19:00:00+09:00"] {
            var office = fetchedOffice
            office["generatedAt"] = form
            XCTAssertEqual(OfficeConfirmModel.make(act: .decide(id: "q7Hk2m", choice: "a"), office: office)?.generatedAt, form, form)
        }
    }

    // An office without a usable generatedAt gives no sheet for any kind.
    func testOfficeWithoutAValidGeneratedAtGivesNoSheet() {
        let cases: [(String, Any?)] = [
            ("missing", nil), ("empty", ""), ("blank", "  "), ("number", 1_800_000_000), ("not a date", "yesterday"),
            ("date only", "2026-12-17"), ("newline", "2026-12-17T10:00:00Z\n"),
            ("too long", "2026-12-17T10:00:00.123456789012345678901Z"),
        ]
        let acts: [OfficeAction] = [.order(agentID: agent, session: "docs", text: "t"),
                                    .todo(agentID: agent, session: "docs", title: "t"),
                                    .decide(id: "q7Hk2m", choice: "a")]
        for (name, value) in cases {
            var office = fetchedOffice
            office["generatedAt"] = value
            XCTAssertFalse(OfficeBridge.isGeneratedAt(value), name)
            for act in acts {
                XCTAssertNil(OfficeConfirmModel.make(act: act, office: office), "\(name) \(act.kind)")
            }
        }
        XCTAssertTrue(OfficeBridge.isGeneratedAt(fetchedGeneratedAt))
    }
}

/// The act sent to the Mac carries the sheet's label and the fetched office's generatedAt, never the page's.
@MainActor
final class OfficeSignedActTests: XCTestCase {
    func testSignedActTakesLabelAndGeneratedAtFromTheModel() throws {
        let decide = try XCTUnwrap(OfficeConfirmModel.make(act: .decide(id: "q7Hk2m", choice: "c"), office: fetchedOffice))
        XCTAssertEqual(OfficeSignedAct(model: decide),
                       OfficeSignedAct(action: .decide(id: "q7Hk2m", choice: "c"), label: "내일", generatedAt: fetchedGeneratedAt))
        let order = try XCTUnwrap(OfficeConfirmModel.make(act: .order(agentID: agent, session: "docs", text: "go"), office: fetchedOffice))
        let signedOrder = OfficeSignedAct(model: order)
        XCTAssertEqual(signedOrder.action, .order(agentID: agent, session: "docs", text: "go"))
        XCTAssertNil(signedOrder.label)
        XCTAssertEqual(signedOrder.generatedAt, fetchedGeneratedAt)
        XCTAssertNotNil(signedOrder.clientId.flatMap(UUID.init(uuidString:)))
    }

    // What the handler sends is built from the app's own fetched office.
    func testHandlerSendsTheSheetsLabelAndTheFetchedGeneratedAt() async throws {
        var sent: [OfficeSignedAct] = []
        var shown: [OfficeConfirmModel] = []
        let h = OfficeBridgeHandler(fetchOffice: { fetchedOffice },
                                    confirm: { shown.append($0); return true },
                                    sendAct: { sent.append($0) })
        _ = await h.handle(["op": "getOffice"], isMainFrame: true, frameURL: OfficeScheme.indexURL)
        let decide = await h.handle(["op": "act", "kind": "decide", "payload": ["id": "q7Hk2m", "choice": "c"]],
                                    isMainFrame: true, frameURL: OfficeScheme.indexURL)
        XCTAssertEqual(decide["ok"] as? Bool, true)
        let todo = await h.handle(["op": "act", "kind": "todo", "payload": ["agentId": agent, "session": "docs", "title": "할 일"]],
                                  isMainFrame: true, frameURL: OfficeScheme.indexURL)
        XCTAssertEqual(todo["ok"] as? Bool, true)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.first, OfficeSignedAct(action: .decide(id: "q7Hk2m", choice: "c"),
                                                   label: "내일", generatedAt: fetchedGeneratedAt))
        XCTAssertEqual(sent.last?.action, .todo(agentID: agent, session: "docs", title: "할 일"))
        XCTAssertEqual(sent.last?.generatedAt, fetchedGeneratedAt)
        XCTAssertNotNil(sent.last?.clientId.flatMap(UUID.init(uuidString:)))
        // The label sent is exactly the one the sheet showed.
        XCTAssertEqual(sent.first?.label, shown.first?.choiceLabel)
    }

    /// The page can never supply label or generatedAt: extra keys are refused before any sheet.
    func testPageCannotSupplyLabelOrGeneratedAt() async {
        var confirms = 0
        var sends = 0
        let h = OfficeBridgeHandler(fetchOffice: { fetchedOffice },
                                    confirm: { _ in confirms += 1; return true },
                                    sendAct: { _ in sends += 1 })
        _ = await h.handle(["op": "getOffice"], isMainFrame: true, frameURL: OfficeScheme.indexURL)
        let bodies: [[String: Any]] = [
            ["op": "act", "kind": "decide", "payload": ["id": "q7Hk2m", "choice": "c", "label": "지금 배포"]],
            ["op": "act", "kind": "decide", "payload": ["id": "q7Hk2m", "choice": "c", "generatedAt": "2027-01-01T00:00:00Z"]],
            ["op": "act", "kind": "order", "payload": ["agentId": agent, "session": "docs", "text": "go", "generatedAt": "x"]],
        ]
        for body in bodies {
            let reply = await h.handle(body, isMainFrame: true, frameURL: OfficeScheme.indexURL)
            XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": "invalid"] as NSDictionary, "\(body)")
        }
        XCTAssertEqual(confirms, 0)
        XCTAssertEqual(sends, 0)
    }

    // The last fetched office has no generatedAt → invalid, no sheet, nothing sent.
    func testLastOfficeWithoutGeneratedAtIsInvalidAndNeverAsks() async {
        var office = fetchedOffice
        office["generatedAt"] = nil
        var confirms = 0
        var sends = 0
        let h = OfficeBridgeHandler(fetchOffice: { office },
                                    confirm: { _ in confirms += 1; return true },
                                    sendAct: { _ in sends += 1 })
        _ = await h.handle(["op": "getOffice"], isMainFrame: true, frameURL: OfficeScheme.indexURL)
        let acts: [[String: Any]] = [
            ["op": "act", "kind": "decide", "payload": ["id": "q7Hk2m", "choice": "a"]],
            ["op": "act", "kind": "order", "payload": ["agentId": agent, "session": "docs", "text": "go"]],
        ]
        for act in acts {
            let reply = await h.handle(act, isMainFrame: true, frameURL: OfficeScheme.indexURL)
            XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": "invalid"] as NSDictionary, "\(act)")
        }
        XCTAssertEqual(confirms, 0)
        XCTAssertEqual(sends, 0)
    }

    // The Mac's stale reaches the page as invalid, and the owner gets a native message.
    func testStaleFromTheMacIsInvalidForThePageAndTellsTheOwner() async {
        var notices: [String] = []
        let h = OfficeBridgeHandler(fetchOffice: { fetchedOffice },
                                    confirm: { _ in true },
                                    sendAct: { _ in throw RemoteClientError.server(status: 409, code: "stale") },
                                    notice: { notices.append($0) })
        _ = await h.handle(["op": "getOffice"], isMainFrame: true, frameURL: OfficeScheme.indexURL)
        let reply = await h.handle(["op": "act", "kind": "decide", "payload": ["id": "q7Hk2m", "choice": "a"]],
                                   isMainFrame: true, frameURL: OfficeScheme.indexURL)
        XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": "invalid"] as NSDictionary)
        XCTAssertEqual(notices, ["사무실을 새로고침한 뒤 다시 해줘."])
    }

    /// Other failures never show the stale message.
    func testOtherFailuresShowNoOwnerNotice() async {
        let errors: [Error] = [RemoteClientError.server(status: 409, code: "denied"), RemoteClientError.server(status: 400, code: "invalid"),
                               RemoteClientError.server(status: 404, code: "not_found"), RemoteTransportError.unreachable, LAError(.userCancel)]
        for error in errors {
            var notices: [String] = []
            let h = OfficeBridgeHandler(fetchOffice: { fetchedOffice }, confirm: { _ in true },
                                        sendAct: { _ in throw error }, notice: { notices.append($0) })
            _ = await h.handle(["op": "getOffice"], isMainFrame: true, frameURL: OfficeScheme.indexURL)
            _ = await h.handle(["op": "act", "kind": "decide", "payload": ["id": "q7Hk2m", "choice": "a"]],
                               isMainFrame: true, frameURL: OfficeScheme.indexURL)
            XCTAssertTrue(notices.isEmpty, "\(error)")
        }
    }
}

/// (d) Building the requests to the Mac.
final class OfficeBridgeRequestTests: XCTestCase {
    func testOfficeReadIsAPlainSignedGet() {
        let request = OfficeBridge.officeRequest
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "/v1/office")
        XCTAssertNil(request.body)
        XCTAssertFalse(request.write)
    }

    // The body carries generatedAt (all kinds) and label (decide payload).
    func testActRequestCarriesKindPayloadLabelAndGeneratedAt() throws {
        let gen = fetchedGeneratedAt
        let cases: [(OfficeSignedAct, String, [String: String])] = [
            (OfficeSignedAct(action: .order(agentID: agent, session: "docs", text: "make test"), label: nil, generatedAt: gen),
             "order", ["agentId": agent, "session": "docs", "text": "make test"]),
            (OfficeSignedAct(action: .todo(agentID: agent, session: "docs", title: "할 일"), label: nil, generatedAt: gen),
             "todo", ["agentId": agent, "session": "docs", "title": "할 일"]),
            (OfficeSignedAct(action: .decide(id: "abcdefgh", choice: "c"), label: "내일", generatedAt: gen),
             "decide", ["id": "abcdefgh", "choice": "c", "label": "내일"]),
        ]
        for (act, kind, payload) in cases {
            XCTAssertEqual(act.action.kind, kind)
            let request = OfficeBridge.actRequest(act)
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.path, "/v1/office/act")
            XCTAssertTrue(request.write, "writes use the bio key (Face ID)")
            let body = try XCTUnwrap(request.body)
            let fields: Set<String> = kind == "decide" ? ["kind", "payload", "generatedAt"] : ["kind", "payload", "generatedAt", "clientId"]
            XCTAssertEqual(Set(body.keys), fields, kind)
            XCTAssertEqual(body["clientId"] as? String, act.clientId)
            XCTAssertEqual(OfficeBridge.actRequest(act).body?["clientId"] as? String, act.clientId)
            XCTAssertEqual(body["kind"] as? String, kind)
            XCTAssertEqual(body["payload"] as? [String: String], payload, kind)
            XCTAssertEqual(body["generatedAt"] as? String, gen, kind)
            XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: body))
        }
    }

    /// The page's payload names are unchanged: the app adds label/generatedAt only in the request body.
    func testActionPayloadKeepsThePageFieldNames() {
        XCTAssertEqual(OfficeAction.order(agentID: agent, session: "docs", text: "t").payload, ["agentId": agent, "session": "docs", "text": "t"])
        XCTAssertEqual(OfficeAction.todo(agentID: agent, session: "docs", title: "t").payload, ["agentId": agent, "session": "docs", "title": "t"])
        XCTAssertEqual(OfficeAction.decide(id: "abcdefgh", choice: "승인").payload, ["id": "abcdefgh", "choice": "승인"])
    }
}

/// (c) Mac/transport errors and results → bridge codes and replies.
final class OfficeBridgeErrorMappingTests: XCTestCase {
    struct OtherError: Error {}

    func testOfficeErrors() {
        let cases: [(Error, OfficeBridgeError)] = [
            (RemoteTransportError.unreachable, .offline),
            (RemoteClientError.notPaired, .offline),
            (RemoteClientError.server(status: 401, code: "unauthorized"), .denied),
            (RemoteClientError.server(status: 403, code: "forbidden"), .denied),
            (RemoteClientError.server(status: 403, code: "denied"), .denied),
            (RemoteClientError.server(status: 413, code: "too_large"), .tooLarge),
            (RemoteClientError.server(status: 500, code: "too_large"), .tooLarge),
            (RemoteClientError.server(status: 500, code: "internal"), .failed),
            (RemoteClientError.server(status: 404, code: "not_found"), .failed),
            (RemoteClientError.refused(status: 403, code: "denied", reason: "no"), .denied),
            (RemoteClientError.wrongMac, .failed),
            (RemoteClientError.malformed, .failed),
            (RemoteTransportError.malformed, .failed),
            (OtherError(), .failed),
        ]
        for (error, expected) in cases {
            XCTAssertEqual(OfficeBridge.officeError(error), expected, "\(error)")
        }
        // Only the four getOffice codes ever come out.
        for (error, _) in cases {
            XCTAssertTrue([OfficeBridgeError.offline, .denied, .tooLarge, .failed].contains(OfficeBridge.officeError(error)))
        }
    }

    /// No office.json on the Mac yet: `not_connected` is `failed` for the page, and the app shows the collector notice.
    func testNotConnectedIsFailedForThePageAndRecognisedByTheApp() throws {
        let notConnected: [Error] = [RemoteClientError.server(status: 404, code: "not_connected"),
                                     RemoteClientError.refused(status: 404, code: "not_connected", reason: "x")]
        for error in notConnected {
            XCTAssertTrue(OfficeBridge.isNotConnected(error), "\(error)")
            XCTAssertEqual(OfficeBridge.officeError(error), .failed, "\(error)")
            XCTAssertNil(OfficeBridge.ownerNotice(error), "\(error)")
        }
        let others: [Error] = [RemoteClientError.server(status: 404, code: "not_found"),
                               RemoteClientError.server(status: 500, code: "failed"), RemoteTransportError.unreachable,
                               RemoteClientError.notPaired, OtherError()]
        for error in others {
            XCTAssertFalse(OfficeBridge.isNotConnected(error), "\(error)")
        }
        XCTAssertEqual(OfficeBridge.notConnectedNotice, "수집기를 연결하면 사무실이 보여요")
        let docs = OfficeBridge.collectorDocsURL
        XCTAssertEqual(docs.scheme, "https")
        XCTAssertEqual(docs.host, "github.com")
        XCTAssertTrue(docs.path.hasSuffix("/docs/floaterm/MOBILE-PROTOCOL.md"))
        XCTAssertEqual(docs.fragment, "connecting-a-collector")
        // The page↔app error list is unchanged: no `not_connected` code for the page.
        XCTAssertNil(OfficeBridgeError(rawValue: "not_connected"))
    }

    @MainActor
    func testCoordinatorShowsTheCollectorNoticeOnlyForNotConnected() {
        let coordinator = OfficeCoordinator()
        XCTAssertFalse(coordinator.notConnected)
        coordinator.officeFetched(error: RemoteClientError.server(status: 404, code: "not_connected"))
        XCTAssertTrue(coordinator.notConnected)
        coordinator.officeFetched(error: RemoteTransportError.unreachable)
        XCTAssertFalse(coordinator.notConnected)
        coordinator.officeFetched(error: RemoteClientError.server(status: 404, code: "not_connected"))
        coordinator.close()
        XCTAssertFalse(coordinator.notConnected)
    }

    func testActErrors() {
        let cases: [(Error, OfficeBridgeError)] = [
            // Face ID declined/cancelled: the bio key could not sign.
            (LAError(.userCancel), .cancelled),
            (LAError(.authenticationFailed), .cancelled),
            (OtherError(), .cancelled),
            (CancellationError(), .cancelled),
            (RemoteTransportError.unreachable, .offline),
            (RemoteClientError.notPaired, .offline),
            (RemoteClientError.server(status: 400, code: "invalid"), .invalid),
            (RemoteClientError.server(status: 422, code: "bad_request"), .invalid),
            (RemoteClientError.server(status: 404, code: "not_found"), .notFound),
            (RemoteClientError.server(status: 429, code: "rate_limited"), .rateLimited),
            (RemoteClientError.server(status: 401, code: "unauthorized"), .denied),
            (RemoteClientError.server(status: 403, code: "biometric_required"), .denied),
            (RemoteClientError.server(status: 409, code: "not_found"), .notFound),
            (RemoteClientError.refused(status: 429, code: "rate_limited", reason: "slow down"), .rateLimited),
            (RemoteClientError.server(status: 500, code: "internal"), .failed),
            (RemoteClientError.server(status: 413, code: "too_large"), .failed),
            (RemoteClientError.wrongMac, .failed),
            (RemoteClientError.malformed, .failed),
            (RemoteTransportError.malformed, .failed),
        ]
        for (error, expected) in cases {
            XCTAssertEqual(OfficeBridge.actError(error), expected, "\(error)")
        }
        for (error, _) in cases {
            XCTAssertNotEqual(OfficeBridge.actError(error), .tooLarge, "too_large is a getOffice code only")
        }
    }

    // The Mac's stale (409) is invalid for the page — by code, since 409 is also `denied` — and
    // the only error with an owner notice.
    func testStaleIsInvalidForThePageWithAnOwnerNotice() {
        let stale: [Error] = [RemoteClientError.server(status: 409, code: "stale"),
                              RemoteClientError.refused(status: 409, code: "stale", reason: "x")]
        for error in stale {
            XCTAssertEqual(OfficeBridge.actError(error), .invalid, "\(error)")
            XCTAssertEqual(OfficeBridge.ownerNotice(error), "사무실을 새로고침한 뒤 다시 해줘.", "\(error)")
        }
        XCTAssertEqual(OfficeBridge.staleNotice, "사무실을 새로고침한 뒤 다시 해줘.")
        let others: [Error] = [
            RemoteClientError.server(status: 409, code: "denied"), RemoteClientError.server(status: 409, code: "conflict"),
            RemoteClientError.server(status: 400, code: "invalid"), RemoteClientError.server(status: 404, code: "not_found"),
            RemoteClientError.server(status: 429, code: "rate_limited"), RemoteClientError.server(status: 500, code: "failed"),
            RemoteTransportError.unreachable, RemoteClientError.notPaired, LAError(.userCancel), OtherError(),
        ]
        for error in others {
            XCTAssertNil(OfficeBridge.ownerNotice(error), "\(error)")
        }
        // The page↔app error list is unchanged: no `stale` code for the page.
        XCTAssertNil(OfficeBridgeError(rawValue: "stale"))
    }

    func testRepliesCarryCodesOnly() throws {
        let office: [String: Any] = ["agents": [["id": agent, "state": "working"]], "updatedAt": "2026-12-17T00:00:00Z"]
        let ok = OfficeBridge.officeReply(.success(office))
        XCTAssertEqual(ok["ok"] as? Bool, true)
        let data = try XCTUnwrap(ok["data"] as? [String: Any])
        XCTAssertEqual(data as NSDictionary, office as NSDictionary, "office.json passes as is")
        XCTAssertEqual(Set(ok.keys), ["ok", "data"])
        for code in OfficeBridgeError.allCases {
            let reply = OfficeBridge.officeReply(.failure(code))
            XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": code.rawValue] as NSDictionary)
            let act = OfficeBridge.actReply(.failure(code))
            XCTAssertEqual(act as NSDictionary, ["ok": false, "error": code.rawValue] as NSDictionary)
        }
        XCTAssertEqual(OfficeBridge.actReply(.success(())) as NSDictionary, ["ok": true] as NSDictionary)
        XCTAssertEqual(OfficeBridgeError.allCases.map(\.rawValue).sorted(),
                       ["cancelled", "denied", "failed", "invalid", "not_found", "offline", "rate_limited", "too_large"])
    }
}

/// The bridge flow without WebKit: invalid never asks, declined never sends, results map to codes.
@MainActor
final class OfficeBridgeHandlerTests: XCTestCase {
    struct Calls {
        var fetch = 0
        var confirms: [OfficeAction] = []
        /// The page's action of each signed act sent.
        var sends: [OfficeAction] = []
    }

    func handler(office: Result<[String: Any], Error> = .success([:]), confirmAnswer: Bool = true, sendError: Error? = nil,
                 calls: @escaping (Calls) -> Void) -> OfficeBridgeHandler {
        var record = Calls()
        return OfficeBridgeHandler(
            fetchOffice: { record.fetch += 1; calls(record); return try office.get() },
            confirm: { record.confirms.append($0.action); calls(record); return confirmAnswer },
            sendAct: { record.sends.append($0.action); calls(record); if let sendError { throw sendError } })
    }

    /// A message from the page itself: main frame at floaterm-office://walk/index.html.
    func fromPage(_ h: OfficeBridgeHandler, _ body: [String: Any]) async -> [String: Any] {
        await h.handle(body, isMainFrame: true, frameURL: OfficeScheme.indexURL)
    }

    func testGetOffice() async {
        var seen = Calls()
        let ok = handler(office: .success(["agents": [String](), "v": 1])) { seen = $0 }
        let reply = await fromPage(ok, ["op": "getOffice"])
        XCTAssertEqual(reply as NSDictionary, ["ok": true, "data": ["agents": [String](), "v": 1]] as NSDictionary)
        XCTAssertEqual(seen.fetch, 1)
        XCTAssertTrue(seen.confirms.isEmpty, "reads never ask")

        let offline = handler(office: .failure(RemoteTransportError.unreachable)) { _ in }
        let offReply = await fromPage(offline, ["op": "getOffice"])
        XCTAssertEqual(offReply as NSDictionary, ["ok": false, "error": "offline"] as NSDictionary)
    }

    /// The Mac's per-office `resources` (levels, numbers, severe flag) reach the page untouched.
    func testGetOfficePassesResourcesToThePage() async {
        let resources: [String: Any] = [
            "generatedAt": "2026-12-17T10:00:00Z",
            "offices": ["mac": ["level": "severe", "severe": true, "cpu": 100, "mem": 46, "diskFreeGB": 7],
                        "win": ["level": "ok", "severe": false, "mem": 78]],
        ]
        var office = fetchedOffice
        office["resources"] = resources
        let h = handler(office: .success(office)) { _ in }
        let reply = await fromPage(h, ["op": "getOffice"])
        let data = reply["data"] as? [String: Any]
        XCTAssertEqual(data?["resources"] as? NSDictionary, resources as NSDictionary)
        XCTAssertEqual(data?["generatedAt"] as? String, fetchedGeneratedAt)
    }

    func testOnlyThePageMainFrameIsHeard() async {
        let act: [String: Any] = ["op": "act", "kind": "decide", "payload": ["id": "abcdefgh", "choice": "y"]]
        let senders: [(String, Bool, URL?)] = [
            ("subframe on the page URL", false, OfficeScheme.indexURL),
            ("main frame on file://", true, URL(fileURLWithPath: "/tmp/walk/index.html")),
            ("main frame on https", true, URL(string: "https://example.com/")),
            ("main frame on another host", true, URL(string: "floaterm-office://other/index.html")),
            ("main frame on about:blank", true, URL(string: "about:blank")),
            ("no frame URL", true, nil),
        ]
        for (name, isMainFrame, url) in senders {
            XCTAssertFalse(OfficeBridge.acceptsSender(isMainFrame: isMainFrame, url: url), name)
            let bodies: [[String: Any]] = [act, ["op": "getOffice"]]
            for body in bodies {
                var seen = Calls()
                let h = handler { seen = $0 }
                let reply = await h.handle(body, isMainFrame: isMainFrame, frameURL: url)
                XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": "denied"] as NSDictionary, name)
                XCTAssertEqual(seen.fetch, 0, name)
                XCTAssertTrue(seen.confirms.isEmpty, name)
                XCTAssertTrue(seen.sends.isEmpty, name)
            }
        }
        XCTAssertTrue(OfficeBridge.acceptsSender(isMainFrame: true, url: OfficeScheme.indexURL))
        XCTAssertTrue(OfficeBridge.acceptsSender(isMainFrame: true, url: URL(string: "floaterm-office://walk/index.html#quests")))
    }

    func testSecondActWhileConfirmOpenIsRateLimited() async throws {
        var confirms: [OfficeAction] = []
        var sends: [OfficeAction] = []
        var fetches = 0
        var gate: CheckedContinuation<Bool, Never>?
        let h = OfficeBridgeHandler(
            fetchOffice: { fetches += 1; return fetchedOffice },
            confirm: { model in
                confirms.append(model.action)
                return await withCheckedContinuation { gate = $0 }
            },
            sendAct: { sends.append($0.action) })
        // The page loads the office before it can act (acts are checked against it).
        let loaded = await fromPage(h, ["op": "getOffice"])
        XCTAssertEqual(loaded["ok"] as? Bool, true)
        let first: [String: Any] = ["op": "act", "kind": "decide", "payload": ["id": "q7Hk2m", "choice": "a"]]
        let second: [String: Any] = ["op": "act", "kind": "order", "payload": ["agentId": agent, "session": "docs", "text": "go"]]
        // Tasks return the reply as a short string ("ok" / error code) so their result type is Sendable.
        func code(_ reply: [String: Any]) -> String { reply["ok"] as? Bool == true ? "ok" : (reply["error"] as? String ?? "?") }
        let firstTask = Task { code(await self.fromPage(h, first)) }
        // Wait (bounded) until the first confirm sheet is open.
        for _ in 0..<200 where gate == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        guard let open = gate else {
            XCTFail("the first act never reached confirm")
            _ = await firstTask.value
            return
        }
        let busy = await fromPage(h, second)
        XCTAssertEqual(busy as NSDictionary, ["ok": false, "error": "rate_limited"] as NSDictionary)
        XCTAssertEqual(confirms.count, 1, "no second confirm")
        // Reads still work while the sheet is open.
        let read = await fromPage(h, ["op": "getOffice"])
        XCTAssertEqual(read["ok"] as? Bool, true)
        XCTAssertEqual(fetches, 2)
        gate = nil
        open.resume(returning: true)
        let firstReply = await firstTask.value
        XCTAssertEqual(firstReply, "ok")
        XCTAssertEqual(sends, [.decide(id: "q7Hk2m", choice: "a")])
        // Once the sheet is closed the next act asks again.
        let thirdTask = Task { code(await self.fromPage(h, second)) }
        for _ in 0..<200 where gate == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        let next = try XCTUnwrap(gate, "a later act asks again")
        next.resume(returning: false)
        let thirdReply = await thirdTask.value
        XCTAssertEqual(thirdReply, "cancelled")
        XCTAssertEqual(confirms.count, 2)
    }

    func testInvalidActNeverAsksOrSends() async {
        var seen = Calls()
        let h = handler { seen = $0 }
        let reply = await fromPage(h, ["op": "act", "kind": "order", "payload": ["agentId": "nope", "session": "s", "text": "t"]])
        XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": "invalid"] as NSDictionary)
        XCTAssertTrue(seen.confirms.isEmpty)
        XCTAssertTrue(seen.sends.isEmpty)
    }

    func testDeclinedConfirmIsCancelledAndNotSent() async {
        var seen = Calls()
        let h = handler(office: .success(fetchedOffice), confirmAnswer: false) { seen = $0 }
        _ = await fromPage(h, ["op": "getOffice"])
        let reply = await fromPage(h, ["op": "act", "kind": "decide", "payload": ["id": "q7Hk2m", "choice": "c"]])
        XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": "cancelled"] as NSDictionary)
        XCTAssertEqual(seen.confirms, [.decide(id: "q7Hk2m", choice: "c")])
        XCTAssertTrue(seen.sends.isEmpty)
    }

    /// The page loads the office first; an act with nothing fetched yet has nothing to check against.
    func testActBeforeAnyFetchedOfficeIsInvalidAndNeverAsks() async {
        var seen = Calls()
        let h = handler(office: .success(fetchedOffice)) { seen = $0 }
        let acts: [[String: Any]] = [
            ["op": "act", "kind": "order", "payload": ["agentId": agent, "session": "빌드 세션", "text": "go"]],
            ["op": "act", "kind": "decide", "payload": ["id": "q7Hk2m", "choice": "a"]],
        ]
        for act in acts {
            let reply = await fromPage(h, act)
            XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": "invalid"] as NSDictionary)
        }
        XCTAssertEqual(seen.fetch, 0)
        XCTAssertTrue(seen.confirms.isEmpty)
        XCTAssertTrue(seen.sends.isEmpty)
    }

    /// An agent, decision or option id missing from the fetched office never reaches the sheet.
    func testActMissingFromTheFetchedOfficeIsInvalidAndNeverAsks() async {
        var seen = Calls()
        let h = handler(office: .success(fetchedOffice)) { seen = $0 }
        _ = await fromPage(h, ["op": "getOffice"])
        let acts: [[String: Any]] = [
            ["op": "act", "kind": "order", "payload": ["agentId": "mac-deadbeef", "session": "빌드 세션", "text": "go"]],
            ["op": "act", "kind": "todo", "payload": ["agentId": "mac-deadbeef", "session": "docs", "title": "t"]],
            ["op": "act", "kind": "decide", "payload": ["id": "zz9999", "choice": "a"]],
            ["op": "act", "kind": "decide", "payload": ["id": "q7Hk2m", "choice": "b"]],
        ]
        for act in acts {
            let reply = await fromPage(h, act)
            XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": "invalid"] as NSDictionary, "\(act)")
        }
        XCTAssertTrue(seen.confirms.isEmpty)
        XCTAssertTrue(seen.sends.isEmpty)
    }

    func testConfirmedActIsSentOnceAndResultsMap() async {
        let body: [String: Any] = ["op": "act", "kind": "order", "payload": ["agentId": agent, "session": "docs", "text": " make test "]]
        let expected = OfficeAction.order(agentID: agent, session: "docs", text: "make test")
        let cases: [(Error?, [String: Any])] = [
            (nil, ["ok": true]),
            (LAError(.userCancel), ["ok": false, "error": "cancelled"]),
            (RemoteClientError.server(status: 404, code: "not_found"), ["ok": false, "error": "not_found"]),
            (RemoteClientError.server(status: 429, code: "rate_limited"), ["ok": false, "error": "rate_limited"]),
            (RemoteTransportError.unreachable, ["ok": false, "error": "offline"]),
        ]
        for (error, reply) in cases {
            var seen = Calls()
            let h = handler(office: .success(fetchedOffice), sendError: error) { seen = $0 }
            _ = await fromPage(h, ["op": "getOffice"])
            let got = await fromPage(h, body)
            XCTAssertEqual(got as NSDictionary, reply as NSDictionary, "\(String(describing: error))")
            XCTAssertEqual(seen.confirms, [expected])
            XCTAssertEqual(seen.sends, [expected])
        }
    }
}

/// (b) Navigation policy: only floaterm-office://walk/... in the main frame.
final class OfficeNavigationPolicyTests: XCTestCase {
    func testOnlyThePageSchemeLoadsInTheMainFrame() {
        let bundleWalk = "/private/var/containers/Bundle/Application/X/FloatermRemote.app/walk"
        let cases: [(String, URL?, Bool, OfficeNavigationDecision)] = [
            ("index", OfficeScheme.indexURL, true, .allow),
            ("index with fragment", URL(string: "floaterm-office://walk/index.html#quests"), true, .allow),
            ("index with query", URL(string: "floaterm-office://walk/index.html?t=1"), true, .allow),
            ("vendor file", URL(string: "floaterm-office://walk/vendor/three.module.min.js"), true, .allow),
            ("index in a subframe", OfficeScheme.indexURL, false, .cancel),
            ("nil url", nil, true, .cancel),
            ("file index", URL(fileURLWithPath: bundleWalk + "/index.html"), true, .cancel),
            ("file root", URL(fileURLWithPath: "/etc/hosts"), true, .cancel),
            ("other host", URL(string: "floaterm-office://other/index.html"), true, .cancel),
            ("no host", URL(string: "floaterm-office:///index.html"), true, .cancel),
            ("port", URL(string: "floaterm-office://walk:8080/index.html"), true, .cancel),
            ("user info", URL(string: "floaterm-office://user@walk/index.html"), true, .cancel),
            ("https same host", URL(string: "https://walk/index.html"), true, .cancel),
            ("https", URL(string: "https://example.com/"), true, .cancel),
            ("http", URL(string: "http://100.64.0.1:8080/"), true, .cancel),
            ("javascript", URL(string: "javascript:alert(1)"), true, .cancel),
            ("data", URL(string: "data:text/html,hi"), true, .cancel),
            ("blob", URL(string: "blob:floaterm-office://walk/1234"), true, .cancel),
            ("about blank", URL(string: "about:blank"), true, .cancel),
            ("tel", URL(string: "tel:010"), true, .cancel),
            ("app scheme", URL(string: "floaterm://owner-request/1"), true, .cancel),
        ]
        for (name, url, isMainFrame, expected) in cases {
            XCTAssertEqual(OfficeNavigationPolicy.decide(url: url, isMainFrame: isMainFrame), expected, name)
        }
        XCTAssertTrue(OfficeScheme.isPageURL(OfficeScheme.indexURL))
        XCTAssertFalse(OfficeScheme.isPageURL(URL(string: "floaterm-office://walk:1/index.html")))
    }
}

/// The floaterm-office:// scheme handler's path resolution, against a temporary folder.
final class OfficeSchemeResolverTests: XCTestCase {
    var root: URL!
    var walk: URL!

    override func setUpWithError() throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("office-scheme-\(UUID().uuidString)", isDirectory: true)
        walk = root.appendingPathComponent("walk", isDirectory: true)
        try fm.createDirectory(at: walk.appendingPathComponent("vendor"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("walk-evil"), withIntermediateDirectories: true)
        for name in ["index.html", "app.js", "style.css", "og.png", "data.json", "icon.svg", "README.md", "vendor/three.module.min.js"] {
            try Data("x".utf8).write(to: walk.appendingPathComponent(name))
        }
        try Data("secret".utf8).write(to: root.appendingPathComponent("secret.js"))
        try Data("evil".utf8).write(to: root.appendingPathComponent("walk-evil/index.html"))
        // A symlink pointing out of the folder, and one pointing inside it.
        try fm.createSymbolicLink(at: walk.appendingPathComponent("link.js"), withDestinationURL: root.appendingPathComponent("secret.js"))
        try fm.createSymbolicLink(at: walk.appendingPathComponent("inner.js"), withDestinationURL: walk.appendingPathComponent("app.js"))
        try fm.createSymbolicLink(at: walk.appendingPathComponent("outdir"), withDestinationURL: root)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testFilesInsideAreServedWithTheirType() throws {
        let cases: [(String, String, String)] = [
            ("floaterm-office://walk/index.html", "index.html", "text/html"),
            ("floaterm-office://walk/app.js", "app.js", "text/javascript"),
            ("floaterm-office://walk/style.css", "style.css", "text/css"),
            ("floaterm-office://walk/og.png", "og.png", "image/png"),
            ("floaterm-office://walk/data.json", "data.json", "application/json"),
            ("floaterm-office://walk/icon.svg", "icon.svg", "image/svg+xml"),
            ("floaterm-office://walk/vendor/three.module.min.js", "vendor/three.module.min.js", "text/javascript"),
            ("floaterm-office://walk/index.html?t=123", "index.html", "text/html"),
            ("floaterm-office://walk/index.html#quests", "index.html", "text/html"),
            ("floaterm-office://walk/index.html?a=../secret.js#../x", "index.html", "text/html"),
            ("floaterm-office://walk/inner.js", "app.js", "text/javascript"),
        ]
        for (address, file, mime) in cases {
            let url = try XCTUnwrap(URL(string: address), address)
            guard case .file(let served, let type) = OfficeSchemeResolver.resolve(url, folder: walk) else {
                XCTFail("\(address): not served")
                continue
            }
            XCTAssertEqual(type, mime, address)
            XCTAssertEqual(served.resolvingSymlinksInPath().path, walk.appendingPathComponent(file).resolvingSymlinksInPath().path, address)
        }
    }

    func testEverythingElseIsNotFound() {
        let addresses = [
            // Traversal variants.
            "floaterm-office://walk/../secret.js",
            "floaterm-office://walk/vendor/../../secret.js",
            "floaterm-office://walk/%2E%2E/secret.js",
            "floaterm-office://walk/%2e%2e/secret.js",
            "floaterm-office://walk/.%2E/secret.js",
            "floaterm-office://walk/..%2Fsecret.js",
            "floaterm-office://walk/%2E%2E%2Fsecret.js",
            "floaterm-office://walk/../walk-evil/index.html",
            "floaterm-office://walk/./index.html/..",
            "floaterm-office://walk/index.html%00.js",
            // Symlinks out of the folder.
            "floaterm-office://walk/link.js",
            "floaterm-office://walk/outdir/secret.js",
            // Directories.
            "floaterm-office://walk/",
            "floaterm-office://walk",
            "floaterm-office://walk/vendor",
            "floaterm-office://walk/vendor/",
            // Missing files and unknown types.
            "floaterm-office://walk/missing.html",
            "floaterm-office://walk/README.md",
            // Wrong host, scheme, port or user info.
            "floaterm-office://other/index.html",
            "floaterm-office:///index.html",
            "floaterm-office://walk:8080/index.html",
            "floaterm-office://user@walk/index.html",
            "https://walk/index.html",
            "file://" + walk.path + "/index.html",
        ]
        for address in addresses {
            guard let url = URL(string: address) else { continue }
            XCTAssertEqual(OfficeSchemeResolver.resolve(url, folder: walk), .notFound, address)
        }
    }

    func testMimeTypes() {
        let cases: [(String, String?)] = [
            ("html", "text/html"), ("js", "text/javascript"), ("css", "text/css"), ("png", "image/png"),
            ("json", "application/json"), ("svg", "image/svg+xml"), ("HTML", "text/html"),
            ("md", nil), ("", nil), ("exe", nil), ("plist", nil),
        ]
        for (ext, mime) in cases {
            XCTAssertEqual(OfficeSchemeResolver.mimeType(forPathExtension: ext), mime, ext)
        }
    }
}

/// WKWebView setup, the injected script and the bundled page.
@MainActor
final class OfficeWebViewTests: XCTestCase {
    func testConfigurationIsLockedDown() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("walk", isDirectory: true)
        let config = OfficeWebViewFactory.configuration(replyHandler: nil, folder: folder)
        let schemeHandler = try XCTUnwrap(config.urlSchemeHandler(forURLScheme: OfficeScheme.scheme) as? OfficeSchemeHandler)
        XCTAssertEqual(schemeHandler.folder, folder)
        XCTAssertEqual(OfficeScheme.scheme, "floaterm-office")
        XCTAssertEqual(OfficeScheme.indexURL.absoluteString, "floaterm-office://walk/index.html")
        XCTAssertFalse(config.websiteDataStore.isPersistent)
        XCTAssertFalse(config.preferences.javaScriptCanOpenWindowsAutomatically)
        let scripts = config.userContentController.userScripts
        XCTAssertEqual(scripts.count, 1)
        let script = try XCTUnwrap(scripts.first)
        XCTAssertEqual(script.injectionTime, .atDocumentStart)
        XCTAssertTrue(script.isForMainFrameOnly)
        XCTAssertEqual(script.source, OfficeBridge.userScriptSource)
        let webView = OfficeWebViewFactory.webView(configuration: config)
        XCTAssertFalse(webView.allowsLinkPreview)
    }

    /// The office page must not pinch-zoom; scrolling and bounce stay as they were.
    func testOfficeWebViewDoesNotPinchZoom() async throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("walk", isDirectory: true)
        let config = OfficeWebViewFactory.configuration(replyHandler: nil, folder: folder)
        let plain = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let webView = OfficeWebViewFactory.webView(configuration: config)
        let scroll = webView.scrollView
        XCTAssertEqual(scroll.isScrollEnabled, plain.scrollView.isScrollEnabled)
        XCTAssertEqual(scroll.bounces, plain.scrollView.bounces)

        // A page whose viewport allows zooming: WebKit raises the zoom limits after load, so check after it.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(webView)
        webView.frame = window.bounds
        window.isHidden = false
        defer { window.isHidden = true }
        let loaded = expectation(description: "page loaded")
        let waiter = LoadWaiter { loaded.fulfill() }
        webView.navigationDelegate = waiter
        webView.loadHTMLString("<html><head><meta name=\"viewport\" content=\"width=device-width\"></head>"
                               + "<body style=\"height:3000px\">zoomable</body></html>", baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(scroll.minimumZoomScale, 1)
        XCTAssertEqual(scroll.maximumZoomScale, 1)
        XCTAssertFalse(scroll.pinchGestureRecognizer?.isEnabled ?? false, "pinch recognizer is off")
        XCTAssertNil(scroll.delegate?.viewForZooming?(in: scroll), "nothing to zoom even if a pinch gets through")
        scroll.setZoomScale(3, animated: false)
        XCTAssertEqual(scroll.zoomScale, 1, accuracy: 0.001, "zoom stays at 1")
        XCTAssertEqual(scroll.isScrollEnabled, plain.scrollView.isScrollEnabled)
        XCTAssertEqual(scroll.bounces, plain.scrollView.bounces)
    }

    private final class LoadWaiter: NSObject, WKNavigationDelegate {
        let done: () -> Void
        init(done: @escaping () -> Void) { self.done = done }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done() }
    }

    func testInjectedScriptDefinesTheHostAndCarriesNoSecrets() {
        let source = OfficeBridge.userScriptSource
        XCTAssertTrue(source.contains("__floatHost"))
        XCTAssertTrue(source.contains("version: 1") || source.contains("version:1"))
        XCTAssertTrue(source.contains("getOffice"))
        XCTAssertTrue(source.contains("messageHandlers.\(OfficeBridge.handlerName)"))
        XCTAssertFalse(source.contains("x-ft-"), "no protocol headers or keys in the page")
        XCTAssertFalse(source.lowercased().contains("token"))
    }

    func testBundledPageRendersSnapshotAndReportsUncaughtJavaScriptError() async throws {
        let folder = try XCTUnwrap(OfficePage.folderURL(in: Bundle(for: OfficeBridgeHandler.self)))
        let ready = expectation(description: "bundled office rendered")
        let failed = expectation(description: "JavaScript error reported")
        let bridge = OfficeBridgeHandler(fetchOffice: { fetchedOffice }, confirm: { _ in false }, sendActHeld: { _ in false },
                                         pageState: { state in
            if state == .ready { ready.fulfill() }
            if state == .failed(.pageFailed) { failed.fulfill() }
        })
        let config = OfficeWebViewFactory.configuration(replyHandler: OfficeScriptHandler(bridge: bridge), folder: folder)
        let webView = OfficeWebViewFactory.webView(configuration: config)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(webView)
        webView.frame = window.bounds
        window.isHidden = false
        defer { window.isHidden = true }
        webView.load(URLRequest(url: OfficeScheme.indexURL))
        await fulfillment(of: [ready], timeout: 18)
        let rendered = try await webView.evaluateJavaScript("document.querySelector('#fresh').textContent")
        XCTAssertTrue((rendered as? String ?? "").contains("데이터"))
        _ = try await webView.evaluateJavaScript("window.dispatchEvent(new ErrorEvent('error'))")
        await fulfillment(of: [failed], timeout: 3)
    }

    func testPageIsBundledAsAFolder() throws {
        let bundle = Bundle(for: OfficeBridgeHandler.self)
        let folder = try XCTUnwrap(OfficePage.folderURL(in: bundle))
        XCTAssertEqual(folder.lastPathComponent, "walk")
        for file in ["index.html", "app.js", "render3d.js", "vendor/three.module.min.js"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(file).path), file)
        }
        // The page's own URL resolves to the bundled index.
        guard case .file(let served, let type) = OfficeSchemeResolver.resolve(OfficeScheme.indexURL, folder: folder) else {
            return XCTFail("index.html not served from the bundle")
        }
        XCTAssertEqual(type, "text/html")
        XCTAssertEqual(served.resolvingSymlinksInPath().path, folder.appendingPathComponent("index.html").resolvingSymlinksInPath().path)
    }
}

/// The two calls over the paired, signed channel.
final class OfficeClientTests: XCTestCase {
    let sign = P256.Signing.PrivateKey()
    let bio = P256.Signing.PrivateKey()
    let session = RemoteClient.Session(id: "00112233445566778899aabbccddeeff",
                                       keys: RemoteProtocol.SessionKeys(c2m: SymmetricKey(size: .bits256), m2c: SymmetricKey(size: .bits256),
                                                                        confirm: Data()))

    struct CancellingSigner: RemoteSigner {
        let publicKey = P256.Signing.PrivateKey().publicKey.x963Representation
        func sign(_ message: Data) throws -> Data { throw LAError(.userCancel) }
    }

    func client(status: Int = 200, answer: String, bioSigner: RemoteSigner? = nil,
                sent: @escaping (RemoteCommandTests.SentRequest) -> Void) -> RemoteClient {
        let keys = RemoteKeyStore.Keys(sign: SoftwareSigner(key: sign), bio: bioSigner ?? SoftwareSigner(key: bio), kx: Curve25519.KeyAgreement.PrivateKey())
        let mac = PairedMac(host: "mac.example-tailnet.ts.net", port: 47822, name: "Work Mac", device: keys.device, macKx: "",
                            expiresAt: "2027-03-01T00:00:00Z")
        let client = RemoteClient(mac: mac, keys: keys)
        client.session = session
        let m2c = session.keys.m2c, id = session.id
        client.transport = { _, _, bytes in
            let request = try XCTUnwrap(RemoteCommandTests.parse(bytes))
            sent(request)
            let seq = try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))
            let sealed = try XCTUnwrap(RemoteProtocol.seal(Data(answer.utf8), key: m2c, direction: .m2c, channel: .http, session: id, seq: seq))
            return RemoteHTTPResponse(status: status, headers: ["content-type": "application/octet-stream", "x-ft-seq": String(seq)], body: sealed)
        }
        return client
    }

    func testOfficeRelayHasTimeToReturnTheMacsError() {
        let request = Data("POST /v1/office/act HTTP/1.1\r\n".utf8)
        XCTAssertGreaterThan(RemoteHTTP.responseTimeout(for: request), 20)
    }

    func testOfficeReadUsesTheEverydayKeyAndPassesTheObject() async throws {
        var captured: RemoteCommandTests.SentRequest?
        let client = client(answer: #"{"agents":[{"id":"mac-0123abcd"}],"v":1}"#) { captured = $0 }
        let office = try await client.office()
        XCTAssertEqual(office as NSDictionary, ["agents": [["id": "mac-0123abcd"]], "v": 1] as NSDictionary)
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.line, "GET /v1/office HTTP/1.1")
        XCTAssertEqual(request.headers["x-ft-key"], "n")
        XCTAssertTrue(request.body.isEmpty)
    }

    static let decideAct = OfficeSignedAct(action: .decide(id: "abcdefgh", choice: "a"), label: "승인", generatedAt: fetchedGeneratedAt)

    // The sealed body carries generatedAt.
    func testActIsBioSignedAndSealed() async throws {
        var captured: RemoteCommandTests.SentRequest?
        let client = client(answer: #"{"ok":true}"#) { captured = $0 }
        let act = OfficeSignedAct(action: .todo(agentID: agent, session: "docs", title: "할 일"), label: nil,
                                  generatedAt: fetchedGeneratedAt)
        try await client.officeAct(act)
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.line, "POST /v1/office/act HTTP/1.1")
        XCTAssertEqual(request.headers["x-ft-key"], "b")
        let signing = RemoteProtocol.requestSigningBytes(device: client.keys.device, session: session.id, method: "POST",
                                                         target: "/v1/office/act", body: request.body,
                                                         ts: try XCTUnwrap(request.headers["x-ft-ts"]), nonce: try XCTUnwrap(request.headers["x-ft-nonce"]),
                                                         seq: try XCTUnwrap(request.headers["x-ft-seq"]), key: "b")
        let sig = try P256.Signing.ECDSASignature(derRepresentation: XCTUnwrap(Data(base64Encoded: XCTUnwrap(request.headers["x-ft-sig"]))))
        XCTAssertTrue(bio.publicKey.isValidSignature(sig, for: signing))
        XCTAssertNil(try? JSONSerialization.jsonObject(with: request.body), "sealed, never plain JSON")
        let plain = try XCTUnwrap(RemoteProtocol.open(request.body, key: session.keys.c2m, direction: .c2m, channel: .http, session: session.id,
                                                      seq: try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))))
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: plain) as? [String: Any])
        XCTAssertEqual(body as NSDictionary, ["kind": "todo", "payload": ["agentId": agent, "session": "docs", "title": "할 일"],
                                              "generatedAt": fetchedGeneratedAt, "clientId": try XCTUnwrap(act.clientId)] as NSDictionary)
    }

    // Decide's sealed body carries the sheet's label in its payload.
    func testDecideActSealsTheLabel() async throws {
        var captured: RemoteCommandTests.SentRequest?
        let client = client(answer: #"{"ok":true}"#) { captured = $0 }
        try await client.officeAct(Self.decideAct)
        let request = try XCTUnwrap(captured)
        let plain = try XCTUnwrap(RemoteProtocol.open(request.body, key: session.keys.c2m, direction: .c2m, channel: .http, session: session.id,
                                                      seq: try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))))
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: plain) as? [String: Any])
        XCTAssertEqual(body as NSDictionary, ["kind": "decide", "payload": ["id": "abcdefgh", "choice": "a", "label": "승인"],
                                              "generatedAt": fetchedGeneratedAt] as NSDictionary)
    }

    // errorCode also reads `"error":"<code>"` as a plain string (the office act's shape); the
    // usual `{"error":{"code":…}}` path is unchanged.
    func testErrorCodeReadsBothShapes() {
        XCTAssertEqual(RemoteClient.errorCode(["error": ["code": "not_found"]]), "not_found")
        XCTAssertEqual(RemoteClient.errorCode(["ok": false, "error": "stale"]), "stale")
        XCTAssertEqual(RemoteClient.errorCode(["error": "denied"]), "denied")
        XCTAssertEqual(RemoteClient.errorCode([:]), "unknown")
        XCTAssertEqual(RemoteClient.errorCode(["error": 7]), "unknown")
    }

    // The plain-string `stale` answer, end to end through openResponse, gives staleNotice.
    func testPlainStringStaleAnswerMapsToStaleNotice() throws {
        let seq: UInt64 = 7
        let sealed = try XCTUnwrap(RemoteProtocol.seal(Data(#"{"ok":false,"error":"stale"}"#.utf8), key: session.keys.m2c,
                                                       direction: .m2c, channel: .http, session: session.id, seq: seq))
        let response = RemoteHTTPResponse(status: 409, headers: ["content-type": "application/octet-stream", "x-ft-seq": String(seq)],
                                          body: sealed)
        XCTAssertThrowsError(try RemoteClient.openResponse(response, session: session, seq: seq)) { error in
            XCTAssertEqual(error as? RemoteClientError, .server(status: 409, code: "stale"))
            XCTAssertEqual(OfficeBridge.ownerNotice(error), OfficeBridge.staleNotice)
            XCTAssertEqual(OfficeBridge.actError(error), .invalid)
        }
    }

    // The Mac's real stale answer (409, `"error":"stale"`) yields the owner notice; the pane
    // gate's 409 `denied` does not.
    func testRealStaleAnswerGivesTheOwnerNoticeButDeniedDoesNot() async {
        let answers: [(String, String?)] = [
            (#"{"ok":false,"error":"stale"}"#, "사무실을 새로고침한 뒤 다시 해줘."),
            (#"{"ok":false,"error":"denied"}"#, nil),
        ]
        for (answer, notice) in answers {
            let client = client(status: 409, answer: answer) { _ in }
            do {
                try await client.officeAct(Self.decideAct)
                XCTFail("expected a refusal for \(answer)")
            } catch {
                XCTAssertEqual(OfficeBridge.ownerNotice(error), notice, answer)
            }
        }
    }

    func testFaceIDCancelSendsNothingAndMapsToCancelled() async {
        var sent = 0
        let client = client(answer: "{}", bioSigner: CancellingSigner()) { _ in sent += 1 }
        do {
            try await client.officeAct(Self.decideAct)
            XCTFail("expected Face ID cancel")
        } catch {
            XCTAssertEqual(OfficeBridge.actError(error), .cancelled)
        }
        XCTAssertEqual(sent, 0)
    }

    func testMacRefusalsMapToCodes() async {
        let cases: [(Int, String, OfficeBridgeError)] = [
            (404, #"{"error":{"code":"not_found"}}"#, .notFound),
            (429, #"{"error":{"code":"rate_limited"}}"#, .rateLimited),
            (400, #"{"error":{"code":"invalid"}}"#, .invalid),
            (403, #"{"error":{"code":"denied"}}"#, .denied),
            // The Mac's stale answer, in the exact shape officeActAnswer sends
            // (`{"ok":false,"error":"stale"}`, error as a plain string), is invalid for the page, not denied/failed.
            (409, #"{"ok":false,"error":"stale"}"#, .invalid),
        ]
        for (status, answer, expected) in cases {
            let client = client(status: status, answer: answer) { _ in }
            do {
                try await client.officeAct(Self.decideAct)
                XCTFail("expected \(expected)")
            } catch {
                XCTAssertEqual(OfficeBridge.actError(error), expected, "\(status)")
            }
        }
    }
}

/// The office verifies the connection before sending and preserves completed write replies.
@MainActor
final class OfficeAppModelTests: XCTestCase {
    let session = RemoteClient.Session(id: "00112233445566778899aabbccddeeff",
                                       keys: RemoteProtocol.SessionKeys(c2m: SymmetricKey(size: .bits256), m2c: SymmetricKey(size: .bits256),
                                                                        confirm: Data()))

    /// Runs on the main actor in the middle of a request (before the Mac's answer comes back).
    final class Hook {
        var sent = 0
        var during: (@MainActor () -> Void)?
    }

    func client(answer: String, hook: Hook) -> RemoteClient {
        let keys = RemoteKeyStore.Keys(sign: SoftwareSigner(key: P256.Signing.PrivateKey()), bio: SoftwareSigner(key: P256.Signing.PrivateKey()),
                                       kx: Curve25519.KeyAgreement.PrivateKey())
        let mac = PairedMac(host: "mac.example-tailnet.ts.net", port: 47822, name: "Work Mac", device: keys.device, macKx: "",
                            expiresAt: "2027-03-01T00:00:00Z")
        let client = RemoteClient(mac: mac, keys: keys)
        client.session = session
        let m2c = session.keys.m2c, id = session.id
        client.transport = { _, _, bytes in
            let request = try XCTUnwrap(RemoteCommandTests.parse(bytes))
            await MainActor.run {
                hook.sent += 1
                hook.during?()
            }
            let seq = try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))
            let sealed = try XCTUnwrap(RemoteProtocol.seal(Data(answer.utf8), key: m2c, direction: .m2c, channel: .http, session: id, seq: seq))
            return RemoteHTTPResponse(status: 200, headers: ["content-type": "application/octet-stream", "x-ft-seq": String(seq)], body: sealed)
        }
        return client
    }

    /// A real (not fake-data) model, connected, with `client`.
    func model(_ client: RemoteClient, locked: Bool) -> AppModel {
        let model = AppModel(arguments: UserDefaults(suiteName: "office-model-\(UUID().uuidString)")!, client: client)
        model.link = .connected
        model.locked = locked
        return model
    }

    let action = OfficeSignedAct(action: .todo(agentID: agent, session: "docs", title: "할 일"), label: nil, generatedAt: fetchedGeneratedAt)

    func testUnlockedOfficeCallsReachTheClient() async throws {
        let hook = Hook()
        let fetcher = model(client(answer: #"{"v":1}"#, hook: hook), locked: false)
        let office = try await fetcher.officeFetch()
        XCTAssertEqual(office as NSDictionary, ["v": 1] as NSDictionary)
        let sender = model(client(answer: #"{"ok":true}"#, hook: hook), locked: false)
        try await sender.officeSend(action)
        XCTAssertEqual(hook.sent, 2)
    }

    func testLockedOfficeFetchAndSendNeverReachTheClient() async {
        let hook = Hook()
        let fetcher = model(client(answer: #"{"v":1}"#, hook: hook), locked: true)
        do {
            _ = try await fetcher.officeFetch()
            XCTFail("locked: no office read")
        } catch {
            XCTAssertEqual(OfficeBridge.officeError(error), .offline)
        }
        let sender = model(client(answer: #"{"ok":true}"#, hook: hook), locked: true)
        do {
            try await sender.officeSend(action)
            XCTFail("locked: no act")
        } catch {
            XCTAssertEqual(OfficeBridge.actError(error), .offline)
        }
        XCTAssertEqual(hook.sent, 0, "nothing signed or sent while locked")
    }

    func testLockDuringReadDropsTheSnapshot() async {
        let hook = Hook()
        let fetcher = model(client(answer: #"{"v":1}"#, hook: hook), locked: false)
        hook.during = { fetcher.locked = true }
        do {
            _ = try await fetcher.officeFetch()
            XCTFail("the office read that finished after locking must not reach the page")
        } catch {
            XCTAssertEqual(error as? OfficePageFailure, .locked)
        }
        XCTAssertEqual(hook.sent, 1)
    }

    func testActReplySurvivesLockOrDisconnectDuringTransport() async throws {
        for lock in [true, false] {
            let hook = Hook()
            let sender = model(client(answer: #"{"ok":true,"held":true}"#, hook: hook), locked: false)
            hook.during = {
                if lock { sender.locked = true } else { sender.disconnect() }
            }
            let held = try await sender.officeSend(action)
            XCTAssertTrue(held)
            XCTAssertEqual(hook.sent, 1)
        }
    }

    func testCancellationAtFinalSendCheckDoesNotReachTransport() async {
        let hook = Hook()
        var checks = 0
        let sender = model(client(answer: #"{"ok":true}"#, hook: hook), locked: false)
        do {
            _ = try await sender.officeSend(action, isCancelled: {
                checks += 1
                return checks >= 3
            })
            XCTFail("the office closed during preparation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(hook.sent, 0)
    }

    func testLockedAndDisconnectedViewsReportDifferentFailures() async throws {
        let hook = Hook()
        let sender = model(client(answer: "{}", hook: hook), locked: true)
        let coordinator = OfficeCoordinator()
        coordinator.setVisible(true, model: sender)
        let bridge = try XCTUnwrap(coordinator.bridge)
        _ = await bridge.handle(["op": "getOffice"], isMainFrame: true, frameURL: OfficeScheme.indexURL)
        XCTAssertEqual(coordinator.state, .failed(.locked))
        sender.locked = false
        sender.link = .connecting
        _ = await bridge.handle(["op": "getOffice"], isMainFrame: true, frameURL: OfficeScheme.indexURL)
        XCTAssertEqual(coordinator.state, .failed(.offline))
        XCTAssertEqual(hook.sent, 0)
    }

    func testTabSwitchDuringLoadDiscardsLateReplyAndReopens() async throws {
        let hook = Hook()
        let sender = model(client(answer: "{}", hook: hook), locked: false)
        let coordinator = OfficeCoordinator()
        coordinator.setVisible(true, model: sender)
        let first = try XCTUnwrap(coordinator.bridge)
        let firstID = coordinator.pageID
        hook.during = { coordinator.setVisible(false, model: sender) }
        _ = await first.handle(["op": "getOffice"], isMainFrame: true, frameURL: OfficeScheme.indexURL)
        XCTAssertTrue(first.isCancelled)
        XCTAssertNil(coordinator.bridge)
        coordinator.setVisible(true, model: sender)
        XCTAssertFalse(coordinator.bridge === first)
        coordinator.pageChanged(.failed(.pageFailed), id: firstID)
        XCTAssertEqual(coordinator.state, .loading)
        coordinator.close()
    }

    func testTabSwitchDismissesConfirmAndNewOpeningCanSend() async throws {
        let hook = Hook()
        let snapshot: [String: Any] = ["schema": 1, "generatedAt": ISO8601DateFormatter().string(from: Date()),
                                       "offices": [["id": "mini", "agents": [["id": agent, "name": "builder"]]]]]
        let json = try JSONSerialization.data(withJSONObject: snapshot)
        let sender = model(client(answer: String(decoding: json, as: UTF8.self), hook: hook), locked: false)
        let coordinator = OfficeCoordinator()
        let request: [String: Any] = ["op": "act", "kind": "order", "payload": ["agentId": agent, "session": "builder", "text": "go"]]

        for shouldSend in [false, true] {
            coordinator.setVisible(true, model: sender)
            let bridge = try XCTUnwrap(coordinator.bridge)
            for op in ["getOffice", "pageRendered"] {
                _ = await bridge.handle(["op": op], isMainFrame: true, frameURL: OfficeScheme.indexURL)
            }
            let confirmShown = expectation(description: "confirm sheet")
            let observation = coordinator.$pending.sink { if $0 != nil { confirmShown.fulfill() } }
            defer { observation.cancel() }
            let task = Task {
                let reply = await bridge.handle(request, isMainFrame: true, frameURL: OfficeScheme.indexURL)
                return reply["ok"] as? Bool
            }
            await fulfillment(of: [confirmShown], timeout: 2)
            if shouldSend {
                coordinator.resolve(true)
            } else {
                coordinator.setVisible(false, model: sender)
            }
            let result = await task.value
            XCTAssertNil(coordinator.pending)
            XCTAssertEqual(result, shouldSend)
        }
        XCTAssertEqual(hook.sent, 3, "two reads and one write")
        coordinator.close()
    }
}

// MARK: - withdraw / note / blocked_note (RED: the three new kinds, walk/BRIDGE.md)

/// A 막힘 entry's id: an uppercase UUID (the Mac's todo id).
private let blockedID = "3F2504E0-4F89-11D3-9A0C-0305E82C3301"

/// `fetchedOffice` plus `blocked[]` as the collector writes it.
private let officeWithBlocked: [String: Any] = {
    var office = fetchedOffice
    office["blocked"] = [["id": blockedID, "title": "배포 키가 없어", "who": "release"] as [String: Any],
                         ["id": "0A1B2C3D-0000-1111-2222-333344445555", "title": "다른 막힘"] as [String: Any]] as [[String: Any]]
    return office
}()

/// Parse of the three new kinds: exact keys, id shapes and the same text rules as order.
final class OfficeNewKindsParseTests: XCTestCase {
    func testNewKindsParseTrimmed() {
        let cases: [(String, [String: Any], OfficeAction)] = [
            ("withdraw", ["id": "q7Hk2m"], .withdraw(id: "q7Hk2m")),
            ("withdraw", ["id": "a1B2-c3D"], .withdraw(id: "a1B2-c3D")),
            ("note", ["id": "q7Hk2m", "text": "  내일 하자  "], .note(id: "q7Hk2m", text: "내일 하자")),
            ("note", ["id": "z", "text": String(repeating: "가", count: 500)], .note(id: "z", text: String(repeating: "가", count: 500))),
            ("note", ["id": "q7Hk2m", "text": " " + String(repeating: "x", count: 500) + " "],
             .note(id: "q7Hk2m", text: String(repeating: "x", count: 500))),
            ("blocked_note", ["id": blockedID, "text": " 키 넣어 둘게 "], .blockedNote(id: blockedID, text: "키 넣어 둘게")),
            ("blocked_note", ["id": blockedID, "text": String(repeating: "t", count: 500)],
             .blockedNote(id: blockedID, text: String(repeating: "t", count: 500))),
        ]
        for (kind, payload, expected) in cases {
            XCTAssertEqual(try? OfficeBridge.parseAction(kind: kind, payload: payload).get(), expected, "\(kind) \(payload)")
        }
        XCTAssertEqual(try? OfficeBridge.parseMessage(["op": "act", "kind": "withdraw", "payload": ["id": "q7Hk2m"]]).get(),
                       .act(.withdraw(id: "q7Hk2m")))
    }

    func testNewKindsEverythingElseIsInvalid() {
        let note: [String: Any] = ["id": "q7Hk2m", "text": "ok"]
        let blocked: [String: Any] = ["id": blockedID, "text": "ok"]
        func with(_ base: [String: Any], _ key: String, _ value: Any?) -> [String: Any] {
            var copy = base
            copy[key] = value
            return copy
        }
        // The same text rules as order: one trimmed line, 1–500, no control/format characters.
        let badTexts: [(String, Any?)] = [
            ("missing", nil), ("empty", ""), ("blank", "   "), ("too long", String(repeating: "a", count: 501)),
            ("too long after trim", " " + String(repeating: "a", count: 501) + " "),
            ("newline", "two\nlines"), ("CR", "a\rb"), ("tab", "a\tb"), ("escape", "esc\u{1B}[0m"), ("DEL", "a\u{7F}b"),
            ("NUL", "a\u{0}b"), ("C1", "a\u{85}b"), ("line separator", "a\u{2028}b"), ("paragraph separator", "a\u{2029}b"),
            ("bidi", "a\u{202E}b"), ("number", 42), ("bool", true), ("object", ["x": "y"]),
        ]
        var cases: [(String, Any?, Any?)] = [
            ("withdraw wrong case", "Withdraw", ["id": "q7Hk2m"]),
            ("blocked-note dash", "blocked-note", blocked),
            ("blockedNote camel", "blockedNote", blocked),
            ("withdraw no id", "withdraw", [String: Any]()),
            ("withdraw extra text", "withdraw", ["id": "q7Hk2m", "text": "x"]),
            ("withdraw extra choice", "withdraw", ["id": "q7Hk2m", "choice": "a"]),
            ("withdraw id number", "withdraw", ["id": 7]),
            ("withdraw id empty", "withdraw", ["id": ""]),
            ("withdraw id padded", "withdraw", ["id": " q7Hk2m"]),
            ("withdraw id long", "withdraw", ["id": "abcdefghi"]),
            ("withdraw id leading dash", "withdraw", ["id": "-h"]),
            ("withdraw id bad char", "withdraw", ["id": "abc_def"]),
            ("withdraw id non-ascii", "withdraw", ["id": "abc가"]),
            ("withdraw payload not an object", "withdraw", "q7Hk2m"),
            ("note no id", "note", ["text": "ok"]),
            ("note id long", "note", with(note, "id", "abcdefghi")),
            ("note id leading dash", "note", with(note, "id", "--help")),
            ("note id padded", "note", with(note, "id", "q7Hk2m ")),
            ("note id is a blocked UUID", "note", with(note, "id", blockedID)),
            ("note extra key", "note", with(note, "choice", "a")),
            ("note with title instead of text", "note", ["id": "q7Hk2m", "title": "ok"]),
            ("blocked_note no id", "blocked_note", ["text": "ok"]),
            ("blocked_note id lowercase", "blocked_note", with(blocked, "id", blockedID.lowercased())),
            ("blocked_note id mixed case", "blocked_note", with(blocked, "id", "3f2504E0-4F89-11D3-9A0C-0305E82C3301")),
            ("blocked_note id no dashes", "blocked_note", with(blocked, "id", blockedID.replacingOccurrences(of: "-", with: ""))),
            ("blocked_note id prefixed", "blocked_note", with(blocked, "id", "todo-" + blockedID)),
            ("blocked_note id longer", "blocked_note", with(blocked, "id", blockedID + "0")),
            ("blocked_note id shorter", "blocked_note", with(blocked, "id", String(blockedID.dropLast()))),
            ("blocked_note id braces", "blocked_note", with(blocked, "id", "{" + blockedID + "}")),
            ("blocked_note id padded", "blocked_note", with(blocked, "id", " " + blockedID)),
            ("blocked_note id non-hex", "blocked_note", with(blocked, "id", "3G2504E0-4F89-11D3-9A0C-0305E82C3301")),
            ("blocked_note id dashes moved", "blocked_note", with(blocked, "id", "3F2504E04-F89-11D3-9A0C-0305E82C3301")),
            ("blocked_note id fullwidth digit", "blocked_note", with(blocked, "id", "３F2504E0-4F89-11D3-9A0C-0305E82C3301")),
            ("blocked_note id decision id", "blocked_note", with(blocked, "id", "q7Hk2m")),
            ("blocked_note id number", "blocked_note", with(blocked, "id", 7)),
            ("blocked_note extra key", "blocked_note", with(blocked, "session", "release")),
        ]
        for (label, value) in badTexts {
            cases.append(("note text \(label)", "note", with(note, "text", value)))
            cases.append(("blocked_note text \(label)", "blocked_note", with(blocked, "text", value)))
        }
        for (name, kind, payload) in cases {
            switch OfficeBridge.parseAction(kind: kind, payload: payload) {
            case .success(let action): XCTFail("\(name): accepted \(action)")
            case .failure(let error): XCTAssertEqual(error, .invalid, name)
            }
        }
        // Baselines: the same shapes with good values parse (so the refusals above are about the bad value).
        XCTAssertNotNil(try? OfficeBridge.parseAction(kind: "note", payload: note).get(), "note baseline")
        XCTAssertNotNil(try? OfficeBridge.parseAction(kind: "blocked_note", payload: blocked).get(), "blocked_note baseline")
        XCTAssertNotNil(try? OfficeBridge.parseAction(kind: "withdraw", payload: ["id": "q7Hk2m"]).get(), "withdraw baseline")
    }

    func testNewKindsNamesHeadlinesAndPayloadKeepThePageFieldNames() {
        XCTAssertEqual(OfficeAction.withdraw(id: "q7Hk2m").kind, "withdraw")
        XCTAssertEqual(OfficeAction.note(id: "q7Hk2m", text: "t").kind, "note")
        XCTAssertEqual(OfficeAction.blockedNote(id: blockedID, text: "t").kind, "blocked_note")
        XCTAssertEqual(OfficeAction.withdraw(id: "q7Hk2m").confirmTitle, "이 결정 요청을 취소할까?")
        XCTAssertEqual(OfficeAction.note(id: "q7Hk2m", text: "t").confirmTitle, "이 의견을 보낼까?")
        XCTAssertEqual(OfficeAction.blockedNote(id: blockedID, text: "t").confirmTitle, "막힌 일에 의견 보낼까?")
        XCTAssertEqual(OfficeAction.withdraw(id: "q7Hk2m").payload, ["id": "q7Hk2m"])
        XCTAssertEqual(OfficeAction.note(id: "q7Hk2m", text: "내일 하자").payload, ["id": "q7Hk2m", "text": "내일 하자"])
        XCTAssertEqual(OfficeAction.blockedNote(id: blockedID, text: "키 넣어 둘게").payload, ["id": blockedID, "text": "키 넣어 둘게"])
    }
}

/// The sheet for the new kinds is built from the app's own fetched office (quests[] / blocked[]).
final class OfficeNewKindsConfirmModelTests: XCTestCase {
    func testSheetsShowTheFetchedTitleAndTheText() throws {
        let withdraw = try XCTUnwrap(OfficeConfirmModel.make(act: .withdraw(id: "q7Hk2m"), office: officeWithBlocked))
        XCTAssertEqual(withdraw.headline, "이 결정 요청을 취소할까?")
        XCTAssertEqual(withdraw.preview, "오늘 배포할까?")
        XCTAssertNil(withdraw.target)
        XCTAssertEqual(withdraw.generatedAt, fetchedGeneratedAt)

        let note = try XCTUnwrap(OfficeConfirmModel.make(act: .note(id: "q7Hk2m", text: "내일 하자"), office: officeWithBlocked))
        XCTAssertEqual(note.headline, "이 의견을 보낼까?")
        XCTAssertEqual(note.preview, "오늘 배포할까?\n의견: 내일 하자")
        XCTAssertNil(note.target)
        XCTAssertEqual(note.generatedAt, fetchedGeneratedAt)

        let blocked = try XCTUnwrap(OfficeConfirmModel.make(act: .blockedNote(id: blockedID, text: "키 넣어 둘게"), office: officeWithBlocked))
        XCTAssertEqual(blocked.headline, "막힌 일에 의견 보낼까?")
        XCTAssertEqual(blocked.preview, "배포 키가 없어\n의견: 키 넣어 둘게")
        XCTAssertNil(blocked.target)
        XCTAssertEqual(blocked.generatedAt, fetchedGeneratedAt)
    }

    /// A long note is shown whole on the sheet.
    func testLongNoteAppearsWholeInThePreview() throws {
        let long = String(repeating: "x", count: 480) + " tail-marker"
        let note = try XCTUnwrap(OfficeConfirmModel.make(act: .note(id: "q7Hk2m", text: long), office: officeWithBlocked))
        XCTAssertEqual(note.preview, "오늘 배포할까?\n의견: " + long)
    }

    /// The signed act carries no label for the new kinds, and the request keeps the page's field names.
    func testSignedActAndRequestForNewKinds() throws {
        let cases: [(OfficeAction, String, [String: String])] = [
            (.withdraw(id: "q7Hk2m"), "withdraw", ["id": "q7Hk2m"]),
            (.note(id: "q7Hk2m", text: "내일 하자"), "note", ["id": "q7Hk2m", "text": "내일 하자"]),
            (.blockedNote(id: blockedID, text: "키 넣어 둘게"), "blocked_note", ["id": blockedID, "text": "키 넣어 둘게"]),
        ]
        for (action, kind, payload) in cases {
            let model = try XCTUnwrap(OfficeConfirmModel.make(act: action, office: officeWithBlocked), kind)
            let signed = OfficeSignedAct(model: model)
            XCTAssertEqual(signed, OfficeSignedAct(action: action, label: nil, generatedAt: fetchedGeneratedAt), kind)
            let request = OfficeBridge.actRequest(signed)
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.path, "/v1/office/act")
            XCTAssertTrue(request.write, "\(kind): bio key (Face ID)")
            let body = try XCTUnwrap(request.body)
            XCTAssertEqual(Set(body.keys), ["kind", "payload", "generatedAt"], kind)
            XCTAssertEqual(body["kind"] as? String, kind)
            XCTAssertEqual(body["payload"] as? [String: String], payload, kind)
            XCTAssertEqual(body["generatedAt"] as? String, fetchedGeneratedAt, kind)
        }
    }

    func testAnythingNotExactlyOnceInTheFetchedOfficeIsNil() {
        let withdraw = OfficeAction.withdraw(id: "q7Hk2m")
        let note = OfficeAction.note(id: "q7Hk2m", text: "t")
        let blocked = OfficeAction.blockedNote(id: blockedID, text: "t")
        // Baselines.
        XCTAssertNotNil(OfficeConfirmModel.make(act: withdraw, office: officeWithBlocked), "withdraw baseline")
        XCTAssertNotNil(OfficeConfirmModel.make(act: note, office: officeWithBlocked), "note baseline")
        XCTAssertNotNil(OfficeConfirmModel.make(act: blocked, office: officeWithBlocked), "blocked_note baseline")

        for act in [withdraw, note, blocked] {
            XCTAssertNil(OfficeConfirmModel.make(act: act, office: nil), "\(act): nothing fetched yet")
            XCTAssertNil(OfficeConfirmModel.make(act: act, office: [:]), "\(act): empty office")
            var noDate = officeWithBlocked
            noDate["generatedAt"] = nil
            XCTAssertNil(OfficeConfirmModel.make(act: act, office: noDate), "\(act): no generatedAt")
        }

        // Quest checks for withdraw / note.
        for (label, id) in [("unknown id", "zz9999"), ("prefix of a real id", "q7Hk"), ("other case", "Q7HK2M")] {
            XCTAssertNil(OfficeConfirmModel.make(act: .withdraw(id: id), office: officeWithBlocked), "withdraw \(label)")
            XCTAssertNil(OfficeConfirmModel.make(act: .note(id: id, text: "t"), office: officeWithBlocked), "note \(label)")
        }
        let quest: [String: Any] = ["id": "q7Hk2m", "title": "오늘 배포할까?", "options": [String](), "optionIds": [String]()]
        func quests(_ list: [[String: Any]]) -> [String: Any] { ["generatedAt": fetchedGeneratedAt, "quests": list] }
        // A quest without options can still be withdrawn or answered with a note.
        XCTAssertNotNil(OfficeConfirmModel.make(act: withdraw, office: quests([quest])), "withdraw: quest without options")
        XCTAssertNotNil(OfficeConfirmModel.make(act: note, office: quests([quest])), "note: quest without options")
        var badQuests: [(String, [String: Any])] = [("same id twice", quests([quest, quest]))]
        let badTitles: [(String, Any?)] = [("missing", nil), ("empty", ""), ("blank", "  "), ("control", "오늘\n배포"),
                                           ("bidi", "오늘\u{202E}배포"), ("not a string", 7), ("too long", String(repeating: "t", count: 201))]
        for (label, title) in badTitles {
            var entry = quest
            entry["title"] = title
            badQuests.append(("title \(label)", quests([entry])))
        }
        for (label, office) in badQuests {
            XCTAssertNil(OfficeConfirmModel.make(act: withdraw, office: office), "withdraw \(label)")
            XCTAssertNil(OfficeConfirmModel.make(act: note, office: office), "note \(label)")
        }
        // A blocked entry is not a quest.
        let blockedOnly: [String: Any] = ["generatedAt": fetchedGeneratedAt, "blocked": [["id": "q7Hk2m", "title": "x"]]]
        XCTAssertNil(OfficeConfirmModel.make(act: withdraw, office: blockedOnly), "withdraw: id only in blocked[]")
        XCTAssertNil(OfficeConfirmModel.make(act: note, office: blockedOnly), "note: id only in blocked[]")

        // blocked[] checks for blocked_note.
        XCTAssertNil(OfficeConfirmModel.make(act: blocked, office: fetchedOffice), "no blocked[]")
        XCTAssertNil(OfficeConfirmModel.make(act: .blockedNote(id: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", text: "t"), office: officeWithBlocked),
                     "unknown blocked id")
        let entry: [String: Any] = ["id": blockedID, "title": "배포 키가 없어"]
        func blockedOffice(_ list: Any) -> [String: Any] { ["generatedAt": fetchedGeneratedAt, "blocked": list] }
        XCTAssertNotNil(OfficeConfirmModel.make(act: blocked, office: blockedOffice([entry])), "blocked baseline")
        var badBlocked: [(String, [String: Any])] = [
            ("same id twice", blockedOffice([entry, entry])),
            ("blocked not an array", blockedOffice(entry)),
            ("lowercase id in office", blockedOffice([["id": blockedID.lowercased(), "title": "배포 키가 없어"]])),
            ("only in quests", ["generatedAt": fetchedGeneratedAt, "quests": [["id": blockedID, "title": "x"]]]),
        ]
        let badBlockedTitles: [(String, Any?)] = [("missing", nil), ("empty", ""), ("blank", "  "), ("control", "배포\u{7}키"),
                                                  ("line separator", "배포\u{2028}키"), ("not a string", 7),
                                                  ("too long", String(repeating: "t", count: 201))]
        for (label, title) in badBlockedTitles {
            var bad = entry
            bad["title"] = title
            badBlocked.append(("title \(label)", blockedOffice([bad])))
        }
        for (label, office) in badBlocked {
            XCTAssertNil(OfficeConfirmModel.make(act: blocked, office: office), "blocked_note \(label)")
        }
    }
}

/// Handler flow for the new kinds: one sheet, one send, refusals never reach the Mac, held reaches the page.
@MainActor
final class OfficeNewKindsHandlerTests: XCTestCase {
    func fromPage(_ h: OfficeBridgeHandler, _ body: [String: Any]) async -> [String: Any] {
        await h.handle(body, isMainFrame: true, frameURL: OfficeScheme.indexURL)
    }

    func testConfirmedNewKindsAreAskedOnceAndSentOnce() async {
        var shown: [OfficeConfirmModel] = []
        var sent: [OfficeSignedAct] = []
        let h = OfficeBridgeHandler(fetchOffice: { officeWithBlocked },
                                    confirm: { shown.append($0); return true },
                                    sendAct: { sent.append($0) })
        _ = await fromPage(h, ["op": "getOffice"])
        let acts: [([String: Any], OfficeAction, String)] = [
            (["op": "act", "kind": "withdraw", "payload": ["id": "q7Hk2m"]], .withdraw(id: "q7Hk2m"), "이 결정 요청을 취소할까?"),
            (["op": "act", "kind": "note", "payload": ["id": "q7Hk2m", "text": " 내일 하자 "]], .note(id: "q7Hk2m", text: "내일 하자"),
             "이 의견을 보낼까?"),
            (["op": "act", "kind": "blocked_note", "payload": ["id": blockedID, "text": "키 넣어 둘게"]],
             .blockedNote(id: blockedID, text: "키 넣어 둘게"), "막힌 일에 의견 보낼까?"),
        ]
        for (index, (body, action, headline)) in acts.enumerated() {
            let reply = await fromPage(h, body)
            XCTAssertEqual(reply as NSDictionary, ["ok": true] as NSDictionary, "\(action)")
            XCTAssertEqual(shown.count, index + 1, "\(action): exactly one sheet, no extra confirm")
            XCTAssertEqual(shown.last?.action, action)
            XCTAssertEqual(shown.last?.headline, headline)
            XCTAssertEqual(sent.count, index + 1, "\(action): sent once")
            XCTAssertEqual(sent.last, OfficeSignedAct(action: action, label: nil, generatedAt: fetchedGeneratedAt))
        }
    }

    func testRefusedNewKindsNeverAskOrReachTheMac() async {
        var confirms = 0
        var sends = 0
        let h = OfficeBridgeHandler(fetchOffice: { officeWithBlocked },
                                    confirm: { _ in confirms += 1; return true },
                                    sendAct: { _ in sends += 1 })
        let valid: [String: Any] = ["op": "act", "kind": "note", "payload": ["id": "q7Hk2m", "text": "ok"]]
        // Before any fetched office: nothing to check against.
        let early = await fromPage(h, valid)
        XCTAssertEqual(early as NSDictionary, ["ok": false, "error": "invalid"] as NSDictionary)
        _ = await fromPage(h, ["op": "getOffice"])
        let bodies: [(String, [String: Any])] = [
            ("withdraw extra key", ["op": "act", "kind": "withdraw", "payload": ["id": "q7Hk2m", "text": "x"]]),
            ("withdraw unknown quest", ["op": "act", "kind": "withdraw", "payload": ["id": "zz9999"]]),
            ("withdraw blocked UUID", ["op": "act", "kind": "withdraw", "payload": ["id": blockedID]]),
            ("note unknown quest", ["op": "act", "kind": "note", "payload": ["id": "zz9999", "text": "ok"]]),
            ("note newline", ["op": "act", "kind": "note", "payload": ["id": "q7Hk2m", "text": "a\nb"]]),
            ("note U+2028", ["op": "act", "kind": "note", "payload": ["id": "q7Hk2m", "text": "a\u{2028}b"]]),
            ("note too long", ["op": "act", "kind": "note", "payload": ["id": "q7Hk2m", "text": String(repeating: "a", count: 501)]]),
            ("note generatedAt smuggled", ["op": "act", "kind": "note", "payload": ["id": "q7Hk2m", "text": "ok", "generatedAt": "x"]]),
            ("blocked_note lowercase id", ["op": "act", "kind": "blocked_note", "payload": ["id": blockedID.lowercased(), "text": "ok"]]),
            ("blocked_note unknown entry", ["op": "act", "kind": "blocked_note",
                                            "payload": ["id": "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", "text": "ok"]]),
            ("blocked_note quest id", ["op": "act", "kind": "blocked_note", "payload": ["id": "q7Hk2m", "text": "ok"]]),
            ("blocked_note ESC", ["op": "act", "kind": "blocked_note", "payload": ["id": blockedID, "text": "a\u{1B}b"]]),
            ("blocked_note DEL", ["op": "act", "kind": "blocked_note", "payload": ["id": blockedID, "text": "a\u{7F}b"]]),
        ]
        for (name, body) in bodies {
            let reply = await fromPage(h, body)
            XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": "invalid"] as NSDictionary, name)
        }
        XCTAssertEqual(confirms, 0)
        XCTAssertEqual(sends, 0)
        // Baseline: the valid act does reach the sheet and the Mac.
        let ok = await fromPage(h, valid)
        XCTAssertEqual(ok as NSDictionary, ["ok": true] as NSDictionary)
        XCTAssertEqual(confirms, 1)
        XCTAssertEqual(sends, 1)
    }

    func testDeclinedBlockedNoteIsCancelledAndNotSent() async {
        var confirms = 0
        var sends = 0
        let h = OfficeBridgeHandler(fetchOffice: { officeWithBlocked }, confirm: { _ in confirms += 1; return false },
                                    sendAct: { _ in sends += 1 })
        _ = await fromPage(h, ["op": "getOffice"])
        let reply = await fromPage(h, ["op": "act", "kind": "blocked_note", "payload": ["id": blockedID, "text": "ok"]])
        XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": "cancelled"] as NSDictionary)
        XCTAssertEqual(confirms, 1)
        XCTAssertEqual(sends, 0)
    }

    /// The Mac's `{ok:true, held:true}` reaches the page as `held: true`; a plain ok has no held key.
    func testHeldAnswerReachesThePage() async {
        for held in [true, false] {
            var sent = 0
            let h = OfficeBridgeHandler(fetchOffice: { officeWithBlocked }, confirm: { _ in true },
                                        sendActHeld: { _ in sent += 1; return held })
            _ = await fromPage(h, ["op": "getOffice"])
            let note = await fromPage(h, ["op": "act", "kind": "note", "payload": ["id": "q7Hk2m", "text": "ok"]])
            let blocked = await fromPage(h, ["op": "act", "kind": "blocked_note", "payload": ["id": blockedID, "text": "ok"]])
            let expected: [String: Any] = held ? ["ok": true, "held": true] : ["ok": true]
            XCTAssertEqual(note as NSDictionary, expected as NSDictionary, "note held=\(held)")
            XCTAssertEqual(blocked as NSDictionary, expected as NSDictionary, "blocked_note held=\(held)")
            XCTAssertEqual(sent, 2)
        }
    }

    func testActReplyCarriesHeldOnlyOnSuccess() {
        XCTAssertEqual(OfficeBridge.actReply(.success(()), held: true) as NSDictionary, ["ok": true, "held": true] as NSDictionary)
        XCTAssertEqual(OfficeBridge.actReply(.success(()), held: false) as NSDictionary, ["ok": true] as NSDictionary)
        XCTAssertEqual(OfficeBridge.actReply(.success(())) as NSDictionary, ["ok": true] as NSDictionary)
        XCTAssertEqual(OfficeBridge.actReply(.failure(.offline), held: true) as NSDictionary,
                       ["ok": false, "error": "offline"] as NSDictionary)
    }
}

/// The client reads the Mac's `held` (a real JSON true only) and AppModel passes it on.
@MainActor
final class OfficeHeldClientTests: XCTestCase {
    let session = RemoteClient.Session(id: "00112233445566778899aabbccddeeff",
                                       keys: RemoteProtocol.SessionKeys(c2m: SymmetricKey(size: .bits256), m2c: SymmetricKey(size: .bits256),
                                                                        confirm: Data()))

    func client(answer: String, sent: @escaping (RemoteCommandTests.SentRequest) -> Void = { _ in }) -> RemoteClient {
        let keys = RemoteKeyStore.Keys(sign: SoftwareSigner(key: P256.Signing.PrivateKey()), bio: SoftwareSigner(key: P256.Signing.PrivateKey()),
                                       kx: Curve25519.KeyAgreement.PrivateKey())
        let mac = PairedMac(host: "mac.example-tailnet.ts.net", port: 47822, name: "Work Mac", device: keys.device, macKx: "",
                            expiresAt: "2027-03-01T00:00:00Z")
        let client = RemoteClient(mac: mac, keys: keys)
        client.session = session
        let m2c = session.keys.m2c, id = session.id
        client.transport = { _, _, bytes in
            let request = try XCTUnwrap(RemoteCommandTests.parse(bytes))
            sent(request)
            let seq = try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))
            let sealed = try XCTUnwrap(RemoteProtocol.seal(Data(answer.utf8), key: m2c, direction: .m2c, channel: .http, session: id, seq: seq))
            return RemoteHTTPResponse(status: 200, headers: ["content-type": "application/octet-stream", "x-ft-seq": String(seq)], body: sealed)
        }
        return client
    }

    let noteAct = OfficeSignedAct(action: .note(id: "q7Hk2m", text: "내일 하자"), label: nil, generatedAt: fetchedGeneratedAt)

    func testOfficeActReturnsTheMacsHeld() async throws {
        let cases: [(String, Bool)] = [
            (#"{"ok":true,"held":true}"#, true),
            (#"{"ok":true}"#, false),
            (#"{"ok":true,"held":false}"#, false),
            (#"{"ok":true,"held":"true"}"#, false),
        ]
        for (answer, expected) in cases {
            let held = try await client(answer: answer).officeAct(noteAct)
            XCTAssertEqual(held, expected, answer)
        }
    }

    func testNoteIsSealedWithThePageFieldNames() async throws {
        var captured: RemoteCommandTests.SentRequest?
        let client = client(answer: #"{"ok":true,"held":true}"#) { captured = $0 }
        try await client.officeAct(noteAct)
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.line, "POST /v1/office/act HTTP/1.1")
        XCTAssertEqual(request.headers["x-ft-key"], "b")
        let plain = try XCTUnwrap(RemoteProtocol.open(request.body, key: session.keys.c2m, direction: .c2m, channel: .http, session: session.id,
                                                      seq: try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))))
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: plain) as? [String: Any])
        XCTAssertEqual(body as NSDictionary, ["kind": "note", "payload": ["id": "q7Hk2m", "text": "내일 하자"],
                                              "generatedAt": fetchedGeneratedAt] as NSDictionary)
    }

    func testAppModelOfficeSendPassesHeldOn() async throws {
        for (answer, expected) in [(#"{"ok":true,"held":true}"#, true), (#"{"ok":true}"#, false)] {
            let model = AppModel(arguments: UserDefaults(suiteName: "office-held-\(UUID().uuidString)")!, client: client(answer: answer))
            model.link = .connected
            model.locked = false
            let held = try await model.officeSend(noteAct)
            XCTAssertEqual(held, expected, answer)
        }
    }
}

@MainActor
final class OfficeLoadFailureTests: XCTestCase {
    private func send(_ op: String, to bridge: OfficeBridgeHandler) async -> [String: Any] {
        await bridge.handle(["op": op], isMainFrame: true, frameURL: OfficeScheme.indexURL)
    }

    func testFetchFailuresShowSpecificRetryStatesAndClearAfterRender() async throws {
        let cases: [(Error, OfficePageFailure)] = [
            (OfficePageFailure.locked, .locked),
            (RemoteClientError.notPaired, .offline),
            (RemoteClientError.server(status: 403, code: "denied"), .denied),
            (RemoteClientError.server(status: 413, code: "too_large"), .tooLarge),
            (RemoteClientError.server(status: 500, code: "failed"), .unavailable),
            (OfficePageFailure.stale, .stale),
            (OfficePageFailure.badSnapshot, .badSnapshot),
        ]
        for (error, expected) in cases {
            var failure: Error? = error
            var states: [OfficePageState] = []
            let bridge = OfficeBridgeHandler(fetchOffice: {
                if let failure { throw failure }
                return fetchedOffice
            }, confirm: { _ in false }, sendActHeld: { _ in false }, pageState: { states.append($0) })
            let failed = await send("getOffice", to: bridge)
            XCTAssertEqual(failed["ok"] as? Bool, false)
            XCTAssertEqual(states, [.failed(expected)])
            XCTAssertFalse(expected.message.isEmpty)
            failure = nil
            _ = await send("getOffice", to: bridge)
            XCTAssertEqual(states, [.failed(expected)], "wait for the page to actually render")
            _ = await send("pageRendered", to: bridge)
            XCTAssertEqual(states.last, .ready)
        }
    }

    func testStaleOrMalformedSnapshotCannotBeRenderedAsAnEmptyOffice() throws {
        let now = try XCTUnwrap(OfficeBridge.isoDate(fetchedGeneratedAt))
        XCTAssertNoThrow(try OfficePageFailure.snapshot(fetchedOffice, now: now))
        for offset: TimeInterval in [601, -61] {
            XCTAssertThrowsError(try OfficePageFailure.snapshot(fetchedOffice, now: now.addingTimeInterval(offset))) {
                XCTAssertEqual($0 as? OfficePageFailure, .stale)
            }
        }
        XCTAssertThrowsError(try OfficePageFailure.snapshot(["generatedAt": fetchedGeneratedAt], now: now)) {
            XCTAssertEqual($0 as? OfficePageFailure, .badSnapshot)
        }
    }

    func testJavaScriptFailureAndBridgeTimeoutProduceRetryStates() async {
        var states: [OfficePageState] = []
        let bridge = OfficeBridgeHandler(fetchOffice: { fetchedOffice }, confirm: { _ in false },
                                         sendActHeld: { _ in false }, pageState: { states.append($0) })
        for op in ["getOffice", "pageRendered", "pageFailed", "pageRendered", "fetchTimedOut"] {
            _ = await send(op, to: bridge)
        }
        XCTAssertEqual(states, [.ready, .failed(.pageFailed), .failed(.timedOut)])
    }

    func testCancelledConfirmationThrottlesTheNextSheet() async {
        var now = ContinuousClock.now
        var confirms = 0
        let bridge = OfficeBridgeHandler(fetchOffice: { fetchedOffice },
                                         confirm: { _ in confirms += 1; return false }, sendActHeld: { _ in false },
                                         now: { now })
        _ = await send("getOffice", to: bridge)
        let order: [String: Any] = ["op": "act", "kind": "order", "payload": ["agentId": agent, "session": "docs", "text": "go"]]
        for error in ["cancelled", "rate_limited", "cancelled"] {
            let reply = await bridge.handle(order, isMainFrame: true, frameURL: OfficeScheme.indexURL)
            XCTAssertEqual(reply["error"] as? String, error)
            if error == "rate_limited" { now = now.advanced(by: .seconds(1)) }
        }
        XCTAssertEqual(confirms, 2)
    }

    func testClosingAfterConfirmationCancelsTheUnsentAct() async {
        var bridge: OfficeBridgeHandler!
        var sends = 0
        bridge = OfficeBridgeHandler(fetchOffice: { fetchedOffice }, confirm: { _ in bridge.cancel(); return true },
                                     sendAct: { _ in sends += 1 })
        _ = await send("getOffice", to: bridge)
        let order: [String: Any] = ["op": "act", "kind": "order", "payload": ["agentId": agent, "session": "docs", "text": "go"]]
        let result = await bridge.handle(order, isMainFrame: true, frameURL: OfficeScheme.indexURL)
        XCTAssertEqual(result["error"] as? String, "cancelled")
        XCTAssertEqual(sends, 0)
    }

    func testRemoteOfficeRefusalsHaveActionableOwnerMessages() {
        for (code, expected) in [("remote_host_unknown", OfficeBridgeError.notFound),
                                 ("remote_unreachable", .offline), ("secret_like", .invalid)] {
            let error = RemoteClientError.server(status: 503, code: code)
            XCTAssertEqual(OfficeBridge.actError(error), expected)
            XCTAssertNotNil(OfficeBridge.ownerNotice(error))
        }
    }

    func testRetryAfterTransportFailureKeepsTheClientId() async {
        var attempts: [String] = []
        let bridge = OfficeBridgeHandler(fetchOffice: { fetchedOffice }, confirm: { _ in true }, sendActHeld: { act in
            attempts.append(act.clientId ?? "")
            if attempts.count == 1 { throw RemoteTransportError.unreachable }
            return false
        })
        _ = await send("getOffice", to: bridge)
        let order: [String: Any] = ["op": "act", "kind": "order", "payload": ["agentId": agent, "session": "docs", "text": "go"]]
        for _ in 0..<3 { _ = await bridge.handle(order, isMainFrame: true, frameURL: OfficeScheme.indexURL) }
        XCTAssertEqual(attempts.count, 3)
        XCTAssertEqual(attempts.first, attempts.dropFirst().first)
        XCTAssertNotEqual(attempts.first, attempts.last)
    }
}

/// The Windows office sits right next to the Mac mini office,
/// in both the phone (narrow) and the wide layout of the bundled walk/scene.js.
@MainActor
final class OfficeWalkLayoutTests: XCTestCase {
    private struct Room: Decodable {
        let id: String
        let x: Double
        let y: Double
        let w: Double
        let h: Double
    }

    private final class LoadWaiter: NSObject, WKNavigationDelegate {
        let done: () -> Void
        init(done: @escaping () -> Void) { self.done = done }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done() }
    }

    /// Lays out `offices` with the bundled scene.js and returns the rooms per mode ("narrow", "wide").
    private func layout(_ offices: [[String: Any]]) async throws -> [String: [Room]] {
        let folder = try XCTUnwrap(OfficePage.folderURL(in: Bundle(for: OfficeBridgeHandler.self)))
        let config = OfficeWebViewFactory.configuration(replyHandler: nil, folder: folder)
        let webView = OfficeWebViewFactory.webView(configuration: config)
        let loaded = expectation(description: "page loaded")
        let waiter = LoadWaiter { loaded.fulfill() }
        webView.navigationDelegate = waiter
        webView.loadHTMLString("<!DOCTYPE html><html><body></body></html>", baseURL: OfficeScheme.indexURL)
        await fulfillment(of: [loaded], timeout: 10)
        let data = try JSONSerialization.data(withJSONObject: ["offices": offices])
        let script = """
        const m = await import('./scene.js');
        const s = m.createScene();
        m.applyData(s, JSON.parse(data));
        const out = {};
        for (const narrow of [true, false]) {
          m.layout(s, narrow);
          out[narrow ? 'narrow' : 'wide'] = s.rooms.map((r) => ({ id: r.id, x: r.x, y: r.y, w: r.w, h: r.h }));
        }
        return JSON.stringify(out);
        """
        let result = try await webView.callAsyncJavaScript(script, arguments: ["data": String(decoding: data, as: UTF8.self)],
                                                           in: nil, contentWorld: .page)
        let text = try XCTUnwrap(result as? String)
        return try JSONDecoder().decode([String: [Room]].self, from: Data(text.utf8))
    }

    /// Two rooms are neighbours when they overlap on one axis and the space between them on the other is at most
    /// one corridor (the layout's 22 px gap), so no other room fits in between.
    private func areNeighbours(_ a: Room, _ b: Room) -> Bool {
        let gapX = max(b.x - (a.x + a.w), a.x - (b.x + b.w))
        let gapY = max(b.y - (a.y + a.h), a.y - (b.y + b.h))
        return (gapX < 0 && gapY >= 0 && gapY <= 22) || (gapY < 0 && gapX >= 0 && gapX <= 22)
    }

    private func office(_ id: String, _ kind: String, agents: [String]) -> [String: Any] {
        ["id": id, "name": id, "kind": kind, "agents": agents.map { ["id": $0, "name": $0] }]
    }

    func testWindowsOfficeIsNextToTheMacMiniOffice() async throws {
        let cases: [(String, [[String: Any]])] = [
            ("mini and mac with people", [office("mini", "mac", agents: ["mac-0000000a"]), office("mac", "mac", agents: ["mac-0000000b"]),
                                          office("win", "windows", agents: []), office("server", "linux", agents: [])]),
            ("mac without people", [office("mini", "mac", agents: ["mac-0000000a"]), office("mac", "mac", agents: []),
                                    office("win", "windows", agents: []), office("server", "linux", agents: [])]),
            ("collector order", [office("mac", "mac", agents: ["mac-0000000b"]), office("win", "windows", agents: []),
                                 office("mini", "mac", agents: ["mac-0000000a"])]),
        ]
        for (label, offices) in cases {
            let modes = try await layout(offices)
            for mode in ["narrow", "wide"] {
                let rooms = try XCTUnwrap(modes[mode], "\(label) \(mode)")
                let mini = try XCTUnwrap(rooms.first { $0.id == "mini" }, "\(label) \(mode)")
                let win = try XCTUnwrap(rooms.first { $0.id == "win" }, "\(label) \(mode)")
                XCTAssertTrue(areNeighbours(mini, win), "\(label) \(mode): win \(win) is not next to mini \(mini)")
                // Nothing else moves in the order: the Mac mini stays first, the rest keep their order.
                XCTAssertEqual(rooms.first?.id, "mini", "\(label) \(mode)")
                XCTAssertEqual(rooms.map(\.id).filter { $0 != "win" },
                               ["mini", "mac", "server"].filter { id in offices.contains { ($0["id"] as? String) == id } },
                               "\(label) \(mode)")
            }
        }
    }
}
