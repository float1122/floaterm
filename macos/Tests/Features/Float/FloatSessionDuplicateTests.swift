import Foundation
import Testing
@testable import Ghostty

/// One Claude session must run in one pane only (e.g. a pane resumed the controller's session).
/// All IDs here are dummies.
struct FloatSessionDuplicateTests {
    private let sharedSession = "11111111-2222-4333-8444-555555555555"
    private let ownSession = "66666666-7777-4888-9999-aaaaaaaaaaaa"
    private let owner = "BBBBBBBB-0000-4000-8000-000000000002"
    private let pane = "AAAAAAAA-0000-4000-8000-000000000001"
    private let t0 = Date(timeIntervalSince1970: 2_000_000)

    @Test func prefixKeepsOnlyTheFirstEightCharacters() {
        #expect(FloatSessionDuplicateRules.prefix(sharedSession) == "11111111")
    }

    @Test func endedOrUnknownPhasesAreNotLive() {
        #expect(FloatSessionDuplicateRules.isLivePhase(.running))
        #expect(FloatSessionDuplicateRules.isLivePhase(.question))
        #expect(FloatSessionDuplicateRules.isLivePhase(.done))
        #expect(FloatSessionDuplicateRules.isLivePhase(.idle))
        #expect(FloatSessionDuplicateRules.isLivePhase(.stopFailed))
        #expect(!FloatSessionDuplicateRules.isLivePhase(.off))
        #expect(!FloatSessionDuplicateRules.isLivePhase(.crashed))
        #expect(!FloatSessionDuplicateRules.isLivePhase(nil))
    }

    @Test func openPaneWithLivePhaseIsLiveUntilTheWatchChecksIt() {
        let live = FloatSessionDuplicateRules.livePanes(
            phases: [owner.lowercased(): .idle, pane: .off], openPanes: [owner, pane],
            watchChecked: [], processLive: [])
        #expect(live == [owner])
    }

    @Test func closedPaneWithStaleIdleStateIsNotLive() {
        let live = FloatSessionDuplicateRules.livePanes(
            phases: [owner: .idle], openPanes: [pane], watchChecked: [], processLive: [])
        #expect(live.isEmpty)
    }

    @Test func checkedOpenPaneWithoutClaudeProcessIsNotLiveWhateverItsPhase() {
        let live = FloatSessionDuplicateRules.livePanes(
            phases: [owner: .idle, pane: .running], openPanes: [owner, pane],
            watchChecked: [owner.lowercased(), pane], processLive: [pane])
        #expect(live == [pane])
    }

    @Test func processEvidenceCountsEvenWithoutAState() {
        let live = FloatSessionDuplicateRules.livePanes(
            phases: [:], openPanes: [pane], watchChecked: [pane.lowercased()], processLive: [pane.lowercased()])
        #expect(live == [pane])
    }

