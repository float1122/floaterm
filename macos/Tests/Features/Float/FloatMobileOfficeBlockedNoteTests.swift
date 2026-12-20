import Foundation
import Testing
@testable import Ghostty

// The owner's own words on a blocked to-do from the phone's 3D office: `blocked_note {id, text}` → the open to-do
// with exactly that id and status blocked → its holder's live pane gets 「[오너 의견 · 막힘 <id>] 」 + the text through
// pane_send; no live pane → held as a to-do (a gone session's note goes to the controller, anyone else keeps it;
// 200 {ok, held}). The blocked to-do itself never changes. Where it goes comes from the to-do, never the
// request.

extension OfficeFixture {
    static let blockedID = "D6B78D29-6F57-4C46-8782-03808475A5D4"

    static func blockedNote(_ id: Any, _ text: Any, generatedAt: Any? = actGeneratedAt) -> [String: Any] {
        act("blocked_note", ["id": id, "text": text], generatedAt: generatedAt)
    }

    static func storedTodo(id: String = blockedID, status: FloatTodoStatus = .blocked,
                           assignee: FloatTodoAssignee?) -> FloatTodo {
        let at = Date(timeIntervalSince1970: 1_799_990_000)
        return FloatTodo(id: id, title: "배포 막힘", detail: "DETAIL-MARKER-TEXT", status: status, assignee: assignee,
                         createdBy: .controller, source: nil, createdAt: at, updatedAt: at, doneAt: nil,
                         note: "키 없음", history: [])
    }
}

struct FloatMobileOfficeBlockedNoteParseTests {
    @Test func parsesWithAnUppercaseTodoID() throws {
        let body = OfficeFixture.body(OfficeFixture.blockedNote(OfficeFixture.blockedID, "  키는 내일 줄게  "))
        let parsed = try FloatMobileOffice.parseAct(body).get()
        #expect(parsed.act == .blockedNote(id: OfficeFixture.blockedID, text: "키는 내일 줄게"))
        #expect(FloatMobileOffice.peekKind(body) == "blocked_note")
    }

    @Test func todoIDIsExactlyAnUppercaseUUID() {
        #expect(FloatMobileOffice.isValidTodoID(OfficeFixture.blockedID))
        for bad in [OfficeFixture.blockedID.lowercased(), "D6B78D29", String(OfficeFixture.blockedID.dropLast()),
                    OfficeFixture.blockedID + "0", "-" + OfficeFixture.blockedID.dropFirst(),
                    "D6B78D29-6F57-4C46-8782-03808475A5DZ", "D6B78D296F574C46878203808475A5D4", ""] {
            #expect(!FloatMobileOffice.isValidTodoID(bad), "\(bad)")
        }
    }

    @Test func refusesBadIDsTextAndExtraKeys() throws {
        let max = String(repeating: "가", count: 500)
        let bad: [[String: Any]] = [
            OfficeFixture.blockedNote("D6B78D29", "x"),
            OfficeFixture.blockedNote(OfficeFixture.blockedID.lowercased(), "x"),
            OfficeFixture.blockedNote(OfficeFixture.blockedID, max + "가"),
            OfficeFixture.blockedNote(OfficeFixture.blockedID, "줄\n바꿈"),
            OfficeFixture.blockedNote(OfficeFixture.blockedID, "esc\u{1B}[31m"),
            OfficeFixture.blockedNote(OfficeFixture.blockedID, "  "),
            OfficeFixture.blockedNote(OfficeFixture.blockedID, 3),
            OfficeFixture.act("blocked_note", ["id": OfficeFixture.blockedID, "text": "x", "session": "build"]),
            OfficeFixture.act("blocked_note", ["id": OfficeFixture.blockedID]),
        ]
        for object in bad {
            #expect(FloatMobileOffice.parseAct(OfficeFixture.body(object)) == .failure(.invalid), "\(object)")
        }
        #expect(try FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.blockedNote(OfficeFixture.blockedID, max))).get().act
                == .blockedNote(id: OfficeFixture.blockedID, text: max))
    }

    @Test func header() {
        #expect(FloatMobileOffice.blockedNoteHeader(id: OfficeFixture.blockedID)
                == "[오너 의견 · 막힘 D6B78D29-6F57-4C46-8782-03808475A5D4]")
    }
}

