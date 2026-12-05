import Foundation

/// Controller tools for pairing a phone. Reached only through FloatControllerTools (controller pane only).
/// The six-digit SAS never goes to the controller, and the controller cannot enter it either: approval comes only
/// from owner channels (the Mac settings tab, or the owner's reply to the owner bot, `FloatMobilePairBot`). Here the
/// controller can only reject. The invite URL goes back in the tool result only; nothing here logs or records the URL
/// or its code.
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
            // The controller can only reject. Approval (the six digits) comes from owner channels only:
            // the Mac settings tab's 「같아」 or the owner's own Telegram reply to the owner bot.
            guard args["code"] == nil, same == false else { return .failure(.init(message: approvalRefusal)) }
            guard server.ownerAnswer(pairing: pairing, same: false) else { return notFound }
            return .success(.init(text: json(["pairing": pairing, "answered": "rejected"])))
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

    /// Why the controller cannot approve a pairing (nothing changes, no wrong-code try is spent).
    static let approvalRefusal = "컨트롤러는 폰 연결을 승인할 수 없어 (거절 same=false 만 돼). 오너가 폰 화면의 숫자 6자리를 Floaterm 텔레그램 봇 질문에 답장으로 보내거나, 맥 설정 「폰 연결」에서 「같아」를 눌러야 해"

    private static var notFound:Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        .failure(.init(message: "그 연결 요청은 없거나 시간이 지났어 (mobile_pair_pending 으로 다시 봐)"))
    }

    private static func json(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])) ?? Data("null".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
