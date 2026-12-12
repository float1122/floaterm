import Foundation
import OSLog

/// Reminders that outlive the session (sessions lost their crons to restarts and account
/// switches). A session's own CronCreate lives inside that Claude process; these live in FloatTerm's
/// schedules.json and are typed into the owning pane as one line when it is idle, after any restart.
/// A target is a role (FloatPaneRoles, follows the address) or a pane ID. Pure rules here, unit-tested.
enum FloatSchedule {
    static let maxText = 300
    static let minEvery = 5
    static let maxEvery = 7 * 24 * 60
    static let maxPerTarget = 30
    static let maxTotal = 200
    static let maxWakesPerTarget = 8
    static let maxWakesTotal = 64
    static let wakeCooldown: TimeInterval = 10 * 60
    static let headerTag = "Floaterm 예약"

    struct Entry: Codable, Equatable {
        let id: String
        /// "role:<role>" or "pane:<PANE ID>".
        let target: String
        var text: String
        var nextAt: Date
        /// nil = one-shot.
        let everyMinutes: Int?
        let createdBy: String
        let createdAt: Date
        var deliveredCount: Int = 0
        /// Optional so schedules saved before pane_wake still decode.
        var isPaneWake: Bool? = nil
    }

    struct Refusal: Error, Equatable {
        let message: String
    }

    static func roleTarget(_ role: String) -> String { "role:\(role)" }
    static func paneTarget(_ paneID: String) -> String { "pane:\(paneID.uppercased())" }

    static func wakeTargetKey(_ target: String) -> String {
        target.folding(options: .caseInsensitive, locale: nil)
    }

    static func pendingWake(in entries: [Entry], target: String, by: String) -> Entry? {
        let key = wakeTargetKey(target)
        return entries.first { $0.isPaneWake == true && $0.createdBy == by && wakeTargetKey($0.target) == key }
    }

    /// When the first delivery is due: exactly one of `at` (ISO 8601, or HH:mm today — tomorrow when already past)
    /// and `inMinutes` (1…10080).
    static func firstAt(_ args: [String: Any], now: Date, timeZone: TimeZone = .current) -> Result<Date, Refusal> {
        let trimmed = (args["at"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let at: String? = trimmed.isEmpty ? nil : trimmed
        let minutes = (args["inMinutes"] as? NSNumber)?.intValue
        guard (at == nil) != (minutes == nil) else { return .failure(.init(message: "at 과 inMinutes 중 하나만 줘")) }
        if let minutes {
            guard (1...maxEvery).contains(minutes) else { return .failure(.init(message: "inMinutes 는 1~\(maxEvery)")) }
            return .success(now.addingTimeInterval(TimeInterval(minutes) * 60))
        }
        let text = at!
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: text) {
            guard date > now.addingTimeInterval(-60) else { return .failure(.init(message: "at 이 이미 지났어")) }
            return .success(date)
        }
        let parts = text.split(separator: ":").map { Int($0) }
        guard parts.count == 2, let hour = parts[0], let minute = parts[1], (0..<24).contains(hour), (0..<60).contains(minute) else {
            return .failure(.init(message: "at 은 ISO 8601(2026-11-20T09:00:00+09:00) 또는 HH:mm 이야"))
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard var date = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now) else {
            return .failure(.init(message: "at 시각을 못 만들었어"))
        }
        if date <= now { date = calendar.date(byAdding: .day, value: 1, to: date) ?? date.addingTimeInterval(86400) }
        return .success(date)
    }

    /// A new entry from tool arguments, or why not. `target` is already resolved and allowed for the caller.
    static func make(_ args: [String: Any], target: String, by: String, existing: [Entry], now: Date,
                     id: String = UUID().uuidString, timeZone: TimeZone = .current, wakeAt: Date? = nil) -> Result<Entry, Refusal> {
        let text = (args["text"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return .failure(.init(message: "text 가 필요해 (때가 되면 그 패널에 칠 한 줄)")) }
        guard text.count <= maxText else { return .failure(.init(message: "text 는 \(maxText)자까지야")) }
        if let reason = FloatNudgeGate.validate(text) { return .failure(.init(message: reason)) }
        if let wakeAt {
            let wakes = existing.filter { $0.isPaneWake == true }
            if pendingWake(in: wakes, target: target, by: by) == nil {
                guard wakes.count < maxWakesTotal else {
                    return .failure(.init(message: "앱 깨우기 예약이 \(maxWakesTotal)개로 꽉 찼어"))
                }
                let key = wakeTargetKey(target)
                guard wakes.filter({ wakeTargetKey($0.target) == key }).count < maxWakesPerTarget else {
                    return .failure(.init(message: "이 대상의 앱 깨우기 예약이 \(maxWakesPerTarget)개로 꽉 찼어"))
                }
            }
            return .success(Entry(id: id, target: target, text: text, nextAt: wakeAt, everyMinutes: nil,
                                  createdBy: by, createdAt: now, isPaneWake: true))
        }
        var every: Int?
        if let raw = args["everyMinutes"], !(raw is NSNull) {
            guard let value = (raw as? NSNumber)?.intValue, (minEvery...maxEvery).contains(value) else {
                return .failure(.init(message: "everyMinutes 는 \(minEvery)~\(maxEvery) 분"))
            }
            every = value
        }
        let schedules = existing.filter { $0.isPaneWake != true }
        guard schedules.count < maxTotal else { return .failure(.init(message: "예약이 \(maxTotal)개로 꽉 찼어. 끝난 건 schedule_cancel")) }
        guard schedules.filter({ $0.target == target }).count < maxPerTarget else {
            return .failure(.init(message: "이 대상의 예약이 \(maxPerTarget)개로 꽉 찼어. 끝난 건 schedule_cancel"))
        }
        switch firstAt(args, now: now, timeZone: timeZone) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let first):
            return .success(Entry(id: id, target: target, text: text, nextAt: first, everyMinutes: every,
                                  createdBy: by, createdAt: now))
        }
    }

