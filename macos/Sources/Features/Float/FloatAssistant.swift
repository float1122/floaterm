import Foundation

/// Assistant mode (비서 모드): a pane whose role is `assistant` (or `assistant-<n>`) runs a Claude that does
/// everyday errands for the user: log in, sign up, buy things, send mail and DMs, post on social media,
/// tidy mail, place calls.
///
/// Set in `~/.config/floaterm/assistant`, one `kind = ask|auto|off` line per kind (`#` starts a comment).
/// The file must be the user's own regular file that no one else can write; otherwise the defaults apply.
/// - `ask`: ask the user (assistant_confirm) right before every such action.
/// - `auto`: go ahead without asking.
/// - `off`: never do it; hand it over to the user.
///
/// Page actions in assistant panes are checked in code (`guardPlan`, `decide`): browser_eval is refused outright;
/// a click, drag, select, accepted dialog or submitting type whose target reads like a guarded kind is refused
/// unless that kind is `auto` or the user granted a one-time approval through assistant_confirm; a target that
/// cannot be read, or a point inside an iframe, is refused (fail closed).
///
/// Foundation only: also compiled into the floatterm-mcp helper (float/build.sh), whose server instructions
/// append `instructions(config: configured(), callHook: callHook())`.
enum FloatAssistant {
    enum Kind: String, CaseIterable, Equatable {
        case login, signup, purchase, send, post, organize, call, delete

        var korean: String {
            switch self {
            case .login: "로그인"
            case .signup: "가입"
            case .purchase: "구매·결제"
            case .send: "메일·DM 보내기"
            case .post: "SNS 게시"
            case .organize: "메일·알림 정리"
            case .call: "전화"
            case .delete: "삭제"
            }
        }
    }

    enum Mode: String, Equatable {
        case ask, auto, off
    }

    static let configFile = ".config/floaterm/assistant"
    static let callHookFile = ".config/floaterm/assistant-call"
    static let role = "assistant"
    /// How long an assistant_confirm approval waits for its click.
    static let approvalLifetime: TimeInterval = 5 * 60

    // MARK: Config

    struct Config: Equatable {
        var modes: [Kind: Mode]

        static let defaults = Config(modes: [
            .login: .auto, .signup: .ask, .purchase: .ask, .send: .ask,
            .post: .ask, .organize: .auto, .call: .ask, .delete: .ask,
        ])

        func mode(_ kind: Kind) -> Mode { modes[kind] ?? .ask }

        /// "login=auto, signup=ask, ..." in a fixed order.
        var summary: String {
            Kind.allCases.map { "\($0.rawValue)=\(mode($0).rawValue)" }.joined(separator: ", ")
        }
    }

