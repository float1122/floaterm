import Foundation

/// Who made a to-do change. Mac UI and authenticated phone owner edits share "오너(UI)" attribution.
/// Anything a session does (its MCP tools) carries that session's name, so a session can never
/// pass itself off as the owner.
enum FloatTodoAuthor: Equatable {
    case ownerUI
    case session(String)

    var label: String {
        switch self {
        case .ownerUI: "오너(UI)"
        case .session(let name): "세션 \(FloatTodoDelivery.cleanName(name, limit: 40))"
        }
    }
}

/// Owner edits in the to-do window go to the controller pane as one input line. A to-do held by a
/// session also goes to that session's pane. Lines wait in the store's queue until the pane can take
/// input (the same gate as pane_send_text), so a busy pane never gets text mid-turn.
///
/// The line is data, not an instruction: a fixed header names the author, and every value
/// (title, note, reply) is quoted, escaped and stripped of control characters, so a title cannot
/// break out of its field or smuggle in a line break or an escape sequence.
enum FloatTodoDelivery {
    static let controllerTarget = "controller"
    static let sessionPrefix = "session:"
    static let headerTag = "Floaterm 할 일 알림"
    /// Hard cap on one line, in characters (the owner's limit for pane input).
    static let lineLimit = 300
    static let titleLimit = 80
    static let noteLimit = 120
    static let replyLimit = 150
    static let joiner = " | "

    static func sessionTarget(_ sessionID: String) -> String {
        sessionPrefix + sessionID
    }

    /// Queues to notify: the controller always; the owning session too when a session holds the to-do.
    static func targets(for assignee: FloatTodoAssignee?) -> [String] {
        switch FloatTodoRules.resolved(assignee) {
        case .session(let id): [controllerTarget, sessionTarget(id)]
        // An assistant's to-do is never typed into a pane: the app reads it with todo_list.
        case .controller, .owner, .agent: [controllerTarget]
        }
    }

    /// Queues authenticated owner edits through the same targets and line format on Mac and mobile.
    @discardableResult
    static func enqueueOwnerEdit(_ action: String, _ todo: FloatTodo, reply: String? = nil,
                                 store: FloatTodoStore, now: Date,
                                 recorder: FloatTodoTools.Recorder = FloatTodoTools.recordEvent) -> Bool {
        // A peer's or an app's to-do is never typed into a pane, also when it is already gone from the list
        // (a delete), where the store can no longer tell whose it was (review M-A3).
        if todo.createdBy.isUntrusted { return true }
        let text = line(author: .ownerUI, action: action, todo: todo, reply: reply)
        var ok = true
        for target in targets(for: todo.assignee) where !store.enqueue(target: target, todoID: todo.id, text: text, now: now) {
            ok = false
            recorder("todo_enqueue_failed", "", ["target": target, "todo": todo.id], now)
        }
        return ok
    }

    /// Who a to-do is with (the assignee, not the author).
    static func assigneeWord(_ assignee: FloatTodoAssignee?) -> String {
        switch FloatTodoRules.resolved(assignee) {
        case .owner: "오너"
        case .controller: "컨트롤러"
        case .session: "세션"
        case .agent(let id): FloatTodoAssignee.agentName(id)
        }
    }

    /// What an edit changed, in Korean. "추가" for a new to-do; "수정" when nothing else applies.
    static func summary(old: FloatTodo?, new: FloatTodo) -> String {
        guard let old else { return "추가" }
        var parts: [String] = []
        if old.title != new.title { parts.append("제목 수정") }
        if old.assignee != new.assignee { parts.append("담당 변경 → \(assigneeWord(new.assignee))") }
        if old.status != new.status { parts.append("상태 변경: \(new.status.label)") }
        if old.detail != new.detail { parts.append("상세 수정") }
        return parts.isEmpty ? "수정" : parts.joined(separator: " · ")
    }

    /// `[FloatTerm 할 일 알림 · 작성: <author>] 동작="…" 제목="…" 상태=… 담당=… id=… 메모="…" 답="…"`
    static func line(author: FloatTodoAuthor, action: String, todo: FloatTodo, reply: String? = nil) -> String {
        var fields = [
            "[\(headerTag) · 작성: \(author.label)]",
            "동작=\(quoted(action, limit: 20))",
            // An untrusted to-do's title is someone else's text, so it carries their untrusted head.
            "제목=\(quoted(todo.createdBy.isUntrusted ? FloatPeerWrap.listedTitle(todo.title, source: todo.source) : todo.title, limit: titleLimit))",
            "상태=\(todo.status.label)",
            "담당=\(assigneeWord(todo.assignee))",
            "id=\(todo.id.prefix(8))",
        ]
        if !todo.note.isEmpty {
            fields.append("메모=\(quoted(todo.note, limit: noteLimit))")
        }
        if let reply, !reply.isEmpty {
            fields.append("답=\(quoted(reply, limit: replyLimit))")
        }
        return sanitize(fields.joined(separator: " "))
    }

