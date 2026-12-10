import CryptoKit
import Foundation
import OSLog

// Shared long-term memory for all Claude sessions ("기억"). The store, tagging, bundling and
// ranking live in the bundled `mem` CLI (float/mem, Python); FloatTerm only knows who each pane
// is, feeds what it sees (peer messages, to-dos, Telegram, finished turns) and holds the timers.

/// Where the memory files live. Everything is private to the user (0700 dirs, 0600 files).
enum FloatMemoryPaths {
    static var directory: URL { FloatPaths.supportDirectory.appendingPathComponent("mem", isDirectory: true) }
    /// One file per pane: its fixed role key ("appa"). Read by the hook and by `mem` itself.
    static var panesDirectory: URL { directory.appendingPathComponent("panes", isDirectory: true) }
    /// One file per pane with a finished turn: the transcript path, left by the Stop hook.
    static var turnsDirectory: URL { directory.appendingPathComponent("turns", isDirectory: true) }
    static var database: URL { directory.appendingPathComponent("mem.db") }
    /// While this file exists, claude sessions FloatTerm launches get CLAUDE_CODE_DISABLE_AUTO_MEMORY=1
    /// (Claude Code's own markdown auto-memory off). Off by default; see FloatAutoMemory.
    static var autoMemoryOffFlag: URL { directory.appendingPathComponent("auto-memory-off") }
    /// While this file exists, SessionStart (start, resume, compact) prints the pane role's memories.
    /// Absent by default: sessions work from context and search memory only when needed (owner .
    static var recallOnFlag: URL { directory.appendingPathComponent("recall-on") }
    /// Fingerprint of the bundled memcore files the last successful ingest ran with.
    static var ingestedFingerprint: URL { directory.appendingPathComponent("ingested-fingerprint") }
    /// Stable path to the CLI for the hook script: a symlink into the app bundle.
    static var cliLink: URL { directory.appendingPathComponent("bin/mem") }
    static var bundledCLI: URL? {
        Bundle.main.resourceURL.map { $0.appendingPathComponent("mem/mem") }
    }
    static var bundledRoles: URL? {
        Bundle.main.resourceURL.map { $0.appendingPathComponent("mem/roles.json") }
    }
    /// 0600 token only FloatTerm hands to `mem`: owner speech is accepted only with it.
    static var ownerTokenFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/float-mem/owner.token")
    }
    static var telegramInbox: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/channels/floaterm/inbox.jsonl")
    }
    /// Data gathered before the feature moved into FloatTerm; copied once on first enable.
    static var legacyDatabase: URL {
        if let path = ProcessInfo.processInfo.environment["FLOATTERM_LEGACY_MEM_DB"] {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/floaterm/legacy-mem.db")
    }
}

/// The values the owner decides, kept by `mem` in mem/config.json (`mem config`).
struct FloatMemoryConfig: Equatable {
    /// Defaults: about 20 recalled rows; messages within 3 minutes form one bundle; no context total.
    static let ownerDefaults = FloatMemoryConfig(recallK: 20, bundleWindowSec: 180, contextTotalPct: 0)
    static let recallRange = 1...100
    static let windowRange = 10...3600
    /// 0 = off (fixed limits); otherwise memory stops once the session's context reaches this %.
    static let contextTotalRange = 0...95

    var recallK: Int
    var bundleWindowSec: Int
    var contextTotalPct: Int

    static var file: URL { FloatMemoryPaths.directory.appendingPathComponent("config.json") }

    static func load(_ url: URL = file) -> FloatMemoryConfig {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ownerDefaults }
        var config = ownerDefaults
        if let k = object["recall_k"] as? Int, recallRange.contains(k) { config.recallK = k }
        if let w = object["bundle_window_sec"] as? Int, windowRange.contains(w) { config.bundleWindowSec = w }
        if let p = object["context_total_pct"] as? Int, contextTotalRange.contains(p) { config.contextTotalPct = p }
        return config
    }

    var arguments: [String] {
        ["config", "--recall-k", String(recallK), "--bundle-window", String(bundleWindowSec),
         "--context-total-pct", String(contextTotalPct)]
    }
}

/// Preset name -> memory scope key: the one place for this mapping (mem/scopes.json, seeded
/// from the bundled scopes.default.json). Every new FloatTerm preset gets its own scope.
struct FloatMemoryScopes: Equatable {
    static var file: URL { FloatMemoryPaths.directory.appendingPathComponent("scopes.json") }
    static var bundledDefault: URL? { Bundle.main.resourceURL.map { $0.appendingPathComponent("mem/scopes.default.json") } }
    static let reserved: Set<String> = ["owner", "peer"]
    static let comment = "Preset name -> memory scope key. Floaterm adds a scope for every new preset. Edit here to rename or merge scopes."

    private(set) var presets: [String: String]

    static func load(_ url: URL?) -> FloatMemoryScopes {
        guard let url, let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["presets"] as? [String: Any] else { return FloatMemoryScopes(presets: [:]) }
        var presets: [String: String] = [:]
        for (name, value) in raw {
            if let key = value as? String, FloatMemoryText.isSafe(key, FloatMemoryText.roleKeyPattern), !reserved.contains(key) {
                presets[name] = key
            }
        }
        return FloatMemoryScopes(presets: presets)
    }

