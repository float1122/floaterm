import AppKit
import Foundation
import OSLog

/// A turn stuck on the usage limit while the hook state still says running. Such a pane must still be switchable to
/// another login (menu, controller, phone) instead of being refused as "working".
///
/// A turn that dies on the limit fires no Stop hook, and a queued message (a background task notice) can leave the
/// state at running with no hook after it, so the pane would sit at its limit until someone ends the session.
/// Running with no hook for a while is also normal (long thinking, a big Write being generated), so quiet alone is
/// never enough: the evidence is Claude Code's own transcript. The latest assistant entry must be the usage-limit API
/// error, with no human prompt and no interrupt after it, written after this pane's last account switch, and not
/// older than a reset of the account the pane is on now. Only when no transcript can be found does an exact limit line
/// at the bottom of the screen count, and never right after a switch (the old line can still be on screen).
///
/// Pure rules are static and unit-tested; `shared` reads the files on the main thread, re-reading a transcript only
/// when its size or modification time changed.
final class FloatLimitStall {
    static let shared = FloatLimitStall()

    private static let logger = Logger(subsystem: "do.float.term", category: "switch")

    /// API error codes of a 429 (a usage limit or a short throttle).
    static let limitErrorCodes: Set<String> = ["rate_limit"]

    /// No hook for this long before a running turn is checked at all.
    static let settle: TimeInterval = 20
    /// A verdict is reused this long for the same turn (same state time), so a throttled tick never reads as
    /// "no longer limited".
    static let recheck: TimeInterval = 5
    /// The screen fallback is off this long after a switch: the old limit line may still be drawn.
    static let screenAfterSwitch: TimeInterval = 300
    /// A transcript that was not found is looked for again only after this long (no projects/ scan every check).
    static let notFoundRecheck: TimeInterval = 60
    /// Caches of panes that no longer exist are dropped at most this often.
    static let pruneEvery: TimeInterval = 60
    /// Only the transcript tail is read: the latest assistant entry is all that matters.
    static let tailBytes = 1024 * 1024
    /// The limit line must be among the last non-empty lines of the screen.
    static let screenTailLines = 12
    private static let window5h: TimeInterval = 5 * 3600
    private static let window7d: TimeInterval = 7 * 24 * 3600

    // MARK: Transcript

    /// Pure: the time of the usage-limit API error when it is the latest assistant entry of the JSONL tail and neither
    /// a human prompt nor an interrupt came after it; nil otherwise. Task notices queued after it (never sent), meta
    /// lines and tool results do not count against it.
    static func limitErrorAt(transcriptTail data: Data) -> Date? {
        limitError(transcriptTail: data)?.at
    }

    /// A usage-limit error from the transcript. `fiveHour`: the 5-hour limit (a 5-hour reset ends it); any other
    /// limit (weekly, a model's limit) ends only with a weekly reset.
    struct LimitError: Equatable {
        let at: Date
        let fiveHour: Bool
    }

    /// Pure: `limitErrorAt` with the kind of limit.
    static func limitError(transcriptTail data: Data) -> LimitError? {
        let lines = data.split(separator: UInt8(ascii: "\n"))
        for line in lines.reversed() {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = object["type"] as? String else { continue }
            if type == "user" {
                if text(of: object).contains("[Request interrupted by user") { return nil }
                // A new prompt starts a new turn: an older limit error says nothing about it.
                if isHumanPrompt(object) { return nil }
                continue
            }
            guard type == "assistant" else { continue }
            guard object["isApiErrorMessage"] as? Bool == true,
                  (object["error"] as? String).map(limitErrorCodes.contains) == true,
                  isLimitErrorText(text(of: object)) else { return nil }
            guard let at = (object["timestamp"] as? String).flatMap(date(from:)) else { return nil }
            return LimitError(at: at, fiveHour: text(of: object).lowercased().contains("5-hour"))
        }
        return nil
    }

