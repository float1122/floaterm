import AppKit
import CryptoKit
import Foundation
import OSLog

/// An owner channel for proxy decisions (the owner bot in the app; a fake in tests).
protocol FloatProxyChannel: AnyObject {
    var isReachable: Bool { get }
    /// Sends `text`; `sent(false)` when it could not; `reply(text, by)` gets the owner's reply and where it came
    /// from ("telegram" | "link"); `lost` runs when the open question is dropped without an answer. nil when
    /// nothing was sent.
    func ask(text: String, silent: Bool, sent: @escaping (Bool) -> Void, reply: @escaping (String, String) -> Void,
             lost: @escaping () -> Void) -> UUID?
    func cancel(_ id: UUID)
}

/// The owner bot as a proxy-decision channel. Questions stay open up to the hold expiry, so a reply after
/// the timer ran it still arrives (decision_overridden_late). Only the built-in bot counts (it checks the owner's
/// chat id and sender id); the external link's inbox carries no sender proof, so it is never a proxy channel and
/// its replies never count. The phone card (paired device) is the other way to answer.
final class FloatProxyBotChannel: FloatProxyChannel {
    let bot: FloatOwnerBot

    init(bot: FloatOwnerBot = .shared) { self.bot = bot }

    static func reachable(usesLink: Bool, configured: Bool) -> Bool { !usesLink && configured }

    static func accepts(viaLink: Bool) -> Bool { !viaLink }

    var isReachable: Bool {
        if FloatTerm.isUnitTestHost && bot === FloatOwnerBot.shared { return false }
        return Self.reachable(usesLink: bot.usesLink, configured: bot.isConfigured)
    }

    func ask(text: String, silent: Bool, sent: @escaping (Bool) -> Void, reply: @escaping (String, String) -> Void,
             lost: @escaping () -> Void) -> UUID? {
        guard isReachable else { return nil }
        return bot.askReply(text: text, photo: nil, timeout: FloatProxyDecision.holdExpiry, silent: silent,
                            sent: { if case .success = $0 { sent(true) } else { sent(false) } },
                            reply: { answer in
                                guard Self.accepts(viaLink: answer.viaLink) else { return }
                                reply(answer.text, "telegram")
                            },
                            lost: { _ in lost() })
    }

    func cancel(_ id: UUID) { bot.cancel(id) }
}

/// Proxy decisions in the app: validates and posts (decisions file + owner channel), resolves (first answer wins
/// under `lock`), runs the timer after checking everything again, types a result notice into the controller pane
/// once it is idle, and stores each outcome in memory. State is rebuilt from the signed lines of the append-only
/// decisions file after a restart.
final class FloatProxyDecisionCenter {
    typealias P = FloatProxyDecision

    struct Deps {
        var file: () -> URL
        var settings: () -> P.Settings
        var now: () -> Date
        /// Seconds of awake time (stops while the Mac sleeps): a wall-clock jump beyond it means the Mac slept.
        var uptime: () -> TimeInterval
        var channel: FloatProxyChannel
        var phonePaired: () -> Bool
        /// `mem cites --query-stdin --tag-terms`: cites by id (excerpt, overlap, query size, tag matches), nil when
        /// memory cannot be read. `done` on the main thread.
        var cites: ([Int], P.CiteQuery, @escaping ([Int: P.Cite]?) -> Void) -> Void
        /// `mem decide-record` stdin.
        var memory: (String) -> Void
        /// Types one line into the controller pane when it is idle; false = not now.
        var deliver: (String) -> Bool
        var event: (String, [String: Any]) -> Void
        var makeID: () -> String
        /// Signs and checks every proxy line (FloatProxyDecisionKey). nil: nothing posts, nothing loads.
        var macKey: () -> SymmetricKey?
    }

    static let tickInterval: TimeInterval = 5

