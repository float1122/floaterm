import AppKit
import Foundation
import OSLog

/// The HTTP layer, so tests never reach Telegram. Completion may run on any thread.
protocol FloatOwnerBotTransport: AnyObject {
    func perform(_ request: URLRequest, completion: @escaping (Result<(Data, Int), Error>) -> Void)
}

/// URLSession without cache, cookies or redirects, refusing anything but https to api.telegram.org.
final class FloatURLSessionBotTransport: NSObject, FloatOwnerBotTransport, URLSessionTaskDelegate {
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 45
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func perform(_ request: URLRequest, completion: @escaping (Result<(Data, Int), Error>) -> Void) {
        guard let url = request.url, url.scheme == "https", url.host == FloatTelegramRequest.host else {
            return completion(.failure(URLError(.unsupportedURL)))
        }
        session.dataTask(with: request) { data, response, error in
            if let error { return completion(.failure(error)) }
            completion(.success((data ?? Data(), (response as? HTTPURLResponse)?.statusCode ?? 0)))
        }.resume()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// The Bot API calls FloatTerm makes. The token stays inside the request URL.
struct FloatTelegramBotClient {
    let token: String
    let transport: FloatOwnerBotTransport

    static let pollSeconds = 25

    func getMe(_ done: @escaping (Result<FloatTelegram.User, FloatOwnerBotError>) -> Void) {
        call(FloatTelegramRequest.make(token: token, method: "getMe", fields: [:], timeout: 20), done)
    }

    func sendMessage(chatID: Int64, text: String, replyTo: Int? = nil, silent: Bool = false,
                     _ done: @escaping (Result<FloatTelegram.Sent, FloatOwnerBotError>) -> Void) {
        var fields: [String: Any] = ["chat_id": chatID, "text": String(text.prefix(4000))]
        if silent { fields["disable_notification"] = true }
        if let replyTo { fields["reply_parameters"] = ["message_id": replyTo, "allow_sending_without_reply": true] }
        call(FloatTelegramRequest.make(token: token, method: "sendMessage", fields: fields, timeout: 30), done)
    }

    func sendPhoto(chatID: Int64, caption: String, png: Data, _ done: @escaping (Result<FloatTelegram.Sent, FloatOwnerBotError>) -> Void) {
        call(FloatTelegramRequest.photo(token: token, chatID: chatID, caption: caption, png: png), done)
    }

    func getUpdates(offset: Int64?, _ done: @escaping (Result<[FloatTelegram.Update], FloatOwnerBotError>) -> Void) {
        var fields: [String: Any] = ["timeout": Self.pollSeconds, "allowed_updates": ["message", "edited_message"]]
        if let offset { fields["offset"] = offset }
        call(FloatTelegramRequest.make(token: token, method: "getUpdates", fields: fields, timeout: TimeInterval(Self.pollSeconds + 15)), done)
    }

    private func call<T: Decodable>(_ request: URLRequest?, _ done: @escaping (Result<T, FloatOwnerBotError>) -> Void) {
        guard let request else { return done(.failure(.badToken)) }
        let token = token
        transport.perform(request) { result in
            switch result {
            case .success(let (data, status)):
                done(FloatTelegram.decode(T.self, data: data, status: status))
            case .failure(let error):
                done(.failure(.network(FloatOwnerBotText.redact(error.localizedDescription, token: token))))
            }
        }
    }
}

/// The bot token and the owner's chat id. Readable only by FloatTerm.
protocol FloatOwnerBotSecrets: AnyObject {
    func token() -> String?
    func setToken(_ token: String) -> Bool
    func ownerChatID() -> Int64?
    func setOwnerChatID(_ id: Int64) -> Bool
    func clear()
}

/// Both values in self-only login Keychain items (FloatKeychainSecretStore), never on disk elsewhere.
final class FloatKeychainOwnerBotSecrets: FloatOwnerBotSecrets {
    static let defaultService = "do.float.term.owner-bot"
    static let tokenAccount = "bot-token"
    static let chatAccount = "owner-chat"
    private static let logger = Logger(subsystem: "do.float.term", category: "owner-bot")

    private let tokenItem: FloatKeychainSecretStore
    private let chatItem: FloatKeychainSecretStore

    init(service: String = defaultService) {
        tokenItem = FloatKeychainSecretStore(service: service, account: Self.tokenAccount, label: "Floaterm owner bot token")
        chatItem = FloatKeychainSecretStore(service: service, account: Self.chatAccount, label: "Floaterm owner chat")
    }

    func token() -> String? {
        guard let text = read(tokenItem), FloatTelegramRequest.isValidToken(text) else { return nil }
        return text
    }

    func setToken(_ token: String) -> Bool {
        guard FloatTelegramRequest.isValidToken(token) else { return false }
        return tokenItem.replace(with: Data(token.utf8)) == .added
    }

    func ownerChatID() -> Int64? {
        read(chatItem).flatMap { Int64($0) }
    }

    func setOwnerChatID(_ id: Int64) -> Bool {
        chatItem.replace(with: Data(String(id).utf8)) == .added
    }

    func clear() {
        tokenItem.delete()
        chatItem.delete()
    }

    private func read(_ item: FloatKeychainSecretStore) -> String? {
        switch item.trustedRead() {
        case .found(let data): return String(data: data, encoding: .utf8)
        case .missing: return nil
        case .failed(let status):
            Self.logger.error("owner bot item \(item.account, privacy: .public) unreadable or not FloatTerm's own (status \(status, privacy: .public)); disconnect and connect again")
            return nil
        }
    }
}

/// FloatTerm's own Telegram bot for owner questions: sends each question to the registered owner
/// and long-polls getUpdates while questions are open (or while registering), accepting only the
/// owner's private replies to those questions (FloatOwnerBotFilter). Idle, it makes no requests.
/// Main thread only.
final class FloatOwnerBot: ObservableObject {
    enum State: Equatable {
        case off
        case checking
        case waitingForStart(bot: String?, code: String)
        case connected(bot: String?)
        case failed(String)
    }

    typealias ConfirmOwner = (_ user: FloatTelegram.User, _ answer: @escaping (Bool) -> Void) -> Void
    /// One event for the feed (type, fields). Fields carry kinds and ids only, never message text.
    typealias Event = (_ type: String, _ fields: [String: Any]) -> Void

    static let shared = FloatOwnerBot(secrets: FloatKeychainOwnerBotSecrets(), transport: FloatURLSessionBotTransport(),
                                      confirmOwner: { FloatOwnerBot.confirmInApp($0, $1) }, link: .shared)

    private static let logger = Logger(subsystem: "do.float.term", category: "owner-bot")
    static let maxBackoff: TimeInterval = 60

    @Published private(set) var state: State = .off
    private(set) var isPolling = false

    private let secrets: FloatOwnerBotSecrets
    private let transport: FloatOwnerBotTransport
    private let confirmOwner: ConfirmOwner
    private let pollGap: TimeInterval
    private let now: () -> Date
    private let makeCode: () -> String
    private let event: Event
    /// The external connection; when it is active, questions go through it and the built-in bot
    /// does not poll (one reader at a time).
    let link: FloatOwnerLink?

    private var loaded = false
    private var config: (token: String, chat: Int64)?
    private var botName: String?
    private var registration: (token: String, info: FloatOwnerBotRegistration, declined: Set<Int64>, asking: Bool)?
    private var pending = FloatOwnerBotPending()
    private var handlers: [UUID: (String) -> Void] = [:]
    /// The asker's reading of a reply; an unclear one keeps the question open.
    private var checks: [UUID: (String) -> FloatOwnerReplyCheck] = [:]
    /// Told when an open question is dropped without an answer (reconnect, disconnect, link change).
    private var lostHandlers: [UUID: (String) -> Void] = [:]
    private var closed = FloatOwnerBotClosed()
    private var noticeLimit = FloatOwnerBotNoticeLimit()
    /// Notices have their own send budget, so they never starve the questions.
    private var noticeRate = FloatOwnerBotRateLimit(limit: 10, window: 60)
    /// Bumped by each connect, so a stale getMe answer is dropped.
    private var connectAttempt = 0
    private var cancelled: Set<UUID> = []
    private var inFlight: Set<UUID> = []
    private var offset: Int64?
    private var backoff: TimeInterval = 0
    private var rateLimit = FloatOwnerBotRateLimit(limit: 20, window: 60)
    /// Bumped on connect/disconnect so answers to older requests are dropped.
    private var generation = 0

    init(secrets: FloatOwnerBotSecrets, transport: FloatOwnerBotTransport, confirmOwner: @escaping ConfirmOwner,
         pollGap: TimeInterval = 0.5, now: @escaping () -> Date = Date.init,
         makeCode: @escaping () -> String = FloatOwnerBotRegistration.makeCode, link: FloatOwnerLink? = nil,
         event: @escaping Event = { FloatEvents.record($0, paneID: "", fields: $1) }) {
        self.secrets = secrets
        self.transport = transport
        self.confirmOwner = confirmOwner
        self.pollGap = pollGap
        self.now = now
        self.makeCode = makeCode
        self.link = link
        self.event = event
    }

    var usesLink: Bool { link?.isActive ?? false }

    var isConfigured: Bool { usesLink || loadConfig() != nil }

    /// Settings saved a new connection mode: the external link starts over, and when it is active
    /// the built-in bot stops polling and forgets its open questions.
    func linkChanged() {
        link?.reload()
        guard usesLink else { return }
        generation += 1
        stopAll(reason: "link_changed")
    }

    private func loadConfig() -> (token: String, chat: Int64)? {
        if !loaded {
            loaded = true
            if let token = secrets.token(), let chat = secrets.ownerChatID() { config = (token, chat) }
            if config != nil, state == .off { state = .connected(bot: botName) }
        }
        return config
    }

    private func client(_ token: String) -> FloatTelegramBotClient {
        FloatTelegramBotClient(token: token, transport: transport)
    }

    /// Re-reads the Keychain state and the bot's name (for the settings window).
    func refresh() {
        guard registration == nil else { return }
        loaded = false
        config = nil
        guard let config = loadConfig() else {
            if case .failed = state { return }
            state = .off
            return
        }
        state = .connected(bot: botName)
        let gen = generation
        client(config.token).getMe { result in
            DispatchQueue.main.async {
                guard gen == self.generation, case .success(let user) = result else { return }
                self.botName = user.username
                if case .connected = self.state { self.state = .connected(bot: user.username) }
            }
        }
    }

    // MARK: Asking

    /// Sends `text` (with `photo` as a PNG when given) to the owner. `sent` reports the send;
    /// `reply` gets the owner's reply text once, at most `timeout` seconds later. nil when no bot
    /// is configured (nothing is sent).
    func ask(text: String, photo: Data?, timeout: TimeInterval,
             sent: @escaping (Result<Void, FloatOwnerBotError>) -> Void, reply: @escaping (String) -> Void) -> UUID? {
        askReply(text: text, photo: photo, timeout: timeout, sent: sent, reply: { reply($0.text) })
    }

    /// `ask`, telling whether the reply came over the external link (FloatOwnerLink) or the
    /// built-in bot. The external link sends text only (no photo). `check` reads each reply first:
    /// `retry` keeps the question open and tells the owner why. `lost(reason)` runs when the open
    /// question is dropped without an answer (reconnect, disconnect, link change), so the asker
    /// can fail or ask again instead of waiting in silence.
    func askReply(text: String, photo: Data?, timeout: TimeInterval, silent: Bool = false,
                  check: ((String) -> FloatOwnerReplyCheck)? = nil,
                  sent: @escaping (Result<Void, FloatOwnerBotError>) -> Void,
                  reply: @escaping (FloatOwnerReply) -> Void,
                  lost: ((String) -> Void)? = nil) -> UUID? {
        if let link, link.isActive {
            return link.ask(text: text, timeout: timeout, check: check, sent: sent,
                            reply: { reply(FloatOwnerReply(text: $0, viaLink: true)) }, lost: lost)
        }
        guard let config = loadConfig() else { return nil }
        let id = UUID()
        guard rateLimit.allow(now: now()) else {
            DispatchQueue.main.async { sent(.failure(.rateLimitedLocally)) }
            return id
        }
        let gen = generation
        inFlight.insert(id)
        let done: (Result<FloatTelegram.Sent, FloatOwnerBotError>) -> Void = { result in
            DispatchQueue.main.async {
                guard gen == self.generation else { return sent(.failure(.notConfigured)) }
                self.inFlight.remove(id)
                switch result {
                case .success(let message):
                    if self.cancelled.remove(id) == nil {
                        self.pending.add(ask: id, messageIDs: [message.messageID], until: self.now().addingTimeInterval(timeout))
                        self.handlers[id] = { reply(FloatOwnerReply(text: $0, viaLink: false)) }
                        if let check { self.checks[id] = check }
                        if let lost { self.lostHandlers[id] = lost }
                        self.startPolling()
                    }
                    sent(.success(()))
                case .failure(let error):
                    self.cancelled.remove(id)
                    if case .rateLimited(let seconds) = error {
                        self.rateLimit.block(until: self.now().addingTimeInterval(TimeInterval(seconds)))
                    }
                    Self.logger.error("owner bot send failed: \(FloatOwnerBotText.describe(error), privacy: .public)")
                    sent(.failure(error))
                }
            }
        }
        if let photo {
            client(config.token).sendPhoto(chatID: config.chat, caption: text, png: photo, done)
        } else {
            client(config.token).sendMessage(chatID: config.chat, text: text, silent: silent, done)
        }
        return id
    }

    /// The question was answered elsewhere (or dropped): a later bot reply is not delivered, and
    /// the owner hears why (`reason`: `.closed`, or `.expired` when its time ran out).
    func cancel(_ id: UUID, reason: FloatOwnerBotMiss = .closed) {
        link?.cancel(id)
        closed.close(pending.messageIDs(of: id), reason: reason, now: now())
        pending.cancel(ask: id)
        forget(id)
        if inFlight.contains(id) { cancelled.insert(id) }
    }

    /// Why a question message no longer takes answers (nil when unknown or still open).
    func closedReason(for messageID: Int) -> FloatOwnerBotMiss? {
        closed.reason(for: messageID, now: now())
    }

    private func forget(_ id: UUID) {
        handlers[id] = nil
        checks[id] = nil
        lostHandlers[id] = nil
    }

    // MARK: Connecting

    /// Checks the token with getMe, stores it, and waits for the owner's /start.
    func connect(token raw: String) {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FloatTelegramRequest.isValidToken(token) else {
            state = .failed(FloatOwnerBotText.describe(.badToken))
            return
        }
        // Open questions keep going on the current bot until the new token checks out.
        connectAttempt += 1
        let attempt = connectAttempt
        let gen = generation
        state = .checking
        client(token).getMe { result in
            DispatchQueue.main.async {
                guard attempt == self.connectAttempt, gen == self.generation else { return }
                switch result {
                case .success(let user) where user.isBot:
                    self.generation += 1
                    self.stopAll(reason: "reconnect")
                    self.secrets.clear()
                    guard self.secrets.setToken(token) else {
                        self.state = .failed("키체인에 토큰을 저장하지 못했어 / Could not store the token in the Keychain")
                        return
                    }
                    self.loaded = true
                    self.config = nil
                    self.botName = user.username
                    let info = FloatOwnerBotRegistration(code: self.makeCode(), startedAt: self.now())
                    self.registration = (token, info, [], false)
                    self.state = .waitingForStart(bot: user.username, code: info.code)
                    self.startPolling()
                case .success:
                    self.state = .failed(FloatOwnerBotText.describe(.invalidResponse))
                case .failure(let error):
                    self.state = .failed(FloatOwnerBotText.describe(error))
                }
            }
        }
    }

    /// Forgets the token and the owner; questions go to the app only.
    func disconnect() {
        generation += 1
        stopAll(reason: "disconnect")
        secrets.clear()
        loaded = true
        config = nil
        botName = nil
        state = .off
    }

    /// Forgets every open question. Their askers are told (`lost`), never left waiting in silence.
    private func stopAll(reason: String) {
        let dropped = pending.asksOpen.compactMap { id in lostHandlers[id].map { (id, $0) } }
        for id in pending.asksOpen {
            // A late reply to a dropped question hears it was closed.
            closed.close(pending.messageIDs(of: id), reason: .closed, now: now())
            Self.logger.notice("owner bot question dropped (\(reason, privacy: .public)) for message \(self.pending.messageIDs(of: id).first ?? 0, privacy: .public)")
        }
        registration = nil
        pending = FloatOwnerBotPending()
        handlers = [:]
        checks = [:]
        lostHandlers = [:]
        cancelled = []
        inFlight = []
        offset = nil
        backoff = 0
        isPolling = false
        for (_, lost) in dropped { DispatchQueue.main.async { lost(reason) } }
    }

    private func finishRegistration(_ user: FloatTelegram.User, yes: Bool, gen: Int) {
        guard gen == generation, var registration else { return }
        registration.asking = false
        guard yes else {
            registration.declined.insert(user.id)
            self.registration = registration
            return startPolling()
        }
        guard secrets.setOwnerChatID(user.id) else {
            self.registration = nil
            state = .failed("키체인에 오너 정보를 저장하지 못했어 / Could not store the owner in the Keychain")
            return
        }
        self.registration = nil
        config = (registration.token, user.id)
        state = .connected(bot: botName)
        Self.logger.notice("owner bot connected")
        client(registration.token).sendMessage(chatID: user.id, text: "Floaterm에 연결됐어요. 질문이 오면 그 메시지에 답장(reply)으로 답해 주세요. / Connected to Floaterm. Answer a question by replying to it.") { _ in }
    }

    // MARK: Polling

    private var needsPolling: Bool { registration.map { !$0.asking } ?? !pending.isEmpty }
    private var activeToken: String? { registration?.token ?? config?.token }

    private func startPolling() {
        guard !isPolling, needsPolling else { return }
        isPolling = true
        poll()
    }

    private func poll() {
        let before = pending
        for id in pending.expire(now: now()) {
            closed.close(before.messageIDs(of: id), reason: .expired, now: now())
            forget(id)
        }
        if let registration, registration.info.isExpired(now: now()) { expireRegistration() }
        guard needsPolling, let token = activeToken else {
            isPolling = false
            return
        }
        let gen = generation
        client(token).getUpdates(offset: offset) { result in
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                switch result {
                case .success(let updates):
                    self.backoff = 0
                    self.handle(updates, gen: gen)
                    self.schedule(self.pollGap, gen: gen)
                case .failure(let error):
                    self.backoff = min(max(self.backoff * 2, 2), Self.maxBackoff)
                    if case .rateLimited(let seconds) = error { self.backoff = max(self.backoff, TimeInterval(seconds)) }
                    Self.logger.error("owner bot poll failed: \(FloatOwnerBotText.describe(error), privacy: .public)")
                    if error == .unauthorized || error == .conflict { self.state = .failed(FloatOwnerBotText.describe(error)) }
                    self.schedule(self.backoff, gen: gen)
                }
            }
        }
    }

    private func schedule(_ delay: TimeInterval, gen: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard gen == self.generation else { return }
            self.poll()
        }
    }

