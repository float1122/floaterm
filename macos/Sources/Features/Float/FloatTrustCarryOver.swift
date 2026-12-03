import Darwin
import Foundation
import OSLog

/// Carries Claude's folder trust from the previous login to the new one, so the folder-trust dialog
/// does not appear after an account switch. Only `projects[cwd].hasTrustDialogAccepted` is written;
/// every other key (including credentials and account data) is kept as it was. Contents are never logged.
enum FloatTrustCarryOver {
    enum Outcome: Equatable {
        /// The target login now trusts the folder.
        case carried
        /// The target login already trusted it; nothing written.
        case alreadyTrusted
        /// The previous login did not trust the folder; nothing to carry.
        case sourceUntrusted
        /// No folder known for the pane, nothing to carry.
        case noFolder
        /// A config file is missing or not a JSON object; nothing written.
        case unreadable
        /// The target file could not be written.
        case unwritable
        /// The folder is not one FloatTerm trusts on its own (outside home, Library, a dot folder).
        case notWorkFolder
    }

    #if DEBUG
    /// Intercepts trust write entry points before any account file is read or changed.
    static var automationWrite: ((String) -> Outcome)?
    #endif

    static let trustKey = "hasTrustDialogAccepted"

    private static let logger = Logger(subsystem: "do.float.term", category: "switch")

    /// Pure: whether a .claude.json document trusts `cwd`. nil when the document is not a JSON object.
    static func isTrusted(_ data: Data, cwd: String) -> Bool? {
        guard let root = jsonObject(data) else { return nil }
        let projects = root["projects"] as? [String: Any] ?? [:]
        let entry = projects[cwd] as? [String: Any] ?? [:]
        return entry[trustKey] as? Bool == true
    }

    /// Pure: whether the document trusts `cwd` or any folder above it, as Claude Code does (a trusted
    /// parent folder covers its subfolders). nil when the document is not a JSON object.
    static func isTrusted(_ data: Data, cwdOrAncestor cwd: String) -> Bool? {
        guard let root = jsonObject(data) else { return nil }
        let projects = root["projects"] as? [String: Any] ?? [:]
        guard cwd.hasPrefix("/"), !cwd.split(separator: "/").contains("..") else { return false }
        var path = URL(fileURLWithPath: cwd).standardizedFileURL.path
        while true {
            if (projects[path] as? [String: Any])?[trustKey] as? Bool == true { return true }
            guard path != "/" else { return false }
            path = (path as NSString).deletingLastPathComponent
        }
    }

