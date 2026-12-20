import SwiftUI

/// 「알림」 tab: the Mac's automated alerts by day, newest first. Display only; 「모두 읽음」 sends the ack.
struct AlertsTab: View {
    var body: some View {
        NavigationStack { AlertsList() }
    }

    /// An ISO-8601 time from the Mac; nil when it does not parse (the day then falls back to the raw text).
    static func date(_ ts: String) -> Date? { ISO8601DateFormatter().date(from: ts) }

    struct DayGroup: Identifiable {
        let day: String
        let alerts: [RemoteAlert]
        var id: String { day }
    }

    static func days(_ alerts: [RemoteAlert]) -> [DayGroup] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "M월 d일 (E)"
        var order: [String] = []
        var groups: [String: [RemoteAlert]] = [:]
        for alert in alerts.reversed() {
            let day = date(alert.ts).map(formatter.string(from:)) ?? String(alert.ts.prefix(10))
            if groups[day] == nil { order.append(day) }
            groups[day, default: []].append(alert)
        }
        return order.map { DayGroup(day: $0, alerts: groups[$0] ?? []) }
    }
}

/// The alerts content, the same in the bottom 「알림」 tab and in the 알림 room of the 「대화」 list.
/// The caller gives the navigation stack.
struct AlertsList: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        List {
            if let problem = model.alertsProblem {
                Text(problem).font(.caption).foregroundStyle(.secondary)
            }
            if model.alerts.isEmpty {
                Text("아직 알림이 없어").foregroundStyle(.secondary)
            }
            ForEach(AlertsTab.days(model.alerts)) { group in
                Section(group.day) {
                    ForEach(group.alerts) { alert in
                        NavigationLink { AlertDetailView(alert: alert) } label: { AlertRow(alert: alert) }
                    }
                }
            }
        }
        .tabBarClearance()
        .navigationTitle("알림")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("모두 읽음") { Task { await model.markAllAlertsRead() } }
                    .disabled(model.unreadAlerts == 0)
            }
        }
        .refreshable { await model.loadAlerts() }
    }
}

private extension RemoteAlert.Severity {
    var color: Color {
        switch self {
        case .critical: .red
        case .warn: .orange
        case .info: .blue
        }
    }

    var label: String {
        switch self {
        case .critical: "심각"
        case .warn: "주의"
        case .info: "정보"
        }
    }
}

private struct AlertRow: View {
    let alert: RemoteAlert

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(alert.severity.color).frame(width: 10, height: 10).padding(.top, 5)
            VStack(alignment: .leading, spacing: 4) {
                Text(alert.title).lineLimit(2)
                HStack(spacing: 6) {
                    Text(alert.severity.label)
                    Text(alert.kind)
                    if let date = AlertsTab.date(alert.ts) { Text(date, style: .time) }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if alert.count > 1 {
                Text("×\(alert.count)")
                    .font(.caption).monospacedDigit().padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
        }
    }
}

private struct AlertDetailView: View {
    let alert: RemoteAlert

    var body: some View {
        List {
            Section {
                Label(alert.severity.label, systemImage: "circle.fill").foregroundStyle(alert.severity.color)
                Text(alert.title).font(.headline)
                if alert.count > 1 { Text("10분 안에 \(alert.count)번 왔어").font(.caption).foregroundStyle(.secondary) }
                Text(alert.ts).font(.caption).foregroundStyle(.secondary)
            }
            if !alert.body.isEmpty {
                Section { Text(alert.body).textSelection(.enabled) }
            }
        }
        .navigationTitle(alert.kind)
        .navigationBarTitleDisplayMode(.inline)
    }
}
