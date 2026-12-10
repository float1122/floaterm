import AppKit
import Combine
import SwiftUI

/// Why an owner edit typed in the to-do window was not saved. The text stays in its field.
enum FloatTodoInputError: Error, Equatable {
    case empty
    case tooLong(limit: Int)
    case notFound
    case saveFailed

    /// Shown under the field. Empty input needs no message.
    var message: String {
        switch self {
        case .empty: ""
        case .tooLong(let limit): "\(limit)자를 넘어서 저장 안 했어요."
        case .notFound: "그 할 일을 찾지 못했어요. 적은 내용은 그대로 있어요."
        case .saveFailed: "저장하지 못했어요. 적은 내용은 그대로 있어요."
        }
    }

    var kind: String {
        switch self {
        case .empty: "empty"
        case .tooLong: "too_long"
        case .notFound: "not_found"
        case .saveFailed: "save_failed"
        }
    }

    /// What the field holds after a submit: emptied only when it was saved (`error` nil). Pure.
    static func draft(_ draft: String, after error: FloatTodoInputError?) -> String {
        error == nil ? "" : draft
    }
}

/// The owner's edits from the to-do window, against a given store (tested without the window).
@MainActor
enum FloatTodoOwnerEdits {
    struct Saved: Equatable {
        let todo: FloatTodo
        /// False when the line for the controller could not be queued (the to-do itself is saved).
        let queued: Bool
    }

    static func add(_ raw: String, store: FloatTodoStore, live: [FloatLiveSession], now: Date,
                    recorder: FloatTodoTools.Recorder = FloatTodoTools.recordEvent) -> Result<Saved, FloatTodoInputError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard let title = FloatTodoRules.validTitle(raw) else { return .failure(.tooLong(limit: FloatTodoRules.maxTitle)) }
        let todo = FloatTodoRules.make(title: title, assignee: nil, source: "직접 입력", by: .owner, now: now)
        guard store.add(todo) else { return .failure(.saveFailed) }
        let queued = FloatTodoTools.ownerAdded(todo, store: store, live: live, now: now, recorder: recorder)
        return .success(Saved(todo: todo, queued: queued))
    }

    /// The owner's answer: stored as ownerReply, status back to the assignee's flow, logged as todo_owner_reply.
    static func answer(_ id: String, reply raw: String, store: FloatTodoStore, live: [FloatLiveSession],
                       now: Date) -> Result<Saved, FloatTodoInputError> {
        guard let reply = FloatTodoRules.validText(raw, limit: FloatTodoRules.maxNote) else {
            return .failure(.tooLong(limit: FloatTodoRules.maxNote))
        }
        guard !reply.isEmpty else { return .failure(.empty) }
        guard let current = store.todo(id: id) else { return .failure(.notFound) }
        let next = FloatTodoRules.answer(current, reply: reply, now: now)
        guard store.replace(next) else { return .failure(.saveFailed) }
        FloatTodoTools.recordEvents(old: current, new: next, by: .owner, live: live, now: now)
        FloatTodoTools.recordOwnerReply(next, live: live, now: now)
        let queued = deliver("답 보내기", next, reply: reply, store: store, now: now)
        return .success(Saved(todo: next, queued: queued))
    }

    /// Queues one line about an owner edit for the controller (and the owning session). False when
    /// a queue could not be saved; that is recorded as todo_enqueue_failed (target and id only).
    @discardableResult
    static func deliver(_ action: String, _ todo: FloatTodo, reply: String? = nil, store: FloatTodoStore, now: Date) -> Bool {
        FloatTodoDelivery.enqueueOwnerEdit(action, todo, reply: reply, store: store, now: now)
    }

    /// "send failed, text kept": the kind and the to-do id, never the text.
    static func recordKept(_ error: FloatTodoInputError, field: String, todoID: String?) {
        guard error != .empty else { return }
        var fields: [String: Any] = ["field": field, "kind": error.kind]
        if let todoID { fields["todo"] = todoID }
        FloatEvents.record("todo_input_kept", paneID: "", fields: fields)
    }
}

/// Main-thread model behind the to-do window. Every change goes through the pure rules,
/// is saved by the store, and is logged to the event feed.
@MainActor
final class FloatTodoModel: ObservableObject {
    @Published private(set) var todos: [FloatTodo] = []
    /// Finished to-dos from the archive, newest finished first (the 「완료(보관)」 tab).
    @Published private(set) var archived: [FloatTodo] = []
    @Published private(set) var live: [FloatLiveSession] = []
    /// Outside assistants a to-do can be handed to: the internet apps that have todo_list.
    @Published private(set) var agents: [FloatTodoAgent] = []
    /// Set when an edit was saved but its line for the controller could not be queued.
    @Published private(set) var deliveryError: String?

