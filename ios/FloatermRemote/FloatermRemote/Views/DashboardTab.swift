import SwiftUI

/// 대시보드: the owner's own links now; the Mac's dashboard cards (services, accounts, to-dos) come in a
/// later stage under them.
struct DashboardTab: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack {
            List {
                LinksSection(store: model.links)
                Section("카드") {
                    Text("맥이 보내는 대시보드 카드가 여기에 나와").foregroundStyle(.secondary)
                }
            }
            .tabBarClearance()
            .navigationTitle("대시보드")
        }
    }
}
