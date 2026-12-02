import AppKit
import Foundation
import OSLog
import Security

/// First-run onboarding: one "Claude Code 연결" button that chains what the settings toggles already do
/// (Claude Code bridge, browser MCP, shared memory hooks), adds a default `control-room` preset only when
/// there is no presets.json yet, opens that pane as the controller and leaves one example to-do.
/// It reuses the Claude login already on the Mac: no token, no permission prompt, no Keychain item data read
/// (the login check only asks whether an item exists), and no tag model download (memory starts without
/// tags; Settings ▸ 기억 can fetch the model later).
enum FloatOnboarding {
    static let connectTitle = "Claude Code 연결"
    static let disconnectTitle = "연결 해제"
    /// Claude Code's own installer (public docs: docs.claude.com, Claude Code setup).
    static let installCommand = "curl -fsSL https://claude.ai/install.sh | bash"
    static let installGuideURL = URL(string: "https://docs.claude.com/en/docs/claude-code/setup")!
    /// SETUP-FOR-AI.md signing note, for builds without a certificate.
    static let signingGuideURL = URL(string: "https://github.com/float1122/floaterm/blob/main/docs/floaterm/SETUP-FOR-AI.md")!
    static let welcomeLine = "연결됐어. 다음 설정은 컨트롤러 패널에 말로 해: 텔레그램 연결, 패널 추가, 기억 모델 받기"
    static let welcomeTodoTitle = "첫 할 일: 패널 하나 더 열어 보기"
    static let welcomeTodoSource = "onboarding"
    static let presetName = "control-room"
    static let presetFolder = "~/control-room"
    /// Longest the window waits for the login presence check before calling it unknown.
    static let loginCheckTimeout: TimeInterval = 2

    enum Claude: Equatable {
        case missing
        case found(directory: String)
    }

    enum Status: Equatable {
        case needsClaude
        case needsLogin
        /// The login check did not answer in time; never treated as logged in.
        case loginUnknown
        case ready
        case connected

        /// The failure line the window shows for this status (nil = nothing is wrong).
        var failure: FloatOnboardingFailure? {
            switch self {
            case .needsClaude: .claudeMissing
            case .needsLogin: .notLoggedIn
            case .loginUnknown: .loginUnknown
            case .ready, .connected: nil
            }
        }
    }