    private let store: FloatTodoStore
    private var cancellables = Set<AnyCancellable>()

    init(store: FloatTodoStore = .shared) {
        self.store = store
        todos = store.todos
        archived = store.archived
        live = FloatTodoSessions.live()
        agents = FloatTerm.isUnitTestHost ? [] : FloatTodoAgent.list(FloatAPIAppStore.shared.apps)
        let monitor = FloatUsageMonitor.shared
        monitor.$byPane.combineLatest(monitor.$states)
            .sink { [weak self] _, _ in self?.refreshLive() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: FloatTodoStore.didChange)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &cancellables)
    }

    func refreshLive() {
        live = FloatTodoSessions.live()
        let found = FloatTerm.isUnitTestHost ? [] : FloatTodoAgent.list(FloatAPIAppStore.shared.apps)
        if found != agents { agents = found }
    }

    /// True while an owner edit to this to-do still waits for the controller pane.
    func isWaitingForDelivery(_ id: String) -> Bool {
        store.isPending(todoID: id)
    }

    /// Queues one line about an owner edit for the controller (and the owning session). Sent when the pane can take it.
    private func deliver(_ action: String, _ todo: FloatTodo, reply: String? = nil) {
        noteQueued(FloatTodoOwnerEdits.deliver(action, todo, reply: reply, store: store, now: Date()))
    }

    private func noteQueued(_ queued: Bool) {
        deliveryError = queued ? nil : "저장은 했지만 컨트롤러 전달 대기열에 넣지 못했어요."
    }

    /// Adds a to-do from the field. nil on success (clear the field); otherwise why, and the text stays.
    @discardableResult
    func add(_ raw: String) -> FloatTodoInputError? {
        switch FloatTodoOwnerEdits.add(raw, store: store, live: live, now: Date()) {
        case .success(let saved):
            noteQueued(saved.queued)
            reload()
            return nil
        case .failure(let error):
            FloatTodoOwnerEdits.recordKept(error, field: "new", todoID: nil)
            return error
        }
    }

    func setStatus(_ id: String, _ status: FloatTodoStatus) {
        change(id) { FloatTodoRules.setStatus($0, to: status, by: .owner, now: Date()) }
    }

    func toggleDone(_ id: String) {
        change(id) { $0.status == .done
            ? FloatTodoRules.setStatus($0, to: .todo, by: .owner, now: Date())
            : FloatTodoRules.setStatus($0, to: .done, by: .owner, now: Date()) }
    }

    func setAssignee(_ id: String, _ assignee: FloatTodoAssignee?) {
        change(id) { FloatTodoRules.setAssignee($0, to: assignee, by: .owner, now: Date()) }
    }

    /// Saves the detail and note text the owner typed in a row.
    func setText(_ id: String, detail: String, note: String) {
        guard let detail = FloatTodoRules.validText(detail, limit: FloatTodoRules.maxDetail),
              let note = FloatTodoRules.validText(note, limit: FloatTodoRules.maxNote) else { return }
        change(id) { todo in
            let next = FloatTodoRules.setDetail(todo, to: detail, by: .owner, now: Date())
            return FloatTodoRules.setNote(next, to: note, by: .owner, now: Date())
        }
    }

    /// Soft-deletes a to-do. The controller can restore it (todo_restore).
    func delete(_ id: String) {
        guard let current = store.todo(id: id), store.delete(id: id) else { return }
        FloatTodoTools.recordLifecycle("todo_deleted", todo: current, by: .owner, live: live, now: Date())
        deliver("삭제", current)
        reload()
    }

    /// Sends the owner's answer: stored as ownerReply, status back to the assignee's flow, logged as todo_owner_reply.
    /// nil on success (clear the field); otherwise why, and the text stays.
    @discardableResult
    func answer(_ id: String, reply raw: String) -> FloatTodoInputError? {
        switch FloatTodoOwnerEdits.answer(id, reply: raw, store: store, live: live, now: Date()) {
        case .success(let saved):
            noteQueued(saved.queued)
            reload()
            return nil
        case .failure(let error):
            FloatTodoOwnerEdits.recordKept(error, field: "reply", todoID: id)
            return error
        }
    }

    private func change(_ id: String, _ transform: (FloatTodo) -> FloatTodo) {
        guard let current = store.todo(id: id) else { return }
        let next = transform(current)
        guard next != current, store.replace(next) else { return }
        deliver(FloatTodoDelivery.summary(old: current, new: next), next)
        FloatTodoTools.recordEvents(old: current, new: next, by: .owner, live: live, now: Date())
        reload()
    }

    private func reload() {
        todos = store.todos
        archived = store.archived
    }
}

