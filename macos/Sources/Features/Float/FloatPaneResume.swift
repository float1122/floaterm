import Foundation

/// Pure rules for pane_resume: bring a dead pane's Claude session back in that same pane.
/// The only line ever typed is `cd <folder> && <launch line>`, where the launch line is the
/// account switcher's own builder (`FloatAccountSwitcher.shellLine`) around `claude ... --resume <uuid>`.
/// Every refusal is fail-closed: a fact that cannot be read counts as a refusal.
enum FloatPaneResume {
    /// Why pane_resume refused. The message is shown to the controller as-is.
    struct Refusal: Error, Equatable {
        let message: String
    }

    /// Another pane's session, for the duplicate check.
    struct OtherPane: Equatable {
        let paneID: String
        let sessionID: String?
        let claudeRunning: Bool
    }

    /// Inputs captured on the main thread. Background work reads nothing from the UI.
    struct Request {
        let paneID: String
        let root: FloatPaneRoot
        let profile: FloatProfile
        /// Shell-integration working directory of the pane, when known.
        let paneCwd: String?
        /// Working directory from the pane's statusline JSON, when known.
        let statusCwd: String?
        let sessionRaw: String?
        /// Config directory whose `projects/` holds this session's transcript.
        let configDirectory: String
        let exitEvidence: Bool
        let home: String
        /// Pane ID → session ID, for every other pane that recorded one.
        let otherSessions: [String: String]
        /// Shell roots of this pane and of the other panes, for liveness.
        let roots: [String: FloatPaneRoot]

        var sessionID: String? { FloatPaneResume.sessionID(sessionRaw) }
    }

    /// Everything one decision judges. The defaults are the refusing values.
    struct Facts: Equatable {
        var sessionRaw: String? = nil
        var claudeRunning = false
        /// nil when the shell is the original one, idle in the foreground, with no children.
        var shellRefusal: String? = nil
        var folder: String? = nil
        var folderConflict = false
        var folderIsDirectory = false
        var folderUnderHome = false
        var exitEvidence = false
        var transcriptFound = false
        var claimedElsewhere = false
        var others: [OtherPane] = []
    }

    /// Canonical lowercase UUID, or nil. Session IDs are the only value that reaches the command line.
    static func sessionID(_ raw: String?) -> String? {
        guard let raw, let uuid = UUID(uuidString: raw.trimmingCharacters(in: .whitespaces)) else { return nil }
        return uuid.uuidString.lowercased()
    }

    /// The refusal reasons in order, or the canonical session ID when resuming is allowed.
    static func check(_ facts: Facts) -> Result<String, Refusal> {
        guard !facts.claudeRunning else { return fail("이 패널에서 Claude가 아직 돌고 있어서 안 보냈어") }
        if let shellRefusal = facts.shellRefusal { return fail(shellRefusal) }
        guard let raw = facts.sessionRaw, !raw.trimmingCharacters(in: .whitespaces).isEmpty else {
            return fail("이 패널의 세션 ID를 아직 몰라서 안 보냈어")
        }
        guard let sid = sessionID(raw) else { return fail("세션 ID 형식이 맞지 않아서 안 보냈어") }
        if let refusal = folderRefusal(facts) ?? recordRefusal(facts) { return fail(refusal) }
        return .success(sid)
    }

    private static func fail(_ message: String) -> Result<String, Refusal> {
        .failure(.init(message: message))
    }

    /// Folder rules: known, one agreed path, clean characters, an existing directory under home.
    private static func folderRefusal(_ facts: Facts) -> String? {
        guard let folder = facts.folder, folder.hasPrefix("/") else { return "이 패널의 작업 폴더를 몰라서 안 보냈어" }
        guard !facts.folderConflict else { return "패널 셸 폴더와 상태 폴더가 달라서 안 보냈어" }
        guard !hasControlCharacters(folder) else { return "작업 폴더 이름에 제어 문자가 있어서 안 보냈어" }
        guard facts.folderIsDirectory else { return "작업 폴더가 없어져서 안 보냈어" }
        guard facts.folderUnderHome else { return "작업 폴더가 홈 폴더 밖이라 안 보냈어" }
        return nil
    }