    /// Same rule as roles.scope_key_for in the CLI: ASCII slug of the name, else "p" + 10 hex of SHA-256.
    static func key(forPreset name: String, taken: Set<String>) -> String {
        let letters: ClosedRange<Unicode.Scalar> = "a"..."z"
        let digits: ClosedRange<Unicode.Scalar> = "0"..."9"
        let kept = name.lowercased().unicodeScalars.filter { letters.contains($0) || digits.contains($0) }
        let slug = String(String.UnicodeScalarView(kept).prefix(24))
        if !slug.isEmpty, !taken.contains(slug), !reserved.contains(slug) { return slug }
        let digest = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
        return "p" + digest.prefix(10)
    }

    /// The scope of a preset, adding one when the preset is new. Returns whether the map changed.
    @discardableResult
    mutating func ensure(_ preset: String) -> (key: String, changed: Bool) {
        if let key = presets[preset] { return (key, false) }
        let key = Self.key(forPreset: preset, taken: Set(presets.values))
        presets[preset] = key
        return (key, true)
    }

    func label(_ key: String) -> String? {
        presets.filter { $0.value == key }.keys.sorted().first
    }

    func save(to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: ["_comment": Self.comment, "presets": presets],
                                              options: [.prettyPrinted, .sortedKeys])
        try FloatMemory.writePrivately(String(decoding: data, as: UTF8.self) + "\n", to: url)
    }
}

/// Fallback role table (float/mem/roles.json) for panes without a preset:
/// session name (alias, then pattern) > cwd pattern. Same rules as the CLI.
struct FloatMemoryRoleTable: Decodable {
    struct Role: Decodable {
        let key: String
        let label: String
        let aliases: [String]
        let sessionPatterns: [String]
        let cwdPatterns: [String]

        enum CodingKeys: String, CodingKey {
            case key, label, aliases
            case sessionPatterns = "session_patterns"
            case cwdPatterns = "cwd_patterns"
        }
    }

    let roles: [Role]

    static func load(_ url: URL?) -> FloatMemoryRoleTable? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(FloatMemoryRoleTable.self, from: data)
    }

    func label(_ key: String) -> String {
        roles.first { $0.key == key }?.label ?? key
    }

    /// Role key for a pane without a preset, or nil. Never "owner" or "peer": a pane is always a session.
    func resolve(sessionName: String?, cwd: String?) -> String? {
        let found = rawResolve(sessionName: sessionName, cwd: cwd)
        return found == "owner" || found == "peer" ? nil : found
    }

    private func rawResolve(sessionName: String?, cwd: String?) -> String? {
        if let name = sessionName?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
            let lower = name.lowercased()
            let trimmed = lower.hasSuffix("세션") ? String(lower.dropLast(2)) : lower
            for role in roles {
                let names = Set([role.key.lowercased(), role.label.lowercased()] + role.aliases.map { $0.lowercased() })
                if names.contains(lower) || names.contains(trimmed) { return role.key }
            }
            for role in roles where role.sessionPatterns.contains(where: { Self.matches($0, name, caseInsensitive: true) }) {
                return role.key
            }
        }
        if let cwd, !cwd.isEmpty {
            for role in roles where role.cwdPatterns.contains(where: { Self.matches($0, cwd, caseInsensitive: false) }) {
                return role.key
            }
        }
        return nil
    }

    private static func matches(_ pattern: String, _ text: String, caseInsensitive: Bool) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : []) else {
            return false
        }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

/// Pure text and argument builders (unit-tested).
enum FloatMemoryText {
    /// Stored form of a message one session typed into another.
    static func peer(fromLabel: String, toLabel: String, text: String) -> String {
        "[\(fromLabel) → \(toLabel)] \(text)"
    }

    static func todo(_ todo: FloatTodo, assignee: String) -> String {
        var parts = ["할 일 [\(todo.status.label)] \(todo.title)"]
        let detail = todo.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !detail.isEmpty { parts.append(detail) }
        parts.append("담당: \(assignee)")
        if let reply = todo.ownerReply?.trimmingCharacters(in: .whitespacesAndNewlines), !reply.isEmpty {
            parts.append("오너 답: \(reply)")
        }
        return parts.joined(separator: " — ")
    }

    /// One `mem add-many` line for a to-do. Owner-created to-dos travel on the owner channel.
    /// textEdited: the title or detail was rewritten, so mem deletes the old rows for good
    /// (an edited to-do keeps its old text nowhere, not even in search).
    static func todoLine(_ todo: FloatTodo, assignee: String, textEdited: Bool = false) -> [String: Any] {
        var line: [String: Any] = [
            "scope": "controller", "source": "todo:\(todo.id)", "kind": "todo",
            "text": Self.todo(todo, assignee: assignee), "replace_source": true,
        ]
        if textEdited { line["purge_previous"] = true }
        switch todo.createdBy {
        case .owner:
            line["from"] = "owner"
            line["channel"] = "todo-owner"
        case .controller:
            line["from"] = "controller"
        case .session, .peer, .app:
            break
        }
        return line
    }

    static func assigneeLabel(_ assignee: FloatTodoAssignee?, live: [FloatLiveSession], controllerPaneID: String?) -> String {
        switch assignee {
        case .owner: return "오너"
        case .controller, nil: return "컨트롤러"
        case .session(let id):
            guard let session = live.first(where: { $0.sessionID == id }) else { return "세션" }
            return FloatTodoLabels.sessionLabel(session, controllerPaneID: controllerPaneID)
        case .agent(let id):
            return FloatTodoAssignee.agentName(id)
        }
    }

