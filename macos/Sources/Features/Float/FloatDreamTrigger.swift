import AppKit
import Foundation
import OSLog

/// 꿈 settings FloatTerm reads from mem/config.json (`mem config`; only FloatTerm/the owner token may change them).
/// Each pane runs its own small-model subagent: on by default.
/// On only while both `dream_subagent` and `dream_auto` are 1. To turn it on from Floaterm (owner token):
/// `mem config --dream-auto 1` (and `--dream-subagent 1`); `--dream-auto 0` pauses every pane.
struct FloatDreamConfig: Equatable {
    var on = true
    /// Minutes a pane must sit idle before it is asked to dream (`dream_idle_min`).
    var idleMinutes = 30
    /// At most one dream line per scope this often (`dream_every_min`), across restarts.
    var everyMinutes = 240
    /// Undreamed memories the pane's scope needs (`dream_min_new`).
    var minNew = 20
    /// 체력 (stamina): this many undreamed rows make a pane sleep
    /// a full run without waiting `idleMinutes` (`dream_stamina_rows`).
    var staminaRows = 400
    /// Packets in one run, full sleep or nap (`dream_stamina_packets`).
    var staminaPackets = 10
    /// No run starts while the 5-minute load average is at or above this; 0 means CPU cores x 0.8 (`dream_max_load`).
    var maxLoad = 0

    /// The load ceiling in effect for `cores` CPUs.
    func loadCeiling(cores: Int) -> Double {
        maxLoad > 0 ? Double(maxLoad) : Double(max(cores, 1)) * 0.8
    }

    static func load(_ url: URL = FloatMemoryConfig.file) -> FloatDreamConfig {
        var config = FloatDreamConfig()
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return config }
        func value(_ key: String, _ range: ClosedRange<Int>) -> Int? {
            (object[key] as? Int).flatMap { range.contains($0) ? $0 : nil }
        }
        if let on = value("dream_subagent", 0...1) { config.on = on == 1 }
        if value("dream_auto", 0...1) == 0 { config.on = false }
        if let idle = value("dream_idle_min", 5...1440) { config.idleMinutes = idle }
        if let every = value("dream_every_min", 30...10080) { config.everyMinutes = every }
        if let minNew = value("dream_min_new", 2...1000) { config.minNew = minNew }
        if let rows = value("dream_stamina_rows", 20...100_000) { config.staminaRows = rows }
        if let packets = value("dream_stamina_packets", 1...50) { config.staminaPackets = packets }
        if let load = value("dream_max_load", 0...1024) { config.maxLoad = load }
        return config
    }
}

/// What the trigger remembers about one pane while the app runs.
struct FloatDreamPaneMark: Equatable {
    /// Last `mem dream pending` look; an idle pane is looked at again every `recheckMinutes`.
    var lastChecked: Date?
    /// A `mem dream pending` check is running.
    var checking = false
}

/// Why a pane's count is looked at: a nap (idle `idleMinutes`, outside `everyMinutes`) also allows a full sleep;
/// `.fullSleepOnly` types only when the count reaches `staminaRows`.
enum FloatDreamCheck: Equatable {
    case nap
    case fullSleepOnly
}

/// The one dream run in the whole app (keeps the CPU free): which pane and when its line went in.
struct FloatDreamRun: Equatable {
    var paneID: String
    var started: Date
}

/// Pure rules: when an idle pane is asked to tidy its own memories with the dream-haiku agent.
enum FloatDreamRules {
    static let neverRoles: Set<String> = ["owner", "peer"]
    static let mem = "\"$HOME/Library/Application Support/FloatTerm/mem/bin/mem\""
    /// An idle pane is looked at again this often (the count can grow while it rests).
    static let recheckMinutes = 10
    /// A pane someone typed in this recently may hold an unsent draft: no line goes in.
    static let keyQuietMinutes = 10
    /// A full sleep for the same scope at most this often (a run that changed nothing does not loop).
    static let fullSleepGapMinutes = 30
    /// A typed line that never started a turn frees the one-run slot after this long.
    static let runStartMinutes = 5
    /// A run still going after this long frees the slot anyway.
    static let runMaxMinutes = 120

