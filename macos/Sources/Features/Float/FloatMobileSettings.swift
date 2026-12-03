import CoreFoundation
import CryptoKit
import Foundation
import OSLog

/// One allowlisted setting. Providers must return display-safe values, never credentials or paths.
struct FloatMobileSetting {
    enum Kind: String { case bool, int, string, enumeration = "enum" }
    let key: String
    let type: Kind
    let value: Any
    var range: ClosedRange<Int>? = nil
    var options: [String]? = nil
    var writable = false

    var json: [String: Any] {
        var row: [String: Any] = ["key": key, "type": type.rawValue, "value": value, "writable": writable]
        if let range { row["range"] = [range.lowerBound, range.upperBound] }
        if let options { row["options"] = options }
        return row
    }

    func accepts(_ candidate: Any) -> Bool {
        switch type {
        case .bool:
            guard let number = candidate as? NSNumber else { return false }
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        case .int:
            guard let number = candidate as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let integer = Int(number.stringValue) else { return false }
            return range?.contains(integer) ?? true
        case .string:
            guard let text = candidate as? String, text.count <= 4000 else { return false }
            return !text.unicodeScalars.contains { CharacterSet.controlCharacters.union(.newlines).contains($0) }
        case .enumeration:
            guard let text = candidate as? String else { return false }
            return options?.contains(text) == true
        }
    }
}

/// Prepare is pure validation; commit must either succeed or leave its store unchanged.
/// Rollback restores the captured state if a later provider or revision persistence fails.
struct FloatMobileSettingsMutation {
    let commit: () throws -> Void
    let rollback: () throws -> Void
}

struct FloatMobileSettingsGroup {
    let id: String
    let title: String
    let snapshot: () -> [FloatMobileSetting]
    var prepare: ([String: Any]) throws -> FloatMobileSettingsMutation = { _ in throw FloatMobileSettings.Failure.invalid }
    /// Optional existing save signals. Sources without signals are compared on GET and WS ticks.
    var notifications: [Notification.Name] = []
    var notificationObject: AnyObject? = nil
}

/// A provider registry independent of HTTP, with one persisted revision for the entire public schema.
/// Live operations run on the main thread, including validation and commits, to serialize with Mac UI saves.
final class FloatMobileSettings {
    enum Failure: Error { case invalid, exhausted, storage }
    private struct State: Codable { var revision: Int = 0; var hash = "" }
    private static let logger = Logger(subsystem: "do.float.term", category: "mobile-settings")
    private let lock = NSRecursiveLock()
    private let file: URL
    private let onMain: Bool
    private let scrub: (String) -> String
    private var state: State
    private let stateReadable: Bool
    private var groups: [FloatMobileSettingsGroup] = []
    private var observers: [NSObjectProtocol] = []
    private var applying = false
    private var revisionCheckedAt: Date?
    private var cachedRevision: Int?

