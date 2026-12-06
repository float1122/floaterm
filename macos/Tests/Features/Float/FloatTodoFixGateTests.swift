import Foundation
import XCTest
@testable import Ghostty

final class FloatTodoFixGateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let sessionID = "fix-gate-session"
    private let testPath = "macos/Tests/Features/Float/FloatTodoFixGateTests.swift"

    func testFixClassTitles() {
        let fixTitles = [
            "fix login", "fixes login", "fixed login", "Bug report", "bugfix login",
            "fix: x", "fix(ui): x", "Hotfix login", "Regression in login",
            "버그 고침", "오류 처리", "에러 처리", "고쳐줘", "고치기", "수정하기", "재발 방지", "회귀 방지",
        ]
        for title in fixTitles {
            XCTAssertTrue(FloatTodoRules.isFixClass(title), title)
        }
        for title in ["prefix", "fixture", "debug", "debugger", "bugfixes", "Add a test", ""] {
            XCTAssertFalse(FloatTodoRules.isFixClass(title), title)
        }
    }

    func testFixGateAcceptsTestPathsAndExplicitExceptions() {
        for note in ["", "Tests passed", "src/main.swift", "tests/Test.swift.bak", "no-test: 짧음",
                     "no-test: 1 2 3 4 5 6 7", "not-no-test: documented behavior",
                     "latest.py", "inspect.py", "respect.js", "contest.ts", "Contest.swift"] {
            XCTAssertNotNil(FloatTodoRules.doneGateRefusal(title: "Fix login", note: note), note)
        }
        for note in [testPath, "테스트는 (tests/test_x.py)에 있어", "Ran `src/a.spec.ts`.", "LoginTests.swift",
                     "foo_test.go", "test/entry.dart", "SPEC.MJS", "no-test: 문서만 바꿈 테스트 대상 없음",
                     "no-test: 1 2 3 4 5 6 7 8", "no-test:\n문서만 바꿈 테스트 대상 없음"] {
            XCTAssertNil(FloatTodoRules.doneGateRefusal(title: "Fix login", note: note), note)
        }
        XCTAssertNil(FloatTodoRules.doneGateRefusal(title: "Write documentation", note: ""))
    }

    func testFixGateAlsoClassifiesTheDetail() {
        XCTAssertNotNil(FloatTodoRules.doneGateRefusal(title: "Review login", detail: "버그 재발", note: ""))
        XCTAssertNil(FloatTodoRules.doneGateRefusal(title: "Review login", detail: "Check the docs", note: ""))
    }

    func testControllerRefusesDoneWithoutEvidenceAndAcceptsSameCallNote() throws {
        let file = storeFile()
        let store = FloatTodoStore(file: file)
        let todo = try addTodo("Fix login", to: store, assignee: .controller)
        let args = ["id": todo.id, "status": "done"]

        assertRefused(
            FloatTodoTools.run(tool: "todo_update", args: args, store: store, live: [], now: now),
            todo: todo, store: store, file: file
        )

        var withNote = args
        withNote["note"] = testPath
        _ = try FloatTodoTools.run(tool: "todo_update", args: withNote, store: store, live: [], now: now).get()
        XCTAssertEqual(store.archivedTodo(id: todo.id)?.status, .done)
        XCTAssertEqual(store.archivedTodo(id: todo.id)?.note, testPath)
    }

    func testSessionRefusesDoneWithoutEvidenceAndAcceptsSameCallNote() throws {
        let file = storeFile()
        let store = FloatTodoStore(file: file)
        let todo = try addTodo("버그 고침", to: store, assignee: .session(sessionID))
        let args = ["id": todo.id, "status": "done"]

        assertRefused(
            FloatTodoMineTools.execute(tool: "todo_mine_update", args: args, sessionID: sessionID,
                                       store: store, live: [], now: now),
            todo: todo, store: store, file: file
        )

        var withNote = args
        withNote["note"] = testPath
        _ = try FloatTodoMineTools.execute(tool: "todo_mine_update", args: withNote, sessionID: sessionID,
                                           store: store, live: [], now: now).get()
        XCTAssertEqual(store.archivedTodo(id: todo.id)?.status, .done)
        XCTAssertEqual(store.archivedTodo(id: todo.id)?.note, testPath)
    }

    func testNewNoteOverridesStoredEvidenceAndAlreadyDoneCanBeEdited() throws {
        let file = storeFile()
        let store = FloatTodoStore(file: file)
        var todo = try addTodo("Fix login", to: store, assignee: .controller)
        todo = FloatTodoRules.setNote(todo, to: testPath, by: .controller, now: now)
        XCTAssertTrue(store.replace(todo))

        assertRefused(
            FloatTodoTools.run(tool: "todo_update", args: ["id": todo.id, "status": "done", "note": ""],
                               store: store, live: [], now: now),
            todo: todo, store: store, file: file
        )

        _ = try FloatTodoTools.run(tool: "todo_update", args: ["id": todo.id, "status": "done"],
                                   store: store, live: [], now: now).get()
        XCTAssertEqual(store.archivedTodo(id: todo.id)?.note, testPath)
        _ = try FloatTodoTools.run(tool: "todo_update", args: ["id": todo.id, "status": "done", "note": ""],
                                   store: store, live: [], now: now).get()
        XCTAssertEqual(store.archivedTodo(id: todo.id)?.note, "")
    }

    func testNonFixCompletionAndFixProgressNeedNoNote() throws {
        let store = FloatTodoStore(file: storeFile())
        let nonFix = try addTodo("Write documentation", to: store, assignee: .controller)
        _ = try FloatTodoTools.run(tool: "todo_update", args: ["id": nonFix.id, "status": "done"],
                                   store: store, live: [], now: now).get()
        XCTAssertEqual(store.archivedTodo(id: nonFix.id)?.status, .done)

        let fix = try addTodo("Fix login", to: store, assignee: .session(sessionID))
        _ = try FloatTodoMineTools.execute(tool: "todo_mine_update", args: ["id": fix.id, "status": "in_progress"],
                                           sessionID: sessionID, store: store, live: [], now: now).get()
        XCTAssertEqual(store.todo(id: fix.id)?.status, .inProgress)
    }

    func testAppCanCompleteItsOwnFixWithoutANote() throws {
        let store = FloatTodoStore(file: storeFile())
        let caller = FloatTodoTools.Caller.app(id: "fix-gate-app", name: "Test App")
        _ = try FloatTodoTools.run(tool: "todo_add", args: ["title": "Fix login"], store: store,
                                   live: [], now: now, caller: caller).get()
        let todo = try XCTUnwrap(store.todos.first)

        _ = try FloatTodoTools.run(tool: "todo_update", args: ["id": todo.id, "status": "done"], store: store,
                                   live: [], now: now, caller: caller).get()
        XCTAssertEqual(store.archivedTodo(id: todo.id)?.status, .done)
        XCTAssertEqual(store.archivedTodo(id: todo.id)?.note, "")
    }

    private func storeFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("FloatTodoFixGateTests-\(UUID().uuidString)")
            .appendingPathComponent("todos.json")
    }

    private func addTodo(_ title: String, to store: FloatTodoStore, assignee: FloatTodoAssignee) throws -> FloatTodo {
        let todo = FloatTodoRules.make(title: title, assignee: assignee, source: nil, by: .owner, now: now)
        XCTAssertTrue(store.add(todo))
        return try XCTUnwrap(store.todo(id: todo.id))
    }

    private func assertRefused(_ result: Result<String, FloatBrowserControl.ControlError>, todo: FloatTodo,
                               store: FloatTodoStore, file: URL, line: UInt = #line) {
        switch result {
        case .failure(let error): XCTAssertTrue(error.message.contains("회귀 테스트"), line: line)
        case .success: XCTFail("Expected the fix-class done gate to refuse completion", line: line)
        }
        XCTAssertEqual(store.todo(id: todo.id), todo, line: line)
        XCTAssertTrue(store.archived.isEmpty, line: line)
        let reloaded = FloatTodoStore(file: file)
        XCTAssertEqual(reloaded.todo(id: todo.id), todo, line: line)
        XCTAssertTrue(reloaded.archived.isEmpty, line: line)
    }
}
