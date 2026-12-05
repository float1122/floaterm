import Foundation
import LocalAuthentication
import OSLog

/// What one owner-presence check ended with. Only `.approved` approves anything.
enum FloatOwnerPresenceResult: Equatable {
    case approved
    /// Wrong finger or password, not available, or any other error.
    case failed
    /// The owner (or the system) closed the prompt.
    case cancelled
}

/// Proof that the owner is at this Mac, asked before an owner-only Mac button acts. A pane's child process
/// inherits Floaterm's Accessibility trust and can press any button of Floaterm's own windows; it cannot
/// pass Touch ID or type into the system password sheet. Injectable so tests use a fake.
protocol FloatOwnerPresence {
    /// Calls `completion` once, on the main thread.
    func verify(reason: String, completion: @escaping (FloatOwnerPresenceResult) -> Void)
}

/// Touch ID, Apple Watch or the login password (`.deviceOwnerAuthentication`, so the password fallback works).
struct FloatLocalOwnerPresence: FloatOwnerPresence {
    private static let logger = Logger(subsystem: "do.float.term", category: "owner")

    func verify(reason: String, completion: @escaping (FloatOwnerPresenceResult) -> Void) {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            Self.logger.error("owner presence unavailable: \(error?.code ?? 0, privacy: .public)")
            return DispatchQueue.main.async { completion(.failed) }
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, error in
            let result = Self.result(ok: ok, error: error)
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Pure: the LocalAuthentication answer as a presence result.
    static func result(ok: Bool, error: Error?) -> FloatOwnerPresenceResult {
        if ok { return .approved }
        switch (error as? LAError)?.code {
        case .userCancel?, .appCancel?, .systemCancel?: return .cancelled
        default: return .failed
        }
    }
}

enum FloatOwnerPresenceGate {
    /// The app-wide check. The unit-test host never shows a system prompt: it fails closed there.
    static var shared: FloatOwnerPresence = FloatTerm.isUnitTestHost ? FailClosed() : FloatLocalOwnerPresence()

    struct FailClosed: FloatOwnerPresence {
        func verify(reason: String, completion: @escaping (FloatOwnerPresenceResult) -> Void) {
            DispatchQueue.main.async { completion(.failed) }
        }
    }

    /// An owner button press: a "no" goes through at once (refusing needs no proof); a "yes" goes through only
    /// after the presence check approves. Failure or cancel turns the yes into a no.
    static func confirm(_ yes: Bool, reason: String, presence: FloatOwnerPresence = shared,
                        done: @escaping (Bool) -> Void) {
        guard yes else { return done(false) }
        presence.verify(reason: reason) { done($0 == .approved) }
    }
}
