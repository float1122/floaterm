import Foundation

// Pure parts of the owner bot (FloatOwnerBot): Telegram types and strict decoding, the answer
// filter, the update offset, pending-question bookkeeping, channel choice, send rate limit, the
// request builder and every text that can reach a pane. Nothing here touches the network or the
// Keychain; all of it is tested.

/// Telegram Bot API types, only the fields FloatTerm reads.
enum FloatTelegram {
    /// Bodies larger than this are refused before parsing (getUpdates returns at most 100 updates).
    static let maxResponseBytes = 2 * 1024 * 1024

    struct User: Decodable, Equatable {
        let id: Int64
        let isBot: Bool
        let firstName: String
        let lastName: String?
        let username: String?

        enum CodingKeys: String, CodingKey {
            case id, username
            case isBot = "is_bot"
            case firstName = "first_name"
            case lastName = "last_name"
        }
    }

    struct Chat: Decodable, Equatable {
        let id: Int64
        let type: String
    }

    struct MessageRef: Decodable, Equatable {
        let messageID: Int
        enum CodingKeys: String, CodingKey { case messageID = "message_id" }
    }

    struct Message: Decodable, Equatable {
        let messageID: Int
        let from: User?
        let chat: Chat
        let text: String?
        let replyTo: MessageRef?

        enum CodingKeys: String, CodingKey {
            case from, chat, text
            case messageID = "message_id"
            case replyTo = "reply_to_message"
        }
    }

    /// One update. `update_id` is required; a `message` of an unexpected shape is dropped (nil) so
    /// the update still moves the offset. Edited messages, channel posts and the rest are never read.
    struct Update: Decodable, Equatable {
        let updateID: Int64
        let message: Message?

        enum CodingKeys: String, CodingKey {
            case updateID = "update_id"
            case message
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            updateID = try container.decode(Int64.self, forKey: .updateID)
            message = (try? container.decodeIfPresent(Message.self, forKey: .message)) ?? nil
        }
    }

    struct Sent: Decodable, Equatable {
        let messageID: Int
        enum CodingKeys: String, CodingKey { case messageID = "message_id" }
    }

    private struct Envelope<T: Decodable>: Decodable {
        let ok: Bool
        let result: T
    }

    private struct ErrorEnvelope: Decodable {
        struct Parameters: Decodable {
            let retryAfter: Int?
            enum CodingKeys: String, CodingKey { case retryAfter = "retry_after" }
        }
        let ok: Bool
        let errorCode: Int?
        let description: String?
        let parameters: Parameters?
        enum CodingKeys: String, CodingKey {
            case ok, description, parameters
            case errorCode = "error_code"
        }
    }

    /// Strict: the body must be a Bot API envelope with `ok: true` and a `result` of type `T`.
    static func decode<T: Decodable>(_ type: T.Type, data: Data, status: Int) -> Result<T, FloatOwnerBotError> {
        guard data.count <= maxResponseBytes else { return .failure(.invalidResponse) }
        let decoder = JSONDecoder()
        guard let head = try? decoder.decode(ErrorEnvelope.self, from: data) else { return .failure(.invalidResponse) }
        guard head.ok, status == 200 else {
            let code = head.errorCode ?? status
            switch code {
            case 429: return .failure(.rateLimited(retryAfter: max(1, head.parameters?.retryAfter ?? 5)))
            case 409: return .failure(.conflict)
            case 401, 404: return .failure(.unauthorized)
            default: return .failure(.http(code, String((head.description ?? "").prefix(200))))
            }
        }
        guard let envelope = try? decoder.decode(Envelope<T>.self, from: data) else { return .failure(.invalidResponse) }
        return .success(envelope.result)
    }
}

enum FloatOwnerBotError: Error, Equatable {
    case notConfigured
    case badToken
    case unauthorized
    /// Another program polls the same bot, or the bot has a webhook.
    case conflict
    case rateLimited(retryAfter: Int)
    case rateLimitedLocally
    case http(Int, String)
    case network(String)
    case invalidResponse
    /// The external connection's send command failed (FloatOwnerLink).
    case link(FloatOwnerLinkError)
}

