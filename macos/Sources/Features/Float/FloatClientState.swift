import Foundation

/// Verified lifecycle evidence for explicit pane clients. Main-thread owned.
/// Nothing here interprets terminal output or changes Claude's hook state.
///
/// Phases: `unknown` (launched, or nothing verified yet: the TUI may be starting, showing its own
/// dialog such as the hooks review or an update prompt, or working), `done` (a Codex turn-complete
/// notify was verified and no Floaterm input was sent since), `running` (Floaterm sent text and its
/// turn has not been seen completing), `off` (the supervised client exited).
final class FloatClientState {
    static let shared = FloatClientState()

    struct Record {
        let client: FloatClient
        let supervisor: FloatPaneRoot
        var process: FloatPaneRoot?
        var phase = "unknown"
        /// Codex only: whether the supervisor chained Floaterm's notifier (nil = not reported).
        var notify: Bool?
        /// Digest of the text Floaterm last sent while `running`.
        var pending: String?
        /// Notifier processes already accepted (one report per notify process).
        var notifiers: [FloatPaneRoot] = []
        /// Codex only: the per-launch token the supervisor put in Codex's environment (`started`). A turn
        /// completion is accepted only with it; nil = no completion is ever accepted for this launch.
        var notifyToken: String?
    }

    static let agySendRefusal = "completion_signal_unavailable: agy 패널은 Floaterm이 확인할 수 있는 턴 완료 신호가 없어서 안 보냈어"
    static let notifyUnavailableRefusal = "codex_notify_unavailable: 이 Codex 실행은 사용자 notify 설정을 정확히 읽지 못해 Floaterm 완료 신호 없이 떴어. 안 보냈어"
    static func codexNotReady(_ phase: String) -> String {
        "codex_not_ready: Codex 턴 완료(notify)를 확인한 상태가 아니라서 안 보냈어 (state: \(phase))"
    }

    private let emit: (String, String, [String: Any]) -> Void

    init(emit: @escaping (String, String, [String: Any]) -> Void = {
        FloatEvents.record($0, paneID: $1, fields: $2)
    }) { self.emit = emit }

    private(set) var records: [String: Record] = [:]

    static func alive(_ identity: FloatPaneRoot, in candidates: [FloatProcessCandidate]) -> Bool {
        candidates.contains { $0.pid == identity.pid && $0.startTime == identity.startTime && !$0.isZombie }
    }

    /// Drop a closed pane's record.
    func forget(paneID: String) {
        records.removeValue(forKey: paneID.uppercased())
    }

    /// Drop records of panes that no longer exist (panes can close without telling us).
    func prune(exists: (String) -> Bool) {
        records = records.filter { exists($0.key) }
    }

    /// `off` only says the last supervised launch exited. It never proves the pane is
    /// idle now (a client can be started by hand afterwards); callers that act on it
    /// must check the pane shell separately.
    func phase(paneID: String, client: FloatClient?, candidates: [FloatProcessCandidate]) -> String {
        guard let record = records[paneID.uppercased()], record.client == client else { return "unknown" }
        if record.phase == "off" { return "off" }
        guard Self.alive(record.supervisor, in: candidates), record.process.map({ Self.alive($0, in: candidates) }) == true else {
            // Missing process evidence is not a successful exit or a completed turn.
            return "unknown"
        }
        return record.phase
    }

    /// pane_send_text gate for supervised panes (Claude panes never come here). nil = may send now.
    /// `force` is the Codex-only escape from a `running` that will never complete (usage limit, Esc,
    /// error, unmatched input): allowed only while the live supervised Codex reads `running`.
    /// It never opens `unknown`/`off`, a missing notifier, or agy.
    func sendRefusal(paneID: String, client: FloatClient?, program: String,
                     candidates: [FloatProcessCandidate], force: Bool = false) -> String? {
        guard program == "codex", client == .codex else { return Self.agySendRefusal }
        if let record = records[paneID.uppercased()], record.client == client,
           record.phase != "off", record.notify == false {
            return Self.notifyUnavailableRefusal
        }
        let phase = phase(paneID: paneID, client: client, candidates: candidates)
        if phase == "done" || (force && phase == "running") { return nil }
        return Self.codexNotReady(phase)
    }

    static let codexApprovalOnScreenRefusal = "codex_approval_on_screen: Codex 패널 화면에 승인 질문이 떠 있어서 force로도 안 보냈어. Enter가 그 질문을 승인할 수 있어"
    static let codexNotAtInputRefusal = "codex_not_at_input: Codex가 빈 입력줄에서 입력을 기다리는 화면인지 확인하지 못해서 force로도 안 보냈어. Enter가 다른 질문에 답할 수 있어"
    static let codexScrolledRefusal = "codex_screen_scrolled: Codex 패널 화면이 스크롤백을 보고 있어서 force로도 안 보냈어. 맨 아래 화면을 확인할 수 없어"
    static let codexScreenUnreadableRefusal = "codex_screen_unreadable: Codex 패널 화면을 지금 읽지 못해서 force로도 안 보냈어"

