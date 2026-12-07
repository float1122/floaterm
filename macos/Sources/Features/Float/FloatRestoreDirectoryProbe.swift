import Darwin
import Dispatch
import Foundation
import os

enum FloatRestoreDirectoryProbe {
    private static let logger = Logger(subsystem: "do.float.term", category: "restore")
    private static let timedOut = OSAllocatedUnfairLock(initialState: Set<String>())

    static func reachable(
        _ path: String,
        timeout: TimeInterval = 1.0,
        open: @escaping (String) -> Bool = defaultOpen
    ) -> Bool {
        // Many restored panes often share one directory; a path that already timed out
        // is not waited on again, so launch stays bounded to one timeout per path.
        guard !timedOut.withLock({ $0.contains(path) }) else { return false }
        let queue = DispatchQueue(label: "do.float.term.restore.directory", qos: .userInitiated, attributes: .concurrent)
        let finished = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock(initialState: false)
        let deadline = DispatchTime.now() + timeout

        // Opening a directory can block on a privacy prompt or a stalled volume.
        queue.async(execute: DispatchWorkItem {
            let reachable = open(path)
            guard DispatchTime.now() <= deadline else { return }
            result.withLock { $0 = reachable }
            finished.signal()
        })

        guard finished.wait(timeout: deadline) == .success else {
            timedOut.withLock { _ = $0.insert(path) }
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