    /// Start of the pane's current idle stretch: the turn is done or the session waits with nothing asked.
    static func idleSince(_ state: FloatPaneState?) -> Date? {
        guard let state, state.phase == .done || state.phase == .idle else { return nil }
        return state.at
    }

    /// Ask `mem` how many memories wait: the pane is idle (not busy), not looked at recently, no key input in the
    /// last `keyQuietMinutes`. A nap also needs `idleMinutes` of rest and this scope not asked within `everyMinutes`
    /// (persisted across restarts); otherwise only a full sleep may follow, at most every `fullSleepGapMinutes`.
    static func shouldCheck(role: String?, state: FloatPaneState?, mark: FloatDreamPaneMark, lastTyped: Date?,
                            lastKey: Date?, config: FloatDreamConfig, now: Date) -> FloatDreamCheck? {
        guard config.on, let role, !neverRoles.contains(role), !mark.checking, let idle = idleSince(state)
        else { return nil }
        if let checked = mark.lastChecked, now.timeIntervalSince(checked) < TimeInterval(recheckMinutes * 60) {
            return nil
        }
        if let lastKey, now.timeIntervalSince(lastKey) < TimeInterval(keyQuietMinutes * 60) { return nil }
        let typedAgo = lastTyped.map { now.timeIntervalSince($0) } ?? .infinity
        if now.timeIntervalSince(idle) >= TimeInterval(config.idleMinutes * 60),
           typedAgo >= TimeInterval(config.everyMinutes * 60) {
            return .nap
        }
        return typedAgo >= TimeInterval(fullSleepGapMinutes * 60) ? .fullSleepOnly : nil
    }

    /// Type only when enough memories wait for the kind of check and the pane is still in the same idle stretch.
    /// Nothing eligible (below `minNew`, or below `staminaRows` for a full-sleep-only check) means no dream.
    static func shouldType(pending: Int?, kind: FloatDreamCheck, config: FloatDreamConfig, checkedIdle: Date,
                           state: FloatPaneState?) -> Bool {
        guard config.on, let pending else { return false }
        let need = kind == .nap ? config.minNew : config.staminaRows
        guard pending >= need else { return false }
        return idleSince(state) == checkedIdle
    }

    /// A run may start only when no other pane is dreaming and the Mac is not loaded.
    static func mayStartRun(active: FloatDreamRun?, load5: Double?, cores: Int, config: FloatDreamConfig) -> Bool {
        guard active == nil, let load5 else { return false }
        return load5 < config.loadCeiling(cores: cores)
    }

    /// The one-run slot frees when the dreaming pane is gone or ended, its turn finished after the line went in,
    /// the line never started a turn within `runStartMinutes`, or `runMaxMinutes` passed.
    static func runOver(_ run: FloatDreamRun, state: FloatPaneState?, paneAlive: Bool, now: Date) -> Bool {
        guard paneAlive, let state, state.phase != .off, state.phase != .crashed, state.phase != .stopFailed
        else { return true }
        let elapsed = now.timeIntervalSince(run.started)
        if elapsed >= TimeInterval(runMaxMinutes * 60) { return true }
        guard let idle = idleSince(state) else { return false }
        return idle > run.started || elapsed >= TimeInterval(runStartMinutes * 60)
    }

    /// True when the composer may hold text (or cannot be seen): the bottom of the screen has no Claude prompt line,
    /// or the last one has something after the prompt mark other than the empty-box hint.
    static func mayHaveDraft(_ visible: String) -> Bool {
        let lines = visible.split(separator: "\n", omittingEmptySubsequences: false).suffix(20)
        for raw in lines.reversed() {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("│") { line = String(line.dropFirst()) }
            if line.hasSuffix("│") { line = String(line.dropLast()) }
            line = line.trimmingCharacters(in: .whitespaces)
            guard let mark = line.first, mark == ">" || mark == "❯" else { continue }
            let rest = line.dropFirst().trimmingCharacters(in: .whitespaces)
            return !(rest.isEmpty || rest.hasPrefix("Try \""))
        }
        return true
    }

