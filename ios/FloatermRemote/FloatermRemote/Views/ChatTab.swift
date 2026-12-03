import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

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
                .padding(.top, 8)
                // A fixed gap under the switch, the same for both lists, so a scrolled card never touches it.
                .padding(.bottom, 12)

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

/// 대화하기: chat with the controller — request and decision cards on top, messages with the controller's
/// avatar, a composer with dictation, search, and the offline queue.
struct ConversationView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var dictation = Dictation()
    @State private var draft = ""
    @State private var query = ""
    @State private var results: [RemoteChatMessage] = []
    @State private var replyTo: RemoteChatMessage?
    /// Cards sit close to the top: the switch's 12pt bottom padding is the gap above the first one.
    static let cardInsets = EdgeInsets(top: 0, leading: 16, bottom: 10, trailing: 16)

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                List {
                    if !query.isEmpty {
                        Section("검색 결과") {
                            if results.isEmpty { Text("없어").foregroundStyle(.secondary) }
                            ForEach(results) { MessageRow(message: $0, avatar: model.avatar) }
                        }
                    } else {
                        ForEach(model.asks) { AskCard(ask: $0).id($0.id).listRowSeparator(.hidden).listRowInsets(Self.cardInsets) }
                        ForEach(model.decisions) { DecisionCard(decision: $0).id($0.id).listRowSeparator(.hidden).listRowInsets(Self.cardInsets) }
                        if model.messages.isEmpty && model.queue.items.isEmpty && model.asks.isEmpty && model.decisions.isEmpty {
                            ContentUnavailableView("대화 기록이 없어", systemImage: "bubble.left",
                                                   description: Text("컨트롤러와 주고받은 말이 여기에 쌓여."))
                                .listRowSeparator(.hidden)
                        }
                        ForEach(model.messages) { message in
                            MessageRow(message: message, avatar: model.avatar)
                                .id(message.id)
                                .listRowSeparator(.hidden)
                                .swipeActions(edge: .leading) {
                                    Button("답장") { replyTo = message }.tint(.blue)
                                }
                        }
                        ForEach(model.queue.due(now: Date())) { item in
                            QueuedRow(text: item.attachment.map { $0.name + " · " + $0.sizeLabel + "\n" } .map { $0 + item.text } ?? item.text, note: "보내는 중").listRowSeparator(.hidden)
                        }
                        ForEach(model.queue.stale(now: Date())) { item in
                            QueuedRow(text: item.attachment.map { $0.name + " · " + $0.sizeLabel + "\n" } .map { $0 + item.text } ?? item.text, note: "하루 넘게 못 보냈어").listRowSeparator(.hidden)
                                .swipeActions {
                                    Button("다시 보내기") { model.resend(item.clientID) }.tint(.blue)
                                    Button("버리기", role: .destructive) { model.drop(item.clientID) }
                                }
                        }
                    }
                }
                .listStyle(.plain)
                .listTopGap()
                .tabBarClearance()
                .onAppear {
                    // Screenshots only (`-ScrollToTop YES` with fake data): stay at the top of the list.
                    if model.fakeData, UserDefaults.standard.bool(forKey: "ScrollToTop") { return }
                    if !scrollNotification(proxy), let last = model.messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
                .onChange(of: model.notificationRoute) { _, route in
                    if route != nil { _ = scrollNotification(proxy) }
                }
                .onChange(of: model.asks.map(\.id) + model.decisions.map(\.id)) { _, _ in
                    _ = scrollNotification(proxy)
                }
                .onChange(of: model.messages.count) { _, _ in
                    if !scrollNotification(proxy), let last = model.messages.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            .searchable(text: $query, prompt: "대화 검색")
            .task(id: query) {
                try? await Task.sleep(for: .milliseconds(300))
                results = await model.search(query)
            }
            Composer(draft: $draft, replyTo: $replyTo, dictation: dictation) {
                model.send(draft, replyTo: replyTo?.id)
                draft = ""
                replyTo = nil
            }
        }
        .task {
            while !Task.isCancelled {
                model.queue.expireFiles(now: Date())
                if !model.fakeData { model.queue.save() }
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
        .onChange(of: dictation.text) { _, text in if !text.isEmpty { draft = text } }
    }
    private func scrollNotification(_ proxy: ScrollViewProxy) -> Bool {
        guard let route = model.notificationRoute, route.destination != .screens else { return false }
        let present: Bool
        switch route.destination {
        case .chat: present = model.messages.contains { $0.id == route.id }
        case .ask: present = model.asks.contains { $0.id == route.id }
        case .decision: present = model.decisions.contains { $0.id == route.id }
        case .screens: present = false
        }
        guard present else { return false }
        proxy.scrollTo(route.id, anchor: .top)
        model.notificationRoute = nil
        return true
    }

}

/// One bubble. Controller messages carry the avatar on the left.
struct MessageRow: View {
    let message: RemoteChatMessage
    let avatar: RemoteAvatar?

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if message.isController {
                AvatarBadge(avatar: avatar).frame(width: 32, height: 32)
            } else {
                Spacer(minLength: 48)
            }
            VStack(alignment: message.isController ? .leading : .trailing, spacing: 2) {
                if let attachment = message.attachment {
                    Label(attachment.name + " · " + attachment.sizeLabel, systemImage: attachment.icon)
                        .font(.subheadline).padding(10).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                Text(message.text)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(message.isController ? Color(.secondarySystemBackground) : Color.accentColor.opacity(0.85),
                                in: RoundedRectangle(cornerRadius: 16))
                    .foregroundStyle(message.isController ? Color.primary : Color.white)
                    .textSelection(.enabled)
                if !message.isController {
                    Text(message.state == "read" ? "읽음" : "전달됨").font(.caption2).foregroundStyle(.secondary)
                }
            }
            if message.isController { Spacer(minLength: 48) }
        }
    }
}