    init(file: URL, groups: [FloatMobileSettingsGroup], onMain: Bool = false, scrub: @escaping (String) -> String = { $0 }) {
        self.file = file
        self.onMain = onMain
        self.scrub = scrub
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(State.self, from: data), saved.revision >= 0 {
            state = saved
            stateReadable = true
        } else {
            state = State()
            // An existing but unreadable/corrupt revision file must never reset the counter.
            stateReadable = !FileManager.default.fileExists(atPath: file.path)
        }
        for group in groups { register(group) }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// Register at composition time; duplicate group/key IDs fail closed when the schema is read.
    func register(_ group: FloatMobileSettingsGroup) {
        synchronized {
            groups.append(group)
            for name in group.notifications {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: group.notificationObject, queue: nil) { [weak self] _ in
                    // Save notifications may be posted during a PATCH; its single transaction owns that bump.
                    self?.signalChanged()
                })
            }
        }
    }

    private func synchronized<T>(_ body: () -> T) -> T {
        if onMain, !Thread.isMainThread { return DispatchQueue.main.sync { self.synchronized(body) } }
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func signalChanged() {
        synchronized {
            guard !applying else { return }
            do { _ = try refresh() } catch { Self.logger.error("settings revision could not be saved") }
        }
    }

    private func rows() throws -> [[String: Any]] {
        var ids = Set<String>()
        var keys = Set<String>()
        return try groups.map { group in
            guard ids.insert(group.id).inserted else { throw Failure.invalid }
            let items = group.snapshot()
            for item in items {
                guard keys.insert(item.key).inserted, item.accepts(item.value) else { throw Failure.invalid }
            }
            return ["id": group.id, "title": group.title, "items": items.map(\.json)]
        }
    }

    private func persist(_ next: State) throws {
        try FloatPeerFiles.writePrivate(try JSONEncoder().encode(next), to: file)
        state = next
        cachedRevision = next.revision
    }

    private func fingerprint(_ rows: [[String: Any]]) throws -> String {
        let bytes = try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
        return FloatMobileProtocol.hex(Data(SHA256.hash(data: bytes)))
    }

    private func refresh() throws -> [String: Any] {
        guard stateReadable else { throw Failure.storage }
        let current = try rows()
        let hash = try fingerprint(current)
        if hash != state.hash {
            guard state.revision < Int.max else { throw Failure.exhausted }
            try persist(State(revision: state.revision + 1, hash: hash))
        }
        // Hash the original snapshot, but send only masked text. Neither originals nor text values are persisted.
        let displayed = current.map { group -> [String: Any] in
            var group = group
            group["items"] = (group["items"] as? [[String: Any]] ?? []).map { item -> [String: Any] in
                var item = item
                if item["type"] as? String == "string", let text = item["value"] as? String {
                    item["value"] = text.contains("/") || text.contains("\\") || text.contains("@")
                        ? FloatRedact.mask : FloatRedact.redact(scrub(text))
                }
                return item
            }
            return group
        }
        return ["schemaVersion": 1, "revision": state.revision, "groups": displayed]
    }

    func get() -> (status: Int, body: [String: Any]) {
        synchronized {
            do { return (200, try refresh()) } catch { return (500, FloatMobileError.internalError.body) }
        }
    }

    /// Also called without any subscriptions: settings_changed is an unsolicited WS message.
    func revision(now: Date = Date()) -> Int? {
        synchronized {
            guard !groups.isEmpty else { return nil }
            if let checked = revisionCheckedAt, now.timeIntervalSince(checked) < 1 { return cachedRevision }
            revisionCheckedAt = now
            let answer = get()
            cachedRevision = answer.status == 200 ? answer.body["revision"] as? Int : nil
            return cachedRevision
        }
    }

    func patch(ifMatch: String?, payload: [String: Any]) -> (status: Int, body: [String: Any]) {
        synchronized {
            let bad = (400, FloatMobileError.badRequest.body)
            guard let number = payload["ifMatch"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let expected = Int(number.stringValue), expected >= 0,
                  ifMatch == nil || ifMatch == String(expected),
                  Set(payload.keys) == ["ifMatch", "changes"], let changes = payload["changes"] as? [String: Any],
                  (1...32).contains(changes.count) else { return bad }
            do {
                let latest = try refresh()
                guard expected == state.revision else {
                    var body = FloatMobileError.conflict.body
                    body["latest"] = latest
                    return (409, body)
                }
                let snapshots = groups.map { $0.snapshot() }
                let items = snapshots.flatMap { $0 }
                for (key, value) in changes {
                    guard let item = items.first(where: { $0.key == key }), item.writable, item.accepts(value) else { return bad }
                }
                // Validate every provider before any store is touched.
                var mutations: [FloatMobileSettingsMutation] = []
                for (group, snapshot) in zip(groups, snapshots) {
                    let keys = Set(snapshot.map(\.key))
                    let selected = changes.filter { keys.contains($0.key) }
                    if !selected.isEmpty { mutations.append(try group.prepare(selected)) }
                }
                guard state.revision < Int.max else { throw Failure.exhausted }
                applying = true
                defer { applying = false }
                var committed: [FloatMobileSettingsMutation] = []
                do {
                    for mutation in mutations { try mutation.commit(); committed.append(mutation) }
                    let hash = try fingerprint(rows())
                    try persist(State(revision: state.revision + 1, hash: hash))
                } catch {
                    for mutation in committed.reversed() {
                        do { try mutation.rollback() } catch { Self.logger.error("settings rollback failed") }
                    }
                    return (500, FloatMobileError.internalError.body)
                }
                return (200, ["revision": state.revision])
            } catch Failure.invalid { return bad }
            catch { return (500, FloatMobileError.internalError.body) }
        }
    }
}

// MARK: Public providers

extension FloatMobileSettingsGroup {
    static func terminal(store: FloatSettingsStore) -> Self {
        Self(id: "terminal", title: "터미널", snapshot: {
            let value = store.settings
            return [
                .init(key: "scrollbackLines", type: .int, value: value.scrollbackLines, range: FloatSettings.lineRange, writable: true),
                .init(key: "scrollbackMegabytes", type: .int, value: value.scrollbackMegabytes, range: FloatSettings.megabyteRange, writable: true),
                .init(key: "showPaneHeader", type: .bool, value: value.showPaneHeader, writable: true),
                // An enum preserves nil (Ghostty default) without adding a sentinel to the numeric range.
                .init(key: "fontSize", type: .enumeration, value: value.fontSize.map(String.init) ?? "default",
                      options: ["default"] + FloatSettings.fontSizeRange.map(String.init), writable: true),
                .init(key: "fontFamily", type: .string, value: value.fontFamily ?? "", writable: true),
                .init(key: "hangulFontFamily", type: .string, value: value.hangulFontFamily, writable: true),
                .init(key: "autoCompact", type: .bool, value: value.autoCompact, writable: true),
                .init(key: "autoCompactThreshold", type: .int, value: value.autoCompactThreshold,
                      range: FloatAutoCompactRules.thresholdRange, writable: true),
                .init(key: "autoCompactExclude", type: .string, value: value.autoCompactExclude.joined(separator: ", "), writable: true),
            ]
        }, prepare: { changes in
            let previous = store.settings
            var next = previous
            for (key, value) in changes {
                switch key {
                case "scrollbackLines": next.scrollbackLines = (value as? NSNumber)?.intValue ?? previous.scrollbackLines
                case "scrollbackMegabytes": next.scrollbackMegabytes = (value as? NSNumber)?.intValue ?? previous.scrollbackMegabytes
                case "showPaneHeader": next.showPaneHeader = value as? Bool ?? previous.showPaneHeader
                case "fontSize": next.fontSize = (value as? String).flatMap(Int.init)
                case "fontFamily", "hangulFontFamily":
                    guard let text = value as? String,
                          text.isEmpty || FloatSettings.safeFontName(text, field: key, codepointMap: key == "hangulFontFamily") != nil
                    else { throw FloatMobileSettings.Failure.invalid }
                    if key == "fontFamily" { next.fontFamily = text.isEmpty ? nil : text }
                    else { next.hangulFontFamily = text }
                case "autoCompact": next.autoCompact = value as? Bool ?? previous.autoCompact
                case "autoCompactThreshold": next.autoCompactThreshold = (value as? NSNumber)?.intValue ?? previous.autoCompactThreshold
                case "autoCompactExclude":
                    guard let text = value as? String else { throw FloatMobileSettings.Failure.invalid }
                    next.autoCompactExclude = FloatSettings.safeExcludeEntries(text.split(separator: ",").map(String.init))
                default: throw FloatMobileSettings.Failure.invalid
                }
            }
            let saved = next.clamped()
            return .init(commit: { try store.save(saved) }, rollback: { try store.save(previous) })
        }, notifications: [FloatSettingsStore.didSave], notificationObject: store)
    }

    static func assistant(read: @escaping () -> FloatAssistant.Config) -> Self {
        Self(id: "assistant", title: "비서 모드", snapshot: {
            let config = read()
            return FloatAssistant.Kind.allCases.map {
                .init(key: "assistant." + $0.rawValue, type: .enumeration, value: config.mode($0).rawValue, options: ["ask", "auto", "off"])
            }
        })
    }

    struct Status {
        var accountsSignedIn = 0
        var cloudRegistered = false
        var ownerBotRegistered = false
        var peersCount = 0
        var hostsCount = 0
        var presetsCount = 0
    }

    static func status(read: @escaping () -> Status) -> Self {
        Self(id: "status", title: "맥 상태", snapshot: {
            let value = read()
            return [
                .init(key: "accountsSignedIn", type: .int, value: value.accountsSignedIn),
                .init(key: "cloudRegistered", type: .bool, value: value.cloudRegistered),
                .init(key: "ownerBotRegistered", type: .bool, value: value.ownerBotRegistered),
                .init(key: "peersCount", type: .int, value: value.peersCount),
                .init(key: "hostsCount", type: .int, value: value.hostsCount),
                .init(key: "presetsCount", type: .int, value: value.presetsCount),
            ]
        })
    }

    static func publicGroups() -> [Self] {
        [terminal(store: .shared), assistant(read: { FloatAssistant.configured() }), status(read: {
            let profiles = FloatProfileStore.shared
            return Status(accountsSignedIn: profiles.accounts.count,
                          cloudRegistered: profiles.all.contains { FileManager.default.fileExists(atPath: FloatCloud.githubLoginFile(for: $0).path) },
                          ownerBotRegistered: FloatOwnerBot.shared.state.isMobileRegistered,
                          peersCount: FloatPeerService.shared.pins.peers.count,
                          hostsCount: FloatRemoteHosts.load().hosts.count,
                          presetsCount: FloatPresetStore.shared.presets.count)
        })]
    }
}

private extension FloatOwnerBot.State {
    var isMobileRegistered: Bool {
        if case .connected = self { return true }
        return false
    }
}