    /// Pure: the defaults overridden by each valid `kind = mode` line; anything else is ignored.
    static func config(fromText text: String?) -> Config {
        var config = Config.defaults
        for raw in (text ?? "").split(whereSeparator: \.isNewline) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces).lowercased()
            guard let kind = Kind(rawValue: key), let mode = Mode(rawValue: value) else { continue }
            config.modes[kind] = mode
        }
        return config
    }

    /// The configured modes under `home`; the defaults when the file is missing or others can change it.
    static func configured(home: String = NSHomeDirectory()) -> Config {
        let path = (home as NSString).appendingPathComponent(configFile)
        guard isPrivateOwnFile(path) else { return .defaults }
        return config(fromText: try? String(contentsOfFile: path, encoding: .utf8))
    }

    /// The user's phone hook (`~/.config/floaterm/assistant-call <number> <message>`) when it is the user's own
    /// regular executable file that no one else can write; nil otherwise.
    static func callHook(home: String = NSHomeDirectory()) -> String? {
        let path = (home as NSString).appendingPathComponent(callHookFile)
        return isPrivateOwnFile(path, executable: true) ? path : nil
    }

    /// Same check as FloatContribute: a regular file (not a link) owned by this user, not group/other-writable.
    static func isPrivateOwnFile(_ path: String, executable: Bool = false) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), (info.st_mode & 0o022) == 0 else { return false }
        return !executable || (info.st_mode & 0o100) != 0
    }

    // MARK: Roles

    /// `assistant`, or `assistant-2`, `assistant_mail`, `assistant.b` (roles are unique per pane).
    static func isAssistantRole(_ role: String?) -> Bool {
        guard let lower = role?.lowercased() else { return false }
        if lower == self.role { return true }
        guard lower.hasPrefix(self.role), lower.count > self.role.count + 1 else { return false }
        let separator = lower[lower.index(lower.startIndex, offsetBy: self.role.count)]
        return ["-", "_", "."].contains(separator)
    }

    /// The first free assistant role: `assistant`, then `assistant-2`, `assistant-3`, ...
    static func nextRole(taken: [String]) -> String {
        let lower = Set(taken.map { $0.lowercased() })
        if !lower.contains(role) { return role }
        var number = 2
        while lower.contains("\(role)-\(number)") { number += 1 }
        return "\(role)-\(number)"
    }

    // MARK: Words

    /// Button words per kind, checked in this order. ASCII words match whole words (case-insensitive, any
    /// spacing); others (Korean, `tel:`) match anywhere with spaces ignored.
    static let keywords: [(Kind, [String])] = [
        (.purchase, ["결제", "구매", "주문", "구독", "pay", "buy", "checkout", "check out", "place order",
                     "order now", "purchase", "subscribe", "complete order", "confirm order"]),
        (.delete, ["삭제", "지우기", "탈퇴", "delete", "remove account", "deactivate", "close account", "empty trash"]),
        (.send, ["보내기", "전송", "발송", "send"]),
        (.post, ["게시", "올리기", "포스팅", "post", "publish", "tweet", "repost"]),
        (.signup, ["가입", "계정 만들기", "sign up", "signup", "create account", "register", "join now"]),
        (.call, ["전화", "통화", "tel:", "call", "dial"]),
        (.login, ["로그인", "log in", "login", "sign in"]),
        (.organize, ["보관", "읽음", "스팸", "archive", "mark as read", "spam"]),
    ]

    /// Pure: the kinds an element's text (label, aria-label, value, title, link target) reads as.
    static func kinds(inLabel label: String) -> [Kind] {
        let collapsed = label.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let compact = collapsed.replacingOccurrences(of: " ", with: "")
        guard !compact.isEmpty else { return [] }
        return keywords.compactMap { kind, words in
            words.contains { matches($0, collapsed: collapsed, compact: compact) } ? kind : nil
        }
    }

    private static func matches(_ word: String, collapsed: String, compact: String) -> Bool {
        let isEnglishWord = word.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || $0 == " " }
        guard isEnglishWord else { return compact.contains(word.replacingOccurrences(of: " ", with: "")) }
        let body = word.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: " ?")
        let pattern = "(?<![a-z0-9])" + body + "(?![a-z0-9])"
        return collapsed.range(of: pattern, options: .regularExpression) != nil
    }

    // MARK: Approvals and the click guard

    /// One-time approvals from assistant_confirm, per pane and kind, each valid for `approvalLifetime`.
    struct Approvals: Equatable {
        private var expiries: [String: Date] = [:]

        private static func key(_ pane: String, _ kind: Kind) -> String { pane.uppercased() + "|" + kind.rawValue }

        mutating func grant(pane: String, kind: Kind, now: Date) {
            expiries[Self.key(pane, kind)] = now.addingTimeInterval(FloatAssistant.approvalLifetime)
        }

        func has(pane: String, kind: Kind, now: Date) -> Bool {
            expiries[Self.key(pane, kind)].map { now < $0 } ?? false
        }

        /// Uses the approval up; false when there is none or it expired.
        mutating func consume(pane: String, kind: Kind, now: Date) -> Bool {
            let key = Self.key(pane, kind)
            defer { expiries[key] = nil }
            return expiries[key].map { now < $0 } ?? false
        }
    }

    enum Decision: Equatable {
        case allow
        case refuse(Kind, Mode)
        /// The target could not be read or sits in another frame: refused (fail closed), with this message.
        case unclassified(String)
    }

    // MARK: Which tools the guard covers

    enum GuardPlan: Equatable {
        /// Run the tool as is.
        case pass
        /// Read the target first and `decide`.
        case check
        /// Refuse with this message.
        case refuse(String)
    }

    /// Tools that act on what is under a target and so go through the guard in assistant panes.
    /// browser_upload_file is one of them: its own click (target or x/y) is a real click on the page.
    static let checkedTools: Set<String> = ["browser_click", "browser_click_at", "browser_drag", "browser_select", "browser_upload_file"]

    static let evalRefusal = "비서 가드: 비서 칸에서는 browser_eval 을 쓸 수 없어. browser_click / browser_type / browser_select 로 해. "
        + "/ Assistant guard: browser_eval is not available in assistant panes; use browser_click, browser_type or browser_select."

    /// Pure: what the guard does with `tool` in a pane with `role`. Panes that are not assistant panes always pass.
    /// In assistant panes browser_eval is refused outright (no approval covers it), clicks, drags, selects and
    /// accepted dialogs are checked, and browser_type is checked when it submits (submit=true or Enter in the text).
    static func guardPlan(tool: String, role: String?, args: [String: Any]) -> GuardPlan {
        guard isAssistantRole(role) else { return .pass }
        switch tool {
        case "browser_eval":
            return .refuse(evalRefusal)
        case "browser_dialog":
            return args["accept"] as? Bool ?? true ? .check : .pass
        case "browser_type":
            let text = args["text"] as? String ?? ""
            let submits = args["submit"] as? Bool == true || text.contains("\n") || text.contains("\r")
            return submits ? .check : .pass
        default:
            return checkedTools.contains(tool) ? .check : .pass
        }
    }

    /// What the guard script read at the target.
    enum TargetRead: Equatable {
        case label(String)
        /// The point lands on an iframe/frame (another document; possibly another site).
        case frame
        /// Not found, off the page, or the script failed (the reason).
        case unreadable(String)

        /// Pure: the guard script's `{kind: 'label'|'frame'|'none', label}` result.
        init(scriptValue value: Any?) {
            let info = value as? [String: Any]
            switch info?["kind"] as? String {
            case "frame": self = .frame
            case "none": self = .unreadable("no element there")
            case "label":
                if let label = info?["label"] as? String { self = .label(label) } else { self = .unreadable("no result") }
            default: self = .unreadable("no result")
            }
        }
    }

    /// Pure: `decide` for what the guard script read. In assistant panes a target that cannot be read, or a
    /// point inside another frame, is refused (fail closed); other panes always pass.
    static func decide(role: String?, read: TargetRead, config: Config, approvals: inout Approvals,
                       pane: String, now: Date) -> Decision {
        guard isAssistantRole(role) else { return .allow }
        switch read {
        case .label(let label):
            return decide(role: role, label: label, config: config, approvals: &approvals, pane: pane, now: now)
        case .frame:
            return .unclassified("비서 가드: 그 좌표는 다른 프레임(iframe) 안이라 무엇을 누르는지 확인할 수 없어서 막았어. "
                + "browser_snapshot 으로 그 프레임의 요소를 찾아 frame·ref 로 눌러. "
                + "/ Assistant guard: that point is inside an iframe, so the target cannot be checked; "
                + "click the element by frame and ref from browser_snapshot instead.")
        case .unreadable(let reason):
            return .unclassified("비서 가드: 대상을 읽지 못해서 막았어 (\(reason)). browser_snapshot 으로 다시 확인하고 ref 로 해. "
                + "/ Assistant guard: could not read the target, so it was refused (\(reason)); snapshot again and use a ref.")
        }
    }

    /// Pure: may a click on an element reading `label` go ahead in a pane with `role`? Panes that are not
    /// assistant panes are never guarded. Each kind the label reads as must be `auto` or approved; the
    /// approvals used are consumed only when the click is allowed.
    static func decide(role: String?, label: String, config: Config, approvals: inout Approvals,
                       pane: String, now: Date) -> Decision {
        guard isAssistantRole(role) else { return .allow }
        var needed: [Kind] = []
        for kind in kinds(inLabel: label) {
            switch config.mode(kind) {
            case .auto: continue
            case .off: return .refuse(kind, .off)
            case .ask:
                guard approvals.has(pane: pane, kind: kind, now: now) else { return .refuse(kind, .ask) }
                needed.append(kind)
            }
        }
        for kind in needed { _ = approvals.consume(pane: pane, kind: kind, now: now) }
        return .allow
    }

    static func refusalMessage(kind: Kind, mode: Mode) -> String {
        switch mode {
        case .off:
            return "비서 가드: \(kind.korean)(\(kind.rawValue))는 설정에서 꺼져 있어 (~/\(configFile) 의 \(kind.rawValue) = off). "
                + "하지 말고 사용자에게 넘겨. / Assistant guard: \(kind.rawValue) is off; hand it over to the user."
        case .ask, .auto:
            return "비서 가드: 이 클릭은 \(kind.korean)(\(kind.rawValue))로 보여서 막았어. 먼저 assistant_confirm(kind: \"\(kind.rawValue)\", "
                + "summary: 무엇을·누구에게·얼마) 로 사용자 승인을 받고 다시 눌러 (승인은 5분 안에 한 번). "
                + "/ Assistant guard: this looks like a \(kind.rawValue) action; call assistant_confirm first, then click again."
        }
    }

    // MARK: assistant_confirm

    enum ConfirmPlan: Equatable {
        case grant(Kind)
        case ask(Kind)
        case refuse(String)
    }

    /// Pure: what assistant_confirm does for `kind` under `config`.
    static func confirmPlan(kind raw: String, config: Config) -> ConfirmPlan {
        guard let kind = Kind(rawValue: raw.trimmingCharacters(in: .whitespaces).lowercased()) else {
            return .refuse("kind 는 \(Kind.allCases.map(\.rawValue).joined(separator: ", ")) 중 하나야")
        }
        switch config.mode(kind) {
        case .off: return .refuse(refusalMessage(kind: kind, mode: .off))
        case .auto: return .grant(kind)
        case .ask: return .ask(kind)
        }
    }

    /// Pure: a messenger reply that clearly means no.
    static func isNo(_ text: String) -> Bool {
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        return ["아니", "아니요", "아뇨", "아니오", "ㄴㄴ", "ㄴ", "안돼", "안 돼", "싫어", "거절", "거부", "no", "n", "nope", "deny"].contains(word)
    }

    /// Pure: a messenger reply that means yes.
    static func isYes(_ text: String) -> Bool {
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["예", "네", "응", "ㅇㅇ", "ㅇ", "좋아", "승인", "허락", "yes", "y", "ok", "okay"].contains(word)
    }

    // MARK: Instructions

    /// Pure: the guidance appended to the MCP server instructions. Every pane gets it; only assistant panes act on it.
    static func instructions(config: Config, callHook: String?) -> String {
        let phone = callHook.map {
            "Phone: after assistant_confirm(call), run `\($0) <number> <message>` (the user's own call hook). "
        } ?? "Phone: Floaterm has no built-in calling; after assistant_confirm(call) open a tel:<number> link "
            + "by clicking one on a page (the pane browser hands tel: links to macOS: FaceTime / iPhone), "
            + "or give the number to the user. "
        return " If your pane role is assistant (비서 칸; panes_list shows the role): you run the user's errands "
            + "(log in, sign up, buy, send mail/DMs, post on social media, tidy mail, calls). Modes from ~/\(configFile): "
            + "\(config.summary). Before any action whose kind is ask, call assistant_confirm(kind, summary) with what, "
            + "to whom and how much, and go on only after it grants; off means don't do it, hand it to the user. "
            + "Floaterm refuses guarded clicks (결제·구매·Pay·Buy, 보내기·Send, 게시·Post, 가입·Sign up, 전화·Call, 삭제·Delete) "
            + "in assistant panes without that approval, refuses targets it cannot read, and refuses browser_eval there. 비서 칸: before 돈·보내기·게시·가입·전화·삭제, call assistant_confirm 先. "
            + "Never store or type card numbers: use the payment method saved on the site, or hand over to the user. "
            + "Passwords only via browser_fill_secret; 2FA codes and CAPTCHAs via browser_ask_owner. "
            + "Mail tidying only reads, labels and archives (deleting is the delete kind). " + phone
    }
}
