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
                  let fp = args["fp"] as? String else { return nil }
            self.id = id
            self.fp = fp
        }
    }

    static func run(tool: String, callerPaneID: String, args: [String: Any], store: FloatPresetStore,
                    record: FloatEvents.Recorder = FloatEvents.recordWithoutPaneContext)
        -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        switch tool {
        case "presets_unsigned":
            let unverified = store.unverifiedPresets()
            let rows = unverified.compactMap { preset -> [String: String]? in
                guard let line = FloatPresetStore.adoptionLine(preset) else { return nil }
                return ["id": preset.id.uuidString, "line": line, "fp": fingerprint(preset)]
            }
            return .success(.init(text: FloatControllerTools.json([
                "items": rows, "refused": unverified.count - rows.count, "total": unverified.count,
            ])))
        case "presets_sign":
            guard let raw = args["items"] as? [[String: Any]], (1...maxItems).contains(raw.count) else {
                return .failure(.init(message: "items는 1개에서 \(maxItems)개까지 넣을 수 있어"))
            }
            let items = raw.compactMap(Item.init)
            guard items.count == raw.count else {
                return .failure(.init(message: "각 item에 UUID 형식의 id와 fp가 필요해"))
            }
            return sign(items, store: store, callerPaneID: callerPaneID, record: record)
        default:
            return .failure(.init(message: "알 수 없는 프리셋 서명 도구"))
        }
    }

    private static func sign(_ items: [Item], store: FloatPresetStore, callerPaneID: String, record: FloatEvents.Recorder)
        -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        let current: [FloatPreset]
        do {
            // The file may have been edited since the controller read the list.
            try store.reload()
            current = store.presets
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            current = []
        } catch {
            return .failure(.init(message: "presets.json을 읽을 수 없어"))
        }

        let byID = Dictionary(grouping: current, by: \.id)
        let unverified = Set(store.unverifiedPresets())
        var reply: [String: [[String: String]]] = [
            "signed": [], "changed": [], "not_found": [], "refused": [], "already_trusted": [],
        ]
        var matches: [(preset: FloatPreset, fp: String)] = []
        var matchedIDs: Set<UUID> = []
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
            } else if matchedIDs.insert(item.id).inserted {
                matches.append((preset, item.fp))
            } else {
                reply["already_trusted", default: []].append(row)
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
        return FloatAPIAppStore.hex(Data(digest.prefix(8)))
    }
}
