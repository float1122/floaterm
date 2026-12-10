import Foundation
import OSLog

/// Who a to-do is handed to. A session is keyed by its sessionID, never by name:
/// names change when the account changes, so the name is resolved live for display.
enum FloatTodoAssignee: Equatable, Hashable {
    case controller
    case session(String)
    /// The owner does this himself. Not handed to any pane.
    case owner
    /// An outside AI assistant: the internet app with this ID (8 hex). Never typed into a pane; the app reads it
    /// with todo_list (docs/floaterm/API.md "외부 AI 비서 연결").
    case agent(String)

    static let sessionPrefix = "session:"
    /// Typed "agent:<app id>", stored "session:agent:<app id>": a build without assistants still loads the file
    /// (the to-do shows as an ended session). Real session IDs are UUIDs and never start with "agent:".
    static let agentPrefix = "agent:"
    static let storedAgentPrefix = sessionPrefix + agentPrefix

    /// Stored form: "controller", "owner", "session:<sessionID>" or "session:agent:<app id>".
    var stored: String {
        switch self {
        case .controller: "controller"
        case .owner: "owner"
        case .session(let id): Self.sessionPrefix + id
        case .agent(let id): Self.storedAgentPrefix + id
        }
    }

    /// Reads the stored form; also takes the typed form "agent:<app id>".
    init?(stored: String) {
        if stored == "controller" {
            self = .controller
        } else if stored == "owner" {
            self = .owner
        } else if stored.hasPrefix(Self.storedAgentPrefix) || stored.hasPrefix(Self.agentPrefix) {
            let id = String(stored.dropFirst(stored.hasPrefix(Self.storedAgentPrefix) ? Self.storedAgentPrefix.count : Self.agentPrefix.count))
            guard FloatAPIAppStore.isHex8(id) else { return nil }
            self = .agent(id)
        } else if stored.hasPrefix(Self.sessionPrefix), stored.count > Self.sessionPrefix.count {
            self = .session(String(stored.dropFirst(Self.sessionPrefix.count)))
        } else {
            return nil
        }
    }

    /// True when this is the outside assistant `appID`.
    func isAgent(_ appID: String?) -> Bool {
        guard case .agent(let mine) = self, let appID else { return false }
        return mine == appID
    }

    /// What to show for an assistant: its connected app's name, or the ID once the app is gone.
    /// `apps` nil: the connected apps (none in the unit-test host, which must not touch the Keychain key).
    static func agentName(_ id: String, apps: [FloatAPIApp]? = nil) -> String {
        let list = apps ?? (FloatTerm.isUnitTestHost ? [] : FloatAPIAppStore.shared.apps)
        guard let app = list.first(where: { $0.id == id }) else { return "외부 비서 (\(id))" }
        let name = FloatTodoDelivery.cleanName(app.name, limit: 40)
        return name.isEmpty ? "외부 비서 (\(id))" : name
    }
}

extension FloatTodoAssignee: Codable {
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let value = FloatTodoAssignee(stored: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad assignee"))
        }
        self = value
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(stored)
    }
}

enum FloatTodoStatus: String, Codable, CaseIterable, Equatable {
    case todo
    case assigned
    case inProgress = "in_progress"
    case blocked
    case done

    /// Order and labels of the window's groups.
    static let groupOrder: [FloatTodoStatus] = [.inProgress, .assigned, .todo, .blocked, .done]

    var label: String {
        switch self {
        case .todo: "할 일"
        case .assigned: "맡김"
        case .inProgress: "진행 중"
        case .blocked: "막힘"
        case .done: "완료"
        }
    }
}

/// Who changed a to-do. Every change is recorded with its actor.
enum FloatTodoActor: String, Codable, Equatable {
    case owner
    case controller
    case session
    /// Made from a request another (paired) Floaterm sent. Untrusted: never typed into a pane, never kept in memory.
    case peer
    /// Made by an app of the local API. Untrusted like `peer`: shown wrapped, never typed into a pane, never kept
    /// in memory.
    case app

    /// Untrusted makers: their text is shown wrapped and never reaches a pane or memory.
    var isUntrusted: Bool { self == .peer || self == .app }