    static func todoSignature(_ todo: FloatTodo) -> String {
        [todo.title, todo.detail, todo.status.rawValue, todo.assignee?.stored ?? "", todo.ownerReply ?? ""]
            .joined(separator: "\u{1F}")
    }

    /// The part only the controller can rewrite; a change here means the old text must go.
    static func todoText(_ todo: FloatTodo) -> String {
        [todo.title, todo.detail].joined(separator: "\u{1F}")
    }

    /// How a finished turn may be fed. Only the pane's own transcript carries the owner token.
    enum TurnFeed: Equatable {
        case owner      // the pane's own session transcript: user lines are the owner
        case untrusted  // a Claude transcript, but not this pane's: fed without the token
        case reject     // not a Claude transcript at all
    }

    static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// True for files under ~/.claude/projects/ or ~/.claude-profiles/<profile>/projects/ (symlinks resolved).
    static func isTranscriptPath(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return false }
        let real = resolved(path)
        guard real.hasSuffix(".jsonl") else { return false }
        let base = resolved(home)
        if real.hasPrefix(base + "/.claude/projects/") { return true }
        let profiles = base + "/.claude-profiles/"
        guard real.hasPrefix(profiles) else { return false }
        let rest = real.dropFirst(profiles.count).split(separator: "/", omittingEmptySubsequences: false)
        return rest.count >= 3 && !rest[0].isEmpty && rest[1] == "projects"
    }

    static func turnFeed(path: String, paneTranscript: String?, home: String = NSHomeDirectory()) -> TurnFeed {
        guard isTranscriptPath(path, home: home) else { return .reject }
        guard let paneTranscript, isTranscriptPath(paneTranscript, home: home),
              resolved(paneTranscript) == resolved(path) else { return .untrusted }
        return .owner
    }

    static func bundleKey(role: String, paneID: String) -> String {
        "pane:\(role):\(paneID)"
    }

    nonisolated(unsafe) static let paneIDPattern = try! NSRegularExpression(pattern: "^[A-Za-z0-9-]{1,64}$")
    nonisolated(unsafe) static let roleKeyPattern = try! NSRegularExpression(pattern: "^[a-z0-9]{1,32}$")

    static func isSafe(_ value: String, _ pattern: NSRegularExpression) -> Bool {
        pattern.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }
}

/// Runs the `mem` CLI on two serial queues. Background work (ingest, flush, add-many) calls the remote tagger, up to
/// 60 s per host, so a session's note_* call queued behind it ran past the MCP's 45 s wait (no response
/// to note_set and note_delete). Notes are local, quick SQLite writes and get their own queue; SQLite's busy timeout
/// covers the rare overlap. Text goes on STDIN, never argv. The owner token is passed only when asked for.
enum FloatMemoryCLI {
    private static let logger = Logger(subsystem: "do.float.term", category: "memory")
    private static let queue = DispatchQueue(label: "do.float.term.memory", qos: .utility)
    private static let noteQueue = DispatchQueue(label: "do.float.term.memory.notes", qos: .userInitiated)

    enum Lane: Equatable {
        case background, notes
    }

    /// `note …` (the session's own note tools) skips the background queue.
    static func lane(for args: [String]) -> Lane {
        args.first == "note" ? .notes : .background
    }
    /// Tests swap this out.
    nonisolated(unsafe) static var runner: (_ args: [String], _ stdin: String?, _ ownerToken: Bool, _ done: ((Int32, Data) -> Void)?) -> Void = launch

    static func run(_ args: [String], stdin: String? = nil, ownerToken: Bool = false, done: ((Int32, Data) -> Void)? = nil) {
        runner(args, stdin, ownerToken, done)
    }

    /// The environment `mem` runs with. No FLOATTERM_PANE_ID: FloatTerm itself is not a pane.
    static func environment(token: String?) -> [String: String] {
        var env = [
            "HOME": NSHomeDirectory(),
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "LANG": "en_US.UTF-8",
            "MEM_DB": FloatMemoryPaths.database.path,
            "PYTHONDONTWRITEBYTECODE": "1",
        ]
        if let token { env["MEM_OWNER_TOKEN"] = token }
        // The embedded tagger (or the user's own MEM_TAGGER_URL); nothing while neither is up.
        env.merge(FloatTaggerServer.currentEnvironment()) { _, tagger in tagger }
        return env
    }

