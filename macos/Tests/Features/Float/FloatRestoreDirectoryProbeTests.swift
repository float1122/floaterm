import Foundation
import GhosttyKit
import XCTest
@testable import Ghostty

final class FloatRestoreDirectoryProbeTests: XCTestCase {
    private let exampleCwd = "/example/folder"
    private let exampleLaunch = FloatLaunch(
        presetName: "Example preset", command: "example-launch", profileID: nil, client: .custom)

    func testLayoutPresetDropsDirectoryAndLaunchInputWhenProbeFails() {
        let leaf = FloatLayoutSnapshot.Leaf(
            paneID: "example-pane", cwd: exampleCwd, launch: exampleLaunch, sessionID: nil, title: nil)
        var probedPaths: [String] = []
        let restored = FloatLayoutRestorer.surfaceConfiguration(for: leaf) { path in
            probedPaths.append(path)
            return false
        }

        XCTAssertEqual(probedPaths, [exampleCwd])
        XCTAssertNil(restored.config.workingDirectory)
        XCTAssertNil(restored.config.initialInput)
        XCTAssertNil(restored.config.clientCommand)
        XCTAssertEqual(restored.launch, FloatPresetLauncher.restoration(of: exampleLaunch, workingDirectory: nil).launch)
        XCTAssertEqual(restored.fallbackDirectory, exampleCwd)
    }

    func testLayoutPresetKeepsNormalConfigurationWhenDirectoryIsReachable() {
        let leaf = FloatLayoutSnapshot.Leaf(
            paneID: "example-pane", cwd: exampleCwd, launch: exampleLaunch, sessionID: nil, title: nil)
        let expected = FloatPresetLauncher.restoration(of: exampleLaunch, workingDirectory: exampleCwd)
        var probedPaths: [String] = []
        let restored = FloatLayoutRestorer.surfaceConfiguration(for: leaf) { path in
            probedPaths.append(path)
            return true
        }

        XCTAssertEqual(probedPaths, [exampleCwd])
        XCTAssertEqual(restored.config.workingDirectory, exampleCwd)
        XCTAssertNotNil(restored.config.initialInput)
        XCTAssertEqual(restored.config.initialInput, expected.config.initialInput)
        XCTAssertEqual(restored.config.clientCommand, expected.config.clientCommand)
        XCTAssertEqual(restored.config.client, expected.config.client)
        XCTAssertEqual(restored.config.command, expected.config.command)
        XCTAssertEqual(restored.config.environmentVariables, expected.config.environmentVariables)
        XCTAssertEqual(restored.config.fontSize, expected.config.fontSize)
        XCTAssertEqual(restored.config.waitAfterCommand, expected.config.waitAfterCommand)
        XCTAssertEqual(restored.config.context, expected.config.context)
        XCTAssertEqual(restored.launch, expected.launch)
        XCTAssertNil(restored.fallbackDirectory)
    }

    func testPlainLayoutLeafKeepsOnlyReachableDirectory() {
        let leaf = FloatLayoutSnapshot.Leaf(
            paneID: "example-pane", cwd: exampleCwd, launch: nil, sessionID: nil, title: nil)
        for isReachable in [false, true] {
            var probedPaths: [String] = []
            let restored = FloatLayoutRestorer.surfaceConfiguration(for: leaf) { path in
                probedPaths.append(path)
                return isReachable
            }

            XCTAssertEqual(probedPaths, [exampleCwd])
            XCTAssertEqual(restored.config.workingDirectory, isReachable ? exampleCwd : nil)
            XCTAssertNil(restored.launch)
            XCTAssertNil(restored.fallbackDirectory)
        }
    }

