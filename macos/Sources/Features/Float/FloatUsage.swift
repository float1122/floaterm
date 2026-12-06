import AppKit
import Combine
import OSLog

/// One rate-limit window reported by Claude Code (5-hour or 7-day).
struct FloatRateWindow: Codable, Equatable {
    var usedPercentage: Double
    var resetsAt: Date?

    /// Once the reset time passed, the stored percentage is stale: the window is fresh.
    func effective(at now: Date = Date()) -> FloatRateWindow {
        guard let resetsAt, resetsAt <= now else { return self }
        return FloatRateWindow(usedPercentage: 0, resetsAt: nil)
    }
}

/// The latest Claude Code status-line payload for one pane.
struct FloatClaudeStatus: Equatable {
    var paneID: String
    var sessionID: String?
    var modelName: String?
    var contextUsedPercentage: Double?
    var fiveHour: FloatRateWindow?
    var sevenDay: FloatRateWindow?
    var updatedAt: Date
    /// CLAUDE_CONFIG_DIR the session ran with ("" = default login).
    var configDirectory: String = ""
    /// Name of the Claude session (`/rename`), when Claude reports one.
    var sessionName: String?
    /// Working directory Claude reports for the session.
    var cwd: String?
    /// The session's transcript file, as Claude reports it (memory binds finished turns to it).
    var transcriptPath: String? = nil

    /// Parses the JSON Claude Code feeds to a status-line command. Unknown or
    /// missing fields are tolerated; only fields we display are read.
    static func parse(_ data: Data, paneID: String, updatedAt: Date) -> FloatClaudeStatus? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let model = root["model"] as? [String: Any]
        let context = root["context_window"] as? [String: Any]
        let limits = root["rate_limits"] as? [String: Any]
        return FloatClaudeStatus(
            paneID: paneID,
            sessionID: root["session_id"] as? String,
            modelName: (model?["display_name"] as? String) ?? (model?["id"] as? String),
            contextUsedPercentage: number(context?["used_percentage"]),
            fiveHour: window(limits?["five_hour"]),
            sevenDay: window(limits?["seven_day"]),
            updatedAt: updatedAt,
            sessionName: root["session_name"] as? String,
            cwd: (root["cwd"] as? String) ?? ((root["workspace"] as? [String: Any])?["current_dir"] as? String),
            transcriptPath: root["transcript_path"] as? String)
    }

    private static func window(_ value: Any?) -> FloatRateWindow? {
        guard let dict = value as? [String: Any], let used = number(dict["used_percentage"]) else { return nil }
        return FloatRateWindow(usedPercentage: used, resetsAt: date(dict["resets_at"]))
    }

    private static func number(_ value: Any?) -> Double? {
        switch value {
        case let n as NSNumber: n.doubleValue
        case let s as String: Double(s)
        default: nil
        }
    }

    /// Accepts epoch seconds/milliseconds or an ISO-8601 string.
    private static func date(_ value: Any?) -> Date? {
        if let n = number(value) {
            return Date(timeIntervalSince1970: n > 10_000_000_000 ? n / 1000 : n)
        }
        guard let s = value as? String else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: s)
    }
}

/// What a pane's Claude session is doing, reported by Claude Code hooks.
struct FloatPaneState: Equatable {
    enum Phase: String {
        /// Working on a prompt (green).
        case running
        /// Waiting on the user: permission prompt or a question (yellow).
        case question
        /// Finished the turn (light off).
        case done
        /// Session started, nothing asked yet (light off).
        case idle
        /// Session ended (light off).
        case off
        /// The turn ended on an API error (StopFailure). `message` holds the error code.
        case stopFailed = "stopfail"
        /// The pane's Claude process vanished mid-turn (crash). Written by FloatClaudeWatch, never by a hook.
        case crashed = "crashed"
    }

    var phase: Phase
    var at: Date
    var event: String
    var message: String

    /// Format written by the hook script: "<phase> <epoch> <event>\n<message>".
    static func parse(_ text: String) -> FloatPaneState? {
        let lines = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard let head = lines.first else { return nil }
        let parts = head.split(separator: " ")
        guard parts.count >= 2, let phase = Phase(rawValue: String(parts[0])), let epoch = Double(parts[1]) else { return nil }
        return FloatPaneState(
            phase: phase,
            at: Date(timeIntervalSince1970: epoch),
            event: parts.count > 2 ? String(parts[2]) : "",
            message: lines.count > 1 ? String(lines[1]).trimmingCharacters(in: .whitespacesAndNewlines) : "")
    }
}