    /// The one line typed into the pane for a whole run: loop prepare -> dream-haiku -> apply up to `packets` times,
    /// stop on no packet, the cap or a second failure (one `retry` per bad reply), then one line. Fixed text under the
    /// 300-character input cap; in a pane `mem dream` works on the pane's own scope, so no role goes in. The session
    /// reads neither the packet nor the reply: prepare writes the packet to a private file, the dream-haiku agent
    /// (hook-limited Read/Write) writes its JSON to reply-<packet>.json and answers "done", and `apply --packet` reads
    /// that file itself.
    static func line(packets: Int) -> String {
        let count = min(max(packets, 1), 50)
        return "꿈꾸는중... [Floaterm 꿈] 최대 \(count)번 반복: ① \(mem) dream prepare --out (꾸러미 읽지 마, 없으면 끝) "
            + "② path만 Agent(subagent_type \"dream-haiku\", description \"꿈꾸는중...\")에 ③ done이면 같은 mem "
            + "dream apply --packet <n>, 실패면 dream retry --packet <n> 뒤 ②③ 1번 더, 또 실패면 끝 ④ 끝나면 한 줄 보고."
    }

    /// The Mac's 5-minute load average, or nil when it cannot be read.
    static func loadAverage5() -> Double? {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) == 3 ? loads[1] : nil
    }

    /// `mem dream pending` output -> the waiting count, or nil.
    static func pending(from data: Data) -> Int? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["on"] as? Bool) != false else { return nil }
        return object["pending"] as? Int
    }
}

/// When each scope was last asked to dream, kept across restarts (mem/dream-trigger.json: role -> epoch seconds).
struct FloatDreamTypedBook: Equatable {
    var typed: [String: Date] = [:]

    static var file: URL { FloatMemoryPaths.directory.appendingPathComponent("dream-trigger.json") }

    static func load(_ url: URL = file) -> FloatDreamTypedBook {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Double] else { return .init() }
        return FloatDreamTypedBook(typed: object.mapValues { Date(timeIntervalSince1970: $0) })
    }

    func save(_ url: URL = file) throws {
        let object = typed.mapValues { $0.timeIntervalSince1970 }
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url, options: .atomic)
    }
}

/// Asks idle panes to dream. Ticks from FloatMemory's timers; main thread only.
@MainActor
final class FloatDreamTrigger {
    static let shared = FloatDreamTrigger()
    static let interval: TimeInterval = 60
    private static let logger = Logger(subsystem: "do.float.term", category: "dream")

    private(set) var marks: [String: FloatDreamPaneMark] = [:]
    private var book: FloatDreamTypedBook?
    /// Last key press per pane (local key monitor), for the unsent-draft rule.
    private var lastKey: [String: Date] = [:]
    private var keyMonitor: Any?
    /// Pane/version pairs already logged as refused by the version gate.
    private var versionLogged = Set<String>()

