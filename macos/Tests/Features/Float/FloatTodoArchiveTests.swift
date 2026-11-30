import Foundation
import Testing
@testable import Ghostty

struct FloatTodoArchiveTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let live: [FloatLiveSession] = []

    private func file() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("floatterm-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("todos.json")
    }

    private func make(_ title: String, at offset: TimeInterval = 0) -> FloatTodo {
        FloatTodoRules.make(title: title, assignee: .controller, source: "msg \(Int(offset))", by: .controller,
                            now: now.addingTimeInterval(offset))
    }

    private func decode(_ result: Result<String, FloatBrowserControl.ControlError>) -> [String: Any]? {
        guard case .success(let text) = result else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    @Test func aFinishedTodoLeavesTheListForTheArchive() throws {
        let url = file()
        let store = FloatTodoStore(file: url)
        let todo = make("README")
        #expect(store.add(todo))
        let done = FloatTodoRules.setStatus(todo, to: .done, by: .controller, now: now)
        #expect(store.replace(done))
        #expect(store.todos.isEmpty)
        #expect(store.archived.map(\.id) == [todo.id])
        // Lookups still find it, and the archive is one JSON line on disk.
        #expect(store.todo(id: todo.id)?.status == .done)
        let lines = try String(contentsOf: store.archiveFile, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 1)
        let reloaded = FloatTodoStore(file: url)
        #expect(reloaded.todos.isEmpty && reloaded.archived.map(\.id) == [todo.id])
    }

    @Test func doneTodosAlreadyInTheListMoveOnLoad() throws {
        let url = file()
        let open = make("open")
        let done = FloatTodoRules.setStatus(make("done", at: 1), to: .done, by: .controller, now: now)
        try FloatTodoStore.write(FloatTodoFile(todos: [open, done]), to: url)
        let store = FloatTodoStore(file: url)
        #expect(store.todos.map(\.id) == [open.id])
        #expect(store.archived.map(\.id) == [done.id])
        // Saved that way: the list file no longer holds it.
        #expect(FloatTodoStore.load(url).todos.map(\.id) == [open.id])
    }

    @Test func listShowsOpenOnlyAndTheDoneListFilters() throws {
        let store = FloatTodoStore(file: file())
        for (index, title) in ["a 결제", "b 메일", "c 결제"].enumerated() {
            let todo = make(title, at: TimeInterval(index))
            store.add(todo)
            store.replace(FloatTodoRules.setStatus(todo, to: .done, by: .controller, now: now.addingTimeInterval(TimeInterval(index * 3600))))
        }
        store.add(make("open"))
        let list = try #require(decode(FloatTodoTools.list([:], store: store, live: live)))
        #expect((list["todos"] as? [[String: Any]])?.map { $0["title"] as? String } == ["open"])
        #expect(list["archived"] as? Int == 3)
        let paid = try #require(decode(FloatTodoTools.doneList(["q": "결제"], store: store, live: live)))
        #expect((paid["todos"] as? [[String: Any]])?.map { $0["title"] as? String } == ["c 결제", "a 결제"])
        let since = ISO8601DateFormatter().string(from: now.addingTimeInterval(3600))
        let recent = try #require(decode(FloatTodoTools.doneList(["since": since, "limit": 1], store: store, live: live)))
        #expect((recent["todos"] as? [[String: Any]])?.count == 1 && recent["total"] as? Int == 2)
        #expect(decode(FloatTodoTools.doneList(["assignee": "owner"], store: store, live: live))?["total"] as? Int == 0)
        guard case .failure = FloatTodoTools.doneList(["since": "어제"], store: store, live: live) else {
            Issue.record("a bad since was accepted")
            return
        }
    }

    @Test func restoreReopensAnArchivedTodo() throws {
        let store = FloatTodoStore(file: file())
        let todo = make("다시")
        store.add(todo)
        store.replace(FloatTodoRules.setStatus(todo, to: .done, by: .controller, now: now))
        let result = try #require(decode(FloatTodoTools.restore(["id": todo.id], store: store, live: live, now: now)))
        #expect((result["todo"] as? [String: Any])?["status"] as? String == "assigned")
        #expect(store.archived.isEmpty && store.todos.map(\.id) == [todo.id])
        #expect(store.todo(id: todo.id)?.doneAt == nil)
    }

    @Test func aNoteOnAnArchivedTodoStaysInTheArchive() {
        let store = FloatTodoStore(file: file())
        let todo = make("메모")
        store.add(todo)
        store.replace(FloatTodoRules.setStatus(todo, to: .done, by: .controller, now: now))
        _ = FloatTodoTools.update(["id": todo.id, "note": "abc1234"], store: store, live: live, now: now)
        #expect(store.todos.isEmpty && store.archived.first?.note == "abc1234")
    }

    @Test func aBrokenArchiveLineIsSkippedNotTheWholeArchive() throws {
        let url = file()
        let store = FloatTodoStore(file: url)
        let todo = make("ok")
        store.add(todo)
        store.replace(FloatTodoRules.setStatus(todo, to: .done, by: .controller, now: now))
        let handle = try FileHandle(forWritingTo: store.archiveFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("not json\n".utf8))
        try handle.close()
        #expect(FloatTodoStore(file: url).archived.map(\.id) == [todo.id])
    }
}
