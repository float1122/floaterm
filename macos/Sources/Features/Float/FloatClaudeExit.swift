import Darwin
import Foundation
import OSLog

/// Pure rules for ending a Claude process: SIGINT, then SIGTERM, then give up.
/// Never SIGKILL. Exit is judged by the process being gone, not by hook state.
enum FloatExitPlan {
    enum Signal: Hashable {
        case interrupt
        case terminate

        var number: Int32 {
            switch self {
            case .interrupt: SIGINT
            case .terminate: SIGTERM
            }
        }
    }

    enum Action: Equatable {
        case send(Signal)
        case wait
        case exited
        case giveUp
    }

    static let interruptGrace: TimeInterval = 2
    static let terminateGrace: TimeInterval = 3
    /// After the signals, Claude may still be shutting down (saving its session). Watch this long, no more signals.
    static let confirmWindow: TimeInterval = 60

    /// `sent` holds when each signal went out. `canTerminate` is false when there
    /// is no PID to signal (the Ctrl-C fallback), so the plan stops after SIGINT's grace.
    static func next(sent: [Signal: Date], alive: Bool, now: Date, canTerminate: Bool = true) -> Action {
        if !alive { return .exited }
        guard let interruptedAt = sent[.interrupt] else { return .send(.interrupt) }
        if let terminatedAt = sent[.terminate] {
            return now.timeIntervalSince(terminatedAt) >= terminateGrace ? .giveUp : .wait
        }
        guard now.timeIntervalSince(interruptedAt) >= interruptGrace else { return .wait }
        return canTerminate ? .send(.terminate) : .giveUp
    }

    /// After the signal grace ran out: only watch. `.exited` once gone, `.giveUp` when the window ends, else `.wait`.
    static func confirmation(alive: Bool, since giveUpAt: Date, now: Date) -> Action {
        if !alive { return .exited }
        return now.timeIntervalSince(giveUpAt) >= confirmWindow ? .giveUp : .wait
    }
}

enum FloatExitOutcome: Equatable {
    case exited
    case stillRunning
}

/// Runs the exit plan on a background queue. Completion is called on that queue.
enum FloatExitRunner {
    struct Target: Equatable {
        let pid: Int32
        let startTime: Int64
    }

    private static let logger = Logger(subsystem: "do.float.term", category: "switch")
    private static let pollInterval: TimeInterval = 0.1

    /// `alive` replaces the process check (fallback without PIDs). `settle` waits before the first check.
    static func run(
        targets: [Target],
        settle: TimeInterval = 0,
        initialSent: [FloatExitPlan.Signal: Date] = [:],
        canTerminate: Bool = true,
        alive: (() -> Bool)? = nil,
        completion: @escaping (FloatExitOutcome, Bool) -> Void
    ) {
        DispatchQueue.global(qos: .utility).async {
            if settle > 0 { Thread.sleep(forTimeInterval: settle) }
            var sent = initialSent
            var signalled = !initialSent.isEmpty
            var gaveUpAt: Date?
            while true {
                let isAlive = alive?() ?? targets.contains {
                    FloatProcessTable.isAlive(pid: $0.pid, startTime: $0.startTime)
                }
                let now = Date()
                if let since = gaveUpAt {
                    switch FloatExitPlan.confirmation(alive: isAlive, since: since, now: now) {
                    case .exited:
                        return completion(.exited, signalled)
                    case .giveUp:
                        logger.notice("claude still running \(Int(FloatExitPlan.confirmWindow), privacy: .public)s after SIGINT/SIGTERM; giving up")
                        return completion(.stillRunning, signalled)
                    case .wait, .send:
                        Thread.sleep(forTimeInterval: pollInterval)
                        continue
                    }
                }
                switch FloatExitPlan.next(sent: sent, alive: isAlive, now: now, canTerminate: canTerminate) {
                case .exited:
                    return completion(.exited, signalled)
                case .giveUp:
                    gaveUpAt = now
                    logger.notice("claude ignored SIGINT/SIGTERM; watching for exit before reporting failure")
                    Thread.sleep(forTimeInterval: pollInterval)
                case .wait:
                    Thread.sleep(forTimeInterval: pollInterval)
                case .send(let signal):
                    for target in targets where FloatProcessTable.isAlive(pid: target.pid, startTime: target.startTime) {
                        if kill(target.pid, signal.number) == 0 { signalled = true }
                    }
                    sent[signal] = Date()
                }
            }
        }
    }
}
