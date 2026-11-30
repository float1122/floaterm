import AppKit
import Foundation
import OSLog

/// One Claude session that runs in more than one live pane at once. Pane IDs are uppercase and sorted.
struct FloatSessionDuplicate: Equatable {
    let sessionID: String
    let paneIDs: [String]

    /// Alert key: the panes only, so no session ID reaches the alert log.
    var pairKey: String { paneIDs.joined(separator: "|") }

    /// Event key: one `session_duplicate` per panes-and-session occurrence.
    var eventKey: String { pairKey + "|" + sessionID }
}

/// Pure rules: a Claude session belongs to one pane. A second pane that runs it (e.g.
/// shell history ↑ resumed the controller's session in another pane) is reported, never adopted.
enum FloatSessionDuplicateRules {
    /// Events and logs carry only this much of a session ID.
    static func prefix(_ sessionID: String) -> String {
        String(sessionID.prefix(8))
    }

    /// A pane state that still has Claude running its session. Ended, crashed or unknown is not live.
    static func isLivePhase(_ phase: FloatPaneState.Phase?) -> Bool {
        guard let phase else { return false }
        switch phase {
        case .running, .question, .done, .idle, .stopFailed: return true
        case .off, .crashed: return false
        }
    }

    /// Panes (uppercase) whose Claude counts as running. A pane the Claude watch checked is judged by the
    /// process table alone, so a stale state file (missed SessionEnd, killed by an app restart) never counts.
    /// An unchecked pane counts by its state, but only while the pane is still open.
    /// A checked pane whose state changed after the scan started (`phaseTimes` > `scanStartedAt`) also counts by
    /// its state until the next scan: its Claude may have come back after the scan saw none.
    static func livePanes(phases: [String: FloatPaneState.Phase], openPanes: Set<String>,
                          watchChecked: Set<String>, processLive: Set<String>,
                          phaseTimes: [String: Date] = [:], scanStartedAt: Date? = nil) -> Set<String> {
        let open = Set(openPanes.map { $0.uppercased() })
        let checked = Set(watchChecked.map { $0.uppercased() })
        let byProcess = Set(processLive.map { $0.uppercased() }).intersection(checked)
        let changedSinceScan = Set(phaseTimes.compactMap { entry -> String? in
            guard let scanStartedAt, entry.value > scanStartedAt else { return nil }
            return entry.key.uppercased()
        })
        let byPhase = phases.compactMap { entry -> String? in
            let pane = entry.key.uppercased()
            guard !checked.contains(pane) || changedSinceScan.contains(pane),
                  open.contains(pane), isLivePhase(entry.value) else { return nil }
            return pane
        }
        return byProcess.union(byPhase)
    }

    /// Pane ID (uppercase) → canonical session ID, for panes that report a valid one.
    static func sessionsByPane(_ raw: [String: String]) -> [String: String] {
        raw.reduce(into: [:]) { result, entry in
            guard let sid = FloatPaneResume.sessionID(entry.value) else { return }
            result[entry.key.uppercased()] = sid
        }
    }

    /// Another live pane already running `sessionID`, or nil. The first in pane-ID order when several do.
    static func otherPane(running sessionID: String, paneID: String, sessionByPane: [String: String],
                          livePanes: Set<String>) -> String? {
        let live = Set(livePanes.map { $0.uppercased() })
        return FloatPaneResume.panes(recording: sessionID, in: sessionByPane, excluding: paneID)
            .map { $0.uppercased() }
            .filter { live.contains($0) }
            .sorted()
            .first
    }

    /// Every session that two or more live panes report, sorted by session.
    static func duplicates(sessionByPane: [String: String], livePanes: Set<String>) -> [FloatSessionDuplicate] {
        let live = Set(livePanes.map { $0.uppercased() })
        var panesBySession: [String: [String]] = [:]
        for (paneID, raw) in sessionByPane {
            let pane = paneID.uppercased()
            guard live.contains(pane), let sid = FloatPaneResume.sessionID(raw) else { continue }
            panesBySession[sid, default: []].append(pane)
        }
        return panesBySession
            .filter { $0.value.count > 1 }
            .map { FloatSessionDuplicate(sessionID: $0.key, paneIDs: $0.value.sorted()) }
            .sorted { $0.sessionID < $1.sessionID }
    }

