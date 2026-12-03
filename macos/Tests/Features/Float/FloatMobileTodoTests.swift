import Foundation
import XCTest
@testable import Ghostty

final class FloatMobileTodoTests: XCTestCase {
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MobileTodoTests-\(UUID().uuidString)")
        lazy var store = FloatTodoStore(file: root.appendingPathComponent("todos.json"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var events: [(type: String, pane: String, fields: [String: Any])] = []
        var sessions: [FloatLiveSession] = [.init(sessionID: "session-example", name: "build", paneID: "P1", busy: false)]
        lazy var todos = FloatMobileTodos(store: store, live: { self.sessions }, scrub: { $0.replacingOccurrences(of: "private-marker", with: "•••") },
                                          recorder: { type, pane, fields, _ in self.events.append((type, pane, fields)) })
        func draft(_ title: String = "Example task", holder: String = "build") -> [String: Any] {
            ["title": title, "holder": holder, "note": "Example note", "clientID": UUID().uuidString]
        }
    }

    func testProjectionStatusLimitRedactionAndSharedStoreValidation() throws {
        let f = Fixture()
        XCTAssertEqual(f.todos.post(f.draft("private-marker"), device: "phone", now: f.now).status, 201)
        XCTAssertEqual(f.store.todos.count, 1)
        XCTAssertEqual(f.store.todos[0].assignee, .session("session-example"))
        XCTAssertEqual(f.store.todos[0].source, "app")
        XCTAssertEqual(f.store.todos[0].createdBy, .owner)
        XCTAssertEqual(f.store.todos[0].note, "Example note")
        var blocked = FloatTodoRules.make(title: "Blocked", assignee: .controller, source: nil, by: .controller, now: f.now)
        blocked.status = .blocked
        XCTAssertTrue(f.store.add(blocked))
        var done = FloatTodoRules.make(title: "Done", assignee: .controller, source: nil, by: .controller, now: f.now)
        done.status = .done
        done.doneAt = f.now
        XCTAssertTrue(f.store.add(done))
        let rows = try XCTUnwrap(f.todos.get(query: ["status": "open", "limit": "1"]).body["todos"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        let allRows = try XCTUnwrap(f.todos.get(query: [:]).body["todos"] as? [[String: Any]])
        XCTAssertTrue(allRows.contains { $0["title"] as? String == "‹가림›" })
        XCTAssertEqual(Set(rows[0].keys), ["id", "title", "holder", "owner", "status", "createdAt", "updatedAt", "note", "source"])
        for status in ["blocked", "done"] {
            let list = try XCTUnwrap(f.todos.get(query: ["status": status]).body["todos"] as? [[String: Any]])
            XCTAssertEqual(list.count, 1)
            XCTAssertEqual(list[0]["status"] as? String, status)
        }
        for query in [["status": "assigned"], ["limit": "0"], ["limit": "501"], ["limit": "1.5"]] {
            XCTAssertEqual(f.todos.get(query: query).status, 400)
        }
        for title in ["", String(repeating: "x", count: FloatTodoRules.maxTitle + 1)] {
            XCTAssertEqual(f.todos.post(f.draft(title), device: "phone", now: f.now).status, 400)
        }
        var bad = f.draft()
        bad["note"] = String(repeating: "x", count: FloatTodoRules.maxNote + 1)
        XCTAssertEqual(f.todos.post(bad, device: "phone", now: f.now).status, 400)
        XCTAssertEqual(f.todos.post(f.draft(holder: "missing"), device: "phone", now: f.now).status, 400)
    }

    func testClientIDSurvivesRestartAndKeepsFirstResult() throws {
        let f = Fixture()
        var draft = f.draft()
        let first = f.todos.post(draft, device: "phone", now: f.now)
        draft["title"] = "Changed retry"
        let restarted = FloatMobileTodos(store: FloatTodoStore(file: f.root.appendingPathComponent("todos.json")), live: { f.sessions }, recorder: { _, _, _, _ in })
        let second = restarted.post(draft, device: "phone", now: f.now)
        XCTAssertFalse(second.created)
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: first.body, options: .sortedKeys),
                       try JSONSerialization.data(withJSONObject: second.body, options: .sortedKeys))
        XCTAssertEqual(restarted.store.todos.count, 1)
        XCTAssertEqual(restarted.post(draft, device: "other-phone", now: f.now).status, 201)
        XCTAssertEqual(restarted.store.todos.count, 2)
    }

    func testSignedRoutesGateAndCoalescedUnsolicitedChanges() throws {
        let f = Fixture()
        let h = MobileHarness.make(configure: { $0.todos = f.todos })
        let phone = FakePhone()
        XCTAssertTrue(mobilePair(h, phone))
        XCTAssertTrue(mobileOpenSession(h, phone))
        let session = try XCTUnwrap(mobileWSSession(h, phone))
        func messages() -> [[String: Any]] { h.server.wsTick(session).compactMap { phone.openWS($0) }.filter { $0["t"] as? String == "todos_changed" } }
        XCTAssertEqual(messages().count, 1)
        let draft = f.draft()
        let denied = h.server.handle(phone.request("POST", "/v1/todos", json: draft, now: h.clock.now), remoteIP: phone.ip).response
        XCTAssertEqual(denied.status, 403)
        XCTAssertTrue(f.store.todos.isEmpty)
        for _ in 0..<2 {
            let response = h.server.handle(phone.request("POST", "/v1/todos", json: draft, key: "b", now: h.clock.now), remoteIP: phone.ip).response
            XCTAssertEqual(response.status, 201)
        }
        XCTAssertEqual(f.store.todos.count, 1)
        XCTAssertTrue(messages().isEmpty)
        h.clock.advance(1)
        XCTAssertEqual(messages().count, 1)
        XCTAssertTrue(messages().isEmpty)
        let response = h.server.handle(phone.request("GET", "/v1/todos?status=open&limit=1", now: h.clock.now), remoteIP: phone.ip).response
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual((phone.open(response, seq: phone.seq)?["todos"] as? [[String: Any]])?.count, 1)
        let writes = h.events.all().filter { $0.0 == "mobile_todo_added" }
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(Set(try XCTUnwrap(writes.first).1.keys), ["by", "titleLength"])
        XCTAssertFalse(String(describing: writes).contains("Example task"))
    }
    @MainActor
    func testPhoneOwnerAddMatchesMacWindowEventsAndDeliveryAndDoesNotRepeat() throws {
        let f = Fixture()
        let macStore = FloatTodoStore(file: f.root.appendingPathComponent("mac/todos.json"))
        var macEvents: [(type: String, pane: String, fields: [String: Any])] = []
        let mac = try FloatTodoOwnerEdits.add("Example task", store: macStore, live: f.sessions, now: f.now,
                                             recorder: { type, pane, fields, _ in macEvents.append((type, pane, fields)) }).get()
        var draft = f.draft(holder: "controller")
        draft["note"] = ""
        XCTAssertEqual(f.todos.post(draft, device: "phone", now: f.now).status, 201)
        let phone = try XCTUnwrap(f.store.todos.first)
        XCTAssertEqual(phone.createdBy, .owner)
        XCTAssertEqual(phone.createdBy, mac.todo.createdBy)
        XCTAssertEqual(phone.source, "app")
        XCTAssertEqual(f.events.map(\.type), macEvents.map(\.type))
        XCTAssertEqual(f.events.map(\.pane), macEvents.map(\.pane))
        XCTAssertEqual(f.events.count, 1)
        var phoneFields = try XCTUnwrap(f.events.first).fields
        var macFields = try XCTUnwrap(macEvents.first).fields
        XCTAssertEqual(phoneFields["by"] as? String, "owner")
        phoneFields["id"] = nil
        macFields["id"] = nil
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: phoneFields, options: .sortedKeys),
                       try JSONSerialization.data(withJSONObject: macFields, options: .sortedKeys))
        XCTAssertEqual(f.store.pending.map(\.target), macStore.pending.map(\.target))
        let phoneLine = try XCTUnwrap(f.store.pending.first?.items.first?.text)
        let macLine = try XCTUnwrap(macStore.pending.first?.items.first?.text)
        XCTAssertEqual(phoneLine.replacingOccurrences(of: String(phone.id.prefix(8)), with: "ID"),
                       macLine.replacingOccurrences(of: String(mac.todo.id.prefix(8)), with: "ID"))
        let queued = f.store.pending
        XCTAssertFalse(f.todos.post(draft, device: "phone", now: f.now).created)
        XCTAssertEqual(f.events.count, 1)
        XCTAssertEqual(f.store.pending, queued)

