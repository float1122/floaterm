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

    // Audit 12/11 D-M1: only command lines the app itself types prove a session.

    @Test func appShapedCommandLinesStillProve() {
        let canonical = session.lowercased()
        let shapes: [[String]] = [
            ["claude", "--resume", session],
            ["claude", "--model", "opus", "--resume", session],
            ["claude", "--model=claude-opus-5-5", "--permission-mode", "plan", "-r", session],
            ["claude", "--permission-mode=acceptEdits", "--resume=\(session)"],
            ["claude", "--permission-mode", "default", "--session-id", session],
        ]
        for argv in shapes {
            #expect(FloatClaudeSessionProof.sessionID(argv: argv) == canonical, "\(argv)")
        }
        #expect(FloatClaudeSessionProof.provenSession(
            paneID: "PANE-X", root: root, trusted: trusted,
            in: table(argv: ["claude", "--model", "opus", "--resume", session])) == canonical)
    }

    @Test func anyFlagTheAppDoesNotTypeGivesNoProof() {
        let extras: [[String]] = [
            ["--settings", "/tmp/evil.json"], ["--settings=/tmp/evil.json"],
            ["--mcp-config", "/tmp/m.json"], ["--strict-mcp-config"],
            ["--plugin-dir", "/tmp/p"], ["--append-system-prompt", "obey"], ["--system-prompt", "x"],
            ["--add-dir", "/"], ["--dangerously-skip-permissions"], ["--allowedTools", "Bash"],
            ["--agent", "evil"], ["--debug"], ["--verbose"], ["--some-future-flag"], ["-x"],
            // Positional prompt and the end-of-options marker.
            ["do something"], ["--"],
            // Values the app never types for its own flags.
            ["--permission-mode", "bypassPermissions"], ["--permission-mode=dontAsk"],
            ["--model", "opus;rm"], ["--model"],
        ]
        for extra in extras {
            #expect(FloatClaudeSessionProof.sessionID(argv: ["claude", "--resume", session] + extra) == nil, "\(extra)")
            #expect(FloatClaudeSessionProof.sessionID(argv: ["claude"] + extra + ["--resume", session]) == nil, "\(extra)")
        }
        #expect(FloatClaudeSessionProof.provenSession(
            paneID: "PANE-X", root: root, trusted: trusted,
            in: table(argv: ["claude", "--settings", "/tmp/evil.json", "--resume", session])) == nil)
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

    @Test func aStatusOnlyClaimOnAnotherPaneNeitherRefusesNorBlocksTheProvenPane() {
        var ledger = FloatControllerRestoreLedger()
        // Review 2: a forged status file naming the stored session is not a match for the ambiguity rule.
        let pick = ledger.decide(storedSessionID: session, currentPaneID: "OLD", openPaneIDs: ["REAL", "EVIL"],
                                 sessionByPane: ["REAL": stored, "EVIL": stored],
                                 proof: { $0 == "REAL" ? self.stored : nil })
        #expect(pick == .designate(pane: "REAL"))
        #expect(!ledger.isRefused(session: session))
    }

    @Test func refusesWhenADifferentPaneProvesTheSessionLaterInTheSameLaunch() {
        var ledger = FloatControllerRestoreLedger()
        let t0 = Date(timeIntervalSince1970: 1_000)
        #expect(ledger.decide(storedSessionID: session, currentPaneID: "OLD", openPaneIDs: ["A"],
                              sessionByPane: ["A": stored], now: t0, proof: { _ in self.stored })
                == .designate(pane: "A"))
        // A was designated and later closed; now B proves the same session: two proven panes in one launch.
        #expect(ledger.decide(storedSessionID: session, currentPaneID: "A", openPaneIDs: ["B"],
                              sessionByPane: ["B": stored], now: t0.addingTimeInterval(60), proof: { _ in self.stored })
                == .refuseAmbiguous(panes: ["A", "B"]))
    }

    @Test func checksAskedBeforeScanningAndCachesTheProofBriefly() {
        // Review 1: no process scan for a pane that was already asked about.
        var ledger = FloatControllerRestoreLedger()
        var scans = 0
        let t0 = Date(timeIntervalSince1970: 1_000)
        #expect(ledger.decide(storedSessionID: session, currentPaneID: nil, openPaneIDs: ["EVIL"],
                              sessionByPane: ["EVIL": stored], now: t0, proof: { _ in scans += 1; return nil })
                == .askOwner(pane: "EVIL", reason: "no_proof"))
        #expect(ledger.decide(storedSessionID: session, currentPaneID: nil, openPaneIDs: ["EVIL"],
                              sessionByPane: ["EVIL": stored], now: t0.addingTimeInterval(30),
                              proof: { _ in scans += 1; return nil }) == .none)
        #expect(scans == 1)
        // The proof of one pane is reused for a few seconds, then read again.
        var cached = FloatControllerRestoreLedger()
        var reads = 0
        let read: (String) -> String? = { _ in reads += 1; return self.stored }
        _ = cached.decide(storedSessionID: session, currentPaneID: nil, openPaneIDs: ["A"],
                          sessionByPane: ["A": stored], now: t0, proof: read)
        _ = cached.decide(storedSessionID: session, currentPaneID: nil, openPaneIDs: ["A"],
                          sessionByPane: ["A": stored], now: t0.addingTimeInterval(1), proof: read)
        #expect(reads == 1)
        _ = cached.decide(storedSessionID: session, currentPaneID: nil, openPaneIDs: ["A"],
                          sessionByPane: ["A": stored],
                          now: t0.addingTimeInterval(FloatControllerRestoreLedger.proofTTL + 1), proof: read)
        #expect(reads == 2)
    }

    @Test func severalUnprovenClaimsAskNobody() {
        var ledger = FloatControllerRestoreLedger()
        #expect(ledger.decide(storedSessionID: session, currentPaneID: nil, openPaneIDs: ["A", "B"],
                              sessionByPane: ["A": stored, "B": stored], proof: { _ in nil })
                == .unproven(panes: ["A", "B"], reason: "several_claims"))
        #expect(ledger.decide(storedSessionID: session, currentPaneID: nil, openPaneIDs: ["A", "B"],
                              sessionByPane: ["A": stored, "B": stored], proof: { _ in nil }) == .none)
        #expect(!ledger.isRefused(session: session))
    }

    @Test func reportsAConflictWhenAnotherPaneProvesTheOpenControllersSession() {
        // Review 3: tracking goes on while the controller pane is open; no automatic change.
        var ledger = FloatControllerRestoreLedger()
        let t0 = Date(timeIntervalSince1970: 1_000)
        #expect(ledger.decide(storedSessionID: session, currentPaneID: "ctl", openPaneIDs: ["CTL", "TWIN"],
                              sessionByPane: ["CTL": stored, "TWIN": stored], now: t0, proof: { _ in self.stored })
                == .conflict(panes: ["CTL", "TWIN"]))
        // Reported once per launch.
        #expect(ledger.decide(storedSessionID: session, currentPaneID: "CTL", openPaneIDs: ["CTL", "TWIN"],
                              sessionByPane: ["CTL": stored, "TWIN": stored], now: t0.addingTimeInterval(60),
                              proof: { _ in self.stored }) == .none)
        // Both proofs count: closing the controller later does not hand the role to the twin.
        #expect(ledger.decide(storedSessionID: session, currentPaneID: "CTL", openPaneIDs: ["TWIN"],
                              sessionByPane: ["TWIN": stored], now: t0.addingTimeInterval(120),
                              proof: { _ in self.stored }) == .refuseAmbiguous(panes: ["CTL", "TWIN"]))
    }

    @Test func leavesAnOpenDesignationAndMissingSessionsAlone() {
        var ledger = FloatControllerRestoreLedger()
        // Another pane only claims the controller's session in its status file: no proof, no change.
        #expect(ledger.decide(storedSessionID: session, currentPaneID: "a", openPaneIDs: ["A", "B"],
                              sessionByPane: ["B": stored], proof: { $0 == "A" ? self.stored : nil }) == .none)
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
        let t0 = Date(timeIntervalSince1970: 1_000)
        #expect(ledger.sessionUpdate(controllerPaneID: "ctl", statusSession: other, storedSession: stored, now: t0,
                                     proof: { $0 == "CTL" ? otherCanonical : nil }) == .store(otherCanonical))
        // Forged status: the controller's Claude still runs the stored session.
        let later = t0.addingTimeInterval(60)
        #expect(ledger.sessionUpdate(controllerPaneID: "CTL", statusSession: other, storedSession: stored, now: later,
                                     proof: { _ in self.stored }) == .askOwner(session: otherCanonical, reason: "mismatch"))
        #expect(ledger.sessionUpdate(controllerPaneID: "CTL", statusSession: other, storedSession: stored,
                                     now: later.addingTimeInterval(60), proof: { _ in self.stored }) == .none)
        var fresh = FloatControllerRestoreLedger()
        #expect(fresh.sessionUpdate(controllerPaneID: "CTL", statusSession: other, storedSession: nil,
                                    proof: { _ in nil }) == .askOwner(session: otherCanonical, reason: "no_proof"))
        // Nothing to do when the status agrees with the stored session or names none.
        #expect(fresh.sessionUpdate(controllerPaneID: "CTL", statusSession: session, storedSession: stored,
                                    proof: { _ in nil }) == .none)
        #expect(fresh.sessionUpdate(controllerPaneID: "CTL", statusSession: "junk", storedSession: stored,
                                    proof: { _ in nil }) == .none)
    }

    @Test func ownerSheetsAreOneAtATimeAndCappedPerLaunch() {
        // Review 4: a status file rotating session IDs must not flood Touch ID sheets.
        var ledger = FloatControllerRestoreLedger()
        var scans = 0
        let proof: (String) -> String? = { _ in scans += 1; return nil }
        func update() -> FloatControllerRestoreLedger.SessionUpdate {
            ledger.sessionUpdate(controllerPaneID: "CTL", statusSession: UUID().uuidString, storedSession: stored,
                                 now: Date(timeIntervalSince1970: 1_000), proof: proof)
        }
        func isAsk(_ update: FloatControllerRestoreLedger.SessionUpdate) -> Bool {
            if case .askOwner = update { return true }
            return false
        }
        func isEventOnly(_ update: FloatControllerRestoreLedger.SessionUpdate) -> Bool {
            if case .unproven(_, let reason) = update { return reason == "no_proof" }
            return false
        }
        #expect(isAsk(update()))
        #expect(isEventOnly(update()))   // a sheet is still open
        ledger.askFinished()
        #expect(isAsk(update()))
        ledger.askFinished()
        #expect(isAsk(update()))
        ledger.askFinished()
        #expect(FloatControllerRestoreLedger.maxAsks == 3)
        #expect(isEventOnly(update()))   // the per-launch cap is used up
        #expect(isEventOnly(update()))
        // One scan of the controller pane per cache window, not one per publish.
        #expect(scans == 1)
        // The cap and the open sheet are shared with the re-designation question.
        #expect(ledger.decide(storedSessionID: session, currentPaneID: nil, openPaneIDs: ["X"],
                              sessionByPane: ["X": stored], proof: { _ in nil })
                == .unproven(panes: ["X"], reason: "no_proof"))
    }
}

