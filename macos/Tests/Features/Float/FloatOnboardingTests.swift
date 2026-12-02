import AppKit
import Foundation
import Testing
@testable import Ghostty

/// First-run onboarding ("Claude Code 연결"): detection, the one-button connect chain, disconnect,
/// and the failure messages. Every path is a scratch folder; MCP, memory start and the controller
/// pane are fakes, so nothing here touches ~/.claude, the Keychain or the real `claude` CLI.
@Suite struct FloatOnboardingTests {
    /// Scratch home with the injected locations the connector uses.
    final class Sandbox {
        let root: URL
        let home: URL
        let support: URL
        let settings: URL
        var mcpRegistered = false
        var mcpCalls = 0
        /// When set, register/unregister wait until `finishMCP` is called (like the real background shell).
        var asyncMCP = false
        var mcpResult: FloatOnboardingOutcome = .done
        var pendingMCP: [() -> Void] = []
        var memoryRunning = false
        var controllerLaunches: [FloatPreset] = []
        var controllerSet = false
        var presets: FloatPresetStore
        var todos: FloatTodoStore

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("floatterm-onboarding-\(UUID().uuidString)", isDirectory: true)
            home = root.appendingPathComponent("home", isDirectory: true)
            support = home.appendingPathComponent("Library/Application Support/FloatTerm", isDirectory: true)
            settings = home.appendingPathComponent(".claude/settings.json")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            presets = FloatPresetStore(fileURL: support.appendingPathComponent("presets.json"))
            todos = FloatTodoStore(file: support.appendingPathComponent("todos.json"))
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        var location: FloatClaudeBridge.Location {
            FloatClaudeBridge.Location(settingsURL: settings, supportDirectory: support)
        }

        var environment: FloatOnboardingEnvironment {
            FloatOnboardingEnvironment(
                bridge: location,
                presets: presets,
                todos: todos,
                home: home.path,
                registerMCP: { [unowned self] done in
                    mcpCalls += 1
                    let finish = { [unowned self] in
                        if case .failed = mcpResult {} else { mcpRegistered = true }
                        done(mcpResult)
                    }
                    if asyncMCP { pendingMCP.append(finish) } else { finish() }
                },
                unregisterMCP: { [unowned self] done in
                    mcpCalls += 1
                    let finish = { [unowned self] in
                        if case .failed = mcpResult {} else { mcpRegistered = false }
                        done(mcpResult)
                    }
                    if asyncMCP { pendingMCP.append(finish) } else { finish() }
                },
                startMemory: { [unowned self] in memoryRunning = true },
                stopMemory: { [unowned self] in memoryRunning = false },
                hasController: { [unowned self] in controllerSet },
                launchController: { [unowned self] preset in
                    controllerLaunches.append(preset)
                    controllerSet = true
                    return true
                })
        }

        /// Runs connect; the fakes finish synchronously, so the report is ready on return.
        func connect() throws -> FloatOnboardingReport {
            var result: FloatOnboardingReport?
            FloatOnboardingConnector(environment).connect { result = $0 }
            return try #require(result)
        }

        func disconnect() throws -> FloatOnboardingReport {
            var result: FloatOnboardingReport?
            FloatOnboardingConnector(environment).disconnect { result = $0 }
            return try #require(result)
        }

        func write(_ text: String, to url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func bytes(_ url: URL) -> Data? { try? Data(contentsOf: url) }

        func settingsObject() throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        }