    /// Entries due now, oldest first.
    static func due(_ entries: [Entry], now: Date) -> [Entry] {
        entries.filter { $0.nextAt <= now }.sorted { $0.nextAt < $1.nextAt }
    }

    /// After a delivery: a one-shot is gone (nil); a recurring one moves to its next slot after `now`
    /// (slots missed while the app was down or the pane busy are skipped, never typed in a burst).
    static func afterDelivery(_ entry: Entry, now: Date) -> Entry? {
        guard let every = entry.everyMinutes, every > 0 else { return nil }
        let step = TimeInterval(every) * 60
        var next = entry
        next.deliveredCount += 1
        let behind = max(0, now.timeIntervalSince(entry.nextAt))
        next.nextAt = entry.nextAt.addingTimeInterval((floor(behind / step) + 1) * step)
        return next
    }

    /// The typed line: `[Floaterm 예약 · id=abcd1234 · 늦음 12분] text`.
    static func line(_ entry: Entry, now: Date) -> String {
        let late = Int(now.timeIntervalSince(entry.nextAt) / 60)
        let lateText = late >= 2 ? " · 늦음 \(late)분" : ""
        let every = entry.everyMinutes.map { " · \($0)분마다" } ?? ""
        let prefix = "[\(headerTag) · id=\(entry.id.prefix(8))\(every)\(lateText)] "
        return FloatTodoDelivery.sanitize(prefix + entry.text)
    }

    /// The pane a target lands in now, among `paneIDs` (role by `roleOf`).
    static func paneID(for target: String, paneIDs: [String], roleOf: (String) -> String?) -> String? {
        if target.hasPrefix("pane:") {
            let id = String(target.dropFirst(5))
            return paneIDs.first { $0.caseInsensitiveCompare(id) == .orderedSame }
        }
        guard target.hasPrefix("role:") else { return nil }
        return Self.paneIDs(forRole: String(target.dropFirst(5)), among: paneIDs, roleOf: roleOf).first
    }

    static func paneIDs(forRole role: String, among panes: [String], roleOf: (String) -> String?) -> [String] {
        panes.filter { roleOf($0)?.caseInsensitiveCompare(role) == .orderedSame }
    }

    /// Entries an id (or its first 8 characters, as typed lines show) names.
    static func matching(_ id: String, in entries: [Entry]) -> [Entry] {
        let key = id.trimmingCharacters(in: .whitespaces).lowercased()
        guard key.count >= 8 else { return [] }
        return entries.filter { $0.id.lowercased() == key || $0.id.lowercased().hasPrefix(key) }
    }
}