struct QueuedRow: View {
    let text: String
    let note: String

    var body: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 2) {
                Text(text).padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.35), in: RoundedRectangle(cornerRadius: 16))
                Label(note, systemImage: "clock").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

/// The controller's current avatar, or a plain circle when it has not drawn one.
struct AvatarBadge: View {
    let avatar: RemoteAvatar?

    var body: some View {
        if let drawing = avatar?.drawing {
            FloatAvatarView(drawing: drawing).clipShape(Circle())
        } else {
            Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
        }
    }
}

/// A request that needs the owner's hand: a code, a CAPTCHA reading, an approval, a confirmation.
struct AskCard: View {
    @EnvironmentObject private var model: AppModel
    let ask: RemoteAsk
    @State private var code = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(ask.title, systemImage: icon).font(.headline)
            if !ask.sessionName.isEmpty { Text(ask.sessionName).font(.caption).foregroundStyle(.secondary) }
            if !ask.detail.isEmpty { Text(ask.detail).font(.subheadline) }
            if let image = ask.image.flatMap(UIImage.init(data:)) {
                Image(uiImage: image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 8))
            }
            if ask.takesCode {
                HStack {
                    TextField(ask.kind == "code" ? "인증 코드" : "답", text: $code)
                        .textContentType(ask.kind == "code" ? .oneTimeCode : nil)
                        .keyboardType(ask.kind == "code" ? .numberPad : .default)
                        .autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                    Button("보내기") {
                        model.answer(ask, code: code)
                        code = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            HStack {
                ForEach(Array(ask.choices.enumerated()), id: \.offset) { index, choice in
                    Button(choice) { model.answer(ask, choice: index) }
                        .buttonStyle(.bordered)
                }
                Spacer()
                Button("취소", role: .cancel) { model.answer(ask, cancel: true) }.font(.footnote)
            }
        }
        .padding()
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
        .onDisappear { code = "" }
    }

    private var icon: String {
        switch ask.kind {
        case "code": "key.fill"
        case "captcha": "eye"
        case "approve": "checkmark.shield"
        default: "hand.raised"
        }
    }
}

