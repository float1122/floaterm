import AppKit
import Combine
import Foundation
import OSLog

/// Why a pane's login changed (`switch_*.reason` in the event feed).
enum FloatSwitchReason: String {
    /// The user picked another login for the pane (pane menu).
    case manual
    /// The pane's session restarts on the same login once /login credentials appear (no resume line).
    case cloudLogin
    /// The pane's session restarts on the same account with the stored token, because the account's
    /// /login failed (FloatClaudeTokenPreference). No resume line either.
    case tokenMove


    /// Background relaunches report failures as one event, never as a popup or a switch_failed.
    var failuresAreSilent: Bool { self == .cloudLogin || self == .tokenMove }

    /// The one event a silent relaunch logs when it fails after it was accepted.
    var silentFailureEvent: String {
        self == .tokenMove ? "auth_token_move_failed" : "cloud_login_relaunch_failed"
    }
}

/// Pure JSONL encoding of one event line. Only the fields passed in are written,
/// so prompt or response text cannot reach the log by accident.
enum FloatEventRecord {
    struct Context: Equatable {
        var sessionID: String?
        var sessionName: String?
        var cwd: String?
        var profileID: String?
        var profileName: String?
        var email: String?
    }

    /// One line of events.jsonl (with trailing newline), or nil if encoding fails.
    static func line(type: String, paneID: String, context: Context, fields: [String: Any] = [:], at date: Date) -> Data? {
        var object = fields
        // Common fields last: type-specific fields can never overwrite them.
        object["ts"] = iso(date, fractional: true)
        object["type"] = type
        object["paneID"] = paneID
        object["sessionID"] = context.sessionID ?? NSNull()
        object["sessionName"] = context.sessionName ?? NSNull()
        object["cwd"] = context.cwd ?? NSNull()
        object["profileID"] = context.profileID ?? NSNull()
        object["profileName"] = context.profileName ?? NSNull()
        object["email"] = context.email ?? NSNull()
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        data.append(0x0A)
        return data
    }

    static func iso(_ date: Date, fractional: Bool) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = fractional ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

/// Append-only events.jsonl (0600). Rotates once the file would pass `maxBytes`,
/// keeping the previous file as events.jsonl.1.
final class FloatEventLog: @unchecked Sendable {
    static let shared = FloatEventLog(file: FloatPaths.supportDirectory.appendingPathComponent("events.jsonl"))
    static let defaultMaxBytes: UInt64 = 5 * 1024 * 1024

    private static let readChunk = 1 << 20
    private static let logger = Logger(subsystem: "do.float.term", category: "events")

    let file: URL
    private let maxBytes: UInt64
    /// Serial: appends keep their order, and reads queued after them see them.
    private let queue = DispatchQueue(label: "do.float.term.events", qos: .utility)

    struct Page: Equatable {
        /// Complete JSON lines, without the newline.
        var lines: [String]
        /// Byte offset to pass as the next cursor.
        var next: UInt64
        /// True when the cursor was past the end (the log rotated); reading restarted at 0.
        var rotated: Bool
    }

    init(file: URL, maxBytes: UInt64 = FloatEventLog.defaultMaxBytes) {
        self.file = file
        self.maxBytes = maxBytes
    }

    /// Queues one line. Never blocks the caller on disk I/O.
    func append(_ line: Data) {
        queue.async { self.write(line) }
    }

    /// Waits until every queued append has landed.
    func flush() {
        queue.sync {}
    }

    /// Complete lines from byte offset `cursor`, at most `limit`.
    func read(since cursor: UInt64, limit: Int) -> Page {
        queue.sync { readLocked(since: cursor, limit: limit) }
    }

    /// The byte offset just past the last line written so far: a cursor that sees only newer events.
    func endOffset() -> UInt64 {
        queue.sync { fileSize() ?? 0 }
    }

