import AppKit
import CoreImage
import SwiftUI

/// Settings → 모바일: connect a phone with a QR code (plus the 6-digit check), list devices, revoke them.
struct FloatMobileSettingsView: View {
    @State private var snapshot: [String: Any] = [:]
    @State private var invite: FloatMobileServer.InviteInfo?
    @State private var qr: NSImage?
    @State private var portText = ""
    @State private var message: String?
    @State private var confirmRevokeAll = false
    @State private var avatars: [FloatAvatarGeneration] = []

    private var server: FloatMobileServer { .shared }

    var body: some View {
        let devices = snapshot["devices"] as? [[String: Any]] ?? []
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("폰으로 이 Mac의 패널을 보고 대화할 수 있어. 3단계면 끝나.")
                    Text("1. 폰에 Floaterm Remote 앱 설치")
                    Text("2. 폰에서 「맥 연결하기」를 누르고 아래 「폰 연결」의 QR 찍기")
                    Text("3. 폰 화면 숫자 6자리를 Floaterm 텔레그램 봇 질문에 답장으로 보내거나, 두 화면 숫자가 같으면 이 Mac에서 「같아」")
                    Text("숫자는 컨트롤러 세션에 보내지 마. 컨트롤러는 연결을 승인할 수 없어.")
                        .font(.caption)
                    Text("Mac과 폰 둘 다 Tailscale이 켜져 있어야 해. 폰은 앱을 열 때마다 Face ID를 써.")
                        .font(.caption)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                LabeledContent("받기", value: snapshot["listening"] as? Bool == true ? "켜짐 (tailnet 주소에서만)" : "꺼짐")
                HStack {
                    TextField("포트", text: $portText)
                        .frame(maxWidth: 120)
                    Button("포트 저장") { savePort() }
                        .disabled(UInt16(portText) == nil || UInt16(portText) == UInt16(snapshot["port"] as? Int ?? 0))
                }
            }

