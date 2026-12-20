import Foundation

/// One message one session sent another, from GET /v1/hub. Already masked by the Mac; display only.
struct RemoteHubMessage: Equatable, Hashable {
    static let keys: Set<String> = ["ts", "from", "to", "text", "via"]

    let ts: String
    let from: String
    let to: String
    let text: String
    let via: String

    /// Exactly the five keys, every one a string; ts, from, to and via not empty.
    init?(_ object: [String: Any]) {
        guard Set(object.keys) == Self.keys,
              let ts = object["ts"] as? String, !ts.isEmpty,
              let from = object["from"] as? String, !from.isEmpty,
              let to = object["to"] as? String, !to.isEmpty,
              let text = object["text"] as? String,
              let via = object["via"] as? String, !via.isEmpty else { return nil }
        self.ts = ts
        self.from = from
        self.to = to
        self.text = text
        self.via = via
    }

    /// Every name on the line: an owner reply's `to` lists several names joined by ", ".
    var names: [String] { [from] + to.components(separatedBy: ", ") }
}

struct RemoteHubPage {
    let messages: [RemoteHubMessage]
    let more: Bool
}

/// The sessions talking to each other: one thread per pair, either direction. The owner's own replies join the
/// thread of the names they went to, so the owner is never part of a thread's key.
struct RemoteHubThread: Identifiable, Equatable {
    /// The names other than "owner", sorted.
    let names: [String]
    /// Oldest first.
    let messages: [RemoteHubMessage]

    var id: String { names.joined(separator: "\u{1F}") }
    var title: String { names.count == 1 ? "오너 ↔ " + names[0] : names.joined(separator: " ↔ ") }
    /// Who a 「끼어들기」 reply goes to: the thread's names, never "owner", at most three.
    var replyTargets: [String] { Array(names.prefix(RemoteHub.maxReplyNames)) }
    var last: RemoteHubMessage? { messages.last }
}

enum RemoteHub {
    static let owner = "owner"
    static let maxReplyNames = 3

    /// Newest-first rows → threads, the newest thread first, each thread's messages oldest first.
    /// ISO timestamps from the Mac sort as text.
    static func threads(_ rows: [RemoteHubMessage]) -> [RemoteHubThread] {
        var groups: [[String]: [RemoteHubMessage]] = [:]
        for row in rows {
            let key = Array(Set(row.names.filter { $0 != owner && !$0.isEmpty })).sorted()
            guard !key.isEmpty else { continue }
            groups[key, default: []].append(row)
        }
        return groups.map { names, items in
            RemoteHubThread(names: names, messages: items.sorted { $0.ts < $1.ts })
        }
        .sorted { ($0.last?.ts ?? "") > ($1.last?.ts ?? "") }
    }

    /// Adds a page to what is shown, without repeats, newest first.
    static func merged(_ rows: [RemoteHubMessage], _ page: [RemoteHubMessage]) -> [RemoteHubMessage] {
        var seen = Set(rows)
        var out = rows
        for row in page where seen.insert(row).inserted { out.append(row) }
        return out.sorted { $0.ts > $1.ts }
    }
}

struct RemoteHubReplyResult: Equatable {
    let delivered: [String]
    let failed: [String]
}

extension RemoteClient {
    /// At most 100 rows older than `before` (the newest without it), newest first. Bad rows are dropped.
    func hub(before: String? = nil, limit: Int = 100) async throws -> RemoteHubPage {
        var target = "/v1/hub?limit=\(limit)"
        if let before { target += "&before=\(Self.query(before))" }
        let object = try await request("GET", target)
        let rows = (object["messages"] as? [Any] ?? []).compactMap { ($0 as? [String: Any]).flatMap(RemoteHubMessage.init) }
        return RemoteHubPage(messages: rows, more: object["more"] as? Bool ?? false)
    }

    /// 「끼어들기」: the owner's text reaches sessions, so the Face ID key signs it (like a chat send).
    func hubReply(to names: [String], text: String, clientID: String) async throws -> RemoteHubReplyResult {
        let object = try await request("POST", "/v1/hub/reply", json: ["to": names, "text": text, "clientID": clientID], write: true)
        return RemoteHubReplyResult(delivered: object["delivered"] as? [String] ?? [], failed: object["failed"] as? [String] ?? [])
    }
}
