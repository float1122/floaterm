import AppKit
import OSLog

/// Pure in-flight guard: one account switch per pane at a time.
struct FloatSwitchGuard {
    private(set) var active: Set<String> = []

    /// False when this pane already has a switch running.
    mutating func begin(_ paneID: String) -> Bool {
        active.insert(paneID).inserted
    }

    mutating func finish(_ paneID: String) {
        active.remove(paneID)
    }
}

/// What a switch request came back with. `accepted` means the switch started; its result arrives as events.
enum FloatSwitchOutcome: Equatable {
    case accepted
    case deferred(String)
    case refused(String)
}

/// How a switch starts ending the pane's Claude. The process table decides first; the hook is only a fallback.
enum FloatSwitchExitStart: Equatable {
    /// No Claude process in the pane and the hook agrees: the line can be typed at once.
    case typeNow
    /// Claude process found (whatever the hook says): signal it and wait until it is gone.
    case signalTargets
    /// No process found but the hook says Claude runs: Ctrl-C fallback.
    case ctrlCFallback

    static func decide(targetCount: Int, hookSaysRunning: Bool) -> FloatSwitchExitStart {
        if targetCount > 0 { return .signalTargets }
        return hookSaysRunning ? .ctrlCFallback : .typeNow
    }
}

/// Last check before text reaches a pane: its shell must be at a prompt, with no other program running.
/// The caller has already confirmed through the process table that no Claude process is in the pane.
enum FloatSwitchTypeGate {
    /// nil when typing may proceed; otherwise a reason code for the event feed.
    static func refusal(root: FloatPaneRoot?, shell: FloatShellSnapshot?) -> String? {
        guard let root, let shell else { return "no_shell" }
        return FloatShellRules.refusal(shell, root: root) == nil ? nil : "shell_busy"
    }
}

/// Moves a pane's Claude session to another login: ends the pane's Claude
/// process and resumes the same session id with the other CLAUDE_CONFIG_DIR.
/// Session history is shared between profiles, so the conversation continues.
enum FloatAccountSwitcher {
    #if DEBUG
    /// Replaces the input transport only; callers still execute their real gates.
    static var automationSwitchBegan: ((String) -> Void)?
    static var automationInput: ((String, String) -> Void)?
    #endif

    private static let logger = Logger(subsystem: "do.float.term", category: "switch")
    private static let ctrlCGap: TimeInterval = 0.3
    /// Fallback without a known PID: let Ctrl-C take effect before the first check.
    private static let fallbackSettle: TimeInterval = 1

    /// Main thread only.
    private static var switchGuard = FloatSwitchGuard()
    /// Main thread only. When each pane's latest switch started (its Claude exit is intentional).
    private static var switchStarts: [String: Date] = [:]

    /// True while a switch is ending or starting Claude in this pane. Main thread only.
    static func isSwitchInFlight(_ paneID: String) -> Bool {
        switchGuard.active.contains(paneID)
    }

    /// When this pane's latest switch started, nil if none. Main thread only.
    static func lastSwitchStart(_ paneID: String) -> Date? {
        switchStarts[paneID]
    }

    /// A running turn is never cut by a switch, except one stuck on a limit (FloatLimitStall): Claude sends nothing
    /// there, so ending it loses nothing and the resumed session continues the work. Applies to every caller
    /// (menu, controller, phone), since a stuck turn otherwise reads as "working" forever.
    static func refusesForWork(phase: FloatPaneState.Phase?, stalledOnLimit: Bool) -> Bool {
        phase == .running && !stalledOnLimit
    }

