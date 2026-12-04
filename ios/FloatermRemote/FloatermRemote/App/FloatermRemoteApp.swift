import SwiftUI

@main
struct FloatermRemoteApp: App {
    @UIApplicationDelegateAdaptor(MobileNotifications.self) private var notifications
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .background(KeyboardDismissInstaller())
                .onAppear { model.installNotificationHandlers() }
                .background(PrivacyCover(covered: PrivacyCover.shouldCover(scenePhase)))
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active: model.didBecomeActive()
                    case .background: model.didEnterBackground()
                    default: break
                    }
                }
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    /// `-Screen profile` opens on 설정 and `-Screen dashboard` on 대시보드, for screenshots.
    @State private var tab = ["profile": 2, "dashboard": 1][UserDefaults.standard.string(forKey: "Screen") ?? ""] ?? 0

    var body: some View {
        if model.locked {
            LockView()
        } else {
            TabView(selection: $model.selectedTab) {
                ChatTab()
                    .tabItem { Label("대화", systemImage: "bubble.left.and.bubble.right") }
                    .tag(0)
                DashboardTab()
                    .tabItem { Label("대시보드", systemImage: "chart.bar") }
                    .tag(1)
                SettingsTab()
                    .tabItem { Label("설정", systemImage: "gearshape") }
                    .tag(2)
            }
        }
    }
}

struct LockView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill").font(.largeTitle)
            Text("잠겨 있어").font(.headline)
            Button("잠금 풀기") { model.unlock() }
                .buttonStyle(.borderedProminent)
        }
        .onAppear { model.unlock() }
    }
}

/// A separate scene window also covers presented sheets before the app-switcher snapshot.
struct PrivacyCover: UIViewRepresentable {
    let covered: Bool
    static func shouldCover(_ phase: ScenePhase) -> Bool { phase != .active }

    func makeUIView(context: Context) -> HostView { HostView() }
    func updateUIView(_ view: HostView, context: Context) { view.setCovered(covered) }

    final class HostView: UIView {
        private var cover: UIWindow?
        private var covered = false
        private var observers: [NSObjectProtocol] = []

        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            // Notifications run synchronously, before UIKit takes its background snapshot.
            for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.setCovered(true)
                })
            }
            observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                                      object: nil, queue: .main) { [weak self] _ in
                self?.setCovered(false)
            })
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            setCovered(covered)
        }

        func setCovered(_ value: Bool) {
            covered = value
            guard value else { cover?.isHidden = true; return }
            if cover == nil, let scene = window?.windowScene {
                let privacy = UIWindow(windowScene: scene)
                privacy.windowLevel = .alert + 1
                let controller = UIViewController()
                controller.view.backgroundColor = .systemBackground
                privacy.rootViewController = controller
                cover = privacy
            }
            cover?.isHidden = false
        }
    }
}

/// Tapping anywhere outside a text field closes the keyboard, on every screen and sheet in the window.
/// Touches on a text field, or inside an area marked `keepsKeyboard()` (the composer with its send
/// button), leave it open. The tap is only observed: buttons and rows under it still get it.
final class KeyboardDismisser: NSObject, UIGestureRecognizerDelegate {
    static let shared = KeyboardDismisser()
    private let windows = NSHashTable<UIWindow>.weakObjects()
    private let zones = NSHashTable<UIView>.weakObjects()

    func install(on window: UIWindow) {
        guard !windows.contains(window) else { return }
        windows.add(window)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        window.addGestureRecognizer(tap)
    }

    func keep(_ zone: UIView) { zones.add(zone) }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        recognizer.view?.endEditing(true)
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let window = recognizer.view as? UIWindow else { return false }
        return !Self.keepsKeyboard(touched: touch.view, at: touch.location(in: window), in: window, zones: zones.allObjects)
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    /// True when the touch is on a text input (or inside one) or within a keep zone of the same window.
    static func keepsKeyboard(touched: UIView?, at point: CGPoint, in window: UIWindow, zones: [UIView]) -> Bool {
        var view = touched
        while let current = view {
            if current is UITextField || current is UITextView { return true }
            view = current.superview
        }
        return zones.contains { zone in
            zone.window === window && !zone.isHidden && zone.convert(zone.bounds, to: window).contains(point)
        }
    }
}

/// Installs `KeyboardDismisser` on the window this view lands in.
struct KeyboardDismissInstaller: UIViewRepresentable {
    func makeUIView(context: Context) -> HostView { HostView() }
    func updateUIView(_ view: HostView, context: Context) {}

    final class HostView: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { KeyboardDismisser.shared.install(on: window) }
        }
    }
}

/// Marks its frame as an area where a tap keeps the keyboard open.
struct KeyboardKeepZone: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        KeyboardDismisser.shared.keep(view)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}

extension View {
    /// A tap inside this view (e.g. the send button next to the field) does not close the keyboard.
    func keepsKeyboard() -> some View { background(KeyboardKeepZone()) }
}
