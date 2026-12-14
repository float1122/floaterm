import Foundation
import OSLog

/// Runs the owner's send command. Completion may run on any thread.
protocol FloatOwnerLinkRunner: AnyObject {
    func run(executable: String, arguments: [String], input: Data, timeout: TimeInterval, maxOutput: Int,
             completion: @escaping (Result<Data, FloatOwnerLinkError>) -> Void)
}

/// Process without a shell: an absolute executable, an argument array, the text on stdin, stderr
/// dropped, stdout capped, killed after `timeout`.
final class FloatProcessOwnerLinkRunner: FloatOwnerLinkRunner {
    /// After a kill, how long to wait for the process to go away.
    static let killGrace: TimeInterval = 2

    func run(executable: String, arguments: [String], input: Data, timeout: TimeInterval, maxOutput: Int,
             completion: @escaping (Result<Data, FloatOwnerLinkError>) -> Void) {
        guard FloatOwnerLinkConfig.isAbsolutePath(executable) else { return completion(.failure(.notAbsolute)) }
        guard FileManager.default.isExecutableFile(atPath: executable) else { return completion(.failure(.notExecutable)) }
        DispatchQueue.global(qos: .utility).async {
            completion(Self.runNow(executable, arguments, input, timeout, maxOutput))
        }
    }

    private final class Output: @unchecked Sendable {
        let lock = NSLock()
        var data = Data()
        var tooLarge = false
        var eof = false
    }

    private static func runNow(_ executable: String, _ arguments: [String], _ input: Data, _ timeout: TimeInterval,
                               _ maxOutput: Int) -> Result<Data, FloatOwnerLinkError> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let output = Output()
        let done = DispatchGroup()
        done.enter()
        done.enter()
        process.terminationHandler = { _ in done.leave() }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            output.lock.lock()
            defer { output.lock.unlock() }
            guard !output.eof else { return }
            if chunk.isEmpty {
                output.eof = true
                handle.readabilityHandler = nil
                done.leave()
            } else if output.data.count + chunk.count > maxOutput {
                output.tooLarge = true
                if process.isRunning { process.terminate() }
            } else {
                output.data.append(chunk)
            }
        }
        do { try process.run() } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            return .failure(.launchFailed)
        }
        let writer = stdin.fileHandleForWriting
        // A command that exits early must not signal Floaterm; the write just fails.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? writer.write(contentsOf: input)
        try? writer.close()
        var timedOut = false
        if done.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            if process.isRunning { process.terminate() }
            _ = done.wait(timeout: .now() + killGrace)
        }
        output.lock.lock()
        stdout.fileHandleForReading.readabilityHandler = nil
        let data = output.data, tooLarge = output.tooLarge
        output.eof = true
        output.lock.unlock()
        if tooLarge { return .failure(.outputTooLarge) }
        if timedOut { return .failure(.timedOut) }
        guard !process.isRunning else { return .failure(.timedOut) }
        guard process.terminationStatus == 0 else { return .failure(.exit(process.terminationStatus)) }
        return .success(data)
    }
}

/// The owner bot's external connection (Settings ▸ 오너 봇 ▸ 외부 연결): questions go out through
/// the owner's send command and answers come from their inbox JSONL, read only while a question
/// is open. Texts are never logged. Main thread only.
final class FloatOwnerLink {
    typealias Log = (String) -> Void

    static let sendTimeout: TimeInterval = 15
    static let maxText = 4000
    static let removeKeyboardText = "답을 받았어요 / Answer received"

    private static let logger = Logger(subsystem: "do.float.term", category: "owner-bot")
    static let shared = FloatOwnerLink(
        config: { FloatTerm.isUnitTestHost ? nil : FloatOwnerLinkStore.activeConfig(.ownerLink) },
        runner: FloatProcessOwnerLinkRunner())

    private let configProvider: () -> FloatOwnerLinkConfig?
    private let runner: FloatOwnerLinkRunner
    private let pollInterval: TimeInterval
    private let now: () -> Date
    private let log: Log