    /// `interactive` is a user's own menu choice: a failure gets a sheet on the pane's window.
    /// Automatic switches only ever post a notification.
    /// `tokenFallback` relaunches the same session on the same login with the stored token (see FloatTokenFallbackLedger).
    /// `onSilentFailure` hears an accepted silent relaunch that failed later (reason code), so it can be retried.
    @discardableResult
    static func switchPane(_ pane: Ghostty.SurfaceView, to profile: FloatProfile, interactive: Bool = false,
                           reason: FloatSwitchReason = .manual, tokenFallback: Bool = false,
                           onSilentFailure: ((String) -> Void)? = nil) -> FloatSwitchOutcome {
        if !interactive, let reason = FloatClientAdapters.readinessRefusal(for: pane.floatLaunch?.client) {
            return .refused(reason)
        }
        let monitor = FloatUsageMonitor.shared
        let paneID = pane.id.uuidString
        guard switchGuard.begin(paneID) else {
            logger.notice("switch already in progress pane=\(paneID, privacy: .public); ignored")
            return .refused("이미 전환 중이야")
        }
        #if DEBUG
        automationSwitchBegan?(paneID)
        #endif
        let state = monitor.states[paneID]?.phase
        let stalledOnLimit = state == .running && FloatLimitStall.shared.isStalled(paneID: paneID, pane: pane)
        if refusesForWork(phase: state, stalledOnLimit: stalledOnLimit) {
            finish(paneID)
            if !reason.failuresAreSilent {
                FloatEvents.record("switch_failed", paneID: paneID, fields: ["to": profile.id, "reason": "working"])
                FloatNotifier.shared.post(pane, title: "작업 중이라 지금은 계정을 바꿀 수 없어",
                                          body: "Claude가 이번 작업을 끝내면(불이 꺼지면) 다시 시도해줘.")
            }
            return .refused("작업 중이라 지금은 계정을 바꿀 수 없어")
        }
        guard let model = pane.surfaceModel else {
            finish(paneID)
            return .refused("패널을 준비하지 못했어")
        }
        // Until Claude reports the new login, the tracker must not overwrite this pane's launch.
        FloatSessionTracker.shared.beginSwitch(paneID: paneID, profileID: profile.id)
        switchStarts[paneID] = Date()

        let liveSessionID = monitor.byPane[paneID]?.sessionID
        // A session with no transcript yet cannot be resumed, and one from another folder is only found from there.
        let resumePlan = FloatResumePlan.plan(sessionID: liveSessionID, paneCwd: monitor.byPane[paneID]?.cwd,
                                              configDirectory: profile.configDirectory)
        let sessionID = resumePlan == .fresh ? nil : liveSessionID
        let freshCommand = pane.floatLaunch.map(\.command).flatMap { FloatClaudeCommand.isClaude($0) ? FloatClaudeCommand.removingSession($0) : nil } ?? "claude"
        let claudeCommand = sessionID.map { FloatClaudeCommand.resuming($0, from: pane.floatLaunch?.command) } ?? freshCommand
        try? FloatProfileStore.shared.prepare(profile)
        let tokenFile = switchTokenFile(for: profile, tokenFallback: tokenFallback)
        let line = FloatPaneLoginShim.prefixed(FloatResumePlan.line(resumePlan, command: shellLine(claudeCommand, profile: profile, tokenFile: tokenFile)))
        let freshLine = FloatPaneLoginShim.prefixed(shellLine(freshCommand, profile: profile, tokenFile: tokenFile))
        let claudeMayBeRunning = liveSessionID != nil && state != .off

        // Restore should reopen this pane with the new login and session.
        // The home login is the one the pane started with; only set it once.
        let previousProfile = FloatProfileStore.shared.profile(configDirectory: monitor.byPane[paneID]?.configDirectory)
        let previousProfileID = previousProfile.id
        let paneCwd = monitor.byPane[paneID]?.cwd
        let launch = FloatLaunch(
            presetName: pane.floatLaunch?.presetName ?? "",
            command: claudeCommand,
            profileID: profile.id,
            homeProfileID: FloatAccountHome.resolvedHome(pane.floatLaunch?.homeProfileID, previous: previousProfileID),
            tokenInjected: launchRecordsToken(tokenFile: tokenFile, tokenFallback: tokenFallback),
            tokenCarried: launchCarriesToken(tokenFile: tokenFile))
        // Subagents still running are cut off by the relaunch (restarts waste work): counted per account.
        let runningSubagents = monitor.runningSubagents(paneID: paneID)
        FloatEvents.record("switch_started", paneID: paneID,
                           fields: ["from": previousProfileID, "to": profile.id, "reason": reason.rawValue,
                                    "subagents": runningSubagents])
        if runningSubagents > 0, previousProfileID != profile.id {
            FloatEvents.record("subagent_interrupted_by_move", paneID: paneID, profile: previousProfile,
                               fields: ["count": runningSubagents, "to": profile.id, "reason": reason.rawValue])
        }

        let complete: (Bool) -> Void = { exited in
            defer { finish(paneID) }
            guard exited else {
                logger.notice("switch failed: claude did not exit pane=\(paneID, privacy: .public)")
                if reason.failuresAreSilent {
                    FloatEvents.record(reason.silentFailureEvent, paneID: paneID, profile: profile, fields: ["reason": "claude_running"])
                    onSilentFailure?("claude_running")
                    return
                }
                FloatEvents.record("switch_failed", paneID: paneID,
                                   fields: ["from": previousProfileID, "to": profile.id, "reason": "claude_running"])
                FloatAutoResume.shared.noteSwitchFailure(paneID: paneID)
                return reportFailure(pane, interactive: interactive)
            }
            if !interactive, let refusal = FloatClientAdapters.readinessRefusal(for: pane.floatLaunch?.client) {
                onSilentFailure?(refusal)
                return
            }
            // Text is typed only when the process table shows no Claude and the shell is at its prompt.
            if let refusal = typeRefusal(paneID: paneID) {
                logger.notice("switch failed: pane not idle pane=\(paneID, privacy: .public) reason=\(refusal, privacy: .public)")
                if reason.failuresAreSilent {
                    FloatEvents.record(reason.silentFailureEvent, paneID: paneID, profile: profile, fields: ["reason": refusal])
                    onSilentFailure?(refusal)
                    return
                }
                FloatEvents.record("switch_failed", paneID: paneID,
                                   fields: ["from": previousProfileID, "to": profile.id, "reason": refusal])
                FloatAutoResume.shared.noteSwitchFailure(paneID: paneID)
                return reportFailure(pane, interactive: interactive)
            }
            // The new login must already trust the folder, or Claude would stop at the trust dialog.
            let trust = FloatTrustCarryOver.prepare(cwd: paneCwd, from: previousProfile.accountFile, to: profile.accountFile)
            // Enter here only submits the launch command into the verified shell prompt.
            MainActor.assumeIsolated { model.sendText(line) }
            press(model, key: .enter, mods: [])
            FloatSwitchResume.shared.arm(paneID: paneID, reason: reason)
            pane.floatLaunch = launch
            FloatLayoutStore.shared.scheduleSave()
            // The preset that resumes this session follows it to the new login.
            if let sessionID { FloatPresetProfileSync.apply(sessionID: sessionID, profileID: profile.id) }
            FloatEvents.record("switch_completed", paneID: paneID, profile: profile,
                               fields: ["from": previousProfileID, "to": profile.id, "newSessionResumed": sessionID != nil,
                                        "trust": "\(trust)", "resume": resumeLabel(resumePlan, hadSession: liveSessionID != nil)])
            FloatTokenBurnMonitor.shared.noteWarmUp(paneID: paneID)
            confirmLaunch(paneID: paneID, model: model, profile: profile, from: previousProfileID, freshLine: freshLine,
                          retried: resumePlan == .fresh)
        }

        // The process table scan runs off the main thread. It runs even when the hook says Claude is off:
        // a live Claude the hook missed must never receive the typed line.
        DispatchQueue.global(qos: .utility).async {
            let targets = FloatClaudeProcesses.targets(paneID: paneID)
            DispatchQueue.main.async {
                if !interactive, let refusal = FloatClientAdapters.readinessRefusal(for: pane.floatLaunch?.client) {
                    finish(paneID)
                    onSilentFailure?(refusal)
                    return
                }
                switch FloatSwitchExitStart.decide(targetCount: targets.count, hookSaysRunning: claudeMayBeRunning) {
                case .typeNow:
                    complete(true)
                case .ctrlCFallback:
                    if !interactive {
                        sendAutomatedCtrlC(model, paneID: paneID, complete: complete)
                        return
                    }
                    sendCtrlC(model, paneID: paneID) { exited in
                        guard !exited else { return complete(true) }
                        signalLateTargets(paneID: paneID) { lateExited, _ in complete(lateExited) }
                    }
                case .signalTargets:
                    // Known PIDs: SIGINT, then SIGTERM, judged by the process being gone.
                    FloatExitRunner.run(targets: targets) { outcome, _ in
                        DispatchQueue.main.async { complete(outcome == .exited) }
                    }
                }
            }
        }
        return .accepted
    }

