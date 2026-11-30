import Foundation

/// Running subagents of one pane, counted from Claude Code's SubagentStart /
/// SubagentStop hooks. The bridge hook script keeps "<pane>.subagents" as
/// "<count> <epoch>"; this type holds the same rules so they can be unit-tested.
struct FloatSubagentCount: Equatable {
    /// A count that has not changed for this long after the main turn ended is
    /// assumed to come from a missed SubagentStop.
    static let staleAfter: TimeInterval = 30 * 60

    var count: Int
    /// Time of the last subagent event or session reset.
    var updatedAt: Date

    enum Event: Equatable {
        case start
        case stop
        /// SessionStart / SessionEnd: no subagent survives a session boundary.
        case sessionReset
        /// Stop / StopFailure: the main turn ended. Only a stale count is reset here.
        case mainTurnStopped
    }

    static let empty = FloatSubagentCount(count: 0, updatedAt: .distantPast)

    func applying(_ event: Event, at now: Date) -> FloatSubagentCount {
        switch event {
        case .start:
            return FloatSubagentCount(count: count + 1, updatedAt: now)
        case .stop:
            return FloatSubagentCount(count: max(0, count - 1), updatedAt: now)
        case .sessionReset:
            return FloatSubagentCount(count: 0, updatedAt: now)
        case .mainTurnStopped:
            guard count > 0, now.timeIntervalSince(updatedAt) > Self.staleAfter else { return self }
            return FloatSubagentCount(count: 0, updatedAt: updatedAt)
        }
    }

    /// Subagents the switch rules should respect. After the main turn has ended,
    /// a count that went stale counts as zero.
    func running(at now: Date, phase: FloatPaneState.Phase?) -> Int {
        guard count > 0 else { return 0 }
        let turnEnded = phase == .done || phase == .stopFailed || phase == .idle || phase == .off || phase == .crashed
        if turnEnded, now.timeIntervalSince(updatedAt) > Self.staleAfter { return 0 }
        return count
    }

    /// Format written by the hook script: "<count> <epoch>".
    static func parse(_ text: String) -> FloatSubagentCount? {
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\n" })
        guard parts.count >= 2, let count = Int(parts[0]), count >= 0, let epoch = Double(parts[1]) else { return nil }
        return FloatSubagentCount(count: count, updatedAt: Date(timeIntervalSince1970: epoch))
    }
}

/// A process as the classifier sees it. Built from FloatProcessTable.
struct FloatProcessNode: Equatable {
    let pid: Int32
    let name: String
    /// Full command line, joined with spaces.
    let commandLine: String
    /// nil when the start time could not be read.
    let startedAt: Date?
}

/// Best-effort detection of background shells started by Claude's Bash tool.
/// Unsure always means busy, so a switch never kills work it cannot see.
enum FloatBackgroundWork {
    /// Processes started this soon after Claude itself are its launch-time helpers
    /// (MCP servers, the persistent Bash shell), not background work.
    static let startGrace: TimeInterval = 10
    static let shellNames: Set<String> = ["bash", "zsh", "sh", "dash", "fish"]

    /// MCP servers and their launchers. Matched by name or by "mcp" in the command line.
    static func isMCPServer(_ node: FloatProcessNode) -> Bool {
        node.name == "floatterm-mcp" || node.commandLine.lowercased().contains("mcp")
    }

    /// A shell child of Claude that started after the grace period and runs
    /// something (a child that is not an MCP server) is background work.
    /// An idle persistent shell has no such child and is not busy.
    static func isBusyShell(_ shell: FloatProcessNode, children: [FloatProcessNode], claudeStartedAt: Date?) -> Bool {
        guard shellNames.contains(shell.name) else { return false }
        guard let claudeStartedAt, let startedAt = shell.startedAt else { return true }
        guard startedAt.timeIntervalSince(claudeStartedAt) > startGrace else { return false }
        return children.contains { !isMCPServer($0) }
    }

    /// True when any of the pane's Claude processes has background shells (or cannot be checked).
    static func paneHasBackgroundShells(paneID: String) -> Bool {
        let candidates = FloatProcessTable.candidates()
        let claudePIDs = FloatClaudeMatch.claudePIDs(paneID: paneID, in: candidates)
        return claudePIDs.contains { claudePID in
            let claudeStart = FloatProcessTable.startTime(of: claudePID).map(Self.date(fromMicroseconds:))
            let children = candidates.filter { $0.parentPID == claudePID }.map(Self.node(from:))
            return children.contains { child in
                let grandchildren = candidates.filter { $0.parentPID == child.pid }.map(Self.node(from:))
                return isBusyShell(child, children: grandchildren, claudeStartedAt: claudeStart)
            }
        }
    }

    /// argv of what the pane's busy background shells run (their non-MCP children), for FloatSwitchCutoff.
    static func paneBackgroundCommands(paneID: String) -> [[String]] {
        let candidates = FloatProcessTable.candidates()
        var commands: [[String]] = []
        for claudePID in FloatClaudeMatch.claudePIDs(paneID: paneID, in: candidates) {
            let claudeStart = FloatProcessTable.startTime(of: claudePID).map(Self.date(fromMicroseconds:))
            for child in candidates where child.parentPID == claudePID {
                let shell = node(from: child)
                let kids = candidates.filter { $0.parentPID == child.pid }
                guard isBusyShell(shell, children: kids.map(Self.node(from:)), claudeStartedAt: claudeStart) else { continue }
                commands += kids.filter { !isMCPServer(node(from: $0)) }.map(\.args.argv)
            }
        }
        return commands
    }

    private static func node(from candidate: FloatProcessCandidate) -> FloatProcessNode {
        let args = candidate.args
        let name = (args.execPath as NSString).lastPathComponent
        let startedAt = FloatProcessTable.startTime(of: candidate.pid).map(Self.date(fromMicroseconds:))
        return FloatProcessNode(
            pid: candidate.pid,
            name: name,
            commandLine: args.argv.joined(separator: " "),
            startedAt: startedAt)
    }

    private static func date(fromMicroseconds micros: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(micros) / 1_000_000)
    }
}

/// What a limit hit does while a pane has work running.
enum FloatLimitAction: Equatable {
    case switchNow
    /// Leave the pane alone and switch once its work has finished.
    case deferForWork

    static func decide(hasWork: Bool, force: Bool) -> FloatLimitAction {
        hasWork && !force ? .deferForWork : .switchNow
    }
}