/// Watches the bridge output and publishes per-pane status/state and per-account usage.
final class FloatUsageMonitor: ObservableObject {
    static let shared = FloatUsageMonitor(directory: FloatPaths.usageDirectory)

    private static let logger = Logger(subsystem: "do.float.term", category: "usage")
    private static let pollInterval: TimeInterval = 5
    private static let staleAfter: TimeInterval = 7 * 24 * 3600
    private static let debounce: TimeInterval = 0.15

    @Published private(set) var byPane: [String: FloatClaudeStatus] = [:]
    @Published private(set) var states: [String: FloatPaneState] = [:]
    /// Freshest rate limits per login, keyed by CLAUDE_CONFIG_DIR ("" = default).
    @Published private(set) var accounts: [String: FloatClaudeStatus] = [:]
    /// Running subagents per pane (SubagentStart / SubagentStop hooks).
    @Published private(set) var subagents: [String: FloatSubagentCount] = [:]

    /// Running subagents of a pane right now (0 when unknown or stale).
    func runningSubagents(paneID: String, now: Date = Date()) -> Int {
        subagents[paneID]?.running(at: now, phase: states[paneID]?.phase) ?? 0
    }

    /// Freshest status that carried plan rate limits (any account).
    var account: FloatClaudeStatus? {
        accounts.values.max { $0.updatedAt < $1.updatedAt }
    }

    /// Every FloatTerm profile (with or without data yet), plus any other
    /// CLAUDE_CONFIG_DIR seen in panes, in a stable order.
    /// Quota falls back to the saved limits (limits.json) when a login has no live status.
    func allAccountRows(now: Date = Date()) -> [AccountRow] {
        let store = FloatProfileStore.shared
        let saved = FloatLimitStore.shared
        var rows: [AccountRow] = []
        var covered = Set<String>()
        // Two logins with the same email (e.g. personal and Team org) would both read
        // "contact"; those fall back to the profile name so they stay apart.
        let labels = store.all.map { store.accounts[$0.id]?.shortLabel }
        for profile in store.all {
            let key = profile.configDirectory?.path ?? ""
            covered.insert(key)
            let email = store.accounts[profile.id]?.email
            let title = [profile.name, email].compactMap { $0 }.joined(separator: " — ")
            let label = store.accounts[profile.id]?.shortLabel
            let short = label.flatMap { l in labels.filter { $0 == l }.count > 1 ? nil : l } ?? profile.name
            rows.append(AccountRow(
                title: title, short: short, key: key,
                quota: store.quota(for: profile, now: now),
                authFailing: FloatAuthHealthStore.shared.isFailing(profileID: profile.id)))
        }
        for key in Self.otherKeys(live: Set(accounts.keys), covered: covered) {
            rows.append(AccountRow(
                title: "기타 — \(key)", short: URL(fileURLWithPath: key).lastPathComponent, key: key,
                quota: FloatQuota.resolve(live: accounts[key], saved: saved.entries[key], now: now),
                authFailing: false))
        }
        return rows
    }

    /// Pure: logins seen in panes that are not FloatTerm profiles. Only live ones: saved limits of a
    /// login that is no profile anymore (a deleted profile) are never shown.
    static func otherKeys(live: Set<String>, covered: Set<String>) -> [String] {
        live.subtracting(covered).sorted()
    }

    struct AccountRow {
        let title: String
        let short: String
        /// CLAUDE_CONFIG_DIR key ("" = default login).
        let key: String
        /// nil when the login has never reported limits.
        let quota: FloatQuota?
        let authFailing: Bool
    }

    /// Fires (on main) for each pane state change after the first scan.
    let stateChanges = PassthroughSubject<(paneID: String, old: FloatPaneState?, new: FloatPaneState), Never>()

