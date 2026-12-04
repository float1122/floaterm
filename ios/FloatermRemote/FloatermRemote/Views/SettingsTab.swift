import SwiftUI

/// Phone-local sections and the Mac's allowlisted settings schema.
struct SettingsTab: View {
    @EnvironmentObject private var model: AppModel
    @State private var pairing = false
    @State private var confirmForget = false
    @State private var confirmUnpair = false
    @State private var changes: [String: RemoteSettingValue] = [:]
    @State private var draftRevision: Int?
    @State private var pending: PendingSettings?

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
                if model.mac != nil {
                    Section("기기") {
                        ForEach(model.devices) { device in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(device.name + (device.isSelf ? " · 이 폰" : ""))
                                Text(device.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                        if model.devicesLoading { ProgressView() }
                        if let problem = model.devicesProblem { Text(problem).foregroundStyle(.orange) }
                        Text("다른 기기 해제는 Mac에서").font(.caption).foregroundStyle(.secondary)
                        Button("이 폰 연결 해제", role: .destructive) { confirmUnpair = true }
                            .disabled(model.link != .connected || model.locked)
                        Button("기기 목록 새로고침") { Task { await model.loadDevices() } }
                            .disabled(model.devicesLoading || model.locked)
                    }
                    Section("알림") {
                        Button("알림 허용 및 등록") { Task { await model.enableNotifications() } }
                        Toggle("알림 미리보기", isOn: $model.pushPreview)
                        if let problem = model.pushProblem { Text(problem).font(.caption).foregroundStyle(.secondary) }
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
                if let settings = model.settings {
                    ForEach(settings.groups) { group in
                        Section(group.title) {
                            ForEach(group.items) { item in
                                RemoteSettingRow(item: item, value: binding(item))
                                    .disabled(!item.writable || model.locked || pending != nil)
                            }
                        }
                    }
                } else {
                    Section("맥 설정") {
                        if model.settingsLoading { ProgressView() }
                        else { Text("맥에서 받은 설정이 없어").foregroundStyle(.secondary) }
                    }
                }
                Section {
                    if let problem = model.settingsProblem { Text(problem).font(.subheadline).foregroundStyle(.orange) }
                    if !changes.isEmpty {
                        Button("변경 \(changes.count)개 확인") {
                            if let revision = draftRevision { pending = PendingSettings(revision: revision, changes: changes, mac: model.mac) }
                        }
                        .disabled(changes.count > 32 || model.locked)
                        Button("변경 취소", role: .cancel) { clearDraft() }
                    }
                    Button("맥 설정 새로고침") { Task { await model.loadSettings() } }
                        .disabled(model.settingsLoading || model.locked)
                }
            }
            .tabBarClearance()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("설정")
            .sheet(isPresented: $pairing) { PairingView() }
            .sheet(item: $pending) { edit in
                SettingsConfirmSheet(pending: edit, onDone: clearDraft)
            }
            .task { await model.loadSettings(); await model.loadDevices() }
            .refreshable { await model.loadSettings(); await model.loadDevices() }
            .onChange(of: model.settings?.revision) { _, revision in
                if pending == nil, !changes.isEmpty, revision != draftRevision {
                    clearDraft()
                    model.settingsProblem = RemoteSettings.conflictMessage
                }
            }
            .onChange(of: model.mac) { _, mac in
                clearDraft()
                if mac == nil { pairing = true }
            }
            .onChange(of: model.link) { _, link in
                if link == .connected { Task { await model.loadDevices() } }
            }
            .confirmationDialog("맥에서 이 폰과 푸시 등록을 지울까?", isPresented: $confirmUnpair, titleVisibility: .visible) {
                Button("Face ID로 연결 해제", role: .destructive) { Task { await model.unpairMac() } }
            }
            .confirmationDialog("이 폰의 키와 연결 정보를 지울까? 맥 쪽 기기 목록은 맥 설정에서 지워.", isPresented: $confirmForget,
                                titleVisibility: .visible) {
                Button("지우기", role: .destructive) { model.forgetMac() }
            }
        }
    }

    private func clearDraft() { changes = [:]; draftRevision = nil }

    private func binding(_ item: RemoteSetting) -> Binding<RemoteSettingValue> {
        Binding(get: { changes[item.key] ?? item.value }, set: { next in
            guard item.writable else { return }
            if draftRevision == nil { draftRevision = model.settings?.revision }
            if next == item.value { changes[item.key] = nil } else { changes[item.key] = next }
            if changes.isEmpty { draftRevision = nil }
        })
    }
}

private struct PendingSettings: Identifiable {
    let id = UUID()
    let revision: Int
    let changes: [String: RemoteSettingValue]
    let mac: PairedMac?
}

private struct RemoteSettingRow: View {
    let item: RemoteSetting
    @Binding var value: RemoteSettingValue