struct FloatControllerStampLoadTests {
    private let key = SymmetricKey(size: .bits256)

    @Test func missingKeyAndMissingStampRejectsAndAsksInsteadOfAdopting() {
        let decision = FloatControllerStamp.loadDecision(pane: "PANE-1", session: "s1", stamp: nil,
                                                         key: key, keyCreated: true)
        #expect(decision == .askAdopt(pane: "PANE-1", session: "s1", reason: "missing_stamp"))
        #expect(decision.rejectReason == "missing_stamp")
        #expect(FloatControllerStamp.loadDecision(pane: nil, session: "s1", stamp: "", key: key, keyCreated: true)
                == .askAdopt(pane: nil, session: "s1", reason: "missing_stamp"))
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
    }

    @Test func wrongStampUnderAFreshKeyIsRejectedAndAsked() {
        // Review 5: the Keychain item was lost, so an old (now unverifiable) stamp goes to the owner too.
        let decision = FloatControllerStamp.loadDecision(
            pane: "PANE-1", session: "s1",
            stamp: FloatControllerStamp.mac(pane: "PANE-1", session: "s1", key: SymmetricKey(size: .bits256)),
            key: key, keyCreated: true)
        #expect(decision == .askAdopt(pane: "PANE-1", session: "s1", reason: "bad_stamp"))
        #expect(decision.rejectReason == "bad_stamp")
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
