import Foundation

/// 「알림」 tab: automated owner alerts, never mixed into the chat list.
extension AppModel {
    /// Rows after the one the owner last marked read (all of them when none or it is gone).
    var unreadAlerts: Int {
        guard let read = alertsReadUpTo, let index = alerts.firstIndex(where: { $0.id == read }) else { return alerts.count }
        return alerts.count - index - 1
    }

    /// Loads every stored alert page by page, then follows the `alerts` topic from the last cursor.
    func loadAlerts() async {
        guard let client else { return }
        do {
            var rows: [RemoteAlert] = []
            var cursor: String?
            // At most 2000 rows on the Mac: ten full pages.
            for _ in 0..<10 {
                let page = try await client.alerts(cursor: cursor)
                guard self.client === client else { return }
                rows = Self.merged(rows, page.alerts)
                cursor = page.cursor
                if page.alerts.count < 200 { break }
            }
            alerts = rows
            if let cursor { alertsCursor = cursor }
            alertsProblem = nil
            alertsUnsupported = false
            client.wsSend(["t": "sub", "topic": "alerts", "cursor": alertsCursor])
        } catch {
            guard self.client === client else { return }
            alertsProblem = Self.describe(error)
            // An older Mac without the route: the room list leaves 알림 out.
            if case RemoteClientError.server(404, _) = error { alertsUnsupported = true }
        }
    }

    /// One row from the `alerts` topic. A deduped repeat (same id, higher count) replaces its row.
    func receivedAlert(_ alert: RemoteAlert, cursor: String?) {
        if let cursor { alertsCursor = cursor }
        alerts = Self.merged(alerts, [alert])
    }

    /// 「모두 읽음」: everything shown so far is read here, and the Mac gets the read marker.
    func markAllAlertsRead() async {
        guard let last = alerts.last else { return }
        alertsReadUpTo = last.id
        guard let client else { return }
        try? await client.ackAlerts(upTo: last.id)
    }

    static func merged(_ rows: [RemoteAlert], _ new: [RemoteAlert]) -> [RemoteAlert] {
        var out = rows
        for alert in new {
            if let index = out.firstIndex(where: { $0.id == alert.id }) {
                out[index] = alert
            } else {
                out.append(alert)
            }
        }
        return out
    }
}
