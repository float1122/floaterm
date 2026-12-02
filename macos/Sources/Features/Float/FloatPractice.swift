import CryptoKit
import Foundation

// Practice (수행): what a session did, got wrong, fixed or learned, each with evidence (a finished to-do,
// a commit, a memory id, a reward-ledger entry). Records pile up per session role in
// `~/.config/floaterm/practice/<role>.jsonl` (folder 700, files 600) and raise a stage that never drops.
// No ranking: every role is counted on its own and nothing compares roles.

enum FloatPracticeKind: String, CaseIterable {
    case done, mistake, fix, insight
}

struct FloatPracticeEvidence: Equatable, Hashable {
    var type: String
    var ref: String

    var json: [String: Any] { ["type": type, "ref": ref] }
}

struct FloatPracticeProblem: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// One stored line.
struct FloatPracticeRecord: Equatable {
    var id: String
    var ts: Date
    var kind: FloatPracticeKind
    var title: String
    var evidence: [FloatPracticeEvidence]
    var session: String

    func json() -> [String: Any] {
        ["id": id, "ts": FloatMobileProtocol.timestamp(ts), "kind": kind.rawValue, "title": title,
         "evidence": evidence.map(\.json), "session": session]
    }
}

/// A record before it is checked and stored (from practice_add, a collector or the built-in to-do source).
struct FloatPracticeDraft: Equatable {
    var kind: FloatPracticeKind
    var title: String
    var evidence: [FloatPracticeEvidence]
    var session: String
    var ts: Date? = nil
}

enum FloatPracticeRules {
    static let maxTitle = 120
    static let maxEvidence = 8
    static let evidenceTypes = ["todo", "commit", "mem", "reward"]
    static let stageNames = ["입문", "익힘", "다짐", "깊어짐", "두루"]
    static let defaultThresholds = [0, 20, 80, 250, 600]