    let directory: URL
    private let queue = DispatchQueue(label: "do.float.term.usage", qos: .utility)
    private var timer: Timer?
    private var watcher: DispatchSourceFileSystemObject?
    private var pending = false
    private var hasScanned = false
    // Touched only on `queue`.
    private var lastSeen: [String: Date] = [:]
    private var cache: [String: FloatClaudeStatus] = [:]
    private var stateCache: [String: FloatPaneState] = [:]
    private var configCache: [String: String] = [:]
    private var subagentCache: [String: FloatSubagentCount] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    func start() {
        guard timer == nil else { return }
        do {
            try FloatClaudeBridge.prepareUsageDirectory(at: directory)
        } catch {
            Self.logger.error("usage directory preparation failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        queue.async { [weak self] in self?.pruneStaleFiles() }
        scheduleRefresh()
        startWatching()
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in self?.scheduleRefresh() }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Synchronous scan; used by tests and the first launch.
    func refresh() {
        let result = queue.sync { scan() }
        apply(result)
    }

    private func scheduleRefresh() {
        guard !pending else { return }
        pending = true
        queue.asyncAfter(deadline: .now() + Self.debounce) { [weak self] in
            guard let self else { return }
            let result = self.scan()
            DispatchQueue.main.async {
                self.pending = false
                self.apply(result)
            }
        }
    }

    /// Directory writes (the bridge's atomic renames) trigger an immediate refresh.
    private func startWatching() {
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename], queue: .main)
        source.setEventHandler { [weak self] in self?.scheduleRefresh() }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }

    #if DEBUG
    /// Reversible in-memory fixture state; does not run the scanner or publish hook events.
    func automationSet(paneID: String, state: FloatPaneState?, status: FloatClaudeStatus?) {
        states[paneID] = state
        byPane[paneID] = status
    }
    #endif

    private struct ScanResult {
        var byPane: [String: FloatClaudeStatus]
        var states: [String: FloatPaneState]
        var subagents: [String: FloatSubagentCount]
    }

    private func scan() -> ScanResult {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles])) ?? []

        var present = Set<String>()
        for file in files {
            let ext = file.pathExtension
            guard ext == "json" || ext == "state" || ext == "cfg" || ext == "subagents" else { continue }
            let key = file.lastPathComponent
            present.insert(key)
            let paneID = file.deletingPathExtension().lastPathComponent
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if lastSeen[key] == modified { continue }
            lastSeen[key] = modified
            guard let data = try? Data(contentsOf: file) else { continue }
            switch ext {
            case "json":
                if let status = FloatClaudeStatus.parse(data, paneID: paneID, updatedAt: modified) { cache[paneID] = status }
            case "state":
                if let state = FloatPaneState.parse(String(decoding: data, as: UTF8.self)) { stateCache[paneID] = state }
            case "subagents":
                if let count = FloatSubagentCount.parse(String(decoding: data, as: UTF8.self)) { subagentCache[paneID] = count }
            default:
                configCache[paneID] = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Forget panes whose files are gone.
        lastSeen = lastSeen.filter { present.contains($0.key) }
        cache = cache.filter { present.contains("\($0.key).json") }
        stateCache = stateCache.filter { present.contains("\($0.key).state") }
        configCache = configCache.filter { present.contains("\($0.key).cfg") }
        subagentCache = subagentCache.filter { present.contains("\($0.key).subagents") }

        var statuses = cache
        for (paneID, dir) in configCache { statuses[paneID]?.configDirectory = dir }
        return ScanResult(byPane: statuses, states: stateCache, subagents: subagentCache)
    }

    private func apply(_ result: ScanResult) {
        FloatProfileStore.shared.refreshAccounts()
        let previous = states
        if result.byPane != byPane { byPane = result.byPane }
        if result.states != states { states = result.states }
        if result.subagents != subagents { subagents = result.subagents }

        var nextAccounts: [String: FloatClaudeStatus] = [:]
        for status in result.byPane.values where status.fiveHour != nil || status.sevenDay != nil {
            if let current = nextAccounts[status.configDirectory], current.updatedAt >= status.updatedAt { continue }
            nextAccounts[status.configDirectory] = status
        }
        if nextAccounts != accounts { accounts = nextAccounts }
        FloatAltEngineMonitor.evaluate(statuses: result.byPane)

        defer { hasScanned = true }
        guard hasScanned else { return }
        for (paneID, state) in result.states where previous[paneID] != state {
            stateChanges.send((paneID: paneID, old: previous[paneID], new: state))
        }
    }

    private func pruneStaleFiles() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-Self.staleAfter)
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < cutoff { try? fm.removeItem(at: file) }
        }
    }
}
