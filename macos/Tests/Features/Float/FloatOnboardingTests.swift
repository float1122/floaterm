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
                    mcpRegistered = true
                    done(true, "default: 등록 완료")
                },
                unregisterMCP: { [unowned self] done in
                    mcpCalls += 1
                    mcpRegistered = false
                    done(true, "default: 해제 완료")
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

    @Test func detectsClaudeInTheFirstCandidateFolder() throws {
        let box = try Sandbox()
        let bin = box.home.appendingPathComponent(".local/bin/claude")
        try box.write("#!/bin/sh\n", to: bin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        #expect(FloatOnboarding.detectClaude(home: box.home.path) == .found(directory: bin.deletingLastPathComponent().path))
    }

    @Test func noClaudeAnywhereIsMissing() throws {
        let box = try Sandbox()
        #expect(FloatOnboarding.detectClaude(home: box.home.path, isExecutable: { _ in false }) == .missing)
    }

    @Test func aClaudeFileWithoutExecutePermissionIsMissing() throws {
        let box = try Sandbox()
        let bin = box.home.appendingPathComponent(".local/bin/claude")
        try box.write("#!/bin/sh\n", to: bin)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: bin.path)
        // Only the scratch home's candidates count here (the Mac's /opt/homebrew is not the sandbox).
        let found = FloatOnboarding.detectClaude(home: box.home.path) {
            $0.hasPrefix(box.home.path) && FileManager.default.isExecutableFile(atPath: $0)
        }
        #expect(found == .missing)
    }

    @Test func statusFollowsClaudeThenLoginThenConnection() {
        let found = FloatOnboarding.Claude.found(directory: "/x")
        #expect(FloatOnboarding.status(claude: .missing, loggedIn: true, connected: false) == .needsClaude)
        #expect(FloatOnboarding.status(claude: found, loggedIn: false, connected: false) == .needsLogin)
        #expect(FloatOnboarding.status(claude: found, loggedIn: true, connected: false) == .ready)
        #expect(FloatOnboarding.status(claude: found, loggedIn: true, connected: true) == .connected)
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
        #expect(second.outcomes[.controller] == .alreadyDone)
        #expect(second.outcomes[.welcomeTodo] == .alreadyDone)
        #expect(box.controllerLaunches.count == 1)
        #expect(box.todos.todos.count == 1)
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

    @Test func everyFailureHasOneMessageAndItsOwnAction() {
        let all = FloatOnboardingFailure.allCases
        #expect(all.count == 6)
        #expect(Set(all.map(\.action)).count == all.count)
        #expect(Set(all.map(\.message)).count == all.count)
        #expect(all.allSatisfy { !$0.message.contains("\n") && !$0.action.title.isEmpty })
        #expect(FloatOnboardingFailure.claudeMissing.message == "Claude Code가 안 보여. 먼저 설치해야 해")
        #expect(FloatOnboardingFailure.claudeMissing.action == .copyInstallCommand)
        #expect(FloatOnboardingFailure.notLoggedIn.message == "Claude 로그인이 아직이야")
        #expect(FloatOnboardingFailure.notLoggedIn.action == .loginInPane)
        #expect(FloatOnboardingFailure.settingsUnreadable.message == "설정 파일을 못 읽었어. 건드리지 않았어")
        #expect(FloatOnboardingFailure.settingsUnreadable.action == .openSettingsFile)
        #expect(FloatOnboardingFailure.keychainPrompt.message == "키체인 창이 뜨면 '허용'을 눌러")
        #expect(FloatOnboardingFailure.keychainPrompt.action == .continueAfterKeychainHint)
        #expect(FloatOnboardingFailure.permissionNeeded.message == "이 기능은 권한이 필요해. 지금 안 줘도 나머지는 다 돼")
        #expect(FloatOnboardingFailure.permissionNeeded.action == .openPrivacySettings)
        #expect(FloatOnboardingFailure.unsignedBuild.message == "이 빌드는 서명이 없어서 권한을 다시 물어")
        #expect(FloatOnboardingFailure.unsignedBuild.action == .openSigningGuide)
    }

    @Test func statusMapsToItsFailure() {
        #expect(FloatOnboarding.Status.needsClaude.failure == .claudeMissing)
        #expect(FloatOnboarding.Status.needsLogin.failure == .notLoggedIn)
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
}