    /// Runs `body` on the main thread and returns its result (same hop as FloatMobileServer).
    static func onMain<T>(_ body: () -> T) -> T {
        Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body)
    }
    private static let logger = Logger(subsystem: "do.float.term", category: "proxy-decision")

    static let shared = FloatProxyDecisionCenter(deps: .live)

    private let deps: Deps
    private let lock = NSLock()
    private var loadedFile: URL?
    private var records: [P.Record] = []
    /// Open cards read from the file (app start) or open when the Mac woke: the next tick gives their auto cards
    /// a fresh silence window and asks again where no question is open. Cards posted in this run are not touched.
    private var resumeIDs: Set<String> = []
    /// Open owner-channel question per decision id.
    private var asks: [String: UUID] = [:]
    /// Due auto cards whose cites are being read again before the timer runs them.
    private var verifying: Set<String> = []
    /// Result lines typed (or given up) in this run, by "id" / "id+late", even when the delivered line failed to write.
    private var typedLines: Set<String> = []
    private var attempts: [String: Int] = [:]
    /// Auto cards waiting out quiet hours: when they end, a fresh window and the question again (not silent).
    private var quietPaused: Set<String> = []
    private var lastTick: (wall: Date, uptime: TimeInterval)?
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?

    init(deps: Deps) {
        self.deps = deps
    }

    /// Main thread. Starts the tick, takes phone answers to proxy cards and watches for wake.
    func start() {
        guard timer == nil else { return }
        // The mobile server calls these from its own threads; card state, timers and
        // channel cancels are main-thread only, so hop there before touching them.
        FloatMobileDecisions.proxyAnswer = { [weak self] file, id, option, note in
            Self.onMain {
                guard let self, file.standardizedFileURL == self.deps.file().standardizedFileURL else { return .notFound }
                return self.phoneAnswer(id: id, option: option, note: note)
            }
        }
        FloatMobileDecisions.proxyStates = { [weak self] file, ids in
            Self.onMain { self?.cardStates(file: file, ids: ids) ?? [:] }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.didWake() }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tickInterval, repeats: true) { [weak self] _ in self?.tick() }
    }

    /// Main thread. Undoes `start`: the tick, the wake observer and the phone hooks.
    func stop() {
        timer?.invalidate()
        timer = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        FloatMobileDecisions.proxyAnswer = nil
        FloatMobileDecisions.proxyStates = nil
    }

    /// The Mac woke: nothing runs right away; the next tick restarts the silence window.
    func didWake() {
        locked { resumeIDs.formUnion(current().filter(\.state.isOpen).map(\.id)) }
    }

    // MARK: Reading and writing

    func record(_ id: String) -> P.Record? {
        locked { current().first { $0.id == id } }
    }

    /// How the phone list shows a proxy card: from the signed state only, never from unsigned answer lines.
    /// A card this center does not know (unsigned or forged) shows as answered, so it is never offered as open.
    func cardState(file: URL, id: String) -> FloatMobileDecisions.ProxyCardState {
        cardStates(file: file, ids: [id])[id] ?? .unknown
    }

    /// Phone-list states from one signed-record snapshot. Empty when the center does not handle `file`.
    func cardStates(file: URL, ids: [String]) -> [String: FloatMobileDecisions.ProxyCardState] {
        guard !ids.isEmpty else { return [:] }
        let snapshot: [P.Record]? = locked {
            let activeFile = deps.file()
            guard file.standardizedFileURL == activeFile.standardizedFileURL else { return nil }
            return current(file: activeFile)
        }
        guard let snapshot else { return [:] }
        let byID = Dictionary(snapshot.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var out: [String: FloatMobileDecisions.ProxyCardState] = [:]
        for id in ids {
            guard let r = byID[id] else { out[id] = .answered("unverified"); continue }
            out[id] = r.state.isOpen ? .open
                : .answered(P.resolutionLine(id: id, state: r.state, text: nil, by: "", now: r.createdAt)["option"] as? String
                            ?? r.state.rawValue)
        }
        return out
    }

    /// Rebuilds the records when the file changed name (settings) or on first use. Under `lock`.
    private func current(file: URL? = nil) -> [P.Record] {
        let file = file ?? deps.file()
        if loadedFile != file {
            loadedFile = file
            records = Self.read(file, key: deps.macKey())
            resumeIDs = Set(records.filter(\.state.isOpen).map(\.id))
        }
        return records
    }

    /// Signed proxy lines of a private decisions file; nothing when the key is missing or the file is not
    /// a regular 0600 file of this user.
    static func read(_ file: URL, key: SymmetricKey?) -> [P.Record] {
        guard let key, FileManager.default.fileExists(atPath: file.path) else { return [] }
        guard P.isPrivateFile(file), let data = try? Data(contentsOf: file) else {
            logger.error("decisions file is not a private regular file: proxy decisions ignored")
            return []
        }
        return P.records(from: data, key: key)
    }

    /// Appends one signed line. Under `lock`.
    private func append(_ object: [String: Any]) -> Bool {
        let file = deps.file()
        guard let key = deps.macKey() else { return false }
        if FileManager.default.fileExists(atPath: file.path), !P.isPrivateFile(file) { return false }
        return FloatMobileChat.appendLine(P.signed(object, key: key), to: file)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: owner_decide

    func decide(args: [String: Any], completion: @escaping (Result<String, P.Refusal>) -> Void) {
        let settings = deps.settings()
        guard settings.enabled else {
            return completion(.failure(.init(message: "대리 결정이 꺼져 있어 (설정 ▸ 오너 봇 ▸ 대리 결정)")))
        }
        let request: P.Request
        switch P.parse(args) {
        case .failure(let refusal): return completion(.failure(refusal))
        case .success(let parsed): request = parsed
        }
        guard deps.macKey() != nil else {
            return completion(.failure(.init(message: "대리 결정 무결성 키를 키체인에서 못 읽었어")))
        }
        let query = P.citeQuery(question: request.question, pick: request.pick, category: request.category)
        deps.cites(request.cites, query) { [self] known in
            completion(post(request, known: known, settings: settings))
        }
    }

    private func post(_ request: P.Request, known: [Int: P.Cite]?, settings: P.Settings) -> Result<String, P.Refusal> {
        let now = deps.now()
        let topic = P.topicKey(request)
        let channels = deps.channel.isReachable || deps.phonePaired()
        let minutes = P.timeoutMinutes(request, settings: settings)
        var made: P.Record?
        var replaced: P.Record?
        var assessment: P.Assessment?
        let refusal: String? = locked {
            let all = current()
            if let open = P.openRecord(topic: topic, in: all) {
                guard request.replace else {
                    return "이 topic 에 답을 기다리는 결정이 있어: \(open.id) (바꾸려면 replace=true)"
                }
                replaced = open
            }
            if let limit = P.rateRefusal(all, replacing: replaced?.id, now: now, settings: settings) { return limit }
            // A held card replaced (same topic) or reworded (new topic) holds too.
            let a = P.assess(request, known: known, settings: settings, channels: channels,
                             changedBefore: P.changedBefore(topic: topic, in: all),
                             similarToHeld: P.similarToHeld(request, topic: topic, in: all, replacing: replaced?.id,
                                                            now: now), now: now)
            var excerpts: [Int: String] = [:]
            for cite in a.kept { excerpts[cite.id] = cite.excerpt }
            let record = P.Record(id: deps.makeID(), question: request.question, choices: request.options,
                                  pick: request.pick, reason: request.reason, cites: a.kept.map(\.id), excerpts: excerpts,
                                  context: request.context, confidence: a.confidence, mode: a.mode, holdReason: a.reason,
                                  category: request.category, topic: topic, createdAt: now,
                                  deadline: a.mode == .auto ? now.addingTimeInterval(TimeInterval(minutes) * 60) : nil,
                                  quiet: P.isQuiet(now, settings: settings), state: .pending)
            guard append(P.cardLine(record)) else { return "결정 파일에 못 썼어" }
            records.append(record)
            // The old card is superseded in the same lock as the new card's line: never two open cards on a topic.
            if let old = replaced, let i = records.firstIndex(where: { $0.id == old.id }),
               append(P.resolutionLine(id: old.id, state: .superseded, text: nil, by: "controller", now: now)) {
                records[i].state = .superseded
                records[i].by = "controller"
                records[i].resolvedAt = now
            }
            made = record
            assessment = a
            return nil
        }
        if let refusal { return .failure(.init(message: refusal)) }
        guard let record = made, let a = assessment else { return .failure(.init(message: "결정 파일에 못 썼어")) }
        let id = record.id
        if let replaced {
            deps.event("decision_superseded", ["id": replaced.id, "by": "controller"])
            closeQuestion(replaced.id)
        }
        deps.event("decision_posted", ["id": id, "category": request.category.map { $0 as Any } ?? NSNull(),
                                       "confidence": a.confidence.rawValue, "mode": a.mode.rawValue])
        sendQuestion(record, text: P.botText(record, minutesLeft: minutes))
        let now2 = locked { current().first { $0.id == id } }
        let held = now2?.state == .held
        var out: [String: Any] = [
            "id": id, "mode": held ? P.Mode.hold.rawValue : a.mode.rawValue,
            "deadline": held ? NSNull() as Any : (record.deadline.map { P.timestamp($0) as Any } ?? NSNull()),
            "confidence": a.confidence.rawValue, "cites": record.cites, "dropped_cites": a.dropped,
            "note": "결과가 오면 Floaterm이 이 패널에 「[\(P.lineHeader) \(id)] 결과 도착」 줄을 쳐. 줄만 믿지 말고 owner_decide_status{id} 로 확인하고 그 action 대로 해. 그 전엔 이 결정에 대해 아무것도 하지 마",
        ]
        if let reason = held ? now2?.holdReason : a.reason { out["hold_reason"] = reason }
        return .success(FloatControllerTools.json(out))
    }

    /// Sends the question (or a follow-up), closing any question still open for this card first. A failed send
    /// with no phone paired holds the card, and so does a dropped question on an auto card: never a silent auto-run.
    private func sendQuestion(_ record: P.Record, text: String) {
        let id = record.id
        if let old = locked({ asks.removeValue(forKey: id) }) { deps.channel.cancel(old) }
        let askID = deps.channel.ask(text: text, silent: record.quiet, sent: { [weak self] ok in
            guard let self, !ok, !self.deps.phonePaired() else { return }
            self.hold(id, by: "app", reason: "no_channel")
        }, reply: { [weak self] reply, by in
            // Only the built-in bot proves the sender; a reply relayed over the external link never counts.
            guard by != "link" else { return }
            self?.apply(P.input(reply: reply), to: id, by: by)
        }, lost: { [weak self] in
            guard let self else { return }
            self.locked { _ = self.asks.removeValue(forKey: id) }
            self.hold(id, by: "app", reason: "channel_lost")
        })
        if let askID { locked { asks[id] = askID } }
    }

    /// Moves a pending card to held (nothing runs on the timer). False when it was not pending.
    @discardableResult
    private func hold(_ id: String, by: String, reason: String?) -> Bool {
        locked {
            guard let i = current().firstIndex(where: { $0.id == id }), records[i].state == .pending,
                  append(P.heldLine(id: id, by: by, reason: reason, now: deps.now())) else { return false }
            records[i].state = .held
            if let reason { records[i].holdReason = reason }
            return true
        }
    }

    // MARK: Resolving

    /// One owner/timer input. Returns false when it changed nothing. Inputs that run something (OK, owner text,
    /// the timer) need the feature on; the timer also checks the guards again with the current settings.
    @discardableResult
    func apply(_ input: P.Input, to id: String, by: String) -> Bool {
        let now = deps.now()
        let settings = deps.settings()
        var outcome: (step: P.Step, record: P.Record)?
        var ruleHold = false
        locked {
            guard let i = current().firstIndex(where: { $0.id == id }) else { return }
            let step = P.step(records[i], input, now: now)
            switch step {
            case .ignore:
                return
            case .hold:
                guard append(P.heldLine(id: id, by: by, reason: nil, now: now)) else { return }
                records[i].state = .held
            case .resolve(let state, let text):
                if [P.State.confirmed, .overridden, .autoExecuted].contains(state) {
                    var stop: String?
                    if !settings.enabled { stop = "disabled" }
                    if state == .autoExecuted, stop == nil,
                       let hit = P.guardHit(P.request(of: records[i]), settings: settings) { stop = "category:" + hit }
                    if let stop {
                        // Owner answers while off are dropped; the timer holds the card instead of running it.
                        guard state == .autoExecuted, append(P.heldLine(id: id, by: by, reason: stop, now: now)) else { return }
                        records[i].state = .held
                        records[i].holdReason = stop
                        ruleHold = true
                        return
                    }
                }
                guard append(P.resolutionLine(id: id, state: state, text: text, by: by, now: now)) else { return }
                records[i].state = state
                records[i].answerText = text
                records[i].by = by
                records[i].resolvedAt = now
            case .late(let text):
                guard append(P.lateLine(id: id, text: text, by: by, now: now)) else { return }
                records[i].lateText = text
                records[i].lateAt = now
            }
            outcome = (step, records[i])
        }
        if ruleHold { return true }
        guard let outcome else { return false }
        let record = outcome.record
        switch outcome.step {
        case .ignore:
            return false
        case .hold:
            if by != "mobile" || deps.channel.isReachable { sendQuestion(record, text: P.followUpText(record)) }
        case .resolve(let state, _):
            deps.event(Self.eventType(state), ["id": id, "by": by])
            // A run on the timer keeps the question open for a late reply; anything else closes it.
            if state != .autoExecuted { closeQuestion(id) }
            remember(record)
        case .late:
            deps.event("decision_overridden_late", ["id": id, "by": by])
            closeQuestion(id)
            // 변경 replaces this decision's 자동 memory row (mem decide-record).
            if let payload = P.memoryPayload(record, outcome: "변경") { deps.memory(payload) }
        }
        return true
    }

    static func eventType(_ state: P.State) -> String {
        switch state {
        case .confirmed: "decision_confirmed"
        case .overridden: "decision_overridden"
        case .autoExecuted: "decision_auto_executed"
        case .expired: "decision_expired"
        case .superseded: "decision_superseded"
        case .pending, .held: "decision_held"
        }
    }

    private func closeQuestion(_ id: String) {
        guard let ask = locked({ asks.removeValue(forKey: id) }) else { return }
        deps.channel.cancel(ask)
    }

    private func remember(_ record: P.Record) {
        guard let outcome = P.memoryOutcome(record.state), let payload = P.memoryPayload(record, outcome: outcome) else { return }
        deps.memory(payload)
    }

    /// A phone answer (decisions_answer on a proxy card): ok, or change with/without a note. After the timer ran
    /// it, change (with or without a note) reaches the controller as an answer after the run.
    func phoneAnswer(id: String, option: String, note: String?) -> FloatMobileDecisions.AnswerResult {
        guard let record = record(id) else { return .notFound }
        let input: P.Input
        if record.state.isOpen || record.state == .autoExecuted {
            switch option {
            case P.okOption.id where record.state.isOpen: input = .ok
            case P.changeOption.id: input = note.map { .text($0) } ?? .change
            default: return record.state.isOpen ? .invalid : .notFound
            }
        } else {
            return .notFound
        }
        return apply(input, to: id, by: "mobile") ? .answered(id) : .notFound
    }

    // MARK: Timer and delivery

    /// Main thread: after a restart or wake, restarts the silence windows; expires what is due; runs due auto cards
    /// only after reading their cites again; then types at most one waiting result notice.
    /// Quiet hours pause auto cards (no run, no stale expiry) and defer audible questions for hold cards.
    /// A wall-clock jump the uptime clock did not see means the Mac slept: handled as a wake before any timer
    /// runs, so a tick that beats the wake notification never runs a card the owner may have answered meanwhile.
    func tick() {
        detectSleep()
        let now = deps.now()
        let quiet = P.isQuiet(now, settings: deps.settings())
        if quiet {
            pauseForQuiet(now: now)
        } else {
            resumeAfterQuiet(now: now)
            resumeIfNeeded()
        }
        let open = locked { current().filter { $0.state.isOpen && !quietPaused.contains($0.id) }.map(\.id) }
        for id in open { apply(.expire, to: id, by: "timer") }
        if !quiet {
            let due: [P.Record] = locked {
                current().filter { r in
                    r.state == .pending && r.mode == .auto && (r.deadline.map { now >= $0 } ?? false)
                        && !verifying.contains(r.id)
                }
            }
            for r in due { runIfStillAllowed(r) }
        }
        deliverNext(now: now)
    }

    private func detectSleep() {
        let wall = deps.now()
        let up = deps.uptime()
        let slept: Bool = locked {
            defer { lastTick = (wall, up) }
            guard let last = lastTick else { return false }
            return wall.timeIntervalSince(last.wall) - (up - last.uptime) > Self.tickInterval * 3
        }
        if slept { didWake() }
    }

    /// The latest moment the owner was told the card could run. A card posted during quiet hours was told
    /// "not now, asked again when they end", so for it that is no earlier than the end of those quiet hours.
    private func lastToldRun(_ r: P.Record, settings: P.Settings) -> Date? {
        guard let last = r.deadline ?? r.firstDeadline else { return nil }
        guard r.quiet, let end = P.quietEnd(after: r.createdAt, settings: settings) else { return last }
        return max(last, end)
    }

    /// Open auto cards not already stale wait out the quiet hours.
    private func pauseForQuiet(now: Date) {
        let settings = deps.settings()
        locked {
            for r in current() where r.state == .pending && r.mode == .auto && !quietPaused.contains(r.id) {
                guard let last = lastToldRun(r, settings: settings), now.timeIntervalSince(last) < P.staleAutoExpiry else { continue }
                quietPaused.insert(r.id)
            }
        }
    }

    /// Quiet hours ended: ask again out loud for paused auto cards and open cards posted silently.
    /// Only pending auto cards get a fresh run window.
    private func resumeAfterQuiet(now: Date) {
        let settings = deps.settings()
        let ask: [P.Record] = locked {
            var ids = quietPaused
            for r in current() where r.state.isOpen && r.quiet && !ids.contains(r.id) {
                if r.mode == .hold || r.state == .held {
                    ids.insert(r.id)
                } else if let last = lastToldRun(r, settings: settings),
                          now.timeIntervalSince(last) < P.staleAutoExpiry {
                    ids.insert(r.id)
                }
            }
            guard !ids.isEmpty else { return [] }
            quietPaused = []
            resumeIDs.subtract(ids)
            var out: [P.Record] = []
            for i in records.indices where ids.contains(records[i].id) && records[i].state.isOpen {
                if records[i].mode == .auto && records[i].state == .pending {
                    let window = TimeInterval(max(settings.timeoutMinutes, P.minutes(records[i]))) * 60
                    records[i].deadline = now.addingTimeInterval(window)
                } else if !records[i].quiet || now.timeIntervalSince(records[i].createdAt) >= P.holdExpiry {
                    continue
                }
                records[i].quiet = false
                out.append(records[i])
            }
            return out
        }
        for r in ask {
            let left = r.deadline.map { max(1, Int(($0.timeIntervalSince(now) / 60).rounded(.up))) } ?? 0
            sendQuestion(r, text: P.botText(r, minutesLeft: left))
        }
    }

    /// Reads the cites again and runs the whole check with the current settings; anything that would hold it now
    /// holds it instead of running.
    private func runIfStillAllowed(_ r: P.Record) {
        locked { _ = verifying.insert(r.id) }
        deps.cites(r.cites, P.citeQuery(question: r.question, pick: r.pick, category: r.category)) { [weak self] known in
            guard let self else { return }
            let now = self.deps.now()
            let settings = self.deps.settings()
            let history = self.locked { () -> (changed: Bool, similar: Bool) in
                self.verifying.remove(r.id)
                return (P.changedBefore(topic: r.topic, in: self.records, except: r.id),
                        P.similarToHeld(P.request(of: r), topic: r.topic, in: self.records, except: r.id, now: now))
            }
            // Quiet hours began while the cites were read: the next tick pauses it.
            if P.isQuiet(now, settings: settings) { return }
            // The owner must still be reachable now (phone unpaired or bot gone since posting → hold).
            let channels = self.deps.channel.isReachable || self.deps.phonePaired()
            let a = P.assess(P.request(of: r), known: known, settings: settings, channels: channels,
                             changedBefore: history.changed, similarToHeld: history.similar, now: now)
            if let reason = a.reason {
                self.hold(r.id, by: "timer", reason: reason)
            } else {
                self.apply(.timer, to: r.id, by: "timer")
            }
        }
    }

    /// After records are read from the file or the Mac woke: auto cards long past their first deadline expire;
    /// the rest get a fresh silence window (never shorter than before), and cards without an open question are
    /// asked again.
    private func resumeIfNeeded() {
        let now = deps.now()
        let settings = deps.settings()
        let work: (stale: [String], ask: [P.Record]) = locked {
            _ = current()
            let ids = resumeIDs
            resumeIDs = []
            var stale: [String] = []
            var ask: [P.Record] = []
            for i in records.indices where records[i].state.isOpen && ids.contains(records[i].id) {
                let r = records[i]
                if r.state == .pending, r.mode == .auto, let last = r.deadline ?? r.firstDeadline {
                    if now.timeIntervalSince(last) >= P.staleAutoExpiry {
                        stale.append(r.id)
                        continue
                    }
                    let window = TimeInterval(max(settings.timeoutMinutes, P.minutes(r))) * 60
                    records[i].deadline = max(r.deadline ?? now, now.addingTimeInterval(window))
                }
                if asks[r.id] == nil { ask.append(records[i]) }
            }
            return (stale, ask)
        }
        for id in work.stale { apply(.expire, to: id, by: "app") }
        for r in work.ask {
            let left = r.deadline.map { max(1, Int(($0.timeIntervalSince(now) / 60).rounded(.up))) } ?? 0
            sendQuestion(r, text: P.botText(r, minutesLeft: left))
        }
    }

    private func deliverNext(now: Date) {
        let next: (id: String, line: String, late: Bool)? = locked {
            func usable(_ key: String, since: Date?) -> Bool {
                guard !typedLines.contains(key) else { return false }
                guard let since, now.timeIntervalSince(since) < P.lineTTL,
                      attempts[key, default: 0] < P.maxDeliverAttempts else {
                    typedLines.insert(key)
                    return false
                }
                return true
            }
            // A result the controller already read with owner_decide_status gets no notice.
            for r in current() {
                if !r.delivered, !r.reported, let line = P.paneLine(r), usable(r.id, since: r.resolvedAt) {
                    return (r.id, line, false)
                }
                if !r.lateDelivered, !r.lateReported, let line = P.lateLine(r), usable(r.id + "+late", since: r.lateAt) {
                    return (r.id, line, true)
                }
            }
            return nil
        }
        guard let next else { return }
        let key = next.late ? next.id + "+late" : next.id
        guard deps.deliver(next.line) else {
            locked { attempts[key, default: 0] += 1 }
            return
        }
        locked {
            // Marked typed even if the delivered line fails to write, so it is never typed twice in this run.
            typedLines.insert(key)
            guard let i = records.firstIndex(where: { $0.id == next.id }) else { return }
            if next.late { records[i].lateDelivered = true } else { records[i].delivered = true }
            _ = append(P.deliveredLine(id: next.id, late: next.late, now: deps.now()))
        }
    }

    // MARK: owner_decide_status

    /// The authoritative result: the controller acts on `action` and `pick` / `answer` / `late` from here,
    /// never on the typed notice.
    /// A run or an owner answer is handed out once (a signed proxyReported line, kept across restarts); later calls
    /// say already_reported with the action that was handed out, so a repeated notice never runs it twice.
    func status(args: [String: Any]) -> Result<String, P.Refusal> {
        guard let id = args["id"] as? String else { return .failure(.init(message: "그 id 의 대리 결정이 없어")) }
        let now = deps.now()
        let found: (record: P.Record, action: String)? = locked {
            guard let i = current().firstIndex(where: { $0.id == id }) else { return nil }
            let action = P.action(records[i])
            if P.isReportable(action) {
                let late = records[i].lateText != nil
                _ = append(P.reportedLine(id: id, late: late, action: action, now: now))
                if late { records[i].lateReported = true } else { records[i].reported = true }
            }
            return (records[i], action)
        }
        guard let found else { return .failure(.init(message: "그 id 의 대리 결정이 없어")) }
        let r = found.record
        let action = found.action
        func optional(_ value: Any?) -> Any { value ?? NSNull() }
        var out: [String: Any] = [
            "id": r.id, "state": r.state.rawValue, "action": action, "mode": r.mode.rawValue, "pick": r.pick,
            "question": r.question, "cites": r.cites,
            "deadline": optional(r.deadline.map(P.timestamp)), "hold_reason": optional(r.holdReason),
            "answer": optional(r.answerText), "late": optional(r.lateText), "by": optional(r.by),
            "delivered": r.delivered, "quiet_paused": locked { quietPaused.contains(id) },
        ]
        if action == "already_reported" { out["reported_action"] = P.freshAction(r) }
        return .success(FloatControllerTools.json(out))
    }
}

extension FloatProxyDecisionCenter.Deps {
    /// The app: decisions file of the phone chat, owner bot, `mem`, the controller pane.
    static var live: Self {
        .init(
            file: { FloatMobileChatConfig.load().decisions },
            settings: { FloatProxyDecision.Settings.load() },
            now: Date.init,
            uptime: { ProcessInfo.processInfo.systemUptime },
            channel: FloatProxyBotChannel(),
            phonePaired: {
                let now = Date()
                return FloatMobileDeviceFile.load(FloatMobilePaths.devicesFile).devices.contains { !$0.isExpired(now: now) }
            },
            cites: { ids, query, done in
                FloatMemoryCLI.run(["cites", "--query-stdin", "--tag-terms", query.tagTerms] + ids.map(String.init),
                                   stdin: query.text) { status, data in
                    done(status == 0 ? FloatProxyDecision.parseCites(data) : nil)
                }
            },
            memory: { FloatMemoryCLI.run(["decide-record"], stdin: $0, ownerToken: true) },
            deliver: { line in
                guard let pane = FloatController.paneID, let surface = FloatControllerTools.surface(pane),
                      FloatControllerTools.liveNudgeRefusal(paneID: pane) == nil else { return false }
                return FloatControllerTools.typeAndSubmit(line, to: surface)
            },
            event: { FloatEvents.record($0, paneID: FloatController.paneID ?? "", fields: $1) },
            makeID: { "pd-" + UUID().uuidString.prefix(8).lowercased() },
            macKey: { FloatProxyDecisionKey.shared })
    }
}

/// owner_decide / owner_decide_status: controller pane only, never the local API (names are on the API never-list,
/// and this path is separate from FloatControllerTools.perform, which the API reuses).
enum FloatProxyDecisionTools {
    static let names: Set<String> = ["owner_decide", "owner_decide_status"]

    static func handles(_ tool: String) -> Bool { names.contains(tool) }

    /// Pure: why this caller may not use the tools, or nil.
    static func refusal(callerPaneID: String, controllerPaneID: String?) -> String? {
        if FloatAPIDispatch.isAPICaller(callerPaneID) { return "연결된 앱은 대리 결정을 쓸 수 없어" }
        guard FloatController.isAuthorized(caller: callerPaneID, controller: controllerPaneID) else {
            return FloatController.notDesignated
        }
        return nil
    }

    static func run(tool: String, callerPaneID: String, args: [String: Any], completion: @escaping FloatBrowserControl.Completion) {
        if let refusal = refusal(callerPaneID: callerPaneID, controllerPaneID: FloatController.paneID) {
            FloatEvents.record("controller_denied", paneID: callerPaneID, fields: ["tool": tool, "reason": "not_controller"])
            return completion(.failure(.init(message: refusal)))
        }
        let center = FloatProxyDecisionCenter.shared
        let reply: (Result<String, FloatProxyDecision.Refusal>) -> Void = { result in
            completion(result.map { FloatBrowserControl.Output(text: $0) }.mapError { .init(message: $0.message) })
        }
        if tool == "owner_decide" {
            center.decide(args: args, completion: reply)
        } else {
            reply(center.status(args: args))
        }
    }
}
