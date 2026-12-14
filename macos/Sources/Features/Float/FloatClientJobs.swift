import Foundation
import Darwin
import CoreFoundation
import os

/// Owns only fresh exec children; no pane identity, owner-input recording, or retries.
final class FloatClientJobs: @unchecked Sendable {
    static let shared = FloatClientJobs(logDirectory: FloatClientJobLog.Directory(base: FloatPaths.supportDirectory))
    private static let logger = Logger(subsystem: "do.float.term", category: "client-jobs")
    static let names: Set<String> = ["client_exec_start", "job_handoff", "client_exec_status", "client_exec_cancel", "job_view"]
    static let defaultTimeout: TimeInterval = 300
    static let geminiPromptLimit = 131_072
    static let maximumTimeout: TimeInterval = 1800

    /// A request to the model, not a security boundary: page text can talk it out of these rules.
    /// The limits that hold are in `browseArguments` (no approvals, no user config or MCP servers).
    static let browsePreamble = """
    Browse job safety instructions: Do not perform payment, purchase, entering card numbers, sending messages or mail,
    posting, sign-up, or deletion actions. Stop and report any such action as needing human approval.

    """

    /// Browse jobs read untrusted web content, so nothing is approved for them, by a person or by a model,
    /// and they cannot write files: the `floaterm_browse` permission profile has no write entry, and the
    /// places Codex's `:minimal` set opens read-write (/private/tmp, /private/var/tmp) are denied, so the
    /// only writable paths left are /dev/null, /dev/zero and /dev/ptmx. Opening /dev/ptmx succeeds, but
    /// the new pty's slave (/dev/ttysNNN) matches the /dev/tty* deny (`browseTerminalDenies`). Reads are an
    /// allowlist, never `:root`: Codex's `:minimal` platform set (what any process needs to start) plus the
    /// system folders in `browseSystemReads`, and the browse folder itself (`browseReadableRoots`, the job's
    /// cwd). Home, other users, /Volumes and the rest of the disk are simply not listed, so they are not
    /// readable. Home is deliberately not *denied*: a deny also hides the folder's metadata, and `/bin/sh`
    /// (posix logical `cd`, which stats every ancestor of $PWD) then fails with "Not a directory" inside the
    /// browse folder; unlisted paths keep their metadata (stat works, open and listing are refused), as
    /// under the old `:root` profile. `browseDeniedReads` adds explicit denies on top: places `:minimal`
    /// or a link could open (it opens /private/tmp and /private/var/tmp read-write), terminal devices, and
    /// secrets by name and realpath. Codex resolves overlapping entries by specificity ("more specific
    /// entries override broader entries"; deny wins only on the same path), so the cwd entry reopens just
    /// that folder. Codex itself (auth from
    /// CODEX_HOME, session files) runs outside the sandbox; only the commands the model runs are limited.
    /// Checked with `codex sandbox` (codex-cli 0.173.0, no model call): cwd reads and `sh` `cd .`/`cd sub`/
    /// `cd ..`/`cd <abs cwd>` work; ~/.ssh, ~/Documents, ~/.gitconfig, home listing, /Volumes, /Users/Shared,
    /// /private/tmp, /private/var/tmp, /var/tmp, /private/var/folders, /opt/homebrew/var and the
    /// /System/Volumes/Data aliases of home are refused; writes outside /dev/null, /dev/zero and /dev/ptmx
    /// are refused; /dev/ttys* slaves are denied, including those allocated after the job starts, so tools
    /// such as openpty, script and expect fail. KEY/TOKEN/PASSWORD variables of the caller do not reach
    /// commands. ls, cat, grep, date, python3, curl and Homebrew python3 run. Homebrew node runs because
    /// OPENSSL_CONF points to /dev/null, skipping the unreadable config under /opt/homebrew/etc.
    /// Tools that need home or a writable temp folder (the /usr/bin/git xcrun shim, gh) do not run.
    /// Read-only git works through `browseShellEnvironment` (the real git, no user or system git config).
    /// `approval_policy="never"` means nothing is ever escalated for approval; a refused action is reported
    /// back to the model, the job does not stop. `--ignore-user-config` keeps the user's config.toml, with
    /// every MCP server it defines (such as a logged-in browser), out of the run. Never `--approve-for-me`.
    /// Verified against codex-cli 0.173.0 (earlier deny-list profile): `exec` refused `touch` and `cat` of a
    /// denied file; `-s read-only` must not be added, because it replaces the profile and the denied file
    /// became readable again. A custom profile has `network.enabled` false by default, so shell network
    /// stays off. Residual risk: system folders stay readable (/Library, /Applications, Homebrew's program
    /// folders).
    static func browseArguments(cwd: String, home: String = NSHomeDirectory(), codexHome: String? = nil,
                                path: String? = nil, gitDirectory: String? = nil) -> [String] {
        func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        // TOML refuses a key twice (the whole run would fail), so the first entry for a path wins.
        var seen = Set<String>()
        let planned = [(":minimal", "read")] + browseSystemReads.map { ($0, "read") }
            + browseDeniedReads(home: home, codexHome: codexHome, cwd: cwd).map { ($0, "deny") }
            + browseReadableRoots(cwd: cwd).map { ($0, "read") }
        let entries = planned.filter { seen.insert($0.0).inserted }.map { quoted($0.0) + "=\"" + $0.1 + "\"" }
        // Commands start from Codex's core environment (HOME, LOGNAME, PATH, SHELL, USER, USERNAME, TMPDIR),
        // not the app's: no keys, tokens or sockets by any name. Codex itself keeps the full environment.
        let shell = ["-c", "shell_environment_policy.inherit=\"core\""]
            + browseShellEnvironment(path: path, gitDirectory: gitDirectory)
            .flatMap { ["-c", "shell_environment_policy.set.\($0.key)=" + quoted($0.value)] }
        return ["exec", "--json", "--ignore-user-config", "-c", "approval_policy=\"never\"",
                "-c", "default_permissions=\"\(browsePermissionProfile)\"",
                "-c", "permissions.\(browsePermissionProfile).filesystem={" + entries.joined(separator: ", ") + "}"]
            + shell + ["-C", cwd, "-"]
    }

    static let browsePermissionProfile = "floaterm_browse"

    /// Environment Codex gives the browse job's commands (`shell_environment_policy.set`, applied to every
    /// command it runs, on top of the core environment `browseArguments` asks for), so read-only git works
    /// in the browse folder: git status, log, diff, show. Git reads no global config (~/.gitconfig and
    /// ~/.config stay denied, and git would stop on the refused open) and no system config (Xcode's names
    /// the keychain credential helper); the per-user ignore and attributes files under ~/.config are
    /// switched off the same way, and optional index locks are skipped (nothing is writable). No write
    /// entry or temp folder is needed for this.
    /// With `gitDirectory` (see `browseGitDirectory`) PATH gets that folder before /usr/bin, whose git is an
    /// xcrun shim that cannot run sandboxed (no user temp folder for its cache); without it PATH is the
    /// caller's (the core environment keeps PATH).
    /// Verified with `codex sandbox` (codex-cli 0.173.0, no model call), which applies the same policy.
    static func browseShellEnvironment(path: String?, gitDirectory: String?) -> [(key: String, value: String)] {
        let environment: [(key: String, value: String)] = [
            ("GIT_CONFIG_GLOBAL", "/dev/null"), ("GIT_CONFIG_NOSYSTEM", "1"), ("GIT_OPTIONAL_LOCKS", "0"),
            ("GIT_CONFIG_COUNT", "2"), ("GIT_CONFIG_KEY_0", "core.excludesFile"), ("GIT_CONFIG_VALUE_0", "/dev/null"),
            ("GIT_CONFIG_KEY_1", "core.attributesFile"), ("GIT_CONFIG_VALUE_1", "/dev/null"),
            ("OPENSSL_CONF", "/dev/null")]
        guard let gitDirectory else { return environment }
        return environment + [("PATH", browseShellPath(path, gitDirectory: gitDirectory))]
    }