        func hookCommands() throws -> [String] {
            let hooks = try settingsObject()["hooks"] as? [String: Any] ?? [:]
            return hooks.values.flatMap { value -> [String] in
                (value as? [[String: Any]] ?? []).flatMap { group in
                    (group["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
                }
            }
        }
    }

    // MARK: Detection

    @Test func detectsClaudeInTheResolvedFolderWhereverItIs() throws {
        let box = try Sandbox()
        // An npm-global / nvm / volta style folder, outside FloatShell's fixed candidates.
        let bin = box.home.appendingPathComponent(".npm-global/bin/claude")
        try box.write("#!/bin/sh\n", to: bin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        let dir = bin.deletingLastPathComponent().path
        #expect(FloatOnboarding.detectClaude(directory: dir) == .found(directory: dir))
    }

    @Test func noResolvedFolderIsMissing() {
        #expect(FloatOnboarding.detectClaude(directory: nil) == .missing)
    }

    @Test func aClaudeFileWithoutExecutePermissionIsMissing() throws {
        let box = try Sandbox()
        let bin = box.home.appendingPathComponent(".local/bin/claude")
        try box.write("#!/bin/sh\n", to: bin)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: bin.path)
        #expect(FloatOnboarding.detectClaude(directory: bin.deletingLastPathComponent().path) == .missing)
    }

    @Test func statusFollowsClaudeThenLoginThenConnection() {
        let found = FloatOnboarding.Claude.found(directory: "/x")
        #expect(FloatOnboarding.status(claude: .missing, loggedIn: true, connected: false) == .needsClaude)
        #expect(FloatOnboarding.status(claude: found, loggedIn: false, connected: false) == .needsLogin)
        #expect(FloatOnboarding.status(claude: found, loggedIn: true, connected: false) == .ready)
        #expect(FloatOnboarding.status(claude: found, loggedIn: true, connected: true) == .connected)
    }

    @Test func anUnknownLoginIsNeverReady() {
        let found = FloatOnboarding.Claude.found(directory: "/x")
        #expect(FloatOnboarding.status(claude: found, loggedIn: nil, connected: false) == .loginUnknown)
        #expect(FloatOnboarding.Status.loginUnknown.failure == .loginUnknown)
    }

    @Test func aSlowLoginCheckIsUnknownNotPresent() {
        let release = DispatchSemaphore(value: 0)
        let slow = FloatOnboarding.loginState(timeout: 0.1) { _ in release.wait(); return true }
        release.signal()
        #expect(slow == nil)
        // Wide budget: these check the answer is passed through, not the speed of a loaded test host.
        #expect(FloatOnboarding.loginState(timeout: 30) { _ in true } == true)
        #expect(FloatOnboarding.loginState(timeout: 30) { _ in false } == false)
    }

    @Test func controllerCountsOnlyWhenItsPaneIsStillOpen() {
        #expect(!FloatOnboarding.controllerIsLive(paneID: nil) { _ in true })
        #expect(!FloatOnboarding.controllerIsLive(paneID: "old-pane") { _ in false })
        #expect(FloatOnboarding.controllerIsLive(paneID: "pane-a") { $0 == "pane-a" })
    }

    // MARK: Connect

    @Test func connectChainsEveryStepOnAFreshHome() throws {
        let box = try Sandbox()
        let report = try box.connect()
        #expect(report.failure == nil)
        let commands = try box.hookCommands()
        #expect(commands.contains { $0.contains("claude-hook.sh") })
        #expect(commands.contains { $0.contains("claude-mem-hook.sh") })
        #expect((try box.settingsObject()["statusLine"] as? [String: Any])?["command"] as? String != nil)
        #expect(box.mcpRegistered)
        #expect(box.memoryRunning)
        #expect(box.presets.presets.map(\.name) == ["control-room"])
        #expect(box.controllerLaunches.map(\.name) == ["control-room"])
        #expect(box.todos.todos.map(\.title) == [FloatOnboarding.welcomeTodoTitle])
        #expect(report.outcomes[.bridge] == .done)
        #expect(report.outcomes[.preset] == .done)
    }

    @Test func defaultPresetIsControlRoomRunningClaudeInAPrivateFolder() throws {
        let box = try Sandbox()
        _ = try box.connect()
        let preset = try #require(box.presets.presets.first)
        #expect(preset.name == "control-room")
        #expect(preset.command == "claude")
        #expect(preset.folder == "~/control-room")
        #expect(preset.profileID == nil)
        let folder = box.home.appendingPathComponent("control-room")
        let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
    }

    @Test func connectingTwiceLeavesEveryFileByteForByteTheSame() throws {
        let box = try Sandbox()
        try box.write(#"{"model":"acct-a","hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo done"}]}]}}"#, to: box.settings)
        _ = try box.connect()
        let files = [box.settings, box.presets.fileURL, box.support.appendingPathComponent("todos.json")]
        let first = files.map(box.bytes)
        let second = try box.connect()
        #expect(files.map(box.bytes) == first)
        #expect(second.outcomes[.bridge] == .alreadyDone)
        #expect(second.outcomes[.memory] == .alreadyDone)
        #expect(second.outcomes[.preset] == .alreadyDone)
        #expect(second.outcomes[.controller] == .skipped)
        #expect(second.outcomes[.welcomeTodo] == .alreadyDone)
        #expect(box.controllerLaunches.count == 1)
        #expect(box.todos.todos.count == 1)
    }

    @Test func controllerOpensOnlyAfterTheBrowserToolIsRegistered() throws {
        let box = try Sandbox()
        box.asyncMCP = true
        var report: FloatOnboardingReport?
        FloatOnboardingConnector(box.environment).connect { report = $0 }
        // MCP still running: no claude pane yet, or its first session would miss floatterm-browser.
        #expect(box.mcpCalls == 1)
        #expect(box.controllerLaunches.isEmpty)
        #expect(report == nil)
        box.pendingMCP.forEach { $0() }
        #expect(box.controllerLaunches.map(\.name) == ["control-room"])
        #expect(report?.failure == nil)
    }

    @Test func existingControlRoomPresetIsNotLaunchedOnItsOwn() throws {
        let box = try Sandbox()
        let mine = FloatPresetStore(fileURL: box.presets.fileURL)
        mine.add(FloatOnboarding.defaultPreset())
        box.presets = FloatPresetStore(fileURL: mine.fileURL)
        let report = try box.connect()
        #expect(box.controllerLaunches.isEmpty)
        #expect(report.outcomes[.controller] == .skipped)
    }

    @Test func aPresetThatCannotBeSavedIsReportedNotHidden() throws {
        let box = try Sandbox()
        // The presets folder path is a plain file, so the save fails.
        let blocker = box.root.appendingPathComponent("blocker")
        try box.write("x", to: blocker)
        box.presets = FloatPresetStore(fileURL: blocker.appendingPathComponent("presets.json"))
        let report = try box.connect()
        guard case .failed = report.outcomes[.preset] else {
            Issue.record("preset step should fail: \(String(describing: report.outcomes[.preset]))")
            return
        }
        #expect(report.failure == .incomplete)
        #expect(report.detail?.contains("프리셋") == true)
        #expect(box.controllerLaunches.isEmpty)
    }

    @Test func presetStoreReportsAFailedSave() throws {
        let box = try Sandbox()
        let blocker = box.root.appendingPathComponent("blocker")
        try box.write("x", to: blocker)
        let store = FloatPresetStore(fileURL: blocker.appendingPathComponent("presets.json"))
        #expect(!store.add(FloatOnboarding.defaultPreset()))
        #expect(box.presets.add(FloatOnboarding.defaultPreset()))
    }

    @Test func aFailedMCPRegistrationIsOneLineWithRetry() throws {
        let box = try Sandbox()
        box.mcpResult = .failed("default: 등록 실패 (코드 1)")
        let report = try box.connect()
        #expect(report.failure == .incomplete)
        #expect(FloatOnboardingFailure.incomplete.action == .retry)
        #expect(report.detail?.contains("등록 실패") == true)
    }

    @Test func aHookWriteFailureLeavesSettingsAsTheyWere() throws {
        let box = try Sandbox()
        try box.write(#"{"model":"acct-a"}"#, to: box.settings)
        // The memory hook script path is a folder, so the install throws before settings.json is written.
        try FileManager.default.createDirectory(at: box.support.appendingPathComponent("claude-mem-hook.sh"),
                                                withIntermediateDirectories: true)
        let before = box.bytes(box.settings)
        let report = try box.connect()
        #expect(report.failure == .settingsWriteFailed)
        #expect(box.bytes(box.settings) == before)
        #expect(box.mcpCalls == 0)
        #expect(!box.memoryRunning)
    }

    @Test func existingPresetsFileIsNeverTouched() throws {
        let box = try Sandbox()
        let mine = FloatPresetStore(fileURL: box.presets.fileURL)
        mine.add(FloatPreset(name: "acct-a work", command: "claude", folder: "~/work-a"))
        let before = box.bytes(mine.fileURL)
        box.presets = FloatPresetStore(fileURL: mine.fileURL)
        let report = try box.connect()
        #expect(box.bytes(mine.fileURL) == before)
        #expect(report.outcomes[.preset] == .alreadyDone)
        #expect(!FileManager.default.fileExists(atPath: box.home.appendingPathComponent("control-room").path))
        // No control-room preset to open, so no pane is made controller on its own.
        #expect(box.controllerLaunches.isEmpty)
        #expect(report.outcomes[.controller] == .skipped)
    }

    @Test func brokenSettingsFileStopsEverythingAndStaysAsItWas() throws {
        let box = try Sandbox()
        try box.write("{ not json", to: box.settings)
        let before = box.bytes(box.settings)
        let report = try box.connect()
        #expect(report.failure == .settingsUnreadable)
        #expect(box.bytes(box.settings) == before)
        #expect(box.mcpCalls == 0)
        #expect(!box.memoryRunning)
        #expect(!FileManager.default.fileExists(atPath: box.presets.fileURL.path))
        #expect(box.controllerLaunches.isEmpty)
        #expect(report.detail?.contains(box.settings.path) == true)
    }

    @Test func connectDoesNotStartTheTagModelDownload() throws {
        let box = try Sandbox()
        _ = try box.connect()
        #expect(!FileManager.default.fileExists(atPath: box.support.appendingPathComponent("mem/models").path))
        #expect(FloatOnboarding.taggerConsentForConnect(current: nil) == "no")
        #expect(FloatOnboarding.taggerConsentForConnect(current: "yes") == "yes")
    }

    // MARK: Disconnect

    @Test func disconnectRemovesHooksAndMCPButKeepsUserData() throws {
        let box = try Sandbox()
        let original = #"{"hooks":{"Stop":[{"hooks":[{"command":"echo done","type":"command"}]}]},"model":"acct-a"}"#
        try box.write(original, to: box.settings)
        _ = try box.connect()
        let db = box.support.appendingPathComponent("mem/mem.db")
        try box.write("db", to: db)

        let report = try box.disconnect()
        #expect(report.failure == nil)
        let commands = try box.hookCommands()
        #expect(!commands.contains { $0.contains("claude-hook.sh") || $0.contains("claude-mem-hook.sh") })
        #expect(commands == ["echo done"])
        #expect(try box.settingsObject()["statusLine"] == nil)
        #expect(try box.settingsObject()["model"] as? String == "acct-a")
        #expect(!box.mcpRegistered)
        #expect(!box.memoryRunning)
        // Kept, and listed for the person to delete by hand if they want.
        #expect(FileManager.default.fileExists(atPath: box.presets.fileURL.path))
        #expect(FileManager.default.fileExists(atPath: box.home.appendingPathComponent("control-room").path))
        #expect(FileManager.default.fileExists(atPath: db.path))
        #expect(report.kept.contains(box.presets.fileURL.path))
        #expect(report.kept.contains(box.home.appendingPathComponent("control-room").path))
        #expect(report.kept.contains(box.support.appendingPathComponent("mem").path))
    }

    @Test func disconnectKeepsMemoryOnWhenTheHooksCannotBeRemoved() throws {
        let box = try Sandbox()
        _ = try box.connect()
        let claudeDir = box.settings.deletingLastPathComponent()
        let before = box.bytes(box.settings)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: claudeDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claudeDir.path) }
        let report = try box.disconnect()
        #expect(report.failure == .settingsWriteFailed)
        #expect(box.bytes(box.settings) == before)
        #expect(box.memoryRunning)
        #expect(box.mcpRegistered)
    }

    @Test func disconnectReportsAFailedMCPRemovalWithRetry() throws {
        let box = try Sandbox()
        _ = try box.connect()
        box.mcpResult = .failed("default: 해제 실패 (코드 1)")
        let report = try box.disconnect()
        #expect(report.failure == .incomplete)
        #expect(try !box.hookCommands().contains { $0.contains("claude-hook.sh") })
    }

    @Test func disconnectWithBrokenSettingsChangesNothing() throws {
        let box = try Sandbox()
        try box.write("[1,2", to: box.settings)
        let before = box.bytes(box.settings)
        let report = try box.disconnect()
        #expect(report.failure == .settingsUnreadable)
        #expect(box.bytes(box.settings) == before)
        #expect(box.mcpCalls == 0)
    }

    // MARK: Failures and welcome

    @Test func everyFailureTheWindowShowsHasOneMessageAndOneAction() {
        let all = FloatOnboardingFailure.allCases
        #expect(all == [.claudeMissing, .notLoggedIn, .loginUnknown, .settingsUnreadable, .settingsWriteFailed,
                        .incomplete, .unsignedBuild])
        #expect(Set(all.map(\.message)).count == all.count)
        #expect(all.allSatisfy { !$0.message.contains("\n") && !$0.action.title.isEmpty })
        #expect(FloatOnboardingFailure.claudeMissing.message == "Claude Code가 안 보여. 먼저 설치해야 해")
        #expect(FloatOnboardingFailure.claudeMissing.action == .copyInstallCommand)
        #expect(FloatOnboardingFailure.notLoggedIn.message == "Claude 로그인이 아직이야")
        #expect(FloatOnboardingFailure.notLoggedIn.action == .loginInPane)
        #expect(FloatOnboardingFailure.loginUnknown.action == .recheck)
        #expect(FloatOnboardingFailure.settingsUnreadable.message == "설정 파일을 못 읽었어. 건드리지 않았어")
        #expect(FloatOnboardingFailure.settingsUnreadable.action == .openSettingsFile)
        #expect(FloatOnboardingFailure.settingsWriteFailed.action == .openSettingsFile)
        #expect(FloatOnboardingFailure.incomplete.action == .retry)
        #expect(FloatOnboardingFailure.unsignedBuild.message == "이 빌드는 서명이 없어서 권한을 다시 물어")
        #expect(FloatOnboardingFailure.unsignedBuild.action == .openSigningGuide)
    }