    private func handle(_ updates: [FloatTelegram.Update], gen: Int) {
        if registration != nil { return handleRegistration(updates, gen: gen) }
        offset = FloatOwnerBotOffset.next(after: offset, updates: updates)
        if case .failed = state, config != nil { state = .connected(bot: botName) }
        guard let owner = config?.chat else { return }
        let time = now()
        for update in updates {
            switch FloatOwnerBotFilter.verdict(in: update, ownerID: owner, pending: pending.messageIDs,
                                               closed: { self.closed.reason(for: $0, now: time) }) {
            case .ignore:
                continue
            case .missed(let missed):
                notMatched(missed, owner: owner)
            case .answer(let answer, let messageID):
                guard let ask = pending.ask(for: answer.questionMessageID) else { continue }
                if let check = checks[ask] {
                    switch check(answer.text) {
                    case .accept: break
                    case .retry(let hint):
                        notMatched(.init(kind: .unclear, question: answer.questionMessageID, messageID: messageID), owner: owner, hint: hint)
                        continue
                    case .refuse(let reason):
                        notMatched(.init(kind: .refused, question: answer.questionMessageID, messageID: messageID), owner: owner, hint: reason)
                        continue
                    }
                }
                closed.close(pending.messageIDs(of: ask), reason: .answered, now: time)
                _ = pending.resolve(messageID: answer.questionMessageID)
                let handler = handlers.removeValue(forKey: ask)
                forget(ask)
                Self.logger.notice("owner bot reply accepted for message \(answer.questionMessageID, privacy: .public)")
                handler?(answer.text)
            }
        }
    }

