import Foundation
import AppKit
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
            presetVerified: { _ in true }, running: [], profileExists: { _ in profileReads += 1; return true })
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

#if DEBUG
/// Runtime fixtures use the real entry points and gates. The transport is intercepted, never a PTY.
/// Kept in this file so the existing XCTest target/source mirror includes these tests automatically.
final class FloatClientAutomationRuntimeTests: XCTestCase {
    private let id = "AAAA0000-0000-0000-0000-000000000010"
    private let session = "11111111-1111-1111-1111-111111111111"
    private let clients: [FloatClient?] = [.codex, nil, .claude]
    private var input: [String] = []
    private var events: [String] = []
    private var writes: [String] = []
    private var savedState: FloatPaneState?
    private var savedStatus: FloatClaudeStatus?
    private var capturedMonitor = false
    private var switches: [FloatSwitchResume] = []
    private var clouds: [FloatCloudLoginRelaunch] = []
    private var permissions: [FloatPermissionWatch] = []
    /// Codex send fixtures: the screen the fresh read returns (nil = the pane's fixture screen), and what a
    /// paste turns it into (nil = unchanged). By default the paste shows in the input line, as Codex draws it.
    private var codexScreen: String?
    private var afterPaste: ((String) -> String)? = { "› " + $0 + "\n\n  ? for shortcuts   100% context left\n" }

