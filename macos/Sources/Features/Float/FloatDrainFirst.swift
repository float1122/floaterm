import Foundation

/// Drain-first ordering for several Claude accounts: quota that would be lost at a reset is spent first.
///
/// - Accounts rank by waste score = remaining % × (time to reset ÷ window length), lowest first. The 7-day window
///   ranks; the 5-hour one only breaks ties. An unknown (or already passed) reset counts as the whole window.
/// - An account at 0% in either window, seen exhausted, or unusable (logged out, failing auth) is excluded.
/// - A full account (no seat for another pane) keeps its place in the order but is marked full: it can still be
///   the drain target, but a pane that has to move goes to the first account with a seat.
/// - The drain target keeps its role while a challenger is less than `targetMargin` points better, so two
///   near-tied accounts do not swap it on every tick.
/// - Balancing moves a pane only to an account ahead of its own in drain order with a seat, and never takes a
///   pane off the drain target.
///
/// Pure rules with no app state, so callers decide where the inputs come from and what to do with the result.
enum FloatDrainFirst {
    static let weekLength: TimeInterval = 7 * 24 * 3600
    static let fiveHourLength: TimeInterval = 5 * 3600

    /// One account's limits at `now`.
    struct Input: Equatable {
        let accountID: String
        /// Remaining % of each window, nil when unknown.
        var remaining5h: Int?
        var remaining7d: Int?
        /// When each window resets, nil when unknown.
        var reset5h: Date?
        var reset7d: Date?
        /// Seen exhausted (a limit error) and not reset since, even if a later read looks fresh.
        var exhausted: Bool = false
        /// Cannot take work at all (logged out, failing auth).
        var unusable: Bool = false
        /// No seat left for another pane.
        var full: Bool = false
    }

    enum Exclusion: Equatable {
        case unusable
        case exhausted
        case fiveHourEmpty
        case weekEmpty
        /// Not excluded from the order, only from taking a new pane.
        case full
    }

    struct Entry: Equatable {
        let input: Input
        /// Weekly waste score (lower drains first), nil when the week is unknown or the account is excluded.
        let score: Double?
        /// Why the account cannot take a new pane, nil when it can.
        let exclusion: Exclusion?

        /// Can work on this account (full or not).
        var takesWork: Bool { exclusion == nil || exclusion == .full }
    }

    /// remaining × share of the window still to run (0...1); unknown or passed reset = 1.
    static func wasteScore(remaining: Int, reset: Date?, window: TimeInterval, now: Date) -> Double {
        let factor: Double
        if let reset, reset > now, window > 0 {
            factor = min(reset.timeIntervalSince(now) / window, 1)
        } else {
            factor = 1
        }
        return Double(max(remaining, 0)) * factor
    }

    /// Why the account cannot take work, nil when it can (a full account can).
    static func excluded(_ input: Input) -> Exclusion? {
        if input.unusable { return .unusable }
        if input.exhausted { return .exhausted }
        if input.remaining5h == 0 { return .fiveHourEmpty }
        if input.remaining7d == 0 { return .weekEmpty }
        return nil
    }

    private static func weekly(_ input: Input, now: Date) -> Double? {
        input.remaining7d.map { wasteScore(remaining: $0, reset: input.reset7d, window: weekLength, now: now) }
    }

    private static func fiveHour(_ input: Input, now: Date) -> Double? {
        input.remaining5h.map { wasteScore(remaining: $0, reset: input.reset5h, window: fiveHourLength, now: now) }
    }

    /// Accounts in drain order: known week by weekly score, then unknown week; ties by 5-hour score, then input
    /// order; excluded accounts last. Full accounts keep their place.
    static func ranked(_ inputs: [Input], now: Date) -> [Entry] {
        let entries = inputs.map { input -> Entry in
            if let reason = excluded(input) {
                return Entry(input: input, score: nil, exclusion: reason)
            }
            return Entry(input: input, score: weekly(input, now: now), exclusion: input.full ? .full : nil)
        }
        func group(_ e: Entry) -> Int {
            if !e.takesWork { return 2 }
            return e.score == nil ? 1 : 0
        }
        return entries.enumerated().sorted { a, b in
            let ga = group(a.element), gb = group(b.element)
            if ga != gb { return ga < gb }
            if let sa = a.element.score, let sb = b.element.score, sa != sb { return sa < sb }
            let fa = fiveHour(a.element.input, now: now) ?? .infinity
            let fb = fiveHour(b.element.input, now: now) ?? .infinity
            if fa != fb { return fa < fb }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Where a moving pane goes: the first account with a seat, else (nothing else left) the first full one.
    static func best(_ ranked: [Entry]) -> Entry? {
        ranked.first { $0.exclusion == nil } ?? ranked.first { $0.exclusion == .full }
    }

    /// The drain target: the top account that can take work, full or not.
    static func target(_ ranked: [Entry]) -> String? {
        ranked.first(where: \.takesWork)?.input.accountID
    }

    /// How much lower (weekly waste score points) a challenger must be to take the drain target over.
    static let targetMargin: Double = 1

    /// The drain target with hysteresis: `previous` keeps the role while it can take work and its weekly waste
    /// score is within `margin` of the top one.
    static func target(_ ranked: [Entry], keeping previous: String?, margin: Double = targetMargin) -> String? {
        guard let top = ranked.first(where: \.takesWork) else { return nil }
        guard let previous, previous != top.input.accountID,
              let held = ranked.first(where: { $0.input.accountID == previous && $0.takesWork }),
              let heldScore = held.score, let topScore = top.score,
              heldScore - topScore < margin else { return top.input.accountID }
        return previous
    }

    /// One account's drain entry.
    static func entry(_ input: Input, now: Date) -> Entry {
        ranked([input], now: now)[0]
    }

    /// The gain test for a balancing move: the target has a seat, a known week, and ranks ahead of the pane's
    /// account in drain order (an exact tie stays). Any pane count on the source, so panes come back to an
    /// account that a reset put in front again.
    static func shouldRebalance(current: Input, target: Input, now: Date) -> Bool {
        let targetEntry = entry(target, now: now)
        guard targetEntry.exclusion == nil, targetEntry.score != nil,
              target.accountID != current.accountID else { return false }
        // The pane's own account is where it is now, the place to compare with, not one to skip.
        var here = current
        here.unusable = false
        // The pane's account goes first, so an exact tie keeps it where it is.
        return ranked([here, target], now: now).first?.input.accountID == target.accountID
    }

    /// Balancing never takes a pane off the drain target. Moves forced by an account running dry are not
    /// balancing and should not ask this.
    static func balancingMayMove(fromAccount: String, drainTarget: String?) -> Bool {
        guard let drainTarget else { return true }
        return fromAccount != drainTarget
    }
}
