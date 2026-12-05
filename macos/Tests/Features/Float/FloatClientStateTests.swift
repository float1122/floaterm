import Testing
import XCTest
@testable import Ghostty

/// A forced pane_send_text ends with Enter: never while Codex shows its own approval prompt.
struct FloatCodexApprovalScreenTests {
    @Test(arguments: [
        "Would you like to run the following command?\n\n  $ rm -rf build\n\n› 1. Yes, proceed (y)\n  2. No, and tell Codex what to do differently (esc)",
        "Would you like to make the following edits?\n  src/app.swift (+2 -1)\n› 1. Yes, proceed",
        "Do you want to approve network access to \"example.com\"?\n› 1. Yes, just this once",
        "playwright needs your approval.\n› 1. Yes, proceed",
        "Would you like to grant these permissions?",
        "› 1. Yes, and don’t ask again for commands that start with `git`",
    ])
    func approvalPromptOnScreenIsDetected(_ screen: String) {
        #expect(FloatClientState.codexApprovalOnScreen("› earlier output\n" + screen + "\n\n"))
    }

    @Test func ordinaryScreensAreNotApprovalPrompts() {
        #expect(!FloatClientState.codexApprovalOnScreen(""))
        #expect(!FloatClientState.codexApprovalOnScreen("› Working (12s • esc to interrupt)\n\n▌ Ask Codex to do anything"))
        #expect(!FloatClientState.codexApprovalOnScreen("Usage limit reached. Try again later."))
    }

    @Test func onlyTheScreenTailCounts() {
        let old = "Would you like to run the following command?\n› 1. Yes, proceed\n"
        let filler = String(repeating: "log line\n", count: FloatClientState.approvalScreenLines + 5)
        #expect(!FloatClientState.codexApprovalOnScreen(old + filler))
        #expect(FloatClientState.codexApprovalOnScreen(filler + old))
    }
}

final class FloatClientStateTests: XCTestCase {
    private let pane = "11111111-2222-3333-AAAA-555555555555"
    private let helper = "/fixture/Float.app/Contents/MacOS/floatterm-mcp"
    private let root = FloatPaneRoot(pid: 10, startTime: 100)

    private func process(_ pid: Int32, parent: Int32, path: String, argv: [String], start: Int64) -> FloatProcessCandidate {
        .init(pid: pid, parentPID: parent,
              args: .init(execPath: path, argv: argv, environment: ["FLOATTERM_PANE_ID=" + pane]), startTime: start)
    }

    private func fixtures(client: FloatClient = .codex) -> [FloatProcessCandidate] {
        let program = client == .codex ? "codex" : "agy"
        let args = FloatClientAdapters.LaunchAdapter.mcpArguments(program: program, paneID: pane, helper: helper)
        return [process(10, parent: 1, path: "/bin/zsh", argv: ["zsh"], start: 100),
                process(20, parent: 10, path: helper,
                        argv: [helper, "--client-run", "/fixture/bin/" + program] + args, start: 200),
                process(30, parent: 20, path: "/fixture/bin/" + program, argv: [program], start: 300)]
    }

    private func authenticated(_ rows: [FloatProcessCandidate], claim: String? = nil, client: FloatClient = .codex) -> Bool {
        FloatPeerAuth.verdict(peerPID: 20, claimedPaneID: claim ?? pane, root: root, trusted: [],
                              in: rows, client: client, helperPath: helper) == .allowed
    }

    private func receive(_ state: FloatClientState, _ event: [String: Any], rows: [FloatProcessCandidate],
                         client: FloatClient = .codex) -> Bool {
        guard authenticated(rows, client: client) else { return false }
        return state.receive(paneID: pane, client: client, command: client == .codex ? "codex" : "agy",
                             peerPID: 20, args: event, candidates: rows, helper: helper,
                             clientDirectory: { _ in "/fixture/bin" })
    }