    @Test func statusMapsToItsFailure() {
        #expect(FloatOnboarding.Status.needsClaude.failure == .claudeMissing)
        #expect(FloatOnboarding.Status.needsLogin.failure == .notLoggedIn)
        #expect(FloatOnboarding.Status.loginUnknown.failure == .loginUnknown)
        #expect(FloatOnboarding.Status.ready.failure == nil)
        #expect(FloatOnboarding.Status.connected.failure == nil)
    }

    @Test func installCommandAndWelcomeLineArePlainAndPublic() {
        #expect(FloatOnboarding.connectTitle == "Claude Code 연결")
        #expect(FloatOnboarding.installCommand.hasPrefix("curl -fsSL https://claude.ai/install.sh"))
        #expect(!FloatOnboarding.welcomeLine.contains("\n"))
        for step in ["텔레그램", "패널", "기억 모델"] {
            #expect(FloatOnboarding.welcomeLine.contains(step))
        }
        #expect(FloatOnboarding.welcomeTodoTitle == "첫 할 일: 패널 하나 더 열어 보기")
    }

    @Test func welcomeStillShowsOnlyOnceWithTheConnectButton() throws {
        let store = try #require(UserDefaults(suiteName: "floatterm-onboarding-\(UUID().uuidString)"))
        let state = FloatWelcomeState(defaults: store)
        #expect(state.shouldShowOnLaunch)
        state.markShown()
        #expect(!state.shouldShowOnLaunch)
        state.close(dontShowAgain: true)
        #expect(!FloatWelcomeState(defaults: store).shouldShowOnLaunch)
    }

