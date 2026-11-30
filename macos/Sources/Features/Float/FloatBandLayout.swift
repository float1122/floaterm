import Foundation

/// Decides whether the menu-bar band shows cats plus numbers (`full`) or cats only (`compact`).
///
/// macOS hides a status item that does not fit (e.g. right of the notch). The band starts full;
/// after a few hidden checks in a row it drops to compact. While compact it retries full after
/// `retryDelay`, which doubles each time a retry fails (up to `maxRetry`) and resets once a full
/// band stays visible. A screen change retries full at once.
struct FloatBandLayout {
    enum Mode: Equatable {
        case full
        case compact
    }

    /// Hidden checks in a row (one every ~2 s) before switching to compact.
    static let hiddenThreshold = 2
    static let baseRetry: TimeInterval = 120
    static let maxRetry: TimeInterval = 1800
    /// A retried full band that stays visible this long proves there is room again.
    static let settle: TimeInterval = 10

    private(set) var mode: Mode = .full
    private(set) var retryDelay: TimeInterval = baseRetry
    private var hiddenChecks = 0
    private var modeSince: Date?
    /// The current full band is a retry from compact.
    private var retrying = false
    /// A retry just failed: grow the delay once the cats-only band is seen on screen.
    private var pendingGrowth = false

    /// Feeds one visibility check of the band as currently shown and returns the mode to show next.
    mutating func observe(visible: Bool, now: Date) -> Mode {
        let since = modeSince ?? now
        if modeSince == nil { modeSince = now }
        switch mode {
        case .full:
            observeFull(visible: visible, now: now, since: since)
        case .compact:
            observeCompact(visible: visible, now: now, since: since)
        }
        return mode
    }

    /// Screen layout changed (display added, resolution, notch screen): try full right away.
    mutating func screenChanged() {
        mode = .full
        retryDelay = Self.baseRetry
        hiddenChecks = 0
        modeSince = nil
        retrying = false
        pendingGrowth = false
    }

    private mutating func observeFull(visible: Bool, now: Date, since: Date) {
        guard !visible else {
            hiddenChecks = 0
            if retrying, now.timeIntervalSince(since) >= Self.settle {
                retrying = false
                retryDelay = Self.baseRetry
            }
            return
        }
        hiddenChecks += 1
        guard hiddenChecks >= Self.hiddenThreshold else { return }
        pendingGrowth = retrying
        retrying = false
        switchTo(.compact, now: now)
    }

    private mutating func observeCompact(visible: Bool, now: Date, since: Date) {
        if visible, pendingGrowth {
            pendingGrowth = false
            retryDelay = min(retryDelay * 2, Self.maxRetry)
        }
        guard now.timeIntervalSince(since) >= retryDelay else { return }
        pendingGrowth = false
        retrying = true
        switchTo(.full, now: now)
    }

    private mutating func switchTo(_ next: Mode, now: Date) {
        mode = next
        modeSince = now
        hiddenChecks = 0
    }
}
