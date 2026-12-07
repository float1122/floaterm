import Foundation

/// Per-app request limits of the local API: token buckets (normal and dangerous calls), concurrent requests,
/// concurrent event streams. Thread-safe; time comes in from the caller.
final class FloatAPIRateLimiter {
    struct Bucket {
        var tokens: Double
        var at: Date
    }

    struct Rule {
        var perSecond: Double
        var burst: Double
    }

    static let normal = Rule(perSecond: 20, burst: 40)
    static let dangerous = Rule(perSecond: 2, burst: 4)
    static let maxConcurrent = 4
    static let maxStreams = 2

    private let lock = NSLock()
    private var buckets: [String: Bucket] = [:]
    private var inFlight: [String: Int] = [:]
    private var streams: [String: Int] = [:]
    let normal: Rule
    let dangerous: Rule
    let maxConcurrent: Int
    let maxStreams: Int

    init(normal: Rule = FloatAPIRateLimiter.normal, dangerous: Rule = FloatAPIRateLimiter.dangerous,
         maxConcurrent: Int = FloatAPIRateLimiter.maxConcurrent, maxStreams: Int = FloatAPIRateLimiter.maxStreams) {
        self.normal = normal
        self.dangerous = dangerous
        self.maxConcurrent = maxConcurrent
        self.maxStreams = maxStreams
    }

    /// Takes one token from the app's bucket (the dangerous bucket also drains the normal one).
    func take(app: String, dangerous isDangerous: Bool, now: Date) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard peek(key: app + "|n", rule: normal, now: now) >= 1 else { return false }
        if isDangerous {
            guard peek(key: app + "|d", rule: dangerous, now: now) >= 1 else { return false }
            spend(key: app + "|d", rule: dangerous, now: now)
        }
        spend(key: app + "|n", rule: normal, now: now)
        return true
    }

    private func peek(key: String, rule: Rule, now: Date) -> Double {
        guard let bucket = buckets[key] else { return rule.burst }
        return min(rule.burst, bucket.tokens + max(0, now.timeIntervalSince(bucket.at)) * rule.perSecond)
    }

    private func spend(key: String, rule: Rule, now: Date) {
        buckets[key] = Bucket(tokens: peek(key: key, rule: rule, now: now) - 1, at: now)
    }

    /// A request slot; pair with `leave`.
    func enter(app: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard inFlight[app, default: 0] < maxConcurrent else { return false }
        inFlight[app, default: 0] += 1
        return true
    }

    func leave(app: String) {
        lock.lock()
        defer { lock.unlock() }
        inFlight[app] = max(0, inFlight[app, default: 0] - 1)
    }

    func openStream(app: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard streams[app, default: 0] < maxStreams else { return false }
        streams[app, default: 0] += 1
        return true
    }

    func closeStream(app: String) {
        lock.lock()
        defer { lock.unlock() }
        streams[app] = max(0, streams[app, default: 0] - 1)
    }
}

/// Failed tokens slow the caller down, never lock anyone out: a valid token always passes (it is checked first,
/// and this class is only asked after a failure). Each failure is answered after a delay that grows with the
/// recent failures for the claimed app id, plus a smaller one for all failures together, both capped. So a
/// program spraying bad tokens cannot stop the real app from working. Thread-safe.
final class FloatAPIAuthThrottle {
    static let window: TimeInterval = 5 * 60
    /// Delay per recent failure for one claimed id, and its cap.
    static let stepPerKey: TimeInterval = 0.25
    static let capPerKey: TimeInterval = 5
    /// Global failures past `globalFree` add `stepGlobal` each, up to `capGlobal`.
    static let globalFree = 20
    static let stepGlobal: TimeInterval = 0.05
    static let capGlobal: TimeInterval = 3
    static let globalKey = "*"

    private let lock = NSLock()
    private var failures: [String: [Date]] = [:]

    init() {}

    /// Counts one failure for `key` (a claimed app id, or "?" when there is none) and returns how long to wait
    /// before answering it.
    func fail(_ key: String, now: Date) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        var counts: [String: Int] = [:]
        for name in [key, Self.globalKey] {
            var list = (failures[name] ?? []).filter { now.timeIntervalSince($0) < Self.window }
            list.append(now)
            // Bounded memory: only the recent tail matters for the delay.
            if list.count > 1000 { list.removeFirst(list.count - 1000) }
            failures[name] = list
            counts[name] = list.count
        }
        // Old keys go once in a while so the table does not grow without end.
        if failures.count > 4096 {
            failures = failures.filter { $0.value.last.map { now.timeIntervalSince($0) < Self.window } ?? false }
        }
        return Self.delay(keyFailures: counts[key] ?? 1, globalFailures: counts[Self.globalKey] ?? 1)
    }

    /// Pure: the delay for this many recent failures (including the current one).
    static func delay(keyFailures: Int, globalFailures: Int) -> TimeInterval {
        let perKey = min(capPerKey, Double(max(0, keyFailures - 1)) * stepPerKey)
        let global = min(capGlobal, Double(max(0, globalFailures - globalFree)) * stepGlobal)
        return perKey + global
    }
}

