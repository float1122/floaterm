import Foundation
import XCTest
@testable import Ghostty

/// Source-boundary contracts supplement the executable schedule/restore fixtures below.
/// They do not substitute for live terminal integration tests.
final class FloatClientAutomationGateTests: XCTestCase {
    private let paneID = "AAAA0000-0000-0000-0000-000000000001"
    private let targetID = "BBBB0000-0000-0000-0000-000000000002"
    private let sessionID = "11111111-1111-1111-1111-111111111111"

    private func launch(_ client: FloatClient?) -> FloatLaunch {
        FloatLaunch(presetName: "fixture", command: "claude --resume \(sessionID)", client: client)
    }

    private func assertBoundary(_ file: String, entry: String, effect: String,
                                client: FloatClient?, fileID: StaticString = #filePath, line: UInt = #line) throws {
        let fixture = launch(client)
        XCTAssertEqual(FloatClientAdapters.readinessRefusal(for: fixture.client),
                       FloatClientAdapters.isNonClaude(client) ? "readiness_unavailable" : nil,
                       file: fileID, line: line)
        let url = try FloatTestSource.url("macos/Sources/Features/Float/" + file + ".swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: entry), file: fileID, line: line)
        let tail = source[start.upperBound...]
        let end = try XCTUnwrap(tail.range(of: effect), file: fileID, line: line)
        let beforeEffect = tail[..<end.lowerBound]
        XCTAssertTrue(beforeEffect.contains("FloatClientAdapters.readinessRefusal(for:"), file: fileID, line: line)
        XCTAssertTrue(beforeEffect.contains("return") || beforeEffect.contains("continue"), file: fileID, line: line)
    }

    private func schedule(client: FloatClient?, target: String? = nil) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("schedules.json")
        let store = FloatScheduleStore(fileURL: url)
        let fixture = launch(client)
        var args: [String: Any] = ["text": "fixture task", "inMinutes": 5]
        if let target { args["target"] = target }
        let result = FloatScheduleTools.execute(tool: "schedule_add", callerPaneID: paneID, args: args,
            isController: true, clientOf: { id in id == (target == nil ? self.paneID : self.targetID) ? fixture.client : .claude },
            paneIDs: { [self.paneID, self.targetID] }, store: store,
            roleOf: { $0 == self.targetID ? "worker" : nil }, paneExists: { _ in true },
            now: Date(timeIntervalSince1970: 1_800_000_000))
        if FloatClientAdapters.isNonClaude(client) {
            guard case .failure(let error) = result else { return XCTFail("Expected refusal") }
            XCTAssertEqual(error.message, "readiness_unavailable")
            XCTAssertTrue(store.entries.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        } else {
            XCTAssertTrue(try result.get().contains("added"))
            XCTAssertEqual(store.entries.count, 1)
            XCTAssertEqual(store.entries.first?.text, "fixture task")
            // Temporary fixture cleanup only; no repository or user records are removed.
            try FileManager.default.removeItem(at: directory)
        }
    }

    func testCodexScheduleOwnPaneRefusesWithoutReservation() throws { try schedule(client: .codex) }
    func testClaudeScheduleOwnPaneIsUnchanged() throws {
        try schedule(client: nil)
        try schedule(client: .claude)
    }
    func testCodexScheduleExplicitPaneRefusesWithoutReservation() throws { try schedule(client: .codex, target: targetID) }
    func testClaudeScheduleExplicitPaneIsUnchanged() throws { try schedule(client: .claude, target: targetID) }
    func testCodexScheduleRoleRefusesWithoutReservation() throws { try schedule(client: .codex, target: "worker") }
    func testClaudeScheduleRoleIsUnchanged() throws { try schedule(client: .claude, target: "worker") }

    private func restore(client: FloatClient?, preset: Bool) {
        let fixture = launch(client)
        let leaf = FloatLayoutSnapshot.Leaf(paneID: paneID, cwd: "/tmp/fixture", launch: fixture, sessionID: sessionID)
        let saved = FloatPreset(name: "fixture", command: fixture.command, folder: "/tmp/fixture", client: client)
        var profileReads = 0
        let result = FloatSessionRestorePlanner.plan(layouts: preset ? [] : [leaf], presets: preset ? [saved] : [],
            running: [], profileExists: { _ in profileReads += 1; return true })
        if FloatClientAdapters.isNonClaude(client) {
            XCTAssertEqual(result, [.refused(sessionID: sessionID, reason: "readiness_unavailable")])
            XCTAssertEqual(profileReads, 0)
        } else {
            guard case .open(let candidate) = result.first else { return XCTFail("Expected original open plan") }
            XCTAssertEqual(candidate.sessionID, sessionID)
            XCTAssertEqual(candidate.launch.command, fixture.command)
            XCTAssertEqual(candidate.folder, "/tmp/fixture")
            XCTAssertEqual(profileReads, 1)
        }
    }

    func testCodexRestoreLayoutRefusesBeforeProfileOrOpen() { restore(client: .codex, preset: false) }
    func testClaudeRestoreLayoutIsUnchanged() {
        restore(client: nil, preset: false)
        restore(client: .claude, preset: false)
    }
    func testCodexRestorePresetRefusesBeforeProfileOrOpen() { restore(client: .codex, preset: true) }
    func testClaudeRestorePresetIsUnchanged() {
        restore(client: nil, preset: true)
        restore(client: .claude, preset: true)
    }

    func testCodexResumeBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatController", entry: "static func performResume(",
                effect: "guard let root =", client: client)
        }
    }

    func testClaudeResumeBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatController", entry: "static func performResume(",
                effect: "guard let root =", client: client)
        }
    }

    func testCodexResumeRecheckBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatController", entry: "private static func typeResume(",
                effect: "let fresh =", client: client)
        }
    }

    func testClaudeResumeRecheckBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatController", entry: "private static func typeResume(",
                effect: "let fresh =", client: client)
        }
    }

    func testCodexAutoResumeBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatAutoResume", entry: "func observe(paneID:",
                effect: "let cause =", client: client)
        }
    }

    func testClaudeAutoResumeBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatAutoResume", entry: "func observe(paneID:",
                effect: "let cause =", client: client)
        }
    }

    func testCodexAccountSwitchBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatAccountSwitcher", entry: "static func switchPane(",
                effect: "let monitor =", client: client)
        }
    }

    func testClaudeAccountSwitchBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatAccountSwitcher", entry: "static func switchPane(",
                effect: "let monitor =", client: client)
        }
    }

    func testCodexAccountSwitchCompletionBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatAccountSwitcher", entry: "let complete: (Bool) -> Void =",
                effect: "let trust =", client: client)
        }
    }

    func testClaudeAccountSwitchCompletionBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatAccountSwitcher", entry: "let complete: (Bool) -> Void =",
                effect: "let trust =", client: client)
        }
    }

    func testCodexAccountSwitchExitBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatAccountSwitcher", entry: "let targets = FloatClaudeProcesses.targets(paneID:",
                effect: "switch FloatSwitchExitStart.decide", client: client)
        }
    }

    func testClaudeAccountSwitchExitBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatAccountSwitcher", entry: "let targets = FloatClaudeProcesses.targets(paneID:",
                effect: "switch FloatSwitchExitStart.decide", client: client)
        }
    }

    func testCodexAccountSwitchRetryBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatAccountSwitcher", entry: "private static func confirmLaunch(",
                effect: "FloatEvents.record(", client: client)
        }
    }

    func testClaudeAccountSwitchRetryBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatAccountSwitcher", entry: "private static func confirmLaunch(",
                effect: "FloatEvents.record(", client: client)
        }
    }

    func testCodexAccountSwitchDelayedInterruptBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatAccountSwitcher", entry: "private static func sendAutomatedCtrlC(",
                effect: "press(model, key: .c", client: client)
        }
    }

    func testClaudeAccountSwitchDelayedInterruptBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatAccountSwitcher", entry: "private static func sendAutomatedCtrlC(",
                effect: "press(model, key: .c", client: client)
        }
    }

    func testCodexCompactBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatAutoCompact", entry: "private static func liveGateRefusal(",
                effect: "let monitor =", client: client)
        }
    }

    func testClaudeCompactBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatAutoCompact", entry: "private static func liveGateRefusal(",
                effect: "let monitor =", client: client)
        }
    }

    func testCodexCompactTypingBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatAutoCompact", entry: "func submit(_ text: String, to paneID: String) -> Bool {",
                effect: "FloatAccountSwitcher.sendLine", client: client)
        }
    }

    func testClaudeCompactTypingBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatAutoCompact", entry: "func submit(_ text: String, to paneID: String) -> Bool {",
                effect: "FloatAccountSwitcher.sendLine", client: client)
        }
    }

    func testCodexRenameBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatPaneRoles", entry: "private func apply(_ roles:",
                effect: "let started =", client: client)
        }
    }

    func testClaudeRenameBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatPaneRoles", entry: "private func apply(_ roles:",
                effect: "let started =", client: client)
        }
    }

    func testCodexPermissionAdapterBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatPermissionPrompt", entry: "private static func screen(paneID:",
                effect: "return surface.floatVisibleText", client: client)
        }
    }

    func testClaudePermissionAdapterBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatPermissionPrompt", entry: "private static func screen(paneID:",
                effect: "return surface.floatVisibleText", client: client)
        }
    }

    func testCodexPromptAnswerBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatPromptAnswer", entry: "static func answer(paneID:",
                effect: "let current =", client: client)
        }
    }

    func testClaudePromptAnswerBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatPromptAnswer", entry: "static func answer(paneID:",
                effect: "let current =", client: client)
        }
    }

    func testCodexPromptDelayedEnterBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatPromptAnswer", entry: "FloatAccountSwitcher.pressDigit(choice, to: pane)",
                effect: "if FloatPermissionWatch.current", client: client)
        }
    }

    func testClaudePromptDelayedEnterBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatPromptAnswer", entry: "FloatAccountSwitcher.pressDigit(choice, to: pane)",
                effect: "if FloatPermissionWatch.current", client: client)
        }
    }

    func testCodexPromptAskOwnerBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatPromptAnswer", entry: "static func askOwner(paneID:",
                effect: "guard let prompt =", client: client)
        }
    }

    func testClaudePromptAskOwnerBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatPromptAnswer", entry: "static func askOwner(paneID:",
                effect: "guard let prompt =", client: client)
        }
    }

    func testCodexFolderTrustBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatPermissionPrompt", entry: "private func scanTrustDialogs(",
                effect: "if let phase =", client: client)
        }
    }

    func testClaudeFolderTrustBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatPermissionPrompt", entry: "private func scanTrustDialogs(",
                effect: "if let phase =", client: client)
        }
    }

    func testCodexFolderTrustDelayedEnterBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatPermissionPrompt", entry: "FloatAccountSwitcher.pressDigit(dialog.yesOption, to: pane)",
                effect: "if FloatTrustDialog.parse", client: client)
        }
    }

    func testClaudeFolderTrustDelayedEnterBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatPermissionPrompt", entry: "FloatAccountSwitcher.pressDigit(dialog.yesOption, to: pane)",
                effect: "if FloatTrustDialog.parse", client: client)
        }
    }

    func testCodexSwitchResumeTypingBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatSwitchResume", entry: "func typeLine(",
                effect: "FloatAccountSwitcher.typeText", client: client)
        }
    }

    func testClaudeSwitchResumeTypingBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatSwitchResume", entry: "func typeLine(",
                effect: "FloatAccountSwitcher.typeText", client: client)
        }
    }

    func testCodexSwitchResumeReservationBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatSwitchResume", entry: "func setLine(",
                effect: "lines[paneID] =", client: client)
        }
    }

    func testClaudeSwitchResumeReservationBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatSwitchResume", entry: "func setLine(",
                effect: "lines[paneID] =", client: client)
        }
    }

    func testCodexCloudLoginReservationBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatCloudLoginRelaunch", entry: "let launch = entry.pane.floatLaunch",
                effect: "guard FloatCloudLoginRelaunchRules.selectsForLogin", client: client)
        }
    }

    func testClaudeCloudLoginReservationBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatCloudLoginRelaunch", entry: "let launch = entry.pane.floatLaunch",
                effect: "guard FloatCloudLoginRelaunchRules.selectsForLogin", client: client)
        }
    }

    func testCodexCloudTokenReservationBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatCloudLoginRelaunch", entry: "func startTokenMove(",
                effect: "let paneID =", client: client)
        }
    }

    func testClaudeCloudTokenReservationBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatCloudLoginRelaunch", entry: "func startTokenMove(",
                effect: "let paneID =", client: client)
        }
    }

    func testCodexCloudRelaunchDecisionBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatCloudLoginRelaunch", entry: "private func decision(",
                effect: "let monitor =", client: client)
        }
    }

    func testClaudeCloudRelaunchDecisionBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatCloudLoginRelaunch", entry: "private func decision(",
                effect: "let monitor =", client: client)
        }
    }

    func testCodexCloudRelaunchRetryBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatCloudLoginRelaunch", entry: "private func refused(",
                effect: "let attempts =", client: client)
        }
    }

    func testClaudeCloudRelaunchRetryBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatCloudLoginRelaunch", entry: "private func refused(",
                effect: "let attempts =", client: client)
        }
    }

    func testCodexSwitchResumeArmBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatSwitchResume", entry: "func arm(paneID:",
                effect: "watches[paneID] =", client: client)
        }
    }

    func testClaudeSwitchResumeArmBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatSwitchResume", entry: "func arm(paneID:",
                effect: "watches[paneID] =", client: client)
        }
    }

    func testCodexSwitchResumeDelayedEnterBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatSwitchResume", entry: "private func advanceSubmit(",
                effect: "let state =", client: client)
        }
    }

    func testClaudeSwitchResumeDelayedEnterBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatSwitchResume", entry: "private func advanceSubmit(",
                effect: "let state =", client: client)
        }
    }

    func testCodexSwitchResumeNoticeBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatSwitchResume", entry: "private func advance(_ paneID:",
                effect: "let action =", client: client)
        }
    }

    func testClaudeSwitchResumeNoticeBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatSwitchResume", entry: "private func advance(_ paneID:",
                effect: "let action =", client: client)
        }
    }

    func testCodexRestartNoticeBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatPreNotice", entry: "static func deliver(paneID:",
                effect: "let base =", client: client)
        }
    }

    func testClaudeRestartNoticeBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatPreNotice", entry: "static func deliver(paneID:",
                effect: "let base =", client: client)
        }
    }

    func testCodexMobilePromptBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatMobileCommands", entry: "static func answerPrompt(paneID:",
                effect: "guard !FloatController.isController", client: client)
        }
    }

    func testClaudeMobilePromptBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatMobileCommands", entry: "static func answerPrompt(paneID:",
                effect: "guard !FloatController.isController", client: client)
        }
    }

    func testCodexMobileAccountSwitchBoundary() throws {
        for client in [FloatClient.codex] {
            try assertBoundary("FloatMobileCommands", entry: "static func switchAccount(paneID:",
                effect: "guard let profile =", client: client)
        }
    }

    func testClaudeMobileAccountSwitchBoundary() throws {
        for client in [FloatClient?.none, .claude] {
            try assertBoundary("FloatMobileCommands", entry: "static func switchAccount(paneID:",
                effect: "guard let profile =", client: client)
        }
    }
}
