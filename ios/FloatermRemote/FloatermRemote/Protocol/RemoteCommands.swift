import Foundation

/// One pane command (MOBILE-PROTOCOL.md §10.4–10.6). Every one is a write: signed with the bio key, so the
/// phone asks for Face ID on each send.
enum RemoteCommand: Equatable {
    case send(text: String, clientID: String)
    /// `detail` is the dialog's whole command or path, shown on the confirmation sheet; it is never sent.
    case answer(hash: String, choice: Int, label: String, detail: String = "")
    case resume
    case switchAccount(profileID: String, name: String)

    static let maxText = 500

    var action: String {
        switch self {
        case .send: "send"
        case .answer: "prompt-answer"
        case .resume: "resume"
        case .switchAccount: "switch-account"
        }
    }

    /// The request target for a pane (its id percent-escaped like the read API).
    func target(pane: String) -> String {
        let id = pane.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-"))) ?? pane
        return "/v1/panes/\(id)/\(action)"
    }

    var body: [String: Any] {
        switch self {
        case .send(let text, let clientID): ["text": text, "clientID": clientID]
        case .answer(let hash, let choice, _, _): ["hash": hash, "choice": choice]
        case .resume: [:]
        case .switchAccount(let profileID, _): ["profileID": profileID]
        }
    }

    /// What the confirmation sheet says the phone is about to do.
    var title: String {
        switch self {
        case .send: "이 글을 보낼까?"
        case .answer: "이 답을 누를까?"
        case .resume: "멈춘 세션을 다시 살릴까?"
        case .switchAccount: "계정을 바꿀까?"
        }
    }

    var preview: String {
        switch self {
        case .send(let text, _): text
        case .answer(_, let choice, let label, let detail): detail.isEmpty ? "\(choice). \(label)" : "\(detail)\n\n\(choice). \(label)"
        case .resume: "같은 패널에서 같은 세션을 이어서 띄워."
        case .switchAccount(_, let name): name
        }
    }

    /// The Mac's own text gate (FloatNudgeGate) checked here first, so a bad line never asks for Face ID.
    /// nil when the text may be sent.
    static func sendProblem(_ text: String) -> String? {
        if text.allSatisfy({ $0 == " " }) { return "보낼 내용이 비어 있어" }
        if text.unicodeScalars.count > maxText { return "\(maxText)자를 넘으면 안 돼" }
        if text.unicodeScalars.contains(where: isUnsafe) { return "줄바꿈이나 제어 문자는 못 보내. 평문 한 줄만 보내줘" }
        return nil
    }

    static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x061C, 0x180E, 0x200B...0x200F, 0x2028...0x202E, 0x2060...0x206F,
             0xFEFF, 0xFFF9...0xFFFB, 0xE0000...0xE007F: true
        default: false
        }
    }
}

/// The open permission dialog of an asking pane (`prompt` on a pane row, §10.1).
struct RemotePrompt: Equatable {
    struct Option: Equatable, Identifiable {
        let number: Int
        let label: String
        var id: Int { number }
    }

    let hash: String
    let title: String
    let detail: String
    let question: String
    let options: [Option]

    init(hash: String, title: String, detail: String, question: String, options: [Option]) {
        self.hash = hash
        self.title = title
        self.detail = detail
        self.question = question
        self.options = options
    }

    init?(_ object: [String: Any]?) {
        guard let object, let hash = object["hash"] as? String, !hash.isEmpty else { return nil }
        let options = (object["options"] as? [[String: Any]] ?? []).compactMap { row -> Option? in
            guard let number = (row["number"] as? NSNumber)?.intValue, (1...9).contains(number), let label = row["label"] as? String else { return nil }
            return Option(number: number, label: label)
        }
        guard !options.isEmpty else { return nil }
        self.init(hash: hash, title: object["title"] as? String ?? "", detail: object["detail"] as? String ?? "",
                  question: object["question"] as? String ?? "", options: options)
    }
}

/// A login a pane can move to (`profiles` of `GET /v1/panes`).
struct RemoteProfile: Equatable, Identifiable {
    let id: String
    let name: String

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    init?(_ row: [String: Any]) {
        guard let id = row["profileID"] as? String, !id.isEmpty else { return nil }
        self.init(id: id, name: row["profileName"] as? String ?? id)
    }
}

extension RemoteClient {
    /// `GET /v1/panes` with the logins `switch-account` can name.
    func panesAndProfiles() async throws -> (panes: [RemotePane], profiles: [RemoteProfile]) {
        let object = try await request("GET", "/v1/panes")
        return ((object["panes"] as? [[String: Any]] ?? []).compactMap(RemotePane.init),
                (object["profiles"] as? [[String: Any]] ?? []).compactMap(RemoteProfile.init))
    }

    /// Sends one command with the bio key (Face ID). A refusal comes back as `RemoteClientError.refused`.
    @discardableResult
    func run(_ command: RemoteCommand, pane: String) async throws -> [String: Any] {
        try await request("POST", command.target(pane: pane), json: command.body, write: true)
    }
}
