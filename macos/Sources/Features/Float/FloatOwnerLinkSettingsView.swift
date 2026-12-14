import SwiftUI

/// The editable form of `~/.config/floaterm/owner-link` (Settings ▸ 오너 봇). Arguments are one per
/// line; each line becomes one argument, never split by a shell.
final class FloatOwnerLinkDraft: ObservableObject {
    @Published var mode: FloatOwnerLinkMode = .builtin
    @Published var send = ""
    @Published var sendArgs = ""
    @Published var inbox = ""
    @Published var ownerChatID = ""
    @Published var jsonArgs = ""
    @Published var buttonArgs = ""
    @Published var removeKeyboardArgs = ""
    @Published var fields = FloatOwnerLinkFields()
    @Published var message: String?
    @Published var savedMode: FloatOwnerLinkMode = .builtin
    @Published var status = ""
    @Published private(set) var saving = false

    private let url: URL
    private let guardian: FloatListGuard

    init(url: URL = FloatOwnerLinkStore.url, guardian: FloatListGuard = .ownerLink) {
        self.url = url
        self.guardian = guardian
        load()
    }

    func load() {
        let file = FloatOwnerLinkStore.fileConfig(at: url)
        let config = file?.config ?? FloatOwnerLinkConfig()
        mode = config.mode
        savedMode = config.mode
        send = config.send
        sendArgs = Self.lines(config.sendArgs)
        inbox = config.inbox
        ownerChatID = config.ownerChatID ?? ""
        jsonArgs = Self.lines(config.jsonArgs)
        buttonArgs = Self.lines(config.buttonArgs)
        removeKeyboardArgs = Self.lines(config.removeKeyboardArgs)
        fields = config.fields
        status = Self.status(file: file, guardian: guardian)
    }

    var config: FloatOwnerLinkConfig {
        var config = FloatOwnerLinkConfig()
        config.mode = mode
        config.send = send.trimmingCharacters(in: .whitespaces)
        config.sendArgs = Self.args(sendArgs)
        config.inbox = inbox.trimmingCharacters(in: .whitespaces)
        let chat = ownerChatID.trimmingCharacters(in: .whitespaces)
        config.ownerChatID = chat.isEmpty ? nil : chat
        config.jsonArgs = Self.args(jsonArgs)
        config.buttonArgs = Self.args(buttonArgs)
        config.removeKeyboardArgs = Self.args(removeKeyboardArgs)
        config.fields = fields
        return config
    }

    func save(bot: FloatOwnerBot, presence: FloatOwnerPresence = FloatOwnerPresenceGate.shared) {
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

    static func args(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private static func status(file: (text: String, config: FloatOwnerLinkConfig?)?, guardian: FloatListGuard) -> String {
        guard let file else { return "외부 연결 설정 없음 — 내장 봇을 써요 / No external connection: the built-in bot is used" }
        guard let config = file.config else {
            return "설정 파일을 읽을 수 없어요. 다시 저장해 주세요 / The settings file is invalid; save again"
        }
        guard config.mode == .external else { return "내장 봇을 써요 / Using the built-in bot" }
        return guardian.isPinned(file.text)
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