    private func write(_ line: Data) {
        let fm = FileManager.default
        if let size = fileSize(), size + UInt64(line.count) > maxBytes {
            let backup = file.appendingPathExtension("1")
            try? fm.removeItem(at: backup)
            do {
                try fm.moveItem(at: file, to: backup)
            } catch {
                Self.logger.error("events rotate failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        if !fm.fileExists(atPath: file.path) {
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            chmod(file.path, 0o600)
        }
        do {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } catch {
            Self.logger.error("events append failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func readLocked(since cursor: UInt64, limit: Int) -> Page {
        let size = fileSize() ?? 0
        let rotated = cursor > size
        let start = rotated ? 0 : cursor
        guard size > start, let handle = try? FileHandle(forReadingFrom: file) else {
            return Page(lines: [], next: start, rotated: rotated)
        }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: start)) != nil,
              let chunk = try? handle.read(upToCount: Int(min(size - start, UInt64(Self.readChunk)))) else {
            return Page(lines: [], next: start, rotated: rotated)
        }

        var lines: [String] = []
        var consumed = 0
        var lineStart = 0
        for index in chunk.indices where chunk[index] == 0x0A {
            if lines.count >= limit { break }
            let line = chunk[lineStart..<index]
            if !line.isEmpty, let text = String(data: line, encoding: .utf8) { lines.append(text) }
            lineStart = index + 1
            consumed = index + 1
        }
        return Page(lines: lines, next: start + UInt64(consumed), rotated: rotated)
    }

    private func fileSize() -> UInt64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        return (attributes?[.size] as? NSNumber)?.uint64Value
    }
}

/// Main-thread entry point: builds the common context from live pane state and appends one line.
enum FloatEvents {
    static let altJobDone = "alt_job_done"
    typealias Recorder = (String, String, [String: Any]) -> Void

    #if DEBUG
    /// Observe attempted records even when the XCTest host disables the real event feed.
    static var automationRecord: ((String, String) -> Void)?
    #endif

    /// Unit-test hosts never write the user's real feed.
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    }

    static func recordWithoutPaneContext(_ type: String, _ paneID: String, _ fields: [String: Any]) {
        record(type, paneID: paneID, fields: fields, includePaneContext: false)
    }

    static func record(_ type: String, paneID: String, profile: FloatProfile? = nil, fields: [String: Any] = [:],
                       now: Date = Date(), includePaneContext: Bool = true) {
        #if DEBUG
        if let automationRecord { return automationRecord(type, paneID) }
        #endif

        guard isEnabled else { return }
        let context = includePaneContext ? context(paneID: paneID, profile: profile) : FloatEventRecord.Context()
        guard let data = FloatEventRecord.line(type: type, paneID: paneID, context: context, fields: fields, at: now) else { return }
        FloatEventLog.shared.append(data)
    }

    /// A headless job has no pane context. This can record from a worker queue.
    static func recordAltJobDone(_ job: FloatClientJobs.Snapshot, log: FloatEventLog? = nil) {
        guard log != nil || isEnabled else { return }
        let fields: [String: Any] = [
            "job_id": job.id, "engine": job.client, "state": job.state.rawValue,
            "exit": job.exitStatus.map { Int($0) } as Any? ?? NSNull(), "warn": job.warn,
        ]
        guard let data = FloatEventRecord.line(type: altJobDone, paneID: "", context: .init(),
                                               fields: fields, at: Date()) else { return }
        (log ?? FloatEventLog.shared).append(data)
    }

    /// Session, folder and login of a pane. `profile` overrides the login seen in the pane's status line.
    static func context(paneID: String, profile: FloatProfile?) -> FloatEventRecord.Context {
        let monitor = FloatUsageMonitor.shared
        let store = FloatProfileStore.shared
        let status = monitor.byPane[paneID]
        let pane = UUID(uuidString: paneID).flatMap { (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: $0) }
        let resolved = profile ?? status.map { store.profile(configDirectory: $0.configDirectory) }
        return FloatEventRecord.Context(
            sessionID: status?.sessionID,
            sessionName: status?.sessionName,
            cwd: status?.cwd ?? pane?.pwd,
            profileID: resolved?.id,
            profileName: resolved?.name,
            email: resolved.flatMap { store.accounts[$0.id]?.email })
    }

