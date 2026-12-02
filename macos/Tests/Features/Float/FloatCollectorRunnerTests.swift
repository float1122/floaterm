import Foundation
import Testing
@testable import Ghostty

// The shared collector runner (practice.d, lists.d). Fake scripts only, in temp folders.

struct FloatCollectorRunnerTests {
    private func folder() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("runner-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A private (700) folder under `root`.
    private func collectors(_ root: URL) throws -> URL {
        let dir = root.appendingPathComponent("collectors", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        return dir
    }

    @discardableResult
    private func script(_ dir: URL, _ name: String, _ body: String, mode: mode_t = 0o700) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
        chmod(url.path, mode)
        return url
    }

    @Test func timeoutKillsTheWholeProcessGroup() throws {
        let root = folder()
        let dir = try collectors(root)
        let pidFile = root.appendingPathComponent("child.pid")
        // A child in the background (same process group), then the collector itself hangs.
        let exe = try script(dir, "hangs", "sleep 30 &\necho $! > '\(pidFile.path)'\nsleep 30")
        let started = Date()
        let output = FloatCollectorRunner.run(exe, in: dir, timeout: 3, maxOutput: 4096)
        #expect(output == nil)
        #expect(Date().timeIntervalSince(started) < 8)
        let childPID = try #require(pid_t(String(decoding: try Data(contentsOf: pidFile), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        // The orphaned child is gone once the group was killed (give launchd a moment to reap it).
        var alive = true
        for _ in 0..<40 {
            if kill(childPID, 0) != 0 && errno == ESRCH { alive = false; break }
            usleep(50_000)
        }
        #expect(!alive)
    }

    @Test func runnerPassesOutputAndRefusesNonZeroExit() throws {
        let root = folder()
        let dir = try collectors(root)
        let ok = try script(dir, "ok", "echo hello")
        #expect(FloatCollectorRunner.run(ok, in: dir, timeout: 5, maxOutput: 4096) == Data("hello\n".utf8))
        let bad = try script(dir, "bad", "echo hello\nexit 2")
        #expect(FloatCollectorRunner.run(bad, in: dir, timeout: 5, maxOutput: 4096) == nil)
        let loud = try script(dir, "loud", "yes hello | head -c 100000")
        #expect(FloatCollectorRunner.run(loud, in: dir, timeout: 5, maxOutput: 4096) == nil)
    }

    @Test func practiceCollectorUsesTheSharedRules() throws {
        let root = folder()
        let dir = try collectors(root)
        let exe = try script(dir, "x", "echo hi", mode: 0o722)
        #expect((try? FloatPracticeCollector.runnable(exe).get()) == nil)
        #expect((try? FloatCollectorRunner.runnable(exe).get()) == nil)
        chmod(exe.path, 0o700)
        #expect((try? FloatPracticeCollector.runnable(exe).get()) == exe)
        #expect(FloatPracticeCollector.folderIsPrivate(dir) == FloatCollectorRunner.folderIsPrivate(dir))
    }
}
