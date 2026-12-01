import AppKit

/// Fallback for a token the owner already has: a secure field sheet that stores it for one profile.
/// A token that is malformed or could not be stored comes back in the (masked) field with the
/// reason; it is wiped once stored or when the owner cancels. Main thread only.
enum FloatTokenPasteSheet {
    static let formatMessage = "형식이 안 맞아요. sk-ant-oat로 시작하는 setup-token 값인지 확인해 주세요."
    static let storeMessage = "토큰을 저장하지 못했어요. 입력한 토큰은 그대로 있어요. 다시 저장해 주세요."

    enum Step: Equatable {
        case saved
        /// Show the sheet again with `message`, the field holding `keep`.
        case retry(message: String, keep: String)
    }

    /// One 「저장」 press (pure apart from `save`): stored, or back to the field with why.
    static func submit(_ typed: String, save: (String) -> Bool) -> Step {
        guard let token = FloatClaudeToken.pasted(typed) else { return .retry(message: formatMessage, keep: typed) }
        return save(token) ? .saved : .retry(message: storeMessage, keep: typed)
    }

    static func present(for profile: FloatProfile, store: FloatClaudeTokenStore = .shared) {
        var message: String?
        var keep = ""
        while true {
            let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
            field.placeholderString = "sk-ant-oat01-…"
            field.stringValue = keep
            keep = ""
            let alert = NSAlert()
            alert.messageText = "\(profile.name) 토큰 붙여넣기"
            alert.informativeText = message
                ?? "setup-token으로 받은 토큰을 붙여넣어줘. 저장하면 이 프로필에 쓰여. 입력란은 바로 비워져."
            alert.accessoryView = field
            alert.addButton(withTitle: "저장")
            alert.addButton(withTitle: "취소")
            alert.window.initialFirstResponder = field
            let response = alert.runModal()
            let typed = field.stringValue
            field.stringValue = ""
            guard response == .alertFirstButtonReturn else { return }
            switch submit(typed, save: { save($0, profile: profile, store: store) }) {
            case .saved:
                return
            case .retry(let reason, let kept):
                FloatEvents.record("secret_save_failed", paneID: "",
                                   fields: ["field": "claude_token", "kind": reason == formatMessage ? "format" : "store"])
                message = reason
                keep = kept
            }
        }
    }

    private static func save(_ token: String, profile: FloatProfile, store: FloatClaudeTokenStore) -> Bool {
        do {
            try store.save(FloatClaudeToken.Captured(token: token, validFor: nil), profileID: profile.id)
            FloatNotifier.postApp(id: "claudetoken.\(profile.id)", title: "\(profile.name) 토큰 저장했어",
                                  body: "\(profile.name) 로그인으로 실행돼.")
            return true
        } catch {
            return false
        }
    }
}
