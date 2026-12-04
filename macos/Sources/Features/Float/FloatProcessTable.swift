import Darwin
import Foundation
import OSLog

/// Finds the Claude processes that belong to one FloatTerm pane.
/// A pane's shell and everything it starts inherit FLOATTERM_PANE_ID, so the
/// pane's `claude` is the process with that variable whose executable or argv[0] is claude.
enum FloatProcessArgs {
    struct Parsed: Equatable {
        /// Executable path as the kernel reports it: the path the binary was launched by,
        /// which may be a symlink such as ~/.local/bin/claude (not resolved).
        var execPath: String
        var argv: [String]
        /// "KEY=VALUE" entries.
        var environment: [String]
    }

    static let environmentKey = "FLOATTERM_PANE_ID"

    /// Parses a KERN_PROCARGS2 buffer: int32 argc, exec path, NUL padding,
    /// argc argv strings, then the environment strings. Malformed input → nil.
    static func parse(_ data: Data) -> Parsed? {
        let bytes = [UInt8](data)
        guard bytes.count > 4 else { return nil }
        let argc = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard argc >= 0 else { return nil }
        var index = 4

        func readString() -> String? {
            guard index < bytes.count else { return nil }
            let start = index
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            let string = String(decoding: bytes[start..<index], as: UTF8.self)
            if index < bytes.count { index += 1 }
            return string
        }
        func skipPadding() {
            while index < bytes.count, bytes[index] == 0 { index += 1 }
        }

        guard let execPath = readString() else { return nil }
        skipPadding()
        var argv: [String] = []
        for _ in 0..<argc {
            guard let arg = readString() else { return nil }
            argv.append(arg)
        }
        var environment: [String] = []
        while index < bytes.count {
            let entry = readString() ?? ""
            if !entry.isEmpty { environment.append(entry) }
        }
        return Parsed(execPath: execPath, argv: argv, environment: environment)
    }

    static func paneID(in environment: [String]) -> String? {
        let prefix = environmentKey + "="
        return environment.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    static func isClaude(_ args: Parsed) -> Bool {
        basename(args.execPath) == "claude" || basename(args.argv.first ?? "") == "claude"
    }

    private static func basename(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }
}

/// One process seen in the process table, with what we need to match and signal it.
struct FloatProcessCandidate: Equatable {
    let pid: Int32
    let parentPID: Int32
    let args: FloatProcessArgs.Parsed
    /// Kernel start time in microseconds, when known; pairs with the PID to rule out PID reuse.
    var startTime: Int64? = nil
    /// Device number of the controlling terminal (a pane's pty), nil when there is none.
    var controllingTTY: Int32? = nil
    /// Exited but not yet reaped by its parent. Such a process still answers kill(pid, 0).
    var isZombie: Bool = false
}

/// Kernel process state rules (sys/proc.h p_stat values).
enum FloatProcessStateRule {
    /// SZOMB: the process has exited and waits for its parent to collect it.
    static let zombie: Int32 = 5

    /// A zombie is gone for every purpose here: it runs nothing and holds no terminal.
    static func isGone(state: Int32) -> Bool {
        state == zombie
    }
}

enum FloatClaudeMatch {
    /// PIDs of the Claude processes of one pane. When Claude runs a child Claude,
    /// only the top-level one is returned (signalling the parent ends the child).
    /// With `root`, only Claude processes descending from the pane's shell count. Zombies never count.
    static func claudePIDs(paneID: String, root: FloatPaneRoot? = nil, in candidates: [FloatProcessCandidate]) -> [Int32] {
        let matches = candidates.filter { candidate in
            guard !candidate.isZombie,
                  FloatProcessArgs.paneID(in: candidate.args.environment) == paneID,
                  FloatProcessArgs.isClaude(candidate.args) else { return false }
            guard let root else { return true }
            return FloatPeerAuth.ancestry(of: candidate, reachingRoot: root, in: candidates) != nil
        }
        let matchedPIDs = Set(matches.map(\.pid))
        return matches
            .filter { !matchedPIDs.contains($0.parentPID) }
            .map(\.pid)
            .sorted()
    }
}

/// A pane's shell as FloatTerm spawned it: PID plus start time, so a reused PID never matches.
struct FloatPaneRoot: Equatable {
    let pid: Int32
    let startTime: Int64
}

/// Shell of every pane, captured once right after the surface starts. Nothing a client claims
/// ever writes here: the shell is found from FloatTerm's own process children and the pane's
/// terminal (kernel facts), never from environment variables, which a child process can set.
final class FloatPaneRoots {
    static let shared = FloatPaneRoots()