    @Test func sameSessionMoveInOnePaneIsNotADuplicateWhileAStalePaneHoldsIt() {
        // Account switch / token move: the pane keeps its session. The other pane only has a stale state file.
        let sessions = [owner: sharedSession, pane: sharedSession]
        let live = FloatSessionDuplicateRules.livePanes(
            phases: [owner: .idle, pane: .idle], openPanes: [owner, pane],
            watchChecked: [owner, pane], processLive: [pane])
        #expect(FloatSessionTracker.duplicateOwner(sessionID: sharedSession, paneID: pane, launchSession: sharedSession,
                                                   sessionByPane: sessions, livePanes: live) == nil)
        #expect(FloatSessionTracker.duplicateOwner(sessionID: sharedSession, paneID: pane, launchSession: nil,
                                                   sessionByPane: sessions, livePanes: live) == nil)
    }

    @Test func sessionsByPaneKeepsOnlyCanonicalSessions() {
        let sessions = FloatSessionDuplicateRules.sessionsByPane([
            owner.lowercased(): sharedSession.uppercased(),
            pane: "not-a-session",
            "B": "",
        ])
        #expect(sessions == [owner: sharedSession])
    }

    @Test func otherLivePaneOnTheSameSessionIsFound() {
        let sessions = [owner: sharedSession, pane: sharedSession]
        #expect(FloatSessionDuplicateRules.otherPane(running: sharedSession, paneID: pane,
                                                     sessionByPane: sessions, livePanes: [owner, pane]) == owner)
        // The pane itself never counts, in any case spelling.
        #expect(FloatSessionDuplicateRules.otherPane(running: sharedSession, paneID: pane.lowercased(),
                                                     sessionByPane: [pane: sharedSession], livePanes: [pane]) == nil)
    }

    @Test func endedOtherPaneOrOtherSessionIsNoDuplicate() {
        let sessions = [owner: sharedSession, pane: sharedSession]
        #expect(FloatSessionDuplicateRules.otherPane(running: sharedSession, paneID: pane,
                                                     sessionByPane: sessions, livePanes: [pane]) == nil)
        #expect(FloatSessionDuplicateRules.otherPane(running: ownSession, paneID: pane,
                                                     sessionByPane: sessions, livePanes: [owner, pane]) == nil)
    }

    @Test func trackerNeverRefusesThePaneWhoseLaunchAlreadyResumesTheSession() {
        let sessions = [owner: sharedSession, pane: sharedSession]
        // The original owner keeps tracking its own session.
        #expect(FloatSessionTracker.duplicateOwner(sessionID: sharedSession, paneID: owner, launchSession: sharedSession.uppercased(),
                                                   sessionByPane: sessions, livePanes: [owner, pane]) == nil)
        // The newcomer, whose launch is on another session, is refused.
        #expect(FloatSessionTracker.duplicateOwner(sessionID: sharedSession, paneID: pane, launchSession: ownSession,
                                                   sessionByPane: sessions, livePanes: [owner, pane]) == owner)
    }

    @Test func duplicatesGroupLivePanesBySession() {
        let sessions = [owner: sharedSession, pane: sharedSession, "B": ownSession, "C": ownSession]
        let found = FloatSessionDuplicateRules.duplicates(sessionByPane: sessions, livePanes: [owner, pane, "B"])
        #expect(found == [FloatSessionDuplicate(sessionID: sharedSession, paneIDs: [pane, owner])])
        #expect(found.first?.pairKey == "\(pane)|\(owner)")
    }

    @Test func newcomerIsThePaneWhoseLaunchIsNotOnTheSession() {
        let dup = FloatSessionDuplicate(sessionID: sharedSession, paneIDs: [pane, owner])
        #expect(FloatSessionDuplicateRules.newcomer(dup, launchSessions: [owner: sharedSession, pane: ownSession]) == pane)
        #expect(FloatSessionDuplicateRules.newcomer(dup, launchSessions: [pane: sharedSession]) == owner)
        // Both launches on the session: the first pane in order.
        #expect(FloatSessionDuplicateRules.newcomer(dup, launchSessions: [pane: sharedSession, owner: sharedSession]) == pane)
    }

    // The owner's Claude came back (update, account move) after the last scan, which saw none.
    // Until the next scan its state is the only evidence; without it a ↑ in another pane adopted the session.
    @Test func aCheckedPaneWhoseStateChangedAfterTheScanCountsByItsState() {
        let scan = t0
        let back = FloatSessionDuplicateRules.livePanes(
            phases: [owner: .idle], openPanes: [owner, pane], watchChecked: [owner, pane], processLive: [],
            phaseTimes: [owner: scan.addingTimeInterval(10)], scanStartedAt: scan)
        #expect(back == [owner])
        let stale = FloatSessionDuplicateRules.livePanes(
            phases: [owner: .idle], openPanes: [owner, pane], watchChecked: [owner, pane], processLive: [],
            phaseTimes: [owner: scan.addingTimeInterval(-10)], scanStartedAt: scan)
        #expect(stale.isEmpty)
        let ended = FloatSessionDuplicateRules.livePanes(
            phases: [owner: .off], openPanes: [owner], watchChecked: [owner], processLive: [],
            phaseTimes: [owner: scan.addingTimeInterval(10)], scanStartedAt: scan)
        #expect(ended.isEmpty)
        #expect(FloatSessionTracker.duplicateOwner(sessionID: sharedSession, paneID: pane, launchSession: nil,
                                                   sessionByPane: [owner: sharedSession, pane: sharedSession],
                                                   livePanes: back) == owner)
    }

    // A pane with no recorded shell is judged by its own Claude processes (pane ID in the
    // environment), not by a state file that may be stale.
    @Test func panesWithoutAShellRecordAreJudgedByTheirClaudeProcesses() {
        let env = ["FLOATTERM_PANE_ID=\(owner)"]
        let candidates = [
            FloatProcessCandidate(pid: 20, parentPID: 1, args: .init(execPath: "/x/claude", argv: ["claude"], environment: env)),
            FloatProcessCandidate(pid: 21, parentPID: 1, args: .init(execPath: "/x/claude", argv: ["claude"],
                                                                     environment: ["FLOATTERM_PANE_ID=\(pane)"]),
                                  isZombie: true),
        ]
        let live = FloatClaudeLiveness.livePanesWithoutRoots([owner, pane], candidates: candidates)
        #expect(live == [owner])
    }

    // One incident is one session_duplicate, whichever of tracker and watch saw it first.
    @Test func anIncidentRecordedByOneSourceIsNotRecordedByTheOther() {
        var ledgers = FloatSessionDuplicateLedgers()
        let dup = FloatSessionDuplicate(sessionID: sharedSession, paneIDs: [owner, pane])
        let byTracker = ledgers.shouldRecord(dup, by: .tracker)
        #expect(byTracker)
        let byWatch = ledgers.shouldRecord(dup, by: .watch)
        #expect(!byWatch)
        // Both cleared, then it happens again: the watch may record the new occurrence.
        ledgers.tracker.resolve(current: [])
        ledgers.watch.resolve(current: [])
        let again = ledgers.shouldRecord(dup, by: .watch)
        #expect(again)
    }

    @Test func eventIsRecordedOncePerOccurrence() {
        var ledger = FloatSessionDuplicateLedger()
        let dup = FloatSessionDuplicate(sessionID: sharedSession, paneIDs: [pane, owner])
        let first = ledger.shouldRecord(dup)
        #expect(first)
        let again = ledger.shouldRecord(dup)
        #expect(!again)
        ledger.resolve(current: [dup])
        let stillOpen = ledger.shouldRecord(dup)
        #expect(!stillOpen)
        // Resolved, then seen again: a new occurrence.
        ledger.resolve(current: [])
        let reopened = ledger.shouldRecord(dup)
        #expect(reopened)
    }

    @Test func watchAndTrackerLedgersAreIndependent() {
        var ledgers = FloatSessionDuplicateLedgers()
        let dup = FloatSessionDuplicate(sessionID: sharedSession, paneIDs: [pane, owner])
        let tracked = ledgers.tracker.shouldRecord(dup)
        #expect(tracked)
        // A watch scan that does not see the duplicate must not reopen the tracker's record.
        ledgers.watch.resolve(current: [])
        let repeated = ledgers.tracker.shouldRecord(dup)
        #expect(!repeated)
    }

    @Test func alertIsSentOncePerPairPerHour() {
        var ledger = FloatSessionDuplicateLedger()
        let dup = FloatSessionDuplicate(sessionID: sharedSession, paneIDs: [pane, owner])
        let first = ledger.shouldAlert(dup, now: t0)
        #expect(first)
        ledger.resolve(current: [])
        let early = ledger.shouldAlert(dup, now: t0.addingTimeInterval(59 * 60))
        #expect(!early)
        let hourLater = ledger.shouldAlert(dup, now: t0.addingTimeInterval(60 * 60))
        #expect(hourLater)
        let other = FloatSessionDuplicate(sessionID: ownSession, paneIDs: ["B", "C"])
        let otherPair = ledger.shouldAlert(other, now: t0.addingTimeInterval(60 * 60))
        #expect(otherPair)
    }

    @Test func alertTextNamesPanesButNoSessionID() {
        let text = FloatTelegramAlertText.sessionDuplicate(panes: ["appa-main", "control-room"])
        #expect(text == "[Floaterm] 같은 Claude 세션이 패널 2개에서 동시에 돌고 있어 (패널: appa-main, control-room). 자동으로 끄지 않았어 — 하나를 /exit 해줘")
        #expect(!text.contains(sharedSession))
    }

    @Test func paneResumeHelperListsOtherPanesRecordingTheSession() {
        let sessions = [owner: sharedSession, pane: sharedSession.uppercased(), "B": ownSession]
        #expect(FloatPaneResume.panes(recording: sharedSession, in: sessions, excluding: owner.lowercased()) == [pane])
        #expect(FloatPaneResume.panes(recording: ownSession, in: sessions, excluding: "B").isEmpty)
    }
}