    // MARK: Welcome window

    @MainActor @Test func closingTheWelcomeWindowStopsTheRecheckAndReopeningStartsIt() throws {
        let store = try #require(UserDefaults(suiteName: "floatterm-onboarding-\(UUID().uuidString)"))
        FloatWelcomeWindowController.show(defaults: store)
        let controller = try #require(FloatWelcomeWindowController.current)
        #expect(controller.model.isWatching)
        controller.window?.close()
        #expect(!controller.model.isWatching)
        FloatWelcomeWindowController.show(defaults: store)
        #expect(controller.model.isWatching)
        controller.window?.close()
    }

    // MARK: MCP registration

    @Test func mcpRegistrationReadsTheExistingUserEntry() throws {
        let config = #"{"mcpServers":{"floatterm-browser":{"type":"stdio","command":"/Apps/F.app/Contents/MacOS/floatterm-mcp","args":["--x"]}}}"#
        let entry = try #require(FloatMCPRegistration.registered(inConfig: Data(config.utf8)))
        #expect(entry.command == "/Apps/F.app/Contents/MacOS/floatterm-mcp")
        #expect(entry.args == ["--x"])
        #expect(FloatMCPRegistration.registered(inConfig: Data(#"{"mcpServers":{}}"#.utf8)) == nil)
        #expect(FloatMCPRegistration.registered(inConfig: Data("nope".utf8)) == nil)
    }