    /// Older builds know only the first four values and drop the whole to-do file on an unknown one, so `app` is
    /// stored as "peer" (which they already treat as untrusted); FloatTodo keeps `fromApp` next to it to restore it.
    /// An unknown stored value reads as `peer`, the untrusted fallback.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = FloatTodoActor(rawValue: raw) ?? .peer
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(self == .app ? FloatTodoActor.peer.rawValue : rawValue)
    }
}

/// One entry of a to-do's history: what changed, from what, to what, by whom.
struct FloatTodoChange: Codable, Equatable {
    let at: Date
    let by: FloatTodoActor
    let field: String
    let from: String?
    let to: String?
}

struct FloatTodo: Codable, Equatable, Identifiable {
    let id: String
    var title: String
    var detail: String
    var status: FloatTodoStatus
    var assignee: FloatTodoAssignee?
    let createdBy: FloatTodoActor
    var source: String?
    let createdAt: Date
    var updatedAt: Date
    var doneAt: Date?
    var note: String
    /// Device-scoped mobile creation ID, persisted for idempotent retries.
    var mobileClientID: String? = nil
    /// Original redacted mobile response, saved atomically with its creation ID.
    var mobileReceipt: Data? = nil
    /// The owner's answer to the assignee, sent with the reply button. Nil until the owner answers.
    var ownerReply: String? = nil
    /// When the controller last got a line about this to-do from an owner edit. Nil until delivered.
    var deliveredAt: Date? = nil
    var history: [FloatTodoChange]
    /// True when an app of the local API made it: `createdBy` is stored as "peer" for older builds and read back
    /// as `app` (see FloatTodoActor).
    var fromApp: Bool? = nil
    /// The local-API app that made it (its id): only that app may change, delete or restore it.
    var appID: String? = nil
    /// An assistant's answer: the id of the to-do handed to it that this one answers (a link only).
    var replyTo: String? = nil
}

extension FloatTodo {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        detail = try c.decode(String.self, forKey: .detail)
        status = try c.decode(FloatTodoStatus.self, forKey: .status)
        assignee = try c.decodeIfPresent(FloatTodoAssignee.self, forKey: .assignee)
        fromApp = try c.decodeIfPresent(Bool.self, forKey: .fromApp)
        let actor = try c.decode(FloatTodoActor.self, forKey: .createdBy)
        createdBy = actor == .peer && fromApp == true ? .app : actor
        source = try c.decodeIfPresent(String.self, forKey: .source)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        doneAt = try c.decodeIfPresent(Date.self, forKey: .doneAt)
        note = try c.decode(String.self, forKey: .note)
        mobileClientID = try c.decodeIfPresent(String.self, forKey: .mobileClientID)
        mobileReceipt = try c.decodeIfPresent(Data.self, forKey: .mobileReceipt)
        ownerReply = try c.decodeIfPresent(String.self, forKey: .ownerReply)
        deliveredAt = try c.decodeIfPresent(Date.self, forKey: .deliveredAt)
        history = try c.decode([FloatTodoChange].self, forKey: .history)
        appID = try c.decodeIfPresent(String.self, forKey: .appID)
        replyTo = try c.decodeIfPresent(String.self, forKey: .replyTo)
    }
}

/// One owner edit waiting to be typed into a pane. Edits to the same to-do are merged (the latest text wins).
struct FloatTodoPendingItem: Codable, Equatable {
    let todoID: String
    var text: String
    var at: Date
}

/// The queue for one target: "controller" or "session:<sessionID>".
struct FloatTodoPending: Codable, Equatable {
    let target: String
    var items: [FloatTodoPendingItem]
}

/// Legacy to-dos saved with no assignee. A title starting with "[오너]" is the owner's own work;
/// everything else goes to the controller. Status follows the assignee's flow. Applied on every
/// load, so once saved it changes nothing.
enum FloatTodoMigration {
    static let ownerPrefix = "[오너]"

    static func assignNilAssignees(_ todos: [FloatTodo]) -> [FloatTodo] {
        todos.map { todo in
            guard todo.assignee == nil else { return todo }
            var next = todo
            let who: FloatTodoAssignee = todo.title.hasPrefix(ownerPrefix) ? .owner : .controller
            next.assignee = who
            if who == .owner, next.status == .assigned {
                next.status = .todo
            } else if who == .controller, next.status == .todo {
                next.status = .assigned
            }
            return next
        }
    }
}

