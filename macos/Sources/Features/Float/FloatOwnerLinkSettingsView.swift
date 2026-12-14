import SwiftUI

/// The editable form of `~/.config/floaterm/owner-link` (Settings ▸ 오너 봇). Arguments are one per
/// line; each line becomes one argument, never split by a shell.
final class FloatOwnerLinkDraft: ObservableObject {
    @Published var mode: FloatOwnerLinkMode = .builtin { didSet { updateResolvedPaths() } }
    @Published var send = "" { didSet { updateResolvedPaths() } }
    @Published var sendArgs = "" { didSet { updateResolvedPaths() } }
    @Published var inbox = "" { didSet { updateResolvedPaths() } }
    @Published var ownerChatID = "" { didSet { updateResolvedPaths() } }
    @Published var jsonArgs = "" { didSet { updateResolvedPaths() } }
    @Published var buttonArgs = "" { didSet { updateResolvedPaths() } }
    @Published var removeKeyboardArgs = "" { didSet { updateResolvedPaths() } }
    @Published var fields = FloatOwnerLinkFields() { didSet { updateResolvedPaths() } }
    @Published var message: String?
    @Published var savedMode: FloatOwnerLinkMode = .builtin
    @Published var status = ""
    @Published private(set) var saving = false
    @Published private(set) var refusals: [FloatOwnerLinkConfig.ParseError] = []
    @Published private(set) var invalidMode: String?
    @Published private(set) var canSaveResolvedPaths = false

    private let url: URL
    private let guardian: FloatListGuard
    private var loaded = FloatOwnerLinkConfig.Inspection()
    private var loading = false

    init(url: URL = FloatOwnerLinkStore.url, guardian: FloatListGuard = .ownerLink) {
        self.url = url
        self.guardian = guardian
        load()
    }

    func load() {
        loading = true
        defer {
            loading = false
            updateResolvedPaths()
        }
        let file = FloatOwnerLinkStore.fileConfig(at: url)
        loaded = file?.inspection ?? .init()
        let config = loaded.config
        mode = config.mode
        savedMode = config.mode
        send = config.send
        sendArgs = loaded.invalidArrays["send_args"] ?? Self.lines(config.sendArgs)
        inbox = config.inbox
        ownerChatID = config.ownerChatID ?? ""
        jsonArgs = loaded.invalidArrays["json_args"] ?? Self.lines(config.jsonArgs)
        buttonArgs = loaded.invalidArrays["button_args"] ?? Self.lines(config.buttonArgs)
        removeKeyboardArgs = loaded.invalidArrays["remove_keyboard_args"] ?? Self.lines(config.removeKeyboardArgs)
        fields = config.fields
        refusals = loaded.refusals
        invalidMode = loaded.invalidMode
        status = Self.status(file: file, guardian: guardian)
    }

    var config: FloatOwnerLinkConfig {
        var config = FloatOwnerLinkConfig()
        config.mode = mode
        let spaces = CharacterSet(charactersIn: " ")
        config.send = send.trimmingCharacters(in: spaces)
        config.sendArgs = Self.args(sendArgs, asLoaded: loaded.config.sendArgs)
        config.inbox = inbox.trimmingCharacters(in: spaces)
        let chat = ownerChatID.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        config.ownerChatID = chat.isEmpty ? nil : chat
        config.jsonArgs = Self.args(jsonArgs, asLoaded: loaded.config.jsonArgs)
        config.buttonArgs = Self.args(buttonArgs, asLoaded: loaded.config.buttonArgs)
        config.removeKeyboardArgs = Self.args(removeKeyboardArgs, asLoaded: loaded.config.removeKeyboardArgs)
        config.fields = fields
        return config
    }

    func selectMode(_ mode: FloatOwnerLinkMode) {
        self.mode = mode
        invalidMode = nil
    }

    private var resolvedConfig: FloatOwnerLinkConfig? {
        guard !refusals.isEmpty, refusals.allSatisfy({
            if case .pathMismatch = $0 { return true }
            return false
        }) else { return nil }
        return config.resolvingPaths()
    }

    private func updateResolvedPaths() {
        guard !loading else { return }
        let available = resolvedConfig != nil
        if canSaveResolvedPaths != available { canSaveResolvedPaths = available }
    }

    func saveWithResolvedPaths(bot: FloatOwnerBot, presence: FloatOwnerPresence = FloatOwnerPresenceGate.shared) {
        guard !saving, canSaveResolvedPaths else { return }
        // A link can change after the last form edit. Resolve again before the owner check.
        guard let resolvedConfig else {
            canSaveResolvedPaths = false
            return
        }
        save(resolvedConfig, bot: bot, presence: presence)
    }

    func save(bot: FloatOwnerBot, presence: FloatOwnerPresence = FloatOwnerPresenceGate.shared) {
        guard !saving else { return }
        if invalidMode != nil {
            return showUneditedError(for: "mode")
        }
        for (key, text) in [("send_args", sendArgs), ("json_args", jsonArgs), ("button_args", buttonArgs),
                            ("remove_keyboard_args", removeKeyboardArgs)] where loaded.invalidArrays[key] == text {
            return showUneditedError(for: key)
        }
        save(config, bot: bot, presence: presence)
    }

