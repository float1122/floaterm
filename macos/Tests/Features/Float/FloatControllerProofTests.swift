import CryptoKit
import Foundation
import Testing
@testable import Ghostty

/// Audit 12/11 H1 + M1: the controller designation is never restored or re-keyed from the forgeable
/// per-pane status files or unstamped defaults alone.
struct FloatClaudeSessionProofTests {
    private let session = "0F4514DD-BE2D-4987-A3BF-551DD04BD5F4"
    private let other = "1130a260-02b8-4d06-ab7c-37059e642635"
    private let trusted = ["/Users/x/.local/share/claude/versions/"]
    private let claudeExec = "/Users/x/.local/share/claude/versions/2.1.296"
    private let root = FloatPaneRoot(pid: 10, startTime: 100)

    private func proc(_ pid: Int32, parent: Int32, exec: String = "/bin/zsh", argv: [String]? = nil,
                      pane: String?) -> FloatProcessCandidate {
        let env = pane.map { ["PATH=/usr/bin", "FLOATTERM_PANE_ID=\($0)"] } ?? ["PATH=/usr/bin"]
        return FloatProcessCandidate(
            pid: pid, parentPID: parent,
            args: .init(execPath: exec, argv: argv ?? [(exec as NSString).lastPathComponent], environment: env),
            startTime: 100)
    }

    /// Launchd 1; pane X: shell 10 (start 100) -> claude 20 with `argv`.
    private func table(argv: [String], exec: String? = nil) -> [FloatProcessCandidate] {
        [
            proc(1, parent: 0, pane: nil),
            proc(10, parent: 1, pane: "PANE-X"),
            proc(20, parent: 10, exec: exec ?? claudeExec, argv: argv, pane: "PANE-X"),
        ]
    }

    @Test func readsTheSessionNamedOnTheClaudeCommandLine() {
        let canonical = session.lowercased()
        #expect(FloatClaudeSessionProof.sessionID(argv: ["claude", "--resume", session]) == canonical)
        #expect(FloatClaudeSessionProof.sessionID(argv: ["claude", "-r", session]) == canonical)
        #expect(FloatClaudeSessionProof.sessionID(argv: ["claude", "--resume=\(session)"]) == canonical)
        #expect(FloatClaudeSessionProof.sessionID(argv: ["claude", "--session-id", session]) == canonical)
        #expect(FloatClaudeSessionProof.sessionID(argv: ["claude", "--session-id=\(session)", "--model", "opus"]) == canonical)
    }

    @Test func provesNothingWithoutOneUnambiguousSession() {
        #expect(FloatClaudeSessionProof.sessionID(argv: ["claude"]) == nil)
        #expect(FloatClaudeSessionProof.sessionID(argv: ["claude", "--continue"]) == nil)
        #expect(FloatClaudeSessionProof.sessionID(argv: ["claude", "--resume"]) == nil)
        #expect(FloatClaudeSessionProof.sessionID(argv: ["claude", "--resume", "not-a-session"]) == nil)
        // A fork runs a new session, not the one it resumed from.
        #expect(FloatClaudeSessionProof.sessionID(argv: ["claude", "--resume", session, "--fork-session"]) == nil)
        // Two different sessions named: no proof.
        #expect(FloatClaudeSessionProof.sessionID(argv: ["claude", "--resume", session, "--session-id", other]) == nil)
        // After "--" everything is a positional prompt.
        #expect(FloatClaudeSessionProof.sessionID(argv: ["claude", "--", "--resume", session]) == nil)
        // argv[0] is never read as a flag.
        #expect(FloatClaudeSessionProof.sessionID(argv: ["--resume=\(session)"]) == nil)
    }

    @Test func provenSessionComesFromThePaneRootedTrustedClaudeOnly() {
        let canonical = session.lowercased()
        #expect(FloatClaudeSessionProof.provenSession(
            paneID: "PANE-X", root: root, trusted: trusted,
            in: table(argv: ["claude", "--resume", session])) == canonical)
        #expect(FloatClaudeSessionProof.provenSession(
            paneID: "pane-x", root: root, trusted: trusted,
            in: table(argv: ["claude", "--resume", session])) == canonical)
        // No recorded shell for the pane.
        #expect(FloatClaudeSessionProof.provenSession(
            paneID: "PANE-X", root: nil, trusted: trusted, in: table(argv: ["claude", "--resume", session])) == nil)
        // An untrusted binary that calls itself claude.
        #expect(FloatClaudeSessionProof.provenSession(
            paneID: "PANE-X", root: root, trusted: trusted,
            in: table(argv: ["claude", "--resume", session], exec: "/tmp/evil/claude")) == nil)
        // A claude outside the pane's shell tree that names the pane in its environment.
        let orphan = [proc(1, parent: 0, pane: nil), proc(10, parent: 1, pane: "PANE-X"),
                      proc(60, parent: 1, exec: claudeExec, argv: ["claude", "--resume", session], pane: "PANE-X")]
        #expect(FloatClaudeSessionProof.provenSession(paneID: "PANE-X", root: root, trusted: trusted, in: orphan) == nil)
        // Two top-level Claude processes in one pane: ambiguous.
        let two = table(argv: ["claude", "--resume", session])
            + [proc(21, parent: 10, exec: claudeExec, argv: ["claude", "--resume", session], pane: "PANE-X")]
        #expect(FloatClaudeSessionProof.provenSession(paneID: "PANE-X", root: root, trusted: trusted, in: two) == nil)
        // A child claude under the pane's claude does not count; the top-level one does.
        let nested = table(argv: ["claude"])
            + [proc(30, parent: 20, exec: claudeExec, argv: ["claude", "--resume", session], pane: "PANE-X")]
        #expect(FloatClaudeSessionProof.provenSession(paneID: "PANE-X", root: root, trusted: trusted, in: nested) == nil)
    }
}

