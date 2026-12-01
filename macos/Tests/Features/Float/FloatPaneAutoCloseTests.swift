import Foundation
import Testing
@testable import Ghostty

struct FloatPaneAutoCloseTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let pane = "BBBBBBBB-0000-0000-0000-000000000002"

    /// A plain shell: no Claude process, no session, at the prompt, empty for 11 minutes.
    private func emptyShell() -> FloatPaneAutoClose.Snapshot {
        .init(paneID: pane, claudeRunning: false, atPrompt: true, emptySince: now.addingTimeInterval(-11 * 60))
    }

    /// A finished Claude on an account with 0% weekly left, unchanged for 11 minutes.
    private func spent(_ phase: FloatPaneState.Phase = .stopFailed) -> FloatPaneAutoClose.Snapshot {
        .init(paneID: pane, claudeRunning: true, sessionID: "sess-1", phase: phase,
              phaseAt: now.addingTimeInterval(-11 * 60), atPrompt: false, weeklyRemaining: 0)
    }

    private func decide(_ s: FloatPaneAutoClose.Snapshot) -> FloatPaneAutoClose.Decision {
        FloatPaneAutoClose.decide(s, now: now)
    }

    // Regression: empty shells and a spent stopfail pane used to stay open until closed by hand.
    @Test func closesEmptyShellsAndSpentPanes() {
        #expect(decide(emptyShell()) == .close(.emptyShell))
        #expect(decide(spent(.stopFailed)) == .close(.weeklySpent))
        #expect(decide(spent(.done)) == .close(.weeklySpent))
        #expect(decide(spent(.idle)) == .close(.weeklySpent))
    }

    @Test func waitsTenMinutesFirst() {
        var shell = emptyShell()
        shell.emptySince = now.addingTimeInterval(-9 * 60)
        #expect(decide(shell) == .keep("empty_recent"))
        shell.emptySince = nil
        #expect(decide(shell) == .keep("empty_recent"))
        var claude = spent()
        claude.phaseAt = now.addingTimeInterval(-9 * 60)
        #expect(decide(claude) == .keep("changed_recently"))
        claude.phaseAt = nil
        #expect(decide(claude) == .keep("changed_recently"))
        // Exactly the idle time counts.
        claude.phaseAt = now.addingTimeInterval(-FloatPaneAutoClose.defaultIdle)
        #expect(decide(claude) == .close(.weeklySpent))
    }

    @Test func neverClosesAPaneThatStillMatters() {
        for base in [emptyShell(), spent()] {
            var s = base; s.isController = true
            #expect(decide(s) == .keep("controller"))
            s = base; s.role = "reviewer"
            #expect(decide(s) == .keep("role"))
            s = base; s.subagents = 1
            #expect(decide(s) == .keep("subagents"))
            s = base; s.backgroundBusy = true
            #expect(decide(s) == .keep("busy"))
        }
        // A blank role is no role.
        var s = spent(); s.role = "  "
        #expect(decide(s) == .close(.weeklySpent))
    }

    @Test func neverClosesARunningTurnOrAQuestion() {
        for phase in [FloatPaneState.Phase.running, .question] {
            var s = spent(); s.phase = phase
            #expect(decide(s) == .keep("turn"))
        }
    }

    @Test func aClaudeWithQuotaLeftOrUnknownStays() {
        var s = spent(); s.weeklyRemaining = 1
        #expect(decide(s) == .keep("quota_left"))
        s.weeklyRemaining = nil
        #expect(decide(s) == .keep("quota_left"))
    }

    @Test func crashedOrOffClaudeIsNotASpentPane() {
        var s = spent(.crashed)
        #expect(decide(s) == .keep("state"))
        s = spent(.off)
        #expect(decide(s) == .keep("state"))
    }

    @Test func aShellIsOnlyEmptyWithoutClaudeSessionOrCommand() {
        var s = emptyShell(); s.claudeRunning = true
        #expect(!FloatPaneAutoClose.isEmptyShell(s))
        s = emptyShell(); s.claudeRunning = nil
        #expect(!FloatPaneAutoClose.isEmptyShell(s))
        s = emptyShell(); s.sessionID = "sess-1"
        #expect(!FloatPaneAutoClose.isEmptyShell(s))
        // A shell running a command (a dev server, a build) is not empty.
        s = emptyShell(); s.atPrompt = false
        #expect(!FloatPaneAutoClose.isEmptyShell(s))
        #expect(decide(s) == .keep("state"))
        s = emptyShell(); s.phase = .idle
        #expect(!FloatPaneAutoClose.isEmptyShell(s))
        s = emptyShell(); s.phase = .off
        #expect(FloatPaneAutoClose.isEmptyShell(s))
        s.sessionID = ""
        #expect(FloatPaneAutoClose.isEmptyShell(s))
    }

    @Test func emptySinceKeepsTheFirstSightingAndResets() {
        let first = now.addingTimeInterval(-300)
        #expect(FloatPaneAutoClose.emptySince(previous: nil, isEmpty: true, now: now) == now)
        #expect(FloatPaneAutoClose.emptySince(previous: first, isEmpty: true, now: now) == first)
        #expect(FloatPaneAutoClose.emptySince(previous: first, isEmpty: false, now: now) == nil)
    }

    @Test func zeroIdleTurnsItOff() {
        #expect(FloatPaneAutoClose.decide(emptyShell(), now: now, idle: 0) == .keep("off"))
        #expect(FloatPaneAutoClose.decide(spent(), now: now, idle: 0) == .keep("off"))
    }
}
