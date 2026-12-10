import Foundation
import OSLog

/// Collectors: executables in `~/.config/floaterm/practice.d/` that print practice records as JSON lines
/// (`{"kind","title","evidence":[{"type","ref"}],"session","ts"?}`), plus the built-in source that turns finished
/// to-dos whose note names a commit into `done` records. The Mac runs them every few minutes.
///
/// Files run under FloatCollectorRunner's rules (the user's own, no group/other write bit, folder 700, safe
/// symlink targets only, timeout and output cap, whole process group killed on timeout); a run that fails,
/// times out or prints too much gives nothing. Lines that fail the schema are dropped.
enum FloatPracticeCollector {
    struct Limits: Equatable {
        var timeout: TimeInterval = 10
        var maxOutput = 256 * 1024
        var maxLines = 500
    }

    struct Summary: Equatable {
        var ran = 0
        var refused = 0
        var failed = 0
        var added = 0
        var dropped = 0
        /// (role, new stage) for each stage rise.
        var stageUps: [String: Int] = [:]
    }

    static var defaultFolder: URL { FloatPeerPaths.configDirectory.appendingPathComponent("practice.d", isDirectory: true) }
    private static let logger = Logger(subsystem: "do.float.term", category: "practice")

    // MARK: File checks (shared with lists.d: FloatCollectorRunner)

    static func folderIsPrivate(_ url: URL, uid: uid_t = getuid()) -> Bool {
        FloatCollectorRunner.folderIsPrivate(url, uid: uid)
    }

    static func fileIsSafe(_ path: String, uid: uid_t) -> Bool {
        FloatCollectorRunner.fileIsSafe(path, uid: uid)
    }

    /// The path to run for one entry of a private folder, or why it is refused.
    static func runnable(_ entry: URL, uid: uid_t = getuid()) -> Result<URL, FloatPracticeProblem> {
        FloatCollectorRunner.runnable(entry, uid: uid).mapError { FloatPracticeProblem($0.code) }
    }

    // MARK: Running

    /// Output of one run, nil when it did not start, exited non-zero, timed out or printed more than the cap.
    /// On timeout the collector's whole process group is killed.
    static func run(_ executable: URL, in folder: URL, limits: Limits) -> Data? {
        FloatCollectorRunner.run(executable, in: folder, timeout: limits.timeout, maxOutput: limits.maxOutput)
    }