/// Where the to-do file keeps its contents: a version tag and the list.
struct FloatTodoFile: Codable, Equatable {
    var version: Int = 1
    var todos: [FloatTodo]
    var deleted: [FloatTodo] = []

    var pending: [FloatTodoPending] = []

    init(todos: [FloatTodo], deleted: [FloatTodo] = [], pending: [FloatTodoPending] = []) {
        self.todos = todos
        self.deleted = deleted
        self.pending = pending
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        todos = FloatTodoMigration.assignNilAssignees(try container.decode([FloatTodo].self, forKey: .todos))
        deleted = FloatTodoMigration.assignNilAssignees(try container.decodeIfPresent([FloatTodo].self, forKey: .deleted) ?? [])
        pending = try container.decodeIfPresent([FloatTodoPending].self, forKey: .pending) ?? []
    }
}

/// One group of the to-do window.
struct FloatTodoGroup: Identifiable, Equatable {
    let status: FloatTodoStatus
    let todos: [FloatTodo]
    var id: FloatTodoStatus { status }
}

/// A live Claude session the window can hand a to-do to.
struct FloatLiveSession: Equatable {
    let sessionID: String
    /// The pane title as Claude set it. May be empty; labels show "이름 없음" then.
    let name: String
    let paneID: String
    let busy: Bool
    /// Last folder name of the pane (cwd), for telling sessions apart.
    var folder: String = ""
    /// The pane's preset name (its launch preset). Primary label when set.
    var presetName: String = ""
}

/// Labels for the to-do window and the controller. The primary name is the pane's preset name;
/// without one, the cwd folder; without that, the session title. The status dot shows state, not the label.
enum FloatTodoLabels {
    /// Status glyphs Claude puts before a pane title.
    static let statusGlyphs: Set<Character> = ["✳", "◐", "◑"]
    static let controllerSuffix = "(컨트롤러)"

    static func cleanName(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = text.first, statusGlyphs.contains(first) || first.isWhitespace {
            text.removeFirst()
        }
        return text
    }

    /// Last path component of a cwd; empty for nil, empty or the root.
    static func folderName(cwd: String?) -> String {
        guard let cwd, !cwd.isEmpty else { return "" }
        let name = URL(fileURLWithPath: cwd).lastPathComponent
        return name == "/" ? "" : name
    }

    /// Preset name, else folder, else title (glyphs stripped); "이름 없음" when all are empty.
    /// The controller gets "(컨트롤러)" after it.
    static func primaryLabel(preset: String, folder: String, title: String, isController: Bool) -> String {
        let candidates = [cleanName(preset), cleanName(folder), cleanName(title)]
        let base = candidates.first { !$0.isEmpty } ?? "이름 없음"
        return isController ? "\(base) \(controllerSuffix)" : base
    }

    static func sessionLabel(_ session: FloatLiveSession, controllerPaneID: String?) -> String {
        let isController = controllerPaneID.map { session.paneID.caseInsensitiveCompare($0) == .orderedSame } ?? false
        return primaryLabel(preset: session.presetName, folder: session.folder, title: session.name, isController: isController)
    }
}

/// Pure rules for to-dos: validation, transitions, name resolution and grouping.
enum FloatTodoRules {
    static let maxTitle = 200
    static let maxDetail = 2000
    static let maxNote = 500
    static let maxHistory = 200

    static func isFixClass(_ title: String) -> Bool {
        let english = #"(?i)\b(?:fix|fixes|fixed|bug|bugfix|hotfix|regression)\b"#
        let korean = ["버그", "오류", "에러", "고침", "고쳐", "고치", "수정", "재발", "회귀"]
        return title.range(of: english, options: .regularExpression) != nil
            || korean.contains(where: { title.contains($0) })
    }

    static func doneGateRefusal(title: String, detail: String = "", note: String) -> String? {
        guard isFixClass(title) || isFixClass(detail) else { return nil }
        guard doneGateEvidence(note: note) == nil else { return nil }
        return """
            고침 계열 to-do를 done으로 바꾸려면 note에 회귀 테스트 파일 경로를 적어줘 (예: tests/test_x.py).
            테스트를 못 만드는 경우는 note에 "no-test: <공백 빼고 8자 이상인 이유>"를 적어줘.
            """
    }

