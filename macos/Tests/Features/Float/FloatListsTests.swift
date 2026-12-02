import Foundation
import Testing
@testable import Ghostty

// Auto lists. Fake data only (`demo-hosts`, `acct-a`, `/path/to/x`); every file lives in a temp folder.

enum FakeLists {
    static func root() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lists-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A private (700) lists.d folder under `root`.
    static func collectors(_ root: URL) throws -> URL {
        let dir = root.appendingPathComponent("lists.d", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        return dir
    }

    @discardableResult
    static func script(_ dir: URL, _ name: String, _ body: String, mode: mode_t = 0o700) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
        chmod(url.path, mode)
        return url
    }

    static func store(_ root: URL, scrub: @escaping (String) -> String = { $0 }) -> FloatListStore {
        FloatListStore(directory: root.appendingPathComponent("lists", isDirectory: true), scrub: scrub)
    }

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.lock(); defer { lock.unlock() }; return value }
        func advance(_ seconds: TimeInterval) { lock.lock(); value += seconds; lock.unlock() }
    }

    static func refresher(_ root: URL, clock: Clock = Clock(), timeout: TimeInterval = 5,
                          builtIn: @escaping (String) -> [[String: Any]]? = { _ in nil },
                          scrub: @escaping (String) -> String = { $0 }) throws -> FloatListRefresher {
        FloatListRefresher(store: store(root, scrub: scrub), folder: try collectors(root),
                           limits: .init(timeout: timeout, maxOutput: 1024 * 1024),
                           builtIn: builtIn, now: { clock.now })
    }

    static func rowsJSON(_ rows: [[String: Any]], extra: [String: Any] = [:]) -> String {
        var object: [String: Any] = ["rows": rows]
        object.merge(extra) { $1 }
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: 1. Schema

struct FloatListSchemaTests {
    @Test func namesFollowTheRule() {
        #expect(FloatListRules.isValidName("demo-hosts"))
        #expect(FloatListRules.isValidName("a"))
        #expect(FloatListRules.isValidName(String(repeating: "a", count: 32)))
        #expect(!FloatListRules.isValidName(String(repeating: "a", count: 33)))
        #expect(!FloatListRules.isValidName(""))
        #expect(!FloatListRules.isValidName("Demo"))
        #expect(!FloatListRules.isValidName("demo_hosts"))
        #expect(!FloatListRules.isValidName("../x"))
        #expect(!FloatListRules.isValidName("demo.conf"))
    }

    @Test func collectorOutputNeedsRowsAndAMatchingName() {
        let ok = FloatListRules.parseCollector(Data(FakeLists.rowsJSON([["host": "demo-hosts"]]).utf8), name: "demo-hosts")
        #expect((try? ok.get())?.rows.count == 1)
        // Missing rows.
        if case .success = FloatListRules.parseCollector(Data(#"{"name":"demo-hosts"}"#.utf8), name: "demo-hosts") {
            Issue.record("missing rows accepted")
        }
        // Another list's name.
        if case .success = FloatListRules.parseCollector(Data(#"{"name":"other","rows":[]}"#.utf8), name: "demo-hosts") {
            Issue.record("wrong name accepted")
        }
        // Not JSON, unknown top-level key, rows not an array.
        for bad in ["nope", #"{"rows":[],"extra":1}"#, #"{"rows":{}}"#] {
            if case .success = FloatListRules.parseCollector(Data(bad.utf8), name: "demo-hosts") { Issue.record("accepted \(bad)") }
        }
        // ttlSec from the output, clamped to the minimum.
        let ttl = FloatListRules.parseCollector(Data(#"{"rows":[],"ttlSec":5}"#.utf8), name: "demo-hosts")
        #expect((try? ttl.get())?.ttlSec == 5)
        #expect(FloatListRules.clampTTL(5) == 30)
        #expect(FloatListRules.clampTTL(nil) == 300)
        #expect(FloatListRules.clampTTL(600) == 600)
    }

    @Test func storeRefusesBadNamesAndCapsRows() throws {
        let store = FakeLists.store(FakeLists.root())
        if case .success = store.write(name: "Bad Name", rows: [], source: "builtin", ttlSec: 300, now: Date()) {
            Issue.record("bad name stored")
        }
        // 501 rows: the first 500 stay, truncated.
        let many = (0..<501).map { ["n": $0] as [String: Any] }
        let list = try store.write(name: "demo-hosts", rows: many, source: "builtin", ttlSec: 300, now: Date()).get()
        #expect(list.rows.count == 500)
        #expect(list.truncated)
        #expect(store.read("demo-hosts")?.rows.count == 500)
        #expect(store.read("demo-hosts")?.truncated == true)
        // A row over 2 KiB is dropped, the rest stay.
        let rows: [[String: Any]] = [["path": "/path/to/x"], ["blob": String(repeating: "x ", count: 1100)]]
        let capped = try store.write(name: "demo-hosts", rows: rows, source: "builtin", ttlSec: 300, now: Date()).get()
        #expect(capped.rows.count == 1)
        #expect(capped.truncated)
        // Nested values are not flat: the row is dropped.
        let nested = try store.write(name: "demo-hosts", rows: [["a": ["b": 1]], ["a": "ok"]], source: "builtin", ttlSec: 300, now: Date()).get()
        #expect(nested.rows.count == 1)
    }

    @Test func fileStaysUnder256KiB() throws {
        let store = FakeLists.store(FakeLists.root())
        // 500 rows of ~1.5 KiB each is ~750 KiB: cut until the file fits.
        let words = (0..<150).map { "w\($0)" }.joined(separator: " ")
        let rows = (0..<500).map { ["n": $0, "text": words] as [String: Any] }
        let list = try store.write(name: "demo-hosts", rows: rows, source: "builtin", ttlSec: 300, now: Date()).get()
        #expect(list.truncated)
        #expect(list.rows.count < 500 && !list.rows.isEmpty)
        let size = try FileManager.default.attributesOfItem(atPath: store.file("demo-hosts").path)[.size] as? Int ?? .max
        #expect(size <= FloatListRules.maxFileBytes)
    }

    @Test func storedFilesArePrivateAndCarryTheSchema() throws {
        let root = FakeLists.root()
        let store = FakeLists.store(root)
        _ = try store.write(name: "demo-hosts", rows: [["host": "demo-hosts", "up": true, "n": 2]], source: "collector:demo-hosts",
                            ttlSec: 120, now: Date(timeIntervalSince1970: 1_800_000_000)).get()
        let data = try Data(contentsOf: store.file("demo-hosts"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["name", "generatedAt", "source", "ttlSec", "rows", "truncated"])
        #expect(object["generatedAt"] as? String == "2027-01-15T08:00:00Z")
        var info = stat()
        stat(store.file("demo-hosts").path, &info)
        #expect(info.st_mode & 0o777 == 0o600)
        stat(store.directory.path, &info)
        #expect(info.st_mode & 0o777 == 0o700)
        // A broken file reads as nothing.
        try Data("{".utf8).write(to: store.file("broken"))
        #expect(store.read("broken") == nil)
    }
}

// MARK: 2. Safety

struct FloatListSafetyTests {
    @Test func otherWritableFilesAndAnOpenFolderAreRefused() throws {
        let root = FakeLists.root()
        let refresher = try FakeLists.refresher(root)
        let dir = refresher.folder
        try FakeLists.script(dir, "demo-hosts", "echo '\(FakeLists.rowsJSON([["host": "demo-hosts"]]))'", mode: 0o722)
        if case .refreshed = refresher.refresh("demo-hosts", manual: false) { Issue.record("other-writable collector ran") }
        #expect(refresher.store.read("demo-hosts") == nil)
        chmod(dir.appendingPathComponent("demo-hosts").path, 0o700)
        chmod(dir.path, 0o755)
        if case .refreshed = refresher.refresh("demo-hosts", manual: false) { Issue.record("collector in open folder ran") }
        #expect(refresher.store.read("demo-hosts") == nil)
        chmod(dir.path, 0o700)
        #expect(refresher.refresh("demo-hosts", manual: false) == .refreshed(rows: 1))
    }

    @Test func builtInNamesCannotBeCollectors() throws {
        let root = FakeLists.root()
        let refresher = try FakeLists.refresher(root)
        try FakeLists.script(refresher.folder, "panes", "echo '\(FakeLists.rowsJSON([["fake": 1]]))'")
        #expect(refresher.refresh("panes", manual: false) == .unknown)
    }

    @Test func aFailedRunKeepsThePreviousFile() throws {
        let root = FakeLists.root()
        let refresher = try FakeLists.refresher(root, timeout: 3)
        let dir = refresher.folder
        try FakeLists.script(dir, "demo-hosts", "echo '\(FakeLists.rowsJSON([["host": "demo-hosts"]]))'")
        #expect(refresher.refresh("demo-hosts", manual: false) == .refreshed(rows: 1))
        let before = try Data(contentsOf: refresher.store.file("demo-hosts"))
        for body in ["exit 3", "echo 'not json'", "sleep 10", #"echo '{"rows":[]}' ; exit 1"#] {
            try FakeLists.script(dir, "demo-hosts", body)
            if case .refreshed = refresher.refresh("demo-hosts", manual: false) { Issue.record("bad run stored: \(body)") }
            #expect(try Data(contentsOf: refresher.store.file("demo-hosts")) == before)
        }
    }
}

// MARK: 3. Masking

struct FloatListMaskingTests {
    static let opaque = "Zx9" + String(repeating: "q7Lm", count: 10)   // 43-char opaque run

    @Test func secretFieldsAndValuesNeverReachTheFile() throws {
        let root = FakeLists.root()
        let filled = "filled-value-123"
        let refresher = try FakeLists.refresher(root, scrub: { $0.replacingOccurrences(of: filled, with: "[FILLED]") })
        let rows: [[String: Any]] = [[
            "name": "demo-hosts", "account": "acct-a",
            "apiToken": "tok-plain-1", "Client_Secret": "sec-plain-2", "PASSWORD": "pw-plain-3",
            "sshKey": "key-plain-4", "sessionCookie": "cookie-plain-5",
            "note": "opaque \(Self.opaque) and \(filled)",
        ]]
        try FakeLists.script(refresher.folder, "demo-hosts", "echo '\(FakeLists.rowsJSON(rows))'")
        #expect(refresher.refresh("demo-hosts", manual: false) == .refreshed(rows: 1))
        let text = String(decoding: try Data(contentsOf: refresher.store.file("demo-hosts")), as: UTF8.self)
        for plain in ["tok-plain-1", "sec-plain-2", "pw-plain-3", "key-plain-4", "cookie-plain-5", Self.opaque, filled] {
            #expect(!text.contains(plain), "leaked \(plain)")
        }
        let row = try #require(refresher.store.read("demo-hosts")?.rows.first)
        #expect(Set(row.keys) == ["name", "account", "note"])
        #expect(row["account"] as? String == "acct-a")
    }

    @Test func secretFieldNamesMatchAnySubstringIgnoringCase() {
        for key in ["token", "AccessToken", "secret_id", "Password", "apikey", "KEY", "cookie_jar"] {
            #expect(FloatListRules.isSecretField(key), "\(key)")
        }
        for key in ["name", "host", "path", "status"] { #expect(!FloatListRules.isSecretField(key), "\(key)") }
    }

    @Test func errorsNameOnlyTheListTheCountAndAReason() throws {
        let root = FakeLists.root()
        let refresher = try FakeLists.refresher(root)
        // Invalid output that carries a secret: the failure says nothing of it.
        try FakeLists.script(refresher.folder, "demo-hosts", "echo '{\"rows\":[{\"a\":\"\(Self.opaque)\"}],\"bogus\":1}'")
        let outcome = refresher.refresh("demo-hosts", manual: false)
        guard case .failed(let code) = outcome else { Issue.record("expected failure, got \(outcome)"); return }
        #expect(!code.contains(Self.opaque))
        let text = FloatListTools.describe(outcome, name: "demo-hosts")
        #expect(text.contains("demo-hosts"))
        #expect(!text.contains(Self.opaque))
    }
}

// MARK: 4. Refresh

struct FloatListRefreshTests {
    @Test func regeneratesAfterTheTTLAndMarksStaleAfterTwice() throws {
        let root = FakeLists.root()
        let clock = FakeLists.Clock()
        var calls = 0
        let refresher = try FakeLists.refresher(root, clock: clock, builtIn: { name in
            guard name == "panes" else { return nil }
            calls += 1
            return [["paneID": "P-\(calls)"]]
        })
        #expect(refresher.dueNames().contains("panes"))
        _ = refresher.tick()
        #expect(calls == 1)
        #expect(!refresher.dueNames().contains("panes"))
        clock.advance(299)
        #expect(!refresher.dueNames().contains("panes"))
        clock.advance(2)
        #expect(refresher.dueNames().contains("panes"))
        // Not refreshed: stale only after 2 x ttl.
        #expect(refresher.store.read("panes")?.isStale(now: clock.now) == false)
        clock.advance(300)
        #expect(refresher.store.read("panes")?.isStale(now: clock.now) == true)
        _ = refresher.tick()
        #expect(calls == 2)
        #expect(refresher.store.read("panes")?.isStale(now: clock.now) == false)
        #expect(refresher.store.read("panes")?.rows.first?["paneID"] as? String == "P-2")
    }

    @Test func collectorTTLComesFromTheConfFile() throws {
        let root = FakeLists.root()
        let clock = FakeLists.Clock()
        let refresher = try FakeLists.refresher(root, clock: clock)
        try FakeLists.script(refresher.folder, "demo-hosts", "echo '\(FakeLists.rowsJSON([["host": "demo-hosts"]]))'")
        try Data("ttlSec=60\n".utf8).write(to: refresher.folder.appendingPathComponent("demo-hosts.conf"))
        #expect(refresher.names().contains("demo-hosts"))
        #expect(!refresher.names().contains("demo-hosts.conf"))
        #expect(refresher.ttl(for: "demo-hosts") == 60)
        _ = refresher.tick()
        #expect(refresher.store.read("demo-hosts")?.ttlSec == 60)
        clock.advance(61)
        #expect(refresher.dueNames().contains("demo-hosts"))
    }

    @Test func manualRefreshIsLimitedToOncePer30Seconds() throws {
        let root = FakeLists.root()
        let clock = FakeLists.Clock()
        let refresher = try FakeLists.refresher(root, clock: clock, builtIn: { $0 == "todos" ? [] : nil })
        #expect(refresher.refresh("todos", manual: true) == .refreshed(rows: 0))
        clock.advance(10)
        #expect(refresher.refresh("todos", manual: true) == .rateLimited(retryAfter: 20))
        clock.advance(21)
        #expect(refresher.refresh("todos", manual: true) == .refreshed(rows: 0))
        #expect(refresher.refresh("no-such-list", manual: true) == .unknown)
    }

    @Test func oneRunPerListAtATime() throws {
        let root = FakeLists.root()
        let refresher = try FakeLists.refresher(root)
        let counter = root.appendingPathComponent("runs")
        try FakeLists.script(refresher.folder, "demo-hosts",
                             "echo run >> '\(counter.path)'\nsleep 1\necho '\(FakeLists.rowsJSON([["host": "demo-hosts"]]))'")
        let group = DispatchGroup()
        let lock = NSLock()
        var outcomes: [FloatListRefresher.Outcome] = []
        for _ in 0..<2 {
            group.enter()
            DispatchQueue.global().async {
                let outcome = refresher.refresh("demo-hosts", manual: false)
                lock.lock(); outcomes.append(outcome); lock.unlock()
                group.leave()
            }
            usleep(100_000)
        }
        group.wait()
        #expect(outcomes.contains(.refreshed(rows: 1)))
        #expect(outcomes.contains(.alreadyRunning))
        let runs = String(decoding: try Data(contentsOf: counter), as: UTF8.self).split(separator: "\n").count
        #expect(runs == 1)
    }
}

// MARK: 5. Atomic writes

struct FloatListAtomicTests {
    @Test func readersSeeOnlyWholeVersions() throws {
        let store = FakeLists.store(FakeLists.root())
        let small = [["v": "a"]]
        let big = (0..<300).map { ["v": "b", "n": $0] as [String: Any] }
        _ = store.write(name: "demo-hosts", rows: small, source: "builtin", ttlSec: 300, now: Date())
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            for i in 0..<150 {
                _ = store.write(name: "demo-hosts", rows: i % 2 == 0 ? big : small, source: "builtin", ttlSec: 300, now: Date())
            }
            done.signal()
        }
        var reads = 0
        var bad = 0
        while done.wait(timeout: .now()) == .timedOut {
            // Read the raw file the way a session would, not through the store's lock.
            if let data = try? Data(contentsOf: store.file("demo-hosts")) {
                reads += 1
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rows = object["rows"] as? [[String: Any]], rows.count == 1 || rows.count == 300 else {
                    bad += 1
                    continue
                }
            } else {
                bad += 1
            }
        }
        #expect(reads > 0)
        #expect(bad == 0)
    }
}

// MARK: 6. MCP tools

struct FloatListToolsTests {
    private func setup(rows: Int = 3) throws -> (FloatListRefresher, FakeLists.Clock) {
        let root = FakeLists.root()
        let clock = FakeLists.Clock()
        let refresher = try FakeLists.refresher(root, clock: clock, builtIn: { name in
            name == "panes" ? (0..<rows).map { ["paneID": "P-\($0)", "role": "worker-a"] } : nil
        })
        _ = refresher.refresh("panes", manual: false)
        return (refresher, clock)
    }

    private func call(_ tool: String, _ args: [String: Any] = [:], _ refresher: FloatListRefresher,
                      controller: Bool = false) -> Result<String, FloatBrowserControl.ControlError> {
        FloatListTools.execute(tool: tool, args: args, isController: controller, caller: "worker-a", refresher: refresher)
    }

    private func object(_ result: Result<String, FloatBrowserControl.ControlError>) throws -> [String: Any] {
        let text = try result.mapError { _ in CocoaError(.fileReadUnknown) }.get()
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func listsAllNeverReturnsRows() throws {
        let (refresher, _) = try setup()
        let result = call("lists_all", [:], refresher)
        let text = try result.mapError { _ in CocoaError(.fileReadUnknown) }.get()
        #expect(!text.contains("P-0"))
        let lists = try #require(try object(result)["lists"] as? [[String: Any]])
        let panes = try #require(lists.first { $0["name"] as? String == "panes" })
        #expect(panes["rows"] as? Int == 3)
        #expect(panes["stale"] as? Bool == false)
        #expect(panes["generatedAt"] is String)
    }

    @Test func listGetHasADefaultAndACap() throws {
        let (refresher, clock) = try setup(rows: 500)
        var got = try object(call("list_get", ["name": "panes"], refresher))
        #expect((got["rows"] as? [Any])?.count == 100)
        #expect(got["total"] as? Int == 500)
        got = try object(call("list_get", ["name": "panes", "limit": 10_000], refresher))
        #expect((got["rows"] as? [Any])?.count == 500)
        got = try object(call("list_get", ["name": "panes", "limit": 2], refresher))
        #expect((got["rows"] as? [Any])?.count == 2)
        clock.advance(601)
        got = try object(call("list_get", ["name": "panes"], refresher))
        #expect(got["stale"] as? Bool == true)
        if case .success = call("list_get", ["name": "nope"], refresher) { Issue.record("unknown list read") }
        if case .success = call("list_get", ["name": "../x"], refresher) { Issue.record("bad name read") }
    }

    @Test func listRefreshAnswersWithTheOutcome() throws {
        let (refresher, clock) = try setup()
        clock.advance(31)
        #expect((try? call("list_refresh", ["name": "panes"], refresher).get())?.contains("panes") == true)
        guard case .failure(let limited) = call("list_refresh", ["name": "panes"], refresher) else {
            Issue.record("second refresh not limited"); return
        }
        #expect(limited.message.contains("30"))
    }

    @Test func defineOnlyQueuesUntilTheControllerApproves() throws {
        let (refresher, _) = try setup()
        let dir = refresher.folder
        let body = "echo '\(FakeLists.rowsJSON([["path": "/path/to/x"]]))'"
        #expect((try? call("list_define", ["name": "demo-hosts", "command": body, "ttlSec": 120], refresher).get()) != nil)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("pending/demo-hosts.json").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("demo-hosts").path))
        #expect(!refresher.names().contains("demo-hosts"))
        // Built-in names, bad names and secrets in the command are refused.
        if case .success = call("list_define", ["name": "panes", "command": body], refresher) { Issue.record("built-in name queued") }
        if case .success = call("list_define", ["name": "Bad", "command": body], refresher) { Issue.record("bad name queued") }
        if case .success = call("list_define", ["name": "leaky", "command": "echo \(FloatListMaskingTests.opaque)"], refresher) {
            Issue.record("secret queued")
        }
        // A session cannot approve.
        if case .success = call("list_approve", ["name": "demo-hosts"], refresher) { Issue.record("non-controller approved") }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("demo-hosts").path))
        // The controller sees the queue and approves.
        let pending = try object(call("list_approve", [:], refresher, controller: true))
        #expect((pending["pending"] as? [[String: Any]])?.first?["name"] as? String == "demo-hosts")
        #expect((try? call("list_approve", ["name": "demo-hosts"], refresher, controller: true).get()) != nil)
        var info = stat()
        #expect(lstat(dir.appendingPathComponent("demo-hosts").path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("pending/demo-hosts.json").path))
        #expect(refresher.ttl(for: "demo-hosts") == 120)
        #expect(refresher.refresh("demo-hosts", manual: false) == .refreshed(rows: 1))
        // Reject removes a request without installing.
        _ = try call("list_define", ["name": "other-list", "command": body], refresher).get()
        _ = try call("list_approve", ["name": "other-list", "reject": true], refresher, controller: true).get()
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("other-list").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("pending/other-list.json").path))
    }

    @Test(.needsSourceTree) func serverDeclaresTheTools() throws {
        let source = try String(contentsOf: try FloatTestSource.url("float/mcp/main.swift"), encoding: .utf8)
        for name in FloatListTools.names { #expect(source.contains("\"name\": \"\(name)\"")) }
        #expect(FloatListTools.names.allSatisfy { !FloatControllerTools.handles($0) })
    }

    @Test(.needsSourceTree) func exampleCollectorPrintsAValidList() throws {
        let example = try FloatTestSource.url("examples/lists.d/demo-hosts")
        let root = FakeLists.root()
        let dir = try FakeLists.collectors(root)
        let copy = dir.appendingPathComponent("demo-hosts")
        try FileManager.default.copyItem(at: example, to: copy)
        chmod(copy.path, 0o700)
        let output = try #require(FloatCollectorRunner.run(copy, in: dir, timeout: 5, maxOutput: 64 * 1024))
        let parsed = try FloatListRules.parseCollector(output, name: "demo-hosts").get()
        #expect(!parsed.rows.isEmpty)
    }
}

// MARK: Built-in lists

struct FloatListBuiltInTests {
    @Test func builtInRowsKeepOnlyKnownFields() {
        let panes = FloatListBuiltIns.panes([["paneID": "P-1", "role": "worker-a", "state": "idle", "email": "x@example.com",
                                              "quota": ["remaining5h": 50], "subagents": 2, "cwd": "/path/to/x"]])
        #expect(panes.first?["paneID"] as? String == "P-1")
        #expect(panes.first?["email"] == nil)
        #expect(panes.first?["quota"] == nil)
        let accounts = FloatListBuiltIns.accounts([["profileID": "acct-a", "name": "acct-a", "remaining5h": 40,
                                                    "accessToken": "tok-plain-1", "resetsAt": "2027-01-15T08:00:00Z"]])
        #expect(accounts.first?["accessToken"] == nil)
        #expect(accounts.first?["remaining5h"] as? Int == 40)
    }

    @Test func sessionStartNamesTheLists() {
        #expect(FloatMemoryBridge.hookScript.contains(".config/floaterm/lists"))
        #expect(FloatMemoryBridge.hookScript.contains("list_get"))
    }
}