struct FloatControllerRestoreLedgerTests {
    private let session = "0F4514DD-BE2D-4987-A3BF-551DD04BD5F4"
    private let other = "1130a260-02b8-4d06-ab7c-37059e642635"
    private var stored: String { session.lowercased() }

    @Test func forgedStatusWithoutProcessProofAsksTheOwnerOnceAndDoesNotDesignate() {
        var ledger = FloatControllerRestoreLedger()
        let first = ledger.decide(storedSessionID: session, currentPaneID: "OLD", openPaneIDs: ["EVIL"],
                                  sessionByPane: ["EVIL": stored], proof: { _ in nil })
        #expect(first == .askOwner(pane: "EVIL", reason: "no_proof"))
        // Later publishes for the same pane do not ask again (and never designate).
        let again = ledger.decide(storedSessionID: session, currentPaneID: "OLD", openPaneIDs: ["EVIL"],
                                  sessionByPane: ["EVIL": stored], proof: { _ in nil })
        #expect(again == .none)
    }

    @Test func proofForAnotherSessionAsksTheOwnerAsMismatch() {
        var ledger = FloatControllerRestoreLedger()
        let pick = ledger.decide(storedSessionID: session, currentPaneID: nil, openPaneIDs: ["EVIL"],
                                 sessionByPane: ["evil": stored], proof: { _ in other })
        #expect(pick == .askOwner(pane: "EVIL", reason: "mismatch"))
    }

    @Test func matchingProcessProofDesignates() {
        var ledger = FloatControllerRestoreLedger()
        var asked: [String] = []
        let pick = ledger.decide(storedSessionID: session, currentPaneID: "OLD", openPaneIDs: ["new-pane", "OTHER"],
                                 sessionByPane: ["new-pane": stored, "OTHER": other],
                                 proof: { asked.append($0); return $0 == "NEW-PANE" ? self.stored : nil })
        #expect(pick == .designate(pane: "NEW-PANE"))
        #expect(asked == ["NEW-PANE"])
    }

