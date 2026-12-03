import SwiftUI

@main
struct FloatermRemoteApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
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
            TabView(selection: $tab) {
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