    /// The pane that most likely picked the session up second: the first whose own launch does not
    /// resume it. When every launch resumes it, the first pane.
    static func newcomer(_ duplicate: FloatSessionDuplicate, launchSessions: [String: String]) -> String {
        let launches = sessionsByPane(launchSessions)
        return duplicate.paneIDs.first { launches[$0] != duplicate.sessionID } ?? duplicate.paneIDs[0]
    }
}

/// Remembers which duplicates were already recorded and alerted. Main thread only (value type for tests).
struct FloatSessionDuplicateLedger {
    static let alertWindow: TimeInterval = 60 * 60

    private var recorded: Set<String> = []
    private var alertedAt: [String: Date] = [:]

    /// True the first time a duplicate is seen since it last cleared.
    mutating func shouldRecord(_ duplicate: FloatSessionDuplicate) -> Bool {
        recorded.insert(duplicate.eventKey).inserted
    }

    func hasRecorded(_ duplicate: FloatSessionDuplicate) -> Bool {
        recorded.contains(duplicate.eventKey)
    }

    /// A full scan saw only `current`; anything else has cleared and may be recorded again later.
    mutating func resolve(current: [FloatSessionDuplicate]) {
        recorded.formIntersection(current.map(\.eventKey))
    }

    /// At most one alert per pane pair per `alertWindow`.
    mutating func shouldAlert(_ duplicate: FloatSessionDuplicate, now: Date) -> Bool {
        if let last = alertedAt[duplicate.pairKey], now.timeIntervalSince(last) < Self.alertWindow { return false }
        alertedAt[duplicate.pairKey] = now
        return true
    }
}

/// The tracker and the Claude watch each keep their own record, so a watch scan that misses a
/// tracker-found duplicate never reopens (and repeats) the tracker's event.
struct FloatSessionDuplicateLedgers {
    enum Source { case tracker, watch }

    var tracker = FloatSessionDuplicateLedger()
    var watch = FloatSessionDuplicateLedger()

    /// One incident is one `session_duplicate`: `source` records it only when the other
    /// source has not already. Each ledger still remembers it, so neither reopens on the other's scan.
    mutating func shouldRecord(_ duplicate: FloatSessionDuplicate, by source: Source) -> Bool {
        switch source {
        case .tracker: return tracker.shouldRecord(duplicate) && !watch.hasRecorded(duplicate)
        case .watch: return watch.shouldRecord(duplicate) && !tracker.hasRecorded(duplicate)
        }
    }
}

/// What the launch restore started in a pane: a named session, or `claude -c/--continue` (no session named).
enum FloatRestoredResume: Equatable {
    case session(String)
    case continued
}

/// The resume the launch restore started in each pane. The update-restart nudge only goes to a pane
/// still on that session. Value type for tests; the app keeps one in `FloatRestoredSessions`.
struct FloatRestoredSessionMap {
    private var resumes: [String: FloatRestoredResume] = [:]

    /// Records what `command` resumes; a command that resumes nothing clears the pane.
    mutating func note(paneID: String, command: String?) {
        let key = paneID.uppercased()
        guard let command, FloatResumeNudgeRules.resumesSession(command: command) else {
            resumes[key] = nil
            return
        }
        resumes[key] = FloatLayoutRules.resumeSessionID(in: command).map { .session($0) } ?? .continued
    }

    func resume(paneID: String) -> FloatRestoredResume? {
        resumes[paneID.uppercased()]
    }
}

/// App-wide restore record, written by every restore path (FloatTerm layout, macOS window restoration,
/// sessions_restore_all). Main thread only.
enum FloatRestoredSessions {
    private static var map = FloatRestoredSessionMap()

    static func note(paneID: String, launch: FloatLaunch?) {
        map.note(paneID: paneID, command: launch?.command)
    }

    static func resume(paneID: String) -> FloatRestoredResume? {
        map.resume(paneID: paneID)
    }
}

/// Live glue: reads the monitor and the Claude watch, records `session_duplicate`, and alerts the owner.
/// Never stops or kills anything. Main thread only.
enum FloatSessionDuplicates {
    private static let logger = Logger(subsystem: "do.float.term", category: "claude")
    private static var ledgers = FloatSessionDuplicateLedgers()

