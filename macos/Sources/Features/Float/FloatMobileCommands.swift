import AppKit
import Foundation

/// What a Mac-side pane tool answered to a phone command (MOBILE-PROTOCOL.md §10.4–10.6).
enum FloatMobileCommandOutcome: Equatable {
    case ok
    /// The pane would not take it now (Claude working, resume or switch already running): 409 busy.
    case refused(String)
    /// The permission dialog is gone or changed: 409 conflict.
    case conflict(String)
    /// Never from a phone (the controller pane's own dialog): 403 forbidden.
    case forbidden(String)
    /// No such pane: 404.
    case notFound
    /// The request names something the Mac does not have (an unknown account): 400.
    case invalid(String)
    /// The tool could not finish (no terminal, timed out): 500.
    case failed(String)

    /// The `result` field of the command's event.
    var result: String {
        switch self {
        case .ok: "ok"
        case .refused: "busy"
        case .conflict: "conflict"
        case .forbidden: "forbidden"
        case .notFound: "not_found"
        case .invalid: "bad_request"
        case .failed: "failed"
        }
    }
}

/// Remembers the clientIDs of sends that went through, so a retried request never types twice.
/// A clientID is reserved before the send starts (check and reserve under one lock), so two requests
/// racing with the same clientID never both reach the pane. A refused send releases its reservation.
final class FloatMobileSentBook {
    static let memory: TimeInterval = 600
    static let maxEntries = 512

    enum Reservation: Equatable {
        /// Nobody holds this clientID: the caller owns it now and must `confirm` or `release` it.
        case reserved
        /// Another request with this clientID is still sending.
        case inFlight
        /// A send with this clientID already went through.
        case sent
    }

    private let lock = NSLock()
    private var sent: [String: Date] = [:]
    private var pending: Set<String> = []

    func reserve(_ key: String, now: Date) -> Reservation {
        lock.lock()
        defer { lock.unlock() }
        sent = sent.filter { now.timeIntervalSince($0.value) < Self.memory }
        if sent[key] != nil { return .sent }
        if pending.contains(key) { return .inFlight }
        pending.insert(key)
        return .reserved
    }

    /// The reserved send went through: remember it for `memory` seconds.
    func confirm(_ key: String, now: Date) {
        lock.lock()
        defer { lock.unlock() }
        pending.remove(key)
        if sent.count >= Self.maxEntries, let oldest = sent.min(by: { $0.value < $1.value }) { sent[oldest.key] = nil }
        sent[key] = now
    }

    /// The reserved send did not go through: a retry with the same clientID may try again.
    func release(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        pending.remove(key)
    }
}

extension FloatMobileServer {
    static let maxProfileID = 64
    static let maxPromptHash = 128