    /// Pure: the document with the trust flag set for `cwd`, every other key unchanged.
    /// nil when the document is not a JSON object (the caller then writes nothing).
    static func settingTrust(_ data: Data, cwd: String) -> Data? {
        guard var root = jsonObject(data) else { return nil }
        var projects = root["projects"] as? [String: Any] ?? [:]
        var entry = projects[cwd] as? [String: Any] ?? [:]
        entry[trustKey] = true
        projects[cwd] = entry
        root["projects"] = projects
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    /// Copies the folder trust from `sourceFile` to `targetFile`. Never creates the target file and never
    /// writes when either document is unreadable.
    static func carry(cwd: String?, from sourceFile: URL, to targetFile: URL) -> Outcome {
        guard let cwd, !cwd.isEmpty else { return .noFolder }
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let source = try? Data(contentsOf: sourceFile), let trusted = isTrusted(source, cwd: cwd) else {
            return .unreadable
        }
        guard trusted else { return .sourceUntrusted }
        guard let target = try? Data(contentsOf: targetFile), let targetTrusted = isTrusted(target, cwd: cwd) else {
            return .unreadable
        }
        guard !targetTrusted else { return .alreadyTrusted }
        guard let updated = settingTrust(target, cwd: cwd) else { return .unreadable }
        do {
            try replacePrivately(updated, at: targetFile)
        } catch {
            logger.error("trust carry-over could not write the target login config")
            return .unwritable
        }
        logger.notice("folder trust carried to the new login")
        return .carried
    }

    /// Serializes this process's read-modify-write of login configs, so two writers (a switch's
    /// `prepare` and a launch's `ensure`) never drop each other's flag.
    private static let writeLock = NSLock()

    /// A folder FloatTerm may trust on its own: home itself or a folder below it, or a work root the
    /// person listed in `~/.config/floaterm/work-roots` (`extraRoots`; nil reads that list under
    /// `home`) or a folder below one. Never a top-level dot folder or Library below a root, never
    /// with a ".." part. Compared case-sensitively (fails closed). No root is listed by default, so
    /// nothing outside home (an external volume included) counts unless the person lists it.
    static func isOwnWorkFolder(_ cwd: String, home: String = NSHomeDirectory(), extraRoots: [String]? = nil) -> Bool {
        guard cwd.hasPrefix("/"), !cwd.split(separator: "/").contains("..") else { return false }
        let path = URL(fileURLWithPath: cwd).standardizedFileURL.path
        let roots = [home] + (extraRoots ?? FloatWorkRoots.configured(home: home))
        return roots.contains { FloatWorkRoots.isInside(path, root: URL(fileURLWithPath: $0).standardizedFileURL.path) }
    }

    /// The `.claude.json` of every FloatTerm login. Main thread only.
    static func allLoginFiles() -> [URL] {
        FloatProfileStore.shared.all.map(\.accountFile)
    }

    /// True when any of `loginFiles` (other than `except`) already trusts `cwd` or a folder above it:
    /// the person accepted this folder's (or its parent's) trust dialog at least once.
    static func trustedByAnyLogin(_ cwd: String, loginFiles: [URL], except: URL? = nil) -> Bool {
        loginFiles.contains { file in
            file.standardizedFileURL != except?.standardizedFileURL
                && (try? Data(contentsOf: file)).flatMap { isTrusted($0, cwdOrAncestor: cwd) } == true
        }
    }

    /// Before a launch, switch or resume: marks `cwd` trusted in the login's `.claude.json` so Claude does
    /// not stop at the trust dialog — only for our work folders that some login already trusts (FloatTerm
    /// never trusts a folder nobody accepted). Only that flag is written, atomically; the file is never created.
    @discardableResult
    static func ensure(cwd: String?, accountFile: URL, home: String = NSHomeDirectory(),
                       extraRoots: [String]? = nil, loginFiles: [URL]? = nil) -> Outcome {
        #if DEBUG
        if let automationWrite { return automationWrite("ensure") }
        #endif
        guard let cwd, !cwd.isEmpty else { return .noFolder }
        guard isOwnWorkFolder(cwd, home: home, extraRoots: extraRoots) else { return .notWorkFolder }
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let data = try? Data(contentsOf: accountFile), let trusted = isTrusted(data, cwd: cwd) else {
            return .unreadable
        }
        guard !trusted else { return .alreadyTrusted }
        guard trustedByAnyLogin(cwd, loginFiles: loginFiles ?? allLoginFiles(), except: accountFile) else {
            return .sourceUntrusted
        }
        guard let updated = settingTrust(data, cwd: cwd) else { return .unreadable }
        do {
            try replacePrivately(updated, at: accountFile)
        } catch {
            logger.error("folder trust could not be written to the login config")
            return .unwritable
        }
        logger.notice("work folder trusted for the login before launch")
        return .carried
    }

    /// Carry-over first; when the previous login did not trust the folder, a work folder another login
    /// already trusts is carried from there.
    static func prepare(cwd: String?, from sourceFile: URL, to targetFile: URL) -> Outcome {
        #if DEBUG
        if let automationWrite { return automationWrite("prepare") }
        #endif
        let carried = carry(cwd: cwd, from: sourceFile, to: targetFile)
        guard carried != .carried, carried != .alreadyTrusted else { return carried }
        let ensured = ensure(cwd: cwd, accountFile: targetFile)
        return ensured == .notWorkFolder ? carried : ensured
    }

    /// Replaces `target` with `data` without ever exposing the new bytes: the temp file is created 0600
    /// (O_EXCL, O_NOFOLLOW) in the same directory, takes the original mode capped at 0600, then renames over
    /// the target. A symlink or non-regular target is refused, never followed. Logs nothing about contents.
    /// With `createIfMissing`, a target that does not exist yet is created at 0600.
    static func replacePrivately(_ data: Data, at target: URL, createIfMissing: Bool = false) throws {
        let path = target.path
        var original = stat()
        var mode: mode_t = 0o600
        if lstat(path, &original) == 0 {
            guard (original.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileWriteUnknown) }
            mode = original.st_mode & 0o600
        } else {
            guard createIfMissing, errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
            original.st_uid = getuid()
            original.st_gid = getgid()
        }
        // A name of its own per write: concurrent writers never share (or unlink) one temp file.
        let temp = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).\(getpid()).\(UUID().uuidString).tmp").path
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let written = writeAll(fd, data) && fchmod(fd, mode) == 0 && fsync(fd) == 0
        // Best effort: the same user keeps ownership even when the group cannot be set.
        _ = fchown(fd, original.st_uid, original.st_gid)
        close(fd)
        guard written, rename(temp, path) == 0 else {
            unlink(temp)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return buffer.isEmpty }
            var offset = 0
            while offset < buffer.count {
                let count = write(fd, base + offset, buffer.count - offset)
                if count <= 0 { return false }
                offset += count
            }
            return true
        }
    }

    private static func jsonObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// Claude Code's folder-trust dialog, read from a pane's screen. Answered "yes" by FloatTerm only for