    /// Pure: a user entry someone typed (or Floaterm typed into the prompt), as opposed to a queued task notice, a meta
    /// line Claude Code adds, or a tool result. Claude Code marks the kind in `origin.kind`; entries without it are judged
    /// by their content.
    static func isHumanPrompt(_ object: [String: Any]) -> Bool {
        if object["isMeta"] as? Bool == true { return false }
        let content = (object["message"] as? [String: Any])?["content"]
        if let parts = content as? [[String: Any]], parts.contains(where: { $0["type"] as? String == "tool_result" }) {
            return false
        }
        if let kind = (object["origin"] as? [String: Any])?["kind"] as? String { return kind == "human" }
        let body = text(of: object).trimmingCharacters(in: .whitespacesAndNewlines)
        return !body.isEmpty && !body.hasPrefix("<")
    }

    /// The wording of Claude Code's usage-limit error ("You've hit your 5-hour limit · resets 7:10pm",
    /// "Claude usage limit reached …"). A plain 429 throttle ("API Error: 429 …") is not a limit.
    static func isLimitErrorText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return (lower.contains("hit your") && lower.contains("limit")) || lower.contains("usage limit")
    }

    private static func text(of object: [String: Any]) -> String {
        let content = (object["message"] as? [String: Any])?["content"]
        if let string = content as? String { return string }
        guard let parts = content as? [[String: Any]] else { return "" }
        return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    private static func date(from string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }

    /// Pure: the error is older than a reset of the pane's current account, and that account has quota now (no known
    /// window at 0%): the limit it reported is over (e.g. after a restart, with no switch on record). Raw windows: a
    /// passed `resetsAt` is the time of that reset. A 5-hour reset ends only a 5-hour limit (`fiveHourLimit`); a weekly
    /// reset ends any. Unknown quota or reset times never make it stale.
    static func isStaleByReset(_ errorAt: Date, fiveHourLimit: Bool = true, fiveHour: FloatRateWindow?,
                               sevenDay: FloatRateWindow?, now: Date) -> Bool {
        let known = [fiveHour, sevenDay].compactMap { $0 }
        guard !known.isEmpty, !FloatAccountHome.isExhausted(fiveHour: fiveHour, sevenDay: sevenDay, now: now) else { return false }
        func resetSince(_ window: FloatRateWindow?, length: TimeInterval) -> Bool {
            guard let reset = window?.resetsAt else { return false }
            // A passed reset happened at `reset`; a future one means the current window started `length` before it.
            let lastReset = reset <= now ? reset : reset.addingTimeInterval(-length)
            return lastReset > errorAt
        }
        return (fiveHourLimit && resetSince(fiveHour, length: window5h)) || resetSince(sevenDay, length: window7d)
    }

    /// Pure: a limit error counts only when it was written after the pane's last switch (else it belongs to the login
    /// the pane already left) and is not stale by a reset of the current account.
    static func errorCounts(_ errorAt: Date?, lastSwitch: Date?, fiveHourLimit: Bool = true, fiveHour: FloatRateWindow? = nil,
                            sevenDay: FloatRateWindow? = nil, now: Date = Date()) -> Bool {
        guard let errorAt else { return false }
        if let lastSwitch, errorAt <= lastSwitch { return false }
        return !isStaleByReset(errorAt, fiveHourLimit: fiveHourLimit, fiveHour: fiveHour, sevenDay: sevenDay, now: now)
    }

    // MARK: Screen fallback

    /// Pure: Claude Code's exact limit line among the last lines of the screen. Screen text is untrusted: the line
    /// must start with the wording (after the "⎿" result mark), so a diff, a log line or a quoted message that merely
    /// contains it never counts, and "Approaching usage limit · resets …" warnings never match.
    static func screenShowsLimitLine(_ screen: String) -> Bool {
        let frame = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "│┃|╭╮╰╯⎿"))
        let lines = screen.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: frame).lowercased() }
            .filter { !$0.isEmpty }
            .suffix(screenTailLines)
        return lines.contains { line in
            !line.contains("approaching")
                && line.range(of: #"^you(?:'|’)ve hit your [a-z0-9 -]{0,24}limit · resets \S[^\n]{0,60}$"#,
                              options: .regularExpression) != nil
        }
    }

    // MARK: Verdict

    /// Pure: the turn is stuck on a limit. `transcriptFound`: whether the transcript could be read; when it could,
    /// only its evidence counts (`errorCounts`, with the current account's quota windows).
    static func isStalled(phase: FloatPaneState.Phase?, phaseAt: Date?, errorAt: Date?, transcriptFound: Bool,
                          screenShowsLimit: @autoclosure () -> Bool, lastSwitch: Date?, now: Date, fiveHourLimit: Bool = true,
                          fiveHour: FloatRateWindow? = nil, sevenDay: FloatRateWindow? = nil) -> Bool {
        guard phase == .running, let phaseAt, now.timeIntervalSince(phaseAt) >= settle else { return false }
        if transcriptFound {
            return errorCounts(errorAt, lastSwitch: lastSwitch, fiveHourLimit: fiveHourLimit, fiveHour: fiveHour,
                               sevenDay: sevenDay, now: now)
        }
        if let lastSwitch, now.timeIntervalSince(lastSwitch) < screenAfterSwitch { return false }
        return screenShowsLimit()
    }

    struct Cached: Equatable {
        let checkedAt: Date
        /// The turn's state time when checked: a new hook means a new turn and a new check.
        let stateAt: Date
        let value: Bool
    }

    /// Pure: the cached verdict for this turn while it is fresh, nil when a new check is due.
    static func cachedVerdict(_ cached: Cached?, stateAt: Date, now: Date) -> Bool? {
        guard let cached, cached.stateAt == stateAt, now.timeIntervalSince(cached.checkedAt) < recheck else { return nil }
        return cached.value
    }

    /// What a transcript said, kept while the file is unchanged.
    struct Reading: Equatable {
        let sessionID: String
        /// The login the file was found under: a resume on another login keeps the session id, but a login whose
        /// projects/ is its own folder (not the shared link) writes the session to a different file.
        let configDirectory: String
        let file: URL
        let size: UInt64
        let modified: Date?
        let error: LimitError?
    }

    /// Pure: the earlier reading's file is still the pane's transcript (same session on the same login).
    static func readingFileHolds(_ reading: Reading?, sessionID: String, configDirectory: String) -> Bool {
        guard let reading else { return false }
        return reading.sessionID == sessionID && reading.configDirectory == configDirectory
    }

    /// Pure: the earlier reading still holds (same file, same size and modification time).
    static func readingHolds(_ reading: Reading?, sessionID: String, configDirectory: String, size: UInt64,
                             modified: Date?) -> Bool {
        guard let reading, readingFileHolds(reading, sessionID: sessionID, configDirectory: configDirectory) else { return false }
        return reading.size == size && reading.modified == modified
    }

    /// A transcript that was looked for and not found.
    struct Miss: Equatable {
        let sessionID: String
        let configDirectory: String
        let at: Date
    }

    /// Pure: the session's transcript was not found a moment ago on the same login: don't scan again yet.
    static func missHolds(_ miss: Miss?, sessionID: String, configDirectory: String, now: Date) -> Bool {
        guard let miss else { return false }
        return miss.sessionID == sessionID && miss.configDirectory == configDirectory
            && now.timeIntervalSince(miss.at) < notFoundRecheck
    }

    /// Pure: the entries of panes still known (others are closed panes).
    static func pruned<Value>(_ cache: [String: Value], keeping live: Set<String>) -> [String: Value] {
        cache.filter { live.contains($0.key) }
    }

    // MARK: Live (main thread)

    private var stalls: [String: Cached] = [:]
    /// Pane → the last transcript reading (the file is found once per session, read again only when it changed).
    private var readings: [String: Reading] = [:]
    private var misses: [String: Miss] = [:]
    private var lastPrune: Date?

    /// Drops the caches of panes whose status files are gone (closed panes), at most once per `pruneEvery`.
    private func pruneGonePanes(now: Date) {
        if let lastPrune, now.timeIntervalSince(lastPrune) < Self.pruneEvery { return }
        lastPrune = now
        let monitor = FloatUsageMonitor.shared
        let live = Set(monitor.byPane.keys).union(monitor.states.keys)
        stalls = Self.pruned(stalls, keeping: live)
        readings = Self.pruned(readings, keeping: live)
        misses = Self.pruned(misses, keeping: live)
    }

    /// Whether the pane's running turn is stuck on a limit now. Main thread only.
    func isStalled(paneID: String, pane: Ghostty.SurfaceView?, now: Date = Date()) -> Bool {
        pruneGonePanes(now: now)
        let monitor = FloatUsageMonitor.shared
        guard let state = monitor.states[paneID], state.phase == .running,
              now.timeIntervalSince(state.at) >= Self.settle else { return false }
        if let cached = Self.cachedVerdict(stalls[paneID], stateAt: state.at, now: now) { return cached }
        let reading = transcriptReading(paneID: paneID, now: now)
        let windows = rawWindows(paneID: paneID)
        let value = Self.isStalled(
            phase: state.phase, phaseAt: state.at, errorAt: reading?.error?.at, transcriptFound: reading != nil,
            screenShowsLimit: pane.map { Self.screenShowsLimitLine($0.floatVisibleText) } ?? false,
            lastSwitch: FloatAccountSwitcher.lastSwitchStart(paneID), now: now,
            fiveHourLimit: reading?.error?.fiveHour ?? true, fiveHour: windows.fiveHour, sevenDay: windows.sevenDay)
        if value, stalls[paneID]?.value != true {
            Self.logger.notice("running turn stuck on a limit pane=\(paneID, privacy: .public) transcript=\(reading != nil)")
        }
        stalls[paneID] = Cached(checkedAt: now, stateAt: state.at, value: value)
        return value
    }

    /// The limit windows of the login the pane is on now, as measured (FloatQuota erases a passed reset time, which
    /// the stale check needs). Per window the fresher of the pane's status line and the saved entry wins.
    private func rawWindows(paneID: String) -> (fiveHour: FloatRateWindow?, sevenDay: FloatRateWindow?) {
        let status = FloatUsageMonitor.shared.byPane[paneID]
        let profile = FloatProfileStore.shared.profile(configDirectory: status?.configDirectory)
        let saved = FloatLimitStore.shared.entries[profile.configDirectory?.path ?? ""]
        let savedNewer = saved.map { saved in status.map { saved.updatedAt > $0.updatedAt } ?? true } ?? false
        func pick(_ live: FloatRateWindow?, _ stored: FloatRateWindow?) -> FloatRateWindow? {
            savedNewer ? (stored ?? live) : (live ?? stored)
        }
        return (pick(status?.fiveHour, saved?.fiveHour), pick(status?.sevenDay, saved?.sevenDay))
    }

    /// The pane's transcript reading, nil when no transcript is found. Only a stat when the file has not changed.
    private func transcriptReading(paneID: String, now: Date) -> Reading? {
        guard let status = FloatUsageMonitor.shared.byPane[paneID], let sessionID = status.sessionID else { return nil }
        let config = status.configDirectory
        var previous = readings[paneID]
        // A new session, or the same session resumed on another login: find the file again.
        if !Self.readingFileHolds(previous, sessionID: sessionID, configDirectory: config) { previous = nil }
        let file: URL
        if let known = previous?.file, FileManager.default.fileExists(atPath: known.path) {
            file = known
        } else {
            if Self.missHolds(misses[paneID], sessionID: sessionID, configDirectory: config, now: now) { return nil }
            let directory = config.isEmpty ? NSHomeDirectory() + "/.claude" : config
            guard let found = FloatTokenBurn.transcript(sessionID: sessionID, configDirectory: directory) else {
                readings[paneID] = nil
                misses[paneID] = Miss(sessionID: sessionID, configDirectory: config, at: now)
                return nil
            }
            misses[paneID] = nil
            file = found
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = attributes?[.modificationDate] as? Date
        if Self.readingHolds(previous, sessionID: sessionID, configDirectory: config, size: size, modified: modified),
           let previous,
           previous.file == file {
            return previous
        }
        let error = FloatTokenBurn.tail(of: file, bytes: Self.tailBytes).flatMap(Self.limitError(transcriptTail:))
        let reading = Reading(sessionID: sessionID, configDirectory: config, file: file, size: size, modified: modified,
                              error: error)
        readings[paneID] = reading
        return reading
    }
}