    /// `POST /v1/panes/{id}/send|prompt-answer|resume|switch-account`. Runs only after every signature check
    /// passed with the bio key. The body is checked here; the Mac's own gate (FloatNudgeGate, the prompt
    /// hash, the resume and switch guards) decides the rest. Every command that reaches this records one event.
    func commandAnswer(_ name: String, paneID: String, payload: [String: Any], device: String) -> (status: Int, body: [String: Any]) {
        var recorded = false
        defer {
            if !recorded { env.record("mobile_denied", ["route": name, "reason": "bad_request"]) }
        }
        let by = "mobile:" + device.prefix(8)
        let bad = (400, FloatMobileError.badRequest.body)
        guard FloatMobileText.isValidPaneID(paneID) else { return bad }
        switch name {
        case "pane_send":
            guard Set(payload.keys).isSubset(of: ["text", "clientID"]), let text = payload["text"] as? String else { return bad }
            let clientID = payload["clientID"]
            if let clientID, !((clientID as? String).map(FloatMobileChat.isValidClientID) ?? false) { return bad }
            var fields: [String: Any] = ["by": by, "pane": paneID, "length": text.count]
            if let problem = FloatNudgeGate.validate(text) {
                fields["result"] = "bad_request"
                recorded = true
                env.record("mobile_send", fields)
                return Self.refusal(.badRequest, reason: problem)
            }
            let key = (clientID as? String).map { "\(device)|\(paneID)|\($0)" }
            if let key {
                switch sentBook.reserve(key, now: env.now()) {
                case .reserved: break
                case .sent:
                    fields["result"] = "duplicate"
                    recorded = true
                    env.record("mobile_send", fields)
                    return (200, ["sent": true, "duplicate": true])
                case .inFlight:
                    let outcome = FloatMobileCommandOutcome.refused("같은 요청을 아직 보내는 중이야. 잠시 뒤 다시 확인해 줘")
                    fields["result"] = outcome.result
                    recorded = true
                    env.record("mobile_send", fields)
                    return Self.answer(outcome, ok: [:])
                }
            }
            let outcome = env.sendText(paneID, text)
            if let key {
                if outcome == .ok { sentBook.confirm(key, now: env.now()) } else { sentBook.release(key) }
            }
            fields["result"] = outcome.result
            recorded = true
            env.record("mobile_send", fields)
            return Self.answer(outcome, ok: ["sent": true])
        case "pane_prompt-answer":
            guard Set(payload.keys) == ["hash", "choice"], let hash = payload["hash"] as? String,
                  (1...Self.maxPromptHash).contains(hash.count), hash.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
                  let number = payload["choice"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let choice = Int(exactly: number.doubleValue), (1...9).contains(choice) else { return bad }
            let outcome: FloatMobileCommandOutcome = env.isController(paneID)
                ? .forbidden("컨트롤러 패널의 권한 창은 폰에서 답하지 않아")
                : env.answerPrompt(paneID, hash, choice)
            if case .forbidden = outcome {
                recorded = true
                env.record("mobile_denied", ["route": name, "reason": "phone_refusal", "paneID": paneID])
            }
            recorded = true
            env.record("mobile_prompt_answer", ["by": by, "pane": paneID, "choice": choice, "result": outcome.result])
            return Self.answer(outcome, ok: ["answered": true])
        case "pane_resume":
            guard payload.isEmpty else { return bad }
            let outcome = env.resume(paneID)
            recorded = true
            env.record("mobile_resume", ["by": by, "pane": paneID, "result": outcome.result])
            return Self.answer(outcome, ok: ["resumed": true])
        case "pane_switch-account":
            guard Set(payload.keys) == ["profileID"], let profileID = payload["profileID"] as? String,
                  (1...Self.maxProfileID).contains(profileID.count),
                  profileID.unicodeScalars.allSatisfy({ !FloatNudgeGate.isUnsafe($0) }) else { return bad }
            let outcome = env.switchAccount(paneID, profileID)
            var fields: [String: Any] = ["by": by, "pane": paneID, "result": outcome.result]
            if env.profiles().contains(where: { $0["profileID"] as? String == profileID }) {
                fields["profileID"] = profileID
            }
            recorded = true
            env.record("mobile_switch_account", fields)
            return Self.answer(outcome, ok: ["profileID": profileID])
        default:
            return (501, FloatMobileError.notImplemented.body)
        }
    }

    static func refusal(_ error: FloatMobileError, reason: String) -> (status: Int, body: [String: Any]) {
        var body = error.body
        body["reason"] = reason
        return (error.status, body)
    }

    static func answer(_ outcome: FloatMobileCommandOutcome, ok: [String: Any]) -> (status: Int, body: [String: Any]) {
        switch outcome {
        case .ok: (200, ok)
        case .refused(let reason): refusal(.busy, reason: reason)
        case .conflict(let reason): refusal(.conflict, reason: reason)
        case .forbidden(let reason): refusal(.forbidden, reason: reason)
        case .notFound: (404, FloatMobileError.notFound.body)
        case .invalid(let reason): refusal(.badRequest, reason: reason)
        case .failed(let reason): refusal(.internalError, reason: reason)
        }
    }

    /// The pane rows a phone gets, each asking pane with its open permission dialog (`prompt`, masked).
    func mobilePaneRows() -> [[String: Any]] {
        env.panes().map { row in
            var out = Self.mobilePane(row, scrub: env.scrub)
            if row["state"] as? String == FloatPaneState.Phase.question.rawValue, let id = row["paneID"] as? String,
               FloatMobileText.isValidPaneID(id), let prompt = env.prompt(id) {
                out["prompt"] = Self.maskedPrompt(prompt, scrub: env.scrub)
            } else {
                out["prompt"] = NSNull()
            }
            return out
        }
    }

    /// Every string in the prompt masked like pane text; only plain values and option rows survive.
    static func maskedPrompt(_ prompt: [String: Any], scrub: (String) -> String) -> [String: Any] {
        var out: [String: Any] = [:]
        for key in ["hash", "title", "detail", "question"] {
            if let text = prompt[key] as? String { out[key] = key == "hash" ? text : FloatMobileText.redact(text, scrub: scrub).text }
        }
        out["options"] = (prompt["options"] as? [[String: Any]] ?? []).compactMap { option -> [String: Any]? in
            guard let number = option["number"] as? Int, let label = option["label"] as? String else { return nil }
            return ["number": number, "label": FloatMobileText.redact(label, scrub: scrub).text]
        }
        return out
    }
}

// MARK: Live Mac tools

/// The real pane tools behind the phone commands. They run on the main thread; the connection thread waits.
enum FloatMobileLiveCommands {
    static let resumeTimeout: TimeInterval = 30