    private var tail: FloatOwnerLinkTail?
    /// The last inbox refusal logged, so each one is logged once.
    private var loggedRefusal: FloatOwnerLinkTail.Refusal?
    private var pending = FloatOwnerBotPending()
    private var questionChats: [Int: String?] = [:]
    private var withButton: Set<UUID> = []
    private var handlers: [UUID: (String) -> Void] = [:]
    private var checks: [UUID: (String) -> FloatOwnerReplyCheck] = [:]
    private var lostHandlers: [UUID: (String) -> Void] = [:]
    private var noticeLimit = FloatOwnerBotNoticeLimit()
    private var noticeRate = FloatOwnerBotRateLimit(limit: 10, window: 60)
    private var cancelled: Set<UUID> = []
    private var inFlight: Set<UUID> = []
    private var rateLimit = FloatOwnerBotRateLimit(limit: 20, window: 60)
    private var generation = 0
    private(set) var isPolling = false

    init(config: @escaping () -> FloatOwnerLinkConfig?, runner: FloatOwnerLinkRunner, pollInterval: TimeInterval = 1,
         now: @escaping () -> Date = Date.init,
         log: @escaping Log = { FloatOwnerLink.logger.notice("\($0, privacy: .public)") }) {
        self.configProvider = config
        self.runner = runner
        self.pollInterval = pollInterval
        self.now = now
        self.log = log
    }

    /// The pinned external config, else nil (built-in bot, invalid, or not allowed yet).
    var config: FloatOwnerLinkConfig? {
        guard let config = configProvider(), config.mode == .external else { return nil }
        return config
    }

    var isActive: Bool { config != nil }

    /// Sends `text` through the send command. nil when the link is not active (nothing runs).
    /// `check` and `lost` work as in FloatOwnerBot.askReply.
    func ask(text: String, button: (label: String, url: String)? = nil, timeout: TimeInterval,
             check: ((String) -> FloatOwnerReplyCheck)? = nil,
             sent: @escaping (Result<Void, FloatOwnerBotError>) -> Void, reply: @escaping (String) -> Void,
             lost: ((String) -> Void)? = nil) -> UUID? {
        guard let config else { return nil }
        let id = UUID()
        guard rateLimit.allow(now: now()) else {
            DispatchQueue.main.async { sent(.failure(.rateLimitedLocally)) }
            return id
        }
        // Lines written from here on can answer; older ones never do.
        if tail?.url.path != config.inbox { tail = FloatOwnerLinkTail(url: URL(fileURLWithPath: config.inbox)) }
        let gen = generation
        inFlight.insert(id)
        let input = Data(String(text.prefix(Self.maxText)).utf8)
        runner.run(executable: config.send, arguments: config.sendArguments(button: button), input: input,
                   timeout: Self.sendTimeout, maxOutput: FloatOwnerLinkSent.maxOutputBytes) { result in
            DispatchQueue.main.async {
                guard gen == self.generation else { return sent(.failure(.notConfigured)) }
                self.inFlight.remove(id)
                switch Self.sentMessage(result) {
                case .success(let message):
                    if self.cancelled.remove(id) == nil {
                        self.pending.add(ask: id, messageIDs: [message.messageID], until: self.now().addingTimeInterval(timeout))
                        self.questionChats[message.messageID] = message.chatID
                        self.handlers[id] = reply
                        if let check { self.checks[id] = check }
                        if let lost { self.lostHandlers[id] = lost }
                        if button != nil { self.withButton.insert(id) }
                        self.startPolling()
                    }
                    self.log("owner link question sent as message \(message.messageID)")
                    sent(.success(()))
                case .failure(let error):
                    self.cancelled.remove(id)
                    self.log("owner link send failed: \(error.describe)")
                    sent(.failure(.link(error)))
                }
            }
        }
        return id
    }

    /// The send result as the question's message (pure).
    static func sentMessage(_ result: Result<Data, FloatOwnerLinkError>) -> Result<FloatOwnerLinkSent, FloatOwnerLinkError> {
        switch result {
        case .success(let data): FloatOwnerLinkSent.parse(data).map { .success($0) } ?? .failure(.badOutput)
        case .failure(let error): .failure(error)
        }
    }

