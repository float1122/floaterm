import Darwin
import Foundation

/// Runs the user's own collector executables (practice.d, lists.d) under one set of rules.
///
/// A file runs only when it is the user's own, has no group/other write bit, is executable by the user, and
/// its folder is the user's own at mode 700. A symlink is followed only when its target passes the same checks
/// (target file and the target's folder). Each run gets its own process group, a timeout and an output cap;
/// on timeout or overflow the whole group is killed, so children it left behind die with it.
enum FloatCollectorRunner {
    /// Why an entry is not run. `code` is a short reason, safe for logs.
    struct Refusal: Error, Equatable {
        let code: String
        init(_ code: String) { self.code = code }
    }

    // MARK: File checks

    /// The folder exists, is not a symlink, is owned by `uid` and has mode exactly 700.
    static func folderIsPrivate(_ url: URL, uid: uid_t = getuid()) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == uid else { return false }
        return (info.st_mode & 0o777) == 0o700
    }

    /// A regular file owned by `uid`, user-executable, with no group/other write bit.
    static func fileIsSafe(_ path: String, uid: uid_t) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == uid else { return false }
        return (info.st_mode & 0o022) == 0 && (info.st_mode & 0o100) != 0
    }

    /// The path to run for one entry of a private folder, or why it is refused.
    static func runnable(_ entry: URL, uid: uid_t = getuid()) -> Result<URL, Refusal> {
        var info = stat()
        guard lstat(entry.path, &info) == 0 else { return .failure(.init("missing")) }
        if (info.st_mode & S_IFMT) == S_IFLNK {
            guard let resolved = realpath(entry.path, nil) else { return .failure(.init("dangling symlink")) }
            let target = String(cString: resolved)
            free(resolved)
            let targetURL = URL(fileURLWithPath: target)
            guard fileIsSafe(target, uid: uid) else { return .failure(.init("symlink target is not safe")) }
            guard folderIsPrivate(targetURL.deletingLastPathComponent(), uid: uid) else {
                return .failure(.init("symlink target folder is not private"))
            }
            return .success(targetURL)
        }
        guard fileIsSafe(entry.path, uid: uid) else { return .failure(.init("file is not safe")) }
        return .success(entry)
    }

    // MARK: Running

    /// Fixed failure codes; collector output never appears in an error.
    enum RunFailure: String, Error {
        case collectorFailed = "collector_failed"
        case timeout
        case invalidOutput = "invalid_output"
    }

    /// Compatibility entry point for practice/list collectors. Blocks off the main thread.
    static func run(_ executable: URL, in folder: URL, timeout: TimeInterval, maxOutput: Int) -> Data? {
        try? runResult(executable, in: folder, timeout: timeout, maxOutput: maxOutput).get()
    }

    static func runResult(_ executable: URL, in folder: URL, timeout: TimeInterval, maxOutput: Int, safeEntry: URL? = nil) -> Result<Data, RunFailure> {
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else { return .failure(.collectorFailed) }
        let readFD = pipeFDs[0], writeFD = pipeFDs[1]
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addclose(&actions, writeFD)
        posix_spawn_file_actions_addclose(&actions, readFD)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Own process group (pgid = pid), so a timeout can kill everything the collector started.
        posix_spawnattr_setpgroup(&attributes, 0)
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        posix_spawnattr_setflags(&attributes, flags)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGPIPE, SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGCHLD] { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)

        // Dashboard retains the original entry; resolve and check it at the spawn boundary.
        var launch = executable
        if let safeEntry {
            guard folderIsPrivate(safeEntry.deletingLastPathComponent()),
                  case .success(let checked) = runnable(safeEntry),
                  fileIsSafe(checked.path, uid: getuid()) else {
                close(writeFD)
                close(readFD)
                return .failure(.collectorFailed)
            }
            launch = checked
        }
        posix_spawn_file_actions_addchdir_np(&actions, safeEntry == nil ? folder.path : launch.deletingLastPathComponent().path)

        let environment = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=\(NSHomeDirectory())", "LANG=en_US.UTF-8"]
        let argv = [launch.path]
        var pid: pid_t = 0
        let spawned = withCStrings(argv) { cArgv in
            withCStrings(environment) { cEnv in
                posix_spawn(&pid, launch.path, &actions, &attributes, cArgv, cEnv)
            }
        }
        close(writeFD)
        guard spawned == 0, pid > 0 else {
            close(readFD)
            return .failure(.collectorFailed)
        }

        let deadline = Date().addingTimeInterval(timeout)
        var data = Data()
        var ok = true
        var failure: RunFailure = .collectorFailed
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        reading: while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { failure = .timeout; ok = false; break }
            var poller = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(min(remaining * 1000, 1000).rounded(.up)))
            if ready < 0 {
                if errno == EINTR { continue }
                ok = false
                break
            }
            if ready == 0 { continue }
            let count = read(readFD, &buffer, buffer.count)
            switch count {
            case 0:
                break reading
            case ..<0:
                if errno == EINTR || errno == EAGAIN { continue }
                ok = false
                break reading
            default:
                data.append(buffer, count: count)
                if data.count > maxOutput { failure = .invalidOutput; ok = false; break reading }
            }
        }
        close(readFD)

        // Output closed: the collector should exit now; wait out the rest of the deadline for it.
        // WNOWAIT leaves the leader unreaped, so its pid (= the group id) cannot be reused before the kill below.
        var exited = false
        while ok {
            var info = siginfo_t()
            let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            if result == 0 && info.si_pid == pid { exited = true; break }
            if result < 0 && errno != EINTR { break }
            if Date() >= deadline { failure = .timeout; ok = false; break }
            usleep(10_000)
        }
        // Kill whatever is left in the group: the collector on timeout, stragglers it started otherwise.
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        guard ok, exited, isNormalExit(status), exitCode(status) == 0 else { return .failure(failure) }
        return .success(data)
    }

    private static func isNormalExit(_ status: Int32) -> Bool { (status & 0x7f) == 0 }
    private static func exitCode(_ status: Int32) -> Int32 { (status >> 8) & 0xff }

    /// A NULL-terminated C string array that lives for the duration of `body`.
    private static func withCStrings<T>(_ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> T) -> T {
        var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        pointers.append(nil)
        defer { pointers.forEach { free($0) } }
        return body(pointers)
    }
}
