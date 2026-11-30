import Foundation

/// A scheduled update waits for idle panes, and with many panes there is hardly ever a moment when none
/// runs (5-7 busy panes could keep an update waiting). With `allowQuietRunning`, after the update has
/// waited `waitBeforeQuiet`, a running pane counts as safe to restart when it is quiet: no subagent, no
/// tool call in flight (the hook's PreToolUse/PostToolUse marks), and no child process started after the
/// session's own start-up (a background build, deploy or git). Children that left the tree (nohup after
/// their shell exited) are not seen. A question stays busy: the owner's answer
/// is pending. Its turn is cut and resumed by FloatUpdateResume's nudge. Pure rules here; `quietPanes`
/// reads the usage folder and the process table.
enum FloatQuietRunning {
    static let waitBeforeQuiet: TimeInterval = 20 * 60
    /// MCP servers start with the session; children younger than this after Claude started are those.
    static let startupGraceMicros: Int64 = 120 * 1_000_000
    /// The quiet panes are checked again this long before the restart, to catch a call that just began.
    static let rescanDelay: TimeInterval = 2

    /// The hook's `<pane>.toolflight`: "<open calls> <epoch of the last PreToolUse> <epoch>".
    struct Flight: Equatable {
        let openCalls: Int
        let lastStart: Int64

        static func parse(_ text: String?) -> Flight? {
            let fields = (text ?? "").split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, let open = Int(fields[0]), let last = Int64(fields[1]) else { return nil }
            return Flight(openCalls: open, lastStart: last)
        }
    }

    /// No call open, and a call started since this Claude began: proof the session runs the hook that marks
    /// every tool. A session started before the upgrade only marks questions and subagents, so it never counts.
    static func noToolInFlight(_ flight: Flight?, claudeStartSeconds: Int64) -> Bool {
        guard let flight else { return false }
        return flight.openCalls == 0 && flight.lastStart >= claudeStartSeconds
    }

    static func isQuiet(phase: FloatPaneState.Phase?, subagents: Int, noToolInFlight: Bool, laterChildren: Int) -> Bool {
        phase == .running && subagents == 0 && noToolInFlight && laterChildren == 0
    }

    /// Children Claude Code starts on its own mid-session and keeps while the session lives: caffeinate
    /// during a turn, a language server once a file of its language is read. They are no work of the pane.
    static func isSessionHelper(_ candidate: FloatProcessCandidate) -> Bool {
        let name = (candidate.args.execPath as NSString).lastPathComponent
        return name == "caffeinate" || name.hasSuffix("-lsp") || name.hasSuffix("language-server")
    }

    /// Descendants of `claudePID` that started more than the start-up grace after Claude itself
    /// (zombies and Claude's own helpers, with their trees, left out).
    static func laterChildren(claudePID: Int32, claudeStart: Int64, candidates: [FloatProcessCandidate]) -> Int {
        var children: [Int32: [FloatProcessCandidate]] = [:]
        for candidate in candidates { children[candidate.parentPID, default: []].append(candidate) }
        var count = 0
        var queue = children[claudePID] ?? []
        var seen: Set<Int32> = [claudePID]
        while let next = queue.popLast() {
            guard seen.insert(next.pid).inserted, !isSessionHelper(next) else { continue }
            if !next.isZombie, let start = next.startTime, start > claudeStart + startupGraceMicros { count += 1 }
            queue.append(contentsOf: children[next.pid] ?? [])
        }
        return count
    }

    /// The busy panes that still block the restart. Quiet ones drop out only when allowed and the wait is long enough.
    static func blocking(busy: [String], quiet: Set<String>, allowed: Bool, waited: TimeInterval) -> [String] {
        guard allowed, waited >= waitBeforeQuiet else { return busy }
        return busy.filter { !quiet.contains($0.uppercased()) }
    }

    /// Quiet panes (uppercase) among `paneIDs`. Reads the process table once: call off the main thread,
    /// with `phases` and `subagents` read on the main thread before.
    static func quietPanes(_ paneIDs: [String], phases: [String: FloatPaneState.Phase], subagents: [String: Int]) -> Set<String> {
        let candidates = FloatProcessTable.candidates()
        var quiet: Set<String> = []
        for paneID in paneIDs {
            let text = try? String(contentsOf: FloatPaths.usageDirectory.appendingPathComponent("\(paneID).toolflight"),
                                   encoding: .utf8)
            let root = FloatPaneRoots.shared.root(for: paneID)
            let pids = FloatClaudeMatch.claudePIDs(paneID: paneID, root: root, in: candidates)
            guard pids.count == 1, let pid = pids.first,
                  let start = candidates.first(where: { $0.pid == pid })?.startTime else { continue }
            let later = laterChildren(claudePID: pid, claudeStart: start, candidates: candidates)
            if isQuiet(phase: phases[paneID], subagents: subagents[paneID] ?? 0,
                       noToolInFlight: noToolInFlight(Flight.parse(text), claudeStartSeconds: start / 1_000_000),
                       laterChildren: later) {
                quiet.insert(paneID.uppercased())
            }
        }
        return quiet
    }
}