    func cancel(_ id: UUID) {
        pending.cancel(ask: id)
        handlers[id] = nil
        checks[id] = nil
        lostHandlers[id] = nil
        withButton.remove(id)
        if inFlight.contains(id) { cancelled.insert(id) }
        pruneChats()
    }

    /// The config changed (Settings saved): open questions are dropped (their askers are told) and
    /// the inbox is read anew.
    func reload() {
        let dropped = pending.asksOpen.compactMap { lostHandlers[$0] }
        if !dropped.isEmpty { log("owner link dropped \(dropped.count) open question(s) on reload") }
        defer { for lost in dropped { DispatchQueue.main.async { lost("link_reloaded") } } }
        generation += 1
        tail = nil
        loggedRefusal = nil
        pending = FloatOwnerBotPending()
        questionChats = [:]
        withButton = []
        handlers = [:]
        checks = [:]
        lostHandlers = [:]
        cancelled = []
        inFlight = []
        isPolling = false
    }

    // MARK: Polling

    private func startPolling() {
        guard !isPolling, !pending.isEmpty else { return }
        isPolling = true
        poll()
    }

    private func poll() {
        for id in pending.expire(now: now()) {
            handlers[id] = nil
            checks[id] = nil
            lostHandlers[id] = nil
            withButton.remove(id)
        }
        pruneChats()
        guard !pending.isEmpty, let config, var tail, tail.url.path == config.inbox else {
            isPolling = false
            return
        }
        let lines = tail.next()
        self.tail = tail
        if tail.refusal != loggedRefusal {
            loggedRefusal = tail.refusal
            if let why = tail.refusal { log("owner link inbox not read: \(why.rawValue)") }
        }
        for line in lines {
            guard let message = FloatOwnerLinkMessage.parse(line, fields: config.fields),
                  let answer = FloatOwnerLinkFilter.answer(message, ownerChatID: config.ownerChatID, questions: questionChats),
                  let open = pending.ask(for: answer.questionMessageID) else { continue }
            if let check = checks[open] {
                switch check(answer.text) {
                case .accept: break
                case .retry(let hint):
                    notUnderstood(question: answer.questionMessageID, messageID: message.messageID, hint: hint, config: config)
                    continue
                case .refuse(let reason):
                    notUnderstood(question: answer.questionMessageID, messageID: message.messageID, hint: reason,
                                  kind: .refused, config: config)
                    continue
                }
            }
            guard let ask = pending.resolve(messageID: answer.questionMessageID),
                  let handler = handlers.removeValue(forKey: ask) else { continue }
            checks[ask] = nil
            lostHandlers[ask] = nil
            questionChats[answer.questionMessageID] = nil
            log("owner link reply accepted for message \(answer.questionMessageID)")
            if withButton.remove(ask) != nil { removeKeyboard(config) }
            handler(answer.text)
        }
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
            guard gen == self.generation else { return }
            self.poll()
        }
    }

    /// An unclear answer: the question stays open and the owner is told, through the send command,
    /// how to answer (rate limited). Recorded as owner_reply_not_accepted (kind and question id only).
    /// `kind` .refused: a clear answer that may not be taken here; the owner hears only the reason.
    private func notUnderstood(question: Int, messageID: Int?, hint: String, kind: FloatOwnerBotMiss = .unclear,
                               config: FloatOwnerLinkConfig) {
        let missed = FloatOwnerBotMissed(kind: kind, question: question, messageID: messageID ?? question)
        let fresh = noticeLimit.allow(missed, now: now())
        let notify = fresh && noticeRate.allow(now: now())
        if fresh && !notify { noticeLimit.undo(missed) }
        log("owner link reply not accepted: \(kind.rawValue) for message \(question), notified \(notify)")
        FloatEvents.record("owner_reply_not_accepted", paneID: "",
                           fields: ["kind": missed.kind.rawValue, "question": question, "notified": notify, "via": "link"])
        guard notify else { return }
        let log = log
        let text = FloatOwnerBotText.notice(kind, hint: hint)
        runner.run(executable: config.send, arguments: config.sendArguments(button: nil), input: Data(String(text.prefix(Self.maxText)).utf8),
                   timeout: Self.sendTimeout, maxOutput: FloatOwnerLinkSent.maxOutputBytes) { result in
            if case .failure(let error) = result {
                DispatchQueue.main.async {
                    log("owner link notice failed: \(error.describe)")
                    FloatEvents.record("owner_notice_failed", paneID: "", fields: ["kind": kind.rawValue, "question": question, "via": "link"])
                }
            }
        }
    }

    private func pruneChats() {
        let open = pending.messageIDs
        questionChats = questionChats.filter { open.contains($0.key) }
    }

    private func removeKeyboard(_ config: FloatOwnerLinkConfig) {
        let log = log
        runner.run(executable: config.send, arguments: config.removeKeyboardArguments, input: Data(Self.removeKeyboardText.utf8),
                   timeout: Self.sendTimeout, maxOutput: FloatOwnerLinkSent.maxOutputBytes) { result in
            if case .failure(let error) = result {
                DispatchQueue.main.async { log("owner link keyboard removal failed: \(error.describe)") }
            }
        }
    }
}