    private static func onMain<T>(_ body: () -> T) -> T {
        Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body)
    }

    /// FloatNudgeGate as pane_send_text uses it: Claude provably idle or done, one line, then Enter.
    static func sendText(paneID: String, text: String) -> FloatMobileCommandOutcome {
        onMain {
            guard let pane = FloatControllerTools.surface(paneID) else { return .notFound }
            if let problem = FloatNudgeGate.validate(text) { return .invalid(problem) }
            if let refusal = FloatControllerTools.liveNudgeRefusal(paneID: paneID) {
                FloatEvents.record("nudge_refused", paneID: paneID,
                                   fields: FloatPaneEvidence.fields(paneID: paneID).merging(["reason": refusal]) { $1 })
                return .refused(refusal)
            }
            guard FloatControllerTools.typeAndSubmit(text, to: pane) else {
                return .failed("패널에 입력할 터미널이 없어서 못 보냈어. 텍스트는 안 들어갔어")
            }
            return .ok
        }
    }

    /// pane_answer_prompt with the owner's authority (the phone is the owner, Face ID per request), minus what
    /// the phone may not approve (FloatPromptAnswer.phoneRefusal): a dialog not read to its top, an allow-always choice.
    static func answerPrompt(paneID: String, hash: String, choice: Int) -> FloatMobileCommandOutcome {
        onMain {
            guard FloatControllerTools.surface(paneID) != nil else { return .notFound }
            if let reason = FloatClientAdapters.readinessRefusal(for: FloatControllerTools.surface(paneID)?.floatLaunch?.client) {
                return .refused(reason)
            }
            guard !FloatController.isController(paneID) else { return .forbidden("컨트롤러 패널의 권한 창은 폰에서 답하지 않아") }
            guard let state = FloatUsageMonitor.shared.states[paneID], FloatPermissionWatch.isPermissionWait(state) else {
                return .conflict("그 패널은 지금 권한 확인을 기다리는 상태가 아니야")
            }
            if let reason = FloatPromptAnswer.phoneRefusal(current: FloatPermissionWatch.current(paneID: paneID), hash: hash, choice: choice) {
                return .forbidden(reason)
            }
            switch FloatPromptAnswer.answer(paneID: paneID, choice: choice, hash: hash, by: .owner) {
            case .success: return .ok
            case .failure(let error): return .conflict(error.message)
            }
        }
    }

