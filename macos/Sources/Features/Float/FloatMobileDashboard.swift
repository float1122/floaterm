import CoreFoundation
import Foundation
import OSLog

/// Read-only dashboard cards. Collector execution never holds the server/session lock.
final class FloatMobileDashboard {
    private let condition = NSCondition()
    private var folderStates: [URL: Bool] = [:]
    private static let logger = Logger(subsystem: "do.float.term", category: "mobile-dashboard")

    var reportDisabled: (String) -> Void = { reason in
        FloatMobileDashboard.logger.warning("collectors disabled: \(reason, privacy: .public)")
    }

    private func folderPrivate(_ directory: URL) -> Bool {
        let safe = FloatCollectorRunner.folderIsPrivate(directory)
        condition.lock()
        let changed = folderStates[directory] != safe
        folderStates[directory] = safe
        condition.unlock()
        if changed && !safe {
            reportDisabled("folder_not_private")
        }
        return safe
    }
    private var running: Set<String> = []
    private var cache: [String: (date: Date, card: [String: Any])] = [:]
    static let outputCap = 256 * 1024
    static let ttl: TimeInterval = 600
    static let builtIns = ["accounts", "todos", "hosts"]

    static func validKey(_ key: String) -> Bool {
        (1...32).contains(key.utf8.count) && key.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45
        }
    }

    /// Direct entries of a private folder only, under the practice/list runner's safety rules.
    func collectors(in directory: URL) -> [String: URL] {
        guard folderPrivate(directory) else { return [:] }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var entries: [String: URL] = [:]
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let key = file.deletingPathExtension().lastPathComponent
            guard Self.validKey(key), !Self.builtIns.contains(key), entries[key] == nil else { continue }
            guard case .success = FloatCollectorRunner.runnable(file) else { continue }
            // Keep the entry so a changed symlink is checked again before launch.
            entries[key] = file
        }
        return entries
    }

    func answer(key: String?, environment env: FloatMobileEnvironment) -> (status: Int, body: [String: Any]) {
        if let key, !Self.validKey(key) { return (400, FloatMobileError.badRequest.body) }
        let entries = collectors(in: env.dashboardDirectory)
        if let key {
            guard Self.builtIns.contains(key) || entries[key] != nil else { return (404, FloatMobileError.notFound.body) }
            return (200, card(key, executable: entries[key], environment: env))
        }
        // Different keys run independently so a cold list takes one collector deadline, not N deadlines.
        let summaries = Summaries()
        for key in Self.builtIns {
            summaries.put(key, card(key, executable: nil, environment: env))
        }
        let group = DispatchGroup()
        for key in entries.keys {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { group.leave() }
                summaries.put(key, self.card(key, executable: entries[key], environment: env))
            }
        }
        group.wait()
        let cards = (Self.builtIns + entries.keys.sorted()).compactMap { summaries.get($0) }
        var body: [String: Any] = ["cards": cards]
        if !folderPrivate(env.dashboardDirectory) { body["collectorsDisabled"] = "folder_not_private" }
        guard let bytes = try? JSONSerialization.data(withJSONObject: body), bytes.count < Self.outputCap - 1024 else {
            return (413, FloatMobileError.tooLarge.body)
        }
        return (200, body)
    }

    private final class Summaries {
        private let lock = NSLock()
        private var cards: [String: [String: Any]] = [:]

        func put(_ key: String, _ full: [String: Any]) {
            lock.lock()
            defer { lock.unlock() }
            cards[key] = full["error"] != nil ? full : full.filter { ["key", "title", "updatedAt"].contains($0.key) }
        }

        func get(_ key: String) -> [String: Any]? {
            lock.lock()
            defer { lock.unlock() }
            return cards[key]
        }
    }

    private func card(_ key: String, executable: URL?, environment env: FloatMobileEnvironment) -> [String: Any] {
        condition.lock()
        while running.contains(key) { condition.wait() }
        let now = env.now()
        if let hit = cache[key], now.timeIntervalSince(hit.date) >= 0, now.timeIntervalSince(hit.date) < Self.ttl {
            condition.unlock()
            return hit.card
        }
        running.insert(key)
        condition.unlock()

        let result: [String: Any]
        if let executable {
            switch FloatCollectorRunner.runResult(executable, in: executable.deletingLastPathComponent(),
                                                  timeout: env.dashboardTimeout, maxOutput: Self.outputCap, safeEntry: executable) {
            case .failure(let failure): result = ["key": key, "error": failure.rawValue]
            case .success(let data):
                if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   let validated = Self.validate(object, key: key, now: env.now()) {
                    result = validated
                } else { result = ["key": key, "error": "invalid_output"] }
            }
        } else {
            result = Self.validate(builtIn(key, environment: env), key: key, now: env.now())
                ?? ["key": key, "error": "invalid_output"]
        }
        condition.lock()
        cache[key] = (env.now(), result)
        running.remove(key)
        condition.broadcast()
        condition.unlock()
        return result
    }

    static func numberOrNull(_ value: Any?) -> Bool {
        if value is NSNull { return true }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.doubleValue.isFinite
    }

    private static func text(_ value: Any?, limit: Int, empty: Bool = false) -> Bool {
        guard let string = value as? String else { return false }
        return (empty || !string.isEmpty) && string.count <= limit && !string.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) && $0 != "\n"
        }
    }

    /// Collector timestamps are optional input; updatedAt always records completion on this Mac.
    static func validate(_ object: [String: Any], key: String, now: Date) -> [String: Any]? {
        guard Set(object.keys).isSubset(of: ["key", "title", "rows", "now", "note", "updatedAt"]),
              object["key"] as? String == key, text(object["title"], limit: 80),
              let rows = object["rows"] as? [[String: Any]], rows.count <= 100,
              numberOrNull(object["now"]),
              object["note"] is NSNull || text(object["note"], limit: 1000, empty: true) else { return nil }
        if let timestamp = object["updatedAt"] {
            guard let string = timestamp as? String, string.count <= 32,
                  ISO8601DateFormatter().date(from: string) != nil else { return nil }
        }
        for row in rows {
            guard Set(row.keys) == Set(["label", "today", "yesterday", "d7", "total"]), text(row["label"], limit: 80),
                  ["today", "yesterday", "d7", "total"].allSatisfy({ numberOrNull(row[$0]) }) else { return nil }
        }
        var result = object
        result["updatedAt"] = FloatMobileProtocol.timestamp(now)
        return result
    }

    static func row(_ label: String, today: Any = NSNull(), yesterday: Any = NSNull(),
                    d7: Any = NSNull(), total: Any = NSNull()) -> [String: Any] {
        ["label": label, "today": today, "yesterday": yesterday, "d7": d7, "total": total]
    }

    static func label(_ raw: String, fallback: String, scrub: (String) -> String) -> String {
        let redacted = FloatMobileText.redact(raw, scrub: scrub).text
        return raw.contains("@") || redacted.contains("@") ? fallback : String(redacted.prefix(80))
    }

    private func builtIn(_ key: String, environment env: FloatMobileEnvironment) -> [String: Any] {
        var rows: [[String: Any]] = []
        var note: Any = NSNull()
        switch key {
        case "accounts":
            let accounts = env.dashboardAccounts()
            rows = accounts.enumerated().map { index, account in
                Self.row(Self.label(account["name"] as? String ?? "Account", fallback: "Account \(index + 1)", scrub: env.scrub),
                         today: account["remaining5h"] ?? NSNull(), d7: account["remaining7d"] ?? NSNull())
            }
            // Only display names, quota numbers and reset timestamps leave this source.
            let resets = accounts.enumerated().compactMap { index, account -> String? in
                guard let reset = account["resetsAt"] as? String, ISO8601DateFormatter().date(from: reset) != nil else { return nil }
                return Self.label(account["name"] as? String ?? "Account", fallback: "Account \(index + 1)", scrub: env.scrub) + ": " + reset
            }
            note = String(("Remaining % · today = 5h · 7d = 7d" + (resets.isEmpty ? "" : "\n" + resets.joined(separator: "\n"))).prefix(1000))
        case "todos":
            let todos = env.dashboardTodos().filter { $0["status"] as? String != "done" }
            let cutoff = env.now().addingTimeInterval(-72 * 3_600)
            let stale = todos.filter { item in
                guard let timestamp = item["updatedAt"] as? String, let date = ISO8601DateFormatter().date(from: timestamp) else { return false }
                return date < cutoff
            }.count
            rows = [Self.row("open", today: todos.count),
                    Self.row("blocked", today: todos.filter { $0["status"] as? String == "blocked" }.count),
                    Self.row("stale", today: stale)]
        case "hosts":
            rows = env.dashboardHosts().enumerated().map { index, host in
                Self.row(Self.label(host["name"] as? String ?? "Host", fallback: "Host \(index + 1)", scrub: env.scrub),
                         today: (host["alive"] as? Bool).map { $0 ? 1 : 0 } as Any? ?? NSNull())
            }
            rows.append(Self.row("peers", today: env.dashboardPeerCount()))
            note = "alive: 1 / 0 · unknown: null (last existing host check)"
        default: break
        }
        return ["key": key, "title": key, "rows": rows, "now": NSNull(), "note": note,
                "updatedAt": FloatMobileProtocol.timestamp(env.now())]
    }
}