    private static func launch(_ args: [String], _ stdin: String?, _ ownerToken: Bool, _ done: ((Int32, Data) -> Void)?) {
        (lane(for: args) == .notes ? noteQueue : queue).async {
            guard let cli = FloatMemory.cliURL else {
                logger.notice("mem CLI not found; skipped")
                DispatchQueue.main.async { done?(127, Data()) }
                return
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            // -B: never write __pycache__ into the signed bundle (it breaks the code signature).
            process.arguments = ["python3", "-B", cli.path] + args
            process.environment = environment(token: ownerToken ? FloatMemory.ownerToken() : nil)
            let input = Pipe()
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                logger.error("mem did not start: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async { done?(126, Data()) }
                return
            }
            let writer = input.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            if let stdin { try? writer.write(contentsOf: Data(stdin.utf8)) }
            try? writer.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let status = process.terminationStatus
            if status != 0 {
                logger.error("mem \(args.first ?? "", privacy: .public) exited with status \(status, privacy: .public)")
            }
            DispatchQueue.main.async { done?(status, data) }
        }
    }
}

/// Wires panes, to-dos, peer messages and Telegram into `mem`. Main thread only.
/// Turns off Claude Code's built-in markdown auto-memory for claude sessions FloatTerm launches only.
/// Env var, not settings: CLAUDE_CODE_DISABLE_AUTO_MEMORY=1 is read first (auto-memory mode "off"),
/// so it wins over autoMemoryEnabled. Sessions started outside FloatTerm are untouched.
/// Whether SessionStart injects recalled memories (FloatMemoryPaths.recallOnFlag). Off by default; the
/// hook reads the file on every start, so a change applies to the next start without a restart.
enum FloatRecallInjection {
    nonisolated static func isOn(flag: URL = FloatMemoryPaths.recallOnFlag) -> Bool {
        FileManager.default.fileExists(atPath: flag.path)
    }

    static func set(_ on: Bool, flag: URL = FloatMemoryPaths.recallOnFlag) throws {
        if on {
            try FileManager.default.createDirectory(at: flag.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: flag)
        } else if FileManager.default.fileExists(atPath: flag.path) {
            try FileManager.default.removeItem(at: flag)
        }
    }
}

enum FloatAutoMemory {
    static let assignment = "CLAUDE_CODE_DISABLE_AUTO_MEMORY=1 "

    /// Read on every launch, so flipping the flag applies to the next launch without a restart.
    nonisolated static func isOff(flag: URL = FloatMemoryPaths.autoMemoryOffFlag) -> Bool {
        FileManager.default.fileExists(atPath: flag.path)
    }

    /// Typed before a claude command when the flag is on; empty for anything else.
    static func prefix(for command: String, off: Bool) -> String {
        off && FloatClaudeCommand.isClaude(command) ? assignment : ""
    }
}

@MainActor
final class FloatMemory {
    static let shared = FloatMemory()
    nonisolated static let enabledKey = "FloatMemoryEnabled"
    private static let logger = Logger(subsystem: "do.float.term", category: "memory")

    static let roleRefreshInterval: TimeInterval = 20
    static let turnsInterval: TimeInterval = 10
    static let flushInterval: TimeInterval = 60
    static let inboxInterval: TimeInterval = 30

    private var timers: [Timer] = []
    private var todoObserver: NSObjectProtocol?
    private var todoSnapshot: [String: String] = [:]
    private var todoTextSnapshot: [String: String] = [:]
    private var inboxStamp: Date?
    /// The inbox changed and its bundle has not been ingested after closing yet.
    private var inboxOpen = false
    private(set) var roles: FloatMemoryRoleTable?
    private(set) var scopes = FloatMemoryScopes.load(nil)
    private var written: [String: String] = [:]

    nonisolated static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    nonisolated static var cliURL: URL? {
        if let bundled = FloatMemoryPaths.bundledCLI, FileManager.default.fileExists(atPath: bundled.path) {
            return bundled
        }
        return nil
    }

    var isRunning: Bool { !timers.isEmpty }

    // MARK: Lifecycle

    func startIfEnabled() {
        guard Self.isEnabled else { return }
        start()
    }