/// our own work folders (FloatTrustCarryOver.isOwnWorkFolder) that some login already trusts; any other
/// folder is left to a person.
struct FloatTrustDialog: Equatable {
    let folder: String
    let yesOption: Int

    private static let titles = ["Accessing workspace", "Do you trust the files in this folder?"]
    private static let yesLabels = ["Yes, I trust this folder", "Yes, proceed"]

    /// The dialog on `screen`, nil when there is none (title, a folder line after it, and a yes row).
    static func parse(_ screen: String) -> FloatTrustDialog? {
        let frame = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "│┃|╭╮╰╯─"))
        let lines = screen.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: frame) }
            .filter { !$0.isEmpty }
        guard let title = lines.lastIndex(where: { line in titles.contains { line.contains($0) } }) else { return nil }
        let after = lines[(title + 1)...]
        guard let folder = after.first(where: { $0.hasPrefix("/") }) else { return nil }
        let yes = after.compactMap { line -> Int? in
            guard let match = line.firstMatch(of: /^(?:[❯›>]\s*)?([1-9])\.\s+(.+)$/),
                  yesLabels.contains(String(match.2).trimmingCharacters(in: .whitespaces)) else { return nil }
            return Int(match.1)
        }
        guard yes.count == 1, let option = yes.first else { return nil }
        return FloatTrustDialog(folder: folder, yesOption: option)
    }

    /// Yes only for our work folder that some login already trusts (`trustedElsewhere`).
    static func mayAnswer(_ dialog: FloatTrustDialog?, home: String = NSHomeDirectory(), extraRoots: [String]? = nil,
                          trustedElsewhere: Bool) -> Bool {
        guard let dialog, trustedElsewhere else { return false }
        return FloatTrustCarryOver.isOwnWorkFolder(dialog.folder, home: home, extraRoots: extraRoots)
    }
}

/// Work folders outside home that the person explicitly listed, one absolute path per line
/// (`#` comments) in `~/.config/floaterm/work-roots`. Only listed folders and the folders below them
/// count; nothing is trusted by pattern (no "any volume"), and the list is empty by default.
/// The file must be the user's own regular file that no one else can write; otherwise it is ignored.
/// New entries count only after the owner allows them in the app (FloatListGuard).
enum FloatWorkRoots {
    static let listFile = ".config/floaterm/work-roots"

    /// Roots from the list's text (pure): absolute, no "..", at least two levels deep (never "/",
    /// "/Volumes", "/Users" or "/tmp" as a whole), standardized, no duplicates.
    static func roots(fromList text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let raw = line.trimmingCharacters(in: .whitespaces)
            guard raw.hasPrefix("/"), !raw.split(separator: "/").contains("..") else { return nil }
            let path = URL(fileURLWithPath: raw).standardizedFileURL.path
            guard path.split(separator: "/").count >= 2, seen.insert(path).inserted else { return nil }
            return path
        }
    }

    /// The listed roots under `home`; [] when the file is missing or not private enough. For the
    /// user's real home only content the owner confirmed in the app counts (FloatListGuard); other
    /// homes (tests) read the file as is.
    static func configured(home: String = NSHomeDirectory()) -> [String] {
        if home == NSHomeDirectory() { return roots(fromList: FloatListGuard.workRoots.current()) }
        let url = URL(fileURLWithPath: home).appendingPathComponent(listFile)
        return privateListText(url).map(roots(fromList:)) ?? []
    }

    /// The text of a settings list that only this user can change: a regular file (not a symlink)
    /// owned by the user, not writable by group or others. nil otherwise or when missing.
    static func privateListText(_ url: URL) -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), (info.st_mode & 0o022) == 0 else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Pure: `path` is `root` or below it, and not in a dot folder or Library right under `root`.
    /// Both are standardized absolute paths; `root` "/" never counts.
    static func isInside(_ path: String, root: String) -> Bool {
        guard root != "/", !root.isEmpty else { return false }
        if path == root { return true }
        guard path.hasPrefix(root + "/"), let top = path.dropFirst(root.count + 1).split(separator: "/").first else {
            return false
        }
        return !top.hasPrefix(".") && top.lowercased() != "library"
    }
}
