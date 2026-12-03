import CoreFoundation
import Foundation

struct RemoteDashboardCard: Identifiable, Equatable {
    struct Row: Equatable {
        let label: String
        let values: [Double?]
    }

    let key: String
    let title: String
    let rows: [Row]
    let now: Double?
    let note: String?
    let updatedAt: String?
    let error: String?
    var id: String { key }

    static func validKey(_ key: String) -> Bool {
        (1...32).contains(key.utf8.count)
            && key.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
    }

    init?(_ object: [String: Any]) {
        guard let key = object["key"] as? String, Self.validKey(key) else { return nil }
        self.key = key
        if let error = object["error"] as? String {
            guard ["collector_failed", "timeout", "invalid_output"].contains(error) else { return nil }
            title = key
            rows = []
            now = nil
            note = nil
            updatedAt = nil
            self.error = error
            return
        }
        guard let title = object["title"] as? String, !title.isEmpty, title.count <= 80,
              let items = object["rows"] as? [[String: Any]], items.count <= 100,
              Self.numeric(object["now"]),
              object["note"] is NSNull || (object["note"] as? String).map({ $0.count <= 1000 }) == true,
              let updatedAt = object["updatedAt"] as? String, updatedAt.count <= 32,
              ISO8601DateFormatter().date(from: updatedAt) != nil else { return nil }
        var rows: [Row] = []
        for item in items {
            guard let label = item["label"] as? String, !label.isEmpty, label.count <= 80,
                  ["today", "yesterday", "d7", "total"].allSatisfy({ Self.numeric(item[$0]) }) else { return nil }
            rows.append(Row(label: label, values: ["today", "yesterday", "d7", "total"].map { (item[$0] as? NSNumber)?.doubleValue }))
        }
        self.title = title
        self.rows = rows
        now = (object["now"] as? NSNumber)?.doubleValue
        note = object["note"] as? String
        self.updatedAt = updatedAt
        error = nil
    }

    private static func numeric(_ value: Any?) -> Bool {
        if value is NSNull { return true }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.doubleValue.isFinite
    }

    var errorText: String? {
        switch error {
        case "timeout": "수집 시간이 초과됐어"
        case "invalid_output": "카드 데이터 형식이 맞지 않아"
        case "collector_failed": "카드를 수집하지 못했어"
        default: nil
        }
    }

    static func display(_ number: Double?) -> String {
        number.map { $0.formatted(.number.precision(.fractionLength(0...2))) } ?? "—"
    }
}

struct RemoteDashboard {
    let cards: [RemoteDashboardCard]
    let collectorsDisabled: String?

    static func disabledReason(_ object: [String: Any]) -> String? {
        object["collectorsDisabled"] as? String == "folder_not_private" ? "folder_not_private" : nil
    }
}

extension RemoteClient {
    func dashboard() async throws -> RemoteDashboard {
        let list = try await request("GET", "/v1/dashboard")
        guard let items = list["cards"] as? [[String: Any]] else { throw RemoteClientError.malformed }
        var cards: [RemoteDashboardCard] = []
        for item in items {
            if let card = RemoteDashboardCard(item), card.error != nil {
                cards.append(card)
                continue
            }
            guard let key = item["key"] as? String, RemoteDashboardCard.validKey(key) else { throw RemoteClientError.malformed }
            let object = try await request("GET", "/v1/dashboard/\(key)")
            guard let card = RemoteDashboardCard(object), card.key == key else { throw RemoteClientError.malformed }
            cards.append(card)
        }
        guard Set(cards.map(\.key)).count == cards.count else { throw RemoteClientError.malformed }
        return RemoteDashboard(cards: cards, collectorsDisabled: RemoteDashboard.disabledReason(list))
    }
}
