import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// The 컨트롤러 room, pushed from the 「대화」 tab's room list, which owns the navigation stack.
/// Top switch 「대화하기 | 화면으로 보기」.
struct ChatTab: View {
    @EnvironmentObject private var model: AppModel
    /// Kept here so switching to 「화면으로 보기」 and back does not lose what was typed.
    @State private var draft = ""
    @State private var replyTo: RemoteChatMessage?
    /// Who 대화하기 shows: the controller chat or the sessions talking to each other.
    @State private var talkTarget: TalkTarget = .controller
    /// Unsent text per other host's conversation.
    @State private var hostDrafts: [String: String] = [:]
    /// Search in another host's conversation: the field shows only after the top-right button.
    @State private var hostSearch = ChatSearchState()

    enum TalkTarget: Hashable { case controller, sessions }

    var body: some View {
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
            case .talk:
                // The computers from GET /v1/hosts, this Mac first.
                HostChipBar(chips: model.hostChips) { chip in
                    model.selectChatHost(chip)
                    talkTarget = .controller
                    model.chatMode = .talk
                    hostSearch.close()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.bottom, 12)
                // 「컨트롤러 | 세션끼리」; hidden when the Mac has no hub (an older Mac answers 404).
                if model.selectedChatHost == nil, model.showsHubSegment {
                    Picker("대화 상대", selection: $talkTarget) {
                        Text("컨트롤러").tag(TalkTarget.controller)
                        Text("세션끼리").tag(TalkTarget.sessions)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.bottom, 12)
                }
                if let host = model.selectedChatHost {
                    HostConversationView(host: host, draft: Binding(
                        get: { hostDrafts[host, default: ""] },
                        set: { hostDrafts[host] = $0 }
                    ), search: $hostSearch)
                    .id(host)
                } else if talkTarget == .sessions, model.showsHubSegment {
                    HubView()
                } else {
                    ConversationView(draft: $draft, replyTo: $replyTo)
                }
            case .screens: ScreensView()
            }
        }
        .toolbar {
            if model.chatMode == .talk, model.selectedChatHost != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        withAnimation { hostSearch.buttonTapped() }
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel(hostSearch.isPresented ? "검색 닫기" : "대화 검색")
                }
            }
        }
        .navigationTitle(model.mac?.name ?? "Floaterm")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: model.mac) { _, _ in hostDrafts = [:] }
        .onChange(of: model.notificationRoute) { _, route in
            if let route, route.destination != .screens {
                talkTarget = .controller
                hostSearch.close()
            }
        }
        .task(id: model.link == .connected) {
            guard model.link == .connected else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                await model.loadHosts()
            }
        }
    }
}

/// The computers in the top bar. Offline and unavailable conversations are disabled.
struct HostChipBar: View {
    let chips: [HostChip]
    let select: (HostChip) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            buttons
                .fixedSize(horizontal: true, vertical: false)
            ScrollView(.horizontal) { buttons }
                .scrollIndicators(.hidden)
        }
    }

    private var buttons: some View {
        HStack(spacing: 6) {
            ForEach(chips) { chip in
                Button { select(chip) } label: {
                    Label(chip.name, systemImage: chip.systemImage)
                        .labelStyle(.titleAndIcon)
                        .font(.caption.weight(chip.selected ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 110)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .foregroundStyle(chip.online && chip.selected ? Color.white : chip.enabled ? Color.primary : Color.gray)
                        .background(Capsule().fill(chip.online && chip.selected ? Color.accentColor : Color.clear))
                        .overlay(Capsule().strokeBorder(chip.selected && chip.online ? Color.clear :
                            Color.secondary.opacity(chip.enabled ? 0.6 : 0.3)))
                }
                .buttonStyle(.plain)
                .disabled(!chip.enabled)
                .accessibilityAddTraits(chip.selected ? .isSelected : [])
            }
        }
    }
}

/// Another host's conversation, reached through the paired Mac's relay (GET/POST /v1/hosts/{name}/…).
private struct HostConversationView: View {
    @EnvironmentObject private var model: AppModel
    let host: String
    @Binding var draft: String
    @Binding var search: ChatSearchState

