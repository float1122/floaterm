import Darwin
import Dispatch
import Foundation
import os

enum FloatRestoreDirectoryProbe {
    private static let logger = Logger(subsystem: "do.float.term", category: "restore")
    private static let retryInterval: TimeInterval = 30
    private static let timedOut = OSAllocatedUnfairLock(initialState: [String: Date]())

    static func unreachableDirectory(
        _ directory: String?,
        reachable: (String) -> Bool = { FloatRestoreDirectoryProbe.reachable($0) }
    ) -> String? {
        guard let directory, !directory.isEmpty, !reachable(directory) else { return nil }
        return directory
    }

    static func restoredConfiguration(
        _ config: Ghostty.SurfaceConfiguration,
        probeFellBack: Bool,
        hasLaunch: Bool
    ) -> Ghostty.SurfaceConfiguration {
        guard probeFellBack && hasLaunch else { return config }
        var config = config
        config.initialInput = nil
        // Non-Claude clients regenerate shell input from clientCommand when the surface is created.
        config.clientCommand = nil
        return config
    }

    static func reachable(
        _ path: String,
        timeout: TimeInterval = 1.0,
        open: @escaping (String) -> Bool = defaultOpen
    ) -> Bool {
        reachable(path, timeout: timeout, now: Date.init, open: open)
    }

    static func reachable(
        _ path: String,
        timeout: TimeInterval = 1.0,
        now: () -> Date,
        open: @escaping (String) -> Bool = defaultOpen
    ) -> Bool {
        // Panes sharing a recently timed-out directory can skip another wait.
        let requestedAt = now()
        let recentlyTimedOut = timedOut.withLock { entries in
            guard let timedOutAt = entries[path] else { return false }
            guard requestedAt.timeIntervalSince(timedOutAt) > retryInterval else { return true }
            entries[path] = nil
            return false
        }
        guard !recentlyTimedOut else { return false }
        let queue = DispatchQueue(label: "do.float.term.restore.directory", qos: .userInitiated, attributes: .concurrent)
        let finished = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock(initialState: false)
        let deadline = DispatchTime.now() + timeout

        // Opening a directory can block on a privacy prompt or a stalled volume.
        queue.async(execute: DispatchWorkItem {
            let reachable = open(path)
            result.withLock { $0 = reachable }
            finished.signal()
        })

        guard finished.wait(timeout: deadline) == .success else {
            let timedOutAt = now()
            timedOut.withLock { $0[path] = timedOutAt }
            let name = (path as NSString).lastPathComponent
            logger.warning("Restored working directory probe timed out: \(name, privacy: .private)")
            return false
        }
        return result.withLock { $0 }
    }

    private static func defaultOpen(_ path: String) -> Bool {
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return false }
        Darwin.close(fd)
        return true
    }
}