    /// Long enough for a login that starts slowly under load. Each poll lists only FloatTerm's children.
    private static let captureWindow: TimeInterval = 60
    private static let retryInterval: TimeInterval = 0.05
    private static let logger = Logger(subsystem: "do.float.term", category: "panes")

    private let lock = NSLock()
    private var roots: [String: FloatPaneRoot] = [:]

    #if DEBUG
    static var automationRoot: ((String) -> FloatPaneRoot?)?
    #endif

    func root(for paneID: String) -> FloatPaneRoot? {
        #if DEBUG
        if let automationRoot = Self.automationRoot { return automationRoot(paneID) }
        #endif
        lock.lock()
        defer { lock.unlock() }
        return roots[paneID.uppercased()]
    }

    /// Call right after a surface is created, on the main thread. `ttyName` reports the surface's
    /// pty once the process has started. Polls on the main queue until the shell shows up.
    @MainActor
    func capture(paneID: String, ttyName: @escaping @MainActor () -> String?) {
        // The unit-test host spawns no real panes; keep it free of background polling.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        poll(paneID: paneID, ttyName: ttyName, deadline: Date().addingTimeInterval(Self.captureWindow))
    }

    @MainActor
    private func poll(paneID: String, ttyName: @escaping @MainActor () -> String?, deadline: Date) {
        if let device = ttyName().flatMap(FloatProcessTable.ttyDevice(atPath:)),
           let root = Self.findShell(ttyDevice: device) {
            record(root, paneID: paneID)
            return
        }
        guard Date() < deadline else {
            Self.logger.error("no shell found for pane \(paneID, privacy: .public)")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retryInterval) {
            self.poll(paneID: paneID, ttyName: ttyName, deadline: deadline)
        }
    }

    /// The pane's shell, read from FloatTerm's children. A surface's login is a setuid binary, so its
    /// arguments and environment are unreadable, and the shell it starts carries no pane variable either.
    static func findShell(ttyDevice: Int32) -> FloatPaneRoot? {
        shellRoot(ttyDevice: ttyDevice, ghosttyChildren: FloatProcessTable.children(of: getpid())) {
            FloatProcessTable.children(of: $0)
        }
    }

    /// Pure rule. The pane's login is the one direct child of FloatTerm on the pane's terminal, and
    /// its shell is the one child of that login on the same terminal. Anything else is refused.
    static func shellRoot(ttyDevice: Int32, ghosttyChildren: [FloatProcessCandidate],
                          grandchildren: (Int32) -> [FloatProcessCandidate]) -> FloatPaneRoot? {
        let logins = ghosttyChildren.filter { $0.controllingTTY == ttyDevice }
        guard logins.count == 1, let login = logins.first else { return nil }
        let shells = grandchildren(login.pid).filter { $0.controllingTTY == ttyDevice }
        guard shells.count == 1, let shell = shells.first, let start = shell.startTime else { return nil }
        return FloatPaneRoot(pid: shell.pid, startTime: start)
    }

