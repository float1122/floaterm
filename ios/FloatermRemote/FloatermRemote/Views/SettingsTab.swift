import SwiftUI

/// 설정: the paired Mac and, in a later stage, the Mac app's own settings (GET/PATCH /v1/settings).
struct SettingsTab: View {
    @EnvironmentObject private var model: AppModel
    @State private var pairing = false
    @State private var confirmForget = false

    var body: some View {
        NavigationStack {
            Form {
                Section("연결된 맥") {
                    if let mac = model.mac {
                        LabeledContent("이름", value: mac.name.isEmpty ? mac.host : mac.name)
                        LabeledContent("주소", value: "\(mac.host):\(mac.port)")
                        LabeledContent("이 기기", value: String(mac.device.prefix(8)))
                        Button("이 폰에서 연결 지우기", role: .destructive) { confirmForget = true }
                    } else {
                        Text("연결된 맥이 없어").foregroundStyle(.secondary)
                        Button("맥 연결하기") { pairing = true }
                    }
                }
                Section("프로필") {
                    if let practice = model.practice {
                        LabeledContent("수행 단계", value: practice.stageName)
                        Text(practice.nextText).font(.subheadline).foregroundStyle(.secondary)
                        if practice.records.isEmpty {
                            Text("아직 수행 기록이 없어").foregroundStyle(.secondary)
                        }
                        ForEach(practice.records) { record in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(record.title).font(.body)
                                Text(record.kindLabel + " · " + String(record.ts.prefix(10))).font(.caption).foregroundStyle(.secondary)
                                Text(record.refsText).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                    }
                    if model.avatars.isEmpty {
                        Text("컨트롤러가 아직 아바타를 그리지 않았어").foregroundStyle(.secondary)
                    }
                    ForEach(model.avatars) { avatar in
                        HStack(spacing: 12) {
                            AvatarBadge(avatar: avatar).frame(width: 56, height: 56)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(avatar.gen)세대" + (avatar.gen == model.avatar?.gen ? " · 지금" : "")).font(.headline)
                                Text(avatar.modelID).font(.caption).foregroundStyle(.secondary)
                                if !avatar.note.isEmpty { Text(avatar.note).font(.caption) }
                                Text(String(avatar.createdAt.prefix(10))).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("맥 설정") {
                    Text("맥에서 받은 설정이 없어").foregroundStyle(.secondary)
                }
            }
            .tabBarClearance()
            .navigationTitle("설정")
            .sheet(isPresented: $pairing) { PairingView() }
            .confirmationDialog("이 폰의 키와 연결 정보를 지울까? 맥 쪽 기기 목록은 맥 설정에서 지워.", isPresented: $confirmForget,
                                titleVisibility: .visible) {
                Button("지우기", role: .destructive) { model.forgetMac() }
            }
        }
    }
}
