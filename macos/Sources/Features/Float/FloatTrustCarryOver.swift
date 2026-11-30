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

    static let trustKey = "hasTrustDialogAccepted"

    private static let logger = Logger(subsystem: "do.float.term", category: "switch")

    /// Pure: whether a .claude.json document trusts `cwd`. nil when the document is not a JSON object.
    static func isTrusted(_ data: Data, cwd: String) -> Bool? {
        guard let root = jsonObject(data) else { return nil }
        let projects = root["projects"] as? [String: Any] ?? [:]
        let entry = projects[cwd] as? [String: Any] ?? [:]
        return entry[trustKey] as? Bool == true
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

    /// Pure: a folder FloatTerm may trust on its own: home itself or a folder below it, not home's
    /// Library or a top-level dot folder, never with a ".." part. Compared case-sensitively (fails closed).
    static func isOwnWorkFolder(_ cwd: String, home: String = NSHomeDirectory()) -> Bool {
        guard cwd.hasPrefix("/"), !cwd.split(separator: "/").contains("..") else { return false }
        let path = URL(fileURLWithPath: cwd).standardizedFileURL.path
        let root = URL(fileURLWithPath: home).standardizedFileURL.path
        guard root != "/" else { return false }
        if path == root { return true }
        guard path.hasPrefix(root + "/"), let top = path.dropFirst(root.count + 1).split(separator: "/").first else {
            return false
        }
        return !top.hasPrefix(".") && top.lowercased() != "library"
    }

    /// The `.claude.json` of every FloatTerm login. Main thread only.
    static func allLoginFiles() -> [URL] {
        FloatProfileStore.shared.all.map(\.accountFile)
    }

    /// True when any of `loginFiles` (other than `except`) already trusts exactly `cwd`: the person
    /// accepted this folder's trust dialog at least once.
    static func trustedByAnyLogin(_ cwd: String, loginFiles: [URL], except: URL? = nil) -> Bool {
        loginFiles.contains { file in
            file.standardizedFileURL != except?.standardizedFileURL
                && (try? Data(contentsOf: file)).flatMap { isTrusted($0, cwd: cwd) } == true
        }
    }

    /// Before a launch, switch or resume: marks `cwd` trusted in the login's `.claude.json` so Claude does
    /// not stop at the trust dialog — only for our work folders that some login already trusts (FloatTerm
    /// never trusts a folder nobody accepted). Only that flag is written, atomically; the file is never created.
    @discardableResult
    static func ensure(cwd: String?, accountFile: URL, home: String = NSHomeDirectory(),
                       loginFiles: [URL]? = nil) -> Outcome {
        guard let cwd, !cwd.isEmpty else { return .noFolder }
        guard isOwnWorkFolder(cwd, home: home) else { return .notWorkFolder }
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
        let temp = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).\(getpid()).tmp").path
        unlink(temp)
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
    static func mayAnswer(_ dialog: FloatTrustDialog?, home: String = NSHomeDirectory(), trustedElsewhere: Bool) -> Bool {
        guard let dialog, trustedElsewhere else { return false }
        return FloatTrustCarryOver.isOwnWorkFolder(dialog.folder, home: home)
    }
}
