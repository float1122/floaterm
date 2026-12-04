import XCTest
@testable import Ghostty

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
        // Process tracking never opens the send gate; turn completion is not accepted yet.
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
}