    /// The queued texts of one target, joined into one input line (still capped at `lineLimit`).
    static func joined(_ items: [FloatTodoPendingItem]) -> String {
        sanitize(items.map(\.text).joined(separator: joiner))
    }

    /// A value as a quoted, escaped field: control and invisible characters become spaces, the text is
    /// cut to `limit` before escaping (so no escape is ever cut in half), then `\` and `"` are escaped.
    static func quoted(_ raw: String, limit: Int) -> String {
        let flat = String(stripped(raw).prefix(limit))
        let escaped = flat
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// A short plain name (session titles): brackets and quotes are removed so it cannot close a field.
    static func cleanName(_ raw: String, limit: Int) -> String {
        let plain = stripped(raw).map { "[]\"\\:·".contains($0) ? " " : $0 }
        let text = String(plain).trimmingCharacters(in: .whitespaces)
        return String(text.prefix(limit))
    }

    /// One plain input line: control, bidi and invisible characters become spaces; at most `lineLimit` characters.
    static func sanitize(_ raw: String) -> String {
        String(stripped(raw).prefix(lineLimit))
    }

    /// Every unsafe scalar (line breaks, C0/C1 controls, ESC, bidi, zero-width, tag characters) becomes a space;
    /// U+FE0F right after an emoji base is kept (the same context rule as pane_send_text).
    private static func stripped(_ raw: String) -> String {
        FloatInvisibleScalars.withPrevious(raw).reduce(into: "") { text, pair in
            text.unicodeScalars.append(FloatNudgeGate.isUnsafe(pair.scalar, after: pair.previous) ? " " : pair.scalar)
        }
    }

    /// The pane a target lands in: the controller pane, or the pane running the session. nil when there is none.
    static func paneID(for target: String, live: [FloatLiveSession], controllerPaneID: String?) -> String? {
        if target == controllerTarget { return controllerPaneID }
        guard target.hasPrefix(sessionPrefix) else { return nil }
        let sessionID = String(target.dropFirst(sessionPrefix.count))
        return live.first { $0.sessionID == sessionID }?.paneID
    }

    /// The targets to type now: the queue is not empty, the pane exists and may take input.
    static func due(_ pending: [FloatTodoPending], paneFor: (String) -> String?, canTakeInput: (String) -> Bool) -> [String] {
        pending.compactMap { entry in
            guard !entry.items.isEmpty, let paneID = paneFor(entry.target), canTakeInput(paneID) else { return nil }
            return entry.target
        }
    }
}

/// Types due owner-edit queues into their panes. Main thread only; runs every few seconds while the app is up.
@MainActor
final class FloatTodoDeliveryController {
    static let shared = FloatTodoDeliveryController()
    static let tick: TimeInterval = 2

    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// Sends what can go out now. A queue is removed and stamped right before it is typed, so it never
    /// goes out twice; when typing fails it is put back, so it is never lost either.
    func tick(now: Date = Date(), store: FloatTodoStore = .shared) {
        guard !store.pending.isEmpty else { return }
        let live = FloatTodoSessions.live()
        let controllerPane = FloatController.paneID
        let ready = FloatTodoDelivery.due(
            store.pending,
            paneFor: { FloatTodoDelivery.paneID(for: $0, live: live, controllerPaneID: controllerPane) },
            canTakeInput: { FloatControllerTools.liveNudgeRefusal(paneID: $0, ignoreBackgroundShells: true) == nil })
        for target in ready {
            // No pane or surface: the queue stays as it is and is tried again on a later tick.
            guard let paneID = FloatTodoDelivery.paneID(for: target, live: live, controllerPaneID: controllerPane),
                  let surface = FloatControllerTools.surface(paneID) else { continue }
            Self.deliver(target: target, paneID: paneID, store: store, now: now) {
                FloatControllerTools.typeAndSubmit($0, to: surface)
            }
        }
    }

    /// Takes the target's queue, types it with `type`, and records todo_delivered only when typing
    /// worked. A failed type puts the queue back (todo_delivery_failed) and nothing is marked delivered.
    @discardableResult
    static func deliver(target: String, paneID: String, store: FloatTodoStore, now: Date,
                        type: (String) -> Bool) -> Bool {
        guard let entry = store.take(target: target, now: now) else { return false }
        guard type(FloatTodoDelivery.joined(entry.items)) else {
            let restored = store.putBack(entry, stampedAt: now)
            FloatEvents.record("todo_delivery_failed", paneID: paneID,
                               fields: ["target": target, "count": entry.items.count, "kind": "type_failed", "requeued": restored],
                               now: now)
            return false
        }
        FloatEvents.record("todo_delivered", paneID: paneID, fields: ["target": target, "count": entry.items.count], now: now)
        return true
    }
}