    /// "resumed" | "resumed_in_folder" | "fresh_no_transcript" | "fresh" (the pane had no session).
    static func resumeLabel(_ plan: FloatResumePlan.Plan, hadSession: Bool) -> String {
        switch plan {
        case .resume: "resumed"
        case .resumeIn: "resumed_in_folder"
        case .fresh: hadSession ? "fresh_no_transcript" : "fresh"
        }
    }

    /// A switch is only done when Claude runs in the pane. 20 s after the launch line, no Claude and a shell at its
    /// prompt means the resume failed (switch_resume_failed): a new Claude starts once, so the pane is never left dead.
    private static func confirmLaunch(paneID: String, model: Ghostty.Surface, profile: FloatProfile, from: String,
                                      freshLine: String, retried: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + FloatResumePlan.launchCheckDelay) {
            DispatchQueue.global(qos: .utility).async {
                let running = !FloatClaudeProcesses.targets(paneID: paneID).isEmpty
                DispatchQueue.main.async {
                    guard FloatClientAdapters.readinessRefusal(for: FloatControllerTools.surface(paneID)?.floatLaunch?.client) == nil else { return }
                    guard !running, typeRefusal(paneID: paneID) == nil else { return }
                    FloatEvents.record("switch_resume_failed", paneID: paneID, profile: profile,
                                       fields: ["from": from, "to": profile.id, "retry": retried ? "none" : "fresh"])
                    guard !retried else { return }
                    MainActor.assumeIsolated { model.sendText(freshLine) }
                    press(model, key: .enter, mods: [])
                    confirmLaunch(paneID: paneID, model: model, profile: profile, from: from, freshLine: freshLine, retried: true)
                }
            }
        }
    }

    /// nil when the pane's shell is at a prompt and may receive the launch line; otherwise a reason code.
    private static func typeRefusal(paneID: String) -> String? {
        let root = FloatPaneRoots.shared.root(for: paneID)
        return FloatSwitchTypeGate.refusal(root: root, shell: root.map { FloatProcessTable.shellSnapshot(pid: $0.pid) })
    }

    /// No PID found although the hook says Claude runs: Ctrl-C once, then wait
    /// until the pane shows no Claude (rediscovered or hook off).
    private static func sendCtrlC(_ model: Ghostty.Surface, paneID: String, complete: @escaping (Bool) -> Void) {
        logger.notice("no claude pid for pane=\(paneID, privacy: .public); falling back to Ctrl-C")
        for i in 0..<3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + ctrlCGap * Double(i)) {
                press(model, key: .c, mods: [.ctrl])
            }
        }
        FloatExitRunner.run(
            targets: [],
            settle: fallbackSettle,
            initialSent: [.interrupt: Date()],
            canTerminate: false,
            alive: { claudeStillRunning(paneID: paneID) }
        ) { outcome, _ in
            DispatchQueue.main.async { complete(outcome == .exited) }
        }
    }

    /// Automatic fallback rechecks the launch contract before every delayed key.
    private static func sendAutomatedCtrlC(_ model: Ghostty.Surface, paneID: String, complete: @escaping (Bool) -> Void) {
        logger.notice("no claude pid for pane=\(paneID, privacy: .public); falling back to Ctrl-C")
        for i in 0..<3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + ctrlCGap * Double(i)) {
                guard FloatClientAdapters.readinessRefusal(for: FloatControllerTools.surface(paneID)?.floatLaunch?.client) == nil else { return }
                press(model, key: .c, mods: [.ctrl])
            }
        }
        FloatExitRunner.run(
            targets: [],
            settle: fallbackSettle,
            initialSent: [.interrupt: Date()],
            canTerminate: false,
            alive: { claudeStillRunning(paneID: paneID) }
        ) { outcome, _ in
            DispatchQueue.main.async { complete(outcome == .exited) }
        }
    }

    /// The Ctrl-C fallback runs when no Claude PID was found, e.g. in a pane restored moments ago whose process tree
    /// was not indexed yet. If Claude survived it, look again: a PID found now gets the same SIGINT then SIGTERM as
    /// the normal path (never SIGKILL). Completion on the main thread: (exited, signalled).
    private static func signalLateTargets(paneID: String, completion: @escaping (Bool, Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let targets = FloatClaudeProcesses.targets(paneID: paneID)
            guard !targets.isEmpty else {
                DispatchQueue.main.async { completion(false, false) }
                return
            }
            logger.notice("claude pid found after Ctrl-C fallback pane=\(paneID, privacy: .public); signalling")
            FloatExitRunner.run(targets: targets) { outcome, signalled in
                DispatchQueue.main.async { completion(outcome == .exited, signalled) }
            }
        }
    }

    /// Fallback check: Claude is still in this pane (by process or by the hook).
    private static func claudeStillRunning(paneID: String) -> Bool {
        if !FloatClaudeProcesses.targets(paneID: paneID).isEmpty { return true }
        let phase = DispatchQueue.main.sync { FloatUsageMonitor.shared.states[paneID]?.phase }
        guard let phase else { return false }
        return phase != .off
    }

    private static func finish(_ paneID: String) {
        switchGuard.finish(paneID)
    }

    private static func reportFailure(_ pane: Ghostty.SurfaceView, interactive: Bool) {
        let title = "Claude가 종료되지 않았어"
        let body = "패널에서 Claude를 직접 종료(Ctrl-C 두 번)한 뒤 다시 전환해줘. 아무것도 입력하지 않았어."
        if interactive, let window = pane.window {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = body
            alert.beginSheetModal(for: window)
        } else {
            FloatNotifier.shared.post(pane, title: title, body: body)
        }
    }

    /// Signs a profile in, in its own window. Both CLI steps (`claude auth login`, then
    /// `claude setup-token`) run under `script`. The CLI opens the system browser itself, so the
    /// approval account is announced first (terminal line + notification). Each step's capture is
    /// wiped when its marker appears. On success the login mark clears "재로그인 필요".
    static func login(_ profile: FloatProfile) {
        let markURL = FloatAuthHealthStore.shared.loginMarkURL(profile.id)
        let markCommand = "mkdir -p \(FloatClaudeBridge.shellQuoted(markURL.deletingLastPathComponent().path)) && touch \(FloatClaudeBridge.shellQuoted(markURL.path))"
        let loginFile: URL
        let tokenFile: URL
        do {
            loginFile = try FloatTokenCapture.makeCaptureFile()
            tokenFile = try FloatTokenCapture.makeCaptureFile()
        } catch {
            logger.error("manual login could not start: \(error.localizedDescription, privacy: .public)")
            FloatNotifier.postApp(id: "manuallogin.\(profile.id)", title: "로그인 창을 준비하지 못했어",
                                  body: "다시 시도해줘.")
            return
        }
        // The new login replaces the old token, so the old one goes now.
        FloatClaudeTokenStore.shared.remove(profile.id)
        let email = FloatProfileStore.shared.accounts[profile.id]?.email
        let notice = FloatManualLoginScript.approvalNotice(email: email)
        FloatNotifier.postApp(id: "manuallogin.\(profile.id)", title: "\(profile.name) 로그인", body: notice)
        let script = FloatManualLoginScript.loginScript(markCommand: markCommand, loginCapture: loginFile,
                                                        tokenCapture: tokenFile, approvalNotice: notice)
        runInOwnWindow(script, profile: profile)

        // Login step: the file is wiped when its marker appears (or the capture goes away).
        FloatManualLoginWatch(file: loginFile) { _ in
            FloatSecureDelete.remove(loginFile)
        }.start()

        let capture = FloatTokenCapture(file: tokenFile, profileID: profile.id)
        FloatManualLoginWatch(file: tokenFile) { _ in
            _ = capture.conclude()
        }.start()
        capture.start { saved in
            FloatNotifier.postApp(
                id: "claudetoken.\(profile.id)",
                title: saved ? "\(profile.name) 로그인 저장했어" : "\(profile.name) 로그인 토큰을 못 받았어",
                body: saved ? "\(profile.name) 로그인으로 실행돼." : "로그인은 그대로 됐어. 다시 로그인하면 토큰을 다시 받아봐.")
        }
    }

    /// Also removes the stored long-lived token. The token itself is not revoked here.
    static func logout(_ profile: FloatProfile) {
        FloatClaudeTokenStore.shared.remove(profile.id)
        runInOwnWindow("unset \(FloatClaudeToken.envKey); claude auth logout; claude auth status", profile: profile)
    }

    /// The surface *command* (not typed input) is the script itself, so the
    /// surface — and its window — closes when the script exits.
    static func runInOwnWindow(_ script: String, profile: FloatProfile) {
        guard let appDelegate = NSApp.delegate as? AppDelegate else { return }
        let closing = "echo; read -sk1 '?끝났어. 아무 키나 누르면 이 창만 닫혀.'"
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = NSHomeDirectory()
        let withPath = FloatShell.prefixed(script: "\(script); \(closing)", directory: FloatShell.claudeDirectory)
        config.command = "/bin/zsh -lc \(FloatClaudeBridge.shellQuoted(withPath))"
        FloatPresetLauncher.applyProfile(profile.isDefault ? nil : profile.id, to: &config)
        if profile.isDefault {
            // Never inherit another profile's login from FloatTerm's own env.
            config.command = "/usr/bin/env -u CLAUDE_CONFIG_DIR -u \(FloatClaudeToken.envKey) " + (config.command ?? "")
        }
        _ = TerminalController.newWindow(appDelegate.ghostty, withBaseConfig: config)
    }

    /// Typed into an existing shell. Always states the token assignment (set or empty), so a
    /// token from the pane's previous login never carries over. The token itself is never typed.
    static func shellLine(_ command: String, profile: FloatProfile, store: FloatClaudeTokenStore = .shared,
                          tokenFallback: Bool = false, autoMemoryOff: Bool = FloatAutoMemory.isOff(),
                          hasLogin: (FloatProfile) -> Bool = { FloatClaudeLoginCache.shared.hasLogin($0) },
                          tokenPreferred: (FloatProfile) -> Bool = { FloatClaudeTokenPreference.shared.isPreferred($0.id) }) -> String {
        shellLine(command, profile: profile,
                  tokenFile: switchTokenFile(for: profile, tokenFallback: tokenFallback, store: store,
                                             hasLogin: hasLogin, tokenPreferred: tokenPreferred),
                  autoMemoryOff: autoMemoryOff)
    }

    /// `FloatLaunch.tokenInjected`: the line typed the token as the account's normal credential. A token
    /// fallback is excluded (its login had just failed); cloud relaunch selects by `carriesToken` instead,
    /// and skips accounts that are still token-preferred (see FloatCloudLoginRelaunch).
    static func launchRecordsToken(tokenFile: URL?, tokenFallback: Bool) -> Bool {
        tokenFile != nil && !tokenFallback
    }

    /// Whether the line carried the stored token at all (fallback included), recorded as `FloatLaunch.tokenCarried`.
    static func launchCarriesToken(tokenFile: URL?) -> Bool {
        tokenFile != nil
    }

    /// The stored token a switch line may carry: nil when the account's /login wins (see FloatClaudeLoginPolicy).
    /// A token fallback after a login failure always carries the stored token, even when /login exists,
    /// and so does every switch of an account whose /login failed (FloatClaudeTokenPreference).
    static func switchTokenFile(for profile: FloatProfile, tokenFallback: Bool,
                                store: FloatClaudeTokenStore = .shared,
                                hasLogin: (FloatProfile) -> Bool = { FloatClaudeLoginCache.shared.hasLogin($0) },
                                tokenPreferred: (FloatProfile) -> Bool = { FloatClaudeTokenPreference.shared.isPreferred($0.id) }) -> URL? {
        tokenFallback
            ? store.tokenFile(for: profile.id)
            : FloatClaudeLoginPolicy.launchTokenFile(for: profile, store: store, hasLogin: hasLogin,
                                                     tokenPreferred: tokenPreferred)
    }

    static func shellLine(_ command: String, profile: FloatProfile, tokenFile: URL?,
                          autoMemoryOff: Bool = FloatAutoMemory.isOff()) -> String {
        let token = FloatClaudeToken.assignment(tokenFile: tokenFile)
        let memory = FloatAutoMemory.prefix(for: command, off: autoMemoryOff)
        if let dir = profile.configDirectory {
            return token + memory + "CLAUDE_CONFIG_DIR=\(FloatClaudeBridge.shellQuoted(dir.path)) \(command)"
        }
        return token + memory + "env -u CLAUDE_CONFIG_DIR \(command)"
    }

    /// Types a line into a pane and presses Enter (used for "계속 진행").
    static func sendLine(_ text: String, to pane: Ghostty.SurfaceView) {
        typeText(text, to: pane)
        guard let model = pane.surfaceModel else { return }
        press(model, key: .enter, mods: [])
    }

    /// Types text without Enter. The caller presses Enter separately (see FloatSwitchResume.typeLine).
    static func typeText(_ text: String, to pane: Ghostty.SurfaceView) {
        #if DEBUG
        if let automationInput { return automationInput(text, pane.id.uuidString) }
        #endif

        guard let model = pane.surfaceModel else { return }
        MainActor.assumeIsolated { model.sendText(text) }
    }

    static func pressEnter(to pane: Ghostty.SurfaceView) {
        #if DEBUG
        if let automationInput { return automationInput("enter", pane.id.uuidString) }
        #endif

        guard let model = pane.surfaceModel else { return }
        press(model, key: .enter, mods: [])
    }

    /// One digit as a real key press. Typed text would land as a paste, which a menu does not take as a pick.
    static func pressDigit(_ digit: Int, to pane: Ghostty.SurfaceView) {
        #if DEBUG
        if let automationInput { return automationInput("digit:\(digit)", pane.id.uuidString) }
        #endif

        guard (0...9).contains(digit), let key = Ghostty.Input.Key(rawValue: "digit\(digit)"),
              let model = pane.surfaceModel else { return }
        let text = String(digit)
        MainActor.assumeIsolated {
            model.sendKeyEvent(.init(key: key, action: .press, text: text,
                                     unshiftedCodepoint: text.unicodeScalars.first?.value ?? 0))
            model.sendKeyEvent(.init(key: key, action: .release))
        }
    }

    private static func press(_ model: Ghostty.Surface, key: Ghostty.Input.Key, mods: Ghostty.Input.Mods) {
        MainActor.assumeIsolated {
            model.sendKeyEvent(.init(key: key, action: .press, mods: mods))
            model.sendKeyEvent(.init(key: key, action: .release, mods: mods))
        }
    }
}

/// Process lookup for a pane, as exit targets (PID + start time).
enum FloatClaudeProcesses {
    /// The pane's top-level Claude processes, descending from the pane's shell when that shell is known.
    static func targets(paneID: String) -> [FloatExitRunner.Target] {
        let candidates = FloatProcessTable.candidates()
        let root = FloatPaneRoots.shared.root(for: paneID)
        return FloatClaudeMatch.claudePIDs(paneID: paneID, root: root, in: candidates).compactMap { pid in
            FloatProcessTable.startTime(of: pid).map { FloatExitRunner.Target(pid: pid, startTime: $0) }
        }
    }
}