    /// Quota numbers as event fields: remaining5h, remaining7d, resetsAt (the binding window), source.
    static func quotaFields(_ quota: FloatQuota?, now: Date) -> [String: Any] {
        let five = FloatAccountHome.remaining(quota?.fiveHour, now: now)
        let week = FloatAccountHome.remaining(quota?.sevenDay, now: now)
        let binding = [quota?.fiveHour, quota?.sevenDay]
            .compactMap { $0?.effective(at: now) }
            .min { FloatUsageStyle.remaining($0) < FloatUsageStyle.remaining($1) }
        return [
            "remaining5h": five.map { $0 as Any } ?? NSNull(),
            "remaining7d": week.map { $0 as Any } ?? NSNull(),
            "resetsAt": binding?.resetsAt.map { FloatEventRecord.iso($0, fractional: false) } ?? NSNull(),
            "source": quota.map { $0.isSaved ? "saved" : "live" } ?? NSNull(),
        ]
    }
}

/// Pure rule, unit-tested: which login a session_started line names. Right after an account switch the
/// status line still shows the old login, so the login the switch launched wins for `switchWindow`.
enum FloatSessionStartProfile {
    static let switchWindow: TimeInterval = 120

    static func pick(launchProfileID: String?, statusProfileID: String?, switchStartedAt: Date?, now: Date) -> String? {
        if let launchProfileID, let started = switchStartedAt, now.timeIntervalSince(started) < switchWindow {
            return launchProfileID
        }
        return statusProfileID ?? launchProfileID
    }
}

/// Turns pane state transitions into event lines. Main thread only.
final class FloatEventRecorder {
    static let shared = FloatEventRecorder()

    private var cancellables = Set<AnyCancellable>()

    func start() {
        guard FloatEvents.isEnabled, cancellables.isEmpty else { return }
        FloatClaudeWatch.shared.start()
        FloatAutoCompact.shared.start()
        FloatPermissionWatch.shared.start()
        FloatPaneAutoCloser.shared.start()
        let monitor = FloatUsageMonitor.shared
        monitor.stateChanges
            .sink { [weak self] change in self?.handleState(change.paneID, change.new) }
            .store(in: &cancellables)
    }

    /// Hook events, as the bridge script records them in the pane's state file.
    private func handleState(_ paneID: String, _ state: FloatPaneState) {
        switch state.event {
        case "SessionStart":
            FloatEvents.record("session_started", paneID: paneID, profile: sessionStartProfile(paneID))
            FloatTokenBurnMonitor.shared.noteWarmUp(paneID: paneID)
        case "SessionEnd":
            FloatEvents.record("session_ended", paneID: paneID)
        case "Stop" where state.phase == .done:
            FloatEvents.record("turn_done", paneID: paneID, fields: ["state": state.phase.rawValue])
        case "Notification" where state.phase == .idle:
            FloatEvents.record("pane_idle", paneID: paneID, fields: ["state": state.phase.rawValue])
        case "StopFailure" where FloatAuthHealth.isLoginFailure(state):
            // The message is an error code (e.g. authentication_failed), never prompt text.
            FloatEvents.record("auth_expired", paneID: paneID, fields: ["error": state.message])
        default:
            break
        }
    }

    private func sessionStartProfile(_ paneID: String) -> FloatProfile? {
        let store = FloatProfileStore.shared
        let pane = UUID(uuidString: paneID).flatMap { (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: $0) }
        let status = FloatUsageMonitor.shared.byPane[paneID].map { store.profile(configDirectory: $0.configDirectory).id }
        let id = FloatSessionStartProfile.pick(launchProfileID: pane?.floatLaunch?.profileID, statusProfileID: status,
                                               switchStartedAt: FloatAccountSwitcher.lastSwitchStart(paneID), now: Date())
        return id.flatMap { store.exactProfile(id: $0) }
    }
}
