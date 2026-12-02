import SwiftUI

/// 대화 tab: the first screen. Top switch 「대화하기 | 화면으로 보기」.
struct ChatTab: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("보기", selection: $model.chatMode) {
                    Text("대화하기").tag(AppModel.ChatMode.talk)
                    Text("화면으로 보기").tag(AppModel.ChatMode.screens)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                LinkBanner()

                switch model.chatMode {
                case .talk: ConversationView()
                case .screens: ScreensView()
                }
            }
            .navigationTitle(model.mac?.name ?? "Floaterm")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// One line about the connection when it is not simply connected.
struct LinkBanner: View {
    @EnvironmentObject private var model: AppModel
    @State private var confirmForget = false

    var body: some View {
        switch model.link {
        case .connected:
            EmptyView()
        case .connecting:
            Label("맥에 연결하는 중", systemImage: "antenna.radiowaves.left.and.right").banner()
        case .unpaired:
            Label("연결된 맥이 없어. 설정에서 연결해", systemImage: "link").banner()
        case .unreachable(let reason):
            Label(reason, systemImage: "exclamationmark.triangle").banner()
        case .needsRepair(let reason):
            VStack(spacing: 6) {
                Label(reason, systemImage: "exclamationmark.triangle")
                Button("연결 정보 지우고 다시 연결") { confirmForget = true }.font(.footnote.bold())
            }
            .banner()
            .confirmationDialog("이 폰의 키와 연결 정보를 지울까? 지운 뒤 맥에서 새 QR로 다시 연결해.", isPresented: $confirmForget,
                                titleVisibility: .visible) {
                Button("지우기", role: .destructive) { model.forgetMac() }
            }
        }
    }
}

private extension View {
    func banner() -> some View {
        font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 6).background(.thinMaterial)
    }
}

/// 대화하기: chat with the controller. The chat API comes in a later stage; until then this is an empty log.
struct ConversationView: View {
    var body: some View {
        ContentUnavailableView("대화 기록이 없어", systemImage: "bubble.left",
                               description: Text("컨트롤러와 주고받은 말이 여기에 쌓여."))
            .tabBarClearance()
    }
}
