import Combine
import Foundation
import OSLog

/// Token burn per pane, read from Claude Code's own transcript (`usage` of each assistant message).
/// No model is called: only local JSONL files are read, so measuring costs no tokens.
enum FloatTokenBurn {
    /// Cache reads are cheap next to fresh input; they count at this weight.
    static let cacheReadWeight = 0.1
    /// After a session (re)starts, a resumed conversation rebuilds its whole prompt cache on the new login.
    /// Cache writes this soon after `switch_completed` / `session_started` count like cache reads, so a move
    /// cannot make an idle pane look busy and earn it the next move.
    static let warmUpWindow: TimeInterval = 600
    /// Only the transcript tail is read (the last hour fits well inside it).
    static let tailBytes = 8 * 1024 * 1024

    /// Pure: whether `date` falls within `warmUpWindow` after one of `warmUps`.
    static func isWarmingUp(_ date: Date, warmUps: [Date]) -> Bool {
        warmUps.contains { date >= $0 && date < $0.addingTimeInterval(warmUpWindow) }
    }

    /// Pure: weighted tokens of assistant messages at or after `since` in JSONL `data`.
    /// A message split over several lines (same message id) is counted once.
    /// `warmUps`: when the pane's session (re)started; cache writes just after them weigh `cacheReadWeight`.
    static func tokens(inJSONL data: Data, since: Date, warmUps: [Date] = []) -> Int {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        var byMessage: [String: Double] = [:]
        var anonymous = 0.0
        let marker = Data("\"usage\"".utf8)
        for line in data.split(separator: UInt8(ascii: "\n")) {
            // Most lines (tool output, user turns) carry no usage: skip them before parsing.
            guard line.range(of: marker) != nil,
                  let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  object["type"] as? String == "assistant",
                  let stamp = object["timestamp"] as? String,
                  let date = iso.date(from: stamp) ?? plain.date(from: stamp), date >= since,
                  let message = object["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any] else { continue }
            func count(_ key: String) -> Double { (usage[key] as? NSNumber)?.doubleValue ?? 0 }
            let cacheWriteWeight = isWarmingUp(date, warmUps: warmUps) ? cacheReadWeight : 1
            let weighted = count("input_tokens") + count("output_tokens")
                + count("cache_creation_input_tokens") * cacheWriteWeight
                + count("cache_read_input_tokens") * cacheReadWeight
            if let id = message["id"] as? String { byMessage[id] = weighted } else { anonymous += weighted }
        }
        return Int((byMessage.values.reduce(0, +) + anonymous).rounded())
    }

    /// Pure: each pane's burn relative to the average burning pane (1 = average). Panes with no burn
    /// known are absent (callers count them as 1); idle panes with zero burn weigh a little.
    static func weights(_ tokens: [String: Int]) -> [String: Double] {
        let burning = tokens.values.filter { $0 > 0 }
        guard !burning.isEmpty else { return [:] }
        let mean = Double(burning.reduce(0, +)) / Double(burning.count)
        return tokens.mapValues { max(Double($0) / mean, 0.1) }
    }

    /// Pure: the pane with the most burn among `paneIDs` (unknown burn = 0); ties keep the first by ID.
    static func heaviest(_ paneIDs: [String], burn: [String: Int]) -> String? {
        paneIDs.sorted().max { (burn[$0] ?? 0) < (burn[$1] ?? 0) }
    }

    /// `<configDirectory>/projects/*/<session>.jsonl`, nil when not found.
    static func transcript(sessionID: String, configDirectory: String, fm: FileManager = .default) -> URL? {
        guard let sid = FloatPaneResume.sessionID(sessionID) else { return nil }
        let projects = URL(fileURLWithPath: configDirectory).appendingPathComponent("projects")
        guard let names = try? fm.contentsOfDirectory(atPath: projects.path) else { return nil }
        for name in names {
            let file = projects.appendingPathComponent(name).appendingPathComponent(sid + ".jsonl")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue { return file }
        }
        return nil
    }

    /// The last `bytes` of a file (from a line start).
    static func tail(of file: URL, bytes: Int = tailBytes) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
        try? handle.seek(toOffset: start)
        guard var data = try? handle.readToEnd() else { return nil }
        if start > 0, let newline = data.firstIndex(of: UInt8(ascii: "\n")) { data = data.suffix(from: newline + 1) }
        return data
    }
}

/// Measures each pane's tokens over the last hour, once a minute, off the main thread.
final class FloatTokenBurnMonitor: ObservableObject {
    static let shared = FloatTokenBurnMonitor()
    static let tick: TimeInterval = 60
    static let window: TimeInterval = 3600

    private static let logger = Logger(subsystem: "do.float.term", category: "burn")

    /// Pane ID → weighted tokens over the last hour. Main thread only.
    @Published private(set) var tokens1h: [String: Int] = [:]

    /// Pane ID → when its session last (re)started within the window. Main thread only.
    private var warmUps: [String: [Date]] = [:]

    private var timer: Timer?
    private var scanning = false
    private let queue = DispatchQueue(label: "do.float.term.burn", qos: .utility)

    func start() {
        guard timer == nil else { return }
        scan()
        // Pane statuses arrive just after launch; measure again soon instead of a minute later.
        for delay in [5.0, 20.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.scan() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in self?.scan() }
    }

    /// A pane's session just (re)started (`switch_completed`, `session_started`): its next cache writes are a warm-up.
    func noteWarmUp(paneID: String, at date: Date = Date()) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.noteWarmUp(paneID: paneID, at: date) }
            return
        }
        let since = date.addingTimeInterval(-Self.window - FloatTokenBurn.warmUpWindow)
        warmUps[paneID] = (warmUps[paneID] ?? []).filter { $0 >= since } + [date]
    }

    private func scan() {
        guard !scanning else { return }
        let home = NSHomeDirectory() + "/.claude"
        let warmUps = warmUps
        let panes = FloatUsageMonitor.shared.byPane.compactMap { id, status -> (String, String, String)? in
            guard let sid = status.sessionID else { return nil }
            return (id, sid, status.configDirectory.isEmpty ? home : status.configDirectory)
        }
        scanning = true
        queue.async {
            let since = Date().addingTimeInterval(-Self.window)
            var result: [String: Int] = [:]
            for (paneID, sid, config) in panes {
                guard let file = FloatTokenBurn.transcript(sessionID: sid, configDirectory: config),
                      let data = FloatTokenBurn.tail(of: file) else { continue }
                result[paneID] = FloatTokenBurn.tokens(inJSONL: data, since: since, warmUps: warmUps[paneID] ?? [])
            }
            DispatchQueue.main.async {
                self.scanning = false
                self.tokens1h = result
                Self.logger.debug("burn scan panes=\(result.count, privacy: .public)")
            }
        }
    }
}