            Section("연결된 기기 (최대 \(FloatMobileProtocol.maxDevices)대)") {
                if devices.isEmpty {
                    Text("아직 없어").foregroundStyle(.secondary)
                }
                ForEach(devices.indices, id: \.self) { index in
                    let device = devices[index]
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device["name"] as? String ?? "").bold()
                            Text("\(device["id8"] as? String ?? "")"
                                 + (device["connected"] as? Bool == true ? " · 연결됨" : "")
                                 + ((device["lastSeen"] as? Date).map { " · 마지막 " + Self.relative($0) } ?? ""))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Text(device["expired"] as? Bool == true ? "만료됨 — 다시 연결해" : "\(device["daysLeft"] as? Int ?? 0)일 남음")
                                .font(.caption)
                                .foregroundStyle(device["expired"] as? Bool == true ? .orange : .secondary)
                        }
                        Spacer()
                        Button("끊기", role: .destructive) { revoke(device["id"] as? String ?? "", name: device["name"] as? String ?? "") }
                    }
                }
                if !devices.isEmpty {
                    Button("모든 기기 끊기", role: .destructive) { confirmRevokeAll = true }
                }
            }

            Section("폰 연결") {
                if let invite, invite.expiresAt > Date() {
                    HStack(alignment: .top, spacing: 16) {
                        if let qr {
                            Image(nsImage: qr)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 200, height: 200)
                                .accessibilityLabel("폰 연결 QR 코드")
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("폰 앱에서 「Mac 연결」로 이 QR을 찍어.")
                            Text("코드 \(invite.code)")
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                            Text("\(Self.time(invite.expiresAt))까지, 한 번만 쓸 수 있어")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("취소") { cancelInvite() }
                        }
                    }
                } else {
                    Button("폰 연결") { makeInvite() }
                        .disabled(devices.filter { $0["expired"] as? Bool != true }.count >= FloatMobileProtocol.maxDevices)
                }
            }

            if let pending = snapshot["pending"] as? [String: Any] {
                Section("폰 화면 숫자와 같으면 「같아」") {
                    Text("폰 「\(pending["name"] as? String ?? "")」 화면의 숫자가 아래와 같은지 봐. 텔레그램 봇 질문에 그 숫자를 답장으로 보내도 돼.")
                    LabeledContent("요청한 기기 (Tailscale)", value: pending["source"] as? String ?? "?")
                        .font(.callout.monospaced())
                    Text("내 폰이 아니면 「아니야」. 「같아」는 Touch ID나 Mac 암호를 물어.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(pending["sas"] as? String ?? "")
                        .font(.system(size: 32, weight: .semibold, design: .monospaced))
                    if pending["ownerSaysSame"] as? Bool == true {
                        Text("확인했어. 폰이 마무리하면 저장돼.").foregroundStyle(.secondary)
                    } else {
                        // No keyboard shortcut: a synthetic Return must not approve. 「같아」 also needs owner presence.
                        HStack {
                            Button("같아") { answer(pending, same: true) }
                            Button("아니야", role: .destructive) { answer(pending, same: false) }
                        }
                    }
                }
            }

            Section("컨트롤러 아바타") {
                if let latest = avatars.last {
                    HStack(alignment: .top, spacing: 12) {
                        FloatAvatarView(drawing: latest.drawing)
                            .frame(width: 72, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(latest.gen)세대 · \(latest.modelID)").bold()
                            if !latest.note.isEmpty { Text(latest.note).font(.caption).foregroundStyle(.secondary) }
                            Text("모두 \(avatars.count)세대. 폰 채팅에서 컨트롤러 말풍선 옆에 보여.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("아직 없어. 컨트롤러가 avatar_save 로 직접 그려 (모델이 바뀌면 새 세대를 그려).")
                        .foregroundStyle(.secondary)
                }
            }

            if let message {
                Section { Text(message).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: FloatMobileServer.didChange)) { _ in refresh() }
        .confirmationDialog("모든 기기를 끊을까?", isPresented: $confirmRevokeAll) {
            Button("모두 끊기", role: .destructive) {
                let count = server.revokeAll()
                message = "기기 \(count)대를 끊었어"
                refresh()
            }
        } message: {
            Text("열린 연결도 바로 닫혀. 다시 쓰려면 QR로 다시 연결해야 해.")
        }
    }

    private func refresh() {
        snapshot = server.snapshot()
        avatars = FloatTerm.isUnitTestHost ? [] : FloatAvatarStore().list()
        if portText.isEmpty { portText = String(snapshot["port"] as? Int ?? Int(FloatMobileProtocol.defaultPort)) }
        if snapshot["inviteOpen"] as? Bool != true, snapshot["pending"] == nil {
            invite = nil
            qr = nil
        }
    }

    private func makeInvite() {
        switch server.makeInvite() {
        case .success(let info):
            invite = info
            qr = Self.qrImage(info.url)
            message = nil
        case .failure(let failure):
            message = failure.text
        }
        refresh()
    }

    private func cancelInvite() {
        server.cancelInvite()
        invite = nil
        qr = nil
        refresh()
    }

    private func answer(_ pending: [String: Any], same: Bool) {
        Self.ownerAnswer(server: server, pairing: pending["pairing"] as? String ?? "", same: same) { applied in
            if same {
                message = applied ? nil : "본인 확인이 안 돼서 승인하지 않았어"
            } else {
                message = "숫자가 달라서 버렸어. 중간에 누가 끼었을 수 있어. 다시 연결해"
                invite = nil
                qr = nil
            }
            refresh()
        }
    }

    static let presenceReason = "폰 연결을 승인하려면 본인 확인이 필요해"

    /// The settings tab's answer. 「아니야」 rejects at once; 「같아」 approves only after `presence` approves
    /// (failure or cancel approves nothing). `done(applied)`: the server took the answer.
    static func ownerAnswer(server: FloatMobileServer, pairing: String, same: Bool,
                            presence: FloatOwnerPresence = FloatOwnerPresenceGate.shared, done: @escaping (Bool) -> Void) {
        guard same else { return done(server.ownerAnswer(pairing: pairing, same: false)) }
        FloatOwnerPresenceGate.confirm(true, reason: presenceReason, presence: presence) { ok in
            done(ok && server.ownerAnswer(pairing: pairing, same: true))
        }
    }

    private func revoke(_ id: String, name: String) {
        message = server.revoke(id) ? "「\(name)」을 끊었어" : "이미 없어"
        refresh()
    }

    private func savePort() {
        guard let port = UInt16(portText) else { return }
        switch server.setPort(port) {
        case .success: message = "포트 \(port) 로 바꿨어. 연결된 폰은 다시 연결해야 해"
        case .failure(let failure): message = failure.text
        }
        refresh()
    }

    static func qrImage(_ text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }

    static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    static func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