    private func startKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if let pane = event.window?.firstResponder as? Ghostty.SurfaceView {
                MainActor.assumeIsolated { self?.lastKey[pane.id.uuidString] = Date() }
            }
            return event
        }
    }

    /// The one pane dreaming now (one run in the whole app, to keep the CPU free).
    private(set) var activeRun: FloatDreamRun?
    /// Pane/kind of the one `mem dream pending` check in flight (one at a time keeps the CPU light).
    private var checkingPane: String?
    private var loadLogged = false

    func tick(now: Date = Date()) {
        startKeyMonitor()
        let config = FloatDreamConfig.load()
        let panes = FloatControllerTools.allPanes().map { $0.pane.id.uuidString }
        marks = marks.filter { panes.contains($0.key) }
        let states = FloatUsageMonitor.shared.states
        if let run = activeRun, FloatDreamRules.runOver(run, state: states[run.paneID],
                                                        paneAlive: panes.contains(run.paneID), now: now) {
            activeRun = nil
            FloatEvents.record("dream_run_over", paneID: run.paneID, fields: [:])
        }
        guard config.on, activeRun == nil, checkingPane == nil else { return }
        guard loadAllows(config) else { return }
        if book == nil { book = FloatDreamTypedBook.load() }
        for paneID in panes {
            let role = FloatMemory.shared.role(ofPane: paneID)
            let state = states[paneID]
            var mark = marks[paneID] ?? FloatDreamPaneMark()
            guard let role, let idle = FloatDreamRules.idleSince(state),
                  let kind = FloatDreamRules.shouldCheck(role: role, state: state, mark: mark,
                                                         lastTyped: book?.typed[role], lastKey: lastKey[paneID],
                                                         config: config, now: now),
                  liveReady(paneID) else { continue }
            mark.lastChecked = now
            mark.checking = true
            marks[paneID] = mark
            checkingPane = paneID
            FloatMemoryCLI.run(["dream", "pending", "--scope", role]) { [weak self] status, data in
                MainActor.assumeIsolated {
                    self?.finish(paneID: paneID, role: role, idle: idle, kind: kind,
                                 pending: status == 0 ? FloatDreamRules.pending(from: data) : nil)
                }
            }
            return  // one check per tick; the next idle pane is looked at on a later tick
        }
    }

    /// The 5-minute load is under the ceiling (logged once each time it starts holding runs back).
    private func loadAllows(_ config: FloatDreamConfig) -> Bool {
        let load = FloatDreamRules.loadAverage5()
        let ok = FloatDreamRules.mayStartRun(active: nil, load5: load,
                                             cores: ProcessInfo.processInfo.activeProcessorCount, config: config)
        if !ok, !loadLogged {
            Self.logger.notice("dream waits: 5-minute load \(load ?? -1, privacy: .public) at or above the ceiling")
        }
        loadLogged = !ok
        return ok
    }

    /// Live checks: input gate open, every Claude in the pane is a verified build, no visible draft.
    private func liveReady(_ paneID: String) -> Bool {
        guard FloatControllerTools.liveNudgeRefusal(paneID: paneID) == nil,
              let surface = FloatControllerTools.surface(paneID) else { return false }
        let paths = FloatDreamVersion.paneClaudePaths(paneID)
        guard FloatDreamVersion.supported(paths.map(FloatDreamVersion.version(ofExecutable:))) else {
            let key = paneID + "|" + paths.joined(separator: ",")
            if versionLogged.insert(key).inserted {
                Self.logger.notice("dream skipped: claude build unknown or older than the verified one")
            }
            return false
        }
        return !FloatDreamRules.mayHaveDraft(surface.floatVisibleText)
    }

    private func finish(paneID: String, role: String, idle: Date, kind: FloatDreamCheck, pending: Int?) {
        if checkingPane == paneID { checkingPane = nil }
        guard var mark = marks[paneID] else { return }
        mark.checking = false
        defer { marks[paneID] = mark }
        let config = FloatDreamConfig.load()
        let keyQuiet = lastKey[paneID].map {
            Date().timeIntervalSince($0) >= TimeInterval(FloatDreamRules.keyQuietMinutes * 60)
        } ?? true
        guard keyQuiet, activeRun == nil, loadAllows(config),
              FloatDreamRules.shouldType(pending: pending, kind: kind, config: config, checkedIdle: idle,
                                         state: FloatUsageMonitor.shared.states[paneID]),
              liveReady(paneID),
              let surface = FloatControllerTools.surface(paneID) else { return }
        let line = FloatDreamRules.line(packets: config.staminaPackets)
        FloatControllerTools.typeAndSubmit(line, to: surface)
        let now = Date()
        activeRun = FloatDreamRun(paneID: paneID, started: now)
        var next = book ?? FloatDreamTypedBook.load()
        next.typed[role] = now
        book = next
        do {
            try next.save()
        } catch {
            Self.logger.error("dream trigger state not saved: \(error.localizedDescription, privacy: .public)")
        }
        let sleep = (pending ?? 0) >= config.staminaRows ? "full" : "nap"
        FloatEvents.record("dream_asked", paneID: paneID,
                           fields: ["scope": role, "pending": pending ?? 0, "sleep": sleep,
                                    "packets": config.staminaPackets])
        Self.logger.notice("dream asked: \(role, privacy: .public) pending \(pending ?? 0, privacy: .public) \(sleep, privacy: .public)")
    }
}
