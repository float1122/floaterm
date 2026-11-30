import Foundation

/// How an account switch brings the pane's session back. `claude --resume <id>` finds the session
/// only in the project folder of the shell's current folder, and only once its transcript exists. A session that
/// just started and never got a prompt has no transcript, and one whose shell has moved to another folder is not
/// found: in both cases Claude used to exit right away while the feed said switch_completed (pane 77F2FC25,
/// a switch 21 s after a fresh session started). Pure rules here, unit-tested; `locate` and
/// `sessionCwd` read the shared projects folder.
enum FloatResumePlan {
    enum Plan: Equatable {
        /// Resume where the shell is.
        case resume
        /// Resume after `cd` into the folder the session belongs to.
        case resumeIn(cwd: String)
        /// No transcript: start a new Claude (nothing to resume, nothing lost).
        case fresh
    }

    /// How long after the launch line Claude must be running, or the switch counts as failed.
    static let launchCheckDelay: TimeInterval = 20
    /// How much of a transcript to read for its "cwd".
    static let cwdScanBytes = 256 * 1024

    /// Claude Code's project folder name for a working folder: every character but ASCII letters and digits is "-".
    static func projectName(_ path: String) -> String {
        String(path.unicodeScalars.map { scalar -> Character in
            scalar.isASCII && CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-"
        })
    }

    /// `transcriptFolder`: the project folder holding `<sessionID>.jsonl` (nil when there is none).
    /// `sessionCwd`: the folder the transcript says the session ran in, used when the pane's shell is elsewhere.
    static func decide(transcriptFolder: String?, sessionCwd: String?, paneCwd: String?,
                       folderExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Plan {
        guard let transcriptFolder else { return .fresh }
        if let paneCwd, projectName(paneCwd) == transcriptFolder { return .resume }
        if let sessionCwd, projectName(sessionCwd) == transcriptFolder, folderExists(sessionCwd) {
            return .resumeIn(cwd: sessionCwd)
        }
        return .resume
    }

    /// The launch line for a plan: `cd` first for resumeIn (nothing runs if the folder is gone).
    static func line(_ plan: Plan, command: String) -> String {
        guard case .resumeIn(let cwd) = plan else { return command }
        return "cd \(FloatClaudeBridge.shellQuoted(cwd)) && \(command)"
    }

    /// The project folder (name) holding the session's transcript under `projectsRoot`, or nil.
    /// Profiles link `projects` to ~/.claude/projects, and listing the link itself fails ("Not a directory"),
    /// so the link is resolved first (otherwise a 166 MB transcript was reported as fresh_no_transcript).
    static func locate(sessionID: String, projectsRoot: URL) -> (folder: String, file: URL)? {
        let fileName = "\(sessionID).jsonl"
        let folders = (try? FileManager.default.contentsOfDirectory(at: projectsRoot.resolvingSymlinksInPath(),
                                                                     includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            let file = folder.appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: file.path) { return (folder.lastPathComponent, file) }
        }
        return nil
    }

    /// The first "cwd" recorded in a transcript (its lines carry the session's folder).
    static func sessionCwd(transcript: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: transcript) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: cwdScanBytes) else { return nil }
        return firstCwd(in: data)
    }

    static func firstCwd(in data: Data) -> String? {
        for line in data.split(separator: 0x0A) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let cwd = object["cwd"] as? String, !cwd.isEmpty else { continue }
            return cwd
        }
        return nil
    }

    /// The plan for a live switch: looks the transcript up in the target login's projects folder (shared by every
    /// profile), falling back to ~/.claude/projects.
    static func plan(sessionID: String?, paneCwd: String?, configDirectory: URL?) -> Plan {
        guard let sessionID else { return .fresh }
        let root = (configDirectory ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude"))
            .appendingPathComponent("projects")
        guard let found = locate(sessionID: sessionID, projectsRoot: root) else {
            return decide(transcriptFolder: nil, sessionCwd: nil, paneCwd: paneCwd)
        }
        return decide(transcriptFolder: found.folder, sessionCwd: sessionCwd(transcript: found.file), paneCwd: paneCwd)
    }
}
