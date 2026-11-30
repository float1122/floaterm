import AppKit
import SwiftUI

/// First-launch welcome: "open your AI and give it this", the setup guide link, a Copy button for the
/// one-line prompt, and a note that the controller pane needs a messenger.
enum FloatWelcome {
    static let guideURL = URL(string: "https://raw.githubusercontent.com/float1122/floaterm/main/docs/floaterm/SETUP-FOR-AI.md")!
    /// README "첫 설정" section, which explains the messenger relay for the controller.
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
    private static let menuTarget = MenuTarget()
    static let title = "Floaterm: Float AGI Project 시작 안내"

    private let state: FloatWelcomeState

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
        NSApp.activate(ignoringOtherApps: true)
    }

    private init(state: FloatWelcomeState) {
        self.state = state
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 360),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        window.title = Self.title
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.center()
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: FloatWelcomeView { [weak self] dontShowAgain in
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
    }

    private final class MenuTarget: NSObject {
        @objc func open() { FloatWelcomeWindowController.show() }
    }
}

private struct FloatWelcomeView: View {
    let onClose: (_ dontShowAgain: Bool) -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image("FloatermLogo")
                    .resizable()
                    .frame(width: 40, height: 40)
                    .accessibilityHidden(true)
                Text("쓰는 AI를 켜고 이걸 주세요")
                    .font(.title2.bold())
            }
            Text("Open the AI you use (Claude Code etc.) and give it this guide. It walks you through install, setup and daily use.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link("SETUP-FOR-AI.md — 설치·설정 안내 열기", destination: FloatWelcome.guideURL)
            HStack {
                Button(copied ? "복사했어요 / Copied" : "프롬프트 복사 / Copy prompt") {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(FloatWelcome.prompt, forType: .string)
                    copied = true
                }
                Text("AI에게 그대로 붙여 넣으세요")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(FloatAssistantLauncher.menuTitle) { FloatAssistantLauncher.open() }
                Text("심부름(로그인·구매·메일·SNS)을 맡길 칸, 돈·보내기 전엔 물어봐요")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                Text("컨트롤러 패널은 꼭 메신저와 연결하세요.")
                    .font(.callout)
                Link("방법 보기 (README)", destination: FloatWelcome.messengerURL)
                    .font(.callout)
            }
            Spacer(minLength: 0)
            HStack {
                Button("다시 보지 않기 / Don't show again") { onClose(true) }
                Spacer()
                Button("닫기 / Close") { onClose(false) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520, height: 360)
    }
}