    static func doneGateEvidence(note: String) -> (value: String, start: String.Index)? {
        let sourceExtensions = "swift|py|ts|tsx|js|jsx|mjs|go|rs|kt|java|dart|rb|sh"
        let testPath = #"(?i)(?:(?:^|[/\\_.-])(?:tests?|specs?)(?:[/\\_.-].*)?\.(?:\#(sourceExtensions))|(?-i:Tests?)\.swift)\z"#
        let separators = #"`"'“”‘’()[]{}<>,;:·"#
        let tokens = note.split(whereSeparator: { $0.isWhitespace || separators.contains($0) })
        if let token = tokens.first(where: { $0.range(of: testPath, options: .regularExpression) != nil }) {
            return (String(token), token.startIndex)
        }

        let exceptionFlag = #"(?<![\w-])no-test:"#
        if let flag = note.range(of: exceptionFlag, options: .regularExpression),
           note[flag.upperBound...].filter({ !$0.isWhitespace }).count >= 8 {
            return ("no-test", flag.lowerBound)
        }
        return nil
    }

    /// Keeps only the path portion safe to include in a remote completion event.
    static func doneGateEventEvidence(_ evidence: String, scrub: (String) -> String) -> String {
        if evidence == "no-test" { return evidence }

        let scalars = evidence.unicodeScalars.filter {
            $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
        }
        // The gate splits URLs at the colon, leaving the authority before the path.
        let hasAuthority = scalars.starts(with: "//".unicodeScalars) || scalars.starts(with: "\\\\".unicodeScalars)
        let segments = scalars.split { $0 == "/" || $0 == "\\" }.dropFirst(hasAuthority ? 1 : 0)
        guard let filename = segments.last else { return "path" }
        let testDirectories = ["test", "tests", "spec", "specs"]
        let directory = segments.last { testDirectories.contains(String($0).lowercased()) }
        let path = directory.map { String(scalars[$0.startIndex...]) } ?? String(filename)
        let pathPrefixes: Set<Unicode.Scalar> = ["/", "\\", "~"]

        guard let first = path.unicodeScalars.first, !pathPrefixes.contains(first),
              !path.unicodeScalars.contains("@"),
              path.range(of: "%2F", options: [.caseInsensitive, .literal]) == nil,
              path.range(of: "://", options: .literal) == nil,
              scrub(path) == path else { return "path" }

        var start = path.endIndex
        var bytesLeft = 512
        for _ in 0..<200 {
            guard start > path.startIndex else { break }
            let previous = path.index(before: start)
            let bytes = path[previous..<start].utf8.count
            guard bytes <= bytesLeft else { break }
            bytesLeft -= bytes
            start = previous
        }
        // A cap that lands on a separator should still keep the filename.
        let suffix = path[start...].drop { $0.unicodeScalars.first.map(pathPrefixes.contains) == true }
        return suffix.isEmpty ? "path" : String(suffix)
    }

    /// Trimmed title, or nil when empty or too long.
    static func validTitle(_ raw: String) -> String? {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= maxTitle else { return nil }
        return title
    }

