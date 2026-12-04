import Foundation
import XCTest
@testable import Ghostty

private struct FloatClientTestVault: FloatTokenVault {
    func write(_ token: String, account: String) throws { XCTFail("Unexpected vault write") }
    func read(account: String) -> String? { XCTFail("Unexpected vault read"); return nil }
    func delete(account: String) { XCTFail("Unexpected vault delete") }
}

final class FloatClientTests: XCTestCase {
    func testSupportedMCPStillLeavesReadinessClosed() {
        XCTAssertEqual(FloatClientAdapters.readinessRefusal(for: .codex), "readiness_unavailable")
        XCTAssertNil(FloatClientAdapters.mcpRefusal(for: .codex))
        XCTAssertNil(FloatClientAdapters.mcpRefusal(for: .gemini))
        XCTAssertNotNil(FloatClientAdapters.mcpRefusal(for: .custom))
        XCTAssertNotNil(FloatClientAdapters.mcpRefusal(for: .unknown("future")))
        XCTAssertNil(FloatClientAdapters.readinessRefusal(for: .claude))
        XCTAssertNil(FloatClientAdapters.readinessRefusal(for: nil))
        XCTAssertNil(FloatClientAdapters.mcpRefusal(for: .claude))
        XCTAssertNil(FloatClientAdapters.mcpRefusal(for: nil))
    }

    private func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    func testLegacyPresetExactRoundTrip() throws {
        let json = #"{"command":"  claude --resume 'session'  ","folder":"~","id":"11111111-1111-1111-1111-111111111111","name":"old","profileID":"default"}"#
        let bytes = Data(json.utf8)
        let preset = try JSONDecoder().decode(FloatPreset.self, from: bytes)
        XCTAssertNil(preset.client)
        XCTAssertEqual(preset.command, "  claude --resume 'session'  ")
        XCTAssertEqual(try encoded(preset), bytes)
    }

    func testLegacyLayoutExactRoundTrip() throws {
        let json = #"{"version":1,"windows":[{"frame":{"height":600,"width":800,"x":0,"y":0},"selectedTab":0,"tabs":[{"root":{"leaf":{"_0":{"launch":{"command":"claude --resume 'session'","presetName":"old","profileID":"default"},"paneID":"pane"}}}}]}]}"#
        let bytes = Data(json.utf8)
        let layout = try XCTUnwrap(FloatLayoutSnapshot.decode(bytes))
        guard case .leaf(let leaf) = layout.windows[0].tabs[0].root else {
            return XCTFail("Expected a leaf")
        }
        XCTAssertNil(leaf.launch?.client)
        XCTAssertEqual(try layout.encoded(), bytes)
    }

    func testCodexLayoutWithoutSessionBindingRestoresFresh() throws {
        let json = #"{"version":1,"windows":[{"frame":{"height":600,"width":800,"x":0,"y":0},"selectedTab":0,"tabs":[{"root":{"leaf":{"_0":{"launch":{"client":"codex","command":"codex","presetName":"Codex"},"paneID":"pane"}}}}]}]}"#
        let bytes = Data(json.utf8)
        let layout = try XCTUnwrap(FloatLayoutSnapshot.decode(bytes))
        guard case .leaf(let leaf) = layout.windows[0].tabs[0].root else {
            return XCTFail("Expected a leaf")
        }
        let launch = try XCTUnwrap(leaf.launch)
        XCTAssertNil(leaf.sessionID)
        XCTAssertEqual(try layout.encoded(), bytes)
        // Claude status must never supply a session binding for a Codex launch.
        XCTAssertEqual(FloatSessionTracker.launch(current: launch,
            sessionID: "11111111-1111-1111-1111-111111111111", ended: false, profile: .default), launch)

        let restored = FloatPresetLauncher.restoration(of: launch, workingDirectory: "/tmp", autoMemoryOff: true)
        let input = try XCTUnwrap(restored.config.initialInput)
        let program = FloatShell.clientDirectory("codex").map { $0 + "/codex" } ?? "codex"
        let quoted = FloatClaudeBridge.shellQuoted(program)
        let cleanup = "unset $(/usr/bin/env | /usr/bin/sed -n 's/^\\(CLAUDE_[A-Za-z0-9_]*\\)=.*/\\1/p') ANTHROPIC_API_KEY; "
        XCTAssertEqual(input, cleanup + "if command -v " + quoted
            + " >/dev/null 2>&1; then " + FloatClientAdapters.LaunchAdapter.render(executable: FloatMCPRegistration.helperURL.path,
                arguments: ["--client-run", program] + FloatClientAdapters.LaunchAdapter.mcpArguments(program: "codex", paneID: "",
                    helper: FloatMCPRegistration.helperURL.path))
            + "; else printf '%s\\n' '실행 파일 없음: codex'; fi\n")
        XCTAssertEqual(restored.config.client, .codex)
        XCTAssertEqual(restored.config.workingDirectory, "/tmp")
        XCTAssertEqual(restored.launch.command, "codex")
        XCTAssertEqual(restored.launch.tokenInjected, false)
        XCTAssertEqual(restored.launch.tokenCarried, false)
        XCTAssertEqual(FloatClientAdapters.readinessRefusal(for: restored.config.client), "readiness_unavailable")
        XCTAssertNil(FloatClientAdapters.mcpRefusal(for: restored.config.client))
    }

