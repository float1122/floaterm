import Foundation
import Testing
@testable import Ghostty

/// Text the owner typed is never lost when a save or send fails: fields are cleared only after
/// success, and the reason is shown.
@MainActor
struct FloatTodoKeepDraftTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("floatterm-keep-\(UUID().uuidString)", isDirectory: true)
    }

    /// A store whose folder refuses writes from now on (restored by the returned closure).
    private func lockWrites(_ dir: URL) throws -> () -> Void {
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        return { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
    }

    @Test func aNewTodoIsSavedAndQueuedForTheController() throws {
        let store = FloatTodoStore(file: folder().appendingPathComponent("todos.json"))
        let saved = try FloatTodoOwnerEdits.add("  README 고치기 ", store: store, live: [], now: now).get()
        #expect(saved.todo.title == "README 고치기")
        #expect(saved.queued)
        #expect(store.todos.map(\.id) == [saved.todo.id])
        #expect(store.isPending(todoID: saved.todo.id))
    }

    @Test func aTooLongTitleIsRefusedWithTheReasonAndTheDraftStays() {
        let store = FloatTodoStore(file: folder().appendingPathComponent("todos.json"))
        let raw = String(repeating: "가", count: FloatTodoRules.maxTitle + 1)
        let result = FloatTodoOwnerEdits.add(raw, store: store, live: [], now: now)
        #expect(result.failure == .tooLong(limit: FloatTodoRules.maxTitle))
        #expect(result.failure?.message == "200자를 넘어서 저장 안 했어요.")
        #expect(FloatTodoInputError.draft(raw, after: result.failure) == raw)
        #expect(store.todos.isEmpty)
        // Success clears the field.
        #expect(FloatTodoInputError.draft(raw, after: nil) == "")
    }

    @Test func aFailedSaveKeepsTheNewTodoDraft() throws {
        let dir = folder()
        let store = FloatTodoStore(file: dir.appendingPathComponent("todos.json"))
        _ = try FloatTodoOwnerEdits.add("먼저 하나", store: store, live: [], now: now).get()
        let unlock = try lockWrites(dir)
        defer { unlock() }
        let result = FloatTodoOwnerEdits.add("저장 안 될 할 일", store: store, live: [], now: now)
        #expect(result.failure == .saveFailed)
        #expect(result.failure?.message == "저장하지 못했어요. 적은 내용은 그대로 있어요.")
        #expect(FloatTodoInputError.draft("저장 안 될 할 일", after: result.failure) == "저장 안 될 할 일")
        #expect(store.todos.count == 1)
    }

    @Test func aFailedOwnerReplyKeepsItsDraft() throws {
        let dir = folder()
        let store = FloatTodoStore(file: dir.appendingPathComponent("todos.json"))
        let todo = try FloatTodoOwnerEdits.add("질문 있는 일", store: store, live: [], now: now).get().todo
        let unlock = try lockWrites(dir)
        defer { unlock() }
        let result = FloatTodoOwnerEdits.answer(todo.id, reply: "이렇게 해 주세요", store: store, live: [], now: now)
        #expect(result.failure == .saveFailed)
        #expect(store.todo(id: todo.id)?.ownerReply == nil)
        unlock()
        let ok = try FloatTodoOwnerEdits.answer(todo.id, reply: "이렇게 해 주세요", store: store, live: [], now: now).get()
        #expect(ok.todo.ownerReply == "이렇게 해 주세요")
        // Unknown ids and overlong replies say why.
        #expect(FloatTodoOwnerEdits.answer("nope", reply: "x", store: store, live: [], now: now).failure == .notFound)
        let long = String(repeating: "a", count: FloatTodoRules.maxNote + 1)
        #expect(FloatTodoOwnerEdits.answer(todo.id, reply: long, store: store, live: [], now: now).failure == .tooLong(limit: FloatTodoRules.maxNote))
    }
}

/// The owner-edit queue is consumed only when the line was really typed into the pane.
@MainActor
struct FloatTodoDeliveryKeepTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func store() throws -> (FloatTodoStore, FloatTodo) {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("floatterm-keep-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("todos.json")
        let store = FloatTodoStore(file: file)
        let todo = try FloatTodoOwnerEdits.add("전달할 일", store: store, live: [], now: now).get().todo
        return (store, todo)
    }

    @Test func aFailedTypeLeavesTheQueueAndTheTodoUndelivered() throws {
        let (store, todo) = try store()
        var typed: [String] = []
        let delivered = FloatTodoDeliveryController.deliver(target: FloatTodoDelivery.controllerTarget, paneID: "pane-1",
                                                            store: store, now: now.addingTimeInterval(5)) { text in
            typed.append(text)
            return false
        }
        #expect(!delivered)
        #expect(typed.count == 1)
        #expect(store.isPending(todoID: todo.id))
        #expect(store.todo(id: todo.id)?.deliveredAt == nil)
        // Typed on the next try: consumed and stamped once.
        let later = now.addingTimeInterval(10)
        #expect(FloatTodoDeliveryController.deliver(target: FloatTodoDelivery.controllerTarget, paneID: "pane-1",
                                                    store: store, now: later) { _ in true })
        #expect(!store.isPending(todoID: todo.id))
        #expect(store.todo(id: todo.id)?.deliveredAt == later)
    }

    @Test func aNewerEditQueuedMeanwhileWinsOverThePutBackOne() throws {
        let (store, todo) = try store()
        let target = FloatTodoDelivery.controllerTarget
        let entry = try #require(store.take(target: target, now: now))
        #expect(store.enqueue(target: target, todoID: todo.id, text: "newer", now: now))
        #expect(store.putBack(entry, stampedAt: now))
        let queued = try #require(store.pending.first { $0.target == target })
        #expect(queued.items.map(\.text) == ["newer"])
    }
}

