import Combine
import Foundation

/// Who opened a pane browser. Only Claude-opened browsers close by themselves.
enum FloatBrowserOwner: Equatable {
    /// Opened by Claude through the MCP tools (browser_open, browser_navigate).
    case claude
    /// Opened or touched by the user (🌐 button, menu, clicks or typing in the page).
    case user
}

/// Pure rules for when a pane browser is closed on its own.
enum FloatBrowserLifecycle {
    /// A Claude-opened browser stays open this long after its last browser tool
    /// call, even when the turn has ended. Sign-up and login flows wait on the
    /// owner (e.g. an email code) between turns, so closing at turn end loses the form.
    static let idleCloseInterval: TimeInterval = 10 * 60

    /// Phases where the pane's main turn has ended.
    static func turnEnded(_ phase: FloatPaneState.Phase?) -> Bool {
        guard let phase else { return false }
        return phase == .done || phase == .stopFailed || phase == .idle
    }

    /// Claude-opened, not marked keep, the turn has ended, no browser tool call
    /// for `idleCloseInterval`, no subagents run and no download is in progress.
    static func shouldAutoClose(
        owner: FloatBrowserOwner,
        phase: FloatPaneState.Phase?,
        subagents: Int,
        downloadActive: Bool,
        keepOpen: Bool,
        lastToolCall: Date?,
        now: Date
    ) -> Bool {
        owner == .claude
            && !keepOpen
            && turnEnded(phase)
            && subagents == 0
            && !downloadActive
            && isToolIdle(lastToolCall: lastToolCall, now: now)
    }

    /// True once no browser tool call has happened for `idleCloseInterval`.
    /// A browser without any recorded call counts as idle.
    static func isToolIdle(lastToolCall: Date?, now: Date) -> Bool {
        guard let lastToolCall else { return true }
        return now.timeIntervalSince(lastToolCall) >= idleCloseInterval
    }

    /// Not doing anything: safe to free under memory pressure. Only a running or
    /// waiting turn, subagents or a download keep a browser.
    static func isIdle(phase: FloatPaneState.Phase?, subagents: Int, downloadActive: Bool) -> Bool {
        if phase == .running || phase == .question { return false }
        return subagents == 0 && !downloadActive
    }

    /// Memory pressure frees idle Claude-opened browsers right away. A keep
    /// browser survives warning pressure and is freed only at critical.
    static func shouldCloseUnderPressure(
        keepOpen: Bool,
        critical: Bool,
        phase: FloatPaneState.Phase?,
        subagents: Int,
        downloadActive: Bool
    ) -> Bool {
        (!keepOpen || critical) && isIdle(phase: phase, subagents: subagents, downloadActive: downloadActive)
    }
}

/// Closes Claude-opened browsers when their work is done. Event-driven: it
/// re-checks on state changes, subagent changes and finished downloads.
final class FloatBrowserLifecycleController {
    static let shared = FloatBrowserLifecycleController()

    private var cancellables = Set<AnyCancellable>()
    private var idleTimer: Timer?

    func start() {
        guard cancellables.isEmpty else { return }
        let monitor = FloatUsageMonitor.shared
        monitor.stateChanges
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.evaluate() }
            .store(in: &cancellables)
        monitor.$subagents
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.evaluate() }
            .store(in: &cancellables)
        FloatDownloads.shared.finished
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.evaluate() }
            .store(in: &cancellables)
        // The idle window expires with time alone, so re-check on a slow timer too.
        let timer = Timer(timeInterval: Self.idleCheckInterval, repeats: true) { [weak self] _ in self?.evaluate() }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    /// How often idle windows are re-checked. Closes land within this much after the window ends.
    private static let idleCheckInterval: TimeInterval = 30

    func evaluate(now: Date = Date()) {
        let monitor = FloatUsageMonitor.shared
        let downloads = FloatDownloads.shared
        let store = FloatBrowserStore.shared
        store.closeClaudeBrowsers { paneID in
            let model = store.model(for: paneID)
            return FloatBrowserLifecycle.shouldAutoClose(
                owner: .claude,
                phase: monitor.states[paneID]?.phase,
                subagents: monitor.runningSubagents(paneID: paneID, now: now),
                downloadActive: downloads.hasActiveDownload(for: paneID),
                keepOpen: model?.keepOpen ?? false,
                lastToolCall: model?.lastToolCallAt,
                now: now)
        }
    }
}
