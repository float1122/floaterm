import Foundation

/// Which login a pane belongs to, and how much of a login's usage window is left (display only).
enum FloatAccountHome {
    /// The pane's home login: the one it started with, else the current one.
    static func resolvedHome(_ home: String?, previous: String) -> String {
        home ?? previous
    }

    static func home(of launch: FloatLaunch, designated: String = FloatProfile.defaultID) -> String {
        launch.homeProfileID ?? launch.profileID ?? designated
    }

    /// Remaining % of one window at `now`. A passed reset counts as 100%.
    static func remaining(_ window: FloatRateWindow?, now: Date) -> Int? {
        window.map { FloatUsageStyle.remaining($0.effective(at: now)) }
    }

    static func isExhausted(fiveHour: FloatRateWindow?, sevenDay: FloatRateWindow?, now: Date) -> Bool {
        [remaining(fiveHour, now: now), remaining(sevenDay, now: now)].contains(0)
    }
}
