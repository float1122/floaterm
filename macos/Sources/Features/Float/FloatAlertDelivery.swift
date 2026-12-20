import Foundation

extension FloatAlerts {
    /// Push kind `alert`: critical → urgent (time-sensitive), warn/info → passive. The title is the preview the
    /// phone shows only when it opted in to previews.
    static func pushItem(_ row: Row) -> FloatMobilePush.Item {
        let critical = row.severity == "critical"
        return .init(kind: "alert", id: row.id, level: critical ? .urgent : .normal, preview: row.title, passive: !critical)
    }
}

/// Sends a new alert row to the paired phone. Alerts never leave the Mac by any other channel: when there is no
/// phone with a push token or APNs refused the push, the row stays in the store unchanged and is held in memory
/// (`pending`, at most `maxPending`, oldest dropped, one entry per id) for the next push target. Each hold records
/// `alert_held` with only `{id8, reason}`. An ack drops acked rows from `pending` at once. A critical alert still
/// unacked after `criticalAckWindow` gets nothing more: it stays unacked in the store. A deduped repeat is not
/// pushed again. Thread-safe.
final class FloatAlertDelivery {
    static let criticalAckWindow: TimeInterval = 5 * 60
    static let maxPending = 50
    /// Up to this many held rows are pushed one by one; more become one summary push.
    static let maxSinglePushes = 3

    private let store: FloatAlerts
    private let hasPushTarget: () -> Bool
    private let push: (FloatMobilePush.Item, @escaping (Bool) -> Void) -> Void
    private let record: (String, [String: Any]) -> Void
    private let now: () -> Date
    private let lock = NSLock()
    /// Rows the phone did not get, oldest first.
    private var pending: [FloatAlerts.Row] = []

    init(store: FloatAlerts, hasPushTarget: @escaping () -> Bool,
         push: @escaping (FloatMobilePush.Item, @escaping (Bool) -> Void) -> Void,
         record: @escaping (String, [String: Any]) -> Void = { _, _ in }, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.hasPushTarget = hasPushTarget
        self.push = push
        self.record = record
        self.now = now
    }

    /// Ids of the held rows, oldest first.
    var pendingIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return pending.map(\.id)
    }

    func deliver(_ result: FloatAlerts.PostResult) {
        guard case .created(let row) = result else { return }
        guard hasPushTarget() else { return hold(row, reason: "no_target") }
        push(FloatAlerts.pushItem(row)) { [weak self] ok in
            guard !ok else { return }
            self?.hold(row, reason: "push_refused")
        }
    }

    /// The store's ack moved: acked rows leave `pending`.
    func dropAcked() {
        lock.lock()
        let held = pending
        lock.unlock()
        let acked = Set(held.filter { store.isAcked($0.id) }.map(\.id))
        guard !acked.isEmpty else { return }
        lock.lock()
        pending.removeAll { acked.contains($0.id) }
        lock.unlock()
    }

    /// With a push target: up to `maxSinglePushes` held rows are pushed once each (`pushItem`), more become one
    /// "알림 N개" push with no row text. `pending` is emptied after the attempt; acked rows are never pushed.
    func tick() {
        lock.lock()
        let empty = pending.isEmpty
        lock.unlock()
        guard !empty, hasPushTarget() else { return }
        lock.lock()
        let held = pending
        pending.removeAll()
        lock.unlock()
        let rows = held.filter { !store.isAcked($0.id) }
        guard let last = rows.last else { return }
        if rows.count <= Self.maxSinglePushes {
            for row in rows { push(FloatAlerts.pushItem(row)) { _ in } }
            return
        }
        let critical = rows.contains { $0.severity == "critical" }
        let summary = FloatMobilePush.Item(kind: "alert", id: last.id, level: critical ? .urgent : .normal,
                                           preview: "알림 \(rows.count)개", passive: !critical)
        push(summary) { _ in }
    }

    private func hold(_ row: FloatAlerts.Row, reason: String) {
        lock.lock()
        if !pending.contains(where: { $0.id == row.id }) {
            pending.append(row)
            if pending.count > Self.maxPending { pending.removeFirst(pending.count - Self.maxPending) }
        }
        lock.unlock()
        record("alert_held", ["id8": String(row.id.prefix(8)), "reason": reason])
    }
}

/// `alert_post` on the local API (scope `alerts:write`). Never on the tailnet listener.
enum FloatAlertTools {
    static func handles(_ tool: String) -> Bool { tool == "alert_post" }

    private static let keys: Set<String> = ["kind", "severity", "title", "body", "dedupKey"]

    /// Reply text `{"ok":true,"id":…,"deduped":…}`; bad arguments are a tool refusal. `delivered` sees each stored post.
    static func reply(args: [String: Any], store: FloatAlerts, appName: String?,
                      delivered: (FloatAlerts.PostResult) -> Void = { _ in }) -> FloatAPIService.ToolResult {
        guard Set(args.keys).isSubset(of: keys) else { return .failure(.init(message: "kind, severity, title, body, dedupKey 만 줄 수 있어")) }
        guard let kind = args["kind"] as? String, FloatAlerts.kinds.contains(kind) else {
            return .failure(.init(message: "kind 는 \(FloatAlerts.kinds.joined(separator: "|")) 중 하나야"))
        }
        guard let severity = args["severity"] as? String, FloatAlerts.severities.contains(severity) else {
            return .failure(.init(message: "severity 는 info|warn|critical 중 하나야"))
        }
        guard let title = args["title"] as? String else { return .failure(.init(message: "title 이 필요해")) }
        guard args["body"] == nil || args["body"] is String, args["dedupKey"] == nil || args["dedupKey"] is String else {
            return .failure(.init(message: "body, dedupKey 는 문자열이야"))
        }
        let result = store.post(kind: kind, severity: severity, title: title, body: args["body"] as? String ?? "",
                                dedupKey: args["dedupKey"] as? String, source: appName)
        let answer: [String: Any]
        switch result {
        case .created(let row): answer = ["ok": true, "id": row.id, "deduped": false]
        case .deduped(let row): answer = ["ok": true, "id": row.id, "deduped": true]
        case .invalid:
            return .failure(.init(message: "올리지 못했어 (빈 title, title \(FloatAlerts.maxTitle)자·body \(FloatAlerts.maxBody)자 초과 또는 파일 오류)"))
        }
        delivered(result)
        guard let data = try? JSONSerialization.data(withJSONObject: answer, options: [.sortedKeys]) else {
            return .failure(.init(message: "internal_error"))
        }
        return .success(.init(text: String(decoding: data, as: UTF8.self)))
    }
}