    /// Pane ID (uppercase) → canonical session, from the current status lines.
    static func currentSessions() -> [String: String] {
        FloatSessionDuplicateRules.sessionsByPane(
            FloatUsageMonitor.shared.byPane.compactMapValues { $0.sessionID })
    }

    /// Open panes (uppercase).
    static func openPanes() -> Set<String> {
        Set(FloatControllerTools.allPanes().map { $0.pane.id.uuidString.uppercased() })
    }

    /// Panes whose Claude counts as running (FloatSessionDuplicateRules.livePanes), from the given states.
    static func livePanes(states: [String: FloatPaneState]) -> Set<String> {
        let watch = FloatClaudeWatch.shared
        return FloatSessionDuplicateRules.livePanes(
            phases: states.mapValues(\.phase), openPanes: openPanes(),
            watchChecked: watch.checkedPaneIDs.union(watch.rootlessCheckedPaneIDs),
            processLive: watch.livePaneIDs.union(watch.rootlessLivePaneIDs),
            phaseTimes: states.mapValues(\.at), scanStartedAt: watch.lastScanStartedAt)
    }

    /// True when `sessionID` also runs in another live pane.
    static func isLiveElsewhere(_ sessionID: String?, paneID: String) -> Bool {
        guard let sid = FloatPaneResume.sessionID(sessionID) else { return false }
        return FloatSessionDuplicateRules.otherPane(running: sid, paneID: paneID, sessionByPane: currentSessions(),
                                                    livePanes: livePanes(states: FloatUsageMonitor.shared.states)) != nil
    }

    /// The tracker refused to adopt a session (one duplicate per refused pane).
    static func noteRefusals(_ refusals: [(paneID: String, otherPaneID: String, sessionID: String)]) {
        var current: [FloatSessionDuplicate] = []
        for refusal in refusals {
            let paneID = refusal.paneID.uppercased()
            let other = refusal.otherPaneID.uppercased()
            let duplicate = FloatSessionDuplicate(sessionID: refusal.sessionID, paneIDs: [paneID, other].sorted())
            current.append(duplicate)
            guard ledgers.shouldRecord(duplicate, by: .tracker) else { continue }
            record(duplicate, paneID: paneID, otherPaneID: other, source: "tracker")
        }
        ledgers.tracker.resolve(current: current)
    }

    /// One full check from the Claude watch. `alive` holds the panes where the process table showed a Claude.
    static func check(alive: Set<String>, launchSessions: [String: String], now: Date) {
        let found = FloatSessionDuplicateRules.duplicates(sessionByPane: currentSessions(), livePanes: alive)
        for duplicate in found {
            let paneID = FloatSessionDuplicateRules.newcomer(duplicate, launchSessions: launchSessions)
            let others = duplicate.paneIDs.filter { $0 != paneID }
            if ledgers.shouldRecord(duplicate, by: .watch) {
                record(duplicate, paneID: paneID, otherPaneID: others.joined(separator: ","), source: "watch")
            }
            guard ledgers.watch.shouldAlert(duplicate, now: now) else { continue }
            let labels = duplicate.paneIDs.map(label)
            FloatTelegramAlert.shared.send(kind: "session_duplicate", target: duplicate.pairKey, paneID: paneID,
                                           message: FloatTelegramAlertText.sessionDuplicate(panes: labels), now: now)
        }
        ledgers.watch.resolve(current: found)
    }

    private static func record(_ duplicate: FloatSessionDuplicate, paneID: String, otherPaneID: String, source: String) {
        let prefix = FloatSessionDuplicateRules.prefix(duplicate.sessionID)
        FloatEvents.record("session_duplicate", paneID: paneID, fields: [
            "otherPaneID": otherPaneID, "session": prefix, "source": source,
        ])
        logger.notice("session duplicate pane=\(paneID, privacy: .public) other=\(otherPaneID, privacy: .public) session=\(prefix, privacy: .public)")
    }

    /// Folder name and a short pane ID, e.g. "appa-main ADC7". Never a session ID or full path.
    private static func label(_ paneID: String) -> String {
        let short = String(paneID.prefix(4))
        let cwd = FloatUsageMonitor.shared.byPane[paneID]?.cwd
        guard let folder = FloatTelegramAlertText.paneLabel(sessionName: nil, cwd: cwd) else { return short }
        return folder + " " + short
    }
}