/// The memory editor stays open until `mem` exits 0.
@MainActor
struct FloatMemoryEditKeepTests {
    private let row = FloatMemoryRow(["id": 7, "text": "옛 기억", "scope": "app", "kind": "rule"])!

    @Test func aFailedSaveReportsTheExitCode() {
        let saved = FloatMemoryCLI.runner
        defer { FloatMemoryCLI.runner = saved }
        var calls: [[String]] = []
        FloatMemoryCLI.runner = { args, _, _, done in
            calls.append(args)
            done?(3, Data())
        }
        var result: FloatMemoryEditResult?
        FloatMemoryModel.submitEdit(row, text: "새 기억") { result = $0 }
        #expect(result == .failed(code: 3))
        #expect(result?.status == "저장 실패 (mem 3). 적은 내용은 그대로 있어요.")
        #expect(calls.first?.first == "add")
        FloatMemoryCLI.runner = { _, _, _, done in done?(0, Data()) }
        FloatMemoryModel.submitEdit(row, text: "새 기억") { result = $0 }
        #expect(result == .saved)
        // Nothing to save: nothing runs, the editor may close.
        calls = []
        FloatMemoryModel.submitEdit(row, text: " 옛 기억 ") { result = $0 }
        #expect(result == .unchanged)
    }

    @Test func savingSettingsSendsTheOwnerToken() {
        let saved = FloatMemoryCLI.runner
        defer { FloatMemoryCLI.runner = saved }
        var calls: [([String], Bool)] = []
        FloatMemoryCLI.runner = { args, _, ownerToken, _ in calls.append((args, ownerToken)) }
        FloatMemoryModel().saveConfig()
        #expect(calls.count == 1)
        #expect(calls.first?.0.first == "config")
        #expect(calls.first?.1 == true)   // recall_k / bundle_window_sec are owner keys
    }
}

/// Secret fields keep the value until it is saved or verified; nothing secret reaches a log.
struct FloatSecretFieldKeepTests {
    static let key = "sk-test-KEEP-0000000000000000"

    @Test func theTaggerKeyStaysWhenItCannotBeSaved() {
        let failed = FloatTaggerSource.applyExternal(urlDraft: "https://tagger.example.test", keyDraft: Self.key,
                                                     keyStored: false, saveKey: { _ in false })
        #expect(!failed.saved)
        #expect(failed.keyDraft == Self.key)
        #expect(failed.note == "API 키를 저장하지 못했어요 (한 줄로 된 키만 돼요). 입력한 키는 그대로 있어요.")
        #expect(!failed.note.contains(Self.key))
        // A bad address keeps the typed key too.
        let badURL = FloatTaggerSource.applyExternal(urlDraft: "http://tagger.example.test", keyDraft: Self.key,
                                                     keyStored: false, saveKey: { _ in true })
        #expect(!badURL.saved)
        #expect(badURL.keyDraft == Self.key)
        // Saved: the field is cleared.
        var stored: String?
        let ok = FloatTaggerSource.applyExternal(urlDraft: "https://tagger.example.test", keyDraft: Self.key,
                                                 keyStored: false, saveKey: { stored = $0; return true })
        #expect(ok.saved && ok.keyStored)
        #expect(ok.keyDraft.isEmpty)
        #expect(stored == Self.key)
        #expect(ok.url == "https://tagger.example.test")
    }

    @Test func theBotTokenIsClearedOnlyOnceItIsStored() {
        let token = FloatOwnerBotFilterTests.token
        #expect(FloatOwnerBotText.tokenDraft(token, after: .checking) == token)
        #expect(FloatOwnerBotText.tokenDraft(token, after: .failed("텔레그램이 봇 토큰을 거부했어")) == token)
        #expect(FloatOwnerBotText.tokenDraft(token, after: .off) == token)
        #expect(FloatOwnerBotText.tokenDraft(token, after: .waitingForStart(bot: "b", code: "K7P2QX9M")) == "")
        #expect(FloatOwnerBotText.tokenDraft(token, after: .connected(bot: "b")) == "")
    }

    @Test func aPastedClaudeTokenIsKeptWhenItCannotBeStored() {
        let token = "sk-ant-oat01-" + String(repeating: "A", count: 90)
        #expect(FloatTokenPasteSheet.submit("nope", save: { _ in true }) == .retry(message: FloatTokenPasteSheet.formatMessage, keep: "nope"))
        #expect(FloatTokenPasteSheet.submit(token, save: { _ in false }) == .retry(message: FloatTokenPasteSheet.storeMessage, keep: token))
        #expect(FloatTokenPasteSheet.submit(token, save: { _ in true }) == .saved)
        #expect(!FloatTokenPasteSheet.storeMessage.contains("sk-ant"))
    }
}

extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