/// schedules.json. Main thread only.
final class FloatScheduleStore {
    static let shared = FloatScheduleStore(fileURL: FloatPaths.supportDirectory.appendingPathComponent("schedules.json"))

    private static let logger = Logger(subsystem: "do.float.term", category: "schedule")

    private struct WakeKey: Codable, Hashable {
        let target: String
        let by: String

        init(target: String, by: String) {
            self.target = FloatSchedule.wakeTargetKey(target)
            self.by = by
        }
    }

    /// Older builds read the same array and ignore the optional precise wake deadline.
    private struct SavedEntry: Codable {
        private enum CodingKeys: String, CodingKey { case wakeNextAt }

        var entry: FloatSchedule.Entry

        init(_ entry: FloatSchedule.Entry) {
            self.entry = entry
        }

        init(from decoder: Decoder) throws {
            entry = try FloatSchedule.Entry(from: decoder)
            let extra = try decoder.container(keyedBy: CodingKeys.self)
            if entry.isPaneWake == true, let timestamp = try extra.decodeIfPresent(TimeInterval.self, forKey: .wakeNextAt) {
                entry.nextAt = Date(timeIntervalSinceReferenceDate: timestamp)
            }
        }

        func encode(to encoder: Encoder) throws {
            var compatible = entry
            let timestamp = entry.nextAt.timeIntervalSinceReferenceDate
            if entry.isPaneWake == true && timestamp != timestamp.rounded(.up) {
                // The original ISO 8601 field has one-second resolution.
                compatible.nextAt = Date(timeIntervalSinceReferenceDate: timestamp.rounded(.up))
                var extra = encoder.container(keyedBy: CodingKeys.self)
                try extra.encode(timestamp, forKey: .wakeNextAt)
            }
            try compatible.encode(to: encoder)
        }
    }

    private(set) var entries: [FloatSchedule.Entry]
    private var wakeDeliveredAt: [WakeKey: Date]
    private let fileURL: URL
    private let cooldownURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        cooldownURL = fileURL.deletingPathExtension().appendingPathExtension("wake-cooldowns.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = (try? Data(contentsOf: fileURL))
            .flatMap { try? decoder.decode([SavedEntry].self, from: $0).map(\.entry) } ?? []
        // Keep subsecond delivery times in the cooldown sidecar.
        wakeDeliveredAt = (try? Data(contentsOf: cooldownURL))
            .flatMap { try? JSONDecoder().decode([WakeKey: Date].self, from: $0) } ?? [:]
    }

    func add(_ entry: FloatSchedule.Entry) {
        entries.append(entry)
        save()
    }

    func remove(id: String) {
        entries.removeAll { $0.id == id }
        save()
    }

    /// Replaces the entry with that id, or removes it when `next` is nil.
    func update(id: String, to next: FloatSchedule.Entry?) {
        if let next, let index = entries.firstIndex(where: { $0.id == id }) {
            entries[index] = next
        } else {
            entries.removeAll { $0.id == id }
        }
        save()
    }

    func wakeCooldownEnd(target: String, by: String) -> Date? {
        wakeDeliveredAt[WakeKey(target: target, by: by)]?.addingTimeInterval(FloatSchedule.wakeCooldown)
    }

    func recordDelivery(_ entry: FloatSchedule.Entry, now: Date) {
        if entry.isPaneWake == true {
            let cutoff = now.addingTimeInterval(-FloatSchedule.wakeCooldown)
            wakeDeliveredAt = wakeDeliveredAt.filter { $0.value > cutoff }
            wakeDeliveredAt[WakeKey(target: entry.target, by: entry.createdBy)] = now
            save(wakeDeliveredAt, to: cooldownURL, dateEncodingStrategy: .deferredToDate)
        }
        update(id: entry.id, to: FloatSchedule.afterDelivery(entry, now: now))
    }

    private func save() {
        save(entries.map(SavedEntry.init), to: fileURL, dateEncodingStrategy: .iso8601)
    }