    private func showUneditedError(for key: String) {
        message = FloatOwnerLinkStore.describe(refusals.first { $0.diagnostic.key == key } ?? .badValue(key))
    }

    private func save(_ config: FloatOwnerLinkConfig, bot: FloatOwnerBot, presence: FloatOwnerPresence) {
        guard !saving else { return }
        saving = true
        FloatOwnerLinkStore.save(config, to: url, guardian: guardian, presence: presence) { [self] error in
            defer { saving = false }
            if let error {
                message = error
                return
            }
            bot.linkChanged()
            load()
            message = "저장했어요 / Saved"
        }
    }

    static func lines(_ args: [String]) -> String { args.joined(separator: "\n") }

    static func args(_ text: String, asLoaded: [String] = []) -> [String] {
        // Keep escaped line breaks and empty arguments in an unchanged editor field.
        if text.utf8.elementsEqual(lines(asLoaded).utf8) { return asLoaded }
        let padding = CharacterSet(charactersIn: " \t")
        return FloatOwnerLinkConfig.lines(text).filter { !$0.trimmingCharacters(in: padding).isEmpty }
    }

    private static func status(file: FloatOwnerLinkStore.FileConfig?, guardian: FloatListGuard) -> String {
        guard let file else { return "외부 연결 설정 없음 — 내장 봇을 써요 / No external connection: the built-in bot is used" }
        guard file.inspection.refusals.isEmpty else {
            return file.inspection.refusals.map(FloatOwnerLinkStore.describe).joined(separator: "\n")
        }
        guard let text = file.text, file.inspection.config.mode == .external else { return "내장 봇을 써요 / Using the built-in bot" }
        return guardian.isPinned(text)
            ? "외부 연결 사용 중 — 질문이 앱 창과 보내기 명령으로 함께 가요 / External connection in use: questions go to the app and your send command"
            : "파일이 앱 밖에서 바뀌었어요. 허용하거나 여기서 다시 저장하기 전에는 쓰지 않아요 / Changed outside the app: unused until allowed or saved here"
    }
}

/// Settings ▸ 오너 봇 ▸ 외부 연결: the send command and the inbox file.
struct FloatOwnerLinkSections: View {
    @ObservedObject var draft: FloatOwnerLinkDraft

    var body: some View {
        Section {
            TextField("보내기 명령 (절대 경로) / Send command (absolute path)", text: $draft.send, prompt: Text("/usr/local/bin/my-notify"))
            argsField("인자, 한 줄에 하나 / Arguments, one per line", text: $draft.sendArgs, prompt: "send\n--to\nowner")
            TextField("받은 답 JSONL / Inbox JSONL (absolute path)", text: $draft.inbox, prompt: Text("/path/to/inbox.jsonl"))
            TextField("오너 chat_id (선택) / Owner chat_id (optional)", text: $draft.ownerChatID)
        } header: {
            Text("외부 연결 / External connection")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("질문 글은 표준 입력으로 보내요. 셸 없이 실행하고 15초 안에 끝나야 해요. 출력 마지막 줄은 {\"message_id\": …, \"chat_id\": …} JSON이어야 해요.")
                Text("답은 받은 답 파일에 한 줄씩 JSON으로 붙여 써 주세요. 그 질문의 message_id 에 reply_to 로 답한 줄만 받아요.")
                Text("권한 창 답과 결제·삭제·전화 허락은 외부 답만으로는 안 되고 이 앱에서 한 번 더 확인해요. 받은 답 파일은 본인만 쓸 수 있는 파일일 때만 읽어요. / The text goes on stdin (no shell, 15 s limit). Replies count only when reply_to is the question's message_id, from a private inbox file. Prompt answers, purchases, deletions and calls are confirmed in the app again.")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        Section {
            DisclosureGroup("고급 / Advanced") {
                argsField("JSON 출력 인자 / JSON output arguments", text: $draft.jsonArgs, prompt: "--json")
                argsField("버튼 인자 / Button arguments ({label} {url})", text: $draft.buttonArgs, prompt: "--webapp-button\n{label}\n{url}")
                argsField("키보드 지우기 인자 / Remove keyboard arguments", text: $draft.removeKeyboardArgs, prompt: "--remove-keyboard")
                TextField("message_id 필드", text: $draft.fields.messageID)
                TextField("chat_id 필드", text: $draft.fields.chatID)
                TextField("text 필드", text: $draft.fields.text)
                TextField("reply_to 필드", text: $draft.fields.replyTo)
                TextField("web_app_data 필드", text: $draft.fields.webAppData)
                TextField("web_app_data.data 필드", text: $draft.fields.webAppDataData)
                TextField("web_app_data.button_text 필드", text: $draft.fields.webAppButtonText)
            }
        }
    }

    private func argsField(_ title: String, text: Binding<String>, prompt: String) -> some View {
        TextField(title, text: text, prompt: Text(prompt), axis: .vertical)
            .lineLimit(1...6)
            .font(.system(.body, design: .monospaced))
    }
}
