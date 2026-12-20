import Foundation
import Testing
@testable import Ghostty

// The phone reads inter-session messages (GET /v1/hub) and joins a thread (POST /v1/hub/reply).
// Every file lives in a temp folder; the hub log is an injected temp FloatHubLog, never the user's messages.jsonl.

final class MobileHubFixture {
    let h: MobileHarness
    let phone: FakePhone
    let hub: FloatHubLog
    let runner: FakeRemoteRunner
    let dir: URL

    init(h: MobileHarness, phone: FakePhone, hub: FloatHubLog, runner: FakeRemoteRunner, dir: URL) {
        self.h = h
        self.phone = phone
        self.hub = hub
        self.runner = runner
        self.dir = dir
    }

    var file: URL { hub.file }

    func hubLines() -> [[String: Any]] {
        hub.flush()
        guard let data = try? Data(contentsOf: file) else { return [] }
        return data.split(separator: 0x0A).compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }

    func get(_ target: String) -> (status: Int, body: [String: Any]?) {
        FloatMobileChatTests.get(h, phone, target)
    }

    func reply(_ json: [String: Any], key: String = "b") -> (status: Int, body: [String: Any]?) {
        FloatMobileChatTests.post(h, phone, "/v1/hub/reply", json, key: key)
    }
}

struct FloatMobileHubTests {
    static let base = Date(timeIntervalSince1970: 1_800_000_000)

    static let hostsJSON = """
    [{"name": "studio", "ssh": "studio-box", "os": "macos", "roles": ["builder"]},
     {"name": "mini", "ssh": "mini-box", "os": "macos", "roles": ["browser-bot"]}]
    """

    static let panes: [[String: Any]] = [
        ["paneID": "P1", "title": "ctl", "isController": true, "role": "control-room", "sessionName": "control-room", "state": "idle",
         "crashed": false, "busy": false, "subagents": 0, "claude_running": true],
        ["paneID": "P2", "title": "work", "isController": false, "role": "worker", "sessionName": "worker", "state": "idle",
         "crashed": false, "busy": false, "subagents": 0, "claude_running": true],
    ]