/// Which session the launch restore started in each pane, for the update-restart nudge.
struct FloatRestoredSessionMapTests {
    private let session = "66666666-7777-4888-9999-aaaaaaaaaaaa"

    @Test func remembersTheResumedSessionPerPane() {
        var map = FloatRestoredSessionMap()
        map.note(paneID: "aaaa", command: "claude --model opus --resume '\(session)'")
        map.note(paneID: "B", command: "claude")
        map.note(paneID: "C", command: nil)
        map.note(paneID: "D", command: "claude --model opus -c")
        #expect(map.resume(paneID: "AAAA") == .session(session))
        #expect(map.resume(paneID: "B") == nil)
        #expect(map.resume(paneID: "C") == nil)
        #expect(map.resume(paneID: "D") == .continued)
    }

    @Test func aLaterNonResumeLaunchClearsThePane() {
        var map = FloatRestoredSessionMap()
        map.note(paneID: "A", command: "claude --resume \(session)")
        map.note(paneID: "A", command: "claude")
        #expect(map.resume(paneID: "A") == nil)
    }
}

/// floaterm-alert is a node script: launched from the app (no shell PATH) it must still find node.
struct FloatTelegramLaunchTests {
    private let binary = URL(fileURLWithPath: "/Users/x/.local/bin/floaterm-alert")

