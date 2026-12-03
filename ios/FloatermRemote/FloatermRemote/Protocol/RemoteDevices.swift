import CoreFoundation
import Foundation

/// The phone receives only the public device projection, never pairing keys or network identity.
struct RemoteDevice: Identifiable, Equatable {
    let id: String
    let name: String
    let pairedAt: String
    let expiresAt: String
    let lastSeen: String?
    let isSelf: Bool

    init?(_ object: [String: Any]) {
        let formatter = ISO8601DateFormatter()
        guard let id = object["id"] as? String, RemoteProtocol.isLowerHex(id, count: 16),
              let name = object["name"] as? String,
              let pairedAt = object["pairedAt"] as? String, formatter.date(from: pairedAt) != nil,
              let expiresAt = object["expiresAt"] as? String, formatter.date(from: expiresAt) != nil,
              let flag = object["self"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
        if let seen = object["lastSeen"] as? String {
            guard formatter.date(from: seen) != nil else { return nil }
            lastSeen = seen
        } else {
            guard object["lastSeen"] is NSNull else { return nil }
            lastSeen = nil
        }
        self.id = id
        self.name = name
        self.pairedAt = pairedAt
        self.expiresAt = expiresAt
        isSelf = flag.boolValue
    }
}

extension RemoteClient {
    func devices() async throws -> [RemoteDevice] {
        let response = try await request("GET", "/v1/devices")
        guard let rows = response["devices"] as? [[String: Any]] else { throw RemoteClientError.malformed }
        let devices = rows.compactMap(RemoteDevice.init)
        guard devices.count == rows.count, Set(devices.map(\.id)).count == devices.count,
              devices.filter(\.isSelf).count == 1 else { throw RemoteClientError.malformed }
        return devices
    }
}
