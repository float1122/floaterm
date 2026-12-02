import SwiftUI

/// 대시보드: cards come from the Mac's dashboard API in a later stage. Until then it shows what it has: nothing.
struct DashboardTab: View {
    var body: some View {
        NavigationStack {
            ContentUnavailableView("카드가 없어", systemImage: "chart.bar",
                                   description: Text("맥이 보내는 대시보드 카드가 여기에 나와."))
                .navigationTitle("대시보드")
        }
    }
}
