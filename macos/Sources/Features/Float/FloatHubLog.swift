import Darwin
import Foundation
import OSLog

/// The message hub's log: one JSON line per inter-session message Floaterm carries, in
/// Application Support/FloatTerm/messages.jsonl ({ts, from, to, text, via}). Other local tools may read it;
/// `via` names the path (pane_send_text, peer, remote relay, phone chat).
/// Text and names are masked when the line is built (FloatMobileText.redact), so no raw secret is stored.
/// File 0600, append-only, one line capped at `maxLineBytes`, rotated to `.1` past `maxBytes`.
/// Writing never blocks or fails the send: errors go to the log only.
final class FloatHubLog {
    enum Via: String {
        case pane, peer, remote, chat
    }

    static let defaultMaxBytes: UInt64 = 2 * 1024 * 1024
    static let maxLineBytes = 16 * 1024
    private static let maxIncomingPeerLineBytes = 2 * 1024
    static let maxNameLength = 80

    /// Unit-test hosts never write the user's real hub file.
    static let shared = FloatHubLog(file: FloatPaths.supportDirectory.appendingPathComponent("messages.jsonl"),
                                    enabled: !FloatTerm.isUnitTestHost)

    private static let logger = Logger(subsystem: "do.float.term", category: "hub")

    let file: URL
    let isEnabled: Bool
    private let maxBytes: UInt64
    private let now: () -> Date
    /// Serial: lines keep their order.
    private let queue = DispatchQueue(label: "do.float.term.hub", qos: .utility)
    private struct PeerLine: Equatable {
        let from: String
        let to: String
        let text: String
    }
    /// The last successfully appended row, if it was an incoming peer line. Write queue only.
    /// An identical incoming line right after it is folded (not written), whatever the time gap.
    private var lastIncomingPeer: PeerLine?

    init(file: URL, maxBytes: UInt64 = FloatHubLog.defaultMaxBytes, now: @escaping () -> Date = { Date() }, enabled: Bool = true) {
        self.file = file
        self.maxBytes = maxBytes
        self.now = now
        self.isEnabled = enabled
    }

    /// Masks and queues one line. `scrub` is the caller's registry scrub (values filled this session); the
    /// pattern masks of FloatRedact always run. Empty text or names write nothing.
    func record(from: String, to: String, text: String, via: Via, incomingPeer: Bool = false,
                scrub: (String) -> String = { $0 }) {
        guard isEnabled else { return }
        let date = now()
        guard let line = Self.line(from: from, to: to, text: text, via: via, at: date,
                                   incomingPeer: via == .peer && incomingPeer, scrub: scrub) else { return }
        queue.async {
            if let peer = line.peer, peer == self.lastIncomingPeer { return }
            if self.write(line.data) {
                self.lastIncomingPeer = line.peer
            }
        }
    }

    /// Waits until every queued line has landed.
    func flush() {
        queue.sync {}
    }

    /// Builds the masked JSON line and, for incoming peers, compares the full masked body before clipping.
    private static func line(from: String, to: String, text: String, via: Via, at date: Date, incomingPeer: Bool,
                             scrub: (String) -> String) -> (data: Data, peer: PeerLine?)? {
        // Nested functions (not closures) so the non-escaping `scrub` can be used here.
        func mask(_ raw: String) -> String { FloatMobileText.redact(raw, scrub: scrub, keepUUIDs: true).text }
        func name(_ raw: String) -> String {
            String(mask(raw.trimmingCharacters(in: .whitespacesAndNewlines)).prefix(maxNameLength))
        }
        let fromName = name(from), toName = name(to)
        var body = mask(text)
        guard !fromName.isEmpty, !toName.isEmpty,
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let peer = incomingPeer ? PeerLine(from: fromName, to: toName, text: body) : nil
        let cap = incomingPeer ? maxIncomingPeerLineBytes : maxLineBytes
        while true {
            let object: [String: Any] = ["ts": FloatEventRecord.iso(date, fractional: true), "from": fromName, "to": toName,
                                         "text": body, "via": via.rawValue]
            guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
            else { return nil }
            data.append(0x0A)
            if data.count <= cap { return (data, peer) }
            guard body.count > 1 else { return nil }
            body = String(body.prefix(body.count / 2))
        }
    }

    // MARK: Names

    /// The controller's address (its pane role, `FloatPaneRoleRules.controllerDefault` by default). Off the main
    /// thread the default is used: the role store is main-thread state.
    static func controllerName() -> String {
        controllerName(paneID: FloatController.paneID, role: { FloatPaneRoleStore.shared.role(of: $0) })
    }

    static func controllerName(paneID: @autoclosure () -> String?, role: (String) -> String?) -> String {
        guard Thread.isMainThread, let id = paneID(), let role = role(id), !role.isEmpty, !role.contains(":") else {
            return FloatPaneRoleRules.controllerDefault
        }
        return role
    }

    /// A pane's address: its role (what `/rename` gives its session), else the session name, else a short id.
    /// API callers ("api:<id>") keep their caller id. Main thread.
    static func paneName(_ paneID: String) -> String {
        if FloatAPIDispatch.isAPICaller(paneID) { return paneID }
        if let role = FloatPaneRoleStore.shared.role(of: paneID), !role.isEmpty { return role }
        if let session = FloatUsageMonitor.shared.byPane[paneID]?.sessionName, !session.isEmpty { return session }
        return shortPaneName(paneID)
    }

    static func shortPaneName(_ paneID: String) -> String {
        "pane-" + paneID.prefix(8).lowercased()
    }

    // MARK: File

    private func write(_ line: Data) -> Bool {
        let fm = FileManager.default
        let folder = file.deletingLastPathComponent()
        if !fm.fileExists(atPath: folder.path) {
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } catch {
                Self.logger.error("hub folder failed: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }
        if let size = fileSize(), size > 0, size + UInt64(line.count) > maxBytes {
            let backup = file.appendingPathExtension("1")
            // rename(2) replaces `.1` atomically and keeps the inode and any cursors pointing to it.
            var before = stat()
            let had = lstat(file.path, &before) == 0
            if Darwin.rename(file.path, backup.path) != 0 {
                Self.logger.error("hub rotate failed: errno \(errno, privacy: .public)")
            } else {
                var after = stat()
                if !had || lstat(backup.path, &after) != 0 || after.st_ino != before.st_ino {
                    Self.logger.error("hub rotate did not keep the inode")
                }
            }
        }
        let fd = open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            Self.logger.error("hub open failed: errno \(errno, privacy: .public)")
            return false
        }
        defer { close(fd) }
        fchmod(fd, 0o600)
        let written = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        if written != line.count {
            Self.logger.error("hub append failed: errno \(errno, privacy: .public)")
            return false
        }
        return true
    }

    private func fileSize() -> UInt64? {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.uint64Value
    }
}