    /// Record rules: the pane really crashed or exited recently, its transcript exists, and no other process has the session.
    private static func recordRefusal(_ facts: Facts) -> String? {
        guard facts.exitEvidence else { return "최근에 이 패널의 Claude가 비정상 종료한 기록이 없어서 안 보냈어" }
        guard facts.transcriptFound else { return "이 세션의 대화 기록을 못 찾아서 안 보냈어" }
        guard !facts.claimedElsewhere else { return "이 세션을 다른 Claude 프로세스가 쓰고 있어서 안 보냈어" }
        if let other = facts.others.first(where: \.claudeRunning) {
            return "같은 세션을 패널 \(other.paneID) 이 돌리고 있어서 안 보냈어"
        }
        return nil
    }

    /// True when `text` has a control character, a line/paragraph separator, or a bidi/invisible character.
    /// The same set pane_send_text rejects (FloatNudgeGate.isUnsafe), so both paths share one guard.
    static func hasControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { FloatNudgeGate.isUnsafe($0) }
    }

    /// Canonical absolute path (symlinks resolved), or nil when the input is not absolute.
    static func absoluteCanonical(_ path: String?) -> String? {
        guard let path, path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// The pane's shell-integration cwd wins. When both exist and differ after symlink resolution, `conflict` is true.
    static func resolveFolder(paneCwd: String?, statusCwd: String?) -> (path: String?, conflict: Bool) {
        let pane = absoluteCanonical(paneCwd)
        let status = absoluteCanonical(statusCwd)
        if let pane, let status, pane != status { return (nil, true) }
        return (pane ?? status, false)
    }

    /// The folder is the home directory or inside it. Both paths must already be canonical;
    /// a `..` segment is refused even so.
    static func isUnderHome(_ folder: String, home: String) -> Bool {
        guard let home = absoluteCanonical(home), home != "/" else { return false }
        guard !folder.split(separator: "/").contains("..") else { return false }
        return folder == home || folder.hasPrefix(home + "/")
    }

    static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// `<configDirectory>/projects/<any one project dir>/<session>.jsonl` exists as a regular file.
    /// The project dir name is not used (its cwd encoding is lossy).
    static func transcriptExists(sessionID sid: String, configDirectory: String, fm: FileManager = .default) -> Bool {
        let projects = configDirectory + "/projects"
        guard let names = try? fm.contentsOfDirectory(atPath: projects) else { return false }
        return names.contains { name in
            var isDir: ObjCBool = false
            let path = projects + "/" + name + "/" + sid + ".jsonl"
            return fm.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
        }
    }

    /// True when some Claude process names the session in its argv, or runs in another pane that records it.
    static func claimedElsewhere(sessionID sid: String, paneID: String, otherSessions: [String: String],
                                 candidates: [FloatProcessCandidate]) -> Bool {
        candidates.contains { candidate in
            guard FloatProcessArgs.isClaude(candidate.args) else { return false }
            if candidate.args.argv.contains(where: { $0.lowercased().contains(sid) }) { return true }
            guard let owner = FloatProcessArgs.paneID(in: candidate.args.environment) else { return false }
            return panes(recording: sid, in: otherSessions, excluding: paneID).contains { pane in
                pane.caseInsensitiveCompare(owner) == .orderedSame
            }
        }
    }

    /// Panes other than `paneID` (case-insensitive) whose recorded session is `sid`. Shared with the
    /// session tracker's and the Claude watch's duplicate checks (FloatSessionDuplicateRules).
    static func panes(recording sid: String, in sessions: [String: String], excluding paneID: String) -> [String] {
        sessions.compactMap { entry in
            guard entry.key.caseInsensitiveCompare(paneID) != .orderedSame, sessionID(entry.value) == sid else { return nil }
            return entry.key
        }
    }

    /// Reads live state for one decision. Pure apart from the file-system probes it names.
    static func gather(_ request: Request, candidates: [FloatProcessCandidate], shell: FloatShellSnapshot,
                       trusted: [String]) -> Facts {
        let live = FloatClaudeLiveness.livePIDs(request.roots, trusted: trusted, candidates: candidates)
        let folder = resolveFolder(paneCwd: request.paneCwd, statusCwd: request.statusCwd)
        var facts = Facts(sessionRaw: request.sessionRaw,
                          claudeRunning: live[request.paneID] != nil,
                          shellRefusal: FloatShellRules.refusal(shell, root: request.root),
                          folder: folder.path,
                          folderConflict: folder.conflict,
                          exitEvidence: request.exitEvidence)
        if let path = folder.path {
            facts.folderIsDirectory = isDirectory(path)
            facts.folderUnderHome = isUnderHome(path, home: request.home)
        }
        guard let sid = request.sessionID else { return facts }
        facts.transcriptFound = transcriptExists(sessionID: sid, configDirectory: request.configDirectory)
        facts.claimedElsewhere = claimedElsewhere(sessionID: sid, paneID: request.paneID,
                                                  otherSessions: request.otherSessions, candidates: candidates)
        facts.others = request.otherSessions.compactMap { entry in
            guard sessionID(entry.value) == sid else { return nil }
            return OtherPane(paneID: entry.key, sessionID: entry.value, claudeRunning: live[entry.key] != nil)
        }
        return facts
    }

    /// `cd <folder> && <launch line>`. The launch line is built by the account switcher's own builder,
    /// so the login's CLAUDE_CONFIG_DIR and token handling match an account switch exactly.
    static func typedLine(sessionID: String, folder: String, command: String?, profile: FloatProfile,
                          store: FloatClaudeTokenStore = .shared,
                          hasLogin: (FloatProfile) -> Bool = { FloatClaudeLoginCache.shared.hasLogin($0) },
                          tokenPreferred: (FloatProfile) -> Bool = { FloatClaudeTokenPreference.shared.isPreferred($0.id) }) -> String {
        typedLaunch(sessionID: sessionID, folder: folder, command: command, profile: profile, store: store,
                    hasLogin: hasLogin, tokenPreferred: tokenPreferred).line
    }

    /// The typed line and whether it carries the stored token (recorded on the pane's launch).
    static func typedLaunch(sessionID: String, folder: String, command: String?, profile: FloatProfile,
                            store: FloatClaudeTokenStore = .shared,
                            hasLogin: (FloatProfile) -> Bool = { FloatClaudeLoginCache.shared.hasLogin($0) },
                            tokenPreferred: (FloatProfile) -> Bool = { FloatClaudeTokenPreference.shared.isPreferred($0.id) })
        -> (line: String, carriesToken: Bool) {
        let claude = FloatClaudeCommand.resuming(sessionID, from: command)
        let tokenFile = FloatAccountSwitcher.switchTokenFile(for: profile, tokenFallback: false, store: store,
                                                             hasLogin: hasLogin, tokenPreferred: tokenPreferred)
        let line = FloatPaneLoginShim.prefixed("cd " + FloatClaudeBridge.shellQuoted(folder) + " && "
            + FloatAccountSwitcher.shellLine(claude, profile: profile, tokenFile: tokenFile))
        return (line, FloatAccountSwitcher.launchCarriesToken(tokenFile: tokenFile))
    }
}

