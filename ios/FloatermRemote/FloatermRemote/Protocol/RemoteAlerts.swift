import Foundation

/// One automated owner alert (the 「알림」 tab): from GET /v1/alerts and the `alerts` WebSocket topic.
/// Never a chat message. Display only.
struct RemoteAlert: Identifiable, Equatable {
    enum Severity: String { case info, warn, critical }

    let id: String
    let ts: String
    let kind: String
    let severity: Severity
    let title: String
    let body: String
    let dedupKey: String?
    let source: String?
    let count: Int

    init?(_ object: [String: Any]) {
        guard let id = object["id"] as? String, (1...64).contains(id.count), id.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
              }),
              let ts = object["ts"] as? String, let kind = object["kind"] as? String,
              let severity = (object["severity"] as? String).flatMap(Severity.init(rawValue:)),
              let title = object["title"] as? String else { return nil }
        var count = 1
        if let raw = object["count"] {
            guard let number = raw as? Int, number >= 1 else { return nil }
            count = number
        }
        self.id = id
        self.ts = ts
        self.kind = kind
        self.severity = severity
        self.title = title
        body = object["body"] as? String ?? ""
        dedupKey = object["dedupKey"] as? String
        source = object["source"] as? String
        self.count = count
    }
}

struct RemoteAlertPage {
    let alerts: [RemoteAlert]
    let cursor: String
}

extension RemoteClient {
    /// At most 200 rows after `cursor` (from the start without one), oldest first. Bad rows are dropped.
    func alerts(cursor: String? = nil) async throws -> RemoteAlertPage {
        var target = "/v1/alerts?limit=200"
        if let cursor { target += "&cursor=\(Self.query(cursor))" }
        let object = try await request("GET", target)
        let rows = (object["alerts"] as? [Any] ?? []).compactMap { ($0 as? [String: Any]).flatMap(RemoteAlert.init) }
        return RemoteAlertPage(alerts: rows, cursor: object["cursor"] as? String ?? "")
    }

    /// 「모두 읽음」: the read marker, with the everyday key.
    func ackAlerts(upTo: String) async throws {
        _ = try await request("POST", "/v1/alerts/ack", json: ["upTo": upTo])
    }
}
