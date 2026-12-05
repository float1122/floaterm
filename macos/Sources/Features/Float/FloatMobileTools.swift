import Foundation

/// Controller tools for pairing a phone. Reached only through FloatControllerTools (controller pane only).
/// The six-digit SAS never goes to the controller: approval needs the owner to read the digits off their phone,
/// and the server compares them (`ownerConfirm`). The invite URL goes back in the tool result only; nothing here
/// logs or records the URL, its code or the digits.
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
                ["pairing": pending.pairing, "name": controllerSafeName(pending.name),
                 "expiresAt": FloatMobileProtocol.timestamp(pending.expiresAt),
                 "ownerSaysSame": pending.ownerSaysSame.map { $0 as Any } ?? NSNull()]
            }
            return .success(.init(text: json(["pending": rows])))
        case "mobile_pair_answer":
            guard let pairing = args["pairing"] as? String, !pairing.isEmpty else {
                return .failure(.init(message: "pairing (mobile_pair_pending 의 값) 가 필요해"))
            }
            let same = args["same"] as? Bool
            if args["same"] != nil, same == nil {
                return .failure(.init(message: "same 은 false 만 받아 (거절할 때)"))
            }
            if same == false {
                guard server.ownerAnswer(pairing: pairing, same: false) else { return notFound }
                return .success(.init(text: json(["pairing": pairing, "answered": "rejected"])))
            }
            // Approval only with the digits the owner read off the phone; same:true alone is refused.
            guard let code = args["code"] as? String, code.filter(\.isNumber).count == 6,
                  code.allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == " " || $0 == "-" }) else {
                return .failure(.init(message: "code 가 필요해: 오너가 폰 화면에서 읽어 보낸 숫자 6자리. 숫자를 대신 정하거나 추측하지 마"))
            }
            switch server.ownerConfirm(pairing: pairing, code: code) {
            case .approved:
                return .success(.init(text: json(["pairing": pairing, "answered": "approved"])))
            case .wrongCode(let left):
                return .failure(.init(message: "숫자가 달라. 오너에게 폰 화면의 6자리를 다시 읽어 달라고 해 (\(left)번 더 틀리면 이 연결 요청은 버려져)"))
            case .discarded:
                return .failure(.init(message: "숫자가 \(FloatMobileServer.maxWrongSAS)번 달라서 이 연결 요청을 버렸어. 중간에 누가 끼었을 수 있어. 처음부터 다시 해"))
            case .notFound:
                return notFound
            }
        default:
            return .failure(.init(message: "알 수 없는 모바일 도구: \(tool)"))
        }
    }

    /// Shown in place of every invisible or layout-changing character in phone-supplied text.
    static let hiddenMarker: Unicode.Scalar = "\u{FFFD}"

    /// The phone-supplied device name as the controller sees it. Pair/start already refuses control and format
    /// characters; this is a second line for the controller's context only (stored name and Mac UI unchanged):
    /// bidi, zero-width and other format characters, line/paragraph separators, private-use and unassigned
    /// code points become a visible marker, and the result keeps the device-name cap.
    static func controllerSafeName(_ name: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate:
                out.append(hiddenMarker)
            default:
                out.append(scalar)
            }
        }
        return String(String(out).prefix(FloatMobileProtocol.maxDeviceName))
    }

    private static var notFound: Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        .failure(.init(message: "그 연결 요청은 없거나 시간이 지났어 (mobile_pair_pending 으로 다시 봐)"))
    }

    private static func json(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])) ?? Data("null".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
