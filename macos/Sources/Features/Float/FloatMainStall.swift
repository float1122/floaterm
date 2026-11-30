import AppKit
import Darwin
import OSLog

/// Pure rules for a stalled main thread. The main thread once stood still for 16 minutes under
/// memory pressure and moved again the moment WebKit gave up on the browser panes' GPU process
/// (GPUProcessProxy::didBecomeUnresponsive). The control socket queued tool calls meanwhile and ran them late.
enum FloatMainStallRules {
    /// A stall this long is sampled once (main thread stack, for the cause).
    static let sampleAfter: TimeInterval = 20
    /// A stall this long ends our WebKit GPU process, as WebKit itself did after 16 minutes; WebKit starts a new one.
    static let recoverAfter: TimeInterval = 60
    /// A control request the main thread has not started by then is answered busy and dropped.
    static let busyReplyAfter: TimeInterval = 20

    enum Action: Equatable {
        case none
        case sample
        case recover
    }

    static func action(stalledFor: TimeInterval, sampled: Bool, recovered: Bool) -> Action {
        if stalledFor >= recoverAfter, !recovered { return .recover }
        if stalledFor >= sampleAfter, !sampled { return .sample }
        return .none
    }

    struct Process: Equatable {
        let pid: Int32
        let path: String
        /// The process macOS holds responsible (an XPC service's host app).
        let responsible: Int32
    }

    /// WebKit GPU processes that serve this app (not Safari's or another app's).
    static func gpuProcesses(_ processes: [Process], ownPID: Int32) -> [Int32] {
        processes.filter { $0.responsible == ownPID && $0.pid != ownPID && $0.path.hasSuffix("/com.apple.WebKit.GPU") }
            .map(\.pid)
    }

    static func busyMessage(waited: TimeInterval) -> String {
        "Floaterm이 바빠 (메인 스레드가 \(Int(waited))초째 응답 없음). 요청은 실행하지 않았어. 잠시 뒤 다시 해."
    }
}

/// One control request: the main thread starts it, or the busy reply expires it — never both.
final class FloatControlTicket {
    private let lock = NSLock()
    private var settled = false

    /// True when the main thread may run the request.
    func start() -> Bool { settle() }

    /// True when the request is to be answered busy (the main thread never started it).
    func expire() -> Bool { settle() }

    private func settle() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !settled else { return false }
        settled = true
        return true
    }
}

/// Watches the main thread from a background queue. A stall is sampled (/usr/bin/sample) and, past
/// `recoverAfter`, our WebKit GPU process is ended; the main_thread_stall event is written once it moves again.
final class FloatMainStallWatchdog {
    static let shared = FloatMainStallWatchdog()

    private static let logger = Logger(subsystem: "do.float.term", category: "stall")
    private static let tick: TimeInterval = 2
    private let queue = DispatchQueue(label: "do.float.term.stall")
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    /// When the outstanding ping was posted to the main queue (nil = answered).
    private var pingSince: Date?
    private var sampled: String?
    private var sampledAt = false
    private var killed: [Int32] = []
    private var recovered = false

    func start() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.tick, repeating: Self.tick)
        timer.setEventHandler { [weak self] in self?.check() }
        timer.resume()
        self.timer = timer
    }

    private func check() {
        let now = Date()
        lock.lock()
        guard let since = pingSince else {
            pingSince = now
            lock.unlock()
            DispatchQueue.main.async { [weak self] in self?.answered() }
            return
        }
        let action = FloatMainStallRules.action(stalledFor: now.timeIntervalSince(since), sampled: sampledAt, recovered: recovered)
        if action == .sample { sampledAt = true }
        if action == .recover { recovered = true }
        lock.unlock()

        switch action {
        case .none:
            return
        case .sample:
            let path = Self.sample()
            lock.lock()
            sampled = path
            lock.unlock()
        case .recover:
            let pids = Self.endGPUProcesses()
            lock.lock()
            killed = pids
            lock.unlock()
        }
    }

    /// Main thread: the ping got through. A stall worth noting is written as an event.
    private func answered() {
        let now = Date()
        lock.lock()
        let since = pingSince
        let path = sampled
        let pids = killed
        pingSince = nil
        sampled = nil
        sampledAt = false
        killed = []
        recovered = false
        lock.unlock()
        guard let since else { return }
        let seconds = now.timeIntervalSince(since)
        guard seconds >= FloatMainStallRules.sampleAfter else { return }
        Self.logger.error("main thread stalled \(Int(seconds), privacy: .public)s, ended GPU \(pids, privacy: .public)")
        var fields: [String: Any] = ["seconds": Int(seconds), "endedGPU": pids.map(Int.init)]
        if let path { fields["sample"] = path }
        FloatEvents.record("main_thread_stall", paneID: "", fields: fields)
    }

    /// Three seconds of /usr/bin/sample of this process (main thread stack included). nil when it failed.
    private static func sample() -> String? {
        let dir = FloatPaths.supportDirectory.appendingPathComponent("stalls", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("stall-\(Int(Date().timeIntervalSince1970)).txt")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        process.arguments = [String(getpid()), "3", "-file", file.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            logger.error("stall sample failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        return FileManager.default.fileExists(atPath: file.path) ? file.path : nil
    }

    /// Ends the WebKit GPU processes this app is responsible for. WebKit starts a new one on demand.
    private static func endGPUProcesses() -> [Int32] {
        guard let responsible = responsibleLookup else {
            logger.error("stall recovery unavailable: no responsibility lookup")
            return []
        }
        let pids = FloatMainStallRules.gpuProcesses(allProcesses(responsible: responsible), ownPID: getpid())
        for pid in pids { kill(pid, SIGKILL) }
        return pids
    }

    private typealias ResponsibleFunction = @convention(c) (Int32) -> Int32

    /// responsibility_get_pid_responsible_for_pid (libsystem, not in the SDK headers).
    private static let responsibleLookup: ResponsibleFunction? = {
        guard let handle = dlopen(nil, RTLD_NOW),
              let symbol = dlsym(handle, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleFunction.self)
    }()

    private static func allProcesses(responsible: ResponsibleFunction) -> [FloatMainStallRules.Process] {
        let capacity = Int(proc_listallpids(nil, 0)) + 64
        guard capacity > 64 else { return [] }
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        return pids.prefix(max(0, count)).compactMap { pid in
            guard pid > 0, proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
            return .init(pid: pid, path: String(cString: buffer), responsible: responsible(pid))
        }
    }
}
