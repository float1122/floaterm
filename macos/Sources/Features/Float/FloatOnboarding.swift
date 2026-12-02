import AppKit
import Foundation
import OSLog
import Security

/// First-run onboarding: one "Claude Code 연결" button that chains what the settings toggles already do
/// (Claude Code bridge, browser MCP, shared memory hooks), adds a default `control-room` preset only when
/// there is no presets.json yet, makes that pane the controller and leaves one example to-do.
/// It reuses the Claude login already on the Mac: no token, no Keychain read, no permission prompt,
/// and no tag model download (memory starts without tags; Settings ▸ 기억 can fetch the model later).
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

    enum Claude: Equatable {
        case missing
        case found(directory: String)
    }

    enum Status: Equatable {
        case needsClaude
        case needsLogin
        case ready
        case connected

        /// The failure line the window shows for this status (nil = nothing is wrong).
        var failure: FloatOnboardingFailure? {
            switch self {
            case .needsClaude: .claudeMissing
            case .needsLogin: .notLoggedIn
            case .ready, .connected: nil
            }
        }
    }

    /// Looks in the same folders as FloatShell (pure file checks, no shell).
    static func detectClaude(home: String,
                             isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> Claude {
        FloatShell.firstDirectory(home: home, containing: isExecutable).map { .found(directory: $0) } ?? .missing
    }

    static func status(claude: Claude, loggedIn: Bool, connected: Bool) -> Status {
        guard claude != .missing else { return .needsClaude }
        guard loggedIn else { return .needsLogin }
        return connected ? .connected : .ready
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

/// What went wrong, as one line and one action (1:1).
enum FloatOnboardingFailure: CaseIterable, Equatable {
    case claudeMissing
    case notLoggedIn
    case settingsUnreadable
    case keychainPrompt
    case permissionNeeded
    case unsignedBuild

    var message: String {
        switch self {
        case .claudeMissing: "Claude Code가 안 보여. 먼저 설치해야 해"
        case .notLoggedIn: "Claude 로그인이 아직이야"
        case .settingsUnreadable: "설정 파일을 못 읽었어. 건드리지 않았어"
        case .keychainPrompt: "키체인 창이 뜨면 '허용'을 눌러"
        case .permissionNeeded: "이 기능은 권한이 필요해. 지금 안 줘도 나머지는 다 돼"
        case .unsignedBuild: "이 빌드는 서명이 없어서 권한을 다시 물어"
        }
    }

    var action: FloatOnboardingAction {
        switch self {
        case .claudeMissing: .copyInstallCommand
        case .notLoggedIn: .loginInPane
        case .settingsUnreadable: .openSettingsFile
        case .keychainPrompt: .continueAfterKeychainHint
        case .permissionNeeded: .openPrivacySettings
        case .unsignedBuild: .openSigningGuide
        }
    }
}

enum FloatOnboardingAction: CaseIterable, Equatable, Hashable {
    case copyInstallCommand
    case loginInPane
    case openSettingsFile
    case continueAfterKeychainHint
    case openPrivacySettings
    case openSigningGuide

    var title: String {
        switch self {
        case .copyInstallCommand: "설치 명령 복사"
        case .loginInPane: "패널에서 로그인"
        case .openSettingsFile: "설정 파일 열기"
        case .continueAfterKeychainHint: "알겠어, 계속"
        case .openPrivacySettings: "시스템 설정 열기"
        case .openSigningGuide: "서명 안내 보기"
        }
    }
}

enum FloatOnboardingStep: CaseIterable, Hashable {
    case bridge, mcp, memory, preset, controller, welcomeTodo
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
    /// Extra line for the failure (the file and backup paths).
    var detail: String?
    /// Paths left in place on disconnect, shown so the person can delete them by hand.
    var kept: [String] = []
}

/// Where the connector reads and writes, and the app-side steps it hands off.
struct FloatOnboardingEnvironment {
    var bridge: FloatClaudeBridge.Location
    var presets: FloatPresetStore
    var todos: FloatTodoStore
    var home: String
    var registerMCP: (_ done: @escaping (Bool, String) -> Void) -> Void
    var unregisterMCP: (_ done: @escaping (Bool, String) -> Void) -> Void
    var startMemory: () -> Void
    var stopMemory: () -> Void
    var hasController: () -> Bool
    /// Opens the preset in a pane and makes it the controller; false when no pane could be made.
    var launchController: (FloatPreset) -> Bool

    /// The real app: ~/.claude, Application Support, `claude mcp`, FloatMemory and a new window.
    @MainActor static var live: FloatOnboardingEnvironment {
        FloatOnboardingEnvironment(
            bridge: .live,
            presets: .shared,
            todos: .shared,
            home: NSHomeDirectory(),
            registerMCP: { FloatMCPRegistration.register(result: $0) },
            unregisterMCP: { FloatMCPRegistration.unregister(result: $0) },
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
            hasController: { FloatController.paneID != nil },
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
/// so a second press changes no file.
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

    func connect(completion: @escaping (FloatOnboardingReport) -> Void) {
        var report = FloatOnboardingReport()
        guard settingsReadable() else {
            report.failure = .settingsUnreadable
            report.detail = settingsDetail
            return completion(report)
        }
        do {
            if FloatClaudeBridge.isCurrent(at: env.bridge) {
                report.outcomes[.bridge] = .alreadyDone
            } else {
                try FloatClaudeBridge.install(at: env.bridge)
                report.outcomes[.bridge] = .done
            }
            if FloatMemoryBridge.isCurrent(at: env.bridge) {
                report.outcomes[.memory] = .alreadyDone
            } else {
                try FloatMemoryBridge.install(at: env.bridge)
                report.outcomes[.memory] = .done
            }
        } catch {
            Self.logger.error("onboarding hooks failed: \(error.localizedDescription, privacy: .public)")
            report.failure = .settingsUnreadable
            report.detail = settingsDetail
            return completion(report)
        }
        env.startMemory()
        report.outcomes[.preset] = ensurePreset()
        report.outcomes[.controller] = ensureController()
        report.outcomes[.welcomeTodo] = ensureWelcomeTodo()
        env.registerMCP { ok, text in
            report.outcomes[.mcp] = ok ? .done : .failed(text)
            completion(report)
        }
    }

    func disconnect(completion: @escaping (FloatOnboardingReport) -> Void) {
        var report = FloatOnboardingReport()
        guard settingsReadable() else {
            report.failure = .settingsUnreadable
            report.detail = settingsDetail
            return completion(report)
        }
        do {
            env.stopMemory()
            try FloatMemoryBridge.uninstall(at: env.bridge)
            report.outcomes[.memory] = .done
            try FloatClaudeBridge.uninstall(at: env.bridge)
            report.outcomes[.bridge] = .done
        } catch {
            report.failure = .settingsUnreadable
            report.detail = settingsDetail
            return completion(report)
        }
        report.kept = keptPaths()
        env.unregisterMCP { ok, text in
            report.outcomes[.mcp] = ok ? .done : .failed(text)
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
        env.presets.add(preset)
        return .done
    }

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
/// Re-checks every few seconds while something is missing, so installing or logging in shows up by itself.
@MainActor
final class FloatOnboardingModel: ObservableObject {
    static let recheckInterval: TimeInterval = 3

    @Published private(set) var status: FloatOnboarding.Status = .needsClaude
    @Published private(set) var failure: FloatOnboardingFailure?
    @Published private(set) var detail: String?
    @Published private(set) var busy = false
    /// False until the first check finishes (the window says 「확인 중」 meanwhile).
    @Published private(set) var checked = false
    @Published private(set) var resultLine: String?
    @Published var copied = false
    let unsigned = FloatOnboarding.isAdHocSigned()
    private var timer: Timer?

    func start() {
        refresh()
        timer?.invalidate()
        let timer = Timer(timeInterval: Self.recheckInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.status == .needsClaude || self.status == .needsLogin else { return }
                self.refresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// File checks plus the login presence check (never reads a Keychain item, so no prompt), off main.
    func refresh() {
        let claude = FloatOnboarding.detectClaude(home: NSHomeDirectory())
        let connected = FloatClaudeBridge.isInstalled && FloatMemoryBridge.isInstalled
        let profile = FloatProfileStore.shared.profile(id: FloatProfile.defaultID)
        DispatchQueue.global(qos: .userInitiated).async {
            let loggedIn = claude == .missing ? false : FloatClaudeLoginCache.shared.hasLogin(profile)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.apply(FloatOnboarding.status(claude: claude, loggedIn: loggedIn, connected: connected)) }
            }
        }
    }

    private func apply(_ next: FloatOnboarding.Status) {
        checked = true
        status = next
        // A settings failure stays until the next press; the status failure follows the checks.
        if failure != .settingsUnreadable { failure = next.failure }
        if next == .connected, resultLine == nil { resultLine = FloatOnboarding.welcomeLine }
    }

    func connect() {
        guard !busy else { return }
        busy = true
        failure = nil
        detail = nil
        FloatOnboardingConnector(.live).connect { [weak self] report in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.busy = false
                self.failure = report.failure
                self.detail = report.detail
                if report.failure == nil {
                    FloatStatusItem.shared.refresh()
                    self.resultLine = FloatOnboarding.welcomeLine
                    if case .failed(let text) = report.outcomes[.mcp] { self.detail = text }
                }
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
        case .openSettingsFile:
            NSWorkspace.shared.activateFileViewerSelecting([FloatClaudeBridge.settingsURL])
        case .continueAfterKeychainHint:
            failure = nil
        case .openPrivacySettings:
            if let url = FloatPermission.accessibility.settingsURL { NSWorkspace.shared.open(url) }
        case .openSigningGuide:
            NSWorkspace.shared.open(FloatOnboarding.signingGuideURL)
        }
    }
}