/// A decision with option buttons; the recommended one is marked.
struct DecisionCard: View {
    @EnvironmentObject private var model: AppModel
    let decision: RemoteDecision

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("결정해 줘", systemImage: "arrow.triangle.branch").font(.caption.bold()).foregroundStyle(.secondary)
            Text(decision.title).font(.headline)
            if !decision.from.isEmpty { Text(decision.from).font(.caption).foregroundStyle(.secondary) }
            ForEach(decision.options) { option in
                Button {
                    model.answer(decision, option: option.id)
                } label: {
                    HStack {
                        Text("\(option.id). \(option.label)")
                        Spacer()
                        if option.id == decision.recommend { Text("추천").font(.caption.bold()) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .tint(option.id == decision.recommend ? .accentColor : .indigo)
            }
        }
        .padding()
        .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }
}

/// Text field, mic (dictation) and send. The keyboard's own mic works too.
struct Composer: View {
    @Binding var draft: String
    @Binding var replyTo: RemoteChatMessage?
    @ObservedObject var dictation: Dictation
    let send: () -> Void
    @EnvironmentObject private var model: AppModel
    @State private var photo: PhotosPickerItem?
    @State private var showDocuments = false
    @State private var pending: Data?
    @State private var pendingName = ""
    @State private var pendingType = ""
    @State private var attachmentProblem: String?

    var body: some View {
        VStack(spacing: 4) {
            if let pending {
                HStack {
                    if pendingType.hasPrefix("image/"), let image = UIImage(data: pending) {
                        Image(uiImage: image).resizable().scaledToFit().frame(width: 60, height: 60)
                    }
                    Label(pendingName, systemImage: pendingType.hasPrefix("image/") ? "photo" : "doc").lineLimit(1)
                    Spacer()
                    Button("취소") { self.pending = nil }
                }
            }
            if let attachmentProblem { Text(attachmentProblem).font(.caption).foregroundStyle(.orange) }
            if let replyTo {
                HStack {
                    Text("답장: " + replyTo.text).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button { self.replyTo = nil } label: { Image(systemName: "xmark.circle.fill") }
                }
            }
            if !dictation.supportsOnDevice { Text(Dictation.unsupportedNote).font(.caption).foregroundStyle(.secondary) }
            if let problem = dictation.problem { Text(problem).font(.caption).foregroundStyle(.orange) }
            HStack(alignment: .bottom, spacing: 8) {
                PhotosPicker(selection: $photo, matching: .images, preferredItemEncoding: .current) {
                    Image(systemName: "photo.badge.plus")
                }.accessibilityLabel("사진 첨부")
                Button { showDocuments = true } label: { Image(systemName: "paperclip") }.accessibilityLabel("파일 첨부")
                Button { dictation.toggle() } label: {
                    Image(systemName: dictation.listening ? "stop.circle.fill" : "mic.fill").font(.title3)
                }
                .disabled(!dictation.supportsOnDevice)
                .accessibilityLabel(dictation.listening ? "받아쓰기 멈춤" : "받아쓰기")
                TextField("컨트롤러에게", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                Button {
                    dictation.stop()
                    if let pending {
                        if model.sendFile(name: pendingName, type: pendingType, data: pending, caption: draft) {
                            self.pending = nil; draft = ""; replyTo = nil
                        }
                    } else { send() }
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .disabled(pending == nil && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("보내기")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .fileImporter(isPresented: $showDocuments, allowedContentTypes: [.pdf, .plainText]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard RemoteAttachment.accepts(size: size) else { attachmentProblem = "파일은 50 MiB까지 보낼 수 있어"; return }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let bytes = try handle.read(upToCount: RemoteAttachment.maxSize + 1) ?? Data()
                select(bytes, name: url.lastPathComponent, type: url.pathExtension.lowercased() == "pdf" ? "application/pdf" : "text/plain")
            } catch { attachmentProblem = "파일을 열지 못했어" }
        }
        .onChange(of: photo) { _, item in
            Task {
                do {
                    guard let item, let bytes = try await item.loadTransferable(type: Data.self) else { return }
                    let supported = item.supportedContentTypes
                    let type = supported.first { ["image/jpeg", "image/png", "image/heic", "image/gif", "image/webp"].contains($0.preferredMIMEType ?? "") }
                    guard let type, let mime = type.preferredMIMEType else { attachmentProblem = "지원하지 않는 사진 형식이야"; return }
                    select(bytes, name: "photo." + (type.preferredFilenameExtension ?? "heic"), type: mime)
                } catch { attachmentProblem = "사진을 열지 못했어" }
            }
        }
    }

    private func select(_ bytes: Data, name: String, type: String) {
        guard RemoteAttachment.accepts(size: bytes.count) else { attachmentProblem = "파일은 50 MiB까지 보낼 수 있어"; return }
        pending = bytes; pendingName = name; pendingType = type; attachmentProblem = nil
    }
}
