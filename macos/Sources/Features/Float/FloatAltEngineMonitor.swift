import Foundation

/// Evaluated by the existing usage scan, on the main thread.
enum FloatAltEngineMonitor {
    private static var suggestions: [String: FloatAltEngine.Suggestion] = [:]

    static func evaluate(statuses: [String: FloatClaudeStatus], now: Date = Date()) {
        let engines = FloatAltEngine.load().filter(\.enabled)
        guard let engine = engines.first else { return }
        let store = FloatProfileStore.shared
        for (paneID, status) in statuses {
            guard FloatControllerTools.surface(paneID) != nil else { continue }
            let profile = store.profile(configDirectory: status.configDirectory)
            let quota = store.quota(for: profile, paneLive: status, now: now)
            let remaining = FloatUsageStyle.batteryLevel(fiveHour: quota?.fiveHour, sevenDay: quota?.sevenDay, now: now)
            let others = store.all.filter { $0.id != profile.id && !store.isSameAccount($0, profile) }
                .map { store.remainingPercent(for: $0, now: now) }
            let reset = quota?.fiveHour?.resetsAt
            guard FloatAltEngine.shouldAsk(remaining: remaining, others: others, hasEngines: true,
                                           reset: reset, previous: suggestions[paneID], now: now),
                  let remaining else { continue }
            let text = FloatPreNotice.text(.altEngine, at: now, name: engine.name, why: String(remaining))
            let key = "alt-engine-\(paneID)-\(Int(now.timeIntervalSince1970))"
            guard FloatPreNotice.deliver(paneID: paneID, kind: .altEngine, key: key, text: text,
                                         now: now, yieldToUnseen: true) else { continue }
            suggestions[paneID] = .init(reset: reset, sentAt: now)
            FloatEvents.record("alt_engine_suggested", paneID: paneID,
                               fields: ["remaining": remaining, "engine": engine.name], now: now)
        }
    }
}