    /// An owner message that was not taken as an answer: logged, recorded (kind and question id,
    /// never the text), and the owner is told on Telegram why and how to resend (rate limited).
    private func notMatched(_ missed: FloatOwnerBotMissed, owner: Int64, hint: String? = nil) {
        let fresh = noticeLimit.allow(missed, now: now())
        let notify = fresh && noticeRate.allow(now: now())
        if fresh && !notify { noticeLimit.undo(missed) }
        Self.logger.notice("owner bot reply not accepted: \(missed.kind.rawValue, privacy: .public) question \(missed.question ?? 0, privacy: .public) notified \(notify, privacy: .public)")
        var fields: [String: Any] = ["kind": missed.kind.rawValue, "notified": notify, "via": "bot"]
        if let question = missed.question { fields["question"] = question }
        event("owner_reply_not_accepted", fields)
        guard notify, let token = config?.token else { return }
        let gen = generation
        client(token).sendMessage(chatID: owner, text: FloatOwnerBotText.notice(missed.kind, hint: hint), replyTo: missed.messageID) { result in
            guard case .failure(let error) = result else { return }
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                if case .rateLimited(let seconds) = error {
                    let until = self.now().addingTimeInterval(TimeInterval(seconds))
                    self.rateLimit.block(until: until)
                    self.noticeRate.block(until: until)
                }
                Self.logger.error("owner bot notice failed: \(FloatOwnerBotText.describe(error), privacy: .public)")
                self.event("owner_notice_failed", ["kind": missed.kind.rawValue, "question": missed.question ?? 0, "via": "bot"])
            }
        }
    }

    /// The owner did not send the code in time: forget the token, ask to connect again.
    private func expireRegistration() {
        generation += 1
        stopAll(reason: "registration_expired")
        secrets.clear()
        loaded = true
        config = nil
        state = .failed("등록 코드가 만료됐어요(10분). 다시 연결해 주세요 / The registration code expired (10 minutes). Connect again.")
        Self.logger.notice("owner bot registration expired")
    }

    /// Stops at the first new /start sender and asks the owner in the app; later updates are read
    /// again after the answer (the offset only moves past what was looked at).
    private func handleRegistration(_ updates: [FloatTelegram.Update], gen: Int) {
        for update in updates.sorted(by: { $0.updateID < $1.updateID }) {
            offset = FloatOwnerBotOffset.next(after: offset, updates: [update])
            guard var registration, let user = registration.info.sender(in: update, now: now()),
                  !registration.declined.contains(user.id) else { continue }
            registration.asking = true
            self.registration = registration
            confirmOwner(user) { yes in self.finishRegistration(user, yes: yes, gen: gen) }
            return
        }
    }

    /// The confirm window's buttons: Return answers No; Yes has no key.
    static let confirmButtons = FloatSafeAlert.buttons(safe: "아니에요 / No", others: ["맞아요 / Yes"])

    static func isConfirmed(_ response: NSApplication.ModalResponse) -> Bool {
        response == .alertSecondButtonReturn
    }

    /// The in-app question that binds the owner: the sender's name and id, yes or no. It does not
    /// take focus from other apps, and its buttons wait a moment before they can be pressed.
    static func confirmInApp(_ user: FloatTelegram.User, modal: FloatSafeAlert.Modal? = nil,
                             _ answer: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = "이 계정이 맞아요? / Is this you?"
        let name = [user.firstName, user.lastName].compactMap { $0 }.joined(separator: " ")
        let handle = user.username.map { " (@\($0))" } ?? ""
        alert.informativeText = "\(String(name.prefix(80)))\(String(handle.prefix(40)))\nTelegram ID \(user.id)\n\n"
            + "이 계정이 오너 질문을 받고 답해요. 본인이 아니면 「아니에요」를 누르세요. / This account will receive and answer owner questions."
        alert.alertStyle = .warning
        FloatSafeAlert.add(confirmButtons, to: alert)
        // Binding the owner account is owner-only: a synthetic click on 「맞아요」 counts only after Touch ID
        // or the Mac password.
        let gated: (Bool) -> Void = { yes in
            FloatOwnerPresenceGate.confirm(yes, reason: "오너 텔레그램 계정을 연결하려면 본인 확인이 필요해", done: answer)
        }
        if modal == nil, let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window) { gated(isConfirmed($0)) }
            FloatSafeAlert.arm(alert)
        } else {
            (modal ?? .init()).runLater(alert) { gated(isConfirmed($0)) }
        }
    }
}
