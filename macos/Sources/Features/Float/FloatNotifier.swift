import AppKit
import Combine
import OSLog
import UserNotifications

/// Turns pane state changes into macOS notifications and a Dock badge.
/// - running → done: "완료" notification
/// - anything → question: "확인 필요" notification
/// Clicking a notification focuses that pane (Ghostty's notification routing).
final class FloatNotifier {
    static let shared = FloatNotifier()

    private static let badgeRecount: TimeInterval = 10

    private var cancellables: Set<AnyCancellable> = []

    func start() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        let monitor = FloatUsageMonitor.shared
        monitor.stateChanges
            .receive(on: RunLoop.main)
            .sink { [weak self] change in self?.handle(change.paneID, old: change.old, new: change.new) }
            .store(in: &cancellables)

        monitor.$states
            .receive(on: RunLoop.main)
            .sink { [weak self] states in self?.updateBadge(states) }
            .store(in: &cancellables)

        // Closing a waiting pane doesn't change any state file; re-count.
        Timer.publish(every: Self.badgeRecount, tolerance: 2, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.updateBadge(FloatUsageMonitor.shared.states) }
            .store(in: &cancellables)
    }

    private func handle(_ paneID: String, old: FloatPaneState?, new: FloatPaneState) {
        guard let uuid = UUID(uuidString: paneID),
              let pane = (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: uuid) else { return }
        let name = FloatPaneNaming.name(for: pane)

        switch new.phase {
        case .done where old?.phase == .running || old?.phase == .question:
            pane.showUserNotification(title: "✅ 완료 — \(name)", body: new.message.isEmpty ? "Claude 작업이 끝났어." : new.message, requireFocus: false)
        case .question where old?.phase != .question:
            pane.showUserNotification(title: "🟡 확인 필요 — \(name)", body: new.message.isEmpty ? "Claude가 답을 기다리고 있어." : new.message, requireFocus: false)
        default:
            break
        }
    }

    private var dedupe = FloatNotifyDedupe()

    /// Non-blocking feedback for a pane action. The same title for the same pane
    /// is posted once per minute, so a repeated refusal does not pile up.
    func post(_ pane: Ghostty.SurfaceView, title: String, body: String, now: Date = Date()) {
        guard dedupe.shouldPost(key: "\(pane.id.uuidString)|\(title)", now: now) else { return }
        pane.showUserNotification(title: title, body: body, requireFocus: false)
    }

    private static let logger = Logger(subsystem: "do.float.term", category: "notify")

    /// Pane-less notification for account events (succession, login changes, failures without a pane).
    /// Non-blocking. The same `id` replaces an older notification.
    static func postApp(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "do.float.term.\(id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                logger.error("notification failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Number of open panes waiting on the user (shown in the Dock badge).
    private(set) var waitingCount = 0

    private func updateBadge(_ states: [String: FloatPaneState]) {
        let delegate = NSApp.delegate as? AppDelegate
        let waiting = states.filter { id, state in
            guard state.phase == .question, let uuid = UUID(uuidString: id) else { return false }
            return delegate?.findSurface(forUUID: uuid) != nil
        }.count
        guard waiting != waitingCount else { return }
        waitingCount = waiting
        delegate?.floatSyncDockBadge()
    }
}

enum FloatPaneNaming {
    static func name(for pane: Ghostty.SurfaceView) -> String {
        if let preset = pane.floatLaunch?.presetName, !preset.isEmpty { return preset }
        return pane.title.isEmpty ? "터미널" : pane.title
    }
}

/// Suppresses a repeated key (pane + title) for `window` seconds.
struct FloatNotifyDedupe {
    static let window: TimeInterval = 60

    private var lastPosted: [String: Date] = [:]

    mutating func shouldPost(key: String, now: Date) -> Bool {
        if let last = lastPosted[key], now.timeIntervalSince(last) < Self.window { return false }
        lastPosted = lastPosted.filter { now.timeIntervalSince($0.value) < Self.window }
        lastPosted[key] = now
        return true
    }
}