struct FloatMobileOfficeBlockedNoteServerTests {
    typealias S = FloatMobileOfficeServerTests

    /// A ready server with the to-do store wired and `todos` stored in it.
    static func ready(_ todos: [FloatTodo]) throws -> (MobileHarness, FakePhone, FloatTodoStore) {
        let box = S.Todos()
        let (h, phone, _) = try S.ready(todos: box)
        let store = try #require(box.store)
        for todo in todos { #expect(store.add(todo)) }
        return (h, phone, store)
    }

    @Test func holderGetsTheHeaderAndTheTextAndTheTodoStaysBlocked() throws {
        let todo = OfficeFixture.storedTodo(assignee: .session("s-111"))
        let (h, phone, store) = try Self.ready([todo])
        let text = "NOTE-MARKER-TEXT 키는 내일 줄게"
        let result = S.act(h, phone, OfficeFixture.blockedNote(OfficeFixture.blockedID, text))
        #expect(result.status == 200)
        #expect(result.body?["ok"] as? Bool == true)
        #expect(result.body?["held"] == nil)
        #expect(h.commands.calls() == ["send:P1:[오너 의견 · 막힘 \(OfficeFixture.blockedID)] " + text])
        // Nothing about the blocked to-do changes, and no new to-do appears.
        #expect(store.todo(id: OfficeFixture.blockedID) == todo)
        #expect(store.todos.count == 1)
        let event = try #require(S.officeEvents(h).last)
        #expect(event["kind"] as? String == "blocked_note")
        #expect(event["target"] as? String == OfficeFixture.blockedID)
        #expect(event["result"] as? String == "ok")
        let everything = String(describing: h.events.all())
        #expect(!everything.contains("NOTE-MARKER-TEXT"))
        #expect(!everything.contains("DETAIL-MARKER-TEXT"))
    }

    @Test func sessionHolderGetsItInItsOwnPane() throws {
        let (h, phone, _) = try Self.ready([OfficeFixture.storedTodo(assignee: .session("s-222"))])
        #expect(S.act(h, phone, OfficeFixture.blockedNote(OfficeFixture.blockedID, "x")).status == 200)
        #expect(h.commands.calls() == ["send:P2:[오너 의견 · 막힘 \(OfficeFixture.blockedID)] x"])
    }

    @Test func outsideAssistantHolderIsHeldAsATodoForThatAssistant() throws {
        let todo = OfficeFixture.storedTodo(assignee: .agent("0a1b2c3d"))
        let (h, phone, store) = try Self.ready([todo])
        let result = S.act(h, phone, OfficeFixture.blockedNote(OfficeFixture.blockedID, "키는 내일 줄게"))
        #expect(result.status == 200)
        #expect(result.body?["ok"] as? Bool == true)
        #expect(result.body?["held"] as? Bool == true)
        #expect(h.commands.calls().isEmpty)
        #expect(store.todo(id: OfficeFixture.blockedID) == todo)
        let held = try #require(store.todos.first { $0.id != OfficeFixture.blockedID })
        #expect(held.title == "[오너 의견 · 막힘 \(OfficeFixture.blockedID)]")
        #expect(held.detail == "키는 내일 줄게")
        #expect(held.assignee == .agent("0a1b2c3d"))
        #expect(S.officeEvents(h).last?["result"] as? String == "held")
    }

    @Test func goneSessionIsHeldForTheController() throws {
        let (h, phone, store) = try Self.ready([OfficeFixture.storedTodo(assignee: .session("s-999"))])
        let result = S.act(h, phone, OfficeFixture.blockedNote(OfficeFixture.blockedID, "x"))
        #expect(result.body?["held"] as? Bool == true)
        let held = try #require(store.todos.first { $0.id != OfficeFixture.blockedID })
        #expect(held.assignee == .controller)
        #expect(h.commands.calls().isEmpty)
    }

    @Test func notBlockedUnknownOrOwnersOwnIsNotFound() throws {
        let other = "0A1B2C3D-0000-4000-8000-000000000001"
        let mine = "0A1B2C3D-0000-4000-8000-000000000002"
        let (h, phone, store) = try Self.ready([
            OfficeFixture.storedTodo(status: .assigned, assignee: .session("s-111")),
            OfficeFixture.storedTodo(id: mine, assignee: .owner),
        ])
        #expect(S.errorCode(S.act(h, phone, OfficeFixture.blockedNote(OfficeFixture.blockedID, "x")).body) == "not_found")
        #expect(S.errorCode(S.act(h, phone, OfficeFixture.blockedNote(other, "x")).body) == "not_found")
        #expect(S.errorCode(S.act(h, phone, OfficeFixture.blockedNote(mine, "x")).body) == "not_found")
        #expect(h.commands.calls().isEmpty)
        #expect(store.todos.count == 2)
    }

    @Test func archivedTodoIsNotFound() throws {
        let (h, phone, store) = try Self.ready([OfficeFixture.storedTodo(assignee: .session("s-111"))])
        #expect(store.delete(id: OfficeFixture.blockedID))
        #expect(S.errorCode(S.act(h, phone, OfficeFixture.blockedNote(OfficeFixture.blockedID, "x")).body) == "not_found")
        #expect(h.commands.calls().isEmpty)
    }

    @Test func paneRefusalIsDeniedAndNothingIsHeld() throws {
        let (h, phone, store) = try Self.ready([OfficeFixture.storedTodo(assignee: .session("s-111"))])
        h.commands.outcome = .refused("busy")
        #expect(S.errorCode(S.act(h, phone, OfficeFixture.blockedNote(OfficeFixture.blockedID, "x")).body) == "denied")
        #expect(store.todos.count == 1)
    }

    @Test func paneThatVanishesBeforeTheSendIsHeldNotLost() throws {
        // The holder's pane was found but is gone by the time pane_send runs (404): a session's note is kept for the
        // controller.
        let todo = OfficeFixture.storedTodo(assignee: .session("s-111"))
        let (h, phone, store) = try Self.ready([todo])
        h.commands.outcome = .notFound
        let result = S.act(h, phone, OfficeFixture.blockedNote(OfficeFixture.blockedID, "키는 내일 줄게"))
        #expect(result.status == 200)
        #expect(result.body?["held"] as? Bool == true)
        #expect(store.todo(id: OfficeFixture.blockedID) == todo)
        let held = try #require(store.todos.first { $0.id != OfficeFixture.blockedID })
        #expect(held.title == "[오너 의견 · 막힘 \(OfficeFixture.blockedID)]")
        #expect(held.detail == "키는 내일 줄게")
        #expect(held.assignee == .controller)
        #expect(S.officeEvents(h).last?["result"] as? String == "held")
    }

    @Test func noTodoStoreIsFailed() throws {
        let (h, phone, _) = try S.ready()
        #expect(S.errorCode(S.act(h, phone, OfficeFixture.blockedNote(OfficeFixture.blockedID, "x")).body) == "failed")
        #expect(h.commands.calls().isEmpty)
    }

    @Test func needsTheBioKeyAndAFreshOffice() throws {
        let (h, phone, _) = try Self.ready([OfficeFixture.storedTodo(assignee: .session("s-111"))])
        #expect(S.act(h, phone, OfficeFixture.blockedNote(OfficeFixture.blockedID, "x"), key: "n").status == 403)
        let old = OfficeFixture.iso(OfficeFixture.clockStart.addingTimeInterval(-3600))
        #expect(S.errorCode(S.act(h, phone, OfficeFixture.blockedNote(OfficeFixture.blockedID, "x", generatedAt: old)).body) == "stale")
        #expect(h.commands.calls().isEmpty)
    }
}
