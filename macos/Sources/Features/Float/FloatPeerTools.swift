import Foundation

/// Controller tools for the Floaterm-to-Floaterm messenger (docs/floaterm/PEERS.md). Reached only through
/// FloatControllerTools (controller pane only). Received text comes back as tagged, escaped, untrusted data.
enum FloatPeerTools {
    static let names: Set<String> = ["peers_list", "peer_invite", "peer_join", "peer_confirm", "peer_remove",
                                     "peer_send", "peer_inbox", "peer_reply", "peer_presets"]

    static func run(tool: String, args: [String: Any], service: FloatPeerService = .shared,
                    completion: @escaping FloatBrowserControl.Completion) {
        let finish = { (result: Result<[String: Any], FloatPeerService.Failure>) in
            switch result {
            case .success(let body): completion(.success(.init(text: json(body))))
            case .failure(let failure): completion(.failure(.init(message: failure.text)))
            }
        }
        let alias = (args["alias"] as? String ?? args["peer"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        switch tool {
        case "peers_list":
            finish(.success(service.peersList()))
        case "peer_invite":
            finish(service.makeInvite(alias: alias))
        case "peer_join":
            guard let host = args["host"] as? String, let code = args["code"] as? String else {
                return finish(.failure(.message("host, code, alias 가 필요해")))
            }
            let port = (args["port"] as? NSNumber).flatMap { UInt16(exactly: $0.intValue) }
            service.join(host: host.trimmingCharacters(in: .whitespaces), port: port, code: code, alias: alias, completion: finish)
        case "peer_confirm":
            finish(confirm(alias: alias, args: args, service: service))
        case "peer_remove":
            service.remove(alias: alias, resetIdentity: args["resetIdentity"] as? Bool ?? false, completion: finish)
        case "peer_presets":
            var body: [String: Any] = [
                "presets": FloatPeerPresets.listing,
                "panePresets": FloatPeerPresets.panes.map { ["name": $0.name, "folder": $0.folder, "command": $0.command] },
                "note": "peer_send 에 preset 을 주면 그 제목·본문으로 보내고, body 는 본문 아래에 붙어. 보낼 때 두 검사를 똑같이 거쳐. panePresets 는 addPanePresets true 로 프리셋 목록에 넣고 preset_launch 로 띄워",
            ]
            if args["addPanePresets"] as? Bool == true {
                body["added"] = FloatPeerPresets.addPanePresets(to: .shared)
            }
            finish(.success(body))
        case "peer_send":
            var title = args["title"] as? String
            var body = args["body"] as? String
            if let presetID = args["preset"] as? String {
                guard let preset = FloatPeerPresets.preset(id: presetID) else {
                    return finish(.failure(.message("그 프리셋은 없어 (peer_presets)")))
                }
                title = (title?.isEmpty == false) ? title : preset.title
                body = FloatPeerPresets.body(preset, extra: body)
            }
            service.compose(alias: alias, type: .request, title: title, body: body,
                            ref: nil, state: nil, reason: nil, completion: finish)
        case "peer_reply":
            guard let id = args["id"] as? String, let type = (args["type"] as? String).flatMap(FloatPeerKind.init) else {
                return finish(.failure(.message("id (받은 요청 id) 와 type (reply·status·decline) 이 필요해")))
            }
            service.reply(to: id.lowercased(), type: type, body: args["body"] as? String, state: args["state"] as? String,
                          reason: args["reason"] as? String, completion: finish)
        case "peer_inbox":
            let limit = (args["limit"] as? NSNumber)?.intValue ?? 20
            completion(.success(.init(text: service.inboxText(peer: alias.isEmpty ? nil : alias, all: args["all"] as? Bool ?? false,
                                                              limit: limit))))
        default:
            finish(.failure(.message("알 수 없는 피어 도구: \(tool)")))
        }
    }

    static let approvalRefusal = "페어링 저장은 오너만 해. 6자리 숫자는 오너 화면(설정 ▸ 다른 플로텀)에만 떠서, 오너가 두 화면 숫자를 비교해 「같아, 저장」을 눌러야 해. 컨트롤러는 거절(same=false)만 돼"

    /// The controller (or an app) can open the owner's screen or reject a pending pairing, never save one:
    /// the number is not in its hands and a typed number is refused. Saving is FloatPeerService.ownerConfirm.
    private static func confirm(alias: String, args: [String: Any], service: FloatPeerService) -> Result<[String: Any], FloatPeerService.Failure> {
        let waiting = service.pending.contains { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }
        if args["same"] != nil {
            guard args["same"] as? Bool == false, args["sas"] == nil else { return .failure(.message(approvalRefusal)) }
            guard service.reject(alias: alias) else { return .failure(.message("\(alias) 로 기다리는 페어링이 없어")) }
            return .success(["alias": alias, "answered": "rejected"])
        }
        service.showOwnerScreen()
        if args["sas"] != nil { return .failure(.message(approvalRefusal)) }
        guard waiting else { return .failure(.message("\(alias) 로 기다리는 페어링이 없어")) }
        return .success(["alias": alias, "pending": true, "shownOnScreen": true,
                         "next": "오너 화면(설정 ▸ 다른 플로텀)을 띄웠어. 오너가 숫자를 비교해 저장해. 기다렸다가 peers_list 로 확인해"])
    }

    private static func json(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])) ?? Data("null".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