    /// First record wins; a later capture can never replace the pane's root.
    private func record(_ root: FloatPaneRoot, paneID: String) {
        lock.lock()
        defer { lock.unlock() }
        let key = paneID.uppercased()
        if roots[key] == nil { roots[key] = root }
    }
}

/// Who connected to the control socket. The helper's pane ID is only a claim. A peer is
/// authorized when, in the kernel's process table, it runs under the pane's recorded shell
/// (exact PID and start time), and the peer's own environment names the pane. Legacy Claude
/// also requires a trusted Claude ancestor; explicit Codex/Gemini launches require the exact
/// bundled helper. Environment, executable names and argv alone are never identity.
enum FloatPeerAuth {
    enum Verdict: Equatable {
        case allowed
        /// Peer PID missing, or not in the process table.
        case unknownPeer
        /// The peer's own FLOATTERM_PANE_ID is not the claimed pane.
        case paneMismatch
        /// FloatTerm recorded no shell for the claimed pane.
        case noRecordedShell
        /// The peer's ancestry does not reach the recorded shell (outside the pane tree, orphaned, or PID reused).
        case notInPaneTree
        /// The pane's shell has no real Claude binary of this pane between it and the peer.
        case noPaneClaude
        /// This app-owned launch has no MCP identity adapter.
        case unsupportedClient
        /// A non-Claude peer must be the exact bundled helper, not a caller-named executable.
        case notBundledHelper
    }

    /// Ancestor walk limit; real trees are far shallower.
    static let maxDepth = 64

    static func verdict(peerPID: Int32?, claimedPaneID: String, root: FloatPaneRoot?, trusted: [String],
                        in candidates: [FloatProcessCandidate], client: FloatClient? = nil,
                        helperPath: String? = nil) -> Verdict {
        guard let peerPID, let peer = candidates.first(where: { $0.pid == peerPID }) else { return .unknownPeer }
        guard !claimedPaneID.isEmpty, pane(of: peer, is: claimedPaneID) else { return .paneMismatch }
        guard let root else { return .noRecordedShell }
        guard let chain = ancestry(of: peer, reachingRoot: root, in: candidates) else { return .notInPaneTree }
        if FloatClientAdapters.isNonClaude(client) {
            guard client == .codex || client == .gemini else { return .unsupportedClient }
            // Client identity comes only from the surface's app-owned launch metadata.
            // Node wrappers are acceptable inside the tree; daemon/orphan trees never are.
            guard let helperPath, !helperPath.isEmpty,
                  resolved(peer.args.execPath) == resolved(helperPath) else { return .notBundledHelper }
            let processes = [peer] + chain
            guard processes.allSatisfy({ !$0.isZombie && $0.startTime != nil }),
                  let shell = candidates.first(where: { $0.pid == root.pid }), !shell.isZombie,
                  zip(processes, Array(processes.dropFirst()) + [shell]).allSatisfy({ child, parent in
                      guard let childStart = child.startTime, let parentStart = parent.startTime else { return false }
                      return childStart >= parentStart
                  }) else { return .notInPaneTree }
            return .allowed
        }
        guard chain.contains(where: { isPaneClaude($0, paneID: claimedPaneID, trusted: trusted) }) else {
            return .noPaneClaude
        }
        return .allowed
    }

    /// Top-level Claude processes of one pane, rooted in its recorded shell.
    static func paneTopClaudes(paneID: String, root: FloatPaneRoot, trusted: [String],
                               in candidates: [FloatProcessCandidate]) -> [FloatProcessCandidate] {
        let claudes = candidates.filter {
            !$0.isZombie && isPaneClaude($0, paneID: paneID, trusted: trusted)
                && ancestry(of: $0, reachingRoot: root, in: candidates) != nil
        }
        let claudePIDs = Set(claudes.map(\.pid))
        return claudes.filter { claude in
            (ancestry(of: claude, reachingRoot: root, in: candidates) ?? []).allSatisfy { !claudePIDs.contains($0.pid) }
        }
    }

    /// Start time (microseconds) of the newest top-level Claude of the pane; nil when none runs
    /// or a start time is unknown.
    static func liveClaudeStartMicros(paneID: String, root: FloatPaneRoot, trusted: [String],
                                      in candidates: [FloatProcessCandidate]) -> Int64? {
        let starts = paneTopClaudes(paneID: paneID, root: root, trusted: trusted, in: candidates).map(\.startTime)
        guard !starts.isEmpty, !starts.contains(where: { $0 == nil }) else { return nil }
        return starts.compactMap { $0 }.max()
    }

