import AppKit
import SwiftUI

/// First-launch welcome: one "Claude Code 연결" button (FloatOnboarding), with the older
/// "give your AI the setup guide" prompt kept under a disclosure.
enum FloatWelcome {
    static let guideURL = URL(string: "https://raw.githubusercontent.com/float1122/floaterm/main/docs/floaterm/SETUP-FOR-AI.md")!
    /// README "첫 설정" section, which explains the owner bot.
    static let messengerURL = URL(string: "https://github.com/float1122/floaterm#%EC%B2%AB-%EC%84%A4%EC%A0%95")!
    static let prompt = "\(guideURL.absoluteString) 를 읽고 이 Mac에 Floaterm을 차근차근 설치·설정해 줘. "
        + "비밀값이나 권한이 필요한 일은 하기 전에 나한테 먼저 물어봐. "
        + "(Read it and set up Floaterm on this Mac step by step, asking me before anything that needs a secret or a permission.)"
    static let menuTitle = "Floaterm 시작 안내…"

    /// Adds the reopen item to `menu` once (a second call finds it by title and only rewires it).
    static func installMenuItem(in menu: NSMenu, target: AnyObject, action: Selector) {
        let item = menu.items.first { $0.title == menuTitle }
            ?? {
                let created = NSMenuItem(title: menuTitle, action: nil, keyEquivalent: "")
                menu.insertItem(created, at: 0)
                return created
            }()
        item.action = action
        item.target = target
    }
}

/// When the welcome window shows by itself. Pure apart from the injected defaults.
///
/// - The first launch shows it once and marks it seen right away, so it never nags again,
///   even when the window is closed with the plain Close button or the app quits.
/// - "다시 보지 않기" is the explicit, persistent opt-out (kept even if the seen mark is lost).
/// - The menu item always reopens it and changes nothing here.
struct FloatWelcomeState {
    static let seenKey = "FloatWelcomeSeen"
    static let dontShowAgainKey = "FloatWelcomeDontShowAgain"

    let defaults: UserDefaults

    var shouldShowOnLaunch: Bool {
        !defaults.bool(forKey: Self.seenKey) && !defaults.bool(forKey: Self.dontShowAgainKey)
    }

    func markShown() {
        defaults.set(true, forKey: Self.seenKey)
    }

    func close(dontShowAgain: Bool) {
        markShown()
        if dontShowAgain { defaults.set(true, forKey: Self.dontShowAgainKey) }
    }
}

/// The welcome window. One instance; Help ▸ Floaterm 시작 안내… reopens it.
final class FloatWelcomeWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: FloatWelcomeWindowController?
    /// The open (or last opened) window, for tests.
    static var current: FloatWelcomeWindowController? { shared }
    private static let menuTarget = MenuTarget()
    static let title = "Floaterm: Float AGI Project 시작 안내"

    private let state: FloatWelcomeState
    /// Owned here, not by the view: the window is reused, so the re-check follows the window, not SwiftUI.
    let model = FloatOnboardingModel()

    /// Called once at launch: adds the menu item and shows the window on the first launch only.
    static func installAndShowIfFirstLaunch(defaults: UserDefaults = .standard) {
        if let menu = NSApp.helpMenu ?? NSApp.mainMenu?.items.first?.submenu {
            FloatWelcome.installMenuItem(in: menu, target: menuTarget, action: #selector(MenuTarget.open))
        }
        let state = FloatWelcomeState(defaults: defaults)
        guard state.shouldShowOnLaunch else { return }
        state.markShown()
        show(defaults: defaults)
    }

    static func show(defaults: UserDefaults = .standard) {
        let controller = shared ?? FloatWelcomeWindowController(state: FloatWelcomeState(defaults: defaults))
        shared = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.model.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    private init(state: FloatWelcomeState) {
        self.state = state
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        window.title = Self.title
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.center()
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: FloatWelcomeView(model: model) { [weak self] dontShowAgain in
            self?.dismiss(dontShowAgain: dontShowAgain)
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func dismiss(dontShowAgain: Bool) {
        state.close(dontShowAgain: dontShowAgain)
        window?.close()
    }

    /// The title bar close button counts as a plain Close.
    func windowWillClose(_ notification: Notification) {
        state.markShown()
        model.stop()
    }

    private final class MenuTarget: NSObject {
        @objc func open() { FloatWelcomeWindowController.show() }
    }
}

private struct FloatWelcomeView: View {
    @ObservedObject var model: FloatOnboardingModel
    let onClose: (_ dontShowAgain: Bool) -> Void
    @State private var copiedPrompt = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image("FloatermLogo")
                    .resizable()
                    .frame(width: 40, height: 40)
                    .accessibilityHidden(true)
                Text("Claude Code 하나만 연결하면 돼")
                    .font(.title2.bold())
            }
            Text("이 Mac의 Claude 로그인을 그대로 써. 상태등·알림, 패널 브라우저 도구, 공유 기억, 할 일, 컨트롤러 패널이 바로 켜져.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button(model.status == .connected ? "연결됨" : FloatOnboarding.connectTitle) { model.connect() }
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.busy || model.status != .ready)
                if model.busy || !model.checked { ProgressView().controlSize(.small) }
                if !model.checked { Text("확인 중…").font(.caption).foregroundStyle(.secondary) }
            }

            if let failure = model.failure {
                HStack(spacing: 8) {
                    Text(failure.message).font(.callout.weight(.medium)).foregroundStyle(.orange)
                    Button(failure.action == .copyInstallCommand && model.copied ? "복사했어" : failure.action.title) {
                        model.perform(failure.action)
                    }
                    .controlSize(.small)
                }
                if failure == .claudeMissing {
                    Text(FloatOnboarding.installCommand).font(.caption.monospaced()).textSelection(.enabled)
                    Text("터미널에 붙여 넣고 끝나면 여기서 저절로 다시 찾아.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let detail = model.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let line = model.resultLine {
                Text(line).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if model.unsigned {
                HStack(spacing: 8) {
                    Text(FloatOnboardingFailure.unsignedBuild.message).font(.caption).foregroundStyle(.secondary)
                    Button(FloatOnboardingFailure.unsignedBuild.action.title) { model.perform(.openSigningGuide) }
                        .controlSize(.mini)
                }
            }

            Spacer(minLength: 0)
            DisclosureGroup("다른 방법: AI에게 설치 안내 주기") {
                HStack {
                    Link("SETUP-FOR-AI.md", destination: FloatWelcome.guideURL)
                    Button(copiedPrompt ? "복사했어요 / Copied" : "프롬프트 복사 / Copy prompt") {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(FloatWelcome.prompt, forType: .string)
                        copiedPrompt = true
                    }
                    .controlSize(.small)
                }
                .padding(.top, 4)
            }
            .font(.caption)
            HStack {
                Button("다시 보지 않기 / Don't show again") { onClose(true) }
                Spacer()
                Button("닫기 / Close") { onClose(false) }
            }
        }
        .padding(20)
        .frame(width: 520, height: 400)
    }
}
