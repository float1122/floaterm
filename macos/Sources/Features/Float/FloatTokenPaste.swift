import AppKit

/// Fallback for a token the owner already has: a secure field sheet that stores it for one profile.
/// The field is wiped as soon as the sheet closes, valid or not. Main thread only.
enum FloatTokenPasteSheet {
    static func present(for profile: FloatProfile, store: FloatClaudeTokenStore = .shared) {
        var message: String?
        while true {
            let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
            field.placeholderString = "sk-ant-oat01-…"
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
            guard let token = FloatClaudeToken.pasted(typed) else {
                message = "형식이 안 맞아. sk-ant-oat로 시작하는 setup-token 값인지 확인해줘."
                continue
            }
            save(token, profile: profile, store: store)
            return
        }
    }

    private static func save(_ token: String, profile: FloatProfile, store: FloatClaudeTokenStore) {
        do {
            try store.save(FloatClaudeToken.Captured(token: token, validFor: nil), profileID: profile.id)
            FloatNotifier.postApp(id: "claudetoken.\(profile.id)", title: "\(profile.name) 토큰 저장했어",
                                  body: "\(profile.name) 로그인으로 실행돼.")
        } catch {
            FloatNotifier.postApp(id: "claudetoken.\(profile.id)", title: "\(profile.name) 토큰을 저장하지 못했어",
                                  body: "다시 붙여넣어줘. 아무것도 바뀌지 않았어.")
        }
    }
}
