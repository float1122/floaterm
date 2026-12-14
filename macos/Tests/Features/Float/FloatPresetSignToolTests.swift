import CryptoKit
import Foundation
import XCTest
@testable import Ghostty

final class FloatPresetSignToolTests: XCTestCase {
    private let tools = ["presets_unsigned", "presets_sign"]
    private let key = SymmetricKey(size: .bits256)
    private let paneID = UUID().uuidString

    func testToolsAreRegisteredForControllerOnly() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        for tool in tools {
            XCTAssertTrue(FloatControllerTools.handles(tool))
            XCTAssertEqual(registry.tool(named: tool)?.scope, "never")
            XCTAssertFalse(FloatAPIDispatch.handles(tool))
        }
    }

    func testAPICallerIsRefused() throws {
        let store = try makeStore([])
        for tool in tools {
            FloatControllerTools.perform(tool: tool, callerPaneID: "api:abc", args: [:], presetStore: {
                XCTFail("API caller reached the preset store")
                return store
            }) { result in
                guard case .failure(let error) = result else { return XCTFail("API caller was allowed") }
                XCTAssertEqual(error.message, "앱은 프리셋 서명 도구를 쓸 수 없어")
            }
        }
    }

    func testNonControllerTakesTheDenialPath() {
        for tool in tools {
            var events = 0
            var completions = 0
            FloatControllerTools.run(tool: tool, callerPaneID: paneID, args: [:],
                                     controllerPaneID: { UUID().uuidString }, recordDenied: { type, pane, fields in
                events += 1
                XCTAssertEqual(type, "controller_denied")
                XCTAssertEqual(pane, self.paneID)
                XCTAssertEqual(fields as? [String: String], ["tool": tool, "reason": "not_controller"])
            }) { result in
                completions += 1
                guard case .failure(let error) = result else { return XCTFail("Non-controller caller was allowed") }
                XCTAssertEqual(error.message, FloatController.notDesignated)
            }
            XCTAssertEqual(events, 1)
            XCTAssertEqual(completions, 1)
        }
    }

    func testUnsignedListingUsesTheExactSheetLineAndHasNoPageCap() throws {
        let preset = FloatPreset(name: "Two\tparts", command: "echo one\necho two", folder: "/tmp/work",
                                 profileID: "work", client: .codex)
        let readable = [preset] + (0..<FloatPresetStore.adoptionMaxEntries).map { makePreset("Preset \($0)") }
        let overlong = String(repeating: "x", count: FloatAPIOwnerAsk.shownLimit + 1)
        let longField = String(repeating: "x", count: FloatAPIOwnerAsk.shownLimit)
        let blocked = [
            makePreset("Hidden", command: "echo \u{202E}hidden"), makePreset("Long", command: overlong),
            FloatPreset(name: longField, command: longField, folder: longField, profileID: longField),
        ]
        let store = try makeStore(readable + blocked)
        let reply = try object(run("presets_unsigned", store: store))
        let rows = try XCTUnwrap(reply["items"] as? [[String: String]])
        XCTAssertEqual(rows.map { $0["id"] }, readable.map { $0.id.uuidString })
        XCTAssertEqual(rows.first, [
            "id": preset.id.uuidString, "fp": fingerprint(preset),
            "line": "이름: Two ⇥ parts · 명령: echo one ⏎ echo two · 폴더: /tmp/work · 계정: work · 클라이언트: codex",
        ])
        XCTAssertEqual(rows.map { $0["line"] }, readable.flatMap { FloatPresetStore.adoptionSheet([$0]).lines })
        XCTAssertEqual(reply["refused"] as? Int, blocked.count)
        XCTAssertEqual(reply["total"] as? Int, readable.count + blocked.count)
    }

    func testStaleFingerprintLeavesTheNewFileContentUnsignedThenMatchingFingerprintSignsIt() throws {
        let old = makePreset("Edited")
        let store = try makeStore([old])
        let stale = try XCTUnwrap((object(run("presets_unsigned", store: store))["items"] as? [[String: String]])?.first?["fp"])
        var edited = old
        edited.command = "echo updated command"
        try JSONEncoder().encode([edited]).write(to: store.fileURL)
        let beforeSign = try Data(contentsOf: store.fileURL)

        let staleReply = try object(run("presets_sign", args: ["items": [item(old, fp: stale)]], store: store))
        XCTAssertEqual(staleReply["changed"] as? [[String: String]], [identity(edited)])
        XCTAssertEqual(staleReply["signed"] as? [[String: String]], [])
        XCTAssertEqual(try Data(contentsOf: store.fileURL), beforeSign)
        XCTAssertFalse(store.isTrusted(edited))
        XCTAssertTrue(store.launchable(edited).preset.command.isEmpty)
        XCTAssertFalse(store.launchable(edited).trustFolder)

        let result = run("presets_sign", args: ["items": [item(edited)]], store: store)
        let signedReply = try object(result)
        XCTAssertEqual(signedReply["signed"] as? [[String: String]], [identity(edited)])
        XCTAssertEqual(signedReply["changed"] as? [[String: String]], [])
        XCTAssertFalse(try result.get().text.contains(edited.command))
        XCTAssertTrue(store.isTrusted(edited))
        XCTAssertEqual(store.launchable(edited).preset, edited)
        XCTAssertTrue(store.launchable(edited).trustFolder)
        XCTAssertEqual(try store.reload(), 1)
        XCTAssertTrue(store.isTrusted(edited))
        XCTAssertTrue(FloatPresetStore(fileURL: store.fileURL, key: { self.key }).isTrusted(edited))
    }

    func testBatchReportsPerItemOutcomesAndRecordsOnlySignedPresets() throws {
        let first = makePreset("First")
        let second = makePreset("Second")
        let hidden = makePreset("Hidden", command: "echo \u{200B}hidden")
        let long = makePreset("Long", command: String(repeating: "x", count: FloatAPIOwnerAsk.shownLimit + 1))
        let missing = makePreset("Missing")
        let trusted = makePreset("Trusted")
        let store = try makeStore([first, second, hidden, long])
        XCTAssertTrue(store.add(trusted))
        var events: [(type: String, pane: String, fields: [String: String]?)] = []
        let items = [item(first), item(second), item(hidden), item(long), item(missing), item(trusted)]
        let result = FloatPresetSignTools.run(tool: "presets_sign", callerPaneID: paneID, args: ["items": items],
                                             store: store, record: { events.append(($0, $1, $2 as? [String: String])) })
        let reply = try object(result)
        XCTAssertEqual(reply["signed"] as? [[String: String]], [identity(first), identity(second)])
        XCTAssertEqual(reply["refused"] as? [[String: String]], [identity(hidden), identity(long)])
        XCTAssertEqual(reply["not_found"] as? [[String: String]], [["id": missing.id.uuidString]])
        XCTAssertEqual(reply["already_trusted"] as? [[String: String]], [identity(trusted)])
        XCTAssertEqual(events.map(\.type), ["preset_signed", "preset_signed"])
        XCTAssertEqual(events.map(\.pane), [paneID, paneID])
        XCTAssertEqual(events.map(\.fields), [first, second].map { preset in
            ["id": preset.id.uuidString, "name": preset.name, "fp": fingerprint(preset)]
        })
        XCTAssertEqual(try store.reload(), 5)
        XCTAssertFalse(store.isTrusted(hidden))
        XCTAssertFalse(store.isTrusted(long))
    }

    func testEmptyAndOverLimitBatchesAreErrors() throws {
        let preset = makePreset("Pending")
        let store = try makeStore([preset])
        let original = try Data(contentsOf: store.fileURL)
        for items in [[], Array(repeating: item(preset), count: 51)] {
            XCTAssertThrowsError(try run("presets_sign", args: ["items": items], store: store).get())
        }
        XCTAssertFalse(store.isTrusted(preset))
        XCTAssertEqual(try Data(contentsOf: store.fileURL), original)
    }

    func testLaunchOnlyRecordsTheWaitingCountOnceWithAKey() throws {
        let presets = [makePreset("Pending"), makePreset("Hidden", command: "echo \u{200B}hidden")]
        let store = try makeStore(presets, ownerAsk: { _, _ in XCTFail("Launch asked for owner adoption") })
        var events: [(type: String, pane: String, fields: [String: Int]?)] = []
        let record: (String, String, [String: Any]) -> Void = { events.append(($0, $1, $2 as? [String: Int])) }
        store.handleLaunch(record: record)
        store.handleLaunch(record: record)
        XCTAssertFalse(store.adoptionAsked)
        XCTAssertEqual(events.map(\.type), ["preset_unsigned_waiting"])
        XCTAssertEqual(events.map(\.pane), [""])
        XCTAssertEqual(events.map(\.fields), [["count": 2]])
        XCTAssertTrue(presets.allSatisfy { !store.isTrusted($0) })

        let noKey = FloatPresetStore(fileURL: store.fileURL, key: { nil })
        noKey.handleLaunch(record: record)
        let empty = try makeStore([])
        empty.handleLaunch(record: record)
        XCTAssertEqual(events.count, 1)
    }

    func testLaunchWiresTheNonblockingHook() throws {
        let root = try XCTUnwrap(FloatTestSource.root)
        let menu = root.appendingPathComponent("macos/Sources/Features/Float/FloatMenu.swift")
        let source = try String(contentsOf: menu, encoding: .utf8)
        XCTAssertFalse(source.contains("askAdoptionIfNeeded("))
        XCTAssertTrue(source.contains("handleLaunch()"))
        XCTAssertTrue(source.contains("notifyKeyMissingWhenAWindowExists()"))
    }

    private func makePreset(_ name: String, command: String = "echo saved command") -> FloatPreset {
        FloatPreset(name: name, command: command, folder: "/tmp/saved-folder")
    }

    private func makeStore(_ presets: [FloatPreset],
                           ownerAsk: @escaping FloatPresetStore.OwnerAsk = { _, _ in XCTFail("Unexpected adoption ask") })
        throws -> FloatPresetStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("float-preset-sign-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("presets.json")
        try JSONEncoder().encode(presets).write(to: file)
        return FloatPresetStore(fileURL: file, key: { self.key }, ownerAsk: ownerAsk)
    }

    private func fingerprint(_ preset: FloatPreset) -> String {
        SHA256.hash(data: FloatPresetIntegrity.message(preset)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func item(_ preset: FloatPreset, fp: String? = nil) -> [String: String] {
        ["id": preset.id.uuidString, "fp": fp ?? fingerprint(preset)]
    }

    private func identity(_ preset: FloatPreset) -> [String: String] {
        ["id": preset.id.uuidString, "name": preset.name]
    }

    private func run(_ tool: String, args: [String: Any] = [:], store: FloatPresetStore)
        -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        var response: Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError>?
        FloatControllerTools.perform(tool: tool, callerPaneID: paneID, args: args, presetStore: { store }) {
            response = $0
        }
        return response ?? .failure(.init(message: "No response from \(tool)"))
    }

    private func object(_ result: Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError>) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.get().text.utf8)) as? [String: Any])
    }
}
