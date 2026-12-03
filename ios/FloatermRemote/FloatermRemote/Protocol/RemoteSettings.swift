import CoreFoundation
import Foundation

enum RemoteSettingValue: Equatable {
    case bool(Bool), int(Int), string(String)

    var json: Any {
        switch self { case .bool(let value): value; case .int(let value): value; case .string(let value): value }
    }
    var text: String {
        switch self { case .bool(let value): value ? "켜짐" : "꺼짐"; case .int(let value): String(value); case .string(let value): value }
    }
}

struct RemoteSetting: Identifiable, Equatable {
    enum Kind: String { case bool, int, string, enumeration = "enum" }
    let key: String
    let type: Kind
    var value: RemoteSettingValue
    let range: ClosedRange<Int>?
    let options: [String]
    let writable: Bool
    var id: String { key }

    init?(_ object: [String: Any]) {
        guard let key = object["key"] as? String, !key.isEmpty,
              let rawType = object["type"] as? String, let type = Kind(rawValue: rawType),
              let writable = object["writable"] as? NSNumber, CFGetTypeID(writable) == CFBooleanGetTypeID() else { return nil }
        self.key = key
        self.type = type
        self.writable = writable.boolValue
        if let rawRange = object["range"] {
            guard let bounds = rawRange as? [Any], bounds.count == 2,
                  let low = Self.integer(bounds[0]), let high = Self.integer(bounds[1]), low <= high else { return nil }
            range = low...high
        } else { range = nil }
        options = object["options"] as? [String] ?? []
        switch type {
        case .bool:
            guard let number = object["value"] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            value = .bool(number.boolValue)
        case .int:
            guard let integer = Self.integer(object["value"]), range?.contains(integer) ?? true else { return nil }
            value = .int(integer)
        case .string, .enumeration:
            guard let text = object["value"] as? String, type != .enumeration || options.contains(text) else { return nil }
            value = .string(text)
        }
    }

    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return Int(number.stringValue)
    }
}

struct RemoteSettings: Equatable {
    struct Group: Identifiable, Equatable {
        let id: String
        let title: String
        var items: [RemoteSetting]
    }
    var revision: Int
    var groups: [Group]

    init?(_ object: [String: Any]) {
        guard RemoteSetting.integer(object["schemaVersion"]) == 1,
              let revision = RemoteSetting.integer(object["revision"]), revision >= 0,
              let groups = object["groups"] as? [[String: Any]] else { return nil }
        var decoded: [Group] = []
        for group in groups {
            guard let id = group["id"] as? String, let title = group["title"] as? String,
                  let items = group["items"] as? [[String: Any]] else { return nil }
            // Unknown future item types are omitted, while the rest of the group stays usable.
            decoded.append(Group(id: id, title: title, items: items.compactMap(RemoteSetting.init)))
        }
        let keys = decoded.flatMap { $0.items.map(\.key) }
        guard Set(decoded.map(\.id)).count == decoded.count, Set(keys).count == keys.count else { return nil }
        self.revision = revision
        self.groups = decoded
    }

    static let conflictMessage = "맥에서 바뀌었어, 다시 확인해 줘"
}

extension RemoteClient {
    func settings() async throws -> RemoteSettings {
        guard let settings = RemoteSettings(try await request("GET", "/v1/settings")) else { throw RemoteClientError.malformed }
        return settings
    }

    func patchSettings(revision: Int, changes: [String: RemoteSettingValue]) async throws -> Int {
        let response = try await request("PATCH", "/v1/settings", json: ["ifMatch": revision, "changes": changes.mapValues(\.json)], write: true, ifMatch: revision)
        guard let next = RemoteSetting.integer(response["revision"]), next > revision else { throw RemoteClientError.malformed }
        return next
    }
}
