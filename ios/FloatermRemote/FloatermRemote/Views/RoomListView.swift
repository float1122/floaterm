import SwiftUI

/// The 「대화」 tab: one row per room, newest activity on top like Telegram. A tap pushes the room's own screen
/// (컨트롤러 = ChatTab, 알림 = the alerts list), unchanged.
struct RoomListView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack(path: $model.roomPath) {
            List(model.rooms) { room in
                NavigationLink(value: room.id) { RoomRow(room: room) }
            }
            .listStyle(.plain)
            .tabBarClearance()
            .navigationTitle("대화")
            .navigationDestination(for: RoomID.self) { id in
                switch id {
                case .controller: ChatTab()
                case .alerts: AlertsList()
                }
            }
        }
    }
}

private struct RoomRow: View {
    let room: RoomSummary

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: room.id.icon)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 40, height: 40)
                .background(.quaternary, in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(room.title).font(.headline)
                    Spacer()
                    if let time = RoomList.timeLabel(room.lastAt) {
                        Text(time).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                HStack {
                    Text(room.shownPreview)
                        .font(.subheadline).foregroundStyle(room.isEmpty ? .tertiary : .secondary).lineLimit(1)
                    Spacer()
                    if room.unread > 0 {
                        Text(room.unread > 999 ? "999+" : String(room.unread))
                            .font(.caption.bold()).monospacedDigit().foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Color.accentColor, in: Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