/// The link config file and its pin.
enum FloatOwnerLinkStore {
    static var url: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(FloatOwnerLinkConfig.file) }

    /// The pinned config when it is a valid external one, else nil. A changed file stays unused
    /// (and the owner is asked once in the app) until allowed.
    static func activeConfig(_ guardian: FloatListGuard) -> FloatOwnerLinkConfig? {
        guard case .success(let config) = FloatOwnerLinkConfig.parse(guardian.current()), config.mode == .external else { return nil }
        return config
    }

    /// The file as written (pinned or not), for the settings form.
    static func fileConfig(at url: URL = url) -> (text: String, config: FloatOwnerLinkConfig?)? {
        guard let text = FloatWorkRoots.privateListText(url) else { return nil }
        return (text, try? FloatOwnerLinkConfig.parse(text).get())
    }

    /// Writes `config` as a private file (0600) and pins it. Saving pins without the in-app trust question, and a
    /// pane's child can press 「저장」 through Accessibility, so it happens only after Touch ID or the Mac password
    /// (FloatOwnerPresenceGate); a failure or a cancel writes and pins nothing. `done` gets an error text, or nil on
    /// success. Invalid configs and paths that cannot fit in the reason are refused before the owner is asked.
    /// An already pinned file is not asked about again.
    static func save(_ config: FloatOwnerLinkConfig, to url: URL = url, guardian: FloatListGuard,
                     presence: FloatOwnerPresence = FloatOwnerPresenceGate.shared,
                     done: @escaping (String?) -> Void) {
        let text = config.text()
        let savedConfig: FloatOwnerLinkConfig
        switch FloatOwnerLinkConfig.parse(text) {
        case .success(let parsed): savedConfig = parsed
        case .failure(let error): return done(describe(error))
        }
        guard let reason = saveReason(savedConfig, comparedTo: fileConfig(at: url)?.config) else {
            return done("경로가 너무 길어서 확인 창에 다 못 보여줘, 저장하지 않았어 / "
                + "Not saved: path too long to show for owner check")
        }
        FloatOwnerPresenceGate.confirm(true, reason: reason, presence: presence) { approved in
            guard approved else {
                return done("본인 확인이 안 돼서 저장하지 않았어 / Not saved: owner check failed or was cancelled")
            }
            do {
                try write(text, to: url)
            } catch {
                return done("설정 파일을 쓰지 못했어 / Could not write the file: \(error.localizedDescription)")
            }
            guardian.pin(text)
            done(nil)
        }
    }

    private static func saveReason(_ config: FloatOwnerLinkConfig, comparedTo saved: FloatOwnerLinkConfig?) -> String? {
        let limit = 200
        let minimumPathBudget = 48
        let title = "오너 봇 연결 설정 저장 · "
        let details = "\(config.mode.rawValue) · 보내기 인수 \(config.sendArgs.count)개"
        let send = shortenedPath(displayedPath(config.send), budget: minimumPathBudget)
        let inbox = shortenedPath(displayedPath(config.inbox), budget: minimumPathBudget)
        let reason = title + details + " · 보내기 \(send) · 받은 답 \(inbox)"
        guard reason.count <= limit else { return nil }

        let keys = saved.map { config.changedKeys(comparedTo: $0) } ?? []
        let changedLabel = " · 바뀐 항목: "
        let summary = changedKeysSummary(keys, limit: limit - reason.count - changedLabel.count)
        return summary.map { reason + changedLabel + $0 } ?? reason
    }

    private static func changedKeysSummary(_ keys: [String], limit: Int) -> String? {
        let full = keys.isEmpty ? "없음" : keys.joined(separator: ", ")
        if full.count <= limit { return full }
        guard !keys.isEmpty else { return nil }

        let compact = compactChangedKeys(keys)
        if compact.count <= limit { return compact }

        // Match the compact order and remove whole names so the omitted count stays accurate.
        let compactOrder = keys.filter { !$0.hasPrefix("field.") } + keys.filter { $0.hasPrefix("field.") }
        for shown in stride(from: keys.count - 1, through: 1, by: -1) {
            let summary = compactChangedKeys(Array(compactOrder.prefix(shown))) + " 외 \(keys.count - shown)개"
            if summary.count <= limit { return summary }
        }
        let omitted = "외 \(keys.count)개"
        return omitted.count <= limit ? omitted : nil
    }

    private static func compactChangedKeys(_ keys: [String]) -> String {
        let fieldPrefix = "field."
        let webAppPrefix = "web_app_data."
        var topLevel = keys.filter { !$0.hasPrefix(fieldPrefix) }
        let fields = keys.filter { $0.hasPrefix(fieldPrefix) }.map { String($0.dropFirst(fieldPrefix.count)) }
        var fieldNames = fields.filter { !$0.hasPrefix(webAppPrefix) }
        let webAppFields = fields.filter { $0.hasPrefix(webAppPrefix) }.map { $0.dropFirst(webAppPrefix.count) }
        if !webAppFields.isEmpty { fieldNames.append(webAppPrefix + "{\(webAppFields.joined(separator: ","))}") }
        if !fieldNames.isEmpty { topLevel.append(fieldPrefix + "{\(fieldNames.joined(separator: ","))}") }
        return topLevel.joined(separator: ",")
    }

    private static func displayedPath(_ path: String) -> String {
        guard !path.isEmpty else { return "없음" }
        let home = NSHomeDirectory()
        let abbreviated = path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
        return abbreviated.components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ")
    }

    private static func shortenedPath(_ path: String, budget: Int) -> String {
        guard path.count > budget else { return path }
        let scalars = path.unicodeScalars
        guard let last = scalars.lastIndex(where: { $0 != "/" }),
              let separator = scalars[..<last].lastIndex(of: "/") else { return path }
        let directory = String(scalars[..<separator])
        let basenameWithSeparator = String(scalars[separator...])
        // Let the basename exceed the path budget when needed. The full reason still has to fit.
        let directoryBudget = max(0, budget - basenameWithSeparator.count - 1)
        let prefixLength = (directoryBudget + 1) / 2
        let suffixLength = directoryBudget - prefixLength
        return "\(directory.prefix(prefixLength))…\(directory.suffix(suffixLength))\(basenameWithSeparator)"
    }

    static func write(_ text: String, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temp.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        // rename(2) replaces the name itself, never a file a symlink points to.
        guard rename(temp.path, url.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    static func describe(_ error: FloatOwnerLinkConfig.ParseError) -> String {
        switch error {
        case .unknownKey(let key): "모르는 설정 \(key) / Unknown key \(key)"
        case .badValue(let key): "\(key) 값이 이상해 / Bad value for \(key)"
        case .relativePath(let key): "\(key) 는 절대 경로여야 해 / \(key) must be an absolute path"
        case .missing(let key): "\(key) 가 필요해 / \(key) is required"
        }
    }
}