    func testLayoutLeafWithMissingOrEmptyDirectorySkipsProbe() {
        for directory: String? in [nil, ""] {
            let leaf = FloatLayoutSnapshot.Leaf(
                paneID: "example-pane", cwd: directory, launch: exampleLaunch, sessionID: nil, title: nil)
            let expected = FloatPresetLauncher.restoration(of: exampleLaunch, workingDirectory: directory)
            let restored = FloatLayoutRestorer.surfaceConfiguration(for: leaf) { _ in
                XCTFail("A missing or empty directory should skip the probe")
                return false
            }

            XCTAssertEqual(restored.config.workingDirectory, directory)
            XCTAssertEqual(restored.config.initialInput, expected.config.initialInput)
            XCTAssertEqual(restored.config.clientCommand, expected.config.clientCommand)
            XCTAssertEqual(restored.launch, expected.launch)
            XCTAssertNil(restored.fallbackDirectory)
        }
    }

    #if DEBUG
    @MainActor
    func testFallbackSavesOriginalDirectoryUntilLaunchChanges() throws {
        struct WindowState: Decodable {
            let pwd: String?
            let floatLaunch: FloatLaunch?
        }

        var launch = exampleLaunch
        launch.presetName = ""
        let leaf = FloatLayoutSnapshot.Leaf(
            paneID: "example-pane", cwd: exampleCwd, launch: launch, sessionID: nil, title: nil)
        let restored = FloatLayoutRestorer.surfaceConfiguration(for: leaf) { _ in false }
        let restoredLaunch = try XCTUnwrap(restored.launch)
        let pane = Ghostty.SurfaceView(automationFixture: UUID(), launch: restoredLaunch)
        pane.pwd = "/example/default"
        XCTAssertEqual(pane.floatSavedDirectory, pane.pwd)

        pane.floatRestoreFallbackDirectory = restored.fallbackDirectory
        pane.floatLaunch = restoredLaunch
        XCTAssertEqual(pane.floatSavedDirectory, exampleCwd)
        let saved = try JSONDecoder().decode(WindowState.self, from: JSONEncoder().encode(pane))
        XCTAssertEqual(saved.pwd, exampleCwd)
        XCTAssertEqual(saved.floatLaunch, restoredLaunch)

        launch.command = "example-replacement"
        pane.floatLaunch = launch
        XCTAssertNil(pane.floatRestoreFallbackDirectory)
        XCTAssertEqual(pane.floatSavedDirectory, pane.pwd)
    }
    #endif

    func testSessionRestoreRefusesUnreachableDirectory() {
        let candidate = FloatSessionRestorePlanner.Candidate(
            sessionID: "example-session", launch: exampleLaunch, folder: exampleCwd)
        var probedPaths: [String] = []
        let reason = FloatSessionsRestoreTool.directoryRefusal(for: candidate) { path in
            probedPaths.append(path)
            return false
        }
        XCTAssertEqual(probedPaths, [exampleCwd])
        XCTAssertNotNil(reason)

        XCTAssertNil(FloatSessionsRestoreTool.directoryRefusal(for: candidate) { $0 == self.exampleCwd })
    }

    func testSessionRestoreAllowsMissingOrEmptyDirectoryWithoutProbing() {
        for folder: String? in [nil, ""] {
            let candidate = FloatSessionRestorePlanner.Candidate(
                sessionID: "example-session", launch: exampleLaunch, folder: folder)
            XCTAssertNil(FloatSessionsRestoreTool.directoryRefusal(for: candidate) { _ in
                XCTFail("A missing or empty directory should skip the probe")
                return false
            })
        }
    }