/// An owner's reply and whether it came over the external link (FloatOwnerLink).
struct FloatOwnerReply: Equatable {
    let text: String
    let viaLink: Bool
}

struct FloatOwnerBotAnswer: Equatable {
    let questionMessageID: Int
    let text: String
}

/// Which updates count.
enum FloatOwnerBotFilter {
    /// Longest reply text kept (Telegram's own message limit).
    static let maxReplyLength = 4096

    /// An answer only when all hold: a new message (not edited), in a private chat with the
    /// registered owner, sent by the owner (a person), replying to one of our pending questions,
    /// with text. The text is data: trimmed and capped, never interpreted here.
    static func answer(in update: FloatTelegram.Update, ownerID: Int64, pending: Set<Int>) -> FloatOwnerBotAnswer? {
        guard let message = update.message,
              message.chat.type == "private", message.chat.id == ownerID,
              let from = message.from, from.id == ownerID, !from.isBot,
              let replyTo = message.replyTo?.messageID, pending.contains(replyTo),
              let raw = message.text else { return nil }
        let text = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxReplyLength))
        guard !text.isEmpty else { return nil }
        return FloatOwnerBotAnswer(questionMessageID: replyTo, text: text)
    }
}

/// Owner registration: the app shows a one-time code and takes only `/start <code>` sent in a
/// private chat by a person, within `lifetime` of connecting.
struct FloatOwnerBotRegistration: Equatable {
    static let lifetime: TimeInterval = 10 * 60
    static let codeLength = 8
    /// No 0/O, 1/I/L: easy to read off the screen and type.
    static let alphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")

    let code: String
    let startedAt: Date
    var expiresAt: Date { startedAt.addingTimeInterval(Self.lifetime) }

    /// A random code (the system generator is cryptographically secure on Apple platforms).
    static func makeCode() -> String {
        var generator = SystemRandomNumberGenerator()
        return String((0..<codeLength).map { _ in alphabet.randomElement(using: &generator)! })
    }

    func isExpired(now: Date) -> Bool { now >= expiresAt }

    /// The sender of `/start <code>` (or `/start@bot <code>`), else nil. Case and surrounding
    /// spaces are ignored; nothing else may follow the code.
    func sender(in update: FloatTelegram.Update, now: Date) -> FloatTelegram.User? {
        guard !isExpired(now: now), let message = update.message, message.chat.type == "private",
              let from = message.from, !from.isBot, from.id == message.chat.id,
              let words = message.text?.split(whereSeparator: { $0.isWhitespace }), words.count == 2,
              words[0] == "/start" || words[0].hasPrefix("/start@"),
              words[1].uppercased() == code.uppercased() else { return nil }
        return from
    }
}

enum FloatOwnerBotOffset {
    /// The getUpdates offset after `updates`: one past the highest update id seen, never lower than
    /// `current`. Every update counts (ignored ones too), so Telegram drops them.
    static func next(after current: Int64?, updates: [FloatTelegram.Update]) -> Int64? {
        guard let highest = updates.map(\.updateID).max() else { return current }
        return max(current ?? Int64.min, highest + 1)
    }
}

/// Questions waiting for the owner's reply, by the bot message ids that ask them.
struct FloatOwnerBotPending {
    private var asks: [UUID: (messageIDs: [Int], until: Date)] = [:]

    var isEmpty: Bool { asks.isEmpty }
    var messageIDs: Set<Int> { Set(asks.values.flatMap(\.messageIDs)) }

    mutating func add(ask: UUID, messageIDs: [Int], until: Date) {
        asks[ask] = (messageIDs, until)
    }

    /// The question `messageID` belongs to, removed (all its messages) so it is answered once.
    mutating func resolve(messageID: Int) -> UUID? {
        guard let ask = asks.first(where: { $0.value.messageIDs.contains(messageID) })?.key else { return nil }
        asks[ask] = nil
        return ask
    }