    func testSupervisorBindingAndNormalExit() {
        var events: [(String, [String: Any])] = []
        let state = FloatClientState { events.append(($0, $2)) }
        let rows = fixtures()
        XCTAssertTrue(receive(state, ["event": "launch"], rows: rows))
        XCTAssertFalse(receive(state, ["event": "launch"], rows: rows))
        XCTAssertTrue(receive(state, ["event": "started", "pid": 30], rows: rows))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "unknown")
        // Process tracking alone never opens a gate; other automation keeps readiness_unavailable.
        // Only the private `turn_complete` from a verified notifier marks a turn done (tests below).
        XCTAssertEqual(FloatClientAdapters.readinessRefusal(for: .codex), "readiness_unavailable")
        XCTAssertFalse(receive(state, ["event": "done", "thread": "t", "turn": "old-turn"], rows: rows))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "unknown")
        XCTAssertFalse(receive(state, ["event": "exited", "exit_code": 0, "signal": 0], rows: rows))
        let exited = Array(rows.prefix(2))
        XCTAssertTrue(receive(state, ["event": "exited", "exit_code": 0, "signal": 0, "unexpected": true], rows: exited))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: exited), "off")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.0, "client_exited")
        XCTAssertEqual(events.first?.1["client"] as? String, "codex")
        XCTAssertEqual(events.first?.1["unexpected"] as? Bool, false)
        XCTAssertFalse(receive(state, ["event": "exited", "exit_code": 0, "signal": 0], rows: exited))
    }

    func testAgyNoCompletionAndAbnormalExit() {
        for (code, signal) in [(1, 0), (0, 15)] {
            var events: [[String: Any]] = []
            let state = FloatClientState { _, _, fields in events.append(fields) }
            let rows = fixtures(client: .gemini)
            XCTAssertTrue(receive(state, ["event": "launch"], rows: rows, client: .gemini))
            XCTAssertTrue(receive(state, ["event": "started", "pid": 30], rows: rows, client: .gemini))
            XCTAssertEqual(state.phase(paneID: pane, client: .gemini, candidates: rows), "unknown")
            XCTAssertEqual(FloatClientAdapters.readinessRefusal(for: .gemini), "readiness_unavailable")
            XCTAssertTrue(receive(state, ["event": "exited", "exit_code": code, "signal": signal,
                                         "unexpected": false], rows: Array(rows.prefix(2)), client: .gemini))
            XCTAssertEqual(events.first?["unexpected"] as? Bool, true)
        }
    }

    func testImmediateSpawnFailureReportsExitWithoutChildObservation() {
        var count = 0
        let state = FloatClientState { _, _, _ in count += 1 }
        let rows = Array(fixtures().prefix(2))
        XCTAssertTrue(receive(state, ["event": "launch"], rows: rows))
        XCTAssertTrue(receive(state, ["event": "exited", "exit_code": 127, "signal": 0], rows: rows))
        XCTAssertEqual(count, 1)
    }

    func testSpoofedPaneWrongExecutableAndOutsideAncestryAreRefused() {
        let rows = fixtures()
        XCTAssertFalse(authenticated(rows, claim: "OTHER-PANE"))
        var wrong = rows
        wrong[1] = process(20, parent: 10, path: "/tmp/fake-helper", argv: rows[1].args.argv, start: 200)
        XCTAssertFalse(receive(FloatClientState(emit: { _, _, _ in }), ["event": "launch"], rows: wrong))
        wrong[1] = process(20, parent: 1, path: helper, argv: rows[1].args.argv, start: 200)
        XCTAssertFalse(receive(FloatClientState(emit: { _, _, _ in }), ["event": "launch"], rows: wrong))
        wrong[1] = process(20, parent: 10, path: helper, argv: [helper, "--client-run", "/tmp/fake-client"], start: 200)
        XCTAssertFalse(receive(FloatClientState(emit: { _, _, _ in }), ["event": "launch"], rows: wrong))
    }

    func testLiveClientWithoutChildObservationStaysUnknownAndOffIsSticky() {
        let state = FloatClientState(emit: { _, _, _ in })
        let rows = fixtures()
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "unknown")
        XCTAssertTrue(receive(state, ["event": "launch"], rows: rows))
        // Supervisor registered but no child observed yet: never reported as resting or off.
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "unknown")
        XCTAssertTrue(receive(state, ["event": "started", "pid": 30], rows: rows))
        XCTAssertFalse(receive(state, ["event": "started", "pid": 30], rows: rows))
        // A different client discriminator never reads this pane's record.
        XCTAssertEqual(state.phase(paneID: pane, client: .gemini, candidates: rows), "unknown")
        let exited = Array(rows.prefix(2))
        XCTAssertTrue(receive(state, ["event": "exited", "exit_code": 0, "signal": 0], rows: exited))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: Array(rows.prefix(1))), "off")
        XCTAssertFalse(receive(state, ["event": "started", "pid": 30], rows: rows))
    }

    func testClaudeAndCustomPanesNeverRecordLifecycle() {
        let state = FloatClientState(emit: { _, _, _ in XCTFail("no event for Claude/custom panes") })
        let rows = fixtures()
        for client: FloatClient? in [nil, .claude, .custom] {
            XCTAssertFalse(state.receive(paneID: pane, client: client, command: "codex", peerPID: 20,
                                         args: ["event": "launch"], candidates: rows, helper: helper,
                                         clientDirectory: { _ in "/fixture/bin" }))
        }
        XCTAssertTrue(state.records.isEmpty)
    }

    func testRelaunchAfterOffStartsFreshRecord() {
        var events: [String] = []
        let state = FloatClientState { event, _, _ in events.append(event) }
        let rows = fixtures()
        XCTAssertTrue(receive(state, ["event": "launch"], rows: rows))
        XCTAssertTrue(receive(state, ["event": "started", "pid": 30], rows: rows))
        XCTAssertTrue(receive(state, ["event": "exited", "exit_code": 0, "signal": 0], rows: Array(rows.prefix(2))))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "off")
        // New supervisor generation (new PID/start time) in the same pane.
        let shell = rows[0]
        let next = [shell,
                    process(21, parent: 10, path: helper, argv: rows[1].args.argv, start: 500),
                    process(31, parent: 21, path: "/fixture/bin/codex", argv: ["codex"], start: 600)]
        XCTAssertTrue(FloatPeerAuth.verdict(peerPID: 21, claimedPaneID: pane, root: root, trusted: [],
                                            in: next, client: .codex, helperPath: helper) == .allowed)
        XCTAssertTrue(state.receive(paneID: pane, client: .codex, command: "codex", peerPID: 21,
                                    args: ["event": "launch"], candidates: next, helper: helper,
                                    clientDirectory: { _ in "/fixture/bin" }))
        XCTAssertNil(state.records[pane]?.process)
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: next), "unknown")
        XCTAssertTrue(state.receive(paneID: pane, client: .codex, command: "codex", peerPID: 21,
                                    args: ["event": "started", "pid": 31], candidates: next, helper: helper,
                                    clientDirectory: { _ in "/fixture/bin" }))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: next), "unknown")
        // The old supervisor generation can no longer report for this pane.
        XCTAssertFalse(receive(state, ["event": "exited", "exit_code": 1, "signal": 0], rows: [shell, rows[1]] + next.dropFirst()))
        XCTAssertEqual(events, ["client_exited"])
    }

    func testLiveSupervisorBlocksSecondLaunchUntilOff() {
        let state = FloatClientState(emit: { _, _, _ in })
        let rows = fixtures()
        XCTAssertTrue(receive(state, ["event": "launch"], rows: rows))
        let second = rows + [process(22, parent: 10, path: helper, argv: rows[1].args.argv, start: 700)]
        XCTAssertFalse(state.receive(paneID: pane, client: .codex, command: "codex", peerPID: 22,
                                     args: ["event": "launch"], candidates: second, helper: helper,
                                     clientDirectory: { _ in "/fixture/bin" }))
    }

    func testForgetAndPruneDropClosedPaneRecords() {
        let state = FloatClientState(emit: { _, _, _ in })
        let rows = fixtures()
        XCTAssertTrue(receive(state, ["event": "launch"], rows: rows))
        state.prune { $0 == self.pane }
        XCTAssertNotNil(state.records[pane])
        state.prune { _ in false }
        XCTAssertNil(state.records[pane])
        XCTAssertTrue(receive(state, ["event": "launch"], rows: rows))
        state.forget(paneID: pane.lowercased())
        XCTAssertTrue(state.records.isEmpty)
    }

    // MARK: Codex turn completion (notify) and send readiness

    private func notifier(_ pid: Int32, parent: Int32 = 30, path: String? = nil, start: Int64 = 400,
                          flag: String = FloatCodexNotify.flag) -> FloatProcessCandidate {
        process(pid, parent: parent, path: path ?? helper,
                argv: [path ?? helper, flag, "[]", #"{"type":"agent-turn-complete"}"#], start: start)
    }

    /// Socket peer check (exact helper, claimed pane, shell ancestry) and then the state's own rules.
    private func complete(_ state: FloatClientState, from peer: FloatProcessCandidate, inputs: [String],
                          rows: [FloatProcessCandidate], claim: String? = nil) -> Bool {
        let all = rows + [peer]
        guard FloatPeerAuth.verdict(peerPID: peer.pid, claimedPaneID: claim ?? pane, root: root, trusted: [],
                                    in: all, client: .codex, helperPath: helper) == .allowed else { return false }
        return state.receive(paneID: pane, client: .codex, command: "codex", peerPID: peer.pid,
                             args: ["event": "turn_complete", "inputs": inputs], candidates: all, helper: helper,
                             clientDirectory: { _ in "/fixture/bin" })
    }

    private func startedCodex(_ state: FloatClientState, notify: Bool? = true) -> [FloatProcessCandidate] {
        let rows = fixtures()
        XCTAssertTrue(receive(state, ["event": "launch"], rows: rows))
        var started: [String: Any] = ["event": "started", "pid": 30]
        if let notify { started["notify"] = notify }
        XCTAssertTrue(receive(state, started, rows: rows))
        return rows
    }

    func testCodexLaunchStartedDoneSendRunningDone() {
        var events: [(String, [String: Any])] = []
        let state = FloatClientState { events.append(($0, $2)) }
        let rows = startedCodex(state)
        func refusal() -> String? {
            state.sendRefusal(paneID: pane, client: .codex, program: "codex", candidates: rows)
        }
        // Started is not ready: the TUI may be loading or showing its own dialog.
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "unknown")
        XCTAssertEqual(refusal(), FloatClientState.codexNotReady("unknown"))
        // First turn (initial prompt or human input; nothing sent by Floaterm) completes.
        XCTAssertTrue(complete(state, from: notifier(40), inputs: [FloatCodexNotify.digest("initial prompt")], rows: rows))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "done")
        XCTAssertNil(refusal())
        XCTAssertEqual(events.last?.0, "client_turn_done")
        XCTAssertEqual(events.last?.1["matched_send"] as? Bool, false)
        // Floaterm sends: running, and no second send until its own turn completes.
        state.noteSent(paneID: pane, text: "next task")
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "running")
        XCTAssertEqual(refusal(), FloatClientState.codexNotReady("running"))
        // A late completion of another turn (earlier or human-typed) does not finish Floaterm's turn.
        XCTAssertTrue(complete(state, from: notifier(41, start: 410), inputs: [FloatCodexNotify.digest("human text")], rows: rows))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "running")
        // Visible to the controller, without text or digest.
        XCTAssertEqual(events.last?.0, "client_turn_unmatched")
        XCTAssertEqual(Set(events.last?.1.keys.map { $0 } ?? []), ["client", "state"])
        XCTAssertEqual(events.last?.1["state"] as? String, "running")
        // The completion whose inputs include the sent text (Codex may trim it) → done.
        XCTAssertTrue(complete(state, from: notifier(42, start: 420), inputs: [FloatCodexNotify.digest(" next task\n")], rows: rows))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "done")
        XCTAssertEqual(events.last?.1["matched_send"] as? Bool, true)
        XCTAssertEqual(events.map(\.0), ["client_turn_done", "client_turn_unmatched", "client_turn_done"])
        // Exit → off; nothing can be sent.
        let exited = Array(rows.prefix(2))
        XCTAssertTrue(receive(state, ["event": "exited", "exit_code": 0, "signal": 0], rows: exited))
        XCTAssertEqual(state.sendRefusal(paneID: pane, client: .codex, program: "codex", candidates: exited),
                       FloatClientState.codexNotReady("off"))
    }

    func testCodexNotifySpoofsAreRefused() {
        let pending = FloatClientState(emit: { _, _, _ in XCTFail("no completion before started") })
        let launched = fixtures()
        XCTAssertTrue(receive(pending, ["event": "launch"], rows: launched))
        // Before started: no supervised client identity to descend from.
        XCTAssertFalse(complete(pending, from: notifier(40), inputs: [], rows: launched))

        let state = FloatClientState(emit: { _, _, _ in })
        let rows = startedCodex(state)
        // Wrong pane claim (payload/claim never selects the pane).
        XCTAssertFalse(complete(state, from: notifier(40), inputs: [], rows: rows, claim: "99999999-2222-3333-AAAA-555555555555"))
        // Wrong executable (not the exact bundled helper).
        XCTAssertFalse(complete(state, from: notifier(40, path: "/tmp/fake-helper"), inputs: [], rows: rows))
        // Outside the pane's shell ancestry.
        XCTAssertFalse(complete(state, from: notifier(40, parent: 1), inputs: [], rows: rows))
        // In the pane tree but not under the supervised Codex (e.g. spawned by the supervisor or shell).
        XCTAssertFalse(complete(state, from: notifier(40, parent: 20), inputs: [], rows: rows))
        XCTAssertFalse(complete(state, from: notifier(40, parent: 10), inputs: [], rows: rows))
        // Helper not in notify mode, malformed inputs, or a notifier older than the client (this last
        // one is already stopped by FloatPeerAuth's chronological chain; the state's own guard is
        // covered by testTurnCompleteStateGuardsBehindPeerAuth).
        XCTAssertFalse(complete(state, from: notifier(40, flag: "--client-run"), inputs: [], rows: rows))
        XCTAssertFalse(complete(state, from: notifier(40), inputs: ["not-a-digest"], rows: rows))
        XCTAssertFalse(complete(state, from: notifier(40, start: 250), inputs: [], rows: rows))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "unknown")
        // The genuine notifier is accepted once; the same process cannot report twice.
        XCTAssertTrue(complete(state, from: notifier(40), inputs: [], rows: rows))
        state.noteSent(paneID: pane, text: "x")
        XCTAssertFalse(complete(state, from: notifier(40), inputs: [FloatCodexNotify.digest("x")], rows: rows))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "running")
        // After off: refused.
        let exited = Array(rows.prefix(2))
        XCTAssertTrue(receive(state, ["event": "exited", "exit_code": 0, "signal": 0], rows: exited))
        XCTAssertFalse(complete(state, from: notifier(43, start: 430), inputs: [FloatCodexNotify.digest("x")], rows: rows))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "off")
    }

    /// Only Codex itself runs the notifier: a helper started by something Codex ran (a tool command,
    /// a script, a shell) is a grandchild and never reports a turn as done.
    func testGrandchildNotifierIsRefused() {
        let state = FloatClientState(emit: { _, _, _ in XCTFail("no completion from a grandchild") })
        var rows = startedCodex(state)
        rows.append(process(35, parent: 30, path: "/bin/sh", argv: ["sh", "-c", "tool"], start: 350))
        XCTAssertFalse(complete(state, from: notifier(40, parent: 35), inputs: [], rows: rows))
        rows.append(process(36, parent: 35, path: "/usr/bin/env", argv: ["env"], start: 360))
        XCTAssertFalse(complete(state, from: notifier(41, parent: 36, start: 410), inputs: [], rows: rows))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "unknown")
        // The direct child is still accepted.
        let accepted = FloatClientState(emit: { _, _, _ in })
        let direct = startedCodex(accepted)
        XCTAssertTrue(complete(accepted, from: notifier(42, parent: 30, start: 420), inputs: [], rows: direct))
        XCTAssertEqual(accepted.phase(paneID: pane, client: .codex, candidates: direct), "done")
    }

    func testCodexWithoutChainedNotifierNeverBecomesDone() {
        for notify: Bool? in [false, nil] {
            let state = FloatClientState(emit: { _, _, _ in XCTFail("no completion without a chained notifier") })
            let rows = startedCodex(state, notify: notify)
            XCTAssertFalse(complete(state, from: notifier(40), inputs: [], rows: rows))
            XCTAssertEqual(state.sendRefusal(paneID: pane, client: .codex, program: "codex", candidates: rows),
                           notify == false ? FloatClientState.notifyUnavailableRefusal : FloatClientState.codexNotReady("unknown"))
        }
    }

    func testAgySendRefusalNamesMissingCompletionSignal() {
        let state = FloatClientState(emit: { _, _, _ in XCTFail("agy never records a completion") })
        let rows = fixtures(client: .gemini)
        XCTAssertTrue(receive(state, ["event": "launch"], rows: rows, client: .gemini))
        XCTAssertTrue(receive(state, ["event": "started", "pid": 30, "notify": true], rows: rows, client: .gemini))
        XCTAssertNil(state.records[pane]?.notify)
        XCTAssertFalse(state.receive(paneID: pane, client: .gemini, command: "agy", peerPID: 40,
                                     args: ["event": "turn_complete", "inputs": []], candidates: rows + [notifier(40)],
                                     helper: helper, clientDirectory: { _ in "/fixture/bin" }))
        let refusal = state.sendRefusal(paneID: pane, client: .gemini, program: "agy", candidates: rows)
        XCTAssertEqual(refusal, FloatClientState.agySendRefusal)
        XCTAssertNotEqual(refusal, "readiness_unavailable")
        state.noteSent(paneID: pane, text: "x")
        XCTAssertEqual(state.phase(paneID: pane, client: .gemini, candidates: rows), "unknown")
    }

    /// The state's own guards, called directly (FloatPeerAuth would already stop some of these).
    func testTurnCompleteStateGuardsBehindPeerAuth() {
        let state = FloatClientState(emit: { _, _, _ in })
        let rows = startedCodex(state)
        func direct(_ peer: FloatProcessCandidate, _ inputs: Any, rows: [FloatProcessCandidate]) -> Bool {
            state.receive(paneID: pane, client: .codex, command: "codex", peerPID: peer.pid,
                          args: ["event": "turn_complete", "inputs": inputs], candidates: rows + [peer],
                          helper: helper, clientDirectory: { _ in "/fixture/bin" })
        }
        // Notifier older than the supervised Codex.
        XCTAssertFalse(direct(notifier(40, start: 250), [String](), rows: rows))
        // Supervisor or Codex no longer alive (zombie) at turn_complete.
        var dead = rows
        dead[1].isZombie = true
        XCTAssertFalse(direct(notifier(41, start: 410), [String](), rows: dead))
        dead = rows
        dead[2].isZombie = true
        XCTAssertFalse(direct(notifier(42, start: 420), [String](), rows: dead))
        // Input bounds and element types.
        let digest = FloatCodexNotify.digest("x")
        XCTAssertFalse(direct(notifier(43, start: 430), Array(repeating: digest, count: FloatCodexNotify.maxInputs + 1), rows: rows))
        XCTAssertFalse(direct(notifier(44, start: 440), [1, 2], rows: rows))
        XCTAssertFalse(direct(notifier(45, start: 450), [digest, 3] as [Any], rows: rows))
        XCTAssertFalse(direct(notifier(46, start: 460), digest, rows: rows))
        XCTAssertFalse(direct(notifier(47, start: 470), [digest.uppercased()], rows: rows))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "unknown")
        XCTAssertTrue(direct(notifier(48, start: 480), Array(repeating: digest, count: FloatCodexNotify.maxInputs), rows: rows))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "done")
    }

    /// The Codex-only escape from a `running` that never completes; nothing else is opened by force.
    func testForcedSendOnlyFromRunningCodex() {
        var events: [String] = []
        let state = FloatClientState { event, _, _ in events.append(event) }
        let rows = startedCodex(state)
        func refusal(force: Bool) -> String? {
            state.sendRefusal(paneID: pane, client: .codex, program: "codex", candidates: rows, force: force)
        }
        // unknown: force does not open it.
        XCTAssertEqual(refusal(force: true), FloatClientState.codexNotReady("unknown"))
        state.noteSent(paneID: pane, text: "nope", forced: true)
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "unknown")
        XCTAssertTrue(complete(state, from: notifier(40), inputs: [], rows: rows))
        state.noteSent(paneID: pane, text: "first")
        // The turn hits a usage limit / Esc: no completion. Plain send refused, forced send allowed.
        XCTAssertEqual(refusal(force: false), FloatClientState.codexNotReady("running"))
        XCTAssertNil(refusal(force: true))
        state.noteSent(paneID: pane, text: "second", forced: true)
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "running")
        // The forced text replaces the pending one.
        XCTAssertTrue(complete(state, from: notifier(41, start: 410), inputs: [FloatCodexNotify.digest("first")], rows: rows))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "running")
        XCTAssertTrue(complete(state, from: notifier(42, start: 420), inputs: [FloatCodexNotify.digest("second")], rows: rows))
        XCTAssertEqual(state.phase(paneID: pane, client: .codex, candidates: rows), "done")
        XCTAssertEqual(events, ["client_turn_done", "client_turn_unmatched", "client_turn_done"])
        // off, missing notifier and agy stay refused even with force.
        let exited = Array(rows.prefix(2))
        XCTAssertTrue(receive(state, ["event": "exited", "exit_code": 0, "signal": 0], rows: exited))
        XCTAssertEqual(state.sendRefusal(paneID: pane, client: .codex, program: "codex", candidates: exited, force: true),
                       FloatClientState.codexNotReady("off"))
        let silent = FloatClientState(emit: { _, _, _ in })
        let silentRows = startedCodex(silent, notify: false)
        XCTAssertEqual(silent.sendRefusal(paneID: pane, client: .codex, program: "codex", candidates: silentRows, force: true),
                       FloatClientState.notifyUnavailableRefusal)
        XCTAssertEqual(silent.sendRefusal(paneID: pane, client: .gemini, program: "agy", candidates: silentRows, force: true),
                       FloatClientState.agySendRefusal)
    }
}