    /// PATH for browse commands: the given PATH with `gitDirectory` inserted once, right before the first
    /// /usr/bin (appended when there is none), so nothing found earlier is shadowed. Empty and relative
    /// entries (they would search the browse folder) and entries with control characters are dropped; no
    /// usable entry gives the system default.
    static func browseShellPath(_ path: String?, gitDirectory: String) -> String {
        var entries = (path ?? "").split(separator: ":", omittingEmptySubsequences: true).map(String.init).filter {
            $0.hasPrefix("/") && $0 != gitDirectory && !$0.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
        }
        if entries.isEmpty { entries = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"] }
        entries.insert(gitDirectory, at: entries.firstIndex(of: "/usr/bin") ?? entries.endIndex)
        return entries.joined(separator: ":")
    }

    /// `usr/bin` of a developer folder, when its git is an executable whose realpath lies inside one of
    /// `readableRoots` (the profile's system reads), so the sandboxed shell can run it. nil otherwise.
    static func browseGitDirectory(developerDirectory: String?, readableRoots: [String] = browseSystemReads) -> String? {
        guard let developerDirectory, developerDirectory.hasPrefix("/") else { return nil }
        let directory = developerDirectory + "/usr/bin"
        guard let git = realPath(directory + "/git"), FileManager.default.isExecutableFile(atPath: git),
              readableRoots.contains(where: { root in
                  let base = realPath(root) ?? root
                  return git.hasPrefix(base.hasSuffix("/") ? base : base + "/")
              }) else { return nil }
        return directory
    }

    /// The active developer folder's git folder (`xcode-select -p`, which honours DEVELOPER_DIR), resolved
    /// once outside the sandbox. `xcode-select -p` only prints; it never asks to install the tools.
    static let activeGitDirectory: String? = {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["-p"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let developer = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return browseGitDirectory(developerDirectory: developer)
    }()

    /// System folders a browse job's tools read, on top of Codex's `:minimal` set. Missing ones are harmless.
    /// Homebrew only by its program folders (brew tools and their libraries): /opt/homebrew itself also holds
    /// var (database files, service logs) and etc, which stay unlisted.
    static let browseSystemReads = ["/usr", "/bin", "/sbin", "/System", "/Library", "/Applications",
                                    "/opt/homebrew/bin", "/opt/homebrew/sbin", "/opt/homebrew/Cellar",
                                    "/opt/homebrew/Caskroom", "/opt/homebrew/opt", "/opt/homebrew/lib",
                                    "/opt/homebrew/libexec", "/opt/homebrew/share", "/opt/homebrew/Frameworks",
                                    "/private/etc", "/private/var/select", "/dev"]

    /// Shared places that hold other projects, users, sessions or service data; denied even though they are
    /// not on the allowlist, because `:minimal` opens /private/tmp and /private/var/tmp (read and write) and a
    /// later allowlist change must not reopen the rest. Kept even when cwd lies inside one (cwd is reopened by
    /// its more specific entry). /tmp, /var/tmp and the /System/Volumes/Data aliases resolve to these.
    static let browseSharedDenies = ["/Volumes", "/Users/Shared", "/private/tmp", "/private/var/tmp",
                                     "/private/var/folders", "/opt/homebrew/var"]

    /// Terminal devices, denied by glob although /dev stays readable (/dev/null, /dev/zero, /dev/urandom):
    /// every pty slave (/dev/ttys*, including other Floaterm panes, and ones opened after the job starts), the
    /// legacy tty??/pty?? pairs, serial tty.*/cu.* ports, and the controlling /dev/tty, so a command cannot
    /// read what is typed in another terminal (passwords, codes) or write escape sequences into it. A
    /// command's own inherited stdin/stdout/stderr keep working, pty or pipe (the sandbox checks opens by
    /// path). /dev/ptmx opens, but /dev/tty* denies the new pty's /dev/ttysNNN slave, so openpty,
    /// script and expect fail.
    static let browseTerminalDenies = ["/dev/tty*", "/dev/pty*", "/dev/cu.*"]

    /// Secrets under home, denied by name although home is not on the allowlist: a name may be a link into
    /// an allowlisted folder (the sandbox checks resolved paths, so the realpath is denied too).
    static let browseSecretHomeNames = [".ssh", ".config", ".aws", ".netrc", ".gnupg", ".docker", ".kube",
                                        ".git-credentials", ".gitconfig", ".npmrc", ".zshrc", ".zshenv", ".zprofile",
                                        ".zlogin", ".bashrc", ".bash_profile", ".profile", "Library/Keychains"]

    /// Explicit denies for a browse job: `browseSharedDenies`, `browseTerminalDenies`, then every
    /// `browseSecretHomeNames` entry and the Codex auth file, each by path and realpath. Home itself is never
    /// denied (see `browseArguments`), so a file created under home after the job starts is covered too:
    /// unlisted, hence unreadable. A secret name that is cwd or on the path to it is skipped, since its deny
    /// would hide that folder's metadata and break `cd` in `/bin/sh`; the folders around it stay unreadable
    /// because they are not listed.
    static func browseDeniedReads(home: String, codexHome: String?, cwd: String? = nil) -> [String] {
        let base = realPath(home) ?? home
        let codex = codexHome.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? base + "/.codex"
        let cwdPaths = cwd.map(withRealPath) ?? []
        func onPathToCwd(_ path: String) -> Bool {
            cwdPaths.contains { $0 == path || $0.hasPrefix(path + "/") }
        }
        var seen = Set<String>()
        let secrets = (browseSecretHomeNames.map { base + "/" + $0 } + [codex + "/auth.json"])
            .flatMap(withRealPath).filter { !onPathToCwd($0) }
        return (browseSharedDenies + browseTerminalDenies + secrets).filter { seen.insert($0).inserted }
    }

    /// The only folder a browse job reads inside home: its own cwd, by path and realpath.
    static func browseReadableRoots(cwd: String) -> [String] { withRealPath(cwd) }

    private static func withRealPath(_ path: String) -> [String] {
        guard let real = realPath(path), real != path else { return [path] }
        return [path, real]
    }

    static let codeDirectoryRefusal = "cwd must not be /, the home folder, a folder outside home "
        + "(such as /opt/homebrew, /usr/local, /Users/Shared, another user's home or /Volumes), "
        + "a hidden folder directly under home (~/.*), ~/Library, "
        + "or a client launcher folder (~/.local/bin, PATH entries), or anything inside them, "
        + "and must not contain a client launcher folder"

    static let launchedBinaryRefusal = "cwd must not contain a program Floaterm runs for jobs "
        + "(codex, agy, claude or the interpreter behind them, symlinks resolved)"

    static let loginPathRefusal = "code jobs need the login shell PATH to check client launcher folders, "
        + "and it is not known yet (still loading, or the login shell failed or timed out); "
        + "Floaterm is asking the login shell again, retry in a few seconds"

    /// Code jobs get a workspace-write sandbox rooted at cwd, so cwd must be a project checkout and never
    /// a folder whose files run or authenticate things later. Allowlist: cwd and its git repository root
    /// sit strictly below the home folder, outside every hidden folder directly under home (~/.*) and
    /// ~/Library, and outside every folder `FloatShell` searches for client launchers (PATH is `searchPath`);
    /// no launcher folder may sit inside cwd either (it is writable there), and no program Floaterm runs
    /// (`launchedBinaries`, by realpath). Residual risk: files inside the repo that run later outside the
    /// sandbox (Makefile, .mcp.json, git hooks of a nested checkout) stay writable for the job.
    /// Home and the protected folders are matched by device and inode, so aliases such as the firmlink
    /// /System/Volumes/Data/Users/... cannot slip past a string compare. Symlinks are resolved first; the job
    /// uses the resolved path rebuilt on the resolved home.
    static func codeDirectory(_ path: String, home: String, searchPath: String,
                              launchedBinaries: [String] = []) throws -> String {
        guard path.hasPrefix("/"), !path.contains("\0"), let resolved = realPath(path) else {
            throw InputError.invalid("cwd must be an existing absolute directory")
        }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &directory), directory.boolValue else {
            throw InputError.invalid("cwd must be an existing absolute directory")
        }
        let parts = resolved.split(separator: "/").map(String.init)
        func prefix(_ depth: Int) -> String { "/" + parts.prefix(depth).joined(separator: "/") }
        guard home.hasPrefix("/"), let homeID = fileID(home), let homeDepth = (0...parts.count).reversed()
            .first(where: { fileID(prefix($0)) == homeID }), homeDepth > 0, homeDepth < parts.count else {
            throw InputError.invalid(codeDirectoryRefusal)
        }
        let top = parts[homeDepth]
        let library = fileID(home + "/Library")
        guard !top.hasPrefix("."), top.caseInsensitiveCompare("Library") != .orderedSame,
              library == nil || fileID(prefix(homeDepth + 1)) != library else {
            throw InputError.invalid(codeDirectoryRefusal)
        }
        // Launcher folders: none may be cwd, an ancestor of cwd below home, or anywhere inside cwd (a job
        // could plant or change a launcher there, even in a PATH folder that does not exist yet).
        // Ancestors are matched by device and inode and by resolved path; descendants only by resolved path.
        let searched = FloatShell.clientSearchDirectories(home: home, path: searchPath)
        let launchers = Set(searched.compactMap(fileID))
        let cwdComponents = comparableComponents(resolved)
        let homeComponentCount = comparableComponents(prefix(homeDepth)).count
        guard !((homeDepth + 1)...parts.count).contains(where: { depth in
            fileID(prefix(depth)).map { launchers.contains($0) } == true
        }), !searched.contains(where: { launcher in
            let folder = comparableComponents(launcher)
            return isLeadingPart(cwdComponents, of: folder)
                || (folder.count > homeComponentCount && isLeadingPart(folder, of: cwdComponents))
        }) else {
            throw InputError.invalid(codeDirectoryRefusal)
        }
        // Programs Floaterm runs itself, by realpath: `npm/bun/pnpm link` puts a symlink in a system folder
        // that points into a checkout, which the folder checks above cannot see.
        guard !launchedBinaries.contains(where: { isLeadingPart(cwdComponents, of: comparableComponents($0)) }) else {
            throw InputError.invalid(launchedBinaryRefusal)
        }
        // Pure file checks (no git process, so no repository config runs). The repository root is the
        // nearest folder holding a real .git, searched from cwd up to, never including, home.
        guard !parts[homeDepth...].contains(where: { $0.caseInsensitiveCompare(".git") == .orderedSame }),
              ((homeDepth + 1)...parts.count).reversed().contains(where: { hasGitMarker(prefix($0)) }) else {
            throw InputError.invalid("cwd must be inside a git work tree whose root is below the home folder")
        }
        return (realPath(home) ?? home) + "/" + parts[homeDepth...].joined(separator: "/")
    }

    struct FileID: Hashable {
        let device: Int64
        let inode: UInt64
    }

    /// Device and inode of a path (symlinks followed), or nil when it does not exist.
    static func fileID(_ path: String) -> FileID? {
        var info = Darwin.stat()
        // fstatat, not stat(): in Swift `stat(...)` resolves to the struct initializer.
        guard fstatat(AT_FDCWD, path, &info, 0) == 0 else { return nil }
        return FileID(device: Int64(info.st_dev), inode: UInt64(info.st_ino))
    }

    /// A real repository marker in `folder`: a `.git` directory (not a link) holding HEAD, or a `.git` regular
    /// file whose first line starts with `gitdir:` (worktrees, submodules). An empty file or folder is not one.
    static func hasGitMarker(_ folder: String) -> Bool {
        let git = folder + "/.git"
        guard let type = (try? FileManager.default.attributesOfItem(atPath: git))?[.type] as? FileAttributeType else {
            return false
        }
        if type == .typeDirectory { return FileManager.default.fileExists(atPath: git + "/HEAD") }
        guard type == .typeRegular, let handle = FileHandle(forReadingAtPath: git) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 512)) ?? Data()
        return String(decoding: head, as: UTF8.self).hasPrefix("gitdir:")
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Path components for prefix comparisons: the longest existing leading part resolved by realpath
    /// (symlinks followed, on-disk case), the missing rest appended lexically, and the firmlink prefix
    /// /System/Volumes/Data dropped so both spellings of a Data-volume folder compare equal.
    static func comparableComponents(_ path: String) -> [String] {
        var head = path.split(separator: "/").map(String.init)
        var missing: [String] = []
        var components: [String] = []
        while true {
            if let real = realPath("/" + head.joined(separator: "/")) {
                components = real.split(separator: "/").map(String.init)
                break
            }
            guard let last = head.popLast() else { break }
            missing.insert(last, at: 0)
        }
        for part in missing where part != "." {
            if part == ".." { _ = components.popLast() } else { components.append(part) }
        }
        let firmlink = ["System", "Volumes", "Data"]
        if components.starts(with: firmlink) { components.removeFirst(firmlink.count) }
        return components
    }