    mutating func cancel(ask: UUID) {
        asks[ask] = nil
    }

    /// Removes and returns the questions whose time is up.
    mutating func expire(now: Date) -> [UUID] {
        let done = asks.filter { $0.value.until <= now }.map(\.key)
        for ask in done { asks[ask] = nil }
        return done
    }
}

/// Where a question to the owner goes.
enum FloatOwnerChannels: String, Equatable {
    case inAppOnly = "app"
    case inAppAndBot = "app+bot"
    case botOnly = "bot"
    case none

    /// Without a bot the question stays in the app; with one it goes both ways (first answer wins).
    static func plan(botConfigured: Bool, inAppAvailable: Bool) -> FloatOwnerChannels {
        switch (botConfigured, inAppAvailable) {
        case (false, true): .inAppOnly
        case (true, true): .inAppAndBot
        case (true, false): .botOnly
        case (false, false): .none
        }
    }

    var usesBot: Bool { self == .inAppAndBot || self == .botOnly }
    var usesInApp: Bool { self == .inAppOnly || self == .inAppAndBot }
}

/// At most `limit` sends per `window` seconds, and none while Telegram asked us to wait.
struct FloatOwnerBotRateLimit {
    let limit: Int
    let window: TimeInterval
    private var stamps: [Date] = []
    private var blockedUntil: Date?

    init(limit: Int, window: TimeInterval) {
        self.limit = limit
        self.window = window
    }

    mutating func allow(now: Date) -> Bool {
        if let blockedUntil, now < blockedUntil { return false }
        let window = window
        stamps.removeAll { now.timeIntervalSince($0) >= window }
        guard stamps.count < limit else { return false }
        stamps.append(now)
        return true
    }

    mutating func block(until date: Date) {
        blockedUntil = max(blockedUntil ?? date, date)
    }
}

/// Builds Bot API requests: https to api.telegram.org only, the token only in the path.
enum FloatTelegramRequest {
    static let host = "api.telegram.org"
    static let methods: Set<String> = ["getMe", "sendMessage", "sendPhoto", "getUpdates"]
    private static let tokenPattern = try! NSRegularExpression(pattern: #"\A[0-9]{5,16}:[A-Za-z0-9_-]{30,64}\z"#)

    static func isValidToken(_ token: String) -> Bool {
        tokenPattern.firstMatch(in: token, range: NSRange(token.startIndex..., in: token)) != nil
    }

    static func url(token: String, method: String) -> URL? {
        guard isValidToken(token), methods.contains(method) else { return nil }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host
        parts.path = "/bot\(token)/\(method)"
        guard let url = parts.url, url.scheme == "https", url.host == host else { return nil }
        return url
    }

    static func make(token: String, method: String, fields: [String: Any], timeout: TimeInterval) -> URLRequest? {
        guard let url = url(token: token, method: method),
              let body = try? JSONSerialization.data(withJSONObject: fields) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    static func photo(token: String, chatID: Int64, caption: String, png: Data) -> URLRequest? {
        guard let url = url(token: token, method: "sendPhoto") else { return nil }
        let boundary = "floaterm-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("chat_id", String(chatID))
        field("caption", String(caption.prefix(1000)))
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"page.png\"\r\nContent-Type: image/png\r\n\r\n".utf8))
        body.append(png)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }
}