    /// The ref in its stored form, or nil when it does not fit its type.
    static func normalizedRef(type: String, ref: String) -> String? {
        func all(_ text: String, _ allowed: (Character) -> Bool) -> Bool { text.allSatisfy { $0.isASCII && allowed($0) } }
        switch type {
        case "todo":
            guard (8...64).contains(ref.count), all(ref, { $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
            return ref.uppercased()
        case "commit":
            guard (7...40).contains(ref.count), all(ref, { $0.isHexDigit }) else { return nil }
            return ref.lowercased()
        case "mem":
            guard (1...12).contains(ref.count), all(ref, { $0.isNumber }) else { return nil }
            return ref
        case "reward":
            guard (1...64).contains(ref.count), all(ref, { $0.isLetter || $0.isNumber || "._:-".contains($0) }) else { return nil }
            return ref
        default:
            return nil
        }
    }

    /// A session role usable as a file name (the pane-role rules: letters, digits, `-_.`, starting with a letter or digit).
    static func isValidSession(_ role: String) -> Bool {
        FloatPaneRoleRules.refusal(role) == nil && !role.contains("/")
    }

    static func isValidID(_ id: String) -> Bool {
        id.count == 13 && id.hasPrefix("p") && id.dropFirst().allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
    }

    /// Stable: the same session, kind and evidence always give the same id.
    static func recordID(session: String, kind: FloatPracticeKind, evidence: [FloatPracticeEvidence]) -> String {
        let key = ([session, kind.rawValue] + evidence.map { "\($0.type):\($0.ref)" }.sorted()).joined(separator: "\n")
        let digest = SHA256.hash(data: Data(key.utf8))
        return "p" + digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Checked evidence: 1...maxEvidence items, known types, refs in shape, no repeats.
    static func evidence(_ raw: Any?) -> Result<[FloatPracticeEvidence], FloatPracticeProblem> {
        guard let list = raw as? [Any], !list.isEmpty else { return .failure(.init("증거(evidence)가 없어. 끝낸 할 일 id·커밋 SHA·메모리 id 중 하나는 있어야 해")) }
        guard list.count <= maxEvidence else { return .failure(.init("증거는 \(maxEvidence)개까지야")) }
        var out: [FloatPracticeEvidence] = []
        for item in list {
            guard let object = item as? [String: Any], Set(object.keys) == ["type", "ref"],
                  let type = object["type"] as? String, evidenceTypes.contains(type),
                  let rawRef = object["ref"] as? String,
                  let ref = normalizedRef(type: type, ref: rawRef) else {
                return .failure(.init("증거는 {type, ref} 꼴이고 type 은 \(evidenceTypes.joined(separator: "·")) 중 하나야 (ref 형식도 확인)"))
            }
            let next = FloatPracticeEvidence(type: type, ref: ref)
            if !out.contains(next) { out.append(next) }
        }
        return .success(out)
    }

    /// One line from a collector or the stored file. `requireID` for stored lines.
    static func parse(_ object: [String: Any], requireID: Bool) -> Result<FloatPracticeDraft, FloatPracticeProblem> {
        let allowed: Set<String> = ["id", "ts", "kind", "title", "evidence", "session"]
        guard Set(object.keys).isSubset(of: allowed) else { return .failure(.init("unknown key")) }
        if requireID {
            guard let id = object["id"] as? String, isValidID(id) else { return .failure(.init("bad id")) }
        }
        guard let kindText = object["kind"] as? String, let kind = FloatPracticeKind(rawValue: kindText) else {
            return .failure(.init("kind 는 done·mistake·fix·insight 중 하나야"))
        }
        guard let title = object["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= maxTitle else { return .failure(.init("title 은 1~\(maxTitle)자야")) }
        guard let session = object["session"] as? String, isValidSession(session) else { return .failure(.init("bad session")) }
        var ts: Date?
        if let raw = object["ts"] {
            guard let text = raw as? String, let date = FloatAvatarStore.date(text) else { return .failure(.init("bad ts")) }
            ts = date
        } else if requireID {
            return .failure(.init("bad ts"))
        }
        switch evidence(object["evidence"]) {
        case .failure(let problem): return .failure(problem)
        case .success(let evidence): return .success(.init(kind: kind, title: title, evidence: evidence, session: session, ts: ts))
        }
    }

    /// Score = done + fix + insight, plus each mistake that a fix shares evidence with. An unfixed mistake is 0.
    static func score(_ records: [FloatPracticeRecord]) -> Int {
        let fixed = Set(records.filter { $0.kind == .fix }.flatMap(\.evidence))
        return records.reduce(0) { total, record in
            switch record.kind {
            case .done, .fix, .insight: return total + 1
            case .mistake: return total + (record.evidence.contains(where: fixed.contains) ? 1 : 0)
            }
        }
    }

    /// 1-based stage for a score.
    static func stage(score: Int, thresholds: [Int]) -> Int {
        max(1, thresholds.lastIndex(where: { score >= $0 }).map { $0 + 1 } ?? 1)
    }

    static func stageName(_ stage: Int) -> String {
        stageNames[min(max(stage, 1), stageNames.count) - 1]
    }

    /// Records still needed for the stage after `stage`, nil at the top.
    static func remaining(score: Int, stage: Int, thresholds: [Int]) -> Int? {
        guard stage < thresholds.count else { return nil }
        return max(1, thresholds[stage] - score)
    }

    /// Plain one-line title: secret-registry scrub, then FloatRedact, control characters to spaces, cut to `maxTitle`.
    static func maskedTitle(_ title: String, scrub: (String) -> String) -> String {
        let masked = FloatRedact.redact(scrub(title))
        let flat = String(masked.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) })
        return String(flat.trimmingCharacters(in: .whitespaces).prefix(maxTitle))
    }
}

/// `~/.config/floaterm/practice.json` (optional): stage thresholds, daily caps for practice_add, and extra git
/// repositories practice_add may look commits up in (besides the caller's folder).
struct FloatPracticeConfig: Equatable {
    var thresholds = FloatPracticeRules.defaultThresholds
    var dailyInsight = 5
    var dailyTotal = 20
    var repos: [String] = []

    static var defaultFile: URL { FloatPeerPaths.configDirectory.appendingPathComponent("practice.json") }

    static func load(from url: URL = defaultFile) -> FloatPracticeConfig {
        var config = FloatPracticeConfig()
        guard let data = try? Data(contentsOf: url), data.count <= 64 * 1024,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return config }
        if let list = object["thresholds"] as? [NSNumber], list.count == FloatPracticeRules.stageNames.count {
            let values = list.map(\.intValue)
            if values.first == 0, zip(values, values.dropFirst()).allSatisfy({ $0 < $1 }) { config.thresholds = values }
        }
        if let n = (object["dailyInsight"] as? NSNumber)?.intValue, (0...1000).contains(n) { config.dailyInsight = n }
        if let n = (object["dailyTotal"] as? NSNumber)?.intValue, (0...1000).contains(n) { config.dailyTotal = n }
        if let repos = object["repos"] as? [String] {
            config.repos = repos.filter { $0.hasPrefix("/") && !$0.contains("/../") }.prefix(20).map { $0 }
        }
        return config
    }
}

/// The per-role files plus `.state.json` (highest stage reached and today's practice_add counts per role).
final class FloatPracticeStore {
    enum Origin { case tool, collector }