    /// Ancestors of `candidate`, nearest first, up to but excluding the recorded shell.
    /// nil when the chain never reaches that exact process (PID and start time).
    static func ancestry(of candidate: FloatProcessCandidate, reachingRoot root: FloatPaneRoot,
                         in candidates: [FloatProcessCandidate]) -> [FloatProcessCandidate]? {
        let byPID = Dictionary(candidates.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var chain: [FloatProcessCandidate] = []
        var visited: Set<Int32> = [candidate.pid]
        var current = candidate.parentPID
        for _ in 0..<maxDepth {
            guard let ancestor = byPID[current], visited.insert(ancestor.pid).inserted else { return nil }
            if ancestor.pid == root.pid && ancestor.startTime == root.startTime { return chain }
            chain.append(ancestor)
            current = ancestor.parentPID
        }
        return nil
    }

    /// Real Claude: env names the pane and the kernel's executable path is trusted.
    static func isPaneClaude(_ candidate: FloatProcessCandidate, paneID: String, trusted: [String]) -> Bool {
        pane(of: candidate, is: paneID) && isTrustedClaude(candidate.args.execPath, trusted: trusted)
    }

    /// Entries ending in "/" are directory prefixes, others exact paths. argv[0] is never consulted.
    /// The launched path and its symlink-resolved target are both checked: `claude` on PATH is usually
    /// a link into the versions directory, and the kernel reports the link path.
    static func isTrustedClaude(_ execPath: String, trusted: [String]) -> Bool {
        [execPath, resolved(execPath)].contains { path in
            trusted.contains { $0.hasSuffix("/") ? path.hasPrefix($0) : path == $0 }
        }
    }

    /// Where the Claude Code binary lives: the versions directory plus any `claude` link target.
    static func trustedClaudeExecutables(home: String = NSHomeDirectory()) -> [String] {
        let fm = FileManager.default
        var trusted = [resolved(home + "/.local/share/claude/versions") + "/"]
        let links = [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        for link in links where fm.fileExists(atPath: link) {
            trusted.append(resolved(link))
        }
        return trusted
    }

    /// Pane ID comparison used across the controller: UUID strings, case-insensitive.
    static func pane(of candidate: FloatProcessCandidate, is paneID: String) -> Bool {
        guard let own = FloatProcessArgs.paneID(in: candidate.args.environment) else { return false }
        return own.caseInsensitiveCompare(paneID) == .orderedSame
    }

    private static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}

/// A pane shell as the kernel reports it right now. nil fields are refused by FloatShellRules.
struct FloatShellSnapshot: Equatable {
    var execPath: String?
    var startTime: Int64?
    var processGroup: Int32?
    var foregroundGroup: Int32?
    /// nil when the child list could not be read.
    var hasChildren: Bool?
}

/// Reads the process table of the current user with sysctl (no `ps`).
enum FloatProcessTable {
    private static let ctlKern: Int32 = 1
    private static let kernProc: Int32 = 14
    private static let kernProcUID: Int32 = 5
    private static let kernProcPID: Int32 = 1
    private static let kernProcArgs2: Int32 = 49

    /// Every process of this user that has readable arguments.
    static func candidates() -> [FloatProcessCandidate] {
        var mib: [Int32] = [ctlKern, kernProc, kernProcUID, Int32(getuid())]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var buffer = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 16)
        var capacity = buffer.count * stride
        guard sysctl(&mib, UInt32(mib.count), &buffer, &capacity, nil, 0) == 0 else { return [] }
        let count = capacity / stride

        return buffer.prefix(count).compactMap { proc -> FloatProcessCandidate? in
            let pid = proc.kp_proc.p_pid
            guard pid > 0, let args = arguments(of: pid) else { return nil }
            return FloatProcessCandidate(
                pid: pid, parentPID: proc.kp_eproc.e_ppid, args: args,
                startTime: startMicros(proc), controllingTTY: controllingTTY(proc), isZombie: isZombie(proc))
        }
    }

    /// Direct children of `pid`. A child whose arguments cannot be read (a setuid binary such as
    /// /usr/bin/login) is kept with empty arguments, so its PID, start time and terminal stay visible.
    static func children(of pid: Int32) -> [FloatProcessCandidate] {
        var childPIDs = [pid_t](repeating: 0, count: 1024)
        let count = proc_listchildpids(pid, &childPIDs, Int32(childPIDs.count * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return [] }
        return childPIDs.prefix(Int(count)).compactMap { childPID -> FloatProcessCandidate? in
            guard childPID > 0, let proc = kinfo(pid: childPID) else { return nil }
            return FloatProcessCandidate(
                pid: childPID, parentPID: proc.kp_eproc.e_ppid,
                args: arguments(of: childPID) ?? FloatProcessArgs.Parsed(execPath: "", argv: [], environment: []),
                startTime: startMicros(proc), controllingTTY: controllingTTY(proc), isZombie: isZombie(proc))
        }
    }

    /// Device number of a terminal path such as /dev/ttys003; nil when the path is not a character device.
    static func ttyDevice(atPath path: String) -> Int32? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFCHR else { return nil }
        return info.st_rdev
    }

    private static func startMicros(_ proc: kinfo_proc) -> Int64 {
        Int64(proc.kp_proc.p_starttime.tv_sec) * 1_000_000 + Int64(proc.kp_proc.p_starttime.tv_usec)
    }

    private static func isZombie(_ proc: kinfo_proc) -> Bool {
        FloatProcessStateRule.isGone(state: Int32(proc.kp_proc.p_stat))
    }

    private static func controllingTTY(_ proc: kinfo_proc) -> Int32? {
        proc.kp_eproc.e_tdev == -1 ? nil : proc.kp_eproc.e_tdev
    }

    /// Start time identifies a process across PID reuse: (seconds, microseconds).
    static func startTime(of pid: Int32) -> Int64? {
        kinfo(pid: pid).map(startMicros)
    }

    /// Resident memory of one process in bytes (nil when the process is gone or unreadable).
    static func residentBytes(of pid: Int32) -> UInt64? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        return info.pti_resident_size
    }