    @Test func refusesWhenTwoPanesMatchInOnePublish() {
        var ledger = FloatControllerRestoreLedger()
        let pick = ledger.decide(storedSessionID: session, currentPaneID: "OLD", openPaneIDs: ["A", "B"],
                                 sessionByPane: ["A": stored, "B": stored], proof: { _ in self.stored })
        #expect(pick == .refuseAmbiguous(panes: ["A", "B"]))
        #expect(ledger.isRefused(session: session))
        // Refusal holds for the rest of the launch, even with proof and one match.
        #expect(ledger.decide(storedSessionID: session, currentPaneID: "OLD", openPaneIDs: ["A"],
                              sessionByPane: ["A": stored], proof: { _ in self.stored }) == .none)
    }

    @Test func refusesWhenADifferentPaneMatchesLaterInTheSameLaunch() {
        var ledger = FloatControllerRestoreLedger()
        // The real pane matched first without proof (owner asked) ...
        #expect(ledger.decide(storedSessionID: session, currentPaneID: "OLD", openPaneIDs: ["REAL", "EVIL"],
                              sessionByPane: ["REAL": stored, "EVIL": other], proof: { _ in nil })
                == .askOwner(pane: "REAL", reason: "no_proof"))
        // ... then the forger overwrites the real pane's status and claims the session for itself.
        #expect(ledger.decide(storedSessionID: session, currentPaneID: "OLD", openPaneIDs: ["REAL", "EVIL"],
                              sessionByPane: ["REAL": other, "EVIL": stored], proof: { _ in self.stored })
                == .refuseAmbiguous(panes: ["EVIL", "REAL"]))
    }

    @Test func leavesAnOpenDesignationAndMissingSessionsAlone() {
        var ledger = FloatControllerRestoreLedger()
        #expect(ledger.decide(storedSessionID: session, currentPaneID: "a", openPaneIDs: ["A", "B"],
                              sessionByPane: ["B": stored], proof: { _ in self.stored }) == .none)
        #expect(ledger.decide(storedSessionID: nil, currentPaneID: nil, openPaneIDs: ["A"],
                              sessionByPane: ["A": stored], proof: { _ in self.stored }) == .none)
        #expect(ledger.decide(storedSessionID: session, currentPaneID: nil, openPaneIDs: ["A"],
                              sessionByPane: ["A": other], proof: { _ in self.stored }) == .none)
        // A closed pane's leftover status is not a match.
        #expect(ledger.decide(storedSessionID: session, currentPaneID: nil, openPaneIDs: ["A"],
                              sessionByPane: ["GONE": stored], proof: { _ in self.stored }) == .none)
    }

    @Test func storesANewControllerSessionOnlyWithProcessProof() {
        var ledger = FloatControllerRestoreLedger()
        let otherCanonical = other.lowercased()
        #expect(ledger.sessionUpdate(controllerPaneID: "ctl", statusSession: other, storedSession: stored,
                                     proof: { $0 == "CTL" ? otherCanonical : nil }) == .store(otherCanonical))
        // Forged status: the controller's Claude still runs the stored session.
        #expect(ledger.sessionUpdate(controllerPaneID: "CTL", statusSession: other, storedSession: stored,
                                     proof: { _ in self.stored }) == .askOwner(session: otherCanonical, reason: "mismatch"))
        #expect(ledger.sessionUpdate(controllerPaneID: "CTL", statusSession: other, storedSession: stored,
                                     proof: { _ in self.stored }) == .none)
        var fresh = FloatControllerRestoreLedger()
        #expect(fresh.sessionUpdate(controllerPaneID: "CTL", statusSession: other, storedSession: nil,
                                    proof: { _ in nil }) == .askOwner(session: otherCanonical, reason: "no_proof"))
        // Nothing to do when the status agrees with the stored session or names none.
        #expect(fresh.sessionUpdate(controllerPaneID: "CTL", statusSession: session, storedSession: stored,
                                    proof: { _ in nil }) == .none)
        #expect(fresh.sessionUpdate(controllerPaneID: "CTL", statusSession: "junk", storedSession: stored,
                                    proof: { _ in nil }) == .none)
    }
}

struct FloatControllerStampLoadTests {
    private let key = SymmetricKey(size: .bits256)

    @Test func missingKeyAndMissingStampRejectsAndAsksInsteadOfAdopting() {
        let decision = FloatControllerStamp.loadDecision(pane: "PANE-1", session: "s1", stamp: nil,
                                                         key: key, keyCreated: true)
        #expect(decision == .askAdopt(pane: "PANE-1", session: "s1"))
        #expect(decision.rejectReason == "missing_stamp")
        #expect(FloatControllerStamp.loadDecision(pane: nil, session: "s1", stamp: "", key: key, keyCreated: true)
                == .askAdopt(pane: nil, session: "s1"))
    }

    @Test func missingStampWithAnExistingKeyIsRejectedWithoutAsking() {
        let decision = FloatControllerStamp.loadDecision(pane: "PANE-1", session: "s1", stamp: nil,
                                                         key: key, keyCreated: false)
        #expect(decision == .reject(reason: "missing_stamp"))
        #expect(decision.rejectReason == "missing_stamp")
    }

    @Test func badStampIsRejected() {
        let forged = FloatControllerStamp.mac(pane: "EVIL", session: "s1", key: key)
        let decision = FloatControllerStamp.loadDecision(pane: "PANE-1", session: "s1", stamp: forged,
                                                         key: key, keyCreated: false)
        #expect(decision == .reject(reason: "bad_stamp"))
        // A stamp under a key that was just re-created never verifies either.
        #expect(FloatControllerStamp.loadDecision(pane: "PANE-1", session: "s1",
                                                  stamp: FloatControllerStamp.mac(pane: "PANE-1", session: "s1",
                                                                                  key: SymmetricKey(size: .bits256)),
                                                  key: key, keyCreated: true) == .reject(reason: "bad_stamp"))
    }

    @Test func validStampIsTrustedAndNothingStoredIsNothing() {
        let stamp = FloatControllerStamp.mac(pane: "PANE-1", session: "s1", key: key)
        let decision = FloatControllerStamp.loadDecision(pane: "PANE-1", session: "s1", stamp: stamp,
                                                         key: key, keyCreated: false)
        #expect(decision == .trust(pane: "PANE-1", session: "s1"))
        #expect(decision.rejectReason == nil)
        #expect(FloatControllerStamp.loadDecision(pane: nil, session: "", stamp: nil, key: key, keyCreated: true) == .none)
        #expect(FloatControllerStamp.loadDecision(pane: nil, session: nil, stamp: nil, key: key, keyCreated: true).rejectReason == nil)
    }

    @Test func ownerAskIsNeverShownInTheUnitTestHost() async {
        let granted = await withCheckedContinuation { continuation in
            FloatControllerOwnerAsk.liveAsk(.adopt(pane: "PANE-1", session: "s1")) { continuation.resume(returning: $0) }
        }
        #expect(granted == false)
    }
}
