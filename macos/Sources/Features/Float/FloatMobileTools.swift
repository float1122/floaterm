import Foundation

/// Controller tools for pairing a phone (the same server calls the settings tab's 「폰 연결」 and 「같아」/「달라」
/// buttons make). Reached only through FloatControllerTools (controller pane only). The invite URL, its code and
/// the six digits go back in the tool result only: nothing here logs or records them.
enum FloatMobileTools {
    static let names: Set<String> = ["mobile_invite_create", "mobile_pair_pending", "mobile_pair_answer"]

    static func run(tool: String, args: [String: Any], server: FloatMobileServer = .shared,
                    completion: @escaping FloatBrowserControl.Completion) {
        completion(result(tool: tool, args: args, server: server))
    }

    static func result(tool: String, args: [String: Any], server: FloatMobileServer) -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        switch tool {
        case "mobile_invite_create":
            switch server.makeInvite() {
            case .success(let info):
                return .success(.init(text: json(["url": info.url, "expiresAt": FloatMobileProtocol.timestamp(info.expiresAt)])))
            case .failure(let failure):
                return .failure(.init(message: failure.text))
            }
        case "mobile_pair_pending":
            let rows = server.pendingPairings().map { pending -> [String: Any] in
                ["pairing": pending.pairing, "sas": pending.sas, "name": pending.name,
                 "expiresAt": FloatMobileProtocol.timestamp(pending.expiresAt),
                 "ownerSaysSame": pending.ownerSaysSame.map { $0 as Any } ?? NSNull()]
            }
            return .success(.init(text: json(["pending": rows])))
        case "mobile_pair_answer":
            guard let pairing = args["pairing"] as? String, !pairing.isEmpty, let same = args["same"] as? Bool else {
                return .failure(.init(message: "pairing (mobile_pair_pending 의 값) 와 same (true·false) 가 필요해"))
            }
            guard server.ownerAnswer(pairing: pairing, same: same) else {
                return .failure(.init(message: "그 연결 요청은 없거나 시간이 지났어 (mobile_pair_pending 으로 다시 봐)"))
            }
            return .success(.init(text: json(["pairing": pairing, "answered": same ? "same" : "different"])))
        default:
            return .failure(.init(message: "알 수 없는 모바일 도구: \(tool)"))
        }
    }

    private static func json(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])) ?? Data("null".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