    /// Schema-checked drafts from one run's output; `dropped` counts the bad lines.
    static func parse(_ output: Data, limits: Limits) -> (drafts: [FloatPracticeDraft], dropped: Int) {
        var drafts: [FloatPracticeDraft] = []
        var dropped = 0
        for line in output.split(separator: 0x0A).prefix(limits.maxLines) {
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], object["id"] == nil,
                  case .success(let draft) = FloatPracticeRules.parse(object, requireID: false) else {
                dropped += 1
                continue
            }
            drafts.append(draft)
        }
        return (drafts, dropped)
    }

    // MARK: Built-in source: finished to-dos

    /// A commit SHA in a to-do note: 7-40 lowercase hex with at least one letter (a date or plain number is not one).
    static func commitSHA(in note: String) -> String? {
        let regex = try! NSRegularExpression(pattern: #"\b[0-9a-f]{7,40}\b"#)
        for match in regex.matches(in: note, range: NSRange(note.startIndex..., in: note)) {
            guard let range = Range(match.range, in: note) else { continue }
            let text = String(note[range])
            if text.contains(where: \.isLetter) { return text }
        }
        return nil
    }

    /// `done` drafts from finished to-dos whose note names a commit. `role` maps an assignee to a session role
    /// (nil = skip it this time).
    static func todoDrafts(_ todos: [FloatTodo], role: (FloatTodoAssignee?) -> String?) -> [FloatPracticeDraft] {
        todos.compactMap { todo in
            // An app's or peer's to-do never becomes a draft: its title is not ours (review LOW-1).
            guard !todo.createdBy.isUntrusted,
                  todo.status == .done, let sha = commitSHA(in: todo.note), let session = role(todo.assignee),
                  FloatPracticeRules.isValidSession(session),
                  let todoRef = FloatPracticeRules.normalizedRef(type: "todo", ref: todo.id) else { return nil }
            let title = String(todo.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(FloatPracticeRules.maxTitle))
            guard !title.isEmpty else { return nil }
            return FloatPracticeDraft(kind: .done, title: title,
                                      evidence: [.init(type: "todo", ref: todoRef), .init(type: "commit", ref: sha)],
                                      session: session, ts: todo.doneAt ?? todo.updatedAt)
        }
    }

    // MARK: One pass

    /// Runs every allowed collector in `folder` (when the folder is private), then stores their records and the
    /// built-in drafts. Off the main thread.
    static func collect(folder: URL, builtIn: [FloatPracticeDraft], store: FloatPracticeStore,
                        limits: Limits = Limits(), uid: uid_t = getuid()) -> Summary {
        var summary = Summary()
        var drafts = builtIn
        if folderIsPrivate(folder, uid: uid),
           let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) {
            for name in names.sorted() where !name.hasPrefix(".") {
                switch runnable(folder.appendingPathComponent(name), uid: uid) {
                case .failure(let problem):
                    summary.refused += 1
                    logger.notice("practice collector refused: \(problem.message, privacy: .public)")
                case .success(let executable):
                    summary.ran += 1
                    guard let output = run(executable, in: folder, limits: limits) else {
                        summary.failed += 1
                        continue
                    }
                    let parsed = parse(output, limits: limits)
                    drafts += parsed.drafts
                    summary.dropped += parsed.dropped
                }
            }
        }
        for draft in drafts {
            switch store.add(draft, origin: .collector) {
            case .success(.added(_, let stageUp)):
                summary.added += 1
                if let stageUp { summary.stageUps[draft.session] = max(stageUp, summary.stageUps[draft.session] ?? 0) }
            case .success(.duplicate):
                break
            case .failure:
                summary.dropped += 1
            }
        }
        return summary
    }

    // MARK: Live schedule

    private static var timer: Timer?
    private static var running = false
    static let interval: TimeInterval = 10 * 60

    /// Main thread. First pass a minute after launch, then every `interval`.
    static func startLive() {
        guard timer == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { runLive() }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in runLive() }
    }

    /// Main thread: reads the to-do archive and roles here, runs collectors off the main thread.
    static func runLive() {
        guard !running else { return }
        running = true
        let live = FloatTodoSessions.live()
        let controllerRole = FloatController.paneID.flatMap { FloatPaneRoleStore.shared.role(of: $0) } ?? FloatPaneRoleRules.controllerDefault
        let roles = Dictionary(live.compactMap { session -> (String, String)? in
            guard let role = FloatPaneRoleStore.shared.role(of: session.paneID) else { return nil }
            return (session.sessionID, role)
        }, uniquingKeysWith: { first, _ in first })
        let builtIn = todoDrafts(FloatTodoStore.shared.archived) { assignee in
            switch assignee {
            case .controller: return controllerRole
            case .session(let id): return roles[id]
            case .owner, .agent, .none: return nil
            }
        }
        DispatchQueue.global(qos: .utility).async {
            let summary = collect(folder: defaultFolder, builtIn: builtIn, store: .shared)
            DispatchQueue.main.async {
                running = false
                announce(summary.stageUps)
            }
        }
    }

    /// Main thread: an event per stage rise, and the avatar hint (the SessionStart notice) refreshed.
    static func announce(_ stageUps: [String: Int]) {
        guard !stageUps.isEmpty else { return }
        for (role, stage) in stageUps.sorted(by: { $0.key < $1.key }) {
            FloatEvents.record("practice_stage_up", paneID: "",
                               fields: ["session": role, "stage": stage, "stageName": FloatPracticeRules.stageName(stage)])
        }
        if !FloatTerm.isUnitTestHost { FloatAvatarStore.refreshHint() }
    }
}
