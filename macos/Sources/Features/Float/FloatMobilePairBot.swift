import Foundation
import OSLog

/// The owner-bot way to approve a phone pairing. While a pairing waits, Floaterm's own Telegram bot asks the
/// owner for the six digits on the phone; only the owner's reply to that exact question, in the owner's private
/// chat (`FloatOwnerBotFilter`), reaches `ownerConfirm`. Nothing here is reachable from a pane, a tool or the
/// local API, and the external link (`FloatOwnerLink`, an inbox another program writes) is never used: while
/// it is active no question is sent and the settings tab's 「같아」 is the only way. Main thread only.
final class FloatMobilePairBot {
    static let shared = FloatMobilePairBot(server: .shared, bot: .shared)

    private static let logger = Logger(subsystem: "do.float.term", category: "mobile")

    private let server: FloatMobileServer
    private let bot: FloatOwnerBot
    private let now: () -> Date
    private var observer: NSObjectProtocol?
    /// The open bot question: which pairing it is for.
    private(set) var asked: (pairing: String, id: UUID)?
    /// Pairings already asked about once (a dropped question is not sent again).
    private var askedPairings: Set<String> = []

    init(server: FloatMobileServer, bot: FloatOwnerBot, now: @escaping () -> Date = Date.init) {
        self.server = server
        self.bot = bot
        self.now = now
    }

    func start() {
        // The unit-test host never reads the real Keychain items of the shared bot.
        guard observer == nil, !(FloatTerm.isUnitTestHost && bot === FloatOwnerBot.shared) else { return }
        observer = NotificationCenter.default.addObserver(forName: FloatMobileServer.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.sync()
        }
        sync()
    }

    /// The six digits of a reply ("123456", "123 456", "123-456"), else nil. Pure.
    static func digits(_ text: String) -> String? {
        let kept = text.trimmingCharacters(in: .whitespacesAndNewlines).filter { $0 != " " && $0 != "-" }
        guard kept.count == 6, kept.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return kept
    }

    /// The question text: the phone-chosen name plus where the request came from (Tailscale node name, OS, IP;
    /// `source` from `PendingInfo.source`). Never the six digits.
    static func question(deviceName: String, source: String) -> String {
        "폰 연결 확인 / Phone pairing\n"
            + "기기 이름: \(FloatMobileTools.controllerSafeName(deviceName))\n"
            + "요청한 기기 (Tailscale) / From: \(source)\n"
            + "내 폰이 아니면 답하지 마 / If this is not your phone, do not reply.\n"
            + "폰 화면에 뜬 숫자 6자리를 이 메시지에 답장으로 보내줘. 지금 폰을 직접 연결하는 중이 아니면 답하지 마\n"
            + "Reply to this message with the 6 digits shown on the phone. If you are not pairing a phone right now, do not reply."
    }

    static let notDigitsHint = "폰 화면의 숫자 6자리만 답장으로 보내줘"

    static func wrongHint(left: Int) -> String {
        "숫자가 달라. 폰 화면의 6자리를 다시 답장으로 보내줘 (\(left)번 더 틀리면 이 연결 요청은 버려져)"
    }

    /// What one owner reply does to `pairing`. The code is compared by the server (constant time), never logged.
    static func check(_ text: String, pairing: String, server: FloatMobileServer) -> FloatOwnerReplyCheck {
        guard let code = digits(text) else { return .retry(notDigitsHint) }
        switch server.ownerConfirm(pairing: pairing, code: code) {
        case .approved, .discarded, .notFound:
            return .accept
        case .wrongCode(let left):
            return .retry(wrongHint(left: left))
        }
    }

    /// Asks about a new waiting pairing; drops the question once that pairing is answered, gone or replaced.
    func sync() {
        let waiting = server.pendingPairings().first
        if let current = asked, waiting?.pairing != current.pairing || waiting?.ownerSaysSame != nil {
            bot.cancel(current.id)
            asked = nil
        }
        guard asked == nil, let waiting, waiting.ownerSaysSame == nil, !askedPairings.contains(waiting.pairing) else { return }
        // The external link is another program's inbox: it never carries the digits.
        guard !bot.usesLink, bot.isConfigured else { return }
        let timeout = waiting.expiresAt.timeIntervalSince(now())
        guard timeout > 1 else { return }
        let pairing = waiting.pairing
        let server = server
        askedPairings.insert(pairing)
        let id = bot.askReply(
            text: Self.question(deviceName: waiting.name, source: waiting.source), photo: nil, timeout: timeout,
            check: { Self.check($0, pairing: pairing, server: server) },
            sent: { result in
                if case .failure(let error) = result {
                    Self.logger.error("pairing question not sent: \(FloatOwnerBotText.describe(error), privacy: .public)")
                }
            },
            reply: { [weak self] reply in
                // `check` already answered the server; a link reply never gets here (no link question is sent).
                if reply.viaLink { Self.logger.error("pairing reply over the external link ignored") }
                if self?.asked?.pairing == pairing { self?.asked = nil }
            },
            lost: { [weak self] _ in
                if self?.asked?.pairing == pairing { self?.asked = nil }
            })
        if let id { asked = (pairing, id) }
    }
}