    /// Trimmed text within `limit` characters, or nil when too long.
    static func validText(_ raw: String, limit: Int) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count <= limit ? text : nil
    }

    /// Who a to-do lands on when nobody is named: the controller. A nil assignee is never stored.
    static func resolved(_ assignee: FloatTodoAssignee?) -> FloatTodoAssignee {
        assignee ?? .controller
    }

    /// The status a to-do rests in for an assignee: the owner's own to-dos sit in `todo`,
    /// everything handed to a pane or the controller sits in `assigned`.
    static func flowStatus(for assignee: FloatTodoAssignee?) -> FloatTodoStatus {
        resolved(assignee) == .owner ? .todo : .assigned
    }

    /// A new to-do. Defaults to the controller (status `assigned`).
    static func make(id: String = UUID().uuidString, title: String, detail: String = "", assignee: FloatTodoAssignee?,
                     source: String?, by: FloatTodoActor, now: Date) -> FloatTodo {
        let who = resolved(assignee)
        return FloatTodo(
            id: id, title: title, detail: detail,
            status: flowStatus(for: who),
            assignee: who, createdBy: by, source: source,
            createdAt: now, updatedAt: now, doneAt: nil, note: "", history: [], fromApp: by == .app ? true : nil)
    }

    /// Moves a to-do to `status`. Entering `done` stamps doneAt; leaving it clears doneAt.
    static func setStatus(_ todo: FloatTodo, to status: FloatTodoStatus, by: FloatTodoActor, now: Date) -> FloatTodo {
        guard todo.status != status else { return todo }
        var next = todo
        next.status = status
        next.doneAt = status == .done ? now : nil
        return recorded(next, field: "status", from: todo.status.rawValue, to: status.rawValue, by: by, now: now)
    }

    /// Hands a to-do to `assignee` (nil = the controller). A pane or the controller moves `todo` to `assigned`;
    /// the owner moves `assigned` back to `todo`. `blocked` and `in_progress` stay as they are.
    static func setAssignee(_ todo: FloatTodo, to assignee: FloatTodoAssignee?, by: FloatTodoActor, now: Date) -> FloatTodo {
        let who = resolved(assignee)
        guard todo.assignee != who else { return todo }
        var next = todo
        next.assignee = who
        if who == .owner, todo.status == .assigned {
            next.status = .todo
        } else if who != .owner, todo.status == .todo {
            next.status = .assigned
        }
        let changed = recorded(next, field: "assignee", from: todo.assignee?.stored, to: who.stored, by: by, now: now)
        guard next.status != todo.status else { return changed }
        return recorded(changed, field: "status", from: todo.status.rawValue, to: next.status.rawValue, by: by, now: now)
    }

    /// Sets the progress note (one short line; the commit SHA or a result goes here).
    static func setNote(_ todo: FloatTodo, to note: String, by: FloatTodoActor, now: Date) -> FloatTodo {
        guard todo.note != note else { return todo }
        var next = todo
        next.note = note
        return recorded(next, field: "note", from: todo.note, to: note, by: by, now: now)
    }

    /// Same to-do with one history entry appended (oldest entries dropped past `maxHistory`).
    static func recorded(_ todo: FloatTodo, field: String, from: String?, to: String?, by: FloatTodoActor, now: Date) -> FloatTodo {
        var next = todo
        let entry = FloatTodoChange(at: now, by: by, field: field, from: from, to: to)
        next.history = Array((todo.history + [entry]).suffix(maxHistory))
        next.updatedAt = now
        return next
    }

    /// The name to show for an assignee now. Sessions resolve through the live list by sessionID.
    static func displayName(for assignee: FloatTodoAssignee?, live: [FloatLiveSession], controllerPaneID: String? = nil) -> String {
        switch resolved(assignee) {
        case .owner:
            return "오너"
        case .controller:
            guard let pane = controllerPaneID, let session = live.first(where: { $0.paneID.caseInsensitiveCompare(pane) == .orderedSame }) else {
                return "컨트롤러"
            }
            return FloatTodoLabels.sessionLabel(session, controllerPaneID: pane)
        case .session(let id):
            guard let session = live.first(where: { $0.sessionID == id }) else { return "종료된 세션 (\(id.prefix(8)))" }
            return FloatTodoLabels.sessionLabel(session, controllerPaneID: controllerPaneID)
        case .agent(let id):
            return FloatTodoAssignee.agentName(id)
        }
    }

    /// Sets the title. Recorded as a change only when it differs, without the old or new text (a fix may remove
    /// personal details that must not stay anywhere).
    static func setTitle(_ todo: FloatTodo, to title: String, by: FloatTodoActor, now: Date) -> FloatTodo {
        guard todo.title != title else { return todo }
        var next = todo
        next.title = title
        return recorded(next, field: "title", from: nil, to: nil, by: by, now: now)
    }

    /// Sets the detail text. Recorded as a change only when it differs.
    static func setDetail(_ todo: FloatTodo, to detail: String, by: FloatTodoActor, now: Date) -> FloatTodo {
        guard todo.detail != detail else { return todo }
        var next = todo
        next.detail = detail
        return recorded(next, field: "detail", from: nil, to: nil, by: by, now: now)
    }

    /// The owner's answer to the assignee. Stored as ownerReply; the status goes back to the
    /// assignee's flow (`assigned`, or `todo` when nobody has it). Recorded as a change.
    static func answer(_ todo: FloatTodo, reply: String, now: Date) -> FloatTodo {
        var next = todo
        next.ownerReply = reply
        let flow = flowStatus(for: todo.assignee)
        let moved = setStatus(next, to: flow, by: .owner, now: now)
        return recorded(moved, field: "ownerReply", from: todo.ownerReply, to: reply, by: .owner, now: now)
    }

    /// True when a pane's session may change this to-do: it is handed to exactly that session.
    static func isOwned(_ todo: FloatTodo, bySession sessionID: String) -> Bool {
        todo.assignee == .session(sessionID)
    }

    /// To-dos with `query` in the title, detail, note or source (case-insensitive); all of them for an empty query.
    static func matching(_ todos: [FloatTodo], query: String) -> [FloatTodo] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return todos }
        return todos.filter { todo in
            [todo.title, todo.detail, todo.note, todo.source ?? ""].contains { $0.lowercased().contains(needle) }
        }
    }

    /// Groups in display order (empty groups included). Done to-dos are newest-finished first,
    /// the rest newest-created first.
    static func groups(_ todos: [FloatTodo]) -> [FloatTodoGroup] {
        FloatTodoStatus.groupOrder.map { status in
            let rows = todos.filter { $0.status == status }
            let sorted = status == .done
                ? rows.sorted { ($0.doneAt ?? $0.updatedAt) > ($1.doneAt ?? $1.updatedAt) }
                : rows.sorted { $0.createdAt > $1.createdAt }
            return FloatTodoGroup(status: status, todos: sorted)
        }
    }
}

