import SwiftUI

/// Settings → 다른 플로텀: pair with another Floaterm (code + 6-digit check), see pairings, remove them.
/// The controller can invite, join and remove with the peer_* tools too, but the code and the numbers show here
/// only, and only this screen saves a pairing (FloatPeerService.ownerConfirm).
struct FloatPeerSettingsView: View {
    @State private var snapshot: [String: Any] = [:]
    /// The invite code and the 6-digit numbers: shown here only, never in a tool response, event or log.
    @State private var ownerScreen = FloatPeerService.OwnerScreen(invite: nil, pending: [])
    @State private var inviteAlias = ""
    @State private var joinHost = ""
    @State private var joinPort = ""
    @State private var joinCode = ""
    @State private var joinAlias = ""
    @State private var typedSAS: [String: String] = [:]
    @State private var ownerReview = false
    @State private var message: String?
    @State private var busy = false
    @State private var sendAlias = ""
    @State private var sendPreset = FloatPeerPresets.all.first?.id ?? ""
    @State private var sendExtra = ""

    private var service: FloatPeerService { .shared }

    var body: some View {
        let peers = snapshot["peers"] as? [[String: Any]] ?? []
        Form {
            Section {
                Text("Tailscale 로 이어진 다른 플로텀과 협업 요청·답만 주고받아. 키·비번·전화·경로 같은 건 보내는 쪽과 받는 쪽에서 두 번씩 검사해서 막아. 받은 요청은 할 일로만 생기고, 패널에 입력되거나 실행되지 않아.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                LabeledContent("내 피어 id", value: snapshot["me"] as? String ?? "-")
                LabeledContent("포트", value: String(snapshot["port"] as? Int ?? Int(FloatPeerProtocol.defaultPort)))
                LabeledContent("프로토콜", value: "v\(FloatPeerProtocol.version)")
                LabeledContent("받기", value: snapshot["listening"] as? Bool == true ? "켜짐 (tailnet 주소에서만)" : "꺼짐")
                if let warning = snapshot["warning"] as? String {
                    Text(warning).foregroundStyle(.orange)
                }
            }

            Section("페어링한 플로텀") {
                if peers.isEmpty {
                    Text("아직 없어").foregroundStyle(.secondary)
                }
                ForEach(peers.indices, id: \.self) { index in
                    let peer = peers[index]
                    let alias = peer["alias"] as? String ?? ""
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(alias).bold()
                            Text("\(peer["peer"] as? String ?? "") · \(peer["host"] as? String ?? ""):\(peer["port"] as? Int ?? 0)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Text(peer["expired"] as? Bool == true ? "만료됨 — 다시 초대하면 연장" : "\(peer["daysLeft"] as? Int ?? 0)일 남음"
                                 + (peer["ownerReview"] as? Bool == true ? " · 오너 확인" : "")
                                 + ((peer["queued"] as? Int ?? 0) > 0 ? " · 보낼 것 \(peer["queued"] as? Int ?? 0)개" : ""))
                                .font(.caption)
                                .foregroundStyle(peer["expired"] as? Bool == true ? .orange : .secondary)
                        }
                        Spacer()
                        Button("끊기", role: .destructive) { remove(alias) }
                            .disabled(busy)
                    }
                }
            }

            if !peers.isEmpty {
                Section("요청 보내기 (프리셋)") {
                    Picker("받는 플로텀", selection: $sendAlias) {
                        ForEach(peers.indices, id: \.self) { index in
                            let alias = peers[index]["alias"] as? String ?? ""
                            Text(alias).tag(alias)
                        }
                    }
                    Picker("문안", selection: $sendPreset) {
                        ForEach(FloatPeerPresets.all, id: \.id) { Text($0.title).tag($0.id) }
                    }
                    if let preset = FloatPeerPresets.preset(id: sendPreset) {
                        Text(preset.body).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    TextField("덧붙일 말 (선택, 평문만)", text: $sendExtra, axis: .vertical)
                        .lineLimit(1...5)
                    Button("보내기") { send() }
                        .disabled(sendAlias.isEmpty || busy)
                }
            }

            Section("패널 프리셋") {
                Text("메신저 일을 이쪽 Claude Code가 맡는 패널 프리셋: " + FloatPeerPresets.panes.map(\.name).joined(separator: ", "))
                    .font(.callout).foregroundStyle(.secondary)
                Button("프리셋 목록에 넣기") {
                    let added = FloatPeerPresets.addPanePresets(to: .shared)
                    message = added == 0 ? "이미 다 있어" : "패널 프리셋 \(added)개를 넣었어 (프리셋 탭에서 폴더를 바꿔 써)"
                }
            }

            Section("초대하기") {
                HStack {
                    TextField("상대 별칭 (영문)", text: $inviteAlias)
                    Button("코드 만들기") { invite() }
                        .disabled(inviteAlias.isEmpty || busy)
                }
                if let invite = ownerScreen.invite {
                    Text("\(invite.alias) — 주소 \(invite.host)  포트 \(invite.port)\n코드 \(invite.code)  (10분, 한 번만)")
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("참가하기") {
                TextField("상대 주소 (100.x.y.z 또는 이름.ts.net)", text: $joinHost)
                TextField("포트 (비우면 \(FloatPeerProtocol.defaultPort))", text: $joinPort)
                TextField("8자 코드", text: $joinCode)
                TextField("상대 별칭 (영문)", text: $joinAlias)
                Button("참가") { join() }
                    .disabled(joinHost.isEmpty || joinCode.isEmpty || joinAlias.isEmpty || busy)
            }

            let pending = ownerScreen.pending
            if !pending.isEmpty {
                Section("두 번째 확인 (6자리 숫자)") {
                    Toggle("이 상대의 요청은 오너 할 일로 받기", isOn: $ownerReview)
                    ForEach(pending.indices, id: \.self) { index in
                        let alias = pending[index].alias
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(alias) — 내 숫자: \(pending[index].sas)")
                                .font(.body.monospaced())
                            // Remote-side values: sanitized, labeled and on their own line so they never read as the number.
                            Text(verbatim: "상대 주소 \(pending[index].host) · 상대 ID \(pending[index].shortID)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            HStack {
                                TextField("상대 화면의 숫자", text: Binding(
                                    get: { typedSAS[alias] ?? "" },
                                    set: { typedSAS[alias] = $0 }))
                                Button("같아, 저장") { confirm(alias) }
                                    .disabled((typedSAS[alias] ?? "").count < 6)
                            }
                        }
                    }
                }
            }

            if let message {
                Section { Text(message).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: FloatPeerService.didChange)) { _ in refresh() }
    }

    private func refresh() {
        snapshot = service.peersList()
        ownerScreen = service.ownerScreen()
        let aliases = (snapshot["peers"] as? [[String: Any]] ?? []).compactMap { $0["alias"] as? String }
        if !aliases.contains(sendAlias) { sendAlias = aliases.first ?? "" }
    }

    private func send() {
        guard let preset = FloatPeerPresets.preset(id: sendPreset) else { return }
        busy = true
        service.compose(alias: sendAlias, type: .request, title: preset.title, body: FloatPeerPresets.body(preset, extra: sendExtra),
                        ref: nil, state: nil, reason: nil) { result in
            busy = false
            switch result {
            case .success: message = "\(sendAlias) 에 「\(preset.title)」 요청을 넣었어 (상대가 꺼져 있으면 72시간 다시 보내)"; sendExtra = ""
            case .failure(let failure): message = failure.text
            }
            refresh()
        }
    }

    private func invite() {
        switch service.makeInvite(alias: inviteAlias) {
        case .success:
            message = nil
        case .failure(let failure):
            message = failure.text
        }
        refresh()
    }

    private func join() {
        busy = true
        let port = UInt16(joinPort.trimmingCharacters(in: .whitespaces))
        service.join(host: joinHost.trimmingCharacters(in: .whitespaces), port: port, code: joinCode, alias: joinAlias) { result in
            busy = false
            switch result {
            case .success: message = "아래 「두 번째 확인」의 내 숫자와 상대 화면 숫자를 비교하고, 상대 숫자를 넣어"
            case .failure(let failure): message = failure.text
            }
            joinCode = ""
            refresh()
        }
    }

    private func confirm(_ alias: String) {
        switch service.ownerConfirm(alias: alias, sas: typedSAS[alias] ?? "", ownerReview: ownerReview) {
        case .success: message = "\(alias) 페어링 저장됨 (90일)"
        case .failure(let failure): message = failure.text
        }
        typedSAS[alias] = nil
        refresh()
    }

    private func remove(_ alias: String) {
        busy = true
        service.remove(alias: alias, resetIdentity: false) { result in
            busy = false
            switch result {
            case .success: message = "\(alias) 페어링을 끊었어"
            case .failure(let failure): message = failure.text
            }
            refresh()
        }
    }
}