    /// pane_resume. Waits for its verdict (it types only after a fresh re-check on main).
    static func resume(paneID: String) -> FloatMobileCommandOutcome {
        guard !Thread.isMainThread else { return .failed("재개를 기다릴 수 없는 스레드야") }
        guard onMain({ FloatControllerTools.surface(paneID) != nil }) else { return .notFound }
        let done = DispatchSemaphore(value: 0)
        let box = FloatMobileOutcomeBox()
        DispatchQueue.main.async {
            FloatControllerTools.performResume(paneID: paneID) { outcome in
                switch outcome {
                case .resumed, .launched: box.set(.ok)
                case .refused(let reason): box.set(.refused(reason))
                }
                done.signal()
            }
        }
        guard done.wait(timeout: .now() + resumeTimeout) == .success else { return .failed("재개 결과를 시간 안에 받지 못했어") }
        return box.value ?? .failed("재개 결과를 받지 못했어")
    }

    static func switchAccountRefusal(client: FloatClient?, liveClaude: Bool, sessionID: String?) -> String? {
        guard client == nil || client == .claude,
              liveClaude || sessionID?.isEmpty == false else { return "Claude 세션이 있는 패널만 계정을 바꿀 수 있어" }
        return nil
    }

    /// pane_switch_account: the pane's Claude session moves to the named login.
    static func switchAccount(paneID: String, profileID: String) -> FloatMobileCommandOutcome {
        onMain {
            guard let pane = FloatControllerTools.surface(paneID) else { return .notFound }
            if let reason = FloatClientAdapters.readinessRefusal(for: pane.floatLaunch?.client) {
                return .refused(reason)
            }
            let liveClaude = FloatPaneRoots.shared.root(for: paneID).flatMap { root in
                FloatPeerAuth.liveClaudeStartMicros(paneID: paneID, root: root,
                                                    trusted: FloatPeerAuth.trustedClaudeExecutables(),
                                                    in: FloatProcessTable.candidates())
            } != nil
            if let reason = switchAccountRefusal(client: pane.floatLaunch?.client, liveClaude: liveClaude,
                                                 sessionID: FloatUsageMonitor.shared.byPane[paneID]?.sessionID) {
                return .refused(reason)
            }
            guard let profile = FloatProfileStore.shared.exactProfile(id: profileID) else { return .invalid("그런 계정이 없어") }
            switch FloatAccountSwitcher.switchPane(pane, to: profile, reason: .manual) {
            case .accepted: return .ok
            case .refused(let reason), .deferred(let reason): return .refused(reason)
            }
        }
    }

    /// The open permission dialog of an asking pane, masked like the `permission_prompt` event.
    static func prompt(paneID: String) -> [String: Any]? {
        onMain {
            guard let state = FloatUsageMonitor.shared.states[paneID], FloatPermissionWatch.isPermissionWait(state),
                  let prompt = FloatPermissionWatch.current(paneID: paneID) else { return nil }
            let mask = { (text: String) in FloatRedact.redact(FloatSecretRegistry.shared.scrub(text)) }
            return ["hash": prompt.hash, "title": mask(prompt.title), "detail": mask(prompt.detail), "question": mask(prompt.question),
                    "options": prompt.options.map { ["number": $0.number, "label": mask($0.label)] as [String: Any] }]
        }
    }

    /// The logins a pane can move to: id and name only.
    static func profiles() -> [[String: Any]] {
        onMain { FloatProfileStore.shared.all.map { ["profileID": $0.id, "profileName": $0.name] } }
    }
}

final class FloatMobileOutcomeBox {
    private let lock = NSLock()
    private var stored: FloatMobileCommandOutcome?
    func set(_ outcome: FloatMobileCommandOutcome) { lock.lock(); stored = outcome; lock.unlock() }
    var value: FloatMobileCommandOutcome? { lock.lock(); defer { lock.unlock() }; return stored }
}
