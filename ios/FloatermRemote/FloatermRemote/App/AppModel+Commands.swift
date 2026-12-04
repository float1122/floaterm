import Foundation

/// Pane commands (stage 4): send a line, answer a permission dialog, resume, switch account.
extension AppModel {
    /// Sends one command after the confirmation sheet. nil when the Mac took it; otherwise the text to show,
    /// the Mac's own refusal reason when it gave one.
    func run(_ command: RemoteCommand, on pane: RemotePane) async -> String? {
        if case .send(let text, _) = command, let problem = RemoteCommand.sendProblem(text) { return problem }
        if fakeData { return FakeData.refusal(for: command, pane: pane) }
        guard let client, link == .connected else { return "맥에 연결돼 있지 않아" }
        do {
            try await client.run(command, pane: pane.id)
            return nil
        } catch {
            return Self.describeCommand(error)
        }
    }

    static func describeCommand(_ error: Error) -> String {
        switch error {
        case RemoteClientError.refused(_, _, let reason): reason
        case RemoteClientError.server(404, _): "그 패널이 맥에 없어"
        case RemoteClientError.server, RemoteClientError.wrongMac, RemoteClientError.malformed, RemoteClientError.notPaired,
             RemoteTransportError.unreachable: describe(error)
        default: "Face ID 확인이 안 돼서 안 보냈어"
        }
    }

    /// 「컨트롤러에게 부탁」 after a busy refusal: the same text goes to the controller chat instead.
    /// Returns false when the chat cannot send right now (nothing is queued), so the caller can say why.
    @discardableResult
    func askController(pane: RemotePane, text: String) -> Bool {
        send("\(pane.displayName) 패널이 바빠서 못 보냈어. 끝나면 이 글을 보내 줘: \(text)")
    }
}
