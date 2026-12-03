import Foundation
import XCTest
@testable import Ghostty

final class FloatMobileSettingsTests: XCTestCase {
    func testUnicodeLineAndParagraphSeparatorsAreRejected() {
        let item = FloatMobileSetting(key: "autoCompactExclude", type: .string, value: "", writable: true)
        for separator in ["\u{2028}", "\u{2029}", "\n", "\r"] {
            XCTAssertFalse(item.accepts("one" + separator + "two"))
            XCTAssertEqual(FloatSettings.safeExcludeEntries(["safe", "one" + separator + "two"]), ["safe"])
        }
        XCTAssertTrue(item.accepts("one,two"))
    }

    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FloatSettingsTests-\(UUID().uuidString)")
        var reloads = 0
        var assistant = FloatAssistant.Config.defaults
        var status = FloatMobileSettingsGroup.Status(accountsSignedIn: 3, cloudRegistered: true, ownerBotRegistered: false,
                                                    peersCount: 2, hostsCount: 1, presetsCount: 4)
        lazy var store = FloatSettingsStore(fileURL: root.appendingPathComponent("float.conf"), reload: { [weak self] in self?.reloads += 1 })
        var groups: [FloatMobileSettingsGroup] {
            [.terminal(store: store), .assistant(read: { [weak self] in self?.assistant ?? .defaults }),
             .status(read: { [weak self] in self?.status ?? .init() })]
        }
        lazy var settings = FloatMobileSettings(file: root.appendingPathComponent("mobile-settings.json"), groups: groups)
        func revision() throws -> Int { try XCTUnwrap(settings.get().body["revision"] as? Int) }
    }

    private func items(_ body: [String: Any]) throws -> [[String: Any]] {
        try XCTUnwrap(body["groups"] as? [[String: Any]]).flatMap { $0["items"] as? [[String: Any]] ?? [] }
    }

    func testGetSchemaContainsOnlyAllowlistedSettingsAndStatus() throws {
        let f = Fixture()
        let response = f.settings.get()
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(Set(response.body.keys), ["schemaVersion", "revision", "groups"])
        XCTAssertEqual(response.body["schemaVersion"] as? Int, 1)
        let groups = try XCTUnwrap(response.body["groups"] as? [[String: Any]])
        XCTAssertEqual(groups.compactMap { $0["id"] as? String }, ["terminal", "assistant", "status"])
        let rows = try items(response.body)
        XCTAssertEqual(rows.count, 23)
        XCTAssertEqual(rows.filter { $0["writable"] as? Bool == true }.count, 9)
        XCTAssertEqual(rows.first { $0["key"] as? String == "fontSize" }?["value"] as? String, "default")
        XCTAssertEqual(rows.first { $0["key"] as? String == "accountsSignedIn" }?["value"] as? Int, 3)
        for row in rows {
            XCTAssertTrue(Set(row.keys).isSubset(of: ["key", "type", "value", "range", "options", "writable"]))
        }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: response.body), as: UTF8.self)
        for secretField in ["email", "token", "password", "hostName", "path", f.root.path] { XCTAssertFalse(text.contains(secretField)) }
        XCTAssertEqual(try f.revision(), try f.revision())
    }

    func testPatchUsesSameSaveAndReloadPathAndPersistsRevision() throws {
        let f = Fixture()
        let old = try f.revision()
        let response = f.settings.patch(ifMatch: String(old), payload: ["ifMatch": old, "changes": ["scrollbackLines": 20000, "showPaneHeader": false,
                                                                                  "fontFamily": "Menlo", "fontSize": "18"]])
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(f.store.settings.scrollbackLines, 20000)
        XCTAssertFalse(f.store.settings.showPaneHeader)
        XCTAssertEqual(f.store.settings.fontFamily, "Menlo")
        XCTAssertEqual(f.store.settings.fontSize, 18)
        XCTAssertEqual(f.reloads, 1)
        XCTAssertEqual(try f.revision(), old + 1)
        let saved = FloatSettings.parse(try String(contentsOf: f.store.fileURL, encoding: .utf8))
        XCTAssertEqual(saved, f.store.settings)
        let restarted = FloatMobileSettings(file: f.root.appendingPathComponent("mobile-settings.json"), groups: f.groups)
        XCTAssertEqual(restarted.get().body["revision"] as? Int, old + 1)
        var macChange = f.store.settings
        macChange.autoCompact = false
        try f.store.save(macChange)
        let revisionFile = try Data(contentsOf: f.root.appendingPathComponent("mobile-settings.json"))
        let persisted = try XCTUnwrap(try JSONSerialization.jsonObject(with: revisionFile) as? [String: Any])
        XCTAssertEqual(persisted["revision"] as? Int, old + 2)
        XCTAssertEqual(try f.revision(), old + 2)
        XCTAssertEqual(restarted.get().body["revision"] as? Int, old + 2)
    }

    func testEveryValidationRunsBeforeAnyApply() throws {
        let f = Fixture()
        let revision = try f.revision()
        let original = f.store.settings
        let invalid: [[String: Any]] = [
            ["scrollbackLines": 20000, "unknown": 1],
            ["scrollbackLines": 20000, "accountsSignedIn": 9],
            ["scrollbackLines": -1], ["scrollbackLines": 1000001], ["scrollbackLines": true], ["scrollbackLines": 1.5],
            ["showPaneHeader": 1], ["showPaneHeader": "true"], ["fontSize": "37"], ["fontSize": 18],
            ["autoCompactThreshold": 96], ["hangulFontFamily": "x=y"], ["fontFamily": "bad\nconfig"],
            ["assistant.login": "off"], ["assistant.purchase": "allow"],
            Dictionary(uniqueKeysWithValues: (0..<33).map { ("unknown\($0)", $0 as Any) }), [:],
        ]
        for changes in invalid {
            XCTAssertEqual(f.settings.patch(ifMatch: String(revision), payload: ["ifMatch": revision, "changes": changes]).status, 400)
            XCTAssertEqual(f.store.settings, original)
            XCTAssertEqual(f.reloads, 0)
            XCTAssertEqual(try f.revision(), revision)
        }
        for header in ["", "\"1\"", "01", "-1", "1.0"] as [String?] {
            XCTAssertEqual(f.settings.patch(ifMatch: header, payload: ["ifMatch": revision, "changes": ["showPaneHeader": false]]).status, 400)
        }
    }

    func testStaleRevisionReturnsLatestAndDoesNotApply() throws {
        let f = Fixture()
        let old = try f.revision()
        var macChange = f.store.settings
        macChange.scrollbackLines = 30000
        try f.store.save(macChange)
        let result = f.settings.patch(ifMatch: String(old), payload: ["ifMatch": old, "changes": ["scrollbackLines": 20000]])
        XCTAssertEqual(result.status, 409)
        let latest = try XCTUnwrap(result.body["latest"] as? [String: Any])
        XCTAssertEqual(latest["revision"] as? Int, old + 1)
        XCTAssertEqual(try items(latest).first { $0["key"] as? String == "scrollbackLines" }?["value"] as? Int, 30000)
        XCTAssertEqual(f.store.settings.scrollbackLines, 30000)
    }

    func testSnapshotFallbackFindsAssistantAndStatusChangesWithoutNotifications() throws {
        let f = Fixture()
        let old = try f.revision()
        f.assistant.modes[.login] = .off
        f.status.peersCount += 1
        XCTAssertEqual(try f.revision(), old + 1)
        XCTAssertEqual(try f.revision(), old + 1)
    }

    func testDefaultFontAndEmptyFontRoundTripWithoutChangingDefaults() throws {
        let f = Fixture()
        let old = try f.revision()
        let result = f.settings.patch(ifMatch: String(old), payload: ["ifMatch": old, "changes": ["fontSize": "default", "fontFamily": "",
                                                                                           "hangulFontFamily": "", "autoCompactExclude": "controller, worker"]])
        XCTAssertEqual(result.status, 200)
        XCTAssertNil(f.store.settings.fontSize)
        XCTAssertNil(f.store.settings.fontFamily)
        XCTAssertEqual(f.store.settings.hangulFontFamily, "")
        XCTAssertEqual(f.store.settings.autoCompactExclude, ["controller", "worker"])
    }

    func testStringValuesAreMaskedAndNotPersistedInRevisionFile() throws {
        let f = Fixture()
        var next = f.store.settings
        next.autoCompactExclude = ["/private/example/project", "fake@example.invalid"]
        try f.store.save(next)
        let rows = try items(f.settings.get().body)
        XCTAssertEqual(rows.first { $0["key"] as? String == "autoCompactExclude" }?["value"] as? String, FloatRedact.mask)
        let persisted = try String(contentsOf: f.root.appendingPathComponent("mobile-settings.json"), encoding: .utf8)
        XCTAssertFalse(persisted.contains("project"))
        XCTAssertFalse(persisted.contains("example.invalid"))
    }

    func testExtraProviderCanRegisterAndValidationRemainsAtomicAcrossGroups() throws {
        let f = Fixture()
        var extra = false
        f.settings.register(.init(id: "extra", title: "Extra", snapshot: {
            [.init(key: "extra.flag", type: .bool, value: extra, writable: true)]
        }, prepare: { changes in
            guard let flag = changes["extra.flag"] as? Bool, flag else { throw FloatMobileSettings.Failure.invalid }
            let previous = extra
            return .init(commit: { extra = flag }, rollback: { extra = previous })
        }))
        let old = try f.revision()
        XCTAssertEqual(f.settings.patch(ifMatch: String(old), payload: ["ifMatch": old, "changes": ["showPaneHeader": false, "extra.flag": false]]).status, 400)
        XCTAssertTrue(f.store.settings.showPaneHeader)
        XCTAssertEqual(f.reloads, 0)
        XCTAssertEqual(f.settings.patch(ifMatch: String(old), payload: ["ifMatch": old, "changes": ["showPaneHeader": false, "extra.flag": true]]).status, 200)
        XCTAssertTrue(extra)
        XCTAssertFalse(f.store.settings.showPaneHeader)
    }

    func testLaterProviderFailureRollsBackEarlierStore() throws {
        enum Failed: Error { case write }
        let f = Fixture()
        f.settings.register(.init(id: "fail", title: "Fail", snapshot: {
            [.init(key: "fail.flag", type: .bool, value: false, writable: true)]
        }, prepare: { _ in .init(commit: { throw Failed.write }, rollback: {}) }))
        let old = try f.revision()
        XCTAssertEqual(f.settings.patch(ifMatch: String(old), payload: ["ifMatch": old, "changes": ["showPaneHeader": false, "fail.flag": true]]).status, 500)
        XCTAssertTrue(f.store.settings.showPaneHeader)
        XCTAssertEqual(try f.revision(), old)
    }

    func testCorruptRevisionFailsClosedWithoutResettingOrApplying() throws {
        let f = Fixture()
        let file = f.root.appendingPathComponent("mobile-settings.json")
        try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: true)
        let corrupt = Data("invalid-revision-state".utf8)
        try corrupt.write(to: file)
        let settings = FloatMobileSettings(file: file, groups: f.groups)
        XCTAssertEqual(settings.get().status, 500)
        XCTAssertEqual(settings.patch(ifMatch: "0", payload: ["ifMatch": 0, "changes": ["showPaneHeader": false]]).status, 500)
        XCTAssertEqual(f.reloads, 0)
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    func testSignedRoutesBiometricGateAuditAndUnsolicitedWebSocketChange() throws {
        let f = Fixture()
        let h = MobileHarness.make(configure: { $0.settingsGroups = { f.groups } })
        let phone = FakePhone()
        XCTAssertTrue(mobilePair(h, phone))
        XCTAssertTrue(mobileOpenSession(h, phone))
        let session = try XCTUnwrap(mobileWSSession(h, phone))
        let initial = h.server.wsTick(session).compactMap { phone.openWS($0) }
        XCTAssertEqual(initial.first?["t"] as? String, "settings_changed")
        XCTAssertTrue(h.server.wsTick(session).isEmpty)
        let get = h.server.handle(phone.request("GET", "/v1/settings", now: h.clock.now), remoteIP: phone.ip).response
        XCTAssertEqual(get.status, 200)
        let body = try XCTUnwrap(phone.open(get, seq: phone.seq))
        let old = try XCTUnwrap(body["revision"] as? Int)
        let changes: [String: Any] = ["ifMatch": old, "changes": ["fontFamily": "Menlo"]]
        let headers = ["if-match": String(old)]
        let refused = h.server.handle(phone.request("PATCH", "/v1/settings", json: changes, now: h.clock.now, extraHeaders: headers), remoteIP: phone.ip).response
        XCTAssertEqual(refused.status, 403)
        XCTAssertEqual((phone.open(refused, seq: phone.seq)?["error"] as? [String: Any])?["code"] as? String, "biometric_required")
        XCTAssertEqual(f.reloads, 0)
        let patch = h.server.handle(phone.request("PATCH", "/v1/settings", json: changes, key: "b", now: h.clock.now, extraHeaders: headers), remoteIP: phone.ip).response
        XCTAssertEqual(patch.status, 200)
        XCTAssertEqual(phone.open(patch, seq: phone.seq)?["revision"] as? Int, old + 1)
        let events = h.events.all().filter { $0.0 == "mobile_settings_patch" }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.1["keys"] as? [String], ["fontFamily"])
        XCTAssertFalse(String(describing: events).contains("Menlo"))
        let pushed = h.server.wsTick(session).compactMap { phone.openWS($0) }
        XCTAssertEqual(pushed.first?["revision"] as? Int, old + 1)
        var macChange = f.store.settings
        macChange.autoCompact = false
        try f.store.save(macChange)
        let macPushed = h.server.wsTick(session).compactMap { phone.openWS($0) }
        XCTAssertEqual(macPushed.first?["revision"] as? Int, old + 2)
        XCTAssertTrue(h.server.wsTick(session).isEmpty)
    }
    func testSealedBodyRevisionRequiredHeaderMustMatchAndStaleConflicts() throws {
        let f = Fixture()
        let old = try f.revision()
        let payload: [String: Any] = ["ifMatch": old, "changes": ["showPaneHeader": false]]
        XCTAssertEqual(f.settings.patch(ifMatch: String(old + 1), payload: payload).status, 400)
        XCTAssertEqual(f.settings.patch(ifMatch: String(old), payload: ["changes": ["showPaneHeader": false]]).status, 400)
        XCTAssertEqual(f.reloads, 0)
        XCTAssertEqual(f.settings.patch(ifMatch: nil, payload: payload).status, 200)
        XCTAssertEqual(f.settings.patch(ifMatch: nil, payload: payload).status, 409)
        XCTAssertEqual(f.reloads, 1)
    }

    func testTwoSocketsShareAtMostOneSettingsSnapshotPerSecond() throws {
        var snapshots = 0
        let group = FloatMobileSettingsGroup(id: "counter", title: "Counter", snapshot: {
            snapshots += 1
            return [.init(key: "counter", type: .int, value: 1)]
        })
        let h = MobileHarness.make(configure: { $0.settingsGroups = { [group] } })
        let phone = FakePhone()
        XCTAssertTrue(mobilePair(h, phone))
        XCTAssertTrue(mobileOpenSession(h, phone))
        let first = try XCTUnwrap(mobileWSSession(h, phone))
        XCTAssertTrue(mobileOpenSession(h, phone))
        let second = try XCTUnwrap(mobileWSSession(h, phone))
        let before = snapshots
        for _ in 0..<4 { _ = h.server.wsTick(first); _ = h.server.wsTick(second) }
        XCTAssertEqual(snapshots - before, 1)
        h.clock.now = h.clock.now.addingTimeInterval(1)
        _ = h.server.wsTick(first); _ = h.server.wsTick(second)
        XCTAssertEqual(snapshots - before, 2)
    }

    func testSignedSettingsHeaderTamperingCannotReplaceBodyRevision() throws {
        let f = Fixture()
        let h = MobileHarness.make(configure: { $0.settingsGroups = { f.groups } })
        let phone = FakePhone()
        XCTAssertTrue(mobilePair(h, phone))
        XCTAssertTrue(mobileOpenSession(h, phone))
        let response = h.server.handle(phone.request("GET", "/v1/settings", now: h.clock.now), remoteIP: phone.ip).response
        let old = try XCTUnwrap(phone.open(response, seq: phone.seq)?["revision"] as? Int)
        let body: [String: Any] = ["ifMatch": old, "changes": ["showPaneHeader": false]]
        let mismatch = h.server.handle(phone.request("PATCH", "/v1/settings", json: body, key: "b", now: h.clock.now,
            extraHeaders: ["if-match": String(old + 1)]), remoteIP: phone.ip).response
        XCTAssertEqual(mismatch.status, 400)
        XCTAssertEqual(f.reloads, 0)
        let accepted = h.server.handle(phone.request("PATCH", "/v1/settings", json: body, key: "b", now: h.clock.now), remoteIP: phone.ip).response
        XCTAssertEqual(accepted.status, 200)
        let stale = h.server.handle(phone.request("PATCH", "/v1/settings", json: body, key: "b", now: h.clock.now), remoteIP: phone.ip).response
        XCTAssertEqual(stale.status, 409)
        XCTAssertEqual(f.reloads, 1)
    }

}
