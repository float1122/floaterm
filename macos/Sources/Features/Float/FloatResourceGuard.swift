import AppKit
import Foundation
import OSLog

/// System memory pressure as the kernel reports it.
enum FloatPressureLevel: String, Equatable {
    case normal
    case warning
    case critical
}

/// Pure rules for the memory and disk guard. Nothing here kills a process.
enum FloatResourcePolicy {
    /// Pressure notifications: one per level change, at most one per 10 minutes.
    /// An escalation to critical is never held back.
    static let pressureInterval: TimeInterval = 10 * 60
    /// Disk notifications at most once an hour while the disk stays low.
    static let diskInterval: TimeInterval = 60 * 60
    static let diskWarnBytes: Int64 = 20 * 1_000_000_000
    static let diskCheckInterval: TimeInterval = 5 * 60
    static let topProcessCount = 5

    static func shouldNotifyPressure(previous: FloatPressureLevel, current: FloatPressureLevel, lastPosted: Date?, now: Date) -> Bool {
        guard current != .normal, current != previous else { return false }
        if current == .critical, previous != .critical { return true }
        guard let lastPosted else { return true }
        return now.timeIntervalSince(lastPosted) >= pressureInterval
    }

    static func shouldNotifyDisk(freeBytes: Int64, lastPosted: Date?, now: Date) -> Bool {
        guard freeBytes < diskWarnBytes else { return false }
        guard let lastPosted else { return true }
        return now.timeIntervalSince(lastPosted) >= diskInterval
    }

    /// Whole gigabytes, rounded down, for the disk message.
    static func wholeGigabytes(_ bytes: Int64) -> Int64 {
        max(0, bytes / 1_000_000_000)
    }

    static func gigabyteText(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
    }

    /// "name 1.2 GB, name 0.4 GB, ..." for the top processes.
    static func topProcessText(_ processes: [(name: String, bytes: UInt64)]) -> String {
        processes.prefix(topProcessCount).map { "\($0.name) \(gigabyteText($0.bytes))" }.joined(separator: ", ")
    }

    static func pressureMessage(_ level: FloatPressureLevel, top: String) -> (title: String, body: String) {
        let label = level == .critical ? "심각" : "경고"
        let body = top.isEmpty ? "메모리를 많이 쓰는 프로세스를 못 찾았어." : "메모리 많이 쓰는 순: \(top)"
        return ("🧠 메모리 압박 \(label)", body)
    }

    static func diskMessage(freeBytes: Int64) -> (title: String, body: String) {
        (
            "💾 디스크 부족",
            "디스크 남은 공간 \(wholeGigabytes(freeBytes))GB — 스왑 여유가 없어서 메모리 부족 시 맥이 멈출 수 있어"
        )
    }

    /// The pressure file is the handoff to float/build.sh: "<level> <epoch>".
    static func pressureFileText(_ level: FloatPressureLevel, at now: Date) -> String {
        "\(level.rawValue) \(Int(now.timeIntervalSince1970))\n"
    }
}

/// Watches memory pressure and free disk space. Notifies, closes idle
/// Claude-opened browsers under pressure, and writes the pressure file.
/// Main thread only.
final class FloatResourceGuard {
    static let shared = FloatResourceGuard()

    private static let logger = Logger(subsystem: "do.float.term", category: "resources")

    private var pressureSource: DispatchSourceMemoryPressure?
    private var diskTimer: Timer?
    private var level: FloatPressureLevel = .normal
    private var lastPressureNotice: Date?
    private var lastDiskNotice: Date?

    static var pressureFileURL: URL {
        FloatPaths.supportDirectory.appendingPathComponent("pressure")
    }

    func start() {
        guard pressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            self.handlePressure(source.data)
        }
        source.resume()
        pressureSource = source
        writePressureFile(.normal, at: Date())

        checkDisk()
        let timer = Timer(timeInterval: FloatResourcePolicy.diskCheckInterval, repeats: true) { [weak self] _ in self?.checkDisk() }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        diskTimer = timer
    }

    private func handlePressure(_ event: DispatchSource.MemoryPressureEvent) {
        let now = Date()
        let next: FloatPressureLevel
        if event.contains(.critical) {
            next = .critical
        } else if event.contains(.warning) {
            next = .warning
        } else {
            next = .normal
        }
        let previous = level
        level = next
        writePressureFile(next, at: now)
        Self.logger.notice("memory pressure \(previous.rawValue, privacy: .public) -> \(next.rawValue, privacy: .public)")
        guard next != .normal else { return }

        // Free what is safe to free right now: idle browsers Claude opened.
        let monitor = FloatUsageMonitor.shared
        let downloads = FloatDownloads.shared
        let store = FloatBrowserStore.shared
        let critical = next == .critical
        store.closeClaudeBrowsers { paneID in
            FloatBrowserLifecycle.shouldCloseUnderPressure(
                keepOpen: store.model(for: paneID)?.keepOpen ?? false,
                critical: critical,
                phase: monitor.states[paneID]?.phase,
                subagents: monitor.runningSubagents(paneID: paneID, now: now),
                downloadActive: downloads.hasActiveDownload(for: paneID))
        }

        guard FloatResourcePolicy.shouldNotifyPressure(previous: previous, current: next, lastPosted: lastPressureNotice, now: now) else { return }
        lastPressureNotice = now
        let top = Self.topProcessText()
        let message = FloatResourcePolicy.pressureMessage(next, top: top)
        FloatNotifier.postApp(id: "resource.pressure", title: message.title, body: message.body)
    }

    private func checkDisk() {
        let now = Date()
        guard let free = Self.freeBytesOnHome(), FloatResourcePolicy.shouldNotifyDisk(freeBytes: free, lastPosted: lastDiskNotice, now: now) else { return }
        lastDiskNotice = now
        let message = FloatResourcePolicy.diskMessage(freeBytes: free)
        FloatNotifier.postApp(id: "resource.disk", title: message.title, body: message.body)
    }

    /// Free space for important use on the home volume (what the system reports as usable).
    static func freeBytesOnHome() -> Int64? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// Top own-user processes by resident memory.
    static func topProcessText() -> String {
        let processes = FloatProcessTable.candidates().compactMap { candidate -> (name: String, bytes: UInt64)? in
            guard let bytes = FloatProcessTable.residentBytes(of: candidate.pid), bytes > 0 else { return nil }
            return (name: (candidate.args.execPath as NSString).lastPathComponent, bytes: bytes)
        }
        let sorted = processes.sorted { $0.bytes > $1.bytes }
        return FloatResourcePolicy.topProcessText(sorted)
    }

    private func writePressureFile(_ level: FloatPressureLevel, at now: Date) {
        let url = Self.pressureFileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FloatResourcePolicy.pressureFileText(level, at: now).write(to: url, atomically: true, encoding: .utf8)
    }
}