    /// `leading` equals `components` or is a leading part of it, case ignored (APFS is case-insensitive
    /// by default; on a case-sensitive volume this only refuses more).
    static func isLeadingPart(_ leading: [String], of components: [String]) -> Bool {
        leading.count <= components.count
            && zip(leading, components).allSatisfy { pair in pair.0.caseInsensitiveCompare(pair.1) == .orderedSame }
    }

    /// PATH the launcher check covers: the app process PATH, the PATH FloatShell gives pane shells (the
    /// resolved claude folder first) and the login-shell PATH (`loginPath`, FloatShell's cache by default).
    /// nil while the login PATH is unknown: folders only rc files put on PATH (such as ~/bin) would be
    /// missed, so code jobs are refused (fail closed) and a new lookup is requested. No shell is run here.
    private func launcherSearchPath() -> String? {
        let process = ProcessInfo.processInfo.environment
        let path = Self.launcherSearchPath(process: process["PATH"],
                                           pane: FloatShell.environment(process, directory: FloatShell.claudeDirectory)["PATH"],
                                           login: loginPath())
        if path == nil { refreshLoginPath() }
        return path
    }

    /// Pure: the union of the given PATH strings (empty ones skipped); nil without a known login PATH.
    static func launcherSearchPath(process: String?, pane: String?, login: String?) -> String? {
        guard let login, !login.isEmpty else { return nil }
        return [process, pane, login].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ":")
    }

    /// The checked cwd of a code job: refused while the login PATH is unknown, then `codeDirectory`.
    private func checkedCodeDirectory(_ path: String) throws -> String {
        guard let searchPath = launcherSearchPath() else { throw InputError.invalid(Self.loginPathRefusal) }
        return try Self.codeDirectory(path, home: home, searchPath: searchPath, launchedBinaries: launchedBinaries())
    }

    /// Code job arguments. `/tmp` and `$TMPDIR` are taken out of the writable roots: by default
    /// workspace-write lets the job change scripts other sessions run from there.
    static func codeArguments(cwd: String) -> [String] {
        ["exec", "--json",
         "-c", "sandbox_workspace_write.exclude_slash_tmp=true",
         "-c", "sandbox_workspace_write.exclude_tmpdir_env_var=true",
         "-C", cwd, "-s", "workspace-write", "-"]
    }

    /// The interpreter a script launcher starts (its `#!` line), such as the node behind the npm codex
    /// shim: an absolute interpreter as written, or an `env` name looked up on `searchPath` like env does.
    /// nil for a binary launcher or an interpreter that is not found.
    static func scriptInterpreter(_ launcher: String, searchPath: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: launcher) else { return nil }
        defer { try? handle.close() }
        let head = String(decoding: (try? handle.read(upToCount: 512)) ?? Data(), as: UTF8.self)
        guard head.hasPrefix("#!"), let line = head.dropFirst(2).split(separator: "\n").first else { return nil }
        let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" }).map(String.init)
        guard let first = words.first else { return nil }
        guard (first as NSString).lastPathComponent == "env" else { return first }
        guard let name = words.dropFirst().first(where: { !$0.hasPrefix("-") && !$0.contains("=") }) else { return nil }
        if name.hasPrefix("/") { return name }
        return searchPath.components(separatedBy: ":").filter { $0.hasPrefix("/") }
            .map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Every program a job start may run: the codex and agy launchers, claude, and the interpreter each
    /// script launcher names (found on the job environment's PATH).
    private func launchedBinaries() -> [String] {
        let launchers = [executable()?.path, geminiExecutable()?.path,
                         FloatShell.claudeDirectory.map { $0 + "/claude" }].compactMap { $0 }
        let searchPath = environment["PATH"] ?? ""
        return launchers + launchers.compactMap { Self.scriptInterpreter($0, searchPath: searchPath) }
    }

    /// Memory speaker for a job's prompt: the real source, never the controller's or the owner's voice.
    static func promptSpeaker(caller: String?) -> String {
        guard let caller, !caller.isEmpty else { return "exec-job:unknown" }
        guard FloatAPIDispatch.isAPICaller(caller) else { return "exec-job:controller" }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ":._-"))
        var safe = ""
        safe.unicodeScalars.append(contentsOf: caller.unicodeScalars.filter { $0.isASCII && allowed.contains($0) }.prefix(64))
        return "exec-job:" + (safe.isEmpty ? "unknown" : safe)
    }

    /// Item types that are actions Codex performed (recorded for the browse audit trail).
    /// Verified with codex-cli 0.173.0: tool calls emit no separate approval event, only
    /// `item.completed` items such as `mcp_tool_call`.
    static let actionItemTypes: Set<String> = ["mcp_tool_call", "command_execution", "file_change", "web_search"]

    enum State: String { case queued, running, succeeded, failed, blocked, blocked_in, blocked_out, cancelled, timed_out }

    static func handoffOutcome(_ exit: Int32?) -> (state: State, warn: Bool) {
        switch exit {
        case 0: (.succeeded, false)
        case 1: (.succeeded, true)
        case 3: (.blocked_in, false)
        case 4: (.blocked_out, false)
        default: (.failed, false)
        }
    }

    static func verifyOutcome(_ exit: Int32?, warn: Bool) -> (state: State, warn: Bool, message: String?) {
        switch exit {
        case 0: (.succeeded, warn, nil)
        case 1: (.succeeded, true, nil)
        case 4: (.blocked_out, warn, nil)
        default: (.failed, warn, "verify_failed")
        }
    }

    struct Snapshot {
        let id: String
        let client: String
        let cwd: String
        var kind = "code"
        var alternative: String?
        var state: State = .queued
        var startedAt: Date?
        var endedAt: Date?
        var stdout = ""
        var stderr = ""
        var finalMessage = ""
        var message = ""
        var stdoutTruncated = false
        var stderrTruncated = false
        var approvals: [String] = []
        var approvalCount = 0
        var malformedEvents = 0
        var threadID: String?
        var exitStatus: Int32?
        var log: String?
        var warn = false
        /// Memory speaker for the prompt (`exec-job:<caller>`); never part of the JSON answer.
        var promptSpeaker = "exec-job:unknown"

        var json: String {
            var row: [String: Any] = [
                "job_id": id, "client": client, "cwd": cwd, "kind": kind, "state": state.rawValue,
                "started_at": startedAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
                "ended_at": endedAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
                "stdout": stdout, "stderr": stderr, "final_message": finalMessage, "message": message,
                "stdout_truncated": stdoutTruncated, "stderr_truncated": stderrTruncated,
                "malformed_events": malformedEvents, "exit_status": exitStatus as Any? ?? NSNull(),
                "approvals": approvals, "approval_count": approvalCount,
                "provenance": "agent_output"
            ]
            if let threadID { row["thread_id"] = threadID }
            if let alternative { row["alternative"] = alternative }
            if let log { row["log"] = log }
            if kind == "handoff" {
                row["engine"] = client
                if warn { row["warn"] = true }
            }
            guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return "{}" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private final class Job: @unchecked Sendable {
        var result: Snapshot
        var prompt: Data
        let timeout: TimeInterval
        var process: Process?
        var pending = Data()
        var discardingLine = false
        var errorPending = Data()
        var discardingErrorLine = false
        var stdoutBytes = 0
        var stderrBytes = 0
        var output = Data()
        var errors = Data()
        var blockedMessage: String?
        var eventFailure: String?
        var approvalBytes = 0
        var geminiJSON = Data()
        var geminiOverflow = false
        var sessionsRoot: URL?
        var memoryScheduled = false
        var log: FloatClientJobLog?
        var handoff: Handoff?
        var ticket: FloatJobHandoff.Ticket?
        var verifyTimedOut = false
        /// The cwd a code job asked for, checked again right before it starts.
        var requestedCwd: String?
        init(client: String, cwd: String, prompt: String, timeout: TimeInterval, kind: String, promptSpeaker: String) {
            result = Snapshot(id: UUID().uuidString, client: client, cwd: cwd)
            result.kind = kind
            result.promptSpeaker = promptSpeaker
            self.prompt = Data((kind == "browse" ? FloatClientJobs.browsePreamble + "\n" + prompt : prompt).utf8)
            self.timeout = timeout
        }
    }

    private struct Handoff {
        let argv: [String]
        let renderedArgv: [String]
        let verifyArgv: [String]
        let ticketPath: String
        let environment: FloatJobHandoff.Environment
    }

    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    private var queue: [String] = []
    private var active = 0
    private let limit: Int
    private let cap: Int
    private let grace: TimeInterval
    private let executable: @Sendable () -> URL?
    private let geminiExecutable: @Sendable () -> URL?
    private let launcher: @Sendable (Process) throws -> Void
    private let environment: [String: String]
    private let memoryEnabled: @Sendable () -> Bool
    private let memoryRollout: @Sendable (Snapshot, URL) -> URL?
    private let memoryFeed: @Sendable ([String], Bool) -> Void
    private let browseDirectory: @Sendable () throws -> String
    private let gitDirectory: @Sendable () -> String?
    private let home: String
    private let loginPath: @Sendable () -> String?
    private let refreshLoginPath: @Sendable () -> Void
    private let logDirectory: FloatClientJobLog.Directory?
    private let handoffEvent: @Sendable (Snapshot) -> Void

    /// Dedicated empty folder for browse jobs: Codex refuses to run outside a git
    /// repository, and browse work needs no code checkout. Never skips that check.
    static func prepareBrowseDirectory(at url: URL) throws -> String {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = url.standardizedFileURL.path
        try secureBrowseDirectory(path)
        guard !FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) else { return path }
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-q", "-b", "main", path]
        git.standardOutput = FileHandle.nullDevice
        git.standardError = FileHandle.nullDevice
        try git.run()
        git.waitUntilExit()
        guard git.terminationStatus == 0 else { throw InputError.invalid("Could not prepare the browse folder") }
        return path
    }

    /// The browse folder itself (lstat, so a link is refused) must be a directory owned by this user;
    /// its mode is forced to 0700.
    static func secureBrowseDirectory(_ path: String) throws {
        var info = Darwin.stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw InputError.invalid("The browse folder must be a real folder owned by this user")
        }
        if info.st_mode & 0o7777 != 0o700 {
            guard chmod(path, 0o700) == 0 else { throw InputError.invalid("Could not secure the browse folder") }
        }
    }

    /// Names in the browse folder other than its `.git`, such as an AGENTS.md planted for the next job.
    /// Names are shown as data: printable ASCII only, each and the list bounded.
    static func foreignBrowseEntries(_ path: String) throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: path).filter { $0 != ".git" }.sorted()
        let shown: [String] = names.prefix(10).map { name in
            var safe = ""
            safe.unicodeScalars.append(contentsOf: name.unicodeScalars.prefix(64).map { scalar -> Unicode.Scalar in
                scalar.value >= 0x20 && scalar.value < 0x7F ? scalar : "?"
            })
            return safe
        }
        return shown + (names.count > 10 ? ["\(names.count - 10) more"] : [])
    }

    static func defaultBrowseDirectory() throws -> String {
        try prepareBrowseDirectory(at: FloatPaths.supportDirectory.appendingPathComponent("codex-browse", isDirectory: true))
    }

    init(concurrency: Int = 2, outputCap: Int = 262_144, grace: TimeInterval = 1,
         environment: [String: String] = ProcessInfo.processInfo.environment,
         home: String = NSHomeDirectory(),
         loginPath: @escaping @Sendable () -> String? = { FloatShell.loginShellPath },
         refreshLoginPath: @escaping @Sendable () -> Void = { FloatShell.refreshLoginPathIfNeeded() },
         executable: @escaping @Sendable () -> URL? = {
             FloatShell.clientDirectory("codex").map { URL(fileURLWithPath: $0).appendingPathComponent("codex") }
         }, launcher: @escaping @Sendable (Process) throws -> Void = { try $0.run() },
         browseDirectory: @escaping @Sendable () throws -> String = { try FloatClientJobs.defaultBrowseDirectory() },
         gitDirectory: @escaping @Sendable () -> String? = { FloatClientJobs.activeGitDirectory },
         geminiExecutable: @escaping @Sendable () -> URL? = {
             FloatShell.clientDirectory("agy").map { URL(fileURLWithPath: $0).appendingPathComponent("agy") }
         }, memoryEnabled: @escaping @Sendable () -> Bool = {
             FloatMemory.isEnabled && FloatMemory.cliURL != nil
         }, memoryFeed: @escaping @Sendable ([String], Bool) -> Void = { args, ownerToken in
             FloatMemoryCLI.run(args, ownerToken: ownerToken)
         }, memoryRollout: @escaping @Sendable (Snapshot, URL) -> URL? = { job, root in
             FloatClientJobs.rollout(for: job, sessionsRoot: root)
         }, logDirectory: FloatClientJobLog.Directory? = nil,
         handoffEvent: @escaping @Sendable (Snapshot) -> Void = { FloatEvents.recordAltJobDone($0) }) {
        self.memoryRollout = memoryRollout
        self.memoryEnabled = memoryEnabled
        self.memoryFeed = memoryFeed
        limit = max(1, concurrency)
        cap = max(256, outputCap)
        self.grace = max(0.01, grace)
        self.environment = environment
        self.executable = executable
        self.geminiExecutable = geminiExecutable
        self.launcher = launcher
        self.browseDirectory = browseDirectory
        self.gitDirectory = gitDirectory
        self.home = home
        self.loginPath = loginPath
        self.refreshLoginPath = refreshLoginPath
        self.logDirectory = logDirectory
        self.handoffEvent = handoffEvent
        if let logDirectory {
            removeOrphanTickets(support: logDirectory.url.deletingLastPathComponent())
        }
    }

    /// Remove stale orphan handoff tickets left after a crash: regular files named `<uuid>.md` in the
    /// ticket directory older than the maximum job timeout plus 120 seconds whose writer lock is free.
    private func removeOrphanTickets(support: URL) {
        let url = FloatJobHandoff.ticketDirectory(support: support)
        let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent = open(support.path, directoryFlags)
        guard parent >= 0 else { return }
        defer { close(parent) }
        let directory = openat(parent, url.lastPathComponent, directoryFlags)
        guard directory >= 0 else { return }
        var owner = Darwin.stat()
        guard fstat(directory, &owner) == 0, owner.st_uid == getuid(),
              let entries = fdopendir(directory) else {
            close(directory)
            return
        }
        defer { closedir(entries) }
        let cutoff = Date().addingTimeInterval(-(FloatClientJobs.maximumTimeout + 120))
        while let next = readdir(entries) {
            let length = Int(next.pointee.d_namlen)
            let name = withUnsafeBytes(of: next.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            guard name.hasSuffix(".md"), FloatClientJobLog.validID(String(name.dropLast(3))) else { continue }
            var info = Darwin.stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { continue }
            let mtime = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
            guard mtime < cutoff else { continue }
            let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var opened = Darwin.stat(), entry = Darwin.stat()
            guard flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &opened) == 0,
                  opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
                  fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                  entry.st_dev == info.st_dev, entry.st_ino == info.st_ino else { continue }
            _ = unlinkat(directory, name, 0)
        }
    }

    enum InputError: LocalizedError {
        case invalid(String)
        var errorDescription: String? { if case .invalid(let message) = self { return message }; return nil }
    }

    func start(client: String, cwd requested: String?, prompt: String, timeout: TimeInterval? = nil,
               kind: String = "code", caller: String? = nil) throws -> Snapshot {
        guard kind == "code" || kind == "browse" else {
            throw InputError.invalid("kind must be code or browse")
        }
        guard client == "codex" || client == "gemini" else { throw InputError.invalid("Unsupported client: \(client)") }
        guard client != "gemini" || kind == "code" else {
            throw InputError.invalid("Gemini supports code jobs only")
        }
        // The Gemini prompt travels as one argv element; stay well under ARG_MAX.
        guard client != "gemini" || prompt.utf8.count <= Self.geminiPromptLimit else {
            throw InputError.invalid("Gemini prompt must be at most \(Self.geminiPromptLimit) UTF-8 bytes")
        }
        // Code jobs work in the caller's checkout (checked by codeDirectory). Browse jobs always use their
        // own folder: a caller-supplied cwd is ignored, so untrusted pages never get a writable home or repo.
        let cwd: String
        if kind == "browse" {
            cwd = try browseDirectory()
            var directory: ObjCBool = false
            guard cwd.hasPrefix("/"), !cwd.contains("\0"),
                  FileManager.default.fileExists(atPath: cwd, isDirectory: &directory), directory.boolValue else {
                throw InputError.invalid("Could not prepare the browse folder")
            }
            try Self.secureBrowseDirectory(cwd)
            // Codex reads instruction files (AGENTS.md and the like) from its cwd; the folder holds only .git.
            // Foreign files are reported, never deleted: the job is refused until someone removes them.
            let foreign = try Self.foreignBrowseEntries(cwd)
            guard foreign.isEmpty else {
                Self.logger.error("browse job refused: foreign files in browse folder: \(foreign.joined(separator: ", "), privacy: .public)")
                throw InputError.invalid("Browse job refused: the browse folder holds files Floaterm did not put there ("
                                         + foreign.joined(separator: ", ") + "). Remove them, then retry.")
            }
        } else {
            guard let requested else { throw InputError.invalid("cwd is required for code jobs") }
            cwd = try checkedCodeDirectory(requested)
        }
        let seconds = timeout ?? Self.defaultTimeout
        guard seconds.isFinite, seconds > 0, seconds <= Self.maximumTimeout else {
            throw InputError.invalid("timeout_seconds must be > 0 and <= 1800")
        }
        guard !prompt.isEmpty, prompt.utf8.count <= 1_048_576 else {
            throw InputError.invalid("prompt must contain 1...1048576 UTF-8 bytes")
        }
        // A code job keeps codeDirectory's realpath as is: standardizedFileURL would turn /private/var back
        // into the /var symlink, so the job would not run in the exact folder that was checked.
        let job = Job(client: client, cwd: kind == "browse" ? URL(fileURLWithPath: cwd).standardizedFileURL.path : cwd,
                      prompt: prompt, timeout: seconds, kind: kind, promptSpeaker: Self.promptSpeaker(caller: caller))
        if kind == "code" { job.requestedCwd = requested }
        return try enqueue(job)
    }

    func startHandoff(_ args: [String: Any], caller: String? = nil, environment: FloatJobHandoff.Environment = .init())
        throws -> Snapshot {
        let request = try FloatJobHandoff.prepare(args, environment: environment)
        if let caller, FloatAPIDispatch.isAPICaller(caller) {
            guard let approved = args[FloatAPIOwnerAsk.engineApprovalKey] as? FloatJobHandoff.Approval,
                  approved.matches(request.approval) else {
                throw InputError.invalid("alt_engine_approval_changed")
            }
        }
        let job = Job(client: request.engine, cwd: request.folder, prompt: request.ticket, timeout: request.timeout,
                      kind: "handoff", promptSpeaker: Self.promptSpeaker(caller: caller))
        let support = logDirectory?.url.deletingLastPathComponent() ?? FloatPaths.supportDirectory
        let ticket = FloatJobHandoff.ticketPath(support: support, id: job.result.id)
        let ticketDirectory = URL(fileURLWithPath: ticket).deletingLastPathComponent()
        guard !Self.isLeadingPart(Self.comparableComponents(request.folder),
                                  of: Self.comparableComponents(ticketDirectory.path)) else {
            throw InputError.invalid("folder_too_broad")
        }
        let rendered = try FloatJobHandoff.renderArgv(request.argv, folder: request.folder, ticket: ticket)
        _ = try FloatJobHandoff.renderArgv(request.verifyArgv, folder: request.folder, ticket: ticket)
        job.handoff = Handoff(argv: request.argv, renderedArgv: rendered, verifyArgv: request.verifyArgv,
                              ticketPath: ticket, environment: environment)
        return try enqueue(job) {
            job.ticket = try FloatJobHandoff.writeTicket(job.prompt, support: support, id: job.result.id)
        }
    }

    private func enqueue(_ job: Job, prepare: () throws -> Void = {}) throws -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        pruneFinishedLocked()
        // Live jobs only: kept finished results never count, but a stopped job whose process has not exited yet does.
        let live = jobs.values.lazy.filter {
            $0.result.state == .queued || $0.result.state == .running || $0.process?.isRunning == true
        }.count
        guard live < 256 else {
            throw InputError.invalid("Too many queued or running jobs (256); retry later")
        }
        try prepare()
        if let logDirectory {
            let client = job.result.kind == "handoff"
                ? FloatClientJobLog.terminalSafe(FloatRedact.redact(FloatAltEngine.oneLine(job.result.client)))
                : job.result.client
            job.log = logDirectory.create(id: job.result.id, kind: job.result.kind, client: client,
                                         hasVerifier: job.handoff != nil)
            if job.log == nil { Self.logger.warning("Could not create client job log") }
        }
        jobs[job.result.id] = job
        queue.append(job.result.id)
        let snapshot = job.result
        scheduleLocked()
        return snapshot
    }

    func status(_ id: String) -> Snapshot? {
        lock.lock(); defer { lock.unlock() }
        guard let job = jobs[id] else { return nil }
        var snapshot = job.result
        snapshot.stdout = bounded(String(decoding: job.output, as: UTF8.self))
        snapshot.stderr = bounded(String(decoding: job.errors, as: UTF8.self))
        if job.log != nil { snapshot.log = logDirectory?.existingLog(id: id)?.path }
        return snapshot
    }

    func viewLog(_ id: String) -> Result<URL, FloatJobViewTools.Refusal> {
        lock.lock(); defer { lock.unlock() }
        guard let job = jobs[id] else { return .failure(.unknownJob) }
        guard job.log != nil, let url = logDirectory?.existingLog(id: id) else { return .failure(.noLog) }
        return .success(url)
    }

    @discardableResult func cancel(_ id: String) -> Snapshot? {
        lock.lock(); defer { lock.unlock() }
        guard let job = jobs[id] else { return nil }
        stopLocked(job, state: .cancelled)
        return job.result
    }

    /// Finished results kept for status reads; older ones (and their buffered output) are dropped.
    static let finishedKeep = 64

    /// Drops the oldest finished jobs beyond `finishedKeep`. Queued and running jobs are never touched.
    private func pruneFinishedLocked() {
        let finished = jobs.values.filter { $0.result.state != .queued && $0.result.state != .running }
        guard finished.count > Self.finishedKeep else { return }
        let oldest = finished.sorted { ($0.result.endedAt ?? .distantPast) < ($1.result.endedAt ?? .distantPast) }
        for job in oldest.prefix(finished.count - Self.finishedKeep) where job.process?.isRunning != true {
            jobs.removeValue(forKey: job.result.id)
        }
    }

    private func scheduleLocked() {
        while active < limit, !queue.isEmpty {
            let id = queue.removeFirst()
            guard let job = jobs[id], job.result.state == .queued else { continue }
            active += 1
            job.result.state = .running
            job.result.startedAt = Date()
            DispatchQueue.global(qos: .utility).async { self.execute(id) }
        }
    }

    private func stopLocked(_ job: Job, state: State) {
        guard job.result.state == .queued || job.result.state == .running else { return }
        // These jobs have no child to drain and will not reach finishLocked.
        let hasChild = job.process != nil
        if !hasChild {
            job.ticket = nil
            job.log?.finish(outcome: state, exit: nil)
        }
        job.result.state = state
        job.result.endedAt = Date()
        job.prompt = Data()
        if !hasChild, job.handoff != nil { handoffEvent(job.result) }
        if let process = job.process { terminateLocked(process, job: job) }
    }

    private func terminateLocked(_ process: Process, job: Job) {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) { [self] in
            lock.lock(); defer { lock.unlock() }
            // Never signal a PID after waitUntilExit has reaped this child.
            if job.process === process, process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        }
    }

    static func childEnvironment(_ environment: [String: String], stripSecrets: Bool) -> [String: String] {
        var env = FloatClientAdapters.isolatedEnvironment(environment)
        // Exec children have no authority to impersonate a pane MCP helper.
        for key in env.keys.filter({ $0.hasPrefix("FLOATTERM_") }) { env.removeValue(forKey: key) }
        if stripSecrets {
            for key in env.keys.filter({ key in
                ["KEY", "TOKEN", "SECRET", "PASSWORD"].contains(where: key.uppercased().contains)
            }) { env.removeValue(forKey: key) }
        }
        return env
    }

    /// Allow-listed environment for handoff jobs and their verifier: only PATH, HOME, USER, LOGNAME, SHELL,
    /// TMPDIR, LANG, TERM and LC_* names survive. No keys, tokens, secrets or pane identifiers leak in.
    static func handoffEnvironment(_ environment: [String: String]) -> [String: String] {
        let allow: (String) -> Bool = { key in
            switch key {
            case "PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "TERM": return true
            default: return key.hasPrefix("LC_")
            }
        }
        return environment.filter { allow($0.key) }
    }

    private func execute(_ id: String) {
        let process = Process()
        let input = Pipe(), output = Pipe(), errors = Pipe()
        // Resolved before the lock: the first lookup runs `xcode-select -p` (cached after that).
        let browseGit = gitDirectory()
        lock.lock()
        guard let job = jobs[id], job.result.state == .running else {
            active -= 1; scheduleLocked(); lock.unlock(); return
        }
        let isHandoff = job.handoff != nil
        let isGemini = !isHandoff && job.result.client == "gemini"
        let handoffExecutable = job.handoff.flatMap { $0.renderedArgv.first }.map { URL(fileURLWithPath: $0) }
        guard let path = isHandoff ? handoffExecutable : (isGemini ? geminiExecutable() : executable()),
              path.path.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: path.path) else {
            job.result.message = isHandoff ? "alt_engine_invalid_executable"
                : (isGemini ? "Antigravity executable (agy) not found" : "Codex executable not found")
            finishLocked(job, status: nil); lock.unlock(); return
        }
        // A queued code job may wait minutes; a folder on its path can be swapped for a link meanwhile.
        // Check again right before the start and run only when the answer is the very same realpath.
        if job.result.kind == "code" {
            let again = try? checkedCodeDirectory(job.requestedCwd ?? "")
            guard let again, again == job.result.cwd else {
                job.result.message = "cwd changed or is no longer allowed since the job was queued; job not started"
                finishLocked(job, status: nil); lock.unlock(); return
            }
        }
        process.executableURL = path
        if let handoff = job.handoff {
            process.arguments = Array(handoff.renderedArgv.dropFirst())
        } else if isGemini {
            // Verified with agy 1.5.23: `plan` only drafts a plan and waits for approval, while
            // `accept-edits` with --sandbox edits files and completes in print mode.
            // Text stdin is not documented; keep the prompt as one argv element.
            process.arguments = ["-p", String(decoding: job.prompt, as: UTF8.self),
                                 "--output-format", "json", "--mode", "accept-edits", "--sandbox"]
        } else if job.result.kind == "browse" {
            process.arguments = Self.browseArguments(cwd: job.result.cwd, home: home, codexHome: environment["CODEX_HOME"],
                                                     path: environment["PATH"], gitDirectory: browseGit)
        } else {
            process.arguments = Self.codeArguments(cwd: job.result.cwd)
        }
        process.currentDirectoryURL = URL(fileURLWithPath: job.result.cwd)
        let env: [String: String] = if isHandoff {
            Self.handoffEnvironment(environment)
        } else {
            Self.childEnvironment(environment, stripSecrets: isGemini)
        }
        process.environment = env
        if !isGemini {
            job.sessionsRoot = URL(fileURLWithPath: env["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex",
                                   relativeTo: process.currentDirectoryURL).appendingPathComponent("sessions", isDirectory: true)
        }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        // The handoff prompt is already in the ticket provided by argv.
        let prompt = isGemini || isHandoff ? Data() : job.prompt
        job.prompt = Data()
        if let handoff = job.handoff {
            do {
                try validateHandoff(handoff, job: job)
            } catch {
                job.result.message = (error as? InputError)?.localizedDescription ?? "alt_engine_invalid_config"
                finishLocked(job, status: nil); lock.unlock(); return
            }
        }
        do { try launcher(process) } catch {
            job.result.message = bounded(error.localizedDescription)
            finishLocked(job, status: nil); lock.unlock(); return
        }
        job.process = process
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + job.timeout) { [self] in
            lock.lock(); defer { lock.unlock() }
            if job.process === process, job.handoff == nil || process.isRunning {
                stopLocked(job, state: .timed_out)
            }
        }
        drain(process, job: job, input: input, output: output, errors: errors, prompt: prompt)
        lock.lock()
        if isGemini { parseGeminiDocument(job) }
        flushOutputLocked(job)
        let status = process.terminationStatus
        let exited = process.terminationReason == .exit
        let outcome = Self.handoffOutcome(exited ? status : nil)
        var verification: (state: State, warn: Bool, message: String?)?
        if job.result.state == .running, outcome.state == .succeeded,
           let handoff = job.handoff {
            let exit = verifyLocked(handoff, job: job, after: process)
            verification = Self.verifyOutcome(exit, warn: outcome.warn)
        }
        job.process = nil
        finishLocked(job, status: status, exited: exited, verification: verification)
        lock.unlock()
    }

    private func validateHandoff(_ handoff: Handoff, job: Job) throws {
        let engine = try FloatJobHandoff.confirmedEngine(job.result.client, environment: handoff.environment)
        guard FloatJobHandoff.sameArgv(engine.argv, handoff.argv),
              FloatJobHandoff.sameArgv(engine.verifyArgv, handoff.verifyArgv) else {
            throw InputError.invalid("alt_engine_approval_changed")
        }
        let folder = try FloatJobHandoff.checkedFolder(job.result.cwd, environment: handoff.environment)
        guard folder.utf8.elementsEqual(job.result.cwd.utf8) else {
            throw InputError.invalid("invalid_folder")
        }
    }

    /// Called with the lock held. Releases it while waiting for the verifier and its output.
    private func verifyLocked(_ handoff: Handoff, job: Job, after primary: Process) -> Int32? {
        let process = Process()
        let output = Pipe(), errors = Pipe()
        job.log?.beginVerification()
        do {
            try validateHandoff(handoff, job: job)
            let argv = try FloatJobHandoff.renderArgv(handoff.verifyArgv, folder: job.result.cwd,
                                                     ticket: handoff.ticketPath)
            process.executableURL = URL(fileURLWithPath: argv[0])
            process.arguments = Array(argv.dropFirst())
            process.currentDirectoryURL = primary.currentDirectoryURL
            process.environment = Self.handoffEnvironment(environment)
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = errors
            try launcher(process)
        } catch {
            return nil
        }
        job.process = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 120) { [self] in
            lock.lock(); defer { lock.unlock() }
            guard job.process === process, job.result.state == .running, process.isRunning else { return }
            job.verifyTimedOut = true
            terminateLocked(process, job: job)
        }
        lock.unlock()
        drain(process, job: job, input: nil, output: output, errors: errors, isVerification: true)
        lock.lock()
        flushOutputLocked(job, isVerification: true)
        return !job.verifyTimedOut && process.terminationReason == .exit ? process.terminationStatus : nil
    }

    private func drain(_ process: Process, job: Job, input: Pipe?, output: Pipe, errors: Pipe,
                       prompt: Data = Data(), isVerification: Bool = false) {
        let readers = DispatchGroup()
        for (pipe, isError) in [(output, false), (errors, true)] {
            readers.enter()
            DispatchQueue.global(qos: .utility).async { [self] in
                let handle = pipe.fileHandleForReading
                let descriptor = handle.fileDescriptor
                _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
                var bytes = [UInt8](repeating: 0, count: 8192)
                var postExitBytes = 0
                var drainDeadline: Date?
                while true {
                    let exited = !process.isRunning
                    if exited {
                        if drainDeadline == nil { drainDeadline = Date().addingTimeInterval(0.25) }
                        // Storage size and drain budget are independent; small tails still see final events.
                        if postExitBytes >= 1_048_576 || drainDeadline.map({ Date() >= $0 }) == true {
                            lock.lock()
                            if isError { job.result.stderrTruncated = true }
                            else { job.result.stdoutTruncated = true }
                            lock.unlock()
                            break
                        }
                    }
                    let count = Darwin.read(descriptor, &bytes, bytes.count)
                    if count > 0 {
                        if exited { postExitBytes += count }
                        lock.lock()
                        consume(Data(bytes.prefix(count)), job: job, isError: isError, isVerification: isVerification)
                        lock.unlock()
                    } else if count == 0 { break }
                    else if errno == EAGAIN || errno == EINTR {
                        // Descendants may inherit the pipe; never wait for them after our child exits.
                        if !process.isRunning { break }
                        Thread.sleep(forTimeInterval: 0.01)
                    } else { break }
                }
                try? handle.close()
                readers.leave()
            }
        }
        // A pipe writer may block on large prompts; keep cancellation and draining independent.
        if let input {
            DispatchQueue.global(qos: .utility).async {
                try? input.fileHandleForWriting.write(contentsOf: prompt)
                try? input.fileHandleForWriting.close()
            }
        }
        process.waitUntilExit()
        readers.wait()
    }

    private func flushOutputLocked(_ job: Job, isVerification: Bool = false) {
        if !job.pending.isEmpty, !job.discardingLine {
            collectLine(job.pending, job: job, isError: false, isVerification: isVerification)
        }
        if !job.errorPending.isEmpty, !job.discardingErrorLine {
            collectLine(job.errorPending, job: job, isError: true, isVerification: isVerification)
        }
        job.pending = Data()
        job.errorPending = Data()
        job.discardingLine = false
        job.discardingErrorLine = false
    }

    private func finishLocked(_ job: Job, status: Int32?, exited: Bool = true,
                              verification: (state: State, warn: Bool, message: String?)? = nil) {
        job.result.exitStatus = status
        job.result.stdout = bounded(String(decoding: job.output, as: UTF8.self))
        job.result.stderr = bounded(String(decoding: job.errors, as: UTF8.self))
        if job.result.state == .running, job.handoff != nil {
            let outcome = Self.handoffOutcome(exited ? status : nil)
            job.result.state = verification?.state ?? outcome.state
            job.result.warn = verification?.warn ?? outcome.warn
            if let message = verification?.message { job.result.message = message }
            job.result.endedAt = Date()
        } else if job.result.state == .running {
            let refusal = job.blockedMessage ?? refusalMessage(job.result.stderr)
            if let refusal {
                job.result.state = .blocked
                job.result.message = bounded(refusal)
                if job.result.kind == "browse" {
                    let prefix = "approval_required: "
                    job.result.message = prefix + bounded(refusal, limit: cap - prefix.utf8.count)
                    job.result.alternative = "open a Codex pane and send the task so a human approves browser prompts"
                }
            } else {
                job.result.state = status == 0 && job.eventFailure == nil ? .succeeded : .failed
                if let failure = job.eventFailure { job.result.message = bounded(failure) }
            }
            job.result.endedAt = Date()
        }
        job.ticket = nil
        job.log?.finish(outcome: job.result.state, exit: status)
        if job.handoff != nil { handoffEvent(job.result) }
        scheduleMemoryLocked(job)
        active -= 1
        scheduleLocked()
    }

    /// Called only after the child exits and both output pipes have been drained.
    /// Only Codex code jobs feed memory.
    private func scheduleMemoryLocked(_ job: Job) {
        guard job.result.client == "codex", job.result.kind == "code", !job.memoryScheduled,
              job.result.threadID != nil, let root = job.sessionsRoot else { return }
        job.memoryScheduled = true
        let snapshot = job.result
        DispatchQueue.global(qos: .utility).async { [self] in
            guard memoryEnabled(), let path = memoryRollout(snapshot, root) else { return }
            memoryFeed(["feed-transcript", "--final", "--client", "codex", "--key",
                        FloatMemoryText.bundleKey(role: "peer", paneID: snapshot.id), "--speaker", "peer",
                        "--prompt-speaker", snapshot.promptSpeaker, path.path], false)
        }
    }

    /// Only this job's exact thread suffix, in its bounded local-date folders.
    static func rollout(for job: Snapshot, sessionsRoot: URL, calendar: Calendar = .current) -> URL? {
        guard let threadID = job.threadID, let start = job.startedAt, let end = job.endedAt,
              let previous = calendar.date(byAdding: .day, value: -1, to: start) else { return nil }
        let root = sessionsRoot.resolvingSymlinksInPath().standardizedFileURL
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy/MM/dd"
        let days = Set([start, end, previous].map { formatter.string(from: $0) })
        var matches: [URL] = []
        for day in days {
            let folder = sessionsRoot.appendingPathComponent(day, isDirectory: true)
            guard folder.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root.path + "/"),
                  let files = try? FileManager.default.contentsOfDirectory(at: folder,
                      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { continue }
            for file in files {
                let name = file.lastPathComponent
                guard name.hasPrefix("rollout-"), name.dropFirst("rollout-".count).hasSuffix("-" + threadID + ".jsonl"),
                      let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                let resolved = file.resolvingSymlinksInPath().standardizedFileURL
                guard resolved.path.hasPrefix(root.path + "/") else { continue }
                matches.append(resolved)
            }
        }
        return matches.count == 1 ? matches.first : nil
    }

    private func bounded(_ text: String, limit: Int? = nil) -> String {
        let budget = limit ?? cap
        var value = String(decoding: Data(FloatRedact.redact(text).utf8).suffix(budget), as: UTF8.self)
        while value.utf8.count > budget { value.removeFirst() }
        return value
    }

    private func consume(_ data: Data, job: Job, isError: Bool, isVerification: Bool) {
        let isGemini = job.handoff == nil && job.result.client == "gemini"
        if isGemini, !isError {
            if !job.geminiOverflow, job.geminiJSON.count + data.count <= cap { job.geminiJSON.append(data) }
            else { job.geminiOverflow = true }
        }
        if isError {
            job.stderrBytes = min(cap + 1, job.stderrBytes + data.count)
            job.result.stderrTruncated = job.result.stderrTruncated || job.stderrBytes > cap
        } else {
            job.stdoutBytes = min(cap + 1, job.stdoutBytes + data.count)
            job.result.stdoutTruncated = job.result.stdoutTruncated || job.stdoutBytes > cap
        }
        var pending = isError ? job.errorPending : job.pending
        var discarding = isError ? job.discardingErrorLine : job.discardingLine
        if isError { job.errorPending = Data() } else { job.pending = Data() }
        for byte in data {
            if byte == 10 {
                if !discarding, !pending.isEmpty {
                    collectLine(pending, job: job, isError: isError, isVerification: isVerification)
                }
                pending.removeAll(keepingCapacity: true)
                discarding = false
            } else if !discarding {
                if pending.count < cap { pending.append(byte) }
                else {
                    // Never expose a fragment whose secret prefix may have been dropped.
                    if job.handoff == nil, (isError || isGemini),
                       (isGemini
                        ? geminiRefusal(String(decoding: pending, as: UTF8.self))
                        : refusalMessage(String(decoding: pending, as: UTF8.self))) != nil {
                        job.blockedMessage = isGemini
                            ? "Approval/interaction refusal in overlong line (message truncated)"
                            : "Approval/interaction refusal in overlong stderr line (message truncated)"
                    }
                    pending.removeAll(keepingCapacity: true)
                    discarding = true
                    if isError { job.result.stderrTruncated = true }
                    else { job.result.malformedEvents += 1; job.result.stdoutTruncated = true }
                    appendSafe("[overlong line omitted]", job: job, isError: isError)
                }
            }
        }
        if isError { job.errorPending = pending; job.discardingErrorLine = discarding }
        else { job.pending = pending; job.discardingLine = discarding }
    }

    private func collectLine(_ data: Data, job: Job, isError: Bool, isVerification: Bool) {
        let text = String(decoding: data, as: UTF8.self)
        if job.handoff != nil {
            if !isVerification, !isError, job.result.client == "codex" { parse(data, job: job) }
            appendSafe(text, job: job, isError: isError)
            return
        }
        recordApproval(data, job: job)
        if isError {
            if let refusal = refusalMessage(text) { job.blockedMessage = bounded(refusal) }
        } else if job.result.client != "gemini" { parse(data, job: job) }
        if job.result.client == "gemini",
           (try? JSONSerialization.jsonObject(with: data)) == nil,
           let refusal = geminiRefusal(text) {
            job.blockedMessage = bounded(refusal)
        }
        appendSafe(text, job: job, isError: isError)
    }

    private func appendSafe(_ text: String, job: Job, isError: Bool) {
        let redacted = FloatRedact.redact(text) + "\n"
        let safe = Data(redacted.utf8)
        if isError {
            job.errors.append(safe); job.errors = Data(job.errors.suffix(cap))
        } else {
            job.output.append(safe); job.output = Data(job.output.suffix(cap))
        }
        job.log?.append(redacted)
    }

    private func refusalMessage(_ text: String) -> String? {
        let lower = text.lowercased()
        let markers = ["requires approval", "approval required", "approval_required", "approval policy",
                       "requires interaction", "interactive input", "unsupported interaction", "not a terminal"]
        return markers.contains(where: lower.contains) ? text : nil
    }

    // Exact CLI event names are unverified; inspect nested objects without interpreting decisions.
    private func isApprovalEvent(_ value: Any) -> Bool {
        if let object = value as? [String: Any] {
            for (key, value) in object {
                let field = key.lowercased()
                if ["decision", "approved", "denied"].contains(field) { return true }
                if field == "type", let type = value as? String,
                   ["approval", "review", "guardian"].contains(where: type.lowercased().contains) { return true }
                if isApprovalEvent(value) { return true }
            }
        } else if let array = value as? [Any] {
            return array.contains(where: isApprovalEvent)
        }
        return false
    }

    /// The action itself, verbatim, without its (possibly page-sized) result payload.
    private func actionRecord(_ object: Any) -> String? {
        guard let event = object as? [String: Any], event["type"] as? String == "item.completed",
              let item = event["item"] as? [String: Any], let type = item["type"] as? String,
              Self.actionItemTypes.contains(type) else { return nil }
        var action = item
        action.removeValue(forKey: "result")
        action.removeValue(forKey: "aggregated_output")
        let row: [String: Any] = ["type": "item.completed", "item": action]
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func recordApproval(_ data: Data, job: Job) {
        guard job.result.kind == "browse", let object = try? JSONSerialization.jsonObject(with: data) else { return }
        let raw: String
        if isApprovalEvent(object) { raw = String(decoding: data, as: UTF8.self) }
        else if let action = actionRecord(object) { raw = action }
        else { return }
        job.result.approvalCount += 1
        let line = FloatRedact.redact(raw)
        // Keep complete redacted lines, newest first in retention priority, in arrival order.
        guard line.utf8.count <= cap else { return }
        job.result.approvals.append(line)
        job.approvalBytes += line.utf8.count
        while job.approvalBytes > cap || job.result.approvals.count > 256 {
            job.approvalBytes -= job.result.approvals.removeFirst().utf8.count
        }
    }

    private func geminiRefusal(_ text: String) -> String? {
        if let refusal = refusalMessage(text) { return refusal }
        let lower = text.lowercased()
        let markers = ["permission denied", "permission required", "permission request", "permission prompt",
                       "tool denied", "tool call denied", "shell denied", "not allowed", "do you want to allow", "permission_denied"]
        return markers.contains(where: lower.contains) ? text : nil
    }

    private func parseGeminiDocument(_ job: Job) {
        if !job.geminiOverflow,
           (try? JSONSerialization.jsonObject(with: job.geminiJSON)) is [String: Any] {
            parseGemini(job.geminiJSON, job: job)
        } else {
            for line in job.geminiJSON.split(separator: 10) { parseGemini(Data(line), job: job) }
            if job.geminiOverflow { job.result.malformedEvents += 1 }
        }
        job.geminiJSON = Data()
    }

    // Candidate JSON fields only: installed help documents formats, not the result schema.
    private func parseGemini(_ data: Data, job: Job) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            job.result.malformedEvents += 1; return
        }
        let message = object["message"] as? String ?? (object["error"] as? [String: Any])?["message"] as? String
            ?? object["error"] as? String
        if let text = object["result"] as? String ?? object["response"] as? String {
            job.result.finalMessage = bounded(text)
        }
        if let message, let refusal = geminiRefusal(message) { job.blockedMessage = bounded(refusal) }
        if let denials = object["permission_denials"] as? [Any], !denials.isEmpty {
            job.blockedMessage = bounded(message ?? String(decoding: data, as: UTF8.self))
        }
        // Verified shape (agy 1.5.23 json): {"status":"SUCCESS","response":...}.
        if let status = object["status"] as? String, status != "SUCCESS", job.blockedMessage == nil {
            job.eventFailure = bounded(message ?? "Antigravity status: \(status)")
        }
        if object["is_error"] as? Bool == true || object["error"] != nil {
            job.eventFailure = bounded(message ?? "Antigravity reported an error")
        }
    }

    private func parse(_ data: Data, job: Job) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { job.result.malformedEvents += 1; return }
        if job.result.client == "codex", job.result.threadID == nil, type == "thread.started",
           let threadID = object["thread_id"] as? String,
           threadID.range(of: "[0-9a-fA-F-]{8,64}", options: .regularExpression) == threadID.startIndex..<threadID.endIndex {
            job.result.threadID = threadID
        }
        if type == "item.completed", let item = object["item"] as? [String: Any],
           item["type"] as? String == "agent_message", let text = item["text"] as? String {
            job.result.finalMessage = bounded(text)
        }
        let error = object["error"] as? [String: Any]
        let item = object["item"] as? [String: Any]
        let itemError = item?["error"] as? [String: Any]
        let message = object["message"] as? String ?? error?["message"] as? String
            ?? object["error"] as? String ?? itemError?["message"] as? String
            ?? item?["message"] as? String ?? object["reason"] as? String
        let diagnostic = message ?? item?["aggregated_output"] as? String
        if let diagnostic, let refusal = refusalMessage(diagnostic) { job.blockedMessage = bounded(refusal) }
        if type == "approval_required" || type == "unsupported_interaction" {
            job.blockedMessage = bounded(message ?? type)
        }
        if type == "error" || type == "turn.failed" || item?["type"] as? String == "error" {
            job.eventFailure = bounded(message ?? type)
        }
    }
}