    func testRestoredConfigurationClearsInputOnlyForLaunchWithFallback() {
        var config = Ghostty.SurfaceConfiguration()
        config.fontSize = 14
        config.workingDirectory = "/example/folder"
        config.command = "example-shell"
        config.environmentVariables = ["EXAMPLE_SETTING": "value"]
        config.initialInput = "example-launch\n"
        config.client = .custom
        config.clientCommand = "example-client-command"
        config.waitAfterCommand = true
        config.context = GHOSTTY_SURFACE_CONTEXT_TAB

        for probeFellBack in [false, true] {
            for hasLaunch in [false, true] {
                let restored = FloatRestoreDirectoryProbe.restoredConfiguration(
                    config, probeFellBack: probeFellBack, hasLaunch: hasLaunch)
                XCTAssertEqual(restored.initialInput, probeFellBack && hasLaunch ? nil : config.initialInput)
                XCTAssertEqual(restored.fontSize, config.fontSize)
                XCTAssertEqual(restored.workingDirectory, config.workingDirectory)
                XCTAssertEqual(restored.command, config.command)
                XCTAssertEqual(restored.environmentVariables, config.environmentVariables)
                XCTAssertEqual(restored.client, config.client)
                XCTAssertEqual(restored.clientCommand, probeFellBack && hasLaunch ? nil : config.clientCommand)
                XCTAssertEqual(restored.waitAfterCommand, config.waitAfterCommand)
                XCTAssertEqual(restored.context, config.context)
            }
        }
    }

    @MainActor
    func testOpenSucceedsOffMainThread() {
        XCTAssertTrue(FloatRestoreDirectoryProbe.reachable("/example/folder") { path in
            path == "/example/folder" && !Thread.isMainThread
        })
    }

    func testOpenFails() {
        XCTAssertFalse(FloatRestoreDirectoryProbe.reachable("/example/folder") { _ in false })
    }

    func testBlockedOpenTimesOut() {
        let start = ProcessInfo.processInfo.systemUptime
        let reachable = FloatRestoreDirectoryProbe.reachable("/example/blocked", timeout: 0.2) { _ in
            Thread.sleep(forTimeInterval: 3)
            return true
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start

        XCTAssertFalse(reachable)
        XCTAssertLessThan(elapsed, 1.0)
    }

    func testTimedOutPathIsNotWaitedOnAgain() {
        XCTAssertFalse(FloatRestoreDirectoryProbe.reachable("/example/stalled", timeout: 0.2) { _ in
            Thread.sleep(forTimeInterval: 3)
            return true
        })
        var calledAgain = false
        XCTAssertFalse(FloatRestoreDirectoryProbe.reachable("/example/stalled") { _ in
            calledAgain = true
            return true
        })
        XCTAssertFalse(calledAgain)
    }

    func testTimedOutPathIsRetriedAfterCacheExpires() {
        let path = "/example/stalled-\(UUID().uuidString)"
        let start = Date(timeIntervalSince1970: 100)
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }

        XCTAssertFalse(FloatRestoreDirectoryProbe.reachable(path, timeout: 0.02, now: { start }) { _ in
            unblock.wait()
            return true
        })
        for elapsed: TimeInterval in [29, 30] {
            XCTAssertFalse(FloatRestoreDirectoryProbe.reachable(path, now: { start.addingTimeInterval(elapsed) }) { _ in
                true
            })
        }
        XCTAssertTrue(FloatRestoreDirectoryProbe.reachable(path, now: { start.addingTimeInterval(31) }) { _ in true })
    }

    func testOpenSucceedsJustBeforeDeadline() {
        XCTAssertTrue(FloatRestoreDirectoryProbe.reachable("/example/near-deadline", timeout: 1.0) { _ in
            Thread.sleep(forTimeInterval: 0.9)
            return true
        })
    }

    func testDefaultOpenAcceptsDirectory() {
        XCTAssertTrue(FloatRestoreDirectoryProbe.reachable(FileManager.default.temporaryDirectory.path))
    }

    func testDefaultOpenRejectsMissingPath() {
        XCTAssertFalse(FloatRestoreDirectoryProbe.reachable(temporaryFileURL.path))
    }

    func testDefaultOpenRejectsRegularFile() throws {
        let file = temporaryFileURL
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        XCTAssertFalse(FloatRestoreDirectoryProbe.reachable(file.path))
    }

    private var temporaryFileURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("restore-probe-\(UUID().uuidString)")
    }
}