    var body: some View {
        if !item.writable {
            LabeledContent(Self.label(item.key), value: value.text)
        } else {
            switch item.type {
            case .bool:
                Toggle(Self.label(item.key), isOn: Binding(get: {
                    if case .bool(let bool) = value { return bool }; return false
                }, set: { value = .bool($0) }))
            case .int:
                if let range = item.range {
                    Stepper(value: integer, in: range) {
                        LabeledContent(Self.label(item.key)) {
                            TextField("숫자", value: integer, format: .number)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 110)
                        }
                    }
                } else {
                    LabeledContent(Self.label(item.key)) {
                        TextField("숫자", value: integer, format: .number).keyboardType(.numberPad)
                    }
                }
            case .string:
                TextField(Self.label(item.key), text: string)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            case .enumeration:
                Picker(Self.label(item.key), selection: string) {
                    ForEach(item.options, id: \.self) { Text($0 == "default" ? "Ghostty 기본" : $0).tag($0) }
                }
            }
        }
    }

    private var integer: Binding<Int> {
        Binding(get: { if case .int(let number) = value { return number }; return 0 }, set: { number in
            value = .int(item.range.map { min(max(number, $0.lowerBound), $0.upperBound) } ?? number)
        })
    }

    private var string: Binding<String> {
        Binding(get: { if case .string(let text) = value { return text }; return "" }, set: { value = .string($0) })
    }

    static func label(_ key: String) -> String {
        ["scrollbackLines": "스크롤백 최대 줄 수", "scrollbackMegabytes": "스크롤백 용량 (MB)", "showPaneHeader": "패널 상단 정보",
         "fontSize": "글자 크기", "fontFamily": "영문 글꼴 (빈칸 = 기본)", "hangulFontFamily": "한글 글꼴 (빈칸 = 사용 안 함)",
         "autoCompact": "자동 컴팩트", "autoCompactThreshold": "컴팩트 기준 (%)", "autoCompactExclude": "컴팩트 제외 (쉼표 구분)",
         "accountsSignedIn": "로그인한 계정", "cloudRegistered": "클라우드 등록", "ownerBotRegistered": "오너 봇 등록",
         "peersCount": "피어 수", "hostsCount": "호스트 수", "presetsCount": "프리셋 수",
         "assistant.login": "로그인", "assistant.signup": "가입", "assistant.purchase": "구매·결제", "assistant.send": "메일·DM 보내기",
         "assistant.post": "SNS 게시", "assistant.organize": "메일·알림 정리", "assistant.call": "전화", "assistant.delete": "삭제"][key] ?? key
    }
}

/// Like pane commands, signing with the bio key triggers Face ID only after reviewing this frozen batch.
private struct SettingsConfirmSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let pending: PendingSettings
    let onDone: () -> Void
    @State private var running = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            List {
                Section(pending.mac?.name ?? "맥") {
                    ForEach(pending.changes.keys.sorted(), id: \.self) { key in
                        LabeledContent(RemoteSettingRow.label(key), value: pending.changes[key]?.text ?? "")
                    }
                }
                if let problem { Text(problem).foregroundStyle(.red) }
                Button {
                    Task {
                        running = true
                        let refusal = await model.saveSettings(revision: pending.revision, changes: pending.changes, target: pending.mac)
                        running = false
                        if refusal == nil || refusal == RemoteSettings.conflictMessage {
                            onDone()
                            dismiss()
                        } else { problem = refusal }
                    }
                } label: {
                    HStack {
                        if running { ProgressView() } else { Image(systemName: "faceid") }
                        Text("Face ID로 적용")
                    }
                }
                .disabled(running)
            }
            .navigationTitle("맥 설정 변경 확인")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() }.disabled(running) } }
        }
        .interactiveDismissDisabled(running)
        .presentationDetents([.medium, .large])
    }
}