/// A bounded transcript of the same redacted records fed to the in-memory tails.
/// Accessed under the job store's lock.
final class FloatClientJobLog {
    static func validID(_ id: String) -> Bool {
        id.utf8.count == 36 && UUID(uuidString: id) != nil
    }

    static func terminalSafe(_ text: String) -> String {
        var safe = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            // C0 except \t and \n, DEL, and C1 (e.g. U+009B CSI), so no control reaches the viewing pane.
            case 0...8, 11...31, 127...159:
                safe += String(format: "<U+%04X>", scalar.value)
            default:
                safe.unicodeScalars.append(scalar)
            }
        }
        return safe
    }

    struct Directory {
        let url: URL
        let cap: Int
        let keep: Int

        init(base: URL, cap: Int = 2 * 1024 * 1024, keep: Int = 50) {
            url = base.resolvingSymlinksInPath().appendingPathComponent("client-jobs", isDirectory: true)
            self.cap = cap
            self.keep = keep
        }

        func create(id: String, kind: String, client: String, hasVerifier: Bool = false) -> FloatClientJobLog? {
            guard FloatClientJobLog.validID(id) else { return nil }
            let started = ISO8601DateFormatter().string(from: Date())
            let header = "# job \(id) kind=\(kind) client=\(client) started \(started)\n"
            let footer = "# job \(id) timed_out exit=-2147483648\n"
            let reserve = footer.utf8.count + FloatClientJobLog.marker.count
                + (hasVerifier ? FloatClientJobLog.verifyMarker.count : 0)
            guard cap >= header.utf8.count + reserve else { return nil }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            } catch { return nil }
            if mkdir(url.path, 0o700) != 0, errno != EEXIST { return nil }
            guard let directory = openDirectory() else { return nil }
            defer { close(directory) }
            guard fchmod(directory, 0o700) == 0 else { return nil }
            let name = id + ".log"
            let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK
            let fd = openat(directory, name, flags, 0o600)
            guard fd >= 0 else { return nil }
            guard fchmod(fd, 0o600) == 0 else {
                close(fd)
                _ = unlinkat(directory, name, 0)
                return nil
            }
            let log = FloatClientJobLog(id: id, handle: FileHandle(fileDescriptor: fd, closeOnDealloc: true),
                                        budget: cap - reserve)
            log.write(Data(header.utf8))
            prune(in: directory)
            return log
        }

        func existingLog(id: String) -> URL? {
            guard FloatClientJobLog.validID(id), let directory = openDirectory() else { return nil }
            defer { close(directory) }
            let name = id + ".log"
            guard regularFile(name, in: directory) != nil else { return nil }
            return url.appendingPathComponent(name)
        }

        private func openDirectory() -> Int32? {
            let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            var info = Darwin.stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid() else {
                close(fd)
                return nil
            }
            return fd
        }

        private func regularFile(_ name: String, in directory: Int32) -> Darwin.stat? {
            var info = Darwin.stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { return nil }
            return info
        }

        private func prune(in directory: Int32) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return }
            let logs = names.compactMap { name -> (name: String, info: Darwin.stat)? in
                guard name.hasSuffix(".log"), FloatClientJobLog.validID(String(name.dropLast(4))),
                      let info = regularFile(name, in: directory) else { return nil }
                return (name, info)
            }.sorted {
                ($0.info.st_mtimespec.tv_sec, $0.info.st_mtimespec.tv_nsec, $0.name)
                    > ($1.info.st_mtimespec.tv_sec, $1.info.st_mtimespec.tv_nsec, $1.name)
            }
            var remaining = logs.count
            for log in logs.reversed() where remaining > keep {
                if removeClosedLog(log.name, in: directory) { remaining -= 1 }
            }
        }

        private func removeClosedLog(_ name: String, in directory: Int32) -> Bool {
            let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            // Take the same lock the writer holds until finish, including while a verifier drains.
            var info = Darwin.stat()
            guard flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &info) == 0,
                  let entry = regularFile(name, in: directory),
                  entry.st_dev == info.st_dev, entry.st_ino == info.st_ino else { return false }
            return unlinkat(directory, name, 0) == 0
        }
    }

    private static let marker = Data("# log truncated\n".utf8)
    private static let verifyMarker = Data("# verify\n".utf8)
    private let id: String
    private var budget: Int
    private var handle: FileHandle?
    private var bytes = 0
    private var truncated = false

    private init(id: String, handle: FileHandle, budget: Int) {
        self.id = id
        self.handle = handle
        self.budget = budget
    }

    func append(_ redacted: String) {
        guard !truncated, handle != nil else { return }
        let data = Data(Self.terminalSafe(redacted).utf8)
        if data.count <= budget - bytes {
            write(data)
        } else {
            truncated = true
            write(Self.marker)
        }
    }

    func beginVerification() {
        budget += Self.verifyMarker.count
        write(Self.verifyMarker)
    }

    func finish(outcome: FloatClientJobs.State, exit: Int32?) {
        let code = exit.map { String($0) } ?? "null"
        write(Data("# job \(id) \(outcome.rawValue) exit=\(code)\n".utf8))
        try? handle?.close()
        handle = nil
    }

    private func write(_ data: Data) {
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            bytes += data.count
        } catch {
            try? handle.close()
            self.handle = nil
        }
    }
}