    enum Outcome: Equatable {
        /// `stageUp` is the new stage when this record raised it.
        case added(FloatPracticeRecord, stageUp: Int?)
        case duplicate
    }

    struct Status: Equatable {
        var stage: Int
        var stageName: String
        /// Records still needed for the next stage; nil at the top.
        var nextAt: Int?
        var score: Int
    }

    static let shared = FloatPracticeStore()
    static var defaultDirectory: URL { FloatPeerPaths.configDirectory.appendingPathComponent("practice", isDirectory: true) }
    static let maxFileBytes = 8 * 1024 * 1024

    let directory: URL
    var config: FloatPracticeConfig
    var now: () -> Date
    var scrub: (String) -> String
    private let lock = NSLock()

    init(directory: URL = defaultDirectory, config: FloatPracticeConfig = .load(), now: @escaping () -> Date = { Date() },
         scrub: @escaping (String) -> String = FloatPracticeStore.liveScrub) {
        self.directory = directory
        self.config = config
        self.now = now
        self.scrub = scrub
    }

    static let liveScrub: (String) -> String = { text in
        Thread.isMainThread ? FloatSecretRegistry.shared.scrub(text) : DispatchQueue.main.sync { FloatSecretRegistry.shared.scrub(text) }
    }

    func file(_ role: String) -> URL { directory.appendingPathComponent(role + ".jsonl") }
    var stateFile: URL { directory.appendingPathComponent(".state.json") }

    // MARK: Reading

    /// Every valid stored record of `role`, oldest first. Bad lines are skipped.
    func records(_ role: String) -> [FloatPracticeRecord] {
        guard FloatPracticeRules.isValidSession(role) else { return [] }
        lock.lock(); defer { lock.unlock() }
        return recordsLocked(role)
    }

    private func recordsLocked(_ role: String) -> [FloatPracticeRecord] {
        guard let data = try? Data(contentsOf: file(role)), data.count <= Self.maxFileBytes else { return [] }
        return data.split(separator: 0x0A).compactMap { line -> FloatPracticeRecord? in
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  case .success(let draft) = FloatPracticeRules.parse(object, requireID: true),
                  draft.session == role, let ts = draft.ts, let id = object["id"] as? String else { return nil }
            return FloatPracticeRecord(id: id, ts: ts, kind: draft.kind, title: draft.title, evidence: draft.evidence, session: role)
        }
    }

    func status(_ role: String) -> Status {
        let list = records(role)
        lock.lock(); defer { lock.unlock() }
        return statusLocked(role, records: list)
    }

    private func statusLocked(_ role: String, records list: [FloatPracticeRecord]) -> Status {
        let score = FloatPracticeRules.score(list)
        let computed = FloatPracticeRules.stage(score: score, thresholds: config.thresholds)
        let stage = max(computed, loadState().highest[role] ?? 1)
        return Status(stage: stage, stageName: FloatPracticeRules.stageName(stage),
                      nextAt: FloatPracticeRules.remaining(score: score, stage: stage, thresholds: config.thresholds), score: score)
    }

    /// The highest stage `role` ever reached (1 when none is stored).
    func highestStage(_ role: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return loadState().highest[role] ?? 1
    }

    // MARK: Writing