    private func save<Value: Encodable>(_ value: Value, to url: URL, dateEncodingStrategy: JSONEncoder.DateEncodingStrategy) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = dateEncodingStrategy
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(value).write(to: url, options: .atomic)
        } catch {
            Self.logger.error("schedules save failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// schedule_add / schedule_list / schedule_cancel. Any pane schedules for itself; the controller also for any role
/// or pane (target).
enum FloatScheduleTools {
    static let names: Set<String> = ["schedule_add", "schedule_list", "schedule_cancel"]

    static func handles(_ tool: String) -> Bool { names.contains(tool) }

    static func run(tool: String, callerPaneID: String, args: [String: Any],
                    completion: @escaping FloatBrowserControl.Completion) {
        completion(execute(tool: tool, callerPaneID: callerPaneID, args: args,
                           isController: FloatController.isController(callerPaneID),
                           clientOf: { FloatControllerTools.surface($0)?.floatLaunch?.client },
                           paneIDs: { FloatControllerTools.allPanes().map { $0.pane.id.uuidString } },
                           store: .shared, roleOf: { FloatPaneRoleStore.shared.role(of: $0) },
                           paneExists: { FloatControllerTools.surface($0) != nil }).map { .init(text: $0) })
    }

    /// The caller's own target: its role when it has one (follows the address), else its pane.
    static func ownTarget(callerPaneID: String, roleOf: (String) -> String?) -> String {
        roleOf(callerPaneID).map(FloatSchedule.roleTarget) ?? FloatSchedule.paneTarget(callerPaneID)
    }

    /// Targets the caller may see and cancel: its own (role and pane) — all for the controller.
    static func owns(_ entry: FloatSchedule.Entry, callerPaneID: String, isController: Bool, roleOf: (String) -> String?) -> Bool {
        if isController { return true }
        if entry.target == FloatSchedule.paneTarget(callerPaneID) { return true }
        guard let role = roleOf(callerPaneID) else { return false }
        return entry.target.lowercased() == FloatSchedule.roleTarget(role).lowercased()
    }

    static func execute(tool: String, callerPaneID: String, args: [String: Any], isController: Bool,
                        clientOf: (String) -> FloatClient? = { _ in nil }, paneIDs: () -> [String] = { [] },
                        store: FloatScheduleStore, roleOf: (String) -> String?, paneExists: (String) -> Bool,
                        now: Date = Date()) -> Result<String, FloatBrowserControl.ControlError> {
        if tool == "schedule_add" {
            let target = (args["target"] as? String)?.trimmingCharacters(in: .whitespaces)
            let paneID: String?
            if let target, !target.isEmpty {
                paneID = UUID(uuidString: target) != nil ? target : FloatSchedule.paneID(
                    for: FloatSchedule.roleTarget(target),
                    paneIDs: paneIDs(), roleOf: roleOf)
            } else {
                paneID = callerPaneID
            }
            if let reason = FloatClientAdapters.readinessRefusal(for: clientOf(callerPaneID))
                ?? paneID.flatMap({ FloatClientAdapters.readinessRefusal(for: clientOf($0)) }) {
                return .failure(.init(message: reason))
            }
        }
        switch tool {
        case "schedule_add":
            var target = ownTarget(callerPaneID: callerPaneID, roleOf: roleOf)
            if let raw = (args["target"] as? String)?.trimmingCharacters(in: .whitespaces), !raw.isEmpty {
                let named = UUID(uuidString: raw) != nil ? FloatSchedule.paneTarget(raw) : FloatSchedule.roleTarget(raw)
                let own = [FloatSchedule.paneTarget(callerPaneID), ownTarget(callerPaneID: callerPaneID, roleOf: roleOf)]
                guard isController || own.contains(where: { $0.lowercased() == named.lowercased() }) else {
                    return .failure(.init(message: "다른 패널 예약은 컨트롤러만 걸 수 있어 (target 을 빼면 이 패널)"))
                }
                if UUID(uuidString: raw) != nil, !paneExists(raw) {
                    return .failure(.init(message: "그 패널을 찾을 수 없어 (paneID 확인)"))
                }
                target = named
            }
            switch FloatSchedule.make(args, target: target, by: isController ? "controller" : "pane:\(callerPaneID.uppercased())",
                                      existing: store.entries, now: now) {
            case .failure(let refusal): return .failure(.init(message: refusal.message))
            case .success(let entry):
                store.add(entry)
                FloatEvents.record("schedule_added", paneID: callerPaneID, fields: [
                    "id": entry.id, "target": entry.target, "every": entry.everyMinutes.map { $0 as Any } ?? NSNull(),
                ], now: now)
                return .success(FloatControllerTools.json(["status": "added", "schedule": row(entry)]))
            }
        case "schedule_list":
            let rows = store.entries
                .filter { owns($0, callerPaneID: callerPaneID, isController: isController, roleOf: roleOf) }
                .sorted { $0.nextAt < $1.nextAt }
                .map(row)
            return .success(FloatControllerTools.json(["schedules": rows]))
        case "schedule_cancel":
            let mine = store.entries.filter { owns($0, callerPaneID: callerPaneID, isController: isController, roleOf: roleOf) }
            let found = FloatSchedule.matching(args["id"] as? String ?? "", in: mine)
            guard found.count == 1, let entry = found.first else {
                return .failure(.init(message: found.isEmpty ? "그 id 의 내 예약이 없어 (schedule_list)" : "id 가 여러 개에 맞아. 더 길게 줘"))
            }
            store.remove(id: entry.id)
            FloatEvents.record("schedule_cancelled", paneID: callerPaneID, fields: ["id": entry.id], now: now)
            return .success(FloatControllerTools.json(["status": "cancelled", "id": entry.id]))
        default:
            return .failure(.init(message: "알 수 없는 예약 도구: \(tool)"))
        }
    }

    static func row(_ entry: FloatSchedule.Entry) -> [String: Any] {
        [
            "id": entry.id,
            "target": entry.target,
            "text": entry.text,
            "nextAt": ISO8601DateFormatter().string(from: entry.nextAt),
            "everyMinutes": entry.everyMinutes.map { $0 as Any } ?? NSNull(),
            "deliveredCount": entry.deliveredCount,
            "createdBy": entry.createdBy,
        ]
    }
}

/// Types due reminders into their panes when they are idle. Main thread only.
final class FloatScheduleDelivery {
    static let shared = FloatScheduleDelivery()
    static let tick: TimeInterval = 20

    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in self?.deliver() }
    }

    static func destination(for entry: FloatSchedule.Entry, paneIDs: [String], controllerPaneID: String?,
                            roleOf: (String) -> String?) -> String? {
        guard entry.isPaneWake == true else {
            return FloatSchedule.paneID(for: entry.target, paneIDs: paneIDs, roleOf: roleOf)
        }
        // A role or the controller may have moved while this app's wake was queued.
        guard entry.target.hasPrefix("role:") else { return nil }
        let matches = FloatSchedule.paneIDs(forRole: String(entry.target.dropFirst(5)), among: paneIDs, roleOf: roleOf)
        guard matches.count == 1, let paneID = matches.first,
              FloatAPIDispatch.protectedPaneRefusal(paneID: paneID, controllerPaneID: controllerPaneID, roleOf: roleOf) == nil
        else { return nil }
        return paneID
    }

    /// One line per pane per tick (the next one waits for the pane to be idle again).
    func deliver(now: Date = Date(), store: FloatScheduleStore = .shared) {
        let due = FloatSchedule.due(store.entries, now: now)
        guard !due.isEmpty else { return }
        let open = FloatControllerTools.allPanes().map { $0.pane.id.uuidString }
        var typedInto = Set<String>()
        for entry in due {
            guard let paneID = Self.destination(for: entry, paneIDs: open, controllerPaneID: FloatController.paneID,
                                                roleOf: { FloatPaneRoleStore.shared.role(of: $0) }),
                  !typedInto.contains(paneID),
                  let surface = FloatControllerTools.surface(paneID),
                  FloatControllerTools.liveNudgeRefusal(paneID: paneID, ignoreBackgroundShells: true) == nil else { continue }
            typedInto.insert(paneID)
            // Stored first, so a crash right after never types the same slot twice.
            store.recordDelivery(entry, now: now)
            FloatControllerTools.typeAndSubmit(FloatSchedule.line(entry, now: now), to: surface)
            FloatEvents.record("schedule_delivered", paneID: paneID, fields: [
                "id": entry.id, "lateSec": max(0, Int(now.timeIntervalSince(entry.nextAt))),
            ], now: now)
        }
    }
}