/// The to-do list on disk: ~/Library/Application Support/FloatTerm/todos.json.
/// Writes go through a 0600 temp file and a rename. A file that cannot be read is
/// moved aside to todos.json.bak and the list starts empty, so the app never crashes on it.
/// Deleting is soft: a deleted to-do moves to `deleted` and the controller can restore it.
/// A finished to-do leaves the list for the archive, todos-done.jsonl next to it, kept fully apart
/// from the open list: one JSON line each, oldest first. Lookups by id
/// still find it; changing it back out of done (todo_restore, todo_update) returns it to the list.
final class FloatTodoStore {
    static let shared = FloatTodoStore()
    /// Posted after every save, so the window reloads when delivery stamps a to-do.
    static let didChange = Notification.Name("FloatTodoStore.didChange")

    /// Open to-dos only (never done).
    private(set) var todos: [FloatTodo]
    /// Finished to-dos from the archive, newest finished first.
    private(set) var archived: [FloatTodo]
    /// Soft-deleted to-dos, newest deletion first. Never shown in the window or in todo_list.
    private(set) var deleted: [FloatTodo]
    /// Owner edits not yet typed into a pane, per target. Kept on disk so a restart keeps them.
    private(set) var pending: [FloatTodoPending]
    private let file: URL
    private static let logger = Logger(subsystem: "do.float.term", category: "todo")

    init(file: URL = FloatPaths.todosFile) {
        self.file = file
        let loaded = Self.load(file)
        let archive = Self.loadArchive(Self.archiveURL(for: file))
        // An id both open and archived (a save cut off in between) stays open.
        let openIDs = Set(loaded.todos.filter { $0.status != .done }.map(\.id))
        self.todos = loaded.todos
        self.archived = Self.newestFirst(archive.filter { !openIDs.contains($0.id) })
        self.deleted = loaded.deleted
        self.pending = loaded.pending
        // Done to-dos still in the list (every one before this build) move to the archive once.
        if todos.contains(where: { $0.status == .done }) {
            commit(todos: todos, deleted: deleted)
        }
    }

    var backupFile: URL { file.appendingPathExtension("bak") }

    var archiveFile: URL { Self.archiveURL(for: file) }

    static func archiveURL(for file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent("todos-done.jsonl")
    }

    /// An open or an archived to-do.
    func todo(id: String) -> FloatTodo? {
        todos.first { $0.id == id } ?? archived.first { $0.id == id }
    }

    func archivedTodo(id: String) -> FloatTodo? {
        archived.first { $0.id == id }
    }