    @Test func mcpRegistrationSkipsTheSameEntryAndNeverDropsAnOldOne() {
        let quote = FloatClaudeBridge.shellQuoted
        let helper = "/Apps/New.app/Contents/MacOS/floatterm-mcp"
        let same = FloatMCPRegistration.Entry(command: helper, args: [])
        #expect(FloatMCPRegistration.registerScript(existing: same, helper: helper, quote: quote) == nil)

        let fresh = FloatMCPRegistration.registerScript(existing: nil, helper: helper, quote: quote)
        #expect(fresh == "claude mcp add --scope user floatterm-browser -- '\(helper)'")

        let old = FloatMCPRegistration.Entry(command: "/Apps/Old.app/Contents/MacOS/floatterm-mcp", args: ["--a"])
        let swap = FloatMCPRegistration.registerScript(existing: old, helper: helper, quote: quote) ?? ""
        // Remove, add the new one; when that add fails, put the old entry back.
        #expect(swap.hasPrefix("claude mcp remove --scope user floatterm-browser >/dev/null 2>&1 && "))
        #expect(swap.contains("{ claude mcp add --scope user floatterm-browser -- '\(helper)' || "))
        #expect(swap.hasSuffix("{ claude mcp add --scope user floatterm-browser -- '\(old.command)' '--a'; false; }; }"))

        #expect(FloatMCPRegistration.unregisterScript(existing: nil) == nil)
        #expect(FloatMCPRegistration.unregisterScript(existing: old) == "claude mcp remove --scope user floatterm-browser")
    }