    @Test func nodeScriptRunsThroughTheFirstKnownNode() {
        let plan = FloatTelegramAlert.launchPlan(binary: binary, shebang: "#!/usr/bin/env node") { path in
            path == "/usr/local/bin/node"
        }
        #expect(plan.executable.path == "/usr/local/bin/node")
        #expect(plan.arguments == [binary.path, "send"])
        #expect(plan.environment["PATH"] == "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
        #expect(!plan.nodeMissing)
        // The message never reaches argv.
        #expect(!plan.arguments.contains { $0.contains("Floaterm") })
    }

    @Test func homebrewNodeIsPreferred() {
        let plan = FloatTelegramAlert.launchPlan(binary: binary, shebang: "#!/usr/bin/env node") { _ in true }
        #expect(plan.executable.path == "/opt/homebrew/bin/node")
    }

    @Test func missingNodeFallsBackToTheBinaryWithAKnownPath() {
        let plan = FloatTelegramAlert.launchPlan(binary: binary, shebang: "#!/usr/bin/env node") { _ in false }
        #expect(plan.executable == binary)
        #expect(plan.arguments == ["send"])
        #expect(plan.environment["PATH"] == "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
        #expect(plan.nodeMissing)
    }

    @Test func interpreterIsTheFirstTokenOrTheWordAfterEnv() {
        #expect(FloatTelegramAlert.shebangInterpreter("#!/usr/bin/env node") == "node")
        #expect(FloatTelegramAlert.shebangInterpreter("#!/usr/bin/env -S node --no-warnings") == "node")
        #expect(FloatTelegramAlert.shebangInterpreter("#! /opt/homebrew/bin/node") == "node")
        #expect(FloatTelegramAlert.shebangInterpreter("#!/bin/sh") == "sh")
        #expect(FloatTelegramAlert.shebangInterpreter("#!/usr/bin/env nodemon") == "nodemon")
        #expect(FloatTelegramAlert.shebangInterpreter("not a shebang") == nil)
    }

    @Test func nodeLookalikeInterpreterRunsDirectly() {
        let plan = FloatTelegramAlert.launchPlan(binary: binary, shebang: "#!/bin/sh # needs node") { _ in true }
        #expect(plan.executable == binary)
        let mon = FloatTelegramAlert.launchPlan(binary: binary, shebang: "#!/usr/bin/env nodemon") { _ in true }
        #expect(mon.executable == binary)
    }

    @Test func nonNodeBinaryRunsDirectly() {
        let plan = FloatTelegramAlert.launchPlan(binary: binary, shebang: nil) { _ in true }
        #expect(plan.executable == binary)
        #expect(plan.arguments == ["send"])
        #expect(!plan.nodeMissing)
    }
}
