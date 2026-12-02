import Foundation
import Testing
@testable import Ghostty

/// Drain-first ordering: quota that would be lost at a reset goes first.
struct FloatDrainFirstTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func hours(_ h: Double) -> Date { now.addingTimeInterval(h * 3600) }

    private func input(_ id: String, r5: Int? = nil, r7: Int? = nil, reset5: Double? = nil, reset7: Double? = nil,
                       exhausted: Bool = false, unusable: Bool = false, full: Bool = false) -> FloatDrainFirst.Input {
        FloatDrainFirst.Input(accountID: id, remaining5h: r5, remaining7d: r7,
                              reset5h: reset5.map(hours), reset7d: reset7.map(hours),
                              exhausted: exhausted, unusable: unusable, full: full)
    }

    // MARK: Score

    @Test func wasteScoreIsRemainingTimesTheShareOfTheWindowLeft() {
        let week = FloatDrainFirst.weekLength
        // 40% left with 1 day of 7 to go: 40 × 1/7.
        #expect(abs(FloatDrainFirst.wasteScore(remaining: 40, reset: hours(24), window: week, now: now) - 40.0 / 7) < 0.0001)
        // Unknown reset, or one already passed (a fresh window whose new reset is not read yet): factor 1.
        #expect(FloatDrainFirst.wasteScore(remaining: 40, reset: nil, window: week, now: now) == 40)
        #expect(FloatDrainFirst.wasteScore(remaining: 40, reset: hours(-1), window: week, now: now) == 40)
        // A reset further out than the window length never counts as more than the whole window.
        #expect(FloatDrainFirst.wasteScore(remaining: 40, reset: hours(24 * 9), window: week, now: now) == 40)
        // A negative reading counts as nothing left.
        #expect(FloatDrainFirst.wasteScore(remaining: -5, reset: hours(24), window: week, now: now) == 0)
    }

    // MARK: Ranking

    @Test func theWeeklyWindowRanksAndTheFiveHourOneOnlyBreaksTies() {
        let ranked = FloatDrainFirst.ranked([
            // Lots left but the week resets in 6 hours: most would be lost, so it goes first.
            input("acct-soon", r5: 90, r7: 80, reset5: 4, reset7: 6),
            // Little left, but the week runs 6 more days.
            input("acct-late", r5: 10, r7: 30, reset5: 1, reset7: 144),
            input("acct-middle", r5: 50, r7: 50, reset5: 2, reset7: 48),
        ], now: now)
        #expect(ranked.map(\.input.accountID) == ["acct-soon", "acct-middle", "acct-late"])
        // Same weekly score: the lower 5-hour score goes first.
        let tie = FloatDrainFirst.ranked([
            input("acct-a", r5: 80, r7: 50, reset5: 4, reset7: 48),
            input("acct-b", r5: 80, r7: 50, reset5: 1, reset7: 48),
        ], now: now)
        #expect(tie.map(\.input.accountID) == ["acct-b", "acct-a"])
        // A full tie keeps input order.
        let same = FloatDrainFirst.ranked([
            input("acct-a", r5: 80, r7: 50, reset5: 4, reset7: 48),
            input("acct-b", r5: 80, r7: 50, reset5: 4, reset7: 48),
        ], now: now)
        #expect(same.map(\.input.accountID) == ["acct-a", "acct-b"])
    }

    @Test func emptyFailingAndExhaustedAccountsAreSkipped() {
        let ranked = FloatDrainFirst.ranked([
            input("acct-empty7", r5: 50, r7: 0, reset7: 1),
            input("acct-empty5", r5: 0, r7: 40, reset5: 1, reset7: 2),
            input("acct-failing", r5: 90, r7: 5, reset7: 1, unusable: true),
            input("acct-seen", r5: 90, r7: 5, reset7: 1, exhausted: true),
            input("acct-ok", r5: 90, r7: 90, reset7: 100),
        ], now: now)
        #expect(ranked.first?.input.accountID == "acct-ok")
        let reasons = Dictionary(uniqueKeysWithValues: ranked.map { ($0.input.accountID, $0.exclusion) })
        #expect(reasons["acct-empty7"] == .weekEmpty && reasons["acct-empty5"] == .fiveHourEmpty)
        #expect(reasons["acct-failing"] == .unusable && reasons["acct-seen"] == .exhausted)
        #expect(ranked.dropFirst().allSatisfy { $0.score == nil && !$0.takesWork })
        #expect(FloatDrainFirst.best(ranked)?.input.accountID == "acct-ok")
        #expect(FloatDrainFirst.target(ranked) == "acct-ok")
        // Nothing can take work: no target, no destination.
        let none = FloatDrainFirst.ranked([input("acct-x", r5: 0, r7: 10)], now: now)
        #expect(FloatDrainFirst.target(none) == nil)
        #expect(FloatDrainFirst.best(none) == nil)
    }

    @Test func aLowWeekWithAnEarlyResetDrainsFirst() {
        // 5% left with the week ending soon still has to be spent before a fresh account.
        let ranked = FloatDrainFirst.ranked([
            input("acct-fresh", r5: 90, r7: 90, reset7: 100),
            input("acct-low", r5: 90, r7: 5, reset5: 3, reset7: 20),
        ], now: now)
        #expect(FloatDrainFirst.target(ranked) == "acct-low")
    }

    @Test func unknownWeeksComeAfterKnownOnesAndAFullAccountIsStillTheTarget() {
        let ranked = FloatDrainFirst.ranked([
            input("acct-unknown", r5: 10, reset5: 1),
            input("acct-known", r5: 90, r7: 90, reset7: 100, full: true),
        ], now: now)
        #expect(ranked.map(\.input.accountID) == ["acct-known", "acct-unknown"])
        #expect(ranked[0].exclusion == .full && ranked[0].score != nil)
        // The drain target is the top account even with no seat left for a new pane;
        // a pane that must move goes to the next one with a seat.
        #expect(FloatDrainFirst.target(ranked) == "acct-known")
        #expect(FloatDrainFirst.best(ranked)?.input.accountID == "acct-unknown")
        // Only full accounts left: the first full one takes the pane.
        let allFull = FloatDrainFirst.ranked([
            input("acct-a", r5: 90, r7: 90, reset7: 100, full: true),
            input("acct-b", r5: 90, r7: 50, reset7: 100, full: true),
        ], now: now)
        #expect(FloatDrainFirst.best(allFull)?.input.accountID == "acct-b")
    }

    // MARK: Balancing

    @Test func balancingNeverTakesAPaneOffTheDrainTarget() {
        #expect(!FloatDrainFirst.balancingMayMove(fromAccount: "acct-drain", drainTarget: "acct-drain"))
        #expect(FloatDrainFirst.balancingMayMove(fromAccount: "acct-other", drainTarget: "acct-drain"))
        #expect(FloatDrainFirst.balancingMayMove(fromAccount: "acct-drain", drainTarget: nil))
    }

    @Test func afterAResetAPaneOnTheNextAccountMovesBackToTheTop() {
        // acct-top hit its 5-hour limit, its pane moved to acct-next; the 5-hour reset puts acct-top back in front.
        let next = input("acct-next", r5: 80, r7: 70, reset5: 4, reset7: 100)
        let top = input("acct-top", r5: 100, r7: 30, reset5: 5, reset7: 10)
        #expect(FloatDrainFirst.shouldRebalance(current: next, target: top, now: now))
        #expect(!FloatDrainFirst.shouldRebalance(current: top, target: next, now: now))
        #expect(FloatDrainFirst.entry(top, now: now).score
                    == FloatDrainFirst.wasteScore(remaining: 30, reset: hours(10), window: FloatDrainFirst.weekLength, now: now))
    }

    @Test func aBalancingMoveNeedsATargetAheadInDrainOrderWithASeat() {
        let here = input("acct-here", r5: 80, r7: 50, reset5: 4, reset7: 48)
        // Behind in drain order (more would be lost there later): stays.
        let behind = input("acct-behind", r5: 90, r7: 90, reset5: 4, reset7: 150)
        #expect(!FloatDrainFirst.shouldRebalance(current: here, target: behind, now: now))
        // Ahead but full: no seat for the pane.
        let full = input("acct-full", r5: 90, r7: 20, reset5: 4, reset7: 10, full: true)
        #expect(!FloatDrainFirst.shouldRebalance(current: here, target: full, now: now))
        // An exact tie (both windows): no move for nothing.
        let twin = input("acct-twin", r5: 80, r7: 50, reset5: 4, reset7: 48)
        #expect(!FloatDrainFirst.shouldRebalance(current: here, target: twin, now: now))
        // Unknown week on the target, a target at 0%, or the same account: never.
        #expect(!FloatDrainFirst.shouldRebalance(current: here, target: input("acct-unknown", r5: 10, reset5: 1), now: now))
        #expect(!FloatDrainFirst.shouldRebalance(current: here, target: input("acct-empty", r5: 0, r7: 10, reset7: 5), now: now))
        #expect(!FloatDrainFirst.shouldRebalance(current: here, target: here, now: now))
        // The pane's own account marked unusable (e.g. by a caller that skips "this account") still counts
        // as where it is.
        var mine = here
        mine.unusable = true
        let ahead = input("acct-ahead", r5: 90, r7: 20, reset5: 4, reset7: 10)
        #expect(FloatDrainFirst.shouldRebalance(current: mine, target: ahead, now: now))
    }

    // MARK: Target hysteresis

    @Test func aNearTiedChallengerDoesNotTakeOverTheDrainTarget() {
        // Weekly waste scores: acct-held 21 × 48/168 = 6.0, acct-close 20 × 48/168 ≈ 5.71 (less than the margin apart).
        let ranked = FloatDrainFirst.ranked([
            input("acct-close", r5: 90, r7: 20, reset5: 4, reset7: 48),
            input("acct-held", r5: 90, r7: 21, reset5: 4, reset7: 48),
            input("acct-far", r5: 90, r7: 90, reset5: 4, reset7: 150),
        ], now: now)
        #expect(FloatDrainFirst.target(ranked) == "acct-close")
        #expect(FloatDrainFirst.target(ranked, keeping: "acct-held") == "acct-held")
        // No previous target, an unknown one, or a previous one not near the top: the top one.
        #expect(FloatDrainFirst.target(ranked, keeping: nil) == "acct-close")
        #expect(FloatDrainFirst.target(ranked, keeping: "acct-gone") == "acct-close")
        #expect(FloatDrainFirst.target(ranked, keeping: "acct-far") == "acct-close")
        // A margin of zero turns hysteresis off.
        #expect(FloatDrainFirst.target(ranked, keeping: "acct-held", margin: 0) == "acct-close")
    }

    @Test func aClearlyBetterChallengerOrAnUnusableHeldTargetSwitchesTheDrainTarget() {
        let clear = FloatDrainFirst.ranked([
            input("acct-new", r5: 90, r7: 30, reset5: 4, reset7: 6),     // 30 × 6/168 ≈ 1.07
            input("acct-held", r5: 90, r7: 40, reset5: 4, reset7: 100),  // 40 × 100/168 ≈ 23.8
        ], now: now)
        #expect(FloatDrainFirst.target(clear, keeping: "acct-held") == "acct-new")
        // The held account ran out (5 hours at 0%): the next one takes over at once.
        let out = FloatDrainFirst.ranked([
            input("acct-held", r5: 0, r7: 20, reset5: 2, reset7: 48),
            input("acct-next", r5: 90, r7: 21, reset5: 4, reset7: 48),
        ], now: now)
        #expect(FloatDrainFirst.target(out, keeping: "acct-held") == "acct-next")
        // A held target that is full keeps the role (full still counts as the target).
        let full = FloatDrainFirst.ranked([
            input("acct-close", r5: 90, r7: 20, reset5: 4, reset7: 48),
            input("acct-held", r5: 90, r7: 21, reset5: 4, reset7: 48, full: true),
        ], now: now)
        #expect(FloatDrainFirst.target(full, keeping: "acct-held") == "acct-held")
    }
}