/// The pane shell must still be the one FloatTerm started, idle at its prompt, with no children.
enum FloatShellRules {
    static let allowedShells: Set<String> = ["zsh", "bash", "fish", "sh", "dash"]

    /// nil when the shell passes; otherwise the refusal in Korean.
    static func refusal(_ shell: FloatShellSnapshot, root: FloatPaneRoot) -> String? {
        guard let exec = shell.execPath, allowedShells.contains((exec as NSString).lastPathComponent) else {
            return "패널 셸 종류를 확인 못 해서 안 보냈어"
        }
        guard shell.startTime == root.startTime else { return "패널 셸이 처음 띄운 셸이 아니라서 안 보냈어" }
        guard shell.processGroup == root.pid, shell.foregroundGroup == root.pid else {
            return "패널 셸이 프롬프트 상태가 아니라서 (다른 프로그램이 돌고 있어) 안 보냈어"
        }
        guard let hasChildren = shell.hasChildren else { return "패널 셸의 자식 프로세스를 확인 못 해서 안 보냈어" }
        guard !hasChildren else { return "패널 셸에 자식 프로세스가 있어서 (다른 프로그램이 돌고 있어) 안 보냈어" }
        return nil
    }
}

/// In-flight pane_resume requests, keyed by pane AND by session: a session never resumes twice,
/// and a pane never takes two resumes. Main thread only.
struct FloatResumeGuard {
    private(set) var active: Set<String> = []

    /// False when this pane or this session already has a resume in flight.
    mutating func begin(paneID: String, sessionID: String) -> Bool {
        let keys = Self.keys(paneID: paneID, sessionID: sessionID)
        guard active.isDisjoint(with: keys) else { return false }
        active.formUnion(keys)
        return true
    }

    mutating func finish(paneID: String, sessionID: String) {
        active.subtract(Self.keys(paneID: paneID, sessionID: sessionID))
    }

    private static func keys(paneID: String, sessionID: String) -> Set<String> {
        ["pane:" + paneID.uppercased(), "session:" + sessionID]
    }
}