        // A named holder gets the same owner line as the controller, through the existing queue.
        XCTAssertEqual(f.todos.post(f.draft(), device: "phone", now: f.now).status, 201)
        let held = try XCTUnwrap(f.store.todos.first)
        XCTAssertEqual(held.createdBy, .owner)
        let targets = f.store.pending.filter { $0.items.contains { $0.todoID == held.id } }
        XCTAssertEqual(Set(targets.map(\.target)), ["controller", "session:session-example"])
        XCTAssertEqual(Set(targets.flatMap { $0.items.filter { $0.todoID == held.id }.map(\.text) }).count, 1)
        XCTAssertEqual(f.events.last?.pane, "P1")
        XCTAssertEqual(f.events.last?.fields["by"] as? String, "owner")
    }

    func testMacTodoAddStillIgnoresNoteOutsideItsSchema() throws {
        let f = Fixture()
        _ = try FloatTodoTools.add(["title": "Example task", "note": String(repeating: "x", count: FloatTodoRules.maxNote + 1)],
                                   store: f.store, live: f.sessions, now: f.now, recorder: { _, _, _, _ in }).get()
        let todo = try XCTUnwrap(f.store.todos.first)
        XCTAssertEqual(todo.createdBy, .controller)
        XCTAssertEqual(todo.note, "")
        XCTAssertTrue(f.store.pending.isEmpty)
    }

}