    override func tearDown() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { resetFixtures() }
        } else {
            DispatchQueue.main.sync { MainActor.assumeIsolated { self.resetFixtures() } }
        }
        super.tearDown()
    }

    @MainActor
    private func resetFixtures() {
        XCTAssertEqual(writes, [])
        switches.forEach { $0.automationStop() }
        clouds.forEach {
            $0.automationStop()
            $0.automationPendingChanged = nil
        }
        permissions.forEach { $0.automationTrusted = nil }
        FloatControllerTools.automationSurface = nil
        FloatControllerTools.automationPanes = nil
        FloatControllerTools.automationResumeFacts = nil
        FloatControllerTools.automationSubmit = nil
        FloatControllerTools.automationPaste = nil
        FloatControllerTools.automationEnter = nil
        FloatControllerTools.automationScreens = nil
        FloatControllerTools.automationCandidates = nil
        FloatClientState.shared.forget(paneID: id)
        FloatAccountSwitcher.automationInput = nil
        FloatAccountSwitcher.automationSwitchBegan = nil
        FloatEvents.automationRecord = nil
        FloatPaneRoots.automationRoot = nil
        FloatProfileStore.automationPrepare = nil
        FloatProfileStore.automationRefreshAccounts = nil
        FloatTrustCarryOver.automationWrite = nil
        FloatPaneRoleStore.automationRole = nil
        FloatPaneRoleStore.automationRenamed = nil
        FloatClaudeTokenPreference.automationPreferred = nil
        FloatClaudeLoginCache.automationLogin = nil
        if capturedMonitor {
            FloatUsageMonitor.shared.automationSet(paneID: id, state: savedState, status: savedStatus)
        }
    }

    @MainActor
    private func fixture(_ client: FloatClient?, screen: String = "", command: String? = nil) -> Ghostty.SurfaceView {
        // Lazy initialization of the live profile store otherwise refreshes/persists real account data.
        FloatProfileStore.automationRefreshAccounts = {}
        if !capturedMonitor {
            savedState = FloatUsageMonitor.shared.states[id]
            savedStatus = FloatUsageMonitor.shared.byPane[id]
            capturedMonitor = true
        }
        FloatUsageMonitor.shared.automationSet(paneID: id, state: nil, status: nil)
        XCTAssertEqual(writes, [], "A prior fixture must not attempt a profile/trust write")
        input = []
        events = []
        writes = []
        let pane = Ghostty.SurfaceView(automationFixture: UUID(uuidString: id)!,
            launch: FloatLaunch(presetName: "runtime-fixture",
                                command: command ?? (client == .codex ? "codex" : "claude --resume \(session)"),
                                profileID: FloatProfile.defaultID, client: client), screen: screen)
        XCTAssertNil(pane.surfaceModel)
        XCTAssertNil(pane.surface)
        FloatControllerTools.automationSurface = { [id] in $0 == id ? pane : nil }
        // Passing an existing tree bypasses BaseTerminalController's real SurfaceView initializer.
        // No window is shown, and no Ghostty surface/PTY/renderer/process is created.
        if let delegate = NSApp.delegate as? AppDelegate, delegate.ghostty.app != nil {
            let controller = TerminalController(delegate.ghostty, withSurfaceTree: .init(view: pane))
            FloatControllerTools.automationPanes = { [(pane: pane, window: controller)] }
        } else {
            XCTFail("These app-hosted fixtures require the Floaterm Test AppDelegate and loaded Ghostty app")
            FloatControllerTools.automationPanes = { [] }
        }
        FloatAccountSwitcher.automationInput = { [weak self] text, _ in self?.input.append(text) }
        FloatControllerTools.automationSubmit = { [weak self] text, _ in
            self?.input += [text, "enter"]
            return true
        }
        codexScreen = nil
        afterPaste = { "› " + $0 + "\n\n  ? for shortcuts   100% context left\n" }
        FloatControllerTools.automationScreens = { [weak self] pane in
            guard let screen = self?.codexScreen else { return pane.floatFreshScreens() }
            return (screen, screen)
        }
        FloatControllerTools.automationPaste = { [weak self] text, _ in
            guard let self else { return false }
            self.input.append(text)
            if let afterPaste = self.afterPaste { self.codexScreen = afterPaste(text) }
            return true
        }
        FloatControllerTools.automationEnter = { [weak self] _ in self?.input.append("enter") }
        FloatProfileStore.automationPrepare = { [weak self] _ in self?.writes.append("profile") }
        FloatTrustCarryOver.automationWrite = { [weak self] kind in
            self?.writes.append(kind)
            return .alreadyTrusted
        }
        FloatEvents.automationRecord = { [weak self] type, _ in self?.events.append(type) }
        FloatClaudeTokenPreference.automationPreferred = { _ in false }
        FloatClaudeLoginCache.automationLogin = { _ in false }
        return pane
    }

    @MainActor
    private func idle(at: Date = Date().addingTimeInterval(-10), sessionID: String? = nil) {
        let state = FloatPaneState(phase: .idle, at: at, event: "SessionStart", message: "")
        let status = FloatClaudeStatus(paneID: id, sessionID: sessionID, modelName: nil,
            contextUsedPercentage: nil, fiveHour: nil, sevenDay: nil, updatedAt: at)
        FloatUsageMonitor.shared.automationSet(paneID: id, state: state, status: status)
    }

    @MainActor
    private func noEffects(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(input, [], file: file, line: line)
        XCTAssertEqual(events, [], file: file, line: line)
        XCTAssertEqual(writes, [], file: file, line: line)
    }

    /// Drain the actual 0.6-second main-queue callbacks, including unexpected ones on refusals.
    @MainActor
    private func drainDelayedKeys() {
        let done = expectation(description: "delayed keys drained")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { done.fulfill() }
        wait(for: [done], timeout: 3)
    }

    @MainActor
    func testRuntimePaneResumeRefusesBeforeRootReadOrGuard() {
        for client in clients {
            _ = fixture(client)
            idle(sessionID: session)
            var rootReads = 0
            FloatPaneRoots.automationRoot = { [id] paneID in
                guard paneID == id else { return nil }
                rootReads += 1
                return FloatPaneRoot(pid: 42, startTime: 1)
            }
            // Refuse the background decision so the Claude pair releases its real resume guard.
            FloatControllerTools.automationResumeFacts = { _ in FloatPaneResume.Facts() }
            var outcomes: [FloatResumeOutcome] = []
            let done = expectation(description: "resume decision")
            FloatControllerTools.performResume(paneID: id) {
                outcomes.append($0)
                done.fulfill()
            }
            XCTAssertEqual(FloatControllerTools.isResumeInFlight(id), client != .codex)
            wait(for: [done], timeout: 3)
            XCTAssertEqual(outcomes, [.refused(client == .codex ? "readiness_unavailable" : "이 패널의 세션 ID를 아직 몰라서 안 보냈어")])
            XCTAssertEqual(rootReads, client == .codex ? 0 : 1)
            XCTAssertFalse(FloatControllerTools.isResumeInFlight(id))
            noEffects()
        }
    }

    @MainActor
    func testRuntimeTypeResumeRechecksBeforeFactsTrustOrTyping() {
        for client in clients {
            let pane = fixture(client)
            var factsReads = 0
            let sid = session
            FloatControllerTools.automationResumeFacts = { _ in
                factsReads += 1
                var facts = FloatPaneResume.Facts()
                facts.sessionRaw = sid
                facts.folder = NSHomeDirectory() + "/float-automation-fixture"
                facts.folderIsDirectory = true
                facts.folderUnderHome = true
                facts.exitEvidence = true
                facts.transcriptFound = true
                return facts
            }
            var outcomes: [FloatResumeOutcome] = []
            FloatControllerTools.automationTypeResume(paneID: id, pane: pane,
                root: FloatPaneRoot(pid: 42, startTime: 1), sessionID: session) { outcomes.append($0) }
            XCTAssertEqual(outcomes, [.refused(client == .codex ? "readiness_unavailable" : "패널을 준비하지 못했어")])
            XCTAssertEqual(factsReads, client == .codex ? 0 : 1)
            XCTAssertNil(pane.floatLaunch?.tokenCarried)
            noEffects()
        }
    }

    @MainActor
    func testRuntimeAutoResumeObservePreservesBookAndNeverCallsResumerForCodex() {
        for client in clients {
            _ = fixture(client)
            let watchdog = FloatAutoResume()
            watchdog.noteExit(paneID: id, unexpected: true)
            let before = watchdog.automationStates
            var resumes = 0
            watchdog.resumer = { _, _ in resumes += 1 }
            let start = Date()
            watchdog.observe(paneID: id, claudeAlive: false, now: start)
            watchdog.observe(paneID: id, claudeAlive: false, now: start.addingTimeInterval(61))
            if client == .codex {
                XCTAssertEqual(watchdog.automationStates, before)
                XCTAssertEqual(resumes, 0)
            } else {
                XCTAssertEqual(resumes, 1)
                XCTAssertEqual(watchdog.automationStates[id]?.pending, true)
            }
            noEffects()
        }
    }

    @MainActor
    func testRuntimeAccountSwitchRefusesBeforeGuardProfileOrLaunchMutation() {
        for client in clients {
            let pane = fixture(client)
            let launch = pane.floatLaunch
            let lastStart = FloatAccountSwitcher.lastSwitchStart(id)
            var failures: [String] = []
            var began = 0
            FloatAccountSwitcher.automationSwitchBegan = { _ in began += 1 }
            let result = FloatAccountSwitcher.switchPane(pane, to: .default, interactive: false,
                onSilentFailure: { failures.append($0) })
            XCTAssertEqual(result, .refused(client == .codex ? "readiness_unavailable" : "패널을 준비하지 못했어"))
            XCTAssertFalse(FloatAccountSwitcher.isSwitchInFlight(id))
            XCTAssertEqual(FloatAccountSwitcher.lastSwitchStart(id), lastStart)
            XCTAssertEqual(pane.floatLaunch, launch)
            XCTAssertEqual(failures, [])
            XCTAssertEqual(began, client == .codex ? 0 : 1)
            noEffects()
        }
    }

    @MainActor
    func testRuntimeCompactLiveGateRefusesBeforeShellProbe() {
        for client in clients {
            _ = fixture(client)
            var roots = 0
            FloatPaneRoots.automationRoot = { _ in roots += 1; return nil }
            let refusal = FloatAutoCompact.automationLiveGate(id)
            if client == .codex {
                XCTAssertEqual(refusal, "readiness_unavailable")
                XCTAssertEqual(roots, 0)
            } else {
                XCTAssertNotNil(refusal)
                XCTAssertNotEqual(refusal, "readiness_unavailable")
                XCTAssertEqual(roots, 1)
            }
            noEffects()
        }
    }

    @MainActor
    func testRuntimeRoleRenameRefusesBeforeRenameBookTypingOrEvent() {
        for client in clients {
            _ = fixture(client)
            let now = Date()
            idle(at: now.addingTimeInterval(-2))
            let start = Int64(now.addingTimeInterval(-5).timeIntervalSince1970 * 1_000_000)
            var renamed: [Int64] = []
            FloatPaneRoleStore.automationRole = { _ in "worker" }
            FloatPaneRoleStore.automationRenamed = { _, value in renamed.append(value) }
            FloatPaneRoleRenamer().automationApply([id: "worker"], starts: [id: start], now: now)
            XCTAssertEqual(renamed, client == .codex ? [] : [start])
            XCTAssertEqual(input, client == .codex ? [] : ["/rename worker", "enter"])
            XCTAssertEqual(events, client == .codex ? [] : ["pane_role_renamed"])
        }
    }

    private var promptScreen: String {
        """
        ╭──────────────────────────────────────────────╮
        │ Bash command
        │   npm test
        │ Do you want to proceed?
        │ ❯ 1. Yes
        │   2. No, and tell Claude what to do differently (esc)
        ╰──────────────────────────────────────────────╯
        """
    }

    @MainActor
    func testRuntimePermissionScreenReturnsUnavailableForCodex() {
        for client in clients {
            _ = fixture(client, screen: promptScreen)
            let watch = FloatPermissionWatch()
            permissions.append(watch)
            FloatUsageMonitor.shared.automationSet(paneID: id,
                state: FloatPaneState(phase: .question, at: Date(), event: "Notification", message: "permission"), status: nil)
            XCTAssertEqual(FloatPermissionWatch.current(paneID: id) == nil, client == .codex)
            watch.automationScan()
            XCTAssertEqual(watch.automationReported.count, client == .codex ? 0 : 1)
            XCTAssertEqual(events, client == .codex ? [] : ["permission_prompt"])
            XCTAssertEqual(input, [])
            XCTAssertEqual(writes, [])
        }
    }

    @MainActor
    func testRuntimeFolderTrustRefusesBeforeBookDigitEventAndDelayedEnter() {
        for client in clients {
            let folder = NSHomeDirectory() + "/float-automation-fixture"
            let pane = fixture(client, screen: "Do you trust the files in this folder?\n\(folder)\n1. Yes, proceed")
            pane.pwd = folder
            let watch = FloatPermissionWatch()
            permissions.append(watch)
            var trustReads = 0
            watch.automationTrusted = { _ in trustReads += 1; return true }
            watch.automationScanTrust(now: Date())
            drainDelayedKeys()
            XCTAssertEqual(trustReads, client == .codex ? 0 : 1)
            XCTAssertEqual(watch.automationTrustHandled, client == .codex ? [:] : [id: folder])
            XCTAssertEqual(input, client == .codex ? [] : ["digit:1", "enter"])
            XCTAssertEqual(events, client == .codex ? [] : ["trust_dialog_answered"])
        }
    }

    @MainActor
    func testRuntimeFolderTrustDelayedEnterRechecksLaunch() {
        let folder = NSHomeDirectory() + "/float-automation-fixture"
        let pane = fixture(.claude, screen: "Do you trust the files in this folder?\n\(folder)\n1. Yes, proceed")
        pane.pwd = folder
        let watch = FloatPermissionWatch()
        permissions.append(watch)
        watch.automationTrusted = { _ in true }
        watch.automationScanTrust(now: Date())
        XCTAssertEqual(input, ["digit:1"])
        pane.floatLaunch?.client = .codex
        let before = watch.automationTrustHandled
        let recorded = events
        drainDelayedKeys()
        XCTAssertEqual(input, ["digit:1"])
        XCTAssertEqual(watch.automationTrustHandled, before)
        XCTAssertEqual(events, recorded)
    }

    @MainActor
    func testRuntimePromptAnswerRefusesWithoutDigitEventOrDelayedEnter() throws {
        let prompt = try XCTUnwrap(FloatPermissionPrompt.parse(promptScreen, paneID: id))
        for client in clients {
            _ = fixture(client, screen: promptScreen)
            let before = Set(FloatPromptAnswer.pending.keys)
            let result = FloatPromptAnswer.answer(paneID: id, choice: 2, hash: prompt.hash, by: .owner)
            if client == .codex {
                guard case .failure(let error) = result else { return XCTFail("Expected refusal") }
                XCTAssertEqual(error.message, "readiness_unavailable")
            } else {
                XCTAssertTrue(try result.get().contains("2."))
            }
            drainDelayedKeys()
            XCTAssertEqual(Set(FloatPromptAnswer.pending.keys), before)
            XCTAssertEqual(input, client == .codex ? [] : ["digit:2", "enter"])
            XCTAssertEqual(events, client == .codex ? [] : ["permission_answered"])
        }
    }

    @MainActor
    func testRuntimePromptAnswerDelayedEnterRechecksLaunch() throws {
        let pane = fixture(.claude, screen: promptScreen)
        let prompt = try XCTUnwrap(FloatPermissionWatch.current(paneID: id))
        _ = try FloatPromptAnswer.answer(paneID: id, choice: 2, hash: prompt.hash, by: .owner).get()
        pane.floatLaunch?.client = .codex
        drainDelayedKeys()
        XCTAssertEqual(input, ["digit:2"])
        XCTAssertEqual(events, ["permission_answered"])
    }

    @MainActor
    func testRuntimeAskOwnerRefusesBeforePendingOrQuestion() throws {
        let prompt = try XCTUnwrap(FloatPermissionPrompt.parse(promptScreen, paneID: id))
        for client in clients {
            _ = fixture(client, screen: promptScreen)
            let before = Set(FloatPromptAnswer.pending.keys)
            let done = expectation(description: "owner request returned")
            var refusal: String?
            FloatPromptAnswer.askOwner(paneID: id, hash: prompt.hash, note: nil) { result in
                if case .failure(let error) = result { refusal = error.message }
                done.fulfill()
            }
            if client == .codex {
                XCTAssertEqual(Set(FloatPromptAnswer.pending.keys), before)
                XCTAssertEqual(refusal, "readiness_unavailable")
            } else {
                // The real unit-test owner transport has no window/bot; it still reserves a handle,
                // then asynchronously reports no channel and expires that handle. No owner is contacted.
                XCTAssertNotNil(FloatPromptAnswer.pending[id])
            }
            wait(for: [done], timeout: 3)
            drainDelayedKeys()
            XCTAssertNil(FloatPromptAnswer.pending[id])
            XCTAssertEqual(input, [])
            XCTAssertEqual(events, client == .codex ? [] : ["permission_owner_expired"])
        }
    }

    @MainActor
    func testRuntimeSwitchResumeSetLineArmAndTypeLineRefuseWithoutMutation() {
        for client in clients {
            let pane = fixture(client)
            let resume = FloatSwitchResume()
            switches.append(resume)
            resume.setLine("notice", for: id)
            resume.arm(paneID: id, reason: .manual)
            resume.typeLine("continue", paneID: id, pane: pane)
            XCTAssertEqual(resume.automationLines, client == .codex ? [:] : [id: "notice"])
            XCTAssertEqual(resume.automationWatches.count, client == .codex ? 0 : 1)
            XCTAssertEqual(resume.automationSubmits.count, client == .codex ? 0 : 1)
            XCTAssertEqual(input, client == .codex ? [] : ["continue"])
            XCTAssertEqual(events, [])
            resume.automationStop()
        }
    }

    @MainActor
    func testRuntimeSwitchResumeTickRechecksBeforeWatchConsumptionOrTyping() {
        for client in clients {
            let pane = fixture(.claude)
            let resume = FloatSwitchResume()
            switches.append(resume)
            let now = Date()
            resume.setLine("notice", for: id)
            resume.arm(paneID: id, reason: .manual, now: now.addingTimeInterval(-5))
            idle(at: now.addingTimeInterval(-2))
            pane.floatLaunch?.client = client
            let watch = resume.automationWatches
            resume.automationTick()
            if client == .codex {
                XCTAssertEqual(resume.automationWatches, watch)
                XCTAssertEqual(resume.automationLines, [id: "notice"])
                XCTAssertEqual(resume.automationSubmits, [:])
                noEffects()
            } else {
                XCTAssertEqual(resume.automationWatches, [:])
                XCTAssertEqual(resume.automationLines, [:])
                XCTAssertNotNil(resume.automationSubmits[id])
                XCTAssertEqual(input, ["notice"])
                XCTAssertEqual(events, ["switch_resume_sent"])
            }
            resume.automationStop()
        }
    }

    @MainActor
    func testRuntimeSwitchResumeTickRechecksBeforeDelayedAndRetriedEnter() {
        for client in clients {
            let pane = fixture(.claude)
            let resume = FloatSwitchResume()
            switches.append(resume)
            resume.typeLine("continue", paneID: id, pane: pane, now: Date().addingTimeInterval(-10))
            idle()
            input = []
            pane.floatLaunch?.client = client
            let before = resume.automationSubmits
            resume.automationTick()
            if client == .codex {
                XCTAssertEqual(resume.automationSubmits, before)
                noEffects()
            } else {
                XCTAssertEqual(input, ["enter"])
                XCTAssertEqual(resume.automationSubmits[id]?.presses, 1)
                // Advance the actual submit callback beyond the retry window without sleeping.
                let retryAt = Date().addingTimeInterval(5)
                resume.automationAdvanceSubmit(paneID: id, now: retryAt)
                XCTAssertEqual(input, ["enter", "enter"])
                XCTAssertEqual(resume.automationSubmits[id]?.presses, 2)
                pane.floatLaunch?.client = .codex
                let pressed = resume.automationSubmits
                resume.automationAdvanceSubmit(paneID: id, now: retryAt.addingTimeInterval(5))
                XCTAssertEqual(resume.automationSubmits, pressed)
                XCTAssertEqual(input, ["enter", "enter"])
            }
            resume.automationStop()
        }
    }

    @MainActor
    func testRuntimePreRestartNoticeRefusesBeforeFilesOrEvent() throws {
        for client in clients {
            _ = fixture(client)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            // Hook-only delivery still reserves a file; it must be gated even without typing.
            let delivered = FloatPreNotice.deliver(paneID: id, kind: .update, key: "fixture", text: "notice",
                usageDirectory: directory, typeIfIdle: false)
            XCTAssertEqual(delivered, client != .codex)
            if client == .codex {
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
                noEffects()
            } else {
                let base = directory.appendingPathComponent(id + ".notice")
                XCTAssertTrue(try String(contentsOf: base, encoding: .utf8).contains("notice"))
                XCTAssertEqual(try String(contentsOf: base.appendingPathExtension("keys"), encoding: .utf8), "fixture")
                XCTAssertEqual(events, ["pre_restart_notice"])
                XCTAssertEqual(input, [])
                // Only this test's unique temporary fixture directory is removed.
                try FileManager.default.removeItem(at: directory)
            }
        }
    }

    @MainActor
    func testRuntimeCloudLoginAndTokenReservationsRefuseWithoutPendingMutation() {
        for client in clients {
            for tokenMove in [false, true] {
                let pane = fixture(client)
                pane.floatLaunch?.tokenCarried = !tokenMove
                let cloud = FloatCloudLoginRelaunch()
                clouds.append(cloud)
                var changes: [Set<String>] = []
                cloud.automationPendingChanged = { changes.append($0) }
                if tokenMove {
                    cloud.startTokenMove(for: .default, except: "another-pane")
                } else {
                    cloud.start(for: .default)
                }
                if client == .codex {
                    XCTAssertEqual(changes, [])
                } else {
                    XCTAssertTrue(changes.contains([id]), "Claude must reserve before the missing session drops it")
                }
                XCTAssertEqual(cloud.automationPending, [])
                XCTAssertEqual(cloud.automationRefusals, [:])
                noEffects()
                cloud.automationStop()
            }
        }
    }

    @MainActor
    func testRuntimeCloudDecisionAndRetryRefuseBeforeRetryBookMutation() {
        for client in clients {
            let pane = fixture(client)
            pane.floatLaunch?.tokenCarried = true
            idle(sessionID: session)
            let state = FloatPaneState(phase: .running, at: Date(), event: "UserPromptSubmit", message: "")
            FloatUsageMonitor.shared.automationSet(paneID: id, state: state, status: FloatUsageMonitor.shared.byPane[id])
            var credentialReads = 0
            FloatClaudeLoginCache.automationLogin = { _ in credentialReads += 1; return true }
            let cloud = FloatCloudLoginRelaunch()
            clouds.append(cloud)
            XCTAssertEqual(cloud.automationDecision(paneID: id, profile: .default), client == .codex ? .drop : .wait)
            XCTAssertEqual(credentialReads, client == .codex ? 0 : 1)
            cloud.automationRefused(paneID: id, profile: .default)
            XCTAssertEqual(cloud.automationRefusals, client == .codex ? [:] : [id: 1])
            XCTAssertEqual(cloud.automationPending, client == .codex ? [] : [id])
            if client != .codex {
                pane.floatLaunch?.client = .codex
                cloud.automationRefused(paneID: id, profile: .default)
                XCTAssertEqual(cloud.automationRefusals, [id: 1])
                XCTAssertEqual(cloud.automationPending, [id])
            }
            noEffects()
        }
    }

    @MainActor
    func testRuntimeMobileAnswerPromptAndSwitchAccountRefuseBeforeEffects() throws {
        for client in clients {
            _ = fixture(client, screen: promptScreen)
            FloatUsageMonitor.shared.automationSet(paneID: id,
                state: FloatPaneState(phase: .question, at: Date(), event: "Notification", message: "permission"), status: nil)
            let hash = try XCTUnwrap(FloatPermissionPrompt.parse(promptScreen, paneID: id)).hash
            XCTAssertEqual(FloatMobileLiveCommands.answerPrompt(paneID: id, hash: hash, choice: 2),
                client == .codex ? .refused("readiness_unavailable") : .ok)
            var began = 0
            FloatAccountSwitcher.automationSwitchBegan = { _ in began += 1 }
            // cb94a60 (mobile security review) allows switch-account only on panes with a Claude
            // session. Without one, Claude panes refuse before the switcher; Codex still refuses first
            // on readiness.
            XCTAssertEqual(FloatMobileLiveCommands.switchAccount(paneID: id, profileID: FloatProfile.defaultID),
                .refused(client == .codex ? "readiness_unavailable" : "Claude 세션이 있는 패널만 계정을 바꿀 수 있어"))
            XCTAssertEqual(began, 0)
            // With a session (phase kept at question, not running) Claude panes reach the switcher,
            // which refuses at the missing surface model as before.
            FloatUsageMonitor.shared.automationSet(paneID: id,
                state: FloatPaneState(phase: .question, at: Date(), event: "Notification", message: "permission"),
                status: FloatClaudeStatus(paneID: id, sessionID: session, modelName: nil,
                    contextUsedPercentage: nil, fiveHour: nil, sevenDay: nil, updatedAt: Date()))
            XCTAssertEqual(FloatMobileLiveCommands.switchAccount(paneID: id, profileID: FloatProfile.defaultID),
                .refused(client == .codex ? "readiness_unavailable" : "패널을 준비하지 못했어"))
            XCTAssertEqual(began, client == .codex ? 0 : 1)
            drainDelayedKeys()
            XCTAssertFalse(FloatAccountSwitcher.isSwitchInFlight(id))
            XCTAssertEqual(input, client == .codex ? [] : ["digit:2", "enter"])
            XCTAssertEqual(events, client == .codex ? [] : ["permission_answered"])
            XCTAssertEqual(writes, [])
        }
    }

    @MainActor
    func testModelRequiredCompactTyperAndPureTextDecision() {
        for client in clients {
            _ = fixture(client)
            // The real typer stops at its model check before its client gate in this fixture.
            // Keep this explicitly separate from the liveGate runtime assertion above.
            XCTAssertFalse(FloatPaneTyper().submit("/compact", to: id))
            XCTAssertNil(FloatNudgeGate.validate("/compact"))
            XCTAssertNotNil(FloatNudgeGate.validate("/compact\n"))
            noEffects()
        }
    }

    /// The account-switch callbacks and compact typer require Ghostty.Surface. These pure decisions
    /// are executable, but do not claim runtime coverage of their client rechecks (see validation limits).
    func testModelRequiredSwitchExitAndCompletionDecisions() {
        XCTAssertEqual(FloatSwitchExitStart.decide(targetCount: 0, hookSaysRunning: false), .typeNow)
        XCTAssertEqual(FloatSwitchExitStart.decide(targetCount: 0, hookSaysRunning: true), .ctrlCFallback)
        XCTAssertEqual(FloatSwitchExitStart.decide(targetCount: 1, hookSaysRunning: false), .signalTargets)
        let root = FloatPaneRoot(pid: 42, startTime: 1)
        let shell = FloatShellSnapshot(execPath: "/bin/zsh", startTime: 1, processGroup: 42,
                                      foregroundGroup: 42, hasChildren: false)
        XCTAssertNil(FloatSwitchTypeGate.refusal(root: root, shell: shell))
        XCTAssertEqual(FloatSwitchTypeGate.refusal(root: root, shell: nil), "no_shell")
    }

    /// Controller pane_close on supervised Codex panes is no longer refused as readiness_unavailable.
    /// Without lifecycle evidence or a shell at its prompt the pane is refused but forceable.
    /// Custom panes keep the old unforceable readiness refusal. No close happens here.
    @MainActor
    func testRuntimeNonClaudePaneCloseIsForceableNotReadinessRefused() throws {
        for client in [FloatClient.codex, .custom] {
            _ = fixture(client)
            var rootReads = 0
            FloatPaneRoots.automationRoot = { _ in rootReads += 1; return nil }
            let output = try FloatPaneCloseTools.run(["paneID": id, "force": client == .custom],
                callerPaneID: "CCCC0000-0000-0000-0000-000000000099").get()
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.text.utf8)) as? [String: Any])
            XCTAssertEqual(reply["status"] as? String, "refused")
            if client == .codex {
                XCTAssertEqual(reply["forceable"] as? Bool, true)
                XCTAssertFalse((reply["reason"] as? String ?? "").contains("readiness_unavailable"))
                XCTAssertTrue((reply["reason"] as? String ?? "").contains("state: unknown"))
                XCTAssertGreaterThan(rootReads, 0)
                XCTAssertEqual(events, ["controller_pane_close"])
            } else {
                // Even force=true: old behavior, decided before any shell/process read.
                XCTAssertEqual(reply["forceable"] as? Bool, false)
                XCTAssertEqual(reply["reason"] as? String, "readiness_unavailable")
                XCTAssertEqual(rootReads, 0)
                XCTAssertEqual(events, [])
            }
            XCTAssertEqual(input, [])
            XCTAssertEqual(writes, [])
            // Gating for text input is unchanged by pane_close.
            XCTAssertEqual(FloatControllerTools.liveNudgeRefusal(paneID: id), "readiness_unavailable")
        }
    }

    /// pane_send_text: a supervised Codex pane takes text only in verified `done`, then becomes `running`.
    /// agy names its missing completion signal. Other automation keeps `readiness_unavailable`.
    @MainActor
    func testRuntimeSendTextCodexOnlyWhenDoneAndAgyNamesMissingSignal() throws {
        func reply(_ text: String, force: Bool? = nil) throws -> [String: Any] {
            var args: [String: Any] = ["paneID": id, "text": text]
            if let force { args["force"] = force }
            var result: Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError>?
            let answered = expectation(description: "pane_send_text answered")
            FloatControllerTools.sendText(args) {
                XCTAssertNil(result, "answered more than once")
                result = $0
                answered.fulfill()
            }
            wait(for: [answered], timeout: 5)
            let output = try XCTUnwrap(result).get()
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.text.utf8)) as? [String: Any])
        }
        let idleScreen = "› earlier\n\n• Done.\n\n› Ask a follow-up question\n\n  ? for shortcuts   100% context left\n"
        let approvalScreen = "› earlier\nWould you like to run the following command?\n\n  $ make\n\n"
            + "› 1. Yes, proceed (y)\n  2. No, and tell Codex what to do differently (esc)\n"
        _ = fixture(.gemini, command: "agy")
        XCTAssertEqual(try reply("hello")["reason"] as? String, FloatClientState.agySendRefusal)
        XCTAssertEqual(try reply("hello", force: true)["reason"] as? String, FloatClientState.agySendRefusal)
        XCTAssertEqual(input, [])
        XCTAssertEqual(events, ["nudge_refused", "nudge_refused"])

        // Claude and custom panes ignore force: same refusal as without it.
        for client: FloatClient? in [.claude, .custom] {
            _ = fixture(client)
            let plain = try reply("hello")["reason"] as? String
            XCTAssertNotNil(plain)
            XCTAssertEqual(try reply("hello", force: true)["reason"] as? String, plain)
            XCTAssertEqual(input, [])
        }

        _ = fixture(.codex)
        XCTAssertEqual(try reply("hello")["reason"] as? String, FloatClientState.codexNotReady("unknown"))
        XCTAssertEqual(try reply("hello", force: true)["reason"] as? String, FloatClientState.codexNotReady("unknown"))
        XCTAssertEqual(input, [])

        // Seed a verified Codex lifecycle: supervisor 20 → Codex 30 → notifier 40 in the pane's shell tree.
        let helper = "/fixture/Float.app/Contents/MacOS/floatterm-mcp"
        func row(_ pid: Int32, _ parent: Int32, _ path: String, _ argv: [String], _ start: Int64) -> FloatProcessCandidate {
            .init(pid: pid, parentPID: parent,
                  args: .init(execPath: path, argv: argv, environment: ["FLOATTERM_PANE_ID=" + id]), startTime: start)
        }
        let mcp = FloatClientAdapters.LaunchAdapter.mcpArguments(program: "codex", paneID: id, helper: helper)
        var rows = [row(10, 1, "/bin/zsh", ["zsh"], 100),
                    row(20, 10, helper, [helper, "--client-run", "/fixture/bin/codex"] + mcp, 200),
                    row(30, 20, "/fixture/bin/codex", ["codex"], 300),
                    row(40, 30, helper, [helper, FloatCodexNotify.flag, "[]", "{}"], 400)]
        FloatControllerTools.automationCandidates = { rows }
        let state = FloatClientState.shared
        func lifecycle(_ peer: Int32, _ args: [String: Any]) -> Bool {
            state.receive(paneID: id, client: .codex, command: "codex", peerPID: peer, args: args,
                          candidates: rows, helper: helper, clientDirectory: { _ in "/fixture/bin" })
        }
        XCTAssertTrue(lifecycle(20, ["event": "launch"]))
        let token = String(repeating: "c3", count: 32)
        XCTAssertTrue(lifecycle(20, ["event": "started", "pid": 30, "notify": true, "token": token]))
        // Without the launch token a direct child's report is refused.
        XCTAssertFalse(lifecycle(40, ["event": "turn_complete", "inputs": [String]()]))
        XCTAssertTrue(lifecycle(40, ["event": "turn_complete", "inputs": [String](), "token": token]))
        events = []
        // `done` alone is not enough (r3 MED-4): the fresh screen must show the idle input line too.
        XCTAssertEqual(try reply("next task")["reason"] as? String, FloatClientState.codexScreenUnreadableRefusal)
        XCTAssertEqual(input, [])
        events = []
        codexScreen = idleScreen
        XCTAssertEqual(try reply("next task")["status"] as? String, "sent")
        XCTAssertEqual(input, ["next task", "enter"])
        XCTAssertEqual(events, ["controller_nudge"])
        XCTAssertEqual(state.phase(paneID: id, client: .codex, candidates: rows), "running")
        input = []
        XCTAssertEqual(try reply("again")["reason"] as? String, FloatClientState.codexNotReady("running"))
        XCTAssertEqual(input, [])
        // Codex-only escape from a running turn that never completes, only while the screen (read fresh)
        // shows Codex at an empty input line. A screen that does not is refused (fail-closed).
        events = []
        codexScreen = nil
        XCTAssertEqual(try reply("again", force: true)["reason"] as? String, FloatClientState.codexScreenUnreadableRefusal)
        _ = fixture(.codex, screen: "• Working (40s • esc to interrupt)\n")
        XCTAssertEqual(try reply("again", force: true)["reason"] as? String, FloatClientState.codexNotAtInputRefusal)
        XCTAssertEqual(input, [])
        _ = fixture(.codex, screen: "› earlier\n\n• Stream error, retrying\n\n› Ask Codex to do anything\n\n  ? for shortcuts   100% context left\n")
        XCTAssertEqual(try reply("again", force: true)["status"] as? String, "sent")
        XCTAssertEqual(input, ["again", "enter"])
        XCTAssertEqual(events, ["controller_nudge"])
        // The event seam carries only the type; the recorded fields come from this function.
        XCTAssertEqual(FloatControllerTools.nudgeFields(length: 5, forced: true) as NSDictionary,
                       ["length": 5, "forced": true] as NSDictionary)
        XCTAssertEqual(FloatControllerTools.nudgeFields(length: 5, forced: false) as NSDictionary,
                       ["length": 5] as NSDictionary)
        XCTAssertEqual(state.phase(paneID: id, client: .codex, candidates: rows), "running")
        // A forced send is refused while Codex shows its own approval prompt: Enter would approve it.
        _ = fixture(.codex, screen: approvalScreen)
        XCTAssertEqual(try reply("approve this", force: true)["reason"] as? String,
                       FloatClientState.codexApprovalOnScreenRefusal)
        XCTAssertEqual(input, [])
        XCTAssertEqual(events, ["nudge_refused"])
        XCTAssertEqual(state.phase(paneID: id, client: .codex, candidates: rows), "running")

        // Forced sends are rate limited per pane: one forced send so far, two more fit, the next is refused
        // before the screen is read or anything is typed.
        _ = fixture(.codex)
        codexScreen = idleScreen
        XCTAssertEqual(try reply("retry one", force: true)["status"] as? String, "sent")
        codexScreen = idleScreen
        XCTAssertEqual(try reply("retry two", force: true)["status"] as? String, "sent")
        XCTAssertEqual(input, ["retry one", "enter", "retry two", "enter"])
        input = []
        events = []
        codexScreen = idleScreen
        let limited = try XCTUnwrap(try reply("retry three", force: true)["reason"] as? String)
        XCTAssertTrue(limited.hasPrefix("codex_force_rate_limited:"), limited)
        XCTAssertEqual(input, [])
        XCTAssertEqual(events, ["nudge_refused"])

        // Back to `done`: a verified completion carrying the last sent text.
        func complete(_ pid: Int32, _ text: String) {
            rows.append(row(pid, 30, helper, [helper, FloatCodexNotify.flag, "[]", "{}"], Int64(pid) * 10))
            XCTAssertTrue(lifecycle(pid, ["event": "turn_complete", "inputs": [FloatCodexNotify.digest(text)], "token": token]))
            XCTAssertEqual(state.phase(paneID: id, client: .codex, candidates: rows), "done")
        }
        complete(41, "retry two")

        // r3 MED-4: a plain send in `done` with Codex's approval prompt on screen is refused; nothing typed.
        events = []
        codexScreen = approvalScreen
        XCTAssertEqual(try reply("next")["reason"] as? String, FloatClientState.codexApprovalOnScreenRefusal)
        XCTAssertEqual(input, [])
        XCTAssertEqual(events, ["nudge_refused"])
        XCTAssertEqual(state.phase(paneID: id, client: .codex, candidates: rows), "done")
        // A question with a blank free-text answer line is not an idle input line either.
        codexScreen = "Question 1/1: What should the release be called?\n\n›\n\n  enter to submit answer\n"
        XCTAssertEqual(try reply("next")["reason"] as? String, FloatClientState.codexNotAtInputRefusal)
        XCTAssertEqual(input, [])

        // The paste never shows in the input line: no Enter, refusal, still `done`.
        events = []
        codexScreen = idleScreen
        afterPaste = nil
        XCTAssertEqual(try reply("lost paste")["reason"] as? String, FloatClientState.codexPasteNotConfirmedRefusal)
        XCTAssertEqual(input, ["lost paste"])
        XCTAssertEqual(events, ["nudge_refused"])
        XCTAssertEqual(state.phase(paneID: id, client: .codex, candidates: rows), "done")

        // An approval prompt appears after the paste: no Enter, refusal, still `done`.
        input = []
        events = []
        codexScreen = idleScreen
        afterPaste = { _ in approvalScreen }
        XCTAssertEqual(try reply("raced")["reason"] as? String, FloatClientState.codexApprovalAfterPasteRefusal)
        XCTAssertEqual(input, ["raced"])
        XCTAssertEqual(events, ["nudge_refused"])
        XCTAssertEqual(state.phase(paneID: id, client: .codex, candidates: rows), "done")

        // An idle input line in `done`, and the paste shows there: paste, then Enter, then `running`.
        input = []
        events = []
        codexScreen = idleScreen
        afterPaste = { "› earlier\n\n› " + $0 + "\n\n  ? for shortcuts   100% context left\n" }
        XCTAssertEqual(try reply("next task please")["status"] as? String, "sent")
        XCTAssertEqual(input, ["next task please", "enter"])
        XCTAssertEqual(events, ["controller_nudge"])
        XCTAssertEqual(state.phase(paneID: id, client: .codex, candidates: rows), "running")
        // Unrelated automation gates are not opened by `done`.
        XCTAssertEqual(FloatControllerTools.liveNudgeRefusal(paneID: id), "readiness_unavailable")
    }
}
#endif