    // MARK: settings.json writes and hook markers

    @Test func settingsWriteKeepsThePrivateModeAndLeavesNoTempFile() throws {
        let box = try Sandbox()
        try box.write("{}", to: box.settings)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: box.settings.path)
        try FloatClaudeBridge.writeSettings(["model": "acct-a"], at: box.location)
        let mode = try FileManager.default.attributesOfItem(atPath: box.settings.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let names = try FileManager.default.contentsOfDirectory(atPath: box.settings.deletingLastPathComponent().path)
        #expect(names == ["settings.json"])
        #expect(try box.settingsObject()["model"] as? String == "acct-a")
    }

    @Test func aNewSettingsFileIsCreatedPrivate() throws {
        let box = try Sandbox()
        try FloatClaudeBridge.writeSettings(["model": "acct-a"], at: box.location)
        let mode = try FileManager.default.attributesOfItem(atPath: box.settings.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func settingsWriteKeepsASymlinkedSettingsFile() throws {
        let box = try Sandbox()
        let real = box.root.appendingPathComponent("shared/settings.json")
        try box.write("{}", to: real)
        try FileManager.default.createDirectory(at: box.settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: box.settings, withDestinationURL: real)
        try FloatClaudeBridge.writeSettings(["model": "acct-a"], at: box.location)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: box.settings.path)) == real.path)
        #expect(String(decoding: try Data(contentsOf: real), as: UTF8.self).contains("acct-a"))
    }

    @Test func aUserScriptWithTheSameFileNameIsNotOurs() throws {
        let box = try Sandbox()
        let mine = #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/opt/acct-a/claude-hook.sh Stop"}]},{"hooks":[{"type":"command","command":"/opt/acct-a/claude-mem-hook.sh Stop"}]}]}}"#
        try box.write(mine, to: box.settings)
        _ = try box.connect()
        _ = try box.disconnect()
        #expect(try box.hookCommands().sorted() == ["/opt/acct-a/claude-hook.sh Stop", "/opt/acct-a/claude-mem-hook.sh Stop"])
    }

    @Test func anOlderUnquotedInstallOfOurScriptIsStillFound() throws {
        let box = try Sandbox()
        let ours = box.location.hookScriptURL.path
        let mem = FloatMemoryBridge.hookScriptURL(at: box.location).path
        let older: [String: Any] = ["Stop": [
            ["hooks": [["type": "command", "command": "\(ours) Stop"]]],
            ["hooks": [["type": "command", "command": "\(mem) Stop"]]],
        ]]
        #expect(FloatClaudeBridge.removingOurHooks(from: older, at: box.location)["Stop"] != nil)
        #expect(FloatMemoryBridge.removing(from: FloatClaudeBridge.removingOurHooks(from: older, at: box.location), at: box.location)["Stop"] == nil)
    }
}