/// Every owner-bot text that can reach a pane, a log or the settings window. Errors pass through
/// `redact`, so a bot token never shows up in them.
enum FloatOwnerBotText {
    private static let tokenLike = try! NSRegularExpression(pattern: #"[0-9]{5,16}:[A-Za-z0-9_-]{30,}"#)

    static func redact(_ text: String, token: String?) -> String {
        var out = text
        if let token, !token.isEmpty { out = out.replacingOccurrences(of: token, with: "<bot-token>") }
        let range = NSRange(out.startIndex..., in: out)
        return tokenLike.stringByReplacingMatches(in: out, range: range, withTemplate: "<bot-token>")
    }

    static func describe(_ error: FloatOwnerBotError) -> String {
        switch error {
        case .notConfigured: "오너 봇이 연결 안 돼 있어"
        case .badToken: "봇 토큰 형식이 아니야"
        case .unauthorized: "텔레그램이 봇 토큰을 거부했어 (설정에서 다시 연결)"
        case .conflict: "다른 프로그램이 같은 봇의 업데이트를 받고 있어 (웹훅 또는 다른 폴링). 이 앱 전용 봇을 써"
        case .rateLimited(let seconds): "텔레그램 전송 한도 — \(seconds)초 뒤 다시"
        case .rateLimitedLocally: "짧은 시간에 너무 많이 보내서 이번엔 봇으로 안 보냈어"
        case .http(let code, let text): redact("텔레그램 오류 \(code) \(text)", token: nil)
        case .network(let text): redact("네트워크 오류: \(text)", token: nil)
        case .invalidResponse: "텔레그램 응답 형식이 이상해"
        case .link(let error): "외부 연결 실패: \(error.describe)"
        }
    }

    /// Where the question went, for tool results.
    static func via(_ channels: FloatOwnerChannels, botError: FloatOwnerBotError?) -> String {
        switch channels {
        case .inAppOnly: return "앱 창으로만 물었어 (오너 봇 미연결)"
        case .none: return "오너에게 물을 창이 없고 오너 봇도 연결 안 돼 있어서 묻지 못했어"
        case .inAppAndBot, .botOnly:
            let app = channels == .inAppAndBot ? "앱 창" : ""
            guard let botError else { return channels == .inAppAndBot ? "앱 창과 오너 봇으로 물었어" : "오너 봇으로 물었어" }
            let failed = "봇 전송 실패: \(describe(botError))"
            return channels == .inAppAndBot ? "\(app)으로만 물었어 (\(failed))" : "묻지 못했어 (\(failed))"
        }
    }

    static func askedPrompt(channels: FloatOwnerChannels, botError: FloatOwnerBotError?) -> String {
        let where_ = via(channels, botError: botError)
        guard channels != .none, !(channels == .botOnly && botError != nil) else { return where_ }
        return "\(where_). 오너가 답하면 Floaterm이 hash 를 다시 확인하고 눌러 (결과는 permission_answered 이벤트). 1시간 안에 답 없으면 permission_owner_expired."
    }

    static func askedPage(channels: FloatOwnerChannels, botError: FloatOwnerBotError?, width: Int, height: Int) -> String {
        let where_ = via(channels, botError: botError)
        guard channels != .none, !(channels == .botOnly && botError != nil) else { return where_ }
        return "\(where_) (\(width)x\(height) px, 격자 = 픽셀 좌표). browser_owner_reply 로 답을 기다려."
    }

    static func askedConfirm(channels: FloatOwnerChannels, botError: FloatOwnerBotError?) -> String {
        via(channels, botError: botError)
    }

    static func status(_ state: FloatOwnerBot.State) -> String {
        switch state {
        case .off: "연결 안 됨 — 질문은 앱 창으로만 와요 / Not connected: questions appear only in the app"
        case .checking: "봇 확인 중… / Checking the bot…"
        case .waitingForStart(let bot, let code):
            "텔레그램에서 \(handle(bot)) 에게 「/start \(code)」 를 10분 안에 보내 주세요 / Send \"/start \(code)\" to \(handle(bot)) in Telegram within 10 minutes"
        case .connected(let bot):
            "연결됨 \(handle(bot)) — 질문이 앱 창과 텔레그램으로 함께 가요 / Connected: questions go to the app and Telegram"
        case .failed(let message): "연결 실패 / Failed: " + redact(message, token: nil)
        }
    }

    private static func handle(_ bot: String?) -> String {
        bot.map { "@" + redact($0, token: nil) } ?? "봇 / the bot"
    }
}