    /// Checks, masks, dedupes and appends. Practice_add (`.tool`) also counts against the daily caps; refs must
    /// already have been verified by the caller.
    func add(_ draft: FloatPracticeDraft, origin: Origin) -> Result<Outcome, FloatPracticeProblem> {
        guard FloatPracticeRules.isValidSession(draft.session) else { return .failure(.init("세션 역할이 올바르지 않아")) }
        guard !draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, draft.title.count <= FloatPracticeRules.maxTitle else {
            return .failure(.init("title 은 1~\(FloatPracticeRules.maxTitle)자야"))
        }
        let evidence: [FloatPracticeEvidence]
        switch FloatPracticeRules.evidence(draft.evidence.map(\.json)) {
        case .failure(let problem): return .failure(problem)
        case .success(let list): evidence = list
        }
        let title = FloatPracticeRules.maskedTitle(draft.title, scrub: scrub)
        guard !title.isEmpty else { return .failure(.init("title 이 비었어")) }

        lock.lock(); defer { lock.unlock() }
        let existing = recordsLocked(draft.session)
        // Same kind with any shared (type, ref) is the same record: done counts once per evidence ref.
        if existing.contains(where: { $0.kind == draft.kind && $0.evidence.contains(where: evidence.contains) }) {
            return origin == .tool ? .failure(.init("이미 같은 증거로 기록돼 있어")) : .success(.duplicate)
        }
        var state = loadState()
        let day = Self.dayKey(now())
        var counts = state.adds[draft.session].flatMap { $0.day == day ? $0 : nil } ?? .init(day: day, total: 0, insight: 0)
        if origin == .tool {
            if draft.kind == .insight, counts.insight >= config.dailyInsight {
                return .failure(.init("오늘 insight 는 \(config.dailyInsight)건까지야. 내일 다시 해"))
            }
            if counts.total >= config.dailyTotal {
                return .failure(.init("오늘 practice_add 는 \(config.dailyTotal)건까지야. 내일 다시 해"))
            }
        }
        let record = FloatPracticeRecord(id: FloatPracticeRules.recordID(session: draft.session, kind: draft.kind, evidence: evidence),
                                         ts: draft.ts ?? now(), kind: draft.kind, title: title, evidence: evidence, session: draft.session)
        guard appendLocked(record) else { return .failure(.init("수행 기록을 쓰지 못했어")) }
        if origin == .tool {
            counts.total += 1
            if draft.kind == .insight { counts.insight += 1 }
            state.adds[draft.session] = counts
        }
        let before = state.highest[draft.session] ?? 1
        let computed = FloatPracticeRules.stage(score: FloatPracticeRules.score(existing + [record]), thresholds: config.thresholds)
        var stageUp: Int?
        if computed > before {
            state.highest[draft.session] = computed
            stageUp = computed
        }
        saveState(state)
        return .success(.added(record, stageUp: stageUp))
    }

    private func appendLocked(_ record: FloatPracticeRecord) -> Bool {
        guard var line = try? JSONSerialization.data(withJSONObject: record.json(), options: [.sortedKeys]) else { return false }
        line.append(0x0A)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return false
        }
        chmod(directory.path, 0o700)
        let fd = open(file(record.session).path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        fchmod(fd, 0o600)
        return line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } == line.count
    }

    // MARK: State

    struct DayCounts: Equatable {
        var day: String
        var total: Int
        var insight: Int
    }

    struct State: Equatable {
        var highest: [String: Int] = [:]
        var adds: [String: DayCounts] = [:]
    }

    private func loadState() -> State {
        var state = State()
        guard let data = try? Data(contentsOf: stateFile), data.count <= 1024 * 1024,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return state }
        for (role, value) in object["highest"] as? [String: NSNumber] ?? [:] where FloatPracticeRules.isValidSession(role) {
            state.highest[role] = min(max(value.intValue, 1), FloatPracticeRules.stageNames.count)
        }
        for (role, value) in object["adds"] as? [String: [String: Any]] ?? [:] where FloatPracticeRules.isValidSession(role) {
            guard let day = value["day"] as? String else { continue }
            state.adds[role] = .init(day: day, total: (value["total"] as? NSNumber)?.intValue ?? 0,
                                     insight: (value["insight"] as? NSNumber)?.intValue ?? 0)
        }
        return state
    }

    private func saveState(_ state: State) {
        let object: [String: Any] = [
            "highest": state.highest,
            "adds": state.adds.mapValues { ["day": $0.day, "total": $0.total, "insight": $0.insight] },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        try? FloatPeerFiles.writePrivate(data, to: stateFile)
        chmod(directory.path, 0o700)
    }

    static func dayKey(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    // MARK: Summary (practice_summary, the avatar)

    /// The newest `limit` records (newest first) with the stage. No score: only the stage and how far the next one is.
    func summary(_ role: String, limit: Int = 20) -> [String: Any] {
        let list = records(role)
        let status = status(role)
        return ["session": role, "stage": status.stage, "stageName": status.stageName,
                "nextAt": status.nextAt.map { $0 as Any } ?? NSNull(),
                "records": list.suffix(limit).reversed().map { $0.json() }]
    }
}

/// The SessionStart notice: when the controller's practice stage is above the stage of the latest avatar
/// generation, the hint file's third line names it and the hook asks for a new generation.
enum FloatPracticeHint {
    static func pending(controllerStage: Int, latestAvatarStage: Int?) -> (stage: Int, name: String)? {
        guard controllerStage > (latestAvatarStage ?? 1) else { return nil }
        return (controllerStage, FloatPracticeRules.stageName(controllerStage))
    }

    /// Main thread: the controller pane's role and its stage.
    static func live(latestAvatarStage: Int?) -> (stage: Int, name: String)? {
        guard let paneID = FloatController.paneID, let role = FloatPaneRoleStore.shared.role(of: paneID) else { return nil }
        return pending(controllerStage: FloatPracticeStore.shared.highestStage(role), latestAvatarStage: latestAvatarStage)
    }
}