/// Called only behind FloatControllerTools' authenticated controller gate.
enum FloatClientExecTools {
    /// `caller`: the authenticated caller (controller pane ID or `api:<id>`); it labels the prompt in memory.
    static func run(tool: String, args: [String: Any], jobs: FloatClientJobs = .shared, caller: String? = nil)
        -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        if tool == "job_view" { return .success(.init(text: FloatJobViewTools.open(args, jobs: jobs))) }
        do {
            let snapshot: FloatClientJobs.Snapshot
            if tool == "job_handoff" {
                snapshot = try jobs.startHandoff(args, caller: caller)
            } else if tool == "client_exec_start" {
                guard let client = args["client"] as? String, let prompt = args["prompt"] as? String else {
                    throw FloatClientJobs.InputError.invalid("client and prompt are required")
                }
                if let value = args["cwd"], !(value is String) {
                    throw FloatClientJobs.InputError.invalid("cwd must be a string")
                }
                let cwd = args["cwd"] as? String
                if let value = args["timeout_seconds"],
                   !(value is NSNumber) || CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() {
                    throw FloatClientJobs.InputError.invalid("timeout_seconds must be a number")
                }
                if let kind = args["kind"], !(kind is String) {
                    throw FloatClientJobs.InputError.invalid("kind must be code or browse")
                }
                snapshot = try jobs.start(client: client, cwd: cwd, prompt: prompt,
                                          timeout: (args["timeout_seconds"] as? NSNumber)?.doubleValue,
                                          kind: args["kind"] as? String ?? "code", caller: caller)
            } else {
                guard let id = args["job_id"] as? String,
                      let found = tool == "client_exec_cancel" ? jobs.cancel(id) : jobs.status(id) else {
                    throw FloatClientJobs.InputError.invalid("Unknown job_id")
                }
                snapshot = found
            }
            return .success(.init(text: snapshot.json))
        } catch FloatClientJobs.InputError.invalid(let message) {
            // Our own fixed refusal texts.
            return .failure(.init(message: message))
        } catch {
            // Fixed text: a system error's description can carry file paths.
            return .failure(.init(message: "Could not start or read the job"))
        }
    }
}