    func start() {
        guard !isRunning else { return }
        guard Self.cliURL != nil else {
            Self.logger.notice("memory: bundled mem CLI missing; not started")
            return
        }
        do {
            try Self.prepareDirectories()
            try Self.ensureOwnerToken()
            try Self.linkCLI()
            Self.migrateLegacyDatabase()
        } catch {
            Self.logger.error("memory: setup failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        roles = FloatMemoryRoleTable.load(FloatMemoryPaths.bundledRoles)
        Self.seedScopes()
        scopes = FloatMemoryScopes.load(FloatMemoryScopes.file)
        refreshPaneRoles()
        todoSnapshot = [:]
        todoTextSnapshot = [:]
        recordTodoChanges()
        todoObserver = NotificationCenter.default.addObserver(
            forName: FloatTodoStore.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recordTodoChanges() }
        }
        schedule(Self.roleRefreshInterval) { $0.refreshPaneRoles() }
        schedule(Self.turnsInterval) { $0.processTurns() }
        schedule(Self.flushInterval) { _ in FloatMemoryCLI.run(["flush"], ownerToken: true) }
        schedule(Self.inboxInterval) { $0.pollInbox() }
        schedule(FloatDreamTrigger.interval) { _ in FloatDreamTrigger.shared.tick() }  // 꿈: idle panes, Haiku subagent
        FloatDreamAgent.installAll()  // the Read-only dream-haiku agent in every Claude profile
        FloatTagger.shared.start()  // model from Hugging Face (asks once) + bundled llama-server
        FloatMemoryCLI.run(["flush"], ownerToken: true)
        ingestAfterMemcoreChange()
        Self.logger.notice("memory started")
    }

    /// Ingest is otherwise triggered only by the Telegram inbox and the manual button, so a new
    /// memcore (new sources, scopes, tagging) would sit unapplied. One ingest per bundled-code change;
    /// the fingerprint is saved only when the ingest succeeds, so a failed one retries next launch.
    private func ingestAfterMemcoreChange() {
        guard let fingerprint = Self.bundledFingerprint() else { return }
        let saved = try? String(contentsOf: FloatMemoryPaths.ingestedFingerprint, encoding: .utf8)
        guard saved != fingerprint else { return }
        FloatMemoryCLI.run(["ingest"], ownerToken: true) { code, _ in
            guard code == 0 else {
                Self.logger.error("memory: ingest after memcore change failed (mem \(code, privacy: .public))")
                return
            }
            try? fingerprint.write(to: FloatMemoryPaths.ingestedFingerprint, atomically: true, encoding: .utf8)
            Self.logger.notice("memory: ingested after memcore change")
        }
    }

    /// SHA-256 over the bundled mem CLI, its roles/scope JSON and memcore/*.py (Resources/mem).
    nonisolated static func bundledFingerprint() -> String? {
        guard let cli = FloatMemoryPaths.bundledCLI else { return nil }
        let root = cli.deletingLastPathComponent()
        let fm = FileManager.default
        guard let paths = try? fm.subpathsOfDirectory(atPath: root.path) else { return nil }
        let names = paths.filter { $0 == "mem" || $0.hasSuffix(".json") || ($0.hasPrefix("memcore/") && $0.hasSuffix(".py")) }
            .sorted()
        guard !names.isEmpty else { return nil }
        var hasher = SHA256()
        for name in names {
            guard let data = fm.contents(atPath: root.appendingPathComponent(name).path) else { return nil }
            hasher.update(data: Data(name.utf8))
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func stop() {
        FloatTagger.shared.stop()
        timers.forEach { $0.invalidate() }
        timers = []
        if let todoObserver { NotificationCenter.default.removeObserver(todoObserver) }
        todoObserver = nil
        // Without role files the hook stays silent in every pane.
        try? FileManager.default.removeItem(at: FloatMemoryPaths.panesDirectory)
        written = [:]
    }

    private func schedule(_ interval: TimeInterval, _ body: @escaping (FloatMemory) -> Void) {
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                body(self)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        timers.append(timer)
    }

    // MARK: Setup helpers

    nonisolated static func prepareDirectories() throws {
        let fm = FileManager.default
        for dir in [FloatMemoryPaths.directory, FloatMemoryPaths.panesDirectory, FloatMemoryPaths.turnsDirectory,
                    FloatMemoryPaths.cliLink.deletingLastPathComponent()] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }

    /// Creates the 0600 owner token once (32 random bytes, hex).
    nonisolated static func ensureOwnerToken(at url: URL = FloatMemoryPaths.ownerTokenFile) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        if fm.fileExists(atPath: url.path) {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CocoaError(.fileWriteUnknown)
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        guard fm.createFile(atPath: url.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    nonisolated static func ownerToken(at url: URL = FloatMemoryPaths.ownerTokenFile) -> String? {
        (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func linkCLI() throws {
        guard let target = cliURL else { return }
        let fm = FileManager.default
        let link = FloatMemoryPaths.cliLink
        if (try? fm.destinationOfSymbolicLink(atPath: link.path)) == target.path { return }
        try? fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
    }

    private static func migrateLegacyDatabase() {
        let fm = FileManager.default
        let target = FloatMemoryPaths.database
        guard !fm.fileExists(atPath: target.path), fm.fileExists(atPath: FloatMemoryPaths.legacyDatabase.path) else { return }
        do {
            try fm.copyItem(at: FloatMemoryPaths.legacyDatabase, to: target)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            logger.notice("memory: imported the earlier database")
        } catch {
            logger.error("memory: legacy import failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Pane roles

    /// Display name of a scope: the role table's label, else the preset name.
    func label(_ key: String) -> String {
        if let roles, roles.roles.contains(where: { $0.key == key }) { return roles.label(key) }
        return scopes.label(key) ?? key
    }

    func role(ofPane paneID: String) -> String? {
        written[paneID.uppercased()]
    }

    /// Writes panes/<paneID> = role for every pane (controller pane is always "controller").
    func refreshPaneRoles() {
        syncPresetScopes()
        var seen = Set<String>()
        for entry in FloatControllerTools.allPanes() {
            let id = entry.pane.id.uuidString
            seen.insert(id)
            updateRole(for: entry.pane)
        }
        for stale in written.keys where !seen.contains(stale) {
            try? FileManager.default.removeItem(at: FloatMemoryPaths.panesDirectory.appendingPathComponent(stale))
            written.removeValue(forKey: stale)
        }
    }

    /// Every preset has a scope, so a new preset gets one before its first pane starts.
    private func syncPresetScopes() {
        var changed = false
        for preset in FloatPresetStore.shared.presets where !preset.name.isEmpty {
            changed = scopes.ensure(preset.name).changed || changed
        }
        if changed { saveScopes() }
    }

    private func saveScopes() {
        do { try scopes.save(to: FloatMemoryScopes.file) } catch {
            Self.logger.error("memory: scopes.json not written")
        }
    }

    private static func seedScopes() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: FloatMemoryScopes.file.path), let seed = FloatMemoryScopes.bundledDefault else { return }
        try? FloatMemoryScopes.load(seed).save(to: FloatMemoryScopes.file)
    }

    /// Called when a pane gets its launch info (preset launch, layout restore).
    func launchChanged(_ pane: Ghostty.SurfaceView) {
        guard Self.isEnabled, isRunning else { return }
        updateRole(for: pane)
    }

    private func updateRole(for pane: Ghostty.SurfaceView) {
        let id = pane.id.uuidString
        let status = FloatUsageMonitor.shared.byPane[id]
        let role: String?
        if FloatController.isController(id) {
            role = "controller"
        } else if let preset = pane.floatLaunch?.presetName, !preset.isEmpty {
            let (key, changed) = scopes.ensure(preset)  // the preset is the scope
            if changed { saveScopes() }
            role = key
        } else {
            role = roles?.resolve(sessionName: status?.sessionName, cwd: status?.cwd ?? pane.pwd)
        }
        let file = FloatMemoryPaths.panesDirectory.appendingPathComponent(id)
        guard let role, FloatMemoryText.isSafe(role, FloatMemoryText.roleKeyPattern) else {
            if written.removeValue(forKey: id) != nil { try? FileManager.default.removeItem(at: file) }
            return
        }
        guard written[id] != role else { return }
        do {
            try Self.writePrivately(role + "\n", to: file)
            written[id] = role
        } catch {
            Self.logger.error("memory: role file not written")
        }
    }

    nonisolated static func writePrivately(_ text: String, to url: URL) throws {
        let tmp = url.appendingPathExtension("tmp")
        let fm = FileManager.default
        try? fm.removeItem(at: tmp)
        guard fm.createFile(atPath: tmp.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        _ = try fm.replaceItemAt(url, withItemAt: tmp, options: .usingNewMetadataOnly)
        // replaceItemAt can carry over the old file's mode; private files are always 0600.
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: Inputs

    /// A message the controller typed into another pane (pane_send_text).
    func recordPeer(fromPaneID: String, toPaneID: String, text: String) {
        guard isRunning else { return }
        let from = role(ofPane: fromPaneID) ?? (FloatController.isController(fromPaneID) ? "controller" : "peer")
        guard let to = role(ofPane: toPaneID) else { return }
        let line: [String: Any] = [
            "scope": to, "source": "peer:\(Int(Date().timeIntervalSince1970 * 1000))",
            "text": FloatMemoryText.peer(fromLabel: label(from), toLabel: label(to), text: text),
            "from": from, "to": to,
        ]
        addMany([line], ownerToken: false)
    }

    /// Stores new or changed to-dos; deleted ones are hidden. One CLI call per change set.
    func recordTodoChanges() {
        let store = FloatTodoStore.shared
        let live = FloatTodoSessions.live()
        var lines: [[String: Any]] = []
        var next: [String: String] = [:]
        var nextText: [String: String] = [:]
        // Archived (done) ones too, so finishing a to-do still reaches memory.
        for todo in store.todos + store.archived {
            // Another Floaterm's text stays out of memory.
            guard !todo.createdBy.isUntrusted else { continue }
            let signature = FloatMemoryText.todoSignature(todo)
            let text = FloatMemoryText.todoText(todo)
            next[todo.id] = signature
            nextText[todo.id] = text
            guard todoSnapshot[todo.id] != signature else { continue }
            let edited = todoTextSnapshot[todo.id].map { $0 != text } ?? false
            lines.append(FloatMemoryText.todoLine(todo, assignee: FloatMemoryText.assigneeLabel(
                todo.assignee, live: live, controllerPaneID: FloatController.paneID), textEdited: edited))
        }
        for id in todoSnapshot.keys where next[id] == nil && store.deletedTodo(id: id) != nil {
            lines.append(["retire_source": "todo:\(id)"])
        }
        todoSnapshot = next
        todoTextSnapshot = nextText
        addMany(lines, ownerToken: true)
    }

    private func addMany(_ lines: [[String: Any]], ownerToken: Bool) {
        let body = lines.compactMap { line -> String? in
            guard let data = try? JSONSerialization.data(withJSONObject: line) else { return nil }
            return String(data: data, encoding: .utf8)
        }.joined(separator: "\n")
        guard !body.isEmpty else { return }
        FloatMemoryCLI.run(["add-many"], stdin: body + "\n", ownerToken: ownerToken)
    }

    /// Finished turns left by the Stop hook: FloatTerm feeds them with the owner token,
    /// so the owner's typing in a pane counts as the owner (a pane alone cannot claim that).
    func processTurns() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: FloatMemoryPaths.turnsDirectory, includingPropertiesForKeys: nil) else { return }
        for file in files {
            let paneID = file.lastPathComponent
            let path = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            try? fm.removeItem(at: file)
            guard FloatMemoryText.isSafe(paneID, FloatMemoryText.paneIDPattern),
                  let role = role(ofPane: paneID) else { continue }
            let known = FloatUsageMonitor.shared.byPane[paneID.uppercased()]?.transcriptPath
            let feed = FloatMemoryText.turnFeed(path: path, paneTranscript: known)
            guard feed != .reject else { continue }
            FloatMemoryCLI.run(["feed-transcript", "--final", "--key", FloatMemoryText.bundleKey(role: role, paneID: paneID),
                                "--speaker", role, path], ownerToken: feed == .owner)
        }
    }

    /// Telegram: ingest when the inbox changes, and once more after the bundle window has passed
    /// with no change, so the last owner burst closes (window = owner setting).
    func pollInbox(now: Date = Date()) {
        let stamp = (try? FileManager.default.attributesOfItem(atPath: FloatMemoryPaths.telegramInbox.path))?[.modificationDate] as? Date
        guard let stamp else { return }
        if stamp != inboxStamp {
            inboxStamp = stamp
            inboxOpen = true
            FloatMemoryCLI.run(["ingest"], ownerToken: true)
            return
        }
        let window = TimeInterval(FloatMemoryConfig.load().bundleWindowSec)
        if inboxOpen, now.timeIntervalSince(stamp) > window {
            inboxOpen = false
            FloatMemoryCLI.run(["ingest"], ownerToken: true)
        }
    }

    func ingestNow(done: ((Int32, Data) -> Void)? = nil) {
        FloatMemoryCLI.run(["ingest"], ownerToken: true, done: done)
    }
}

/// Installs/removes the memory hooks in ~/.claude/settings.json (next to FloatClaudeBridge's).
/// SessionStart prints the pane's notes, plus the role's top memories only when recall injection is on
/// (otherwise one line on how to search); Stop leaves the transcript path for FloatTerm.
enum FloatMemoryBridge {
    private static let logger = Logger(subsystem: "do.float.term", category: "memory")
    static var hookScriptURL: URL { hookScriptURL(at: .live) }

    static func hookScriptURL(at location: FloatClaudeBridge.Location) -> URL {
        location.supportDirectory.appendingPathComponent("claude-mem-hook.sh")
    }
    // UserPromptSubmit: memories ranked by relevance to the prompt (mem topic), sized by the room left before the
    // owner's context line up to topic_max_chars (--usage hands mem this pane's status line).
    static let events: [(event: String, timeout: Int)] = [("SessionStart", 10), ("UserPromptSubmit", 8), ("Stop", 5)]

    /// Silent except SessionStart's recall block; always exits 0 so it never blocks Claude.
    static let hookScript = #"""
    #!/bin/sh
    # FloatTerm memory hook. SessionStart: print this pane's memories. Stop: leave the transcript path for FloatTerm.
    ev="$1"
    id="${FLOATTERM_PANE_ID:-}"
    case "$id" in ""|*[!A-Za-z0-9-]*) cat >/dev/null; exit 0 ;; esac
    dir="$HOME/Library/Application Support/FloatTerm/mem"
    role=$(head -n 1 "$dir/panes/$id" 2>/dev/null)
    case "$role" in ""|*[!a-z0-9]*) cat >/dev/null; exit 0 ;; esac
    input=$(cat)
    # This pane's Claude Code status line: mem caps recall/topic by the owner's context total with it.
    usage="$HOME/Library/Application Support/FloatTerm/usage/$id.json"
    case "$ev" in
      SessionStart)
        # Auto lists: names only, never their rows; panes and accounts are controller-only.
        lists=$(ls "$HOME/.config/floaterm/lists" 2>/dev/null | sed -n 's/^\([a-z0-9-]\{1,32\}\)\.json$/\1/p' | grep -vxE 'panes|accounts' | tr '\n' ' ' | sed 's/ *$//; s/ /, /g')
        [ -n "$lists" ] && printf '[목록] 쓸 수 있는 목록: %s. 직접 조사하기 전에 list_get 먼저 (check refresh time via lists_all).\n' "$lists"
        cli="$dir/bin/mem"
        [ -e "$cli" ] || exit 0
        py=$(command -v python3 2>/dev/null || echo /usr/bin/python3)
        if [ -e "$dir/recall-on" ]; then
          printf '%s' "$input" | MEM_DB="$dir/mem.db" "$py" -B "$cli" recall --scope "$role" --usage "$usage" 2>/dev/null
        else
          printf '[기억] 자동 주입은 꺼져 있어. Search only when needed: MEM_DB="%s/mem.db" python3 "%s" search "키워드" --scope %s\n' "$dir" "$cli" "$role"
        fi
        # The session's own notes (note_set): task for this pane, carry for its role.
        MEM_DB="$dir/mem.db" "$py" -B "$cli" note render --pane "$id" --scope "$role" 2>/dev/null
        # The controller's avatar: a new model draws a new generation (avatar-hint: controller pane, latest model).
        hint="$HOME/Library/Application Support/FloatTerm/avatar-hint"
        ctl=$(sed -n 1p "$hint" 2>/dev/null | tr 'a-z' 'A-Z')
        if [ -n "$ctl" ] && [ "$ctl" = "$(printf '%s' "$id" | tr 'a-z' 'A-Z')" ]; then
          want=$(sed -n 2p "$hint" 2>/dev/null)
          flat=$(printf '%s' "$input" | tr '\n' ' ')
          model=$(printf '%s' "$flat" | sed -n 's/.*"model" *: *"\([^"]*\)".*/\1/p')
          [ -n "$model" ] || model=$(printf '%s' "$flat" | sed -n 's/.*"model" *: *{[^}]*"id" *: *"\([^"]*\)".*/\1/p')
          if [ -z "$want" ]; then
            printf '[아바타] 아직 네 아바타가 없어. Draw it yourself via avatar_save and leave the first 세대 (modelID=your model ID).\n'
          elif [ -z "$model" ]; then
            printf '[아바타] 최신 세대는 %s 가 그렸어. If your model ID differs, view previous 세대 via avatar_list·avatar_get and draw a new 세대 via avatar_save.\n' "$want"
          elif [ "$model" != "$want" ]; then
            printf '[아바타] 모델이 바뀌었어 (%s → %s). Refer to previous 세대 via avatar_list·avatar_get and draw a new 세대 via avatar_save.\n' "$want" "$model"
          fi
          # Practice stage above the latest generation's (third line, e.g. "3 다짐").
          stage=$(sed -n 3p "$hint" 2>/dev/null)
          if [ -n "$stage" ]; then
            printf '[아바타] 수행 단계가 올랐어 (%s). View previous 세대 via avatar_list·avatar_get, read 수행 요약 via practice_summary, then draw a new 세대 via avatar_save (with stage·practiceRefs).\n' "$stage"
          fi
        fi
        ;;
      UserPromptSubmit)
        # Newest memories on this prompt's rare words; prints nothing for short or common prompts.
        cli="$dir/bin/mem"
        [ -e "$cli" ] || exit 0
        py=$(command -v python3 2>/dev/null || echo /usr/bin/python3)
        printf '%s' "$input" | MEM_DB="$dir/mem.db" "$py" -B "$cli" topic --hook-json --scope "$role" --usage "$usage" 2>/dev/null
        ;;
      Stop)
        tp=$(printf '%s' "$input" | tr '\n' ' ' | sed -n 's/.*"transcript_path" *: *"\([^"]*\)".*/\1/p')
        if [ -n "$tp" ]; then
          mkdir -p "$dir/turns"
          printf '%s\n' "$tp" > "$dir/turns/$id.tmp" && mv -f "$dir/turns/$id.tmp" "$dir/turns/$id"
        fi
        ;;
    esac
    exit 0

    """#

    static var isInstalled: Bool { isInstalled(at: .live) }

    static func isInstalled(at location: FloatClaudeBridge.Location) -> Bool {
        guard let settings = try? FloatClaudeBridge.readSettings(at: location) else { return false }
        return !hooksNeedInstall(settings["hooks"] as? [String: Any] ?? [:], at: location)
    }

    /// Hooks in place and the script on disk is the current one.
    static func isCurrent(at location: FloatClaudeBridge.Location) -> Bool {
        isInstalled(at: location) && (try? String(contentsOf: hookScriptURL(at: location), encoding: .utf8)) == hookScript
    }

    static func install(at location: FloatClaudeBridge.Location = .live) throws {
        let script = hookScriptURL(at: location)
        try FileManager.default.createDirectory(at: location.supportDirectory, withIntermediateDirectories: true)
        try hookScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        var settings = try FloatClaudeBridge.readSettings(at: location) ?? [:]
        try FloatClaudeBridge.backupSettingsOnce(at: location)
        settings["hooks"] = adding(to: removing(from: settings["hooks"] as? [String: Any] ?? [:], at: location), at: location)
        try FloatClaudeBridge.writeSettings(settings, at: location)
    }

    static func uninstall(at location: FloatClaudeBridge.Location = .live) throws {
        guard var settings = try FloatClaudeBridge.readSettings(at: location) else { return }
        let hooks = removing(from: settings["hooks"] as? [String: Any] ?? [:], at: location)
        if hooks.isEmpty { settings.removeValue(forKey: "hooks") } else { settings["hooks"] = hooks }
        try FloatClaudeBridge.writeSettings(settings, at: location)
    }

    /// Rewrites an outdated script while the feature is on (app updates change the hook).
    static func upgradeIfInstalled() {
        guard FloatMemory.isEnabled else { return }
        let current = (try? String(contentsOf: hookScriptURL, encoding: .utf8)) == hookScript
        if current, isInstalled { return }
        do { try install() } catch {
            logger.error("memory hook upgrade failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func command(_ event: String, at location: FloatClaudeBridge.Location = .live) -> String {
        "\(FloatClaudeBridge.shellQuoted(hookScriptURL(at: location).path)) \(event)"
    }

    static func hooksNeedInstall(_ hooks: [String: Any], at location: FloatClaudeBridge.Location = .live) -> Bool {
        events.contains { event, _ in
            let groups = hooks[event] as? [[String: Any]] ?? []
            return !groups.contains { group in
                (group["hooks"] as? [[String: Any]] ?? []).contains { ($0["command"] as? String) == command(event, at: location) }
            }
        }
    }

    static func adding(to hooks: [String: Any], at location: FloatClaudeBridge.Location = .live) -> [String: Any] {
        var result = hooks
        for (event, timeout) in events {
            var groups = result[event] as? [[String: Any]] ?? []
            groups.append(["hooks": [["type": "command", "command": command(event, at: location), "timeout": timeout]]])
            result[event] = groups
        }
        return result
    }

    /// Removes only our groups (matched by the script's full path); everything else stays.
    static func removing(from hooks: [String: Any], at location: FloatClaudeBridge.Location = .live) -> [String: Any] {
        FloatClaudeBridge.removingGroups(from: hooks, runningScript: hookScriptURL(at: location).path)
    }

    /// Turns the whole feature on or off: hooks + FloatTerm side.
    @MainActor
    static func setEnabled(_ on: Bool) throws {
        if on {
            try install()
            FloatMemory.isEnabled = true
            FloatMemory.shared.start()
        } else {
            FloatMemory.isEnabled = false
            FloatMemory.shared.stop()
            try uninstall()
        }
    }
}
