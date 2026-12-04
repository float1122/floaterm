import Foundation

/// Verified lifecycle evidence for explicit pane clients. Main-thread owned.
/// Nothing here interprets terminal output or changes Claude's hook state.
final class FloatClientState {
    static let shared = FloatClientState()

    struct Record {
        let client: FloatClient
        let supervisor: FloatPaneRoot
        var process: FloatPaneRoot?
        var phase = "unknown"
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

    /// The socket has already authenticated this exact bundled helper in the pane tree.
    /// Lifecycle adds mode, launch argv, supervisor generation and child ancestry checks.
    /// Process lifecycle only: no turn completion or readiness is inferred here.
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
        guard var record = records[key], record.client == client, record.phase != "off",
              record.supervisor == FloatPaneRoot(pid: peer.pid, startTime: peerStart) else { return false }
        if event == "started" {
            guard record.process == nil, let pid = (args["pid"] as? NSNumber)?.int32Value,
                  let child = candidates.first(where: { $0.pid == pid }), child.parentPID == peer.pid,
                  let childStart = child.startTime, childStart >= peerStart, !child.isZombie else { return false }
            record.process = .init(pid: pid, startTime: childStart)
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
}