    static func line(_ ago: TimeInterval, _ from: String, _ to: String, _ text: String, via: String = "pane",
                     extra: [String: Any] = [:]) -> String {
        var object: [String: Any] = ["ts": FloatEventRecord.iso(base.addingTimeInterval(-ago), fractional: true),
                                     "from": from, "to": to, "text": text, "via": via]
        for (key, value) in extra { object[key] = value }
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    static func fixture(lines: [String] = [], previous: [String] = [], hosts: String = hostsJSON) -> MobileHubFixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("float-hub-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("messages.jsonl")
        // Mode 0600 like FloatHubLog's own files: the reader refuses anything else.
        if !lines.isEmpty {
            try! Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
            chmod(file.path, 0o600)
        }
        if !previous.isEmpty {
            try! Data((previous.joined(separator: "\n") + "\n").utf8).write(to: file.appendingPathExtension("1"))
            chmod(file.appendingPathExtension("1").path, 0o600)
        }
        let hub = FloatHubLog(file: file, now: { base })
        let runner = FakeRemoteRunner()
        let config = FloatRemoteHosts.parse(Data(hosts.utf8))
        let h = MobileHarness.make(panes: panes) { env in
            env.hub = hub
            env.remoteHosts = { config }
            env.remoteRunner = runner
        }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        return MobileHubFixture(h: h, phone: phone, hub: hub, runner: runner, dir: dir)
    }

    /// Names seen in the last 24 h: worker (local), builder and browser-bot (remote), control-room.
    static var recentLines: [String] {
        [line(3600, "control-room", "worker", "build the thing"),
         line(1800, "worker", "builder", "please compile", via: "remote"),
         line(1200, "browser-bot", "control-room", "page loaded", via: "remote"),
         line(600, "ghost", "worker", "hi"),
         line(30 * 3600, "oldname", "worker", "long ago")]
    }

    // MARK: Grades

    @Test func hubIsReadAndReplyIsWrite() throws {
        let read = try #require(FloatMobileServer.route(method: "GET", path: "/v1/hub"))
        #expect(read.name == "hub")
        #expect(read.grade == .read)
        #expect(read.implemented)
        let write = try #require(FloatMobileServer.route(method: "POST", path: "/v1/hub/reply"))
        #expect(write.name == "hub_reply")
        #expect(write.grade == .write)
        #expect(FloatMobileServer.route(method: "POST", path: "/v1/hub") == nil)
        #expect(FloatMobileServer.route(method: "GET", path: "/v1/hub/reply") == nil)
    }

    @Test func aSignKeyOnlyReplyIsRefused() throws {
        let f = Self.fixture(lines: Self.recentLines)
        let answer = f.reply(["to": ["worker"], "text": "hello", "clientID": "client-0001"], key: "n")
        #expect(answer.status == 403)
        #expect((answer.body?["error"] as? [String: Any])?["code"] as? String == "biometric_required")
        #expect(f.h.events.all().contains { $0.0 == "mobile_denied" && $0.1["route"] as? String == "hub_reply" })
        #expect(f.h.commands.calls().isEmpty)
    }

    // MARK: GET /v1/hub

    @Test func readMasksSecretsAgainAndCapsText() throws {
        // Key-shaped values built at run time (no literal key in the source).
        let keyBody = "sk-" + "ant-" + "abcdefghijklmnopqrstuvwxyz"
        let raw = "key " + keyBody + "0123 here"
        let long = String(repeating: "가", count: 5000)
        let f = Self.fixture(lines: [Self.line(20, keyBody + "9999", "worker", raw),
                                     Self.line(10, "a", String(repeating: "n", count: 200), long)])
        let answer = f.get("/v1/hub")
        #expect(answer.status == 200)
        let rows = try #require(answer.body?["messages"] as? [[String: Any]])
        #expect(rows.count == 2)
        let all = String(decoding: try JSONSerialization.data(withJSONObject: answer.body ?? [:]), as: UTF8.self)
        #expect(!all.contains(keyBody))
        #expect((rows[0]["text"] as? String)?.count ?? 0 <= 4000)
        #expect((rows[0]["to"] as? String)?.count ?? 0 <= 80)
    }

    @Test func newestFirstWithOnlyTheFiveKeys() throws {
        let f = Self.fixture(lines: [Self.line(30, "a", "b", "second", extra: ["secret": "x", "path": "/Users/someone"]),
                                     Self.line(10, "b", "a", "third")],
                             previous: [Self.line(60, "a", "b", "first")])
        let answer = f.get("/v1/hub")
        let rows = try #require(answer.body?["messages"] as? [[String: Any]])
        #expect(rows.map { $0["text"] as? String } == ["third", "second", "first"])
        for row in rows { #expect(Set(row.keys) == ["ts", "from", "to", "text", "via"]) }
        #expect(answer.body?["more"] as? Bool == false)
    }

    @Test func limitDefaultsAndCaps() throws {
        let lines = (0..<150).map { Self.line(TimeInterval(1000 - $0), "a", "b", "m\($0)") }
        let f = Self.fixture(lines: lines)
        let first = f.get("/v1/hub")
        #expect((first.body?["messages"] as? [[String: Any]])?.count == 50)
        #expect(first.body?["more"] as? Bool == true)
        let hundred = f.get("/v1/hub?limit=100")
        #expect((hundred.body?["messages"] as? [[String: Any]])?.count == 100)
        #expect(f.get("/v1/hub?limit=101").status == 400)
        #expect(f.get("/v1/hub?limit=0").status == 400)
        #expect(f.get("/v1/hub?limit=abc").status == 400)
    }

    @Test func beforePagesOlderRows() throws {
        let lines = (1...5).map { Self.line(TimeInterval(100 - $0 * 10), "a", "b", "t\($0)") }
        let f = Self.fixture(lines: lines)
        let first = f.get("/v1/hub?limit=2")
        let rows = try #require(first.body?["messages"] as? [[String: Any]])
        #expect(rows.map { $0["text"] as? String } == ["t5", "t4"])
        #expect(first.body?["more"] as? Bool == true)
        let cursor = try #require(rows.last?["ts"] as? String)
        let encoded = try #require(cursor.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let next = f.get("/v1/hub?limit=2&before=" + encoded)
        #expect((next.body?["messages"] as? [[String: Any]])?.map { $0["text"] as? String } == ["t3", "t2"])
        #expect(f.get("/v1/hub?before=yesterday").status == 400)
    }

    @Test func overTwoHundredKiBCutsTheOldestRows() throws {
        // Words, not one long run: a long token-like run would be masked down to a few characters.
        let big = String(repeating: "가 ", count: 1300)
        let lines = (0..<80).map { Self.line(TimeInterval(1000 - $0), "a", "b", "\($0) " + big) }
        let f = Self.fixture(lines: lines)
        let answer = f.get("/v1/hub?limit=80")
        #expect(answer.status == 200)
        let rows = try #require(answer.body?["messages"] as? [[String: Any]])
        #expect(rows.count < 80)
        #expect((rows.first?["text"] as? String)?.hasPrefix("79 ") == true)
        #expect(answer.body?["more"] as? Bool == true)
        let size = try JSONSerialization.data(withJSONObject: answer.body ?? [:]).count
        #expect(size <= 200 * 1024)
    }

    @Test func badLinesAreDropped() throws {
        let f = Self.fixture(lines: ["not json", #"{"ts":"2027-01-15T08:00:00.000Z","from":"a","to":"b","text":"no via"}"#,
                                     #"{"ts":"2027-01-15T08:00:00.000Z","from":"a","to":"b","text":5,"via":"pane"}"#,
                                     #"{"ts":"later","from":"a","to":"b","text":"bad ts","via":"pane"}"#,
                                     Self.line(5, "a", "b", "good")])
        let rows = try #require(f.get("/v1/hub").body?["messages"] as? [[String: Any]])
        #expect(rows.map { $0["text"] as? String } == ["good"])
    }

    /// One strict reader: a symlinked hub file is refused with a code only.
    @Test func aSymlinkedFileIs500WithACode() throws {
        let f = Self.fixture()
        let real = f.dir.appendingPathComponent("elsewhere.jsonl")
        try Data((Self.line(5, "a", "b", "through a link") + "\n").utf8).write(to: real)
        chmod(real.path, 0o600)
        try FileManager.default.createSymbolicLink(at: f.file, withDestinationURL: real)
        let answer = f.get("/v1/hub")
        #expect(answer.status == 500)
        #expect((answer.body?["error"] as? [String: Any])?["code"] as? String == "hub_file_unsafe")
        #expect(answer.body?["messages"] == nil)
        #expect(!String(describing: answer.body ?? [:]).contains("through a link"))
    }

    /// `before` is a timestamp, so rows sharing one across a page edge must all land on one page.
    @Test func sameTimestampRowsAcrossAPageAreNeitherSkippedNorRepeated() throws {
        let f = Self.fixture(lines: [Self.line(30, "a", "b", "oldest"), Self.line(10, "a", "b", "twin one"),
                                     Self.line(10, "a", "b", "twin two")])
        var seen: [String] = []
        var target = "/v1/hub?limit=1"
        for _ in 0..<5 {
            let page = f.get(target)
            #expect(page.status == 200)
            let rows = try #require(page.body?["messages"] as? [[String: Any]])
            seen += rows.compactMap { $0["text"] as? String }
            guard page.body?["more"] as? Bool == true, let last = rows.last?["ts"] as? String,
                  let encoded = last.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { break }
            target = "/v1/hub?limit=1&before=" + encoded
        }
        #expect(seen.sorted() == ["oldest", "twin one", "twin two"])
    }

    /// Old phones: GET /v1/hub keeps its shape and still lists chat lines (only the sessions room drops them).
    @Test func oldPhonesKeepTheHubShapeWithChatRows() throws {
        let f = Self.fixture(lines: [Self.line(20, "owner", "worker", "from the phone", via: "chat"),
                                     Self.line(10, "worker", "control-room", "pane line")])
        let answer = f.get("/v1/hub")
        #expect(answer.status == 200)
        #expect(Set((answer.body ?? [:]).keys) == ["messages", "more"])
        let rows = try #require(answer.body?["messages"] as? [[String: Any]])
        #expect(rows.map { $0["text"] as? String } == ["pane line", "from the phone"])
        for row in rows { #expect(Set(row.keys) == ["ts", "from", "to", "text", "via"]) }
    }

    @Test func readingWritesNoEvent() throws {
        let f = Self.fixture(lines: Self.recentLines)
        let before = f.h.events.all().count
        #expect(f.get("/v1/hub").status == 200)
        #expect(f.h.events.all().count == before)
    }

    // MARK: POST /v1/hub/reply

    @Test func namesMustBeRecentDistinctAndAtMostThree() throws {
        let f = Self.fixture(lines: Self.recentLines)
        let unknown = f.reply(["to": ["nobody"], "text": "hi", "clientID": "client-0001"])
        #expect(unknown.status == 400)
        #expect(f.reply(["to": ["oldname"], "text": "hi", "clientID": "client-0002"]).status == 400)
        #expect(f.reply(["to": ["worker", "builder", "control-room", "ghost"], "text": "hi", "clientID": "client-0003"]).status == 400)
        #expect(f.reply(["to": ["worker", "worker"], "text": "hi", "clientID": "client-0004"]).status == 400)
        #expect(f.reply(["to": [String](), "text": "hi", "clientID": "client-0005"]).status == 400)
        #expect(f.reply(["to": ["worker"], "text": "hi", "clientID": "client-0006", "extra": 1]).status == 400)
        #expect(f.reply(["to": ["worker"], "text": "hi", "clientID": "bad id!"]).status == 400)
        #expect(f.reply(["to": ["worker"], "text": "   ", "clientID": "client-0007"]).status == 400)
        #expect(f.reply(["to": ["worker"], "text": String(repeating: "a", count: 4001), "clientID": "client-0008"]).status == 400)
        #expect(f.h.commands.calls().isEmpty)
        #expect(f.runner.calls.isEmpty)
        #expect(f.h.events.all().filter { $0.0 == "mobile_denied" && $0.1["route"] as? String == "hub_reply" }.count == 9)
    }

    @Test func secretLikeTextIsRefusedAndNothingIsDelivered() throws {
        let f = Self.fixture(lines: Self.recentLines)
        let before = f.hubLines().count
        let answer = f.reply(["to": ["worker", "builder"], "text": "use token=abcd1234efgh5678 now", "clientID": "client-0001"])
        #expect(answer.status == 400)
        #expect((answer.body?["error"] as? [String: Any])?["code"] as? String == "secret_like")
        #expect(f.h.commands.calls().isEmpty)
        #expect(f.runner.calls.isEmpty)
        #expect(f.hubLines().count == before)
        #expect(f.h.events.all().contains { $0.0 == "mobile_denied" && $0.1["reason"] as? String == "secret_like" })
    }

    @Test func localPaneGetsTheHeaderAndText() throws {
        let f = Self.fixture(lines: Self.recentLines)
        let answer = f.reply(["to": ["worker"], "text": "멈추고\n이거 먼저 해", "clientID": "client-0001"])
        #expect(answer.status == 200)
        #expect(answer.body?["delivered"] as? [String] == ["worker"])
        #expect(answer.body?["failed"] as? [String] == [])
        #expect(f.h.commands.calls() == ["send:P2:[오너 → worker] 멈추고 이거 먼저 해"])
    }

    @Test func remoteRoleGoesThroughTheRelayRunner() throws {
        let f = Self.fixture(lines: Self.recentLines)
        let answer = f.reply(["to": ["worker", "builder"], "text": "check this", "clientID": "client-0001"])
        #expect(answer.status == 200)
        #expect(answer.body?["delivered"] as? [String] == ["worker", "builder"])
        #expect(f.h.commands.calls() == ["send:P2:[오너 → worker, builder] check this"])
        let call = try #require(f.runner.calls.first)
        #expect(f.runner.calls.count == 1)
        #expect(call.arguments.contains("studio-box"))
        let stdin = try #require(call.stdin)
        let object = try #require(try JSONSerialization.jsonObject(with: stdin) as? [String: Any])
        #expect(object["to"] as? String == "builder")
        #expect(object["from"] as? String == "owner")
        #expect(object["msg"] as? String == "[오너 → worker, builder]\ncheck this")
        // The relay's own hub line is not written: the reply is one owner line.
        let owner = f.hubLines().filter { $0["from"] as? String == "owner" }
        #expect(owner.count == 1)
        #expect(owner.first?["to"] as? String == "worker, builder")
        #expect(owner.first?["text"] as? String == "check this")
        #expect(owner.first?["via"] as? String == "chat")
    }

    @Test func aFailedRemoteSendFailsThatName() throws {
        let f = Self.fixture(lines: Self.recentLines)
        f.runner.answer = { _ in .init(status: 255, stdout: Data(), stderr: Data()) }
        let answer = f.reply(["to": ["worker", "browser-bot"], "text": "look", "clientID": "client-0001"])
        #expect(answer.status == 200)
        #expect(answer.body?["delivered"] as? [String] == ["worker"])
        #expect(answer.body?["failed"] as? [String] == ["browser-bot"])
        #expect(f.runner.calls.count == 1)
    }

    @Test func allFailedAnswers503() throws {
        let f = Self.fixture(lines: Self.recentLines)
        f.runner.answer = { _ in .init(status: 255, stdout: Data(), stderr: Data()) }
        let answer = f.reply(["to": ["browser-bot", "ghost"], "text": "anyone", "clientID": "client-0001"])
        #expect(answer.status == 503)
        #expect(answer.body?["failed"] as? [String] == ["browser-bot", "ghost"])
        #expect(f.hubLines().filter { $0["from"] as? String == "owner" }.isEmpty)
        #expect(f.h.events.all().contains { $0.0 == "mobile_denied" && $0.1["route"] as? String == "hub_reply" })
        // A busy pane fails too.
        f.h.commands.outcome = .refused("busy")
        #expect(f.reply(["to": ["worker"], "text": "now", "clientID": "client-0002"]).status == 503)
    }

    @Test func aRepeatedClientIDDeliversOnce() throws {
        let f = Self.fixture(lines: Self.recentLines)
        let body: [String: Any] = ["to": ["worker"], "text": "once", "clientID": "client-0001"]
        #expect(f.reply(body).status == 200)
        f.h.clock.advance(6 * 24 * 3600)
        // The old session has expired by then; the retry comes in a new one.
        #expect(mobileOpenSession(f.h, f.phone))
        let again = f.reply(body)
        #expect(again.status == 200)
        #expect(again.body?["duplicate"] as? Bool == true)
        #expect(again.body?["delivered"] as? [String] == ["worker"])
        #expect(f.h.commands.calls().count == 1)
        #expect(f.hubLines().filter { $0["from"] as? String == "owner" }.count == 1)
    }

    @Test func eventLineCarriesNoText() throws {
        let f = Self.fixture(lines: Self.recentLines)
        #expect(f.reply(["to": ["worker"], "text": "private words", "clientID": "client-0001"]).status == 200)
        let event = try #require(f.h.events.all().first { $0.0 == "mobile_hub_reply" })
        #expect(event.1["to"] as? [String] == ["worker"])
        #expect(event.1["count"] as? Int == 1)
        #expect(!String(describing: f.h.events.all()).contains("private words"))
    }

    @Test func theControllerGetsTheReplyThroughItsChatInbox() throws {
        let f = Self.fixture(lines: Self.recentLines)
        f.h.commands.controllerPanes = ["P1"]
        let answer = f.reply(["to": ["control-room"], "text": "들어와", "clientID": "client-0001"])
        #expect(answer.status == 200)
        #expect(f.h.commands.calls().isEmpty)
        #expect(f.h.inboxLines().last?["text"] as? String == "[오너 → control-room] 들어와")
    }
}
