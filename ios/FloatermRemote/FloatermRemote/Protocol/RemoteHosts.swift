import CoreFoundation
import Foundation

/// One computer from GET /v1/hosts: this Mac first, then the Mac's other hosts. Display fields only.
struct RemoteHost: Equatable {
    /// The Mac sends at most eight; anything past that is ignored.
    static let maxHosts = 8

    let name: String
    let os: String
    let isSelf: Bool
    let online: Bool
    let chat: Bool

    init(name: String, os: String, isSelf: Bool, online: Bool, chat: Bool = false) {
        self.name = name
        self.os = os
        self.isSelf = isSelf
        self.online = online
        self.chat = chat
    }

    /// Unknown keys are ignored. Present flags must be JSON booleans.
    init?(_ object: [String: Any]) {
        guard let name = object["name"] as? String, !name.isEmpty,
              let os = object["os"] as? String, !os.isEmpty else { return nil }
        guard ["self", "online", "chat"].allSatisfy({ key in
            object[key] == nil || Self.boolean(object[key]) != nil
        }) else { return nil }
        let isSelf = Self.boolean(object["self"]) ?? false
        let chat = Self.boolean(object["chat"]) ?? false
        guard !chat || isSelf || RemoteHostChat.validHost(name) else { return nil }
        self.init(name: name, os: os, isSelf: isSelf, online: Self.boolean(object["online"]) ?? false, chat: chat)
    }

    static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func list(_ object: [String: Any]) -> [RemoteHost] {
        let rows = (object["hosts"] as? [Any] ?? []).compactMap { ($0 as? [String: Any]).flatMap(RemoteHost.init) }
        return Array(rows.prefix(maxHosts))
    }
}

/// One chip in the chat's top bar.
struct HostChip: Equatable, Identifiable {
    let name: String
    let os: String
    let isSelf: Bool
    let online: Bool
    let selected: Bool
    let enabled: Bool

    var id: String { (isSelf ? "self:" : "host:") + name }

    var systemImage: String {
        switch os {
        case "windows": return "pc"
        case "linux": return "server.rack"
        default: return "desktopcomputer"
        }
    }
}

enum HostChips {
    /// The chips in the Mac's order. Without a usable answer (failed request, an older Mac, no self entry first)
    /// only this Mac shows, under the name the app already has for it.
    static func chips(_ hosts: [RemoteHost]?, pairedName: String?, selection: String? = nil) -> [HostChip] {
        guard let hosts, let first = hosts.first, first.isSelf else {
            return [HostChip(name: pairedName ?? "Mac", os: "macos", isSelf: true, online: true, selected: true, enabled: true)]
        }
        return hosts.enumerated().map { index, host in
            let me = index == 0
            let available = host.online && host.os != "windows"
            return HostChip(name: host.name, os: host.os, isSelf: me, online: me || available,
                            selected: me ? selection == nil : selection == host.name, enabled: me || (available && host.chat))
        }
    }
}

extension RemoteClient {
    /// The computers for the top bar, with the everyday key.
    func hosts() async throws -> [RemoteHost] {
        RemoteHost.list(try await request("GET", "/v1/hosts"))
    }
}

enum RemoteHostChat {
    static let maxText = 4000
    static let maxMessages = 50

    static func validHost(_ name: String) -> Bool {
        name.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]{0,39}\z"#, options: .regularExpression) != nil
    }

    static func message(_ row: [String: Any]) throws -> RemoteChatMessage {
        let fields: Set<String> = ["id", "from", "ts", "text"]
        guard Set(row.keys).isSubset(of: fields.union(["clientID"])),
              let id = row["id"] as? String, id.range(of: #"\A[A-Za-z0-9_-]{1,64}\z"#, options: .regularExpression) != nil,
              let from = row["from"] as? String, ["owner", "controller"].contains(from),
              let stamp = row["ts"] as? String, stamp.utf8.count <= 40, OfficeBridge.isoDate(stamp) != nil,
              let text = row["text"] as? String, text.count <= maxText,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.unicodeScalars.allSatisfy({ $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0) }) else {
            throw RemoteClientError.malformed
        }
        var clientID: String?
        if let raw = row["clientID"] {
            guard from == "owner", let value = raw as? String,
                  value.range(of: #"\A[A-Za-z0-9-]{8,64}\z"#, options: .regularExpression) != nil else {
                throw RemoteClientError.malformed
            }
            clientID = value
        }
        return RemoteChatMessage(id: id, from: from, ts: stamp, text: text, state: "delivered", clientID: clientID)
    }

    static func history(_ object: [String: Any]) throws -> [RemoteChatMessage] {
        guard Set(object.keys) == ["messages"], let rows = object["messages"] as? [[String: Any]],
              rows.count <= maxMessages else { throw RemoteClientError.malformed }
        let messages = try rows.map(message)
        guard Set(messages.map(\.id)).count == messages.count else { throw RemoteClientError.malformed }
        return messages
    }
}

extension RemoteClient {
    func hostChat(_ host: String) async throws -> [RemoteChatMessage] {
        guard RemoteHostChat.validHost(host) else { throw RemoteClientError.malformed }
        return try RemoteHostChat.history(try await request("GET", "/v1/hosts/\(host)/chat"))
    }

    func sendHostChat(_ host: String, text: String, clientID: String) async throws -> RemoteChatMessage {
        guard RemoteHostChat.validHost(host) else { throw RemoteClientError.malformed }
        let answer = try await request("POST", "/v1/hosts/\(host)/messages", json: ["text": text, "clientID": clientID], write: true)
        guard Set(answer.keys).isSubset(of: ["message", "duplicate"]),
              answer["duplicate"] == nil || RemoteHost.boolean(answer["duplicate"]) == true,
              let row = answer["message"] as? [String: Any] else { throw RemoteClientError.malformed }
        let stored = try RemoteHostChat.message(row)
        guard stored.from == "owner", stored.clientID == clientID else { throw RemoteClientError.malformed }
        return stored
    }
}
