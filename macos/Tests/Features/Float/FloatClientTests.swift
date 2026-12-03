import Foundation
import XCTest
@testable import Ghostty

private struct FloatClientTestVault: FloatTokenVault {
    func write(_ token: String, account: String) throws { XCTFail("Unexpected vault write") }
    func read(account: String) -> String? { XCTFail("Unexpected vault read"); return nil }
    func delete(account: String) { XCTFail("Unexpected vault delete") }
}

final class FloatClientTests: XCTestCase {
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

    func testKnownClientsAndUnknownWireValue() throws {
        for client in [FloatClient.claude, .codex, .gemini, .custom] {
            XCTAssertEqual(try JSONDecoder().decode(FloatClient.self, from: encoded(client)), client)
        }
        let bytes = Data(#"{"client":"future-v2","command":"future --task 'a b'","presetName":"new"}"#.utf8)
        let launch = try JSONDecoder().decode(FloatLaunch.self, from: bytes)
        XCTAssertEqual(launch.client, .unknown("future-v2"))
        XCTAssertEqual(launch.client?.effectiveClient, .custom)
        XCTAssertNil(FloatClientAdapters.launch(for: launch.client))
        XCTAssertEqual(try encoded(launch), bytes)
        let presetBytes = Data(#"{"client":"future-v2","command":"future","folder":"","id":"11111111-1111-1111-1111-111111111111","name":"new"}"#.utf8)
        let preset = try JSONDecoder().decode(FloatPreset.self, from: presetBytes)
        XCTAssertEqual(preset.client?.effectiveClient, .custom)
        XCTAssertEqual(try encoded(preset), presetBytes)
    }

    func testCapabilitiesDoNotAdvertiseUnimplementedLaunches() {
        for client in [FloatClient.codex, .gemini, .custom, .unknown("future")] {
            XCTAssertNil(FloatClientAdapters.launch(for: client))
            XCTAssertEqual(FloatClientAdapters.launchCapability(for: client).availability,
                           .unavailable(reason: "Launch adapter not implemented"))
        }
        XCTAssertEqual(FloatClientAdapters.launchCapability(for: nil).availability, .supported)
        XCTAssertEqual(FloatClientAdapters.launchCapability(for: .claude).availability, .supported)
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
        XCTAssertNil(restored.config.initialInput)
        XCTAssertTrue(restored.config.environmentVariables.isEmpty)
        XCTAssertEqual(restored.launch, launch)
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
}
