import Darwin
import Foundation
import XCTest
@testable import Ghostty

final class FloatMobileDashboardTests: XCTestCase {
    // Scripts live in the test app's cache, never /tmp or the owner's dashboard directory.
    private func fixture(timeout: TimeInterval = 25) throws -> (FloatMobileEnvironment, URL) {
        let root = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
            .appendingPathComponent("FloatDashboardTests/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        var env = MobileHarness.make().server.env
        env.dashboardDirectory = root
        env.dashboardTimeout = timeout
        return (env, root)
    }

    @discardableResult
    private func script(_ directory: URL, _ name: String, _ body: String, executable: Bool = true) throws -> URL {
        let file = directory.appendingPathComponent(name)
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o700 : 0o600], ofItemAtPath: file.path)
        return file
    }

    private func output(_ key: String = "example") -> String {
        """
        {"key":"\(key)","title":"Example","rows":[{"label":"items","today":12,"yesterday":null,"d7":70,"total":900}],"now":3,"note":null}
        """
    }

    func testUnsafeFolderAndWritableEntriesAreNotDiscovered() throws {
        let (env, directory) = try fixture()
        let unsafe = try script(directory, "unsafe", "exit 1")
        try FileManager.default.setAttributes([.posixPermissions: 0o722], ofItemAtPath: unsafe.path)
        let safe = try script(directory, "safe", "exit 1")
        XCTAssertEqual(Set(FloatMobileDashboard().collectors(in: directory).keys), ["safe"])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        let dashboard = FloatMobileDashboard()
        XCTAssertTrue(dashboard.collectors(in: directory).isEmpty)
        let response = dashboard.answer(key: nil, environment: env)
        XCTAssertEqual(response.body["collectorsDisabled"] as? String, "folder_not_private")
        let cards = try XCTUnwrap(response.body["cards"] as? [[String: Any]])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        XCTAssertNil(dashboard.answer(key: nil, environment: env).body["collectorsDisabled"])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        XCTAssertEqual(cards.compactMap { $0["key"] as? String }, FloatMobileDashboard.builtIns)
        XCTAssertEqual(dashboard.answer(key: "safe", environment: env).status, 404)
        XCTAssertTrue(FileManager.default.fileExists(atPath: safe.path))
    }

    func testSafeExternalSymlinkRunsAndUnsafeTargetIsIgnored() throws {
        let (env, directory) = try fixture()
        let (_, targets) = try fixture()
        let target = try script(targets, "source", "echo '\(output("linked"))'")
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("linked"), withDestinationURL: target)
        XCTAssertEqual(FloatMobileDashboard().answer(key: "linked", environment: env).body["title"] as? String, "Example")
        try FileManager.default.setAttributes([.posixPermissions: 0o720], ofItemAtPath: target.path)
        XCTAssertTrue(FloatMobileDashboard().collectors(in: directory).isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targets.path)
        XCTAssertTrue(FloatMobileDashboard().collectors(in: directory).isEmpty)
    }

    func testPermissionsAreRecheckedImmediatelyBeforeSpawn() throws {
        var (env, directory) = try fixture()
        let target = try script(directory, "example", "echo ran > unexpected-run\necho '\(output())'")
        // Discovery precedes the first clock read in card(); change permissions in that gap.
        env.now = {
            try? FileManager.default.setAttributes([.posixPermissions: 0o722], ofItemAtPath: target.path)
            return Date()
        }
        XCTAssertEqual(FloatMobileDashboard().answer(key: "example", environment: env).body["error"] as? String, "collector_failed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("unexpected-run").path))
    }

    func testBuiltInLabelsAndResetNotesAreRedacted() throws {
        var (env, _) = try fixture()
        env.scrub = { $0.replacingOccurrences(of: "private-label", with: "[REDACTED]") }
        env.dashboardAccounts = { [["name": "owner@example.invalid", "resetsAt": "2026-01-31T12:00:00Z"], ["name": "private-label"]] }
        env.dashboardHosts = { [["name": "user@host"], ["name": "private-label"]] }
        let dashboard = FloatMobileDashboard()
        for (key, generic) in [("accounts", "Account 1"), ("hosts", "Host 1")] {
            let card = dashboard.answer(key: key, environment: env).body
            let rows = try XCTUnwrap(card["rows"] as? [[String: Any]])
            XCTAssertEqual(rows.first?["label"] as? String, generic)
            XCTAssertEqual(rows[1]["label"] as? String, FloatMobileText.redact("private-label", scrub: env.scrub).text)
            let text = String(describing: card)
            XCTAssertFalse(text.contains("@"))
            XCTAssertFalse(text.contains("private-label"))
        }
    }

    func testListingAndSingleCardCacheUntilTenMinutes() throws {
        let (base, directory) = try fixture()
        var env = base
        let clock = MobileClock()
        env.now = { clock.now }
        try script(directory, "example.sh", "echo '\(output())'")
        let dashboard = FloatMobileDashboard()
        let list = dashboard.answer(key: nil, environment: env)
        XCTAssertEqual(list.status, 200)
        let summaries = try XCTUnwrap(list.body["cards"] as? [[String: Any]])
        XCTAssertEqual(summaries.compactMap { $0["key"] as? String }, ["accounts", "todos", "hosts", "example"])
        XCTAssertNil(summaries.last?["rows"])
        try script(directory, "example.sh", "exit 1")
        let first = dashboard.answer(key: "example", environment: env).body
        XCTAssertEqual(first["title"] as? String, "Example")
        clock.advance(599)
        XCTAssertEqual(dashboard.answer(key: "example", environment: env).body["title"] as? String, "Example")
        clock.advance(1)
        XCTAssertEqual(dashboard.answer(key: "example", environment: env).body["error"] as? String, "collector_failed")
    }

    func testDiscoveryIgnoresBadNamesNonExecutableDirectoriesAndBrokenLinks() throws {
        let (env, directory) = try fixture()
        let target = try script(directory, "valid.sh", "echo '\(output("linked"))'")
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("linked.sh"), withDestinationURL: target)
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("broken").path,
                                                 withDestinationPath: directory.appendingPathComponent("missing").path)
        try script(directory, "BadName", "exit 1")
        try script(directory, String(repeating: "a", count: 33), "exit 1")
        let disabled = try script(directory, "disabled", "exit 1", executable: false)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("disabled-link"), withDestinationURL: disabled)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("folder"), withIntermediateDirectories: false)
        let dashboard = FloatMobileDashboard()
        XCTAssertEqual(Set(dashboard.collectors(in: directory).keys), ["valid", "linked"])
        XCTAssertEqual(dashboard.answer(key: "linked", environment: env).body["key"] as? String, "linked")
        for key in ["../valid", "UPPER", "", "a.b", String(repeating: "a", count: 33)] {
            XCTAssertEqual(dashboard.answer(key: key, environment: env).status, 400)
        }
        XCTAssertEqual(dashboard.answer(key: "missing", environment: env).status, 404)
        XCTAssertTrue(FloatMobileDashboard.validKey("a_0-z"))
        XCTAssertTrue(FloatMobileDashboard.validKey(String(repeating: "a", count: 32)))
    }

    func testTimeoutKillsCollectorAndDoesNotEchoStderr() throws {
        let (env, directory) = try fixture(timeout: 2)
        try script(directory, "slow", "echo $$ > collector-pid\necho private-error-marker >&2\ntrap '' TERM\nexec /bin/sleep 10")
        let start = Date()
        let answer = FloatMobileDashboard().answer(key: "slow", environment: env)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertEqual(answer.body["error"] as? String, "timeout")
        XCTAssertEqual(Set(answer.body.keys), ["key", "error"])
        XCTAssertFalse(String(describing: answer.body).contains("private-error-marker"))
        let pidText = try String(contentsOf: directory.appendingPathComponent("collector-pid"), encoding: .utf8)
        let pid = try XCTUnwrap(Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testInvalidJSONOversizeNonzeroAndStderrNeverLeaveCollector() throws {
        let (env, directory) = try fixture()
        try script(directory, "invalid", "echo private-output-marker\necho private-error-marker >&2")
        try script(directory, "huge", "exec /usr/bin/head -c 262145 /dev/zero")
        try script(directory, "failed", "echo private-output-marker\necho private-error-marker >&2\nexit 7")
        try script(directory, "example", "echo private-error-marker >&2\necho '\(output())'")
        let dashboard = FloatMobileDashboard()
        for (key, error) in [("invalid", "invalid_output"), ("huge", "invalid_output"), ("failed", "collector_failed")] {
            let body = dashboard.answer(key: key, environment: env).body
            XCTAssertEqual(body["error"] as? String, error)
            XCTAssertEqual(Set(body.keys), ["key", "error"])
            XCTAssertFalse(String(describing: body).contains("private-"))
        }
        XCTAssertEqual(dashboard.answer(key: "example", environment: env).body["title"] as? String, "Example")
    }

    func testStrictContractRejectsBooleanStringsBadKeyUnknownFieldsAndLongText() throws {
        let valid = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output().utf8)) as? [String: Any])
        XCTAssertNotNil(FloatMobileDashboard.validate(valid, key: "example", now: Date()))
        for (field, value) in [("now", true as Any), ("now", "12" as Any), ("note", 12 as Any),
                               ("title", String(repeating: "x", count: 81) as Any), ("key", "other" as Any), ("extra", 1 as Any)] {
            var bad = valid
            bad[field] = value
            XCTAssertNil(FloatMobileDashboard.validate(bad, key: "example", now: Date()), field)
        }
        for value in [true as Any, "3" as Any, [1] as Any, Double.infinity as Any] {
            var bad = valid
            bad["rows"] = [["label": "items", "today": value, "yesterday": NSNull(), "d7": 0, "total": 0]]
            XCTAssertNil(FloatMobileDashboard.validate(bad, key: "example", now: Date()))
        }
    }

    func testBuiltInShapesUseOnlyDisplayData() throws {
        var (env, _) = try fixture()
        env.dashboardAccounts = { [["name": "Account 1", "remaining5h": 42, "remaining7d": 80,
                                   "resetsAt": "2026-01-31T12:00:00Z", "email": "private-marker", "token": "private-marker"]] }
        env.dashboardTodos = { [["status": "blocked", "updatedAt": "2020-01-01T00:00:00Z"], ["status": "todo"], ["status": "done"]] }
        env.dashboardHosts = { [["name": "Example host", "alive": true], ["name": "Unknown host", "alive": NSNull()]] }
        env.dashboardPeerCount = { 2 }
        let dashboard = FloatMobileDashboard()
        for key in FloatMobileDashboard.builtIns {
            let body = dashboard.answer(key: key, environment: env).body
            XCTAssertNotNil(FloatMobileDashboard.validate(body, key: key, now: env.now()))
            XCTAssertFalse(String(describing: body).contains("private-marker"))
        }
        let rows = try XCTUnwrap(dashboard.answer(key: "todos", environment: env).body["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["today"] as? Int }, [2, 1, 1])
        let accounts = dashboard.answer(key: "accounts", environment: env).body
        XCTAssertTrue((accounts["note"] as? String ?? "").contains("2026-01-31T12:00:00Z"))
    }

    func testCollectorGetsNoArgumentsAndEmptyStdin() throws {
        let (env, directory) = try fixture()
        try script(directory, "example", "[ \"$#\" -eq 0 ] || exit 9\nif read line; then exit 8; fi\necho '\(output())'")
        XCTAssertEqual(FloatMobileDashboard().answer(key: "example", environment: env).body["title"] as? String, "Example")
    }

    func testListingCachesFailuresWithoutOutputAndReservesBuiltInKeys() throws {
        let (env, directory) = try fixture()
        try script(directory, "failed", "echo private-output-marker\necho private-error-marker >&2\nexit 1")
        try script(directory, "todos.sh", "echo should-not-run > unexpected-run")
        let dashboard = FloatMobileDashboard()
        let list = dashboard.answer(key: nil, environment: env).body
        let cards = try XCTUnwrap(list["cards"] as? [[String: Any]])
        XCTAssertEqual(cards.last?["error"] as? String, "collector_failed")
        XCTAssertFalse(String(describing: list).contains("private-"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("unexpected-run").path))
        try script(directory, "failed", "echo '\(output("failed"))'")
        XCTAssertEqual(dashboard.answer(key: "failed", environment: env).body["error"] as? String, "collector_failed")
    }

    func testSameKeyConcurrentReadsExecuteOnce() throws {
        let (env, directory) = try fixture()
        try script(directory, "example", "echo run >> runs\n/bin/sleep 0.1\necho '\(output())'")
        let dashboard = FloatMobileDashboard()
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            _ = dashboard.answer(key: "example", environment: env)
        }
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("runs"), encoding: .utf8), "run\n")
    }

    func testBadSignatureAndExpiredSessionDoNotRunCollector() throws {
        let (_, directory) = try fixture()
        try script(directory, "example", "echo ran > unexpected-run\necho '\(output())'")
        let h = MobileHarness.make(configure: { $0.dashboardDirectory = directory })
        let phone = FakePhone()
        XCTAssertTrue(mobilePair(h, phone))
        XCTAssertTrue(mobileOpenSession(h, phone))
        var forged = phone.request("GET", "/v1/dashboard/example", now: h.clock.now)
        forged.headers["x-ft-sig"] = "AA=="
        XCTAssertEqual(mobileErrorCode(h.server.handle(forged, remoteIP: phone.ip).response), "bad_signature")
        h.clock.advance(FloatMobileProtocol.sessionIdle + 1)
        let expired = phone.request("GET", "/v1/dashboard/example", now: h.clock.now)
        XCTAssertEqual(mobileErrorCode(h.server.handle(expired, remoteIP: phone.ip).response), "session_expired")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("unexpected-run").path))
    }

    func testDashboardReadRoutesRequireSignedSessionAndSealAnswers() throws {
        let h = MobileHarness.make()
        let phone = FakePhone()
        XCTAssertTrue(mobilePair(h, phone))
        XCTAssertTrue(mobileOpenSession(h, phone))
        for path in ["/v1/dashboard", "/v1/dashboard/todos"] {
            let route = FloatMobileServer.route(method: "GET", path: path)
            XCTAssertTrue(route?.grade == .read)
            XCTAssertEqual(route?.implemented, true)
            let response = h.server.handle(phone.request("GET", path, now: h.clock.now), remoteIP: phone.ip).response
            XCTAssertEqual(response.status, 200)
            XCTAssertNotNil(phone.open(response, seq: phone.seq))
            let bare = FloatMobileRequest(method: "GET", target: path, headers: [:], body: Data())
            XCTAssertNotEqual(h.server.handle(bare, remoteIP: phone.ip).response.status, 200)
        }
    }
    func testFolderPrivacyWarningOccursOnlyOnStateTransitions() throws {
        let (_, directory) = try fixture()
        let dashboard = FloatMobileDashboard()
        var reasons: [String] = []
        dashboard.reportDisabled = { reasons.append($0) }
        _ = dashboard.collectors(in: directory)
        XCTAssertTrue(reasons.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        _ = dashboard.collectors(in: directory)
        _ = dashboard.collectors(in: directory)
        XCTAssertEqual(reasons, ["folder_not_private"])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        _ = dashboard.collectors(in: directory)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        _ = dashboard.collectors(in: directory)
        XCTAssertEqual(reasons, ["folder_not_private", "folder_not_private"])
    }

}