/// Connection slots of one API transport (TCP and api.sock each have their own): a small pool for connections
/// not yet authenticated (which may be tarpitted) and a reserved pool that only requests with a valid token move
/// into. When the first pool is full, one of its connections is cut to make room, so connections held open
/// without a request cannot lock a real app out. The one cut comes from the peer holding the most pre-auth
/// slots (api.sock knows each peer's process; TCP peers all count as one), and within it a connection that has
/// not sent a byte yet goes before one that has, oldest first: a process opening connections in a loop cuts its
/// own, not another app's request in flight (review M-A1). Thread-safe.
final class FloatAPIConnectionSlots {
    static let preAuth = 16
    static let authenticated = 16

    /// One admitted connection.
    struct Ticket: Hashable {
        fileprivate let id: UInt64
    }

    private struct Waiting {
        let id: UInt64
        let peer: String
        var started: Bool
        let cut: () -> Void
    }

    private let lock = NSLock()
    private var next: UInt64 = 0
    /// Pre-auth connections, oldest first, each with its peer and how to cut it.
    private var waiting: [Waiting] = []
    private var trusted: Set<UInt64> = []
    let preAuthLimit: Int
    let authenticatedLimit: Int

    init(preAuth: Int = FloatAPIConnectionSlots.preAuth, authenticated: Int = FloatAPIConnectionSlots.authenticated) {
        preAuthLimit = preAuth
        authenticatedLimit = authenticated
    }

    /// A new connection from `peer`, always admitted: when the pre-auth pool is full, one pre-auth connection is
    /// cut (`victim`). `cut` runs under the lock, so its socket is still open: the listener closes a socket only
    /// after `leave`.
    func enter(peer: String = "", cut: @escaping () -> Void) -> Ticket {
        lock.lock()
        defer { lock.unlock() }
        while waiting.count >= max(1, preAuthLimit), let index = Self.victim(waiting.map { ($0.peer, $0.started) }) {
            waiting.remove(at: index).cut()
        }
        next += 1
        waiting.append(Waiting(id: next, peer: peer, started: false, cut: cut))
        return Ticket(id: next)
    }

    /// Pure: which pre-auth connection (index into `entries`, oldest first) to cut. The peer with the most
    /// entries (on a tie, the one whose first entry is oldest); within it the oldest that has not started, else
    /// its oldest. nil for none.
    static func victim(_ entries: [(peer: String, started: Bool)]) -> Int? {
        guard !entries.isEmpty else { return nil }
        var counts: [String: Int] = [:]
        for entry in entries { counts[entry.peer, default: 0] += 1 }
        let most = counts.values.max() ?? 0
        guard let first = entries.firstIndex(where: { counts[$0.peer] == most }) else { return nil }
        let peer = entries[first].peer
        return entries.indices.first { entries[$0].peer == peer && !entries[$0].started } ?? first
    }

    /// The connection sent its first byte: it is cut only after its peer's silent ones.
    func started(_ ticket: Ticket) {
        lock.lock()
        defer { lock.unlock() }
        if let index = waiting.firstIndex(where: { $0.id == ticket.id }) { waiting[index].started = true }
    }

    /// The connection's request carries a valid token: it leaves the pre-auth pool for the reserved one.
    /// False when the reserved pool is full (the connection keeps its pre-auth slot) or it was already cut.
    func promote(_ ticket: Ticket) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard trusted.count < authenticatedLimit, let index = waiting.firstIndex(where: { $0.id == ticket.id }) else { return false }
        waiting.remove(at: index)
        trusted.insert(ticket.id)
        return true
    }

    /// The connection is done (call before closing its socket).
    func leave(_ ticket: Ticket) {
        lock.lock()
        defer { lock.unlock() }
        if trusted.remove(ticket.id) == nil { waiting.removeAll { $0.id == ticket.id } }
    }

    var counts: (preAuth: Int, authenticated: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (waiting.count, trusted.count)
    }
}

/// How long the listener holds a connection open for one tool's answer: a fixed cap per tool, never taken from
/// the request body, plus the owner question (when the call asks) and some slack. A caller cannot make a cheap
/// call hold a connection slot for minutes by sending a large timeout_ms.
enum FloatAPITimeouts {
    /// Seconds a tool may take to answer; tools not listed get `defaultCap`. client_exec_start only starts a job
    /// (its own timeout_seconds bounds the job, not this connection).
    static let caps: [String: TimeInterval] = [
        "remote_send": 120, "remote_wake": 60, "remote_replies": 60, "remote_cdp": 60, "hosts_list": 60,
        "peer_send": 60, "peer_reply": 60, "peer_invite": 60, "peer_join": 60, "peer_confirm": 60,
        "pane_resume": 60, "preset_launch": 60, "sessions_restore_all": 60, "lists_all": 60, "list_get": 60,
        "rpg_sheet": 60, "rpg_quests": 60,
    ]
    static let defaultCap: TimeInterval = 30
    static let slack: TimeInterval = 15

    static func cap(_ tool: String) -> TimeInterval { caps[tool] ?? defaultCap }

    /// Pure. `asks`: the call may wait for the owner first.
    static func connectionWait(tool: String, asks: Bool, askTimeout: TimeInterval) -> TimeInterval {
        cap(tool) + (asks ? askTimeout : 0) + slack
    }
}
