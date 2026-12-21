import CryptoKit
import Foundation

struct RemotePushRegistration: Equatable {
    let token: String
    let environment: String
    let preview: Bool
    static func hex(_ token: Data) -> String { token.map { String(format: "%02x", $0) }.joined() }
    var body: [String: Any] { ["token": token, "env": environment, "preview": preview] }
    func fingerprint(mac: PairedMac) -> String {
        let text = [mac.host, String(mac.port), mac.device, mac.macKx, token, environment, String(preview)].joined(separator: "|")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Persist only a digest of the last successful registration, never the APNs token itself.
struct RemotePushBook {
    var registered: String?
    func needsRegistration(_ registration: RemotePushRegistration, mac: PairedMac) -> Bool {
        registered != registration.fingerprint(mac: mac)
    }
    mutating func accepted(_ registration: RemotePushRegistration, mac: PairedMac) {
        registered = registration.fingerprint(mac: mac)
    }
}

struct RemoteNotificationRoute: Equatable {
    enum Destination: String { case chat, ask, decision, screens, alerts }
    let destination: Destination
    let id: String
    /// Another host's chat (`kind` chat only); nil = this Mac.
    let host: String?

    init(destination: Destination, id: String, host: String? = nil) {
        self.destination = destination
        self.id = id
        self.host = host
    }

    init?(_ payload: [AnyHashable: Any]) {
        guard let kind = payload["kind"] as? String, let id = payload["id"] as? String,
              (1...64).contains(id.count), id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }),
              let level = payload["level"] as? String, ["normal", "urgent"].contains(level) else { return nil }
        switch kind {
        case "chat": destination = .chat
        case "ask": destination = .ask
        case "decision": destination = .decision
        case "pane": destination = .screens
        case "alert": destination = .alerts
        default: return nil
        }
        if let raw = payload["host"] {
            guard destination == .chat, let name = raw as? String, RemoteHostChat.validHost(name) else { return nil }
            host = name
        } else { host = nil }
        self.id = id
    }
}

extension RemoteClient {
    func registerPush(_ registration: RemotePushRegistration) async throws {
        _ = try await request("POST", "/v1/push/register", json: registration.body, write: true)
    }
}