    /// Archived to-dos, newest finished first: finished at or after `since`, handed to `assignee` (stored form),
    /// with `query` in the title, detail, note or source (case-insensitive).
    func archivedTodos(since: Date? = nil, assignee: String? = nil, query: String? = nil) -> [FloatTodo] {
        let filtered = archived.filter { todo in
            if let since, (todo.doneAt ?? todo.updatedAt) < since { return false }
            if let assignee, todo.assignee?.stored != assignee { return false }
            return true
        }
        return FloatTodoRules.matching(filtered, query: query ?? "")
    }

    func deletedTodo(id: String) -> FloatTodo? {
        deleted.first { $0.id == id }
    }

    /// Replaces one to-do by id and saves: done goes to the archive, anything else to the list (an archived one
    /// changed out of done comes back to the top). Returns false when the id is unknown or the write fails.
    @discardableResult
    func replace(_ todo: FloatTodo) -> Bool {
        if let index = todos.firstIndex(where: { $0.id == todo.id }) {
            var next = todos
            next[index] = todo
            return commit(todos: next, deleted: deleted)
        }
        guard archived.contains(where: { $0.id == todo.id }) else { return false }
        let rest = archived.filter { $0.id != todo.id }
        if todo.status == .done {
            return commitArchive(Self.newestFirst([todo] + rest))
        }
        guard commitArchive(rest) else { return false }
        return commit(todos: [todo] + todos, deleted: deleted)
    }

    /// Adds a to-do at the top of the list and saves.
    @discardableResult
    func add(_ todo: FloatTodo) -> Bool {
        commit(todos: [todo] + todos, deleted: deleted)
    }

