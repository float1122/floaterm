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
