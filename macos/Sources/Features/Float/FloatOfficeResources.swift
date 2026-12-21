import Foundation

/// Each office's resource status for the phone's office page, read only from an optional local resource monitor's
/// status file and attached to GET /v1/office as a `resources` field. Labels, numbers and a severe flag only:
/// no host names, paths, volume names, account keys or process names leave this file. No file = no `resources`.
enum FloatOfficeResources {
    static let maxStatusBytes = 64 * 1024
    /// A monitor is expected to rewrite the file about every minute; older data is treated as absent.
    static let maxAge: TimeInterval = 10 * 60
    static let maxFuture: TimeInterval = 60
    /// UserDefaults: the status file (a `~/` prefix is expanded). Unset = `defaultStatusFile`.
    static let statusFileKey = "officeResourceStatusFile"
    static let defaultStatusFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FloatTerm/resource-status.json")

    /// The configured status file, else `defaultStatusFile`. A missing file is simply no `resources`.
    static func statusFile(_ defaults: UserDefaults = .standard) -> URL {
        guard let raw = defaults.string(forKey: statusFileKey)?.trimmingCharacters(in: .whitespaces),
              !raw.isEmpty else { return defaultStatusFile }
        let path = (raw as NSString).expandingTildeInPath
        return path.hasPrefix("/") ? URL(fileURLWithPath: path) : defaultStatusFile
    }

    /// Office id → the monitor modules that colour it. Any other module is never read.
    private static let officeModules: [(office: String, modules: [String])] = [
        ("mac", ["disks", "memory", "load", "swap", "processes"]),
        ("mini", ["mini"]),
        ("win", ["windows"]),
    ]

    private static let levels = ["ok", "bad", "severe"]

    // MARK: File

    /// A regular file (no symlink), mode 0600, owned by this user, at most `maxStatusBytes`. Any failure → nil.
    static func read(_ url: URL?, now: Date) -> [String: Any]? {
        guard let url,
              case .success(let data) = FloatMobileOffice.readJSONObjectFile(url, cap: maxStatusBytes),
              let status = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return summary(status: status, now: now)
    }

    // MARK: Summary

    static func summary(status: [String: Any], now: Date) -> [String: Any]? {
        guard let raw = status["generated_at"] as? String, let generated = parseDate(raw),
              now.timeIntervalSince(generated) <= maxAge, generated.timeIntervalSince(now) <= maxFuture,
              let modules = status["modules"] as? [String: Any] else { return nil }
        var offices: [String: Any] = [:]
        for (office, names) in officeModules {
            let present = names.compactMap { name in (modules[name] as? [String: Any]).map { (name, $0) } }
            guard !present.isEmpty else { continue }
            offices[office] = officeSummary(office, Dictionary(uniqueKeysWithValues: present))
        }
        guard !offices.isEmpty else { return nil }
        return ["generatedAt": isoString(generated), "offices": offices]
    }

    private static func officeSummary(_ office: String, _ modules: [String: [String: Any]]) -> [String: Any] {
        var rank = 0
        for module in modules.values {
            for check in module["checks"] as? [Any] ?? [] {
                guard let state = (check as? [String: Any])?["state"] as? String,
                      let index = levels.firstIndex(of: state) else { continue }
                rank = max(rank, index)
            }
        }
        var out: [String: Any] = ["level": levels[rank], "severe": rank == 2]
        switch office {
        case "mac":
            let load = values(modules["load"])
            if let average = number(load["average"]), let cores = number(load["cores"]), cores > 0, average >= 0 {
                out["cpu"] = Int(min(100, (average / cores * 100).rounded()))
            }
            if let mem = usedPercent(values(modules["memory"])) { out["mem"] = mem }
            let volumes = values(modules["disks"])["volumes"] as? [String: Any] ?? [:]
            let free = volumes.values.compactMap { item -> Double? in
                guard let volume = item as? [String: Any], volume["missing"] as? Bool != true else { return nil }
                return number(volume["free_gb"])
            }
            if let gb = wholeGB(free) { out["diskFreeGB"] = gb }
        default:
            let module = values(modules[office == "mini" ? "mini" : "windows"])
            if let mem = usedPercent(module) { out["mem"] = mem }
            let disks = module["disks"] as? [String: Any] ?? [:]
            if let gb = wholeGB(disks.values.compactMap { number($0) }) { out["diskFreeGB"] = gb }
        }
        return out
    }

    private static func values(_ module: [String: Any]?) -> [String: Any] {
        module?["values"] as? [String: Any] ?? [:]
    }

    /// 100 - memory_free_pct, rounded; nil when missing or out of 0...100.
    private static func usedPercent(_ values: [String: Any]) -> Int? {
        guard let free = number(values["memory_free_pct"]), (0...100).contains(free) else { return nil }
        return Int((100 - free).rounded())
    }

    /// The lowest free space in whole GB, rounded down.
    private static func wholeGB(_ free: [Double]) -> Int? {
        guard let lowest = free.filter({ $0 >= 0 }).min() else { return nil }
        return Int(lowest.rounded(.down))
    }

    /// A finite JSON number (not a boolean).
    private static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite && abs(d) < 1e12 ? d : nil
    }

    private static func parseDate(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }

    private static func isoString(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    // MARK: Attach

    /// office.json bytes with `,"resources":{…}` inserted before the final `}`. The bytes come back unchanged when
    /// there is nothing to add, the input is not a JSON object, or it already has a `resources` key.
    static func attach(_ resources: [String: Any]?, to office: Data) -> Data {
        guard let resources, JSONSerialization.isValidJSONObject(resources),
              let object = (try? JSONSerialization.jsonObject(with: office)) as? [String: Any],
              object["resources"] == nil,
              let encoded = try? JSONSerialization.data(withJSONObject: resources),
              let close = office.lastIndex(of: UInt8(ascii: "}")) else { return office }
        var out = Data(office[office.startIndex..<close])
        out.append(Data(((object.isEmpty ? "" : ",") + "\"resources\":").utf8))
        out.append(encoded)
        out.append(Data(office[close...]))
        return out
    }
}