    /// Moves a to-do out of the list into the soft-delete history. False when the id is unknown or the write fails.
    @discardableResult
    func delete(id: String) -> Bool {
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return false }
        var next = todos
        let removed = next.remove(at: index)
        return commit(todos: next, deleted: [removed] + deleted)
    }

    /// Moves a deleted to-do back to the top of the list. False when the id is not in the history or the write fails.
    @discardableResult
    func restore(id: String) -> Bool {
        guard let index = deleted.firstIndex(where: { $0.id == id }) else { return false }
        var rest = deleted
        let back = rest.remove(at: index)
        return commit(todos: [back] + todos, deleted: rest)
    }

    /// Queues one owner-edit line for `target`. A newer edit to the same to-do replaces its queued text.
    @discardableResult
    func enqueue(target: String, todoID: String, text: String, now: Date) -> Bool {
        // Peer to-dos hold another Floaterm's text: they are never typed into a pane (peer_inbox is the only way in).
        if todo(id: todoID)?.createdBy.isUntrusted == true { return true }
        var next = pending
        let item = FloatTodoPendingItem(todoID: todoID, text: text, at: now)
        if let index = next.firstIndex(where: { $0.target == target }) {
            var entry = next[index]
            if let slot = entry.items.firstIndex(where: { $0.todoID == todoID }) {
                entry.items[slot] = item
            } else {
                entry.items.append(item)
            }
            next[index] = entry
        } else {
            next.append(FloatTodoPending(target: target, items: [item]))
        }
        return commit(todos: todos, deleted: deleted, pending: next)
    }

    /// Removes the target's queue and stamps deliveredAt on its to-dos, in one save. Call it right before typing:
    /// a failed save returns nil, so nothing is typed twice. Returns the removed queue.
    func take(target: String, now: Date) -> FloatTodoPending? {
        guard let entry = pending.first(where: { $0.target == target }) else { return nil }
        let delivered = Set(entry.items.map(\.todoID))
        let nextTodos = todos.map { todo -> FloatTodo in
            guard delivered.contains(todo.id) else { return todo }
            var stamped = todo
            stamped.deliveredAt = now
            return stamped
        }
        let nextPending = pending.filter { $0.target != target }
        guard commit(todos: nextTodos, deleted: deleted, pending: nextPending) else { return nil }
        return entry
    }

    /// Puts a queue taken with `take` back after its typing failed: its items return to the front
    /// (a newer edit queued meanwhile for the same to-do wins) and the deliveredAt stamp `take` set
    /// is cleared. False when the save fails.
    @discardableResult
    func putBack(_ entry: FloatTodoPending, stampedAt: Date) -> Bool {
        var next = pending
        let index = next.firstIndex { $0.target == entry.target }
        var merged = index.map { next[$0] } ?? FloatTodoPending(target: entry.target, items: [])
        let newer = Set(merged.items.map(\.todoID))
        merged.items = entry.items.filter { !newer.contains($0.todoID) } + merged.items
        if let index { next[index] = merged } else { next.append(merged) }
        let ids = Set(entry.items.map(\.todoID))
        let nextTodos = todos.map { todo -> FloatTodo in
            guard ids.contains(todo.id), todo.deliveredAt == stampedAt else { return todo }
            var unstamped = todo
            unstamped.deliveredAt = nil
            return unstamped
        }
        return commit(todos: nextTodos, deleted: deleted, pending: next)
    }

    /// True while an edit to this to-do still waits for the controller.
    func isPending(todoID: String) -> Bool {
        pending.contains { $0.items.contains { $0.todoID == todoID } }
    }

    @discardableResult
    private func commit(todos proposed: [FloatTodo], deleted nextDeleted: [FloatTodo], pending nextPending: [FloatTodoPending]? = nil) -> Bool {
        let queue = nextPending ?? pending
        // Finished ones go to the archive first, so a failed list write leaves them in both (the list wins on load).
        let finished = proposed.filter { $0.status == .done }
        let next = proposed.filter { $0.status != .done }
        if !finished.isEmpty {
            let ids = Set(finished.map(\.id))
            guard commitArchive(Self.newestFirst(finished + archived.filter { !ids.contains($0.id) })) else { return false }
        }
        do {
            try Self.write(FloatTodoFile(todos: next, deleted: nextDeleted, pending: queue), to: file)
            todos = next
            deleted = nextDeleted
            pending = queue
            NotificationCenter.default.post(name: FloatTodoStore.didChange, object: nil)
            return true
        } catch {
            Self.logger.error("to-do list could not be saved")
            return false
        }
    }

    /// Rewrites the archive (oldest finished first, one JSON line each).
    private func commitArchive(_ next: [FloatTodo]) -> Bool {
        do {
            try FloatTrustCarryOver.replacePrivately(try Self.encodeArchive(next), at: archiveFile, createIfMissing: true)
            archived = next
            NotificationCenter.default.post(name: FloatTodoStore.didChange, object: nil)
            return true
        } catch {
            Self.logger.error("to-do archive could not be saved")
            return false
        }
    }

    static func newestFirst(_ todos: [FloatTodo]) -> [FloatTodo] {
        todos.sorted { ($0.doneAt ?? $0.updatedAt) > ($1.doneAt ?? $1.updatedAt) }
    }

    static func encodeArchive(_ todos: [FloatTodo]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        var data = Data()
        for todo in todos.reversed() {
            data.append(try encoder.encode(todo))
            data.append(0x0A)
        }
        return data
    }

    /// The archive's lines; a line that cannot be read is skipped (logged), never the whole archive.
    static func loadArchive(_ url: URL) -> [FloatTodo] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var seen: Set<String> = []
        var result: [FloatTodo] = []
        for line in data.split(separator: 0x0A) where !line.isEmpty {
            guard let todo = try? decoder.decode(FloatTodo.self, from: Data(line)) else {
                logger.error("to-do archive line unreadable; skipped")
                continue
            }
            if seen.insert(todo.id).inserted { result.append(todo) }
        }
        return result
    }

    /// Reads the file. A missing file is an empty list; an unreadable one is kept as .bak.
    static func load(_ file: URL) -> FloatTodoFile {
        let empty = FloatTodoFile(todos: [], deleted: [])
        guard FileManager.default.fileExists(atPath: file.path) else { return empty }
        do {
            return try decode(try Data(contentsOf: file))
        } catch {
            logger.error("to-do file unreadable; moved aside to todos.json.bak")
            let backup = file.appendingPathExtension("bak")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: file, to: backup)
            return empty
        }
    }

    static func encode(_ list: FloatTodoFile) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(list)
    }

    static func decode(_ data: Data) throws -> FloatTodoFile {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(FloatTodoFile.self, from: data)
    }

    static func write(_ list: FloatTodoFile, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FloatTrustCarryOver.replacePrivately(try encode(list), at: url, createIfMissing: true)
    }
}