/// The to-do window: its own window, opened from the Window menu (⌥⌘T). Remembers its frame.
final class FloatTodoWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: FloatTodoWindowController?
    static let title = "할 일 목록"
    static let frameAutosaveName = "FloatTodoWindow"

    private let model = FloatTodoModel()

    /// ⌥⌘T: shows the window, or hides it when it is already on screen. One instance only.
    static func toggle() {
        if let window = shared?.window, window.isVisible {
            window.orderOut(nil)
        } else {
            show()
        }
    }

    static func show() {
        let controller = shared ?? FloatTodoWindowController()
        shared = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// True while the window is on screen.
    static var isShown: Bool {
        shared?.window?.isVisible ?? false
    }

    private init() {
        let window = FloatEditingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.title = FloatTodoWindowController.title
        window.isReleasedWhenClosed = false
        // Its own window, never a tab of a terminal window: AppKit auto-tabs new windows when the
        // user prefers tabs, so opt out explicitly. Listed in the Window menu like any window.
        window.tabbingMode = .disallowed
        window.isExcludedFromWindowsMenu = false
        window.contentMinSize = NSSize(width: 380, height: 420)
        // Center first: setFrameAutosaveName restores the saved frame when there is one and
        // would otherwise be overridden by a later center().
        window.center()
        window.setFrameAutosaveName(FloatTodoWindowController.frameAutosaveName)
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: FloatTodoRoot(model: model))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

private struct FloatTodoRoot: View {
    @ObservedObject var model: FloatTodoModel
    @State private var draft = ""
    @State private var draftError: String?
    @State private var showDone = false
    @State private var tab = Tab.open
    @State private var archiveQuery = ""

    /// 「열린 것」 and 「완료(보관)」: finished to-dos live apart from the open list.
    enum Tab: Hashable {
        case open, archive
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text("열린 것 · \(model.todos.count)").tag(Tab.open)
                Text("완료(보관) · \(model.archived.count)").tag(Tab.archive)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding([.horizontal, .top], 12)
            if tab == .open {
                TextField("할 일을 쓰고 엔터", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 14))
                    .padding(12)
                    .onSubmit {
                        let error = model.add(draft)
                        draft = FloatTodoInputError.draft(draft, after: error)
                        draftError = error.map(\.message).flatMap { $0.isEmpty ? nil : $0 }
                    }
                    .onChange(of: draft) { _ in draftError = nil }
                if let message = draftError ?? model.deliveryError {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                }
            } else {
                TextField("완료된 할 일 찾기", text: $archiveQuery)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 14))
                    .padding(12)
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16, pinnedViews: []) {
                    if tab == .open {
                        openList
                    } else {
                        archiveList
                    }
                }
                .padding(16)
            }
        }
        .frame(minWidth: 380, minHeight: 420)
    }

    @ViewBuilder private var openList: some View {
        ForEach(FloatTodoRules.groups(model.todos).filter { !$0.todos.isEmpty }) { group in
            if group.status == .done {
                doneSection(group.todos)
            } else {
                section(group.status, group.todos)
            }
        }
        if model.todos.isEmpty {
            Text("할 일이 없어. 위에 쓰고 엔터 치면 올라가.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 40)
        }
    }

    @ViewBuilder private var archiveList: some View {
        let rows = FloatTodoRules.matching(model.archived, query: archiveQuery)
        ForEach(rows) { todo in
            FloatTodoRowView(model: model, todo: todo)
        }
        if rows.isEmpty {
            Text(model.archived.isEmpty ? "완료된 할 일이 아직 없어." : "찾는 할 일이 없어.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 40)
        }
    }

    private func section(_ status: FloatTodoStatus, _ todos: [FloatTodo]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(status.label) · \(todos.count)")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            ForEach(todos) { todo in
                FloatTodoRowView(model: model, todo: todo)
            }
        }
    }

    private func doneSection(_ todos: [FloatTodo]) -> some View {
        DisclosureGroup(isExpanded: $showDone) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(todos) { todo in
                    FloatTodoRowView(model: model, todo: todo)
                }
            }
            .padding(.top, 6)
        } label: {
            Text("완료 · \(todos.count)")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }
}

private struct FloatTodoRowView: View {
    @ObservedObject var model: FloatTodoModel
    let todo: FloatTodo
    @State private var expanded = false
    @State private var detailDraft = ""
    @State private var noteDraft = ""
    @State private var replyDraft = ""
    @State private var replyError: String?
    @State private var confirmDelete = false