enum FloatJobViewTools {
    enum Refusal: String, Error {
        case invalidJobID = "invalid_job_id"
        case unknownJob = "unknown_job"
        case noLog = "no_log"
        case invalidTarget = "invalid_target"
    }

    struct Request {
        let preset: FloatPreset
        let target: FloatControllerLaunchTarget
        let transient = true
    }

    static func command(for log: URL) -> String {
        let flags = ["-n", "+1", "-F"]
        return FloatClientAdapters.LaunchAdapter.render(executable: "/usr/bin/tail", arguments: flags + [log.path],
                                                       literalPrefixCount: 1 + flags.count)
    }

    static func parse(_ args: [String: Any], profileID: @autoclosure () -> String,
                      lookup: (String) -> Result<URL, Refusal>) -> Result<Request, Refusal> {
        guard let id = args["job_id"] as? String, FloatClientJobLog.validID(id) else { return .failure(.invalidJobID) }
        guard let target = FloatControllerLaunchTarget.parse(args["target"]) else { return .failure(.invalidTarget) }
        return lookup(id).map { log in
            let preset = FloatPreset(name: "job " + id.prefix(8), command: command(for: log),
                                     folder: log.deletingLastPathComponent().path, profileID: profileID(), client: .custom)
            return Request(preset: preset, target: target)
        }
    }

    /// Main thread only. The viewer owns only its tail process.
    static func open(_ args: [String: Any], jobs: FloatClientJobs) -> String {
        let id = args["job_id"] as? String
        switch parse(args, profileID: FloatProfileStore.shared.designated.id, lookup: jobs.viewLog) {
        case .failure(let refusal):
            return FloatControllerTools.json(["status": "refused", "reason": refusal.rawValue,
                                              "job_id": id as Any? ?? NSNull()])
        case .success(let request):
            let pane = FloatPresetLauncher.launch(request.preset, target: request.target.launcherTarget,
                                                  transient: request.transient)
            return FloatControllerTools.json(["status": pane == nil ? "launched" : "opened",
                                              "paneID": pane?.id.uuidString as Any? ?? NSNull(),
                                              "job_id": id as Any? ?? NSNull()])
        }
    }
}