    private var messages: [RemoteChatMessage] {
        let rows = model.hostChatMessages[host, default: []]
        return search.query.isEmpty ? rows : rows.filter { $0.text.localizedCaseInsensitiveContains(search.query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if search.isPresented { ChatSearchBar(search: $search) }
            if let problem = model.hostChatProblems[host] {
                Text(problem).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
            }
            if case .unreachable = model.link {
                Button("다시 연결") { model.connect() }.buttonStyle(.bordered).controlSize(.small)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(messages) { message in
                            Text(verbatim: message.text)
                                .textSelection(.enabled)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(message.isIncoming ? Color.secondary.opacity(0.14) : Color.accentColor.opacity(0.35),
                                            in: RoundedRectangle(cornerRadius: 16))
                                .frame(maxWidth: .infinity, alignment: message.isIncoming ? .leading : .trailing)
                                .id(message.id)
                        }
                        if let item = model.hostChatPending[host] {
                            QueuedRow(text: item.text, note: item.state.label, failed: item.state == .failed,
                                      canRetry: model.link == .connected,
                                      retry: { Task { await model.retryHostChat(host) } },
                                      delete: { model.discardHostChat(host) })
                        }
                        Color.clear.frame(height: 1).id("host-chat-bottom")
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: messages.last?.id, initial: true) { _, _ in
                    guard search.query.isEmpty else { return }
                    if !scrollHostNotification(proxy) { proxy.scrollTo("host-chat-bottom", anchor: .bottom) }
                }
                .onChange(of: model.notificationRoute) { _, _ in
                    _ = scrollHostNotification(proxy)
                }
                .onChange(of: model.hostChatPending[host]?.clientID) { _, _ in
                    proxy.scrollTo("host-chat-bottom", anchor: .bottom)
                }
            }
            HStack {
                TextField("메시지", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                Button {
                    let text = draft
                    Task {
                        await model.sendHostChat(text, to: host) { if draft == text { draft = "" } }
                    }
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .accessibilityLabel("보내기")
                .disabled(model.link != .connected || model.hostChatPending[host] != nil ||
                          draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding()
            .keepsKeyboard()
        }
        .task(id: model.link == .connected) {
            guard model.link == .connected else { return }
            while !Task.isCancelled {
                await model.loadHostChat(host)
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
            }
        }
    }

    private func scrollHostNotification(_ proxy: ScrollViewProxy) -> Bool {
        guard let route = model.notificationRoute, route.host == host,
              messages.contains(where: { $0.id == route.id }) else { return false }
        proxy.scrollTo(route.id, anchor: .center)
        model.notificationRoute = nil
        return true
    }
}

/// The search field of a host conversation, shown after the top-right button.
struct ChatSearchBar: View {
    @Binding var search: ChatSearchState
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("대화 검색", text: $search.query)
                    .focused($focused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                if !search.query.isEmpty {
                    Button {
                        search.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("검색어 지우기")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemFill)))
            Button("취소") { withAnimation { search.close() } }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
        .onAppear { focused = true }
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
    @Binding var draft: String
    @Binding var replyTo: RemoteChatMessage?
    @StateObject private var dictation = Dictation()
    @State private var query = ""
    @State private var results: [RemoteChatMessage] = []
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
                        // In the order the owner sent them; each row is either sending or failed (재시도 / 삭제).
                        let waiting = Set(model.queue.stale(now: Date()).map(\.clientID))
                        ForEach(model.queue.items) { item in
                            if waiting.contains(item.clientID) {
                                QueuedRow(text: Self.queuedText(item), note: item.failed ? "못 보냈어" : "하루 넘게 못 보냈어",
                                          failed: true, canRetry: model.sendBlock == nil, canDelete: model.canDrop(item.clientID),
                                          retry: { model.resend(item.clientID) }, delete: { model.drop(item.clientID) })
                                    .id(item.clientID)
                                    .listRowSeparator(.hidden)
                                    .swipeActions {
                                        Button("재시도") { model.resend(item.clientID) }.tint(.blue).disabled(model.sendBlock != nil)
                                        Button("삭제", role: .destructive) { model.drop(item.clientID) }.disabled(!model.canDrop(item.clientID))
                                    }
                            } else {
                                QueuedRow(text: Self.queuedText(item), note: "보내는 중").id(item.clientID).listRowSeparator(.hidden)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .listTopGap()
                .tabBarClearance()
                .scrollDismissesKeyboard(.interactively)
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
                .onChange(of: model.queue.items.count) { old, new in
                    // A message just sent shows at the bottom even with the keyboard up.
                    if new > old, let last = model.queue.items.last { withAnimation { proxy.scrollTo(last.clientID, anchor: .bottom) } }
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
            // Timed-out messages never go out on their own (each send asks for Face ID): one tap resends them all.
            let resendable = model.queue.resendable(now: Date()).count
            if resendable > 0 {
                Button {
                    Task { await model.resendTimedOut() }
                } label: {
                    Label("못 보낸 글 \(resendable)개 — 다시 보내기", systemImage: "arrow.clockwise")
                        .font(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(model.sendBlock != nil)
                .padding(.horizontal)
                .padding(.vertical, 4)
            }
            Composer(draft: $draft, replyTo: $replyTo, dictation: dictation) {
                if model.send(draft, replyTo: replyTo?.id) {
                    draft = ""
                    replyTo = nil
                }
            }
        }
        // Wakes when the oldest pending message would time out, so "보내는 중" turns into "못 보냈어" on time.
        .task(id: model.queue.nextTimeout()) {
            guard let deadline = model.queue.nextTimeout() else { return }
            let wait = max(0, deadline.timeIntervalSinceNow)
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            model.checkSendTimeouts()
        }
        .task {
            while !Task.isCancelled {
                model.queue.expireFiles(now: Date())
                model.saveQueue()
                // Backstop for the deadline task above, in case it did not restart after an early wake.
                model.checkSendTimeouts()
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
        .onChange(of: dictation.text) { _, text in if !text.isEmpty { draft = text } }
    }
    static func queuedText(_ item: ChatQueue.Item) -> String {
        item.attachment.map { $0.name + " · " + $0.sizeLabel + "\n" + item.text } ?? item.text
    }

    private func scrollNotification(_ proxy: ScrollViewProxy) -> Bool {
        guard let route = model.notificationRoute, route.destination != .screens else { return false }
        let present: Bool
        switch route.destination {
        case .chat: present = model.messages.contains { $0.id == route.id }
        case .ask: present = model.asks.contains { $0.id == route.id }
        case .decision: present = model.decisions.contains { $0.id == route.id }
        case .screens, .alerts: present = false
        }
        guard present else { return false }
        proxy.scrollTo(route.id, anchor: .top)
        model.notificationRoute = nil
        return true
    }

}

/// One bubble. Controller messages carry the avatar on the left; messages from an app connected to the Mac sit on
/// the left too, with a puzzle badge and the app's name, so they never pass for the controller's.
struct MessageRow: View {
    let message: RemoteChatMessage
    let avatar: RemoteAvatar?

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if message.isApp {
                // The caption next to it already reads 「연결된 앱」.
                Image(systemName: "puzzlepiece.extension")
                    .frame(width: 32, height: 32)
                    .background(Color(.tertiarySystemBackground), in: Circle())
                    .accessibilityHidden(true)
            } else if message.isController {
                AvatarBadge(avatar: avatar).frame(width: 32, height: 32)
            } else {
                Spacer(minLength: 48)
            }
            VStack(alignment: message.isIncoming ? .leading : .trailing, spacing: 2) {
                if message.isApp {
                    Text("연결된 앱" + (message.appName.map { " · " + $0 } ?? ""))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if let attachment = message.attachment {
                    Label(attachment.name + " · " + attachment.sizeLabel, systemImage: attachment.icon)
                        .font(.subheadline).padding(10).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                Text(message.text)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(message.isIncoming ? Color(.secondarySystemBackground) : Color.accentColor.opacity(0.85),
                                in: RoundedRectangle(cornerRadius: 16))
                    .foregroundStyle(message.isIncoming ? Color.primary : Color.white)
                    .textSelection(.enabled)
                if !message.isIncoming {
                    Text(message.state == "read" ? "읽음" : "전달됨").font(.caption2).foregroundStyle(.secondary)
                }
            }
            if message.isIncoming { Spacer(minLength: 48) }
        }
    }
}

/// An owner message still on this phone: sending, or failed with 재시도 / 삭제 (삭제 is local only).
struct QueuedRow: View {
    let text: String
    let note: String
    var failed = false
    var canRetry = true
    /// False while this message's send request is still running.
    var canDelete = true
    var retry: () -> Void = {}
    var delete: () -> Void = {}

    var body: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 4) {
                Text(text).padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.35), in: RoundedRectangle(cornerRadius: 16))
                if failed {
                    HStack(spacing: 12) {
                        Label(note, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                        Button("재시도", action: retry).disabled(!canRetry).accessibilityHint("못 보낸 메시지")
                        Button("삭제", role: .destructive, action: delete).disabled(!canDelete).accessibilityHint("못 보낸 메시지")
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                } else {
                    Label(note, systemImage: "clock").font(.caption2).foregroundStyle(.secondary)
                }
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

/// Above the composer when the Mac cannot take a message: what is wrong and the one button that fixes it.
struct SendBlockHint: View {
    @EnvironmentObject private var model: AppModel
    let block: AppModel.SendBlock
    @Binding var pairing: Bool

    var body: some View {
        HStack(spacing: 8) {
            if block == .connecting {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Text(block.hint).font(.footnote).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            switch block {
            case .unpaired:
                Button("맥 연결하기") { pairing = true }.buttonStyle(.borderedProminent).controlSize(.small)
            case .needsRepair:
                Button("설정 열기") { model.selectedTab = 2 }.buttonStyle(.borderedProminent).controlSize(.small)
            case .unreachable:
                Button("다시 연결") { model.connect() }.buttonStyle(.bordered).controlSize(.small)
            case .connecting:
                EmptyView()
            }
        }
        .padding(.vertical, 4)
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
    @State private var pairing = false

    private var blocked: AppModel.SendBlock? { model.sendBlock }

    var body: some View {
        VStack(spacing: 4) {
            if let blocked { SendBlockHint(block: blocked, pairing: $pairing) }
            if let problem = model.chatProblem, blocked == nil {
                HStack {
                    Text(problem).font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button { model.chatProblem = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .foregroundStyle(.secondary).accessibilityLabel("닫기")
                }
            }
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
                .disabled(blocked != nil || (pending == nil && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                .accessibilityLabel("보내기")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .keepsKeyboard()
        .sheet(isPresented: $pairing) { PairingView() }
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
