import Foundation

/// practice_add / practice_summary for the pane's Claude (floatterm-mcp). A pane writes only to its own role;
/// every evidence ref must exist before the record is saved (a to-do in the to-do store, a commit in a git
/// repository the pane works in or one listed in practice.json, a memory id in the memory store).
enum FloatPracticeTools {
    static let names: Set<String> = ["practice_add", "practice_summary"]

    static func handles(_ tool: String) -> Bool { names.contains(tool) }

    /// Existence checks. Each returns the ref in the form to store, or nil when it does not exist.
    struct Checks {
        var todo: (String) -> String?
        var commit: (String) -> String?
        var mem: (String) -> String?
    }

    /// Verifies every ref, then stores. Pure apart from the checks and the store.
    static func add(args: [String: Any], role: String?, store: FloatPracticeStore,
                    checks: Checks) -> Result<(record: FloatPracticeRecord, stageUp: Int?), FloatPracticeProblem> {
        guard let role, FloatPracticeRules.isValidSession(role) else {
            return .failure(.init("이 패널에 역할(role)이 없어서 수행 기록을 쓸 수 없어. 컨트롤러에 pane_set_role 을 부탁해"))
        }
        guard let kindText = args["kind"] as? String, let kind = FloatPracticeKind(rawValue: kindText) else {
            return .failure(.init("kind 는 done·mistake·fix·insight 중 하나야"))
        }
        guard let title = args["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.init("title 이 필요해"))
        }
        guard title.count <= FloatPracticeRules.maxTitle else { return .failure(.init("title 은 \(FloatPracticeRules.maxTitle)자까지야")) }
        let evidence: [FloatPracticeEvidence]
        switch FloatPracticeRules.evidence(args["evidence"]) {
        case .failure(let problem): return .failure(problem)
        case .success(let list): evidence = list
        }
        var verified: [FloatPracticeEvidence] = []
        for item in evidence {
            let found: String?
            switch item.type {
            case "todo": found = checks.todo(item.ref)
            case "commit": found = checks.commit(item.ref)
            case "mem": found = checks.mem(item.ref)
            default: return .failure(.init("\(item.type) 증거는 수집기만 넣을 수 있어. todo·commit·mem 을 써"))
            }
            guard let found, let ref = FloatPracticeRules.normalizedRef(type: item.type, ref: found) else {
                return .failure(.init("증거 \(item.type):\(item.ref) 를 찾지 못했어. 실제로 있는 할 일 id·커밋·메모리 id 만 돼"))
            }
            let next = FloatPracticeEvidence(type: item.type, ref: ref)
            if !verified.contains(next) { verified.append(next) }
        }
        let draft = FloatPracticeDraft(kind: kind, title: title, evidence: verified, session: role)
        switch store.add(draft, origin: .tool) {
        case .failure(let problem): return .failure(problem)
        case .success(.duplicate): return .failure(.init("이미 같은 증거로 기록돼 있어"))
        case .success(.added(let record, let stageUp)): return .success((record, stageUp))
        }
    }

    static func summary(args: [String: Any], callerRole: String?, store: FloatPracticeStore) -> Result<String, FloatPracticeProblem> {
        let asked = (args["role"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard let role = asked ?? callerRole else { return .failure(.init("이 패널에 역할이 없어. role 을 넣어 줘")) }
        guard FloatPracticeRules.isValidSession(role) else { return .failure(.init("role 형식이 올바르지 않아")) }
        return .success(text(store.summary(role, limit: 20)))
    }

    // MARK: Live

    static func run(tool: String, callerPaneID: String, args: [String: Any], completion: @escaping FloatBrowserControl.Completion) {
        let role = FloatPaneRoleStore.shared.role(of: callerPaneID)
        let store = FloatPracticeStore.shared
        if tool == "practice_summary" {
            return completion(summary(args: args, callerRole: role, store: store).map { .init(text: $0) }
                .mapError { .init(message: $0.message) })
        }
        // Snapshots on the main thread; git and the memory CLI run off it.
        let todoIDs = FloatTodoStore.shared.todos.map(\.id) + FloatTodoStore.shared.archived.map(\.id)
        let folders = ([FloatUsageMonitor.shared.byPane[callerPaneID]?.cwd, FloatControllerTools.surface(callerPaneID)?.pwd]
            .compactMap { $0 } + store.config.repos)
        let checks = Checks(todo: { todoID($0, in: todoIDs) },
                            commit: { gitCommit($0, folders: folders) },
                            mem: { memExists($0) ? $0 : nil })
        DispatchQueue.global(qos: .userInitiated).async {
            let result = add(args: args, role: role, store: store, checks: checks)
            DispatchQueue.main.async {
                switch result {
                case .success(let added):
                    FloatEvents.record("practice_added", paneID: callerPaneID,
                                       fields: ["session": added.record.session, "kind": added.record.kind.rawValue, "id": added.record.id])
                    if let stage = added.stageUp { FloatPracticeCollector.announce([added.record.session: stage]) }
                    let status = store.status(added.record.session)
                    let next = status.nextAt.map { "다음 단계까지 \($0)건" } ?? "마지막 단계야"
                    completion(.success(.init(text: "기록했어: \(added.record.id) (단계 \(status.stage) \(status.stageName), \(next))"
                                              + (added.stageUp != nil ? "\n단계가 올랐어." : ""))))
                case .failure(let problem):
                    FloatEvents.record("practice_rejected", paneID: callerPaneID, fields: ["session": role ?? ""])
                    completion(.failure(.init(message: "거부됐어: " + problem.message)))
                }
            }
        }
    }

    /// The full id of a to-do: an exact id, or a unique prefix of at least 8 characters (case-insensitive).
    static func todoID(_ ref: String, in ids: [String]) -> String? {
        if let exact = ids.first(where: { $0.caseInsensitiveCompare(ref) == .orderedSame }) { return exact }
        guard ref.count >= 8 else { return nil }
        let matches = ids.filter { $0.lowercased().hasPrefix(ref.lowercased()) }
        return matches.count == 1 ? matches[0] : nil
    }

    /// The full SHA of a commit found in one of `folders` (git rev-parse), nil when none has it.
    static func gitCommit(_ sha: String, folders: [String], timeout: TimeInterval = 5) -> String? {
        guard FloatPracticeRules.normalizedRef(type: "commit", ref: sha) != nil else { return nil }
        for folder in Array(NSOrderedSet(array: folders)) as? [String] ?? [] {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue else { continue }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", folder, "rev-parse", "--verify", "--quiet", sha + "^{commit}"]
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GIT_TERMINAL_PROMPT": "0"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil else { continue }
            let done = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in done.signal() }
            if done.wait(timeout: .now() + timeout) == .timedOut {
                process.terminate()
                continue
            }
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if process.terminationStatus == 0, text.count == 40, text.allSatisfy(\.isHexDigit) { return text.lowercased() }
        }
        return nil
    }

    /// True when the memory store has the id (`mem expand <id>`). Off the main thread only.
    static func memExists(_ id: String) -> Bool {
        guard FloatPracticeRules.normalizedRef(type: "mem", ref: id) != nil else { return false }
        let done = DispatchSemaphore(value: 0)
        var found = false
        FloatMemoryCLI.run(["expand", id, "--depth", "0", "--max-chars", "40"], ownerToken: true) { status, data in
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            found = status == 0 && !text.isEmpty && !(text.hasPrefix("기억 #") && text.contains("없음"))
            done.signal()
        }
        guard done.wait(timeout: .now() + 15) == .success else { return false }
        return found
    }

    private static func text(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
