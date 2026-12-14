import CryptoKit
import Foundation

/// Controller-only review and signing of presets loaded from presets.json.
enum FloatPresetSignTools {
    static let names: Set<String> = ["presets_unsigned", "presets_sign"]
    private static let maxItems = 50

    private struct Item {
        let id: UUID
        let fp: String

        init?(_ args: [String: Any]) {
            guard let rawID = args["id"] as? String, let id = UUID(uuidString: rawID),
                  let fp = args["fp"] as? String,
                  fp.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil else { return nil }
            self.id = id
            self.fp = fp
        }
    }

    static func run(tool: String, callerPaneID: String, args: [String: Any], store: FloatPresetStore,
                    record: FloatEvents.Recorder = FloatEvents.recordWithoutPaneContext)
        -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        switch tool {
        case "presets_unsigned":
            return reload(store).map { current in
                let unverified = current.isEmpty ? [] : store.unverifiedPresets()
                return listing(unverified)
            }
        case "presets_sign":
            guard let raw = args["items"] as? [[String: Any]], (1...maxItems).contains(raw.count) else {
                return .failure(.init(message: "items는 1개에서 \(maxItems)개까지 넣을 수 있어"))
            }
            let items = raw.compactMap(Item.init)
            guard items.count == raw.count else {
                return .failure(.init(message: "각 item에 UUID 형식의 id와 소문자 16진수 64자리 fp가 필요해"))
            }
            guard Set(items.map(\.id)).count == items.count else {
                return .failure(.init(message: "같은 id를 한 요청에 두 번 넣을 수 없어"))
            }
            return reload(store).flatMap { current in
                sign(items, current: current, store: store, callerPaneID: callerPaneID, record: record)
            }
        default:
            return .failure(.init(message: "알 수 없는 프리셋 서명 도구"))
        }
    }

    private static func reload(_ store: FloatPresetStore) -> Result<[FloatPreset], FloatBrowserControl.ControlError> {
        do {
            try store.reload()
            return .success(store.presets)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .success([])
        } catch {
            return .failure(.init(message: "presets.json을 읽을 수 없어"))
        }
    }

    private static func listing(_ unverified: [FloatPreset]) -> FloatBrowserControl.Output {
        let rows = unverified.compactMap { preset -> [String: Any]? in
            guard let line = FloatPresetStore.adoptionLine(preset) else { return nil }
            return [
                "id": preset.id.uuidString, "line": line, "fp": fingerprint(preset),
                "name": preset.name, "command": preset.command, "folder": preset.folder,
                "profileID": preset.profileID as Any? ?? NSNull(),
                "client": preset.client?.rawValue as Any? ?? NSNull(),
            ]
        }
        return .init(text: FloatControllerTools.json([
            "items": rows, "refused": unverified.count - rows.count, "total": unverified.count,
        ]))
    }

    private static func sign(_ items: [Item], current: [FloatPreset], store: FloatPresetStore,
                             callerPaneID: String, record: FloatEvents.Recorder)
        -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        let byID = Dictionary(grouping: current, by: \.id)
        let unverified = Set(store.unverifiedPresets())
        var reply: [String: [[String: String]]] = [
            "signed": [], "changed": [], "not_found": [], "refused": [], "already_trusted": [],
        ]
        var matches: [(preset: FloatPreset, fp: String)] = []
        for item in items {
            guard let candidates = byID[item.id], let preset = candidates.first else {
                reply["not_found", default: []].append(["id": item.id.uuidString])
                continue
            }
            let row = identity(preset)
            if candidates.count != 1 {
                reply["refused", default: []].append(row)
            } else if store.isTrusted(preset) {
                reply["already_trusted", default: []].append(row)
            } else if !unverified.contains(preset) || FloatPresetStore.adoptionLine(preset) == nil {
                reply["refused", default: []].append(row)
            } else if fingerprint(preset) != item.fp {
                reply["changed", default: []].append(row)
            } else {
                matches.append((preset, item.fp))
            }
        }

        if !matches.isEmpty {
            guard store.signUnverified(matches.map(\.preset)) else {
                return .failure(.init(message: "프리셋 서명을 저장할 수 없어"))
            }
            reply["signed"] = matches.map { identity($0.preset) }
            for match in matches {
                var fields = identity(match.preset)
                fields["fp"] = match.fp
                record("preset_signed", callerPaneID, fields)
            }
        }
        return .success(.init(text: FloatControllerTools.json(reply)))
    }

    private static func identity(_ preset: FloatPreset) -> [String: String] {
        ["id": preset.id.uuidString, "name": preset.name]
    }

    private static func fingerprint(_ preset: FloatPreset) -> String {
        let digest = SHA256.hash(data: FloatPresetIntegrity.message(preset))
        return FloatAPIAppStore.hex(Data(digest))
    }
}