    /// The assignee's live pane: a session by ID, or the controller pane for "controller" (drives the busy dot).
    private var sessionLive: FloatLiveSession? {
        FloatTodoSessions.liveSession(for: todo.assignee, live: model.live)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Button {
                    model.toggleDone(todo.id)
                } label: {
                    Image(systemName: todo.status == .done ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16))
                        .foregroundStyle(todo.status == .done ? Color.green : Color.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(todo.status == .done ? "완료 취소" : "완료 표시")

                VStack(alignment: .leading, spacing: 3) {
                    Text(todo.title)
                        .font(.system(size: 13))
                        .strikethrough(todo.status == .done)
                        .foregroundStyle(todo.status == .done ? .secondary : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !todo.note.isEmpty {
                        Text(todo.note)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let reply = todo.ownerReply, !reply.isEmpty {
                        Text("오너 답: \(reply)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if todo.status == .done, let doneAt = todo.doneAt {
                        Text("완료 \(doneAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Button {
                    expanded.toggle()
                } label: {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "접기" : "자세히")
            }
            HStack(spacing: 8) {
                Picker("담당", selection: assigneeBinding) {
                    Text("컨트롤러").tag(FloatTodoAssignee.controller as FloatTodoAssignee?)
                    Text("오너").tag(FloatTodoAssignee.owner as FloatTodoAssignee?)
                    ForEach(model.live, id: \.sessionID) { session in
                        Text(FloatTodoLabels.sessionLabel(session, controllerPaneID: FloatController.paneID))
                            .tag(FloatTodoAssignee.session(session.sessionID) as FloatTodoAssignee?)
                    }
                    if case .session(let id) = todo.assignee, sessionLive == nil {
                        Text("종료된 세션 (\(id.prefix(8)))").tag(todo.assignee)
                    }
                    ForEach(model.agents, id: \.id) { agent in
                        Text("비서: \(agent.name)").tag(FloatTodoAssignee.agent(agent.id) as FloatTodoAssignee?)
                    }
                    if case .agent(let id) = todo.assignee, !model.agents.contains(where: { $0.id == id }) {
                        Text(FloatTodoAssignee.agentName(id, apps: [])).tag(todo.assignee)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 180)
                if todo.assignee == .owner {
                    Text("오너가 직접")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange.opacity(0.18)))
                }
                if let sessionLive {
                    Circle()
                        .fill(sessionLive.busy ? Color.orange : Color.green)
                        .frame(width: 8, height: 8)
                        .accessibilityLabel(sessionLive.busy ? "작업 중" : "쉬는 중")
                }
                Spacer(minLength: 0)
                Picker("상태", selection: statusBinding) {
                    ForEach(FloatTodoStatus.allCases, id: \.self) { status in
                        Text(status.label).tag(status)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 110)
            }
            .padding(.leading, 24)
            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    if let deliveredAt = todo.deliveredAt {
                        Text("컨트롤러에 전달됨 \(deliveredAt.formatted(date: .omitted, time: .shortened))")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    } else if model.isWaitingForDelivery(todo.id) {
                        Text("전달 대기 중 (컨트롤러가 쉬면 보내)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    TextField("자세히", text: $detailDraft, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(2...8)
                    TextField("진행 메모 (결과 한 줄, 커밋 SHA 등)", text: $noteDraft)
                        .textFieldStyle(.roundedBorder)
                    HStack(spacing: 6) {
                        TextField("오너 답 (한 줄, 보내면 담당에게 돌아가)", text: $replyDraft)
                            .textFieldStyle(.roundedBorder)
                        Button("보내기") {
                            let error = model.answer(todo.id, reply: replyDraft)
                            replyDraft = FloatTodoInputError.draft(replyDraft, after: error)
                            replyError = error.map(\.message).flatMap { $0.isEmpty ? nil : $0 }
                        }
                        .disabled(replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if let replyError {
                        Text(replyError)
                            .font(.system(size: 10))
                            .foregroundStyle(Color.red)
                    }
                    HStack {
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Image(systemName: "trash")
                        }
                        .accessibilityLabel("삭제")
                        Spacer()
                        Button("저장") {
                            model.setText(todo.id, detail: detailDraft, note: noteDraft)
                        }
                        .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(.leading, 24)
                .onAppear {
                    detailDraft = todo.detail
                    noteDraft = todo.note
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
        .contextMenu {
            Button("삭제", role: .destructive) { confirmDelete = true }
        }
        .confirmationDialog("이 할 일을 지울까? 컨트롤러가 복구할 수 있어.", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("삭제", role: .destructive) { model.delete(todo.id) }
            Button("취소", role: .cancel) {}
        }
    }

    private var assigneeBinding: Binding<FloatTodoAssignee?> {
        Binding(
            get: { todo.assignee },
            set: { model.setAssignee(todo.id, $0) })
    }

    private var statusBinding: Binding<FloatTodoStatus> {
        Binding(
            get: { todo.status },
            set: { model.setStatus(todo.id, $0) })
    }
}
