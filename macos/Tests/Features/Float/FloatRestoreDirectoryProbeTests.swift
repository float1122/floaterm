import Foundation
import XCTest
@testable import Ghostty

final class FloatRestoreDirectoryProbeTests: XCTestCase {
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