    /// `directory` is FloatShell.claudeDirectory (fixed folders, then the login-shell lookup), the same folder
    /// the MCP registration runs `claude` from. Found only when it holds an executable `claude`.
    static func detectClaude(directory: String?,
                             isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> Claude {
        guard let directory, isExecutable("\(directory)/claude") else { return .missing }
        return .found(directory: directory)
    }

    /// - Parameter loggedIn: nil when the check did not answer.
    static func status(claude: Claude, loggedIn: Bool?, connected: Bool) -> Status {
        guard claude != .missing else { return .needsClaude }
        guard let loggedIn else { return .loginUnknown }
        guard loggedIn else { return .needsLogin }
        return connected ? .connected : .ready
    }

    /// Runs `check` fresh (no cache) with a deadline. nil = no answer in time. Call off the main thread.
    static func loginState(profile: FloatProfile = .default, timeout: TimeInterval = loginCheckTimeout,
                           check: @escaping (FloatProfile) -> Bool = FloatClaudeLoginPolicy.hasLoginCredentials) -> Bool? {
        let lock = NSLock()
        var answer: Bool?
        let done = DispatchSemaphore(value: 0)
        // Own thread, not the shared GCD pool: a busy pool must not turn a quick answer into "unknown".
        Thread.detachNewThread {
            let value = check(profile)
            lock.withLock { answer = value }
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        return lock.withLock { answer }
    }

    /// A controller counts only while its pane is still open (the saved ID survives a closed pane).
    static func controllerIsLive(paneID: String?, isLive: (String) -> Bool) -> Bool {
        guard let paneID else { return false }
        return isLive(paneID)
    }

    /// The default preset made when presets.json does not exist yet.
    static func defaultPreset() -> FloatPreset {
        FloatPreset(name: presetName, command: "claude", folder: presetFolder)
    }

    /// Connect never asks about the tag model: an unanswered consent becomes "no" (settings can still download).
    static func taggerConsentForConnect(current: String?) -> String {
        current ?? "no"
    }

    /// True when this app has an ad-hoc signature (a source build without a certificate).
    static func isAdHocSigned() -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let flags = (dict[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value else { return false }
        return flags & SecCodeSignatureFlags.adhoc.rawValue != 0
    }
}

/// What the welcome window (and 「연결 해제」) can show: one line and one action each.
/// Keychain and privacy prompts are not here: connect never raises them (they belong to the token login and
/// to the feature that needs the permission, which have their own messages).
enum FloatOnboardingFailure: CaseIterable, Equatable {
    case claudeMissing
    case notLoggedIn
    case loginUnknown
    case settingsUnreadable
    case settingsWriteFailed
    case incomplete
    case unsignedBuild

    var message: String {
        switch self {
        case .claudeMissing: "Claude Code가 안 보여. 먼저 설치해야 해"
        case .notLoggedIn: "Claude 로그인이 아직이야"
        case .loginUnknown: "로그인 확인이 늦어지고 있어. 확인되면 버튼이 켜져"
        case .settingsUnreadable: "설정 파일을 못 읽었어. 건드리지 않았어"
        case .settingsWriteFailed: "설정 파일에 못 썼어. 설정은 그대로야"
        case .incomplete: "몇 단계가 안 끝났어. 다시 해도 된 건 그대로야"
        case .unsignedBuild: "이 빌드는 서명이 없어서 권한을 다시 물어"
        }
    }

    var action: FloatOnboardingAction {
        switch self {
        case .claudeMissing: .copyInstallCommand
        case .notLoggedIn: .loginInPane
        case .loginUnknown: .recheck
        case .settingsUnreadable, .settingsWriteFailed: .openSettingsFile
        case .incomplete: .retry
        case .unsignedBuild: .openSigningGuide
        }
    }
}

enum FloatOnboardingAction: CaseIterable, Equatable, Hashable {
    case copyInstallCommand
    case loginInPane
    case recheck
    case openSettingsFile
    case retry
    case openSigningGuide

    var title: String {
        switch self {
        case .copyInstallCommand: "설치 명령 복사"
        case .loginInPane: "패널에서 로그인"
        case .recheck: "다시 확인"
        case .openSettingsFile: "설정 파일 열기"
        case .retry: "다시 시도"
        case .openSigningGuide: "서명 안내 보기"
        }
    }
}

enum FloatOnboardingStep: CaseIterable, Hashable {
    case bridge, mcp, memory, preset, controller, welcomeTodo

    var label: String {
        switch self {
        case .bridge: "Claude Code 연동"
        case .mcp: "브라우저 도구(MCP)"
        case .memory: "공유 기억"
        case .preset: "기본 프리셋"
        case .controller: "컨트롤러 패널"
        case .welcomeTodo: "첫 할 일"
        }
    }
}

enum FloatOnboardingOutcome: Equatable {
    case done
    case alreadyDone
    case skipped
    case failed(String)
}

struct FloatOnboardingReport: Equatable {
    var outcomes: [FloatOnboardingStep: FloatOnboardingOutcome] = [:]
    var failure: FloatOnboardingFailure?
    /// Extra line for the failure: the file and backup paths, or which steps failed and which went through.
    var detail: String?
    /// Paths left in place on disconnect, shown so the person can delete them by hand.
    var kept: [String] = []

    /// Any failed step makes the report `.incomplete`, naming the failed steps and the ones that changed.
    mutating func finish() {
        let order = FloatOnboardingStep.allCases
        let failed = order.compactMap { step -> String? in
            if case .failed(let why) = outcomes[step] { return "\(step.label): \(why)" }
            return nil
        }
        guard failure == nil, !failed.isEmpty else { return }
        failure = .incomplete
        let done = order.filter { outcomes[$0] == .done }.map(\.label)
        detail = "안 된 것: " + failed.joined(separator: "; ")
            + (done.isEmpty ? "" : " / 된 것: " + done.joined(separator: ", "))
    }
}

/// Where the connector reads and writes, and the app-side steps it hands off.
struct FloatOnboardingEnvironment {
    var bridge: FloatClaudeBridge.Location
    var presets: FloatPresetStore
    var todos: FloatTodoStore
    var home: String
    /// Registers the MCP server; `done` gets `.alreadyDone` when every login already had it.
    var registerMCP: (_ done: @escaping (FloatOnboardingOutcome) -> Void) -> Void
    var unregisterMCP: (_ done: @escaping (FloatOnboardingOutcome) -> Void) -> Void
    var startMemory: () -> Void
    var stopMemory: () -> Void
    /// A designated controller whose pane is still open.
    var hasController: () -> Bool
    /// Opens the preset in a pane and makes it the controller; false when no pane could be made.
    var launchController: (FloatPreset) -> Bool

    private static func outcome(ok: Bool, changed: Bool, report: String) -> FloatOnboardingOutcome {
        guard ok else { return .failed(report) }
        return changed ? .done : .alreadyDone
    }

    /// The real app: ~/.claude, Application Support, `claude mcp`, FloatMemory and a new window.
    @MainActor static var live: FloatOnboardingEnvironment {
        FloatOnboardingEnvironment(
            bridge: .live,
            presets: .shared,
            todos: .shared,
            home: NSHomeDirectory(),
            registerMCP: { done in FloatMCPRegistration.register { done(outcome(ok: $0, changed: $1, report: $2)) } },
            unregisterMCP: { done in FloatMCPRegistration.unregister { done(outcome(ok: $0, changed: $1, report: $2)) } },
            startMemory: {
                MainActor.assumeIsolated {
                    FloatTagger.consent = FloatOnboarding.taggerConsentForConnect(current: FloatTagger.consent)
                    FloatMemory.isEnabled = true
                    FloatMemory.shared.start()
                }
            },
            stopMemory: {
                FloatMemory.isEnabled = false
                FloatMemory.shared.stop()
            },
            hasController: {
                MainActor.assumeIsolated {
                    FloatOnboarding.controllerIsLive(paneID: FloatController.paneID) { id in
                        guard let uuid = UUID(uuidString: id), let app = NSApp.delegate as? AppDelegate else { return false }
                        return app.findSurface(forUUID: uuid) != nil
                    }
                }
            },
            launchController: { preset in
                MainActor.assumeIsolated {
                    guard let pane = FloatPresetLauncher.launch(preset, target: .window) else { return false }
                    FloatController.designate(paneID: pane.id.uuidString, sessionID: nil)
                    return true
                }
            })
    }
}

/// Chains the existing steps. Each one checks first and reports 「이미 됨」 when there is nothing to do,
/// so a second press changes no file. settings.json is written once per connect or disconnect, so it is
/// either fully updated or left as it was.
struct FloatOnboardingConnector {
    private static let logger = Logger(subsystem: "do.float.term", category: "onboarding")
    let env: FloatOnboardingEnvironment

    init(_ env: FloatOnboardingEnvironment) { self.env = env }

    private var settingsDetail: String {
        "\(env.bridge.settingsURL.path) (백업: \(env.bridge.backupURL.path))"
    }

    /// Unreadable settings.json: stop before any write.
    private func settingsReadable() -> Bool {
        do {
            _ = try FloatClaudeBridge.readSettings(at: env.bridge)
            return true
        } catch {
            return false
        }
    }

    private func fail(_ failure: FloatOnboardingFailure, _ report: inout FloatOnboardingReport) {
        report.failure = failure
        report.detail = settingsDetail
    }

    func connect(completion: @escaping (FloatOnboardingReport) -> Void) {
        var report = FloatOnboardingReport()
        guard settingsReadable() else {
            fail(.settingsUnreadable, &report)
            return completion(report)
        }
        let bridgeCurrent = FloatClaudeBridge.isCurrent(at: env.bridge)
        let memoryCurrent = FloatMemoryBridge.isCurrent(at: env.bridge)
        if !(bridgeCurrent && memoryCurrent) {
            do {
                try writeMemoryScript()
                let location = env.bridge
                try FloatClaudeBridge.install(at: location) { hooks in
                    FloatMemoryBridge.adding(to: FloatMemoryBridge.removing(from: hooks, at: location), at: location)
                }
            } catch {
                Self.logger.error("onboarding hooks failed: \(error.localizedDescription, privacy: .public)")
                fail(.settingsWriteFailed, &report)
                return completion(report)
            }
        }
        report.outcomes[.bridge] = bridgeCurrent ? .alreadyDone : .done
        report.outcomes[.memory] = memoryCurrent ? .alreadyDone : .done
        env.startMemory()
        let preset = ensurePreset()
        report.outcomes[.preset] = preset
        // The controller's claude starts after the MCP entry exists, so its first session has the tools.
        env.registerMCP { mcp in
            report.outcomes[.mcp] = mcp
            report.outcomes[.controller] = preset == .done ? ensureController() : .skipped
            report.outcomes[.welcomeTodo] = ensureWelcomeTodo()
            report.finish()
            completion(report)
        }
    }

    func disconnect(completion: @escaping (FloatOnboardingReport) -> Void) {
        var report = FloatOnboardingReport()
        guard settingsReadable() else {
            fail(.settingsUnreadable, &report)
            return completion(report)
        }
        do {
            let location = env.bridge
            try FloatClaudeBridge.uninstall(at: location) { FloatMemoryBridge.removing(from: $0, at: location) }
        } catch {
            fail(.settingsWriteFailed, &report)
            return completion(report)
        }
        report.outcomes[.bridge] = .done
        report.outcomes[.memory] = .done
        // Memory stops only once its hooks are gone.
        env.stopMemory()
        report.kept = keptPaths()
        env.unregisterMCP { mcp in
            report.outcomes[.mcp] = mcp
            report.finish()
            completion(report)
        }
    }

    /// Never deleted by disconnect: the presets, the control-room folder and the memory database.
    func keptPaths() -> [String] {
        let fm = FileManager.default
        let control = FloatOnboarding.presetFolder.replacingOccurrences(of: "~", with: env.home)
        let memory = env.bridge.supportDirectory.appendingPathComponent("mem", isDirectory: true).path
        return [env.presets.fileURL.path, control, memory].filter { fm.fileExists(atPath: $0) }
    }

    private func writeMemoryScript() throws {
        let script = FloatMemoryBridge.hookScriptURL(at: env.bridge)
        try FileManager.default.createDirectory(at: env.bridge.supportDirectory, withIntermediateDirectories: true)
        try FloatMemoryBridge.hookScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    private func ensurePreset() -> FloatOnboardingOutcome {
        guard !FileManager.default.fileExists(atPath: env.presets.fileURL.path) else { return .alreadyDone }
        let preset = FloatOnboarding.defaultPreset()
        let folder = preset.folder.replacingOccurrences(of: "~", with: env.home)
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return .failed(error.localizedDescription)
        }
        return env.presets.add(preset) ? .done : .failed("presets.json에 못 썼어 (\(env.presets.fileURL.path))")
    }

    /// Only for the preset this connect just made; an existing setup's presets are never launched on their own.
    private func ensureController() -> FloatOnboardingOutcome {
        if env.hasController() { return .alreadyDone }
        guard let preset = env.presets.presets.first(where: { $0.name == FloatOnboarding.presetName }) else {
            return .skipped
        }
        return env.launchController(preset) ? .done : .failed("패널을 열지 못했어")
    }

    private func ensureWelcomeTodo() -> FloatOnboardingOutcome {
        let title = FloatOnboarding.welcomeTodoTitle
        let seen = env.todos.todos + env.todos.archived + env.todos.deleted
        guard !seen.contains(where: { $0.title == title && $0.source == FloatOnboarding.welcomeTodoSource }) else {
            return .alreadyDone
        }
        let todo = FloatTodoRules.make(title: title, detail: FloatOnboarding.welcomeLine, assignee: .owner,
                                       source: FloatOnboarding.welcomeTodoSource, by: .controller, now: Date())
        return env.todos.add(todo) ? .done : .failed("할 일을 저장하지 못했어")
    }
}

/// The welcome window's state: what is missing, the connect button, and the failure action.
/// Re-checks every few seconds while something is missing or unknown, so installing or logging in shows up by
/// itself. The window controller owns it and starts/stops the re-check with the window.
@MainActor
final class FloatOnboardingModel: ObservableObject {
    static let recheckInterval: TimeInterval = 3
    /// Every this many re-checks, ask the login shell again for `claude` (npm, nvm, volta, bun installs).
    static let shellLookupEvery = 4

    @Published private(set) var status: FloatOnboarding.Status = .needsClaude
    @Published private(set) var failure: FloatOnboardingFailure?
    @Published private(set) var detail: String?
    @Published private(set) var busy = false
    /// False until the first check finishes (the window says 「확인 중」 meanwhile).
    @Published private(set) var checked = false
    @Published private(set) var resultLine: String?
    @Published var copied = false
    let unsigned = FloatOnboarding.isAdHocSigned()
    /// A failure from the last connect press; stays until the next press (status checks do not clear it).
    private var connectFailure: FloatOnboardingFailure?
    private var timer: Timer?
    private var ticks = 0

    var isWatching: Bool { timer != nil }

    func start() {
        refresh()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.recheckInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        guard [.needsClaude, .needsLogin, .loginUnknown].contains(status) else { return }
        ticks += 1
        if status == .needsClaude, ticks % Self.shellLookupEvery == 0 { FloatShell.warmUp() }
        refresh()
    }

    /// The claude folder (FloatShell, as the MCP registration uses it) and a fresh login presence check, off main.
    func refresh() {
        let claude = FloatOnboarding.detectClaude(directory: FloatShell.claudeDirectory)
        let connected = FloatClaudeBridge.isInstalled && FloatMemoryBridge.isInstalled
        DispatchQueue.global(qos: .userInitiated).async {
            let loggedIn: Bool? = claude == .missing ? false : FloatOnboarding.loginState()
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.apply(FloatOnboarding.status(claude: claude, loggedIn: loggedIn, connected: connected)) }
            }
        }
    }

    private func apply(_ next: FloatOnboarding.Status) {
        checked = true
        status = next
        failure = connectFailure ?? next.failure
        if next == .connected, failure == nil, resultLine == nil { resultLine = FloatOnboarding.welcomeLine }
    }

    func connect() {
        guard !busy else { return }
        busy = true
        connectFailure = nil
        failure = nil
        detail = nil
        resultLine = nil
        FloatOnboardingConnector(.live).connect { [weak self] report in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.busy = false
                self.connectFailure = report.failure
                self.failure = report.failure
                self.detail = report.detail
                FloatStatusItem.shared.refresh()
                if report.failure == nil { self.resultLine = FloatOnboarding.welcomeLine }
                self.refresh()
            }
        }
    }

    func perform(_ action: FloatOnboardingAction) {
        switch action {
        case .copyInstallCommand:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(FloatOnboarding.installCommand, forType: .string)
            copied = true
        case .loginInPane:
            // A plain `claude` pane; the person logs in there (nothing is typed for them).
            FloatPresetLauncher.launch(FloatPreset(name: "claude", command: "claude", folder: ""), target: .window)
        case .recheck:
            FloatShell.warmUp()
            refresh()
        case .openSettingsFile:
            NSWorkspace.shared.activateFileViewerSelecting([FloatClaudeBridge.settingsURL])
        case .retry:
            connect()
        case .openSigningGuide:
            NSWorkspace.shared.open(FloatOnboarding.signingGuideURL)
        }
    }
}