    /// True while the process exists, is still the same one (same start time), and has not exited.
    /// A zombie passes kill(pid, 0) but is gone, so it counts as not alive.
    static func isAlive(pid: Int32, startTime: Int64) -> Bool {
        guard kill(pid, 0) == 0, let proc = kinfo(pid: pid) else { return false }
        return startMicros(proc) == startTime && !isZombie(proc)
    }

    /// What pane_resume reads about a pane's shell. A nil field means "could not read" and refuses.
    static func shellSnapshot(pid: Int32) -> FloatShellSnapshot {
        FloatShellSnapshot(
            execPath: arguments(of: pid)?.execPath,
            startTime: startTime(of: pid),
            processGroup: bsdInfo(of: pid).map { Int32(truncatingIfNeeded: $0.pbi_pgid) },
            foregroundGroup: kinfo(pid: pid).map { $0.kp_eproc.e_tpgid },
            hasChildren: hasChildProcesses(of: pid))
    }

    private static func bsdInfo(of pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    /// Any child counts, including setuid ones (sudo, su) whose arguments this user cannot read.
    /// nil when the call fails.
    private static func hasChildProcesses(of pid: Int32) -> Bool? {
        var child = pid_t(0)
        let written = proc_listchildpids(pid, &child, Int32(MemoryLayout<pid_t>.stride))
        return written < 0 ? nil : written > 0
    }

    private static func kinfo(pid: Int32) -> kinfo_proc? {
        var mib: [Int32] = [ctlKern, kernProc, kernProcPID, pid]
        var proc = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &proc, &size, nil, 0) == 0, size > 0, proc.kp_proc.p_pid == pid else {
            return nil
        }
        return proc
    }

    private static func arguments(of pid: Int32) -> FloatProcessArgs.Parsed? {
        var mib: [Int32] = [ctlKern, kernProcArgs2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        return FloatProcessArgs.parse(Data(buffer.prefix(size)))
    }
}