    /// The forced-send gate on a screen read right before sending (no cache). Fail-closed: nil only when the
    /// viewport is the live bottom screen, carries no Codex approval wording anywhere, and Codex sits at an
    /// empty input line (`codexReadyForInput`). Pure.
    static func forcedSendRefusal(viewport: String?, active: String?) -> String? {
        guard let viewport, let active, !viewport.isEmpty else { return codexScreenUnreadableRefusal }
        guard viewport == active else { return codexScrolledRefusal }
        if codexApprovalOnScreen(viewport) { return codexApprovalOnScreenRefusal }
        return codexReadyForInput(viewport) ? nil : codexNotAtInputRefusal
    }

    /// Prompt markers of Codex's input line (codex-cli 0.173.0 composer; older TUIs used a bar).
    static let codexComposerMarkers: Set<Character> = ["›", "▌"]
    /// Codex's own empty-composer placeholders (codex-cli 0.173.0), lowercased. Other text = not empty.
    static let codexComposerPlaceholders: Set<String> = ["ask codex to do anything", "ask a follow-up question"]
    /// Non-empty lines allowed below the input line (Codex's footer: shortcuts hint, context left).
    static let codexFooterLines = 3

    /// Pure, the positive signal: the last input-line marker on the screen starts an empty line (or Codex's
    /// placeholder), and below it are at most a few footer lines, none of them another marker or an option row.
    /// An approval or question view replaces the input line, and its selected row (`› 1. Yes…`) is not empty.
    static func codexReadyForInput(_ screen: String) -> Bool {
        let lines = screen.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let composer = lines.lastIndex(where: { $0.first.map(codexComposerMarkers.contains) == true }) else { return false }
        let below = lines[(composer + 1)...].filter { !$0.isEmpty }
        guard below.count <= codexFooterLines, !below.contains(where: isOptionRow) else { return false }
        let typed = lines[composer].dropFirst().trimmingCharacters(in: .whitespaces)
        return typed.isEmpty || codexComposerPlaceholders.contains(typed.lowercased())
    }