    func testKnownClientsAndUnknownWireValue() throws {
        for client in [FloatClient.claude, .codex, .gemini, .custom] {
            XCTAssertEqual(try JSONDecoder().decode(FloatClient.self, from: encoded(client)), client)
        }
        let bytes = Data(#"{"client":"future-v2","command":"future --task 'a b'","presetName":"new"}"#.utf8)
        let launch = try JSONDecoder().decode(FloatLaunch.self, from: bytes)
        XCTAssertEqual(launch.client, .unknown("future-v2"))
        XCTAssertEqual(launch.client?.effectiveClient, .custom)
        XCTAssertNotNil(FloatClientAdapters.launch(for: launch.client))
        XCTAssertEqual(try encoded(launch), bytes)
        let presetBytes = Data(#"{"client":"future-v2","command":"future","folder":"","id":"11111111-1111-1111-1111-111111111111","name":"new"}"#.utf8)
        let preset = try JSONDecoder().decode(FloatPreset.self, from: presetBytes)
        XCTAssertEqual(preset.client?.effectiveClient, .custom)
        XCTAssertEqual(try encoded(preset), presetBytes)
    }

    func testLaunchCapabilities() {
        for client: FloatClient? in [nil, .claude, .codex, .gemini, .custom, .unknown("future")] {
            XCTAssertEqual(FloatClientAdapters.launchCapability(for: client).availability, .supported)
        }
    }

    func testTypedArgumentsAreQuotedWithoutShellEvaluation() throws {
        let args = try FloatClientAdapters.LaunchAdapter.arguments(
            command: #"codex --model 'a b' "say 'hi'" '' '$(touch nope)'"#, program: "codex")
        XCTAssertEqual(args, ["--model", "a b", "say 'hi'", "", "$(touch nope)"])
        XCTAssertEqual(FloatClientAdapters.LaunchAdapter.render(executable: "/a b/codex", arguments: args),
                       (["/a b/codex"] + args).map(FloatClaudeBridge.shellQuoted).joined(separator: " "))
    }

    func testMalformedWordsFailClearly() throws {
        XCTAssertThrowsError(try FloatClientAdapters.LaunchAdapter.arguments(command: "codex 'unfinished", program: "codex"))
        XCTAssertEqual(try FloatClientAdapters.LaunchAdapter.arguments(command: #"codex "C:\work""#, program: "codex"),
                       [#"C:\work"#])
        XCTAssertTrue(FloatClientAdapters.LaunchAdapter.codex.nonClaudeInput(command: "codex 'unfinished")
            .contains("명령 오류"))
    }

    func testLaunchChecksExecutableAndCustomPreservesCommand() {
        for adapter in [FloatClientAdapters.LaunchAdapter.codex, .gemini] {
            let input = adapter.nonClaudeInput(command: "")
            XCTAssertTrue(input.contains("command -v"))
            XCTAssertTrue(input.contains("실행 파일 없음"))
        }
        let command = "  printf '%s' 'a b'; echo done  "
        XCTAssertTrue(FloatClientAdapters.LaunchAdapter.custom.nonClaudeInput(command: command).hasSuffix(command + "\n"))
    }

    func testGeminiResolutionOrderAndMissingExecutable() {
        let adapter = FloatClientAdapters.LaunchAdapter.gemini
        var lookedUp: [String] = []
        let preferred = adapter.nonClaudeInput(command: "", clientDirectory: { program in
            lookedUp.append(program)
            return "/fixture/bin"
        })
        XCTAssertTrue(preferred.contains("'--client-run' '/fixture/bin/agy';"))
        XCTAssertFalse(lookedUp.contains("gemini"))
        let fallback = adapter.nonClaudeInput(command: "", clientDirectory: {
            $0 == "gemini" ? "/fixture/bin" : nil
        })
        XCTAssertTrue(fallback.contains("then '/fixture/bin/gemini';"))
        let missing = adapter.nonClaudeInput(command: "", clientDirectory: { _ in nil })
        XCTAssertTrue(missing.contains("if command -v 'agy'"))
        XCTAssertTrue(missing.contains("else printf '%s\\n' '실행 파일 없음: agy'; fi"))
    }

    func testGeminiPreservesExplicitProgramAndQuotesArguments() {
        let adapter = FloatClientAdapters.LaunchAdapter.gemini
        for program in ["agy", "gemini"] {
            let input = adapter.nonClaudeInput(command: program + " --model x --effort high",
                                              clientDirectory: { _ in "/fixture/bin" })
            XCTAssertTrue(input.contains("'/fixture/bin/" + program + "' "))
            XCTAssertTrue(input.contains("'--model' 'x' '--effort' 'high';"))
            XCTAssertFalse(input.contains("'--settings'"))
            let missing = adapter.nonClaudeInput(command: program, clientDirectory: { _ in nil })
            XCTAssertTrue(missing.contains("if command -v '" + program + "'"))
        }
        let defaultInput = adapter.nonClaudeInput(command: "--model x --effort high",
                                                 clientDirectory: { _ in nil })
        XCTAssertTrue(defaultInput.contains("'--client-run' 'agy' '--model' "))
    }

    func testCodexMCPOverridesGoldenAndShellQuoting() throws {
        let helper = "/Applications/Float 'test'.app/Contents/MacOS/floatterm-mcp"
        let args = FloatClientAdapters.LaunchAdapter.mcpArguments(program: "codex", paneID: "PANE-X", helper: helper)
        XCTAssertEqual(args, ["--no-daemon", "-c",
            "mcp_servers.floatterm-browser={command=\"/Applications/Float 'test'.app/Contents/MacOS/floatterm-mcp\",args=[],env={FLOATTERM_PANE_ID=\"PANE-X\"},enabled=true}"])
        let input = FloatClientAdapters.LaunchAdapter.codex.nonClaudeInput(
            command: "codex resume 'session id'", clientDirectory: { _ in "/fixture/bin" },
            paneID: "PANE-X", helper: helper)
        let line = FloatClientAdapters.LaunchAdapter.render(executable: helper,
                                                           arguments: ["--client-run", "/fixture/bin/codex"] + args + ["resume", "session id"])
        XCTAssertTrue(input.contains("then " + line + "; else"))
        XCTAssertFalse(input.contains("CLAUDE_CONFIG_DIR="))
        XCTAssertFalse(input.contains("ANTHROPIC_API_KEY="))
        XCTAssertFalse(input.contains("mcp add"))
        XCTAssertFalse(input.contains("notify="))
        XCTAssertFalse(input.contains("bypass-hook-trust"))
    }

    func testAgyRejectsAutomaticMCPSettingsAndKeepsUserHooks() throws {
        let helper = "/Applications/Float 'test'.app/Contents/MacOS/floatterm-mcp"
        let args = FloatClientAdapters.LaunchAdapter.mcpArguments(program: "agy", paneID: "PANE-Y", helper: helper)
        XCTAssertEqual(args, [])
        let input = FloatClientAdapters.LaunchAdapter.gemini.nonClaudeInput(
            command: "agy --model 'a b'", clientDirectory: { _ in "/fixture/bin" }, paneID: "PANE-Y", helper: helper)
        XCTAssertTrue(input.contains("then " + FloatClientAdapters.LaunchAdapter.render(
            executable: helper, arguments: ["--client-run", "/fixture/bin/agy"] + args + ["--model", "a b"]) + "; else"))
        XCTAssertFalse(input.contains("mcp add"))
        XCTAssertFalse(input.contains(".gemini/"))
        XCTAssertFalse(input.contains("CLAUDE_CONFIG_DIR="))
        XCTAssertEqual(FloatClientAdapters.LaunchAdapter.mcpArguments(program: "gemini", paneID: "PANE-Y", helper: helper), [])
    }

    func testSurfaceCreationBindsFreshPaneUUIDAndLeavesClaudeBytesUntouched() throws {
        let pane = "11111111-2222-3333-AAAA-555555555555"
        for (client, command) in [(FloatClient.codex, "codex"), (.gemini, "agy")] {
            let launch = FloatLaunch(presetName: "fixture", command: command, client: client)
            let restored = FloatPresetLauncher.restoration(of: launch, workingDirectory: "/tmp", autoMemoryOff: true)
            XCTAssertEqual(restored.config.clientCommand, command)
            let input = try XCTUnwrap(restored.config.initialInput(forPaneID: pane))
            XCTAssertEqual(input.contains(pane), client == .codex)
            XCTAssertEqual(input.contains("floatterm-browser-" + pane.lowercased()), client == .codex)
            XCTAssertFalse(input.contains("CLAUDE_CONFIG_DIR="))
        }
        for client: FloatClient? in [nil, .claude] {
            var config = Ghostty.SurfaceConfiguration()
            config.client = client
            config.initialInput = "  claude --resume 'unchanged'  \n"
            XCTAssertEqual(config.initialInput(forPaneID: pane), config.initialInput)
        }
    }

    func testMCPEntryNameIsScopedToActualPaneUUID() {
        let pane = "11111111-2222-3333-AAAA-555555555555"
        let name = "floatterm-browser-11111111-2222-3333-aaaa-555555555555"
        let codex = FloatClientAdapters.LaunchAdapter.mcpArguments(program: "codex", paneID: pane, helper: "/tmp/helper")
        XCTAssertTrue(codex[2].hasPrefix("mcp_servers." + name + "={"))
        let agy = FloatClientAdapters.LaunchAdapter.mcpArguments(program: "agy", paneID: pane, helper: "/tmp/helper")
        XCTAssertEqual(agy, [])
    }

    func testMCPStringsEscapeBeforeShellRendering() throws {
        let helper = "/tmp/quote\" slash\\ newline\n$(touch never)"
        for program in ["codex", "agy"] {
            let args = FloatClientAdapters.LaunchAdapter.mcpArguments(program: program, paneID: "PANE-X", helper: helper)
            let rendered = FloatClientAdapters.LaunchAdapter.render(executable: program, arguments: args)
            XCTAssertEqual(try FloatClientAdapters.LaunchAdapter.arguments(command: rendered, program: program), args)
        }
    }

    func testGeminiPaneHasNoClaudeEnvironment() {
        let launch = FloatLaunch(presetName: "Gemini", command: "agy --model x --effort high", client: .gemini)
        let restored = FloatPresetLauncher.restoration(of: launch, workingDirectory: "/tmp", autoMemoryOff: true)
        let environment = FloatClientAdapters.surfaceEnvironment(
            restored.config.environmentVariables.merging(["CLAUDE_FUTURE": "secret"]) { _, inherited in inherited },
            client: restored.config.client)
        XCTAssertFalse(environment.keys.contains { $0.hasPrefix("CLAUDE_") })
        XCTAssertEqual(environment["FLOATTERM_ISOLATE_CLAUDE"], "1")
        XCTAssertTrue(restored.config.initialInput?.hasPrefix("unset ") ?? false)
    }

    func testNonClaudeEnvironmentIsolation() {
        let inherited = ["CLAUDE_CONFIG_DIR": "private", "CLAUDE_CODE_OAUTH_TOKEN": "secret",
                         "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1", "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": "20",
                         "CLAUDE_FUTURE": "secret", "ANTHROPIC_API_KEY": "secret", "KEEP": "yes"]
        for client in [FloatClient.codex, .gemini, .custom, .unknown("future")] {
            XCTAssertTrue(FloatClientAdapters.isNonClaude(client))
            XCTAssertEqual(FloatClientAdapters.isolatedEnvironment(inherited), ["KEEP": "yes"])
            XCTAssertEqual(FloatClientAdapters.surfaceEnvironment(inherited, client: client),
                           ["KEEP": "yes", "FLOATTERM_ISOLATE_CLAUDE": "1"])
        }
    }

    func testPersistedClientControlsRestoreAndSnapshot() throws {
        for client in [FloatClient.codex, .gemini, .custom, .unknown("future")] {
            let launch = FloatLaunch(presetName: "fixture", command: "echo 'a b'", client: client)
            let saved = try JSONDecoder().decode(FloatLaunch.self, from: encoded(launch))
            let restored = FloatPresetLauncher.restoration(of: saved, workingDirectory: "/tmp", autoMemoryOff: true)
            XCTAssertEqual(restored.config.client, client)
            XCTAssertFalse(restored.config.initialInput?.contains("CLAUDE_CODE_OAUTH_TOKEN=") ?? true)
            XCTAssertEqual(restored.launch.client, client)
            XCTAssertEqual(FloatSessionTracker.launch(current: saved, sessionID: "stale-claude", ended: true,
                                                       profile: .default), saved)
        }
    }

    func testGoldenLegacyAndClaudeCommandRendering() throws {
        let work = FloatProfile(id: "fixture-work", name: "Work")
        // Synthetic inputs; no token bytes or keychain access. The unchanged legacy
        // loginPrefix default argument may initialize shared token metadata.
        let token = URL(fileURLWithPath: "/tmp/float-client-fixture-token")
        let cases: [(String, FloatProfile, FloatProfile, URL?, Bool, String?)] = [
            ("  claude  ", .default, .default, nil, false, "claude\n"),
            ("claude", work, work, nil, false, "claude\n"),
            ("claude", .default, .default, nil, true, "CLAUDE_CODE_DISABLE_AUTO_MEMORY=1 claude\n"),
            ("claude", .default, work, nil, false, "unset CLAUDE_CONFIG_DIR; claude\n"),
            ("claude --resume 'session'", work, work, nil, false, "claude --resume 'session'\n"),
            ("claude --resume 'session'", .default, work, token, false,
             "unset CLAUDE_CONFIG_DIR; CLAUDE_CODE_OAUTH_TOKEN=\"$(<'/tmp/float-client-fixture-token')\" claude --resume 'session'\n"),
            ("  npm run dev  ", .default, work, token, true, "unset CLAUDE_CONFIG_DIR; npm run dev\n"),
            (" \n ", .default, .default, nil, false, nil)
        ]
        for client: FloatClient? in [nil, .claude] {
            let adapter = try XCTUnwrap(FloatClientAdapters.launch(for: client))
            for (command, profile, designated, tokenFile, off, expected) in cases {
                XCTAssertEqual(adapter.initialInput(command: command, profile: profile, designated: designated,
                                                    tokenFile: tokenFile, autoMemoryOff: off), expected)
            }
        }
    }

    func testUnsupportedRestoreNeverUsesClaudeRenderer() {
        let launch = FloatLaunch(presetName: "future", command: "claude --resume session",
                                 profileID: "work", client: .unknown("future"))
        let restored = FloatPresetLauncher.restoration(of: launch, workingDirectory: "/tmp", autoMemoryOff: true)
        XCTAssertFalse(restored.config.initialInput?.contains("claude --resume session") ?? true)
        XCTAssertTrue(restored.config.environmentVariables.isEmpty)
        XCTAssertEqual(restored.launch.client, launch.client)
    }

    func testGoldenProfileEnvironmentWithoutAccountOrKeychainAccess() {
        let tokens = FloatClaudeTokenStore(
            vault: FloatClientTestVault(),
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        // applyProfile delegates this environment policy unchanged. Avoid constructing
        // FloatProfileStore: even a temporary store reads the real default account.
        for profile in [FloatProfile.default, FloatProfile(id: "fixture-work", name: "Work")] {
            var environment = ["KEEP": "value", "CLAUDE_CODE_OAUTH_TOKEN": "inherited", "ANTHROPIC_API_KEY": "inherited"]
            FloatClaudeToken.applyEnvironment(for: profile, to: &environment, store: tokens)
            XCTAssertEqual(environment,
                           ["KEEP": "value", "CLAUDE_CODE_OAUTH_TOKEN": "", "ANTHROPIC_API_KEY": ""])
        }
    }

    func testSupervisedProgramMatchesLaunchWrapping() {
        let agyOnly: (String) -> String? = { $0 == "agy" ? "/fixture/bin" : nil }
        let geminiOnly: (String) -> String? = { $0 == "gemini" ? "/fixture/bin" : nil }
        let cases: [(FloatClient?, String, (String) -> String?, String?)] = [
            (.codex, "codex", agyOnly, "codex"),
            (.gemini, "agy --model x", geminiOnly, "agy"),
            (.gemini, "", agyOnly, "agy"),
            (.gemini, "gemini --model x", agyOnly, nil),
            (.gemini, "", geminiOnly, nil),
            (.custom, "codex", agyOnly, nil),
            (.unknown("future"), "codex", agyOnly, nil),
            (.claude, "claude", agyOnly, nil),
            (nil, "codex", agyOnly, nil),
        ]
        for (client, command, directory, expected) in cases {
            let launch = FloatLaunch(presetName: "fixture", command: command, client: client)
            XCTAssertEqual(FloatClientAdapters.supervisedProgram(launch, clientDirectory: directory), expected)
            guard client == .codex || client == .gemini else { continue }
            let adapter: FloatClientAdapters.LaunchAdapter = client == .codex ? .codex : .gemini
            let input = adapter.nonClaudeInput(command: command, clientDirectory: directory,
                                               paneID: "PANE", helper: "/fixture/helper")
            // Exactly the panes launched under the supervisor take the lifecycle/pane_close path.
            XCTAssertEqual(input.contains("'--client-run'"), expected != nil)
        }
        XCTAssertNil(FloatClientAdapters.supervisedProgram(nil))
    }
}
