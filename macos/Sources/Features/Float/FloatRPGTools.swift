import CoreFoundation
import Darwin
import Foundation

enum FloatRPGTools {
    static let names: Set<String> = ["rpg_sheet", "rpg_quests"]
    private static let maxBytes = 256 * 1024
    private static let maxHeldItemsPerDay = 50
    private static let maxHeldTitleCharacters = 80

    private static var dashboardURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("FloatTerm/modules/do.float.life-rpg/dashboard.json")
    }

    private enum ReadError: String, Error {
        case missing
        case tooLarge = "too_large"
        case notRegular = "not_regular"
        case badJSON = "bad_json"
        case badSchema = "bad_schema"
    }

    static func handles(_ tool: String) -> Bool { names.contains(tool) }

    static func run(tool: String, args: [String: Any], completion: @escaping FloatBrowserControl.Completion) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = execute(tool: tool, args: args)
            DispatchQueue.main.async { completion(result.map { .init(text: $0) }) }
        }
    }

    static func execute(tool: String, args: [String: Any], fileURL: URL? = nil)
        -> Result<String, FloatBrowserControl.ControlError> {
        guard handles(tool) else { return .failure(.init(message: "알 수 없는 인생은RPG 도구야")) }

        let day: String?
        if tool == "rpg_quests", let requested = args["day"] {
            guard let value = requested as? String, value == "today" || value == "tomorrow" else {
                return .failure(.init(message: "day는 today 또는 tomorrow만 쓸 수 있어"))
            }
            day = value
        } else {
            day = nil
        }

        do {
            guard let url = fileURL ?? dashboardURL else { throw ReadError.missing }
            let data = try readDashboard(at: url)
            guard let dashboard = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ReadError.badJSON
            }
            guard let schema = dashboard["schema"] as? NSNumber,
                  CFGetTypeID(schema) != CFBooleanGetTypeID(), schema == 1 else { throw ReadError.badSchema }

            let output = tool == "rpg_sheet" ? sheet(dashboard) : quests(dashboard, day: day)
            let encoded = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])
            return .success(String(decoding: encoded, as: UTF8.self))
        } catch ReadError.missing {
            return .failure(.init(message: "인생은RPG 시트가 아직 없어"))
        } catch {
            let code = (error as? ReadError ?? .badJSON).rawValue
            return .failure(.init(message: "인생은RPG 시트를 읽지 못했어 (\(code))"))
        }
    }

    private static func readDashboard(at url: URL) throws -> Data {
        let path = url.path
        var info = stat()
        guard lstat(path, &info) == 0 else { throw errno == ENOENT ? ReadError.missing : .badJSON }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw ReadError.notRegular }

        // Check the opened descriptor too, in case the batch replaces the file after lstat.
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            switch errno {
            case ENOENT: throw ReadError.missing
            case ELOOP: throw ReadError.notRegular
            default: throw ReadError.badJSON
            }
        }
        defer { close(fd) }
        guard fstat(fd, &info) == 0 else { throw ReadError.badJSON }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw ReadError.notRegular }
        guard info.st_size <= maxBytes else { throw ReadError.tooLarge }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= maxBytes {
            let remaining = maxBytes + 1 - data.count
            let count = Darwin.read(fd, &buffer, min(buffer.count, remaining))
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw ReadError.badJSON }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
        throw ReadError.tooLarge
    }

    private static func sheet(_ dashboard: [String: Any]) -> [String: Any] {
        var output = scalars(dashboard, keys: ["as_of", "level", "exp_total", "exp_into_level", "exp_next"])
        output["stats"] = rows(dashboard["stats"]).map { scalars($0, keys: ["axis", "grade", "exp_30d", "exp"]) }
        output["recent"] = rows(dashboard["recent"]).map { scalars($0, keys: ["date", "delta", "stat", "reason", "count"]) }
        output["cleared"] = scalars(dashboard["cleared"] as? [String: Any] ?? [:], keys: ["total", "d7"])
        output["party"] = scalars(dashboard["party"] as? [String: Any] ?? [:], keys: ["exp_total", "level"])
        return output
    }

    private static func quests(_ dashboard: [String: Any], day: String?) -> [String: Any] {
        var output = scalars(dashboard, keys: ["as_of"])
        let missions = dashboard["missions"] as? [String: Any] ?? [:]
        let held = dashboard["held"] as? [String: Any] ?? [:]
        if let day {
            let (items, more) = heldItems(held[day])
            output["day"] = day
            output["missions"] = rows(missions[day]).map(mission)
            output["held"] = items
            if more > 0 { output["held_more"] = more }
        } else {
            let (todayItems, todayMore) = heldItems(held["today"])
            let (tomorrowItems, tomorrowMore) = heldItems(held["tomorrow"])
            output["today"] = rows(missions["today"]).map(mission)
            output["tomorrow"] = rows(missions["tomorrow"]).map(mission)
            output["held"] = ["today": todayItems, "tomorrow": tomorrowItems]
            if todayMore > 0 || tomorrowMore > 0 {
                output["held_more"] = ["today": todayMore, "tomorrow": tomorrowMore]
            }
        }
        return output
    }

    private static func mission(_ object: [String: Any]) -> [String: Any] {
        var output = scalars(object, keys: ["id", "title", "milestone", "total", "active", "blocked", "more"])
        if let reason = object["focus_reason"] as? String, ["마감", "돈", "보안", "오너"].contains(reason) {
            output["focus_reason"] = reason
        }
        output["time"] = questTime(object["time"])
        output["reward"] = scalars(object["reward"] as? [String: Any] ?? [:], keys: ["owner", "guild", "party"])
        output["quests"] = rows(object["quests"]).map { scalars($0, keys: ["id8", "title", "status"]) }
        return output
    }

    private static func heldItems(_ value: Any?) -> (items: [[String: Any]], more: Int) {
        let items = rows(value)
        let visible = items.prefix(maxHeldItemsPerDay)
        return (visible.map(heldItem), items.count - visible.count)
    }

    private static func heldItem(_ object: [String: Any]) -> [String: Any] {
        var output = scalars(object, keys: ["id", "title", "milestone", "total", "blocked"])
        if let title = output["title"] as? String, title.count > maxHeldTitleCharacters {
            output["title"] = String(title.prefix(maxHeldTitleCharacters)) + "…"
        }
        output["time"] = questTime(object["time"])
        return output
    }

    private static func questTime(_ value: Any?) -> Any? {
        if let time = value as? [String: Any] {
            return scalars(time, keys: ["date", "clock", "label"])
        }
        return value as? NSNull
    }

    private static func rows(_ value: Any?) -> [[String: Any]] {
        value as? [[String: Any]] ?? []
    }

    // A known scalar key must never forward a nested object or array.
    private static func scalars(_ object: [String: Any], keys: Set<String>) -> [String: Any] {
        object.filter { key, value in keys.contains(key) && (value is String || value is NSNumber || value is NSNull) }
    }
}