    /// `1. …`, `2) …` and similar numbered choice rows. Pure.
    private static func isOptionRow(_ line: String) -> Bool {
        line.range(of: #"^[\p{Pd}>*•]?\s*\d{1,2}[.)]\s"#, options: .regularExpression) != nil
    }

    /// Wording of Codex's own approval prompts (codex-cli 0.173.0 TUI), lowercased. A second layer under
    /// `codexReadyForInput`, checked over the whole screen.
    static let codexApprovalMarkers = [
        "would you like to run the following command",
        "would you like to make the following edits",
        "would you like to grant these permissions",
        "would you like to send input to",
        "do you want to approve network access",
        "needs your approval",
        "yes, proceed",
        "yes, just this once",
        "yes, and don't ask again",
        "no, and tell codex what to do differently",
        "no, continue without running it",
        "allow this request and continue",
        "allow for this session",
        "always allow",
        "do you want to proceed",
        "yes, provide the requested info",
        "yes, implement this plan",
        "yes, continue anyway",
    ]

    /// Pure: Codex approval wording anywhere on the screen. Screen text is untrusted, but a false match only
    /// refuses a forced send, so plain substring matching is enough here.
    static func codexApprovalOnScreen(_ screen: String) -> Bool {
        let text = screen.lowercased().replacingOccurrences(of: "’", with: "'")
        return codexApprovalMarkers.contains(where: text.contains)
    }

    /// After Floaterm typed `text` into a `done` (or, forced, `running`) Codex pane: `running` until a
    /// completion whose inputs include this text is verified. A forced send replaces the pending text.
    func noteSent(paneID: String, text: String, forced: Bool = false) {
        let key = paneID.uppercased()
        guard var record = records[key], record.phase == "done" || (forced && record.phase == "running") else { return }
        record.phase = "running"
        record.pending = FloatCodexNotify.digest(text)
        records[key] = record
    }

    /// The socket has already authenticated this exact bundled helper in the pane tree.
    /// Lifecycle adds mode, launch argv, supervisor generation and child ancestry checks.
    /// Turn completion is accepted only from a notifier descending from the live supervised Codex.
    func receive(paneID: String, client: FloatClient?, command: String, peerPID: Int32?,
                 args: [String: Any], candidates: [FloatProcessCandidate], helper: String,
                 clientDirectory: (String) -> String? = FloatShell.clientDirectory) -> Bool {
        guard let client, client == .codex || client == .gemini,
              let peer = candidates.first(where: { $0.pid == peerPID }),
              let peerStart = peer.startTime, !peer.isZombie else { return false }
        let key = paneID.uppercased()
        let event = args["event"] as? String
        if event == "launch" {
            let program = client == .codex ? "codex" : "agy"
            guard let words = try? FloatClientAdapters.LaunchAdapter.arguments(command: command, program: program) else { return false }
            let executable = clientDirectory(program).map { $0 + "/" + program } ?? program
            let expected = ["--client-run", executable]
                + FloatClientAdapters.LaunchAdapter.mcpArguments(program: program, paneID: paneID, helper: helper) + words
            guard Array(peer.args.argv.dropFirst()) == expected else { return false }
            // A recorded exit is final for that launch; a newly verified launch starts a fresh record.
            if let old = records[key], old.phase != "off", Self.alive(old.supervisor, in: candidates) { return false }
            records[key] = Record(client: client, supervisor: .init(pid: peer.pid, startTime: peerStart))
            return true
        }
        if event == "turn_complete" {
            return turnComplete(key: key, paneID: paneID, client: client, peer: peer, peerStart: peerStart,
                                args: args, candidates: candidates)
        }
        guard var record = records[key], record.client == client, record.phase != "off",
              record.supervisor == FloatPaneRoot(pid: peer.pid, startTime: peerStart) else { return false }
        if event == "started" {
            guard record.process == nil, let pid = (args["pid"] as? NSNumber)?.int32Value,
                  let child = candidates.first(where: { $0.pid == pid }), child.parentPID == peer.pid,
                  let childStart = child.startTime, childStart >= peerStart, !child.isZombie else { return false }
            record.process = .init(pid: pid, startTime: childStart)
            if client == .codex {
                record.notify = Self.bool(args["notify"])
                record.notifyToken = (args["token"] as? String).flatMap { FloatCodexNotify.isToken($0) ? $0 : nil }
            }
            records[key] = record
            return true
        }
        if event == "exited" {
            guard record.supervisor == FloatPaneRoot(pid: peer.pid, startTime: peerStart),
                  record.process.map({ !Self.alive($0, in: candidates) }) ?? true,
                  let code = args["exit_code"] as? Int, (0...255).contains(code),
                  let signal = args["signal"] as? Int, (0...127).contains(signal) else { return false }
            record.phase = "off"
            records[key] = record
            // Sibling event: existing claude_exited consumers keep their Claude-only resume policy.
            emit("client_exited", paneID, ["client": record.client.rawValue,
                "unexpected": code != 0 || signal != 0, "exit_code": code, "signal": signal])
            return true
        }
        return false
    }

    /// The peer is the `--client-notify` helper Codex ran. Payload thread/turn IDs are never used;
    /// the pane is the socket's verified pane, the process must be a direct child of that pane's
    /// live supervised Codex (the exact PID/start time the supervisor reported as `started`), and the
    /// report must carry the launch's notify token.
    private func turnComplete(key: String, paneID: String, client: FloatClient, peer: FloatProcessCandidate,
                              peerStart: Int64, args: [String: Any], candidates: [FloatProcessCandidate]) -> Bool {
        guard client == .codex, var record = records[key], record.client == client, record.phase != "off",
              record.notify == true, let process = record.process,
              Self.alive(record.supervisor, in: candidates), Self.alive(process, in: candidates),
              peer.args.argv.dropFirst().first == FloatCodexNotify.flag, peerStart >= process.startTime,
              let chain = FloatPeerAuth.ancestry(of: peer, reachingRoot: record.supervisor, in: candidates),
              chain.contains(where: { $0.pid == process.pid && $0.startTime == process.startTime }),
              // Codex runs its notify command itself: the notifier's parent must be the live supervised
              // Codex process. A deeper descendant (a tool command, a script Codex started) is refused.
              peer.parentPID == process.pid,
              // The parent check alone is not a boundary (a model-run single command can be a direct child
              // too): the report must carry this launch's token, which only Codex's own environment holds.
              FloatCodexNotify.tokensMatch(args["token"] as? String, record.notifyToken),
              let inputs = args["inputs"] as? [String], inputs.count <= FloatCodexNotify.maxInputs,
              inputs.allSatisfy(FloatCodexNotify.isDigest) else { return false }
        let notifier = FloatPaneRoot(pid: peer.pid, startTime: peerStart)
        guard !record.notifiers.contains(notifier) else { return false }
        record.notifiers = Array((record.notifiers + [notifier]).suffix(256))
        // A completion that does not include Floaterm's pending text belongs to an earlier or
        // human-typed turn; Floaterm's own turn is still in flight.
        let matched = record.pending.map { inputs.contains($0) }
        if matched != false {
            record.phase = "done"
            record.pending = nil
        }
        records[key] = record
        if matched != false {
            emit("client_turn_done", paneID, ["client": client.rawValue, "state": "done",
                                              "matched_send": matched == true])
        } else {
            // Visible to the controller (which may force a send); carries no text or digest.
            emit("client_turn_unmatched", paneID, ["client": client.rawValue, "state": "running"])
        }
        return true
    }

    private static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}
