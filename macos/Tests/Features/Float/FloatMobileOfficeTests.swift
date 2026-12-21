import Darwin
import Foundation
import Testing
@testable import Ghostty

// The phone's 3D office page: GET /v1/office (office.json bytes as-is) and POST /v1/office/act
// (order → pane send, todo → to-do add, decide → decision answer). Every file lives in a temp folder;
// nothing reads the user's real office folder.

enum OfficeFixture {
    static let generatedAt = "2026-12-17T10:00:00Z"
    static let agentID = "mac-0a1b2c3d"
    static let otherAgentID = "mac-99887766"

    /// Odd spacing and key order on purpose: a re-serialized body would not match byte for byte.
    static func officeJSON(generatedAt: String = generatedAt) -> Data {
        Data(("{ \"schemaVersion\":1,  \"generatedAt\" : \"\(generatedAt)\",\n"
            + "  \"offices\":[{\"id\":\"main\",\"agents\":[{\"id\":\"\(agentID)\",\"session\":\"build\"}]}],\n"
            + "  \"quests\":[{\"id\":\"q7Hk2mXa\",\"options\":[\"a\",\"b\"]}] }\n").utf8)
    }

    static func agentMapJSON(generatedAt: String = generatedAt, agents: [String: String] = [agentID: "P1"]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["generatedAt": generatedAt, "agents": agents])
    }

    static func temp() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("float-office-\(UUID().uuidString)", isDirectory: true)
    }

    static func write(_ url: URL, _ data: Data, mode: Int = 0o600) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    /// office.json and agent-map.json, both 0600, in `directory`.
    static func install(_ directory: URL, office: Data = officeJSON(), map: Data = agentMapJSON()) throws {
        try write(FloatMobileOffice.officeFile(in: directory), office)
        try write(FloatMobileOffice.agentMapFile(in: directory), map)
    }

    static func body(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    /// The harness clock's start (MobileClock: 1_800_000_000 = 2027-01-15T08:00:00Z).
    static let clockStart = Date(timeIntervalSince1970: 1_800_000_000)

    /// ISO 8601 string for `date` (what the collector writes into office.json's `generatedAt`).
    static func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

    /// The `generatedAt` an act carries: the office the phone's sheet was built from, fresh at the harness clock.
    static let actGeneratedAt = iso(clockStart)

    /// Any act body: `{kind, payload, generatedAt}`.
    static func act(_ kind: Any, _ payload: Any, generatedAt: Any? = actGeneratedAt) -> [String: Any] {
        var object: [String: Any] = ["kind": kind, "payload": payload]
        if let generatedAt { object["generatedAt"] = generatedAt }
        return object
    }

    static func order(_ text: String, agent: String = agentID, session: String = "build",
                      generatedAt: Any? = actGeneratedAt) -> [String: Any] {
        act("order", ["agentId": agent, "session": session, "text": text], generatedAt: generatedAt)
    }

    static func todo(_ title: String, agent: String = agentID, session: String = "build",
                     generatedAt: Any? = actGeneratedAt) -> [String: Any] {
        act("todo", ["agentId": agent, "session": session, "title": title], generatedAt: generatedAt)
    }

    /// decide with the label the phone's sheet showed (nil = no label key at all).
    static func decide(_ id: Any, _ choice: Any, label: Any?, generatedAt: Any? = actGeneratedAt) -> [String: Any] {
        var payload: [String: Any] = ["id": id, "choice": choice]
        if let label { payload["label"] = label }
        return act("decide", payload, generatedAt: generatedAt)
    }

    // MARK: decision command log

    static let decisionCLI = "/opt/example/bin/office-decide"

    static func addLine(_ id: String, options: [Any] = ["예", "아니"]) -> [String: Any] {
        ["op": "add", "id": id, "ts": "2026-12-17T00:00:00Z", "session": "release", "title": "Ship the release today?",
         "context": "CONTEXT-MARKER-TEXT", "options": options, "recommend": "예", "urgent": false]
    }

    static func resolveLine(_ id: String, answer: String = "예") -> [String: Any] {
        ["op": "resolve", "id": id, "ts": "2026-12-17T01:00:00Z", "answer": answer]
    }

    /// The resolve line the real CLI writes for `argv`: id and label are always its last two arguments.
    static func resolveLine(fromArgv argv: [String]) -> [String: Any] {
        resolveLine(argv[argv.count - 2], answer: argv[argv.count - 1])
    }

    static func jsonl(_ lines: [[String: Any]]) -> Data {
        var out = Data()
        for line in lines {
            out += try! JSONSerialization.data(withJSONObject: line)
            out += Data([0x0A])
        }
        return out
    }

    static func appendLine(_ url: URL, _ line: [String: Any]) {
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        handle.write(jsonl([line]))
    }
}

/// Fake `decision` CLI: records each argv; `during` runs inside the call (append a resolve line, sleep).
final class FakeDecisionRunner {
    private let lock = NSLock()
    private var items: [[String]] = []
    var status: Int32 = 0
    var during: (([String]) -> Void)?

    func run(_ argv: [String]) -> Int32 {
        lock.lock()
        items.append(argv)
        let hook = during
        let result = status
        lock.unlock()
        hook?(argv)
        return result
    }

    func calls() -> [[String]] { lock.lock(); defer { lock.unlock() }; return items }
}

// MARK: Route table

struct FloatMobileOfficeRouteTests {
    @Test func officeIsALiveReadRoute() throws {
        let route = try #require(FloatMobileServer.route(method: "GET", path: "/v1/office"))
        #expect(route.name == "office")
        #expect(route.grade == .read)
        #expect(route.implemented)
    }

    @Test func officeActIsALiveWriteRoute() throws {
        let route = try #require(FloatMobileServer.route(method: "POST", path: "/v1/office/act"))
        #expect(route.name == "office_act")
        #expect(route.grade == .write)
        #expect(route.implemented)
    }

    @Test func otherMethodsAndPathsAreNotOfficeRoutes() {
        #expect(FloatMobileServer.route(method: "GET", path: "/v1/office/act")?.name != "office_act")
        #expect(FloatMobileServer.route(method: "POST", path: "/v1/office")?.name != "office")
        #expect(FloatMobileServer.route(method: "POST", path: "/v1/office/act/x") == nil)
        // The existing routes keep their names and grades.
        #expect(FloatMobileServer.route(method: "POST", path: "/v1/todos")?.name == "todo_add")
        #expect(FloatMobileServer.route(method: "POST", path: "/v1/panes/P1/send")?.grade == .write)
    }
}

// MARK: File safety

struct FloatMobileOfficeFileTests {
    @Test func officeBytesComeBackUnchanged() throws {
        let dir = OfficeFixture.temp()
        try OfficeFixture.install(dir)
        #expect(FloatMobileOffice.officeBytes(directory: dir) == .success(OfficeFixture.officeJSON()))
        #expect(FloatMobileOffice.readJSONObjectFile(FloatMobileOffice.officeFile(in: dir)) == .success(OfficeFixture.officeJSON()))
    }

    @Test func capIs192KB() {
        #expect(FloatMobileOffice.maxOfficeBytes == 192 * 1024)
    }

    @Test func fileOverTheCapIsTooLarge() throws {
        // Just over 192 KB (well under the old 256 KB idea): too large.
        let dir = OfficeFixture.temp()
        let pad = String(repeating: "x", count: 192 * 1024)
        try OfficeFixture.write(FloatMobileOffice.officeFile(in: dir), OfficeFixture.body(["generatedAt": "g", "pad": pad]))
        #expect(FloatMobileOffice.officeBytes(directory: dir) == .failure(.tooLarge))
        // Comfortably under the cap: served unchanged.
        let ok = OfficeFixture.temp()
        let fits = OfficeFixture.body(["generatedAt": "g", "pad": String(repeating: "x", count: 190 * 1024)])
        try OfficeFixture.write(FloatMobileOffice.officeFile(in: ok), fits)
        #expect(FloatMobileOffice.officeBytes(directory: ok) == .success(fits))
    }

    @Test func symlinkIsRefusedEvenToASafeFile() throws {
        let dir = OfficeFixture.temp()
        let real = dir.appendingPathComponent("real.json")
        try OfficeFixture.write(real, OfficeFixture.officeJSON())
        try FileManager.default.createSymbolicLink(at: FloatMobileOffice.officeFile(in: dir), withDestinationURL: real)
        #expect(FloatMobileOffice.officeBytes(directory: dir) == .failure(.failed))
    }

    @Test func modeOtherThan0600IsRefused() throws {
        for mode in [0o644, 0o640, 0o604, 0o400, 0o700] {
            let dir = OfficeFixture.temp()
            try OfficeFixture.write(FloatMobileOffice.officeFile(in: dir), OfficeFixture.officeJSON(), mode: mode)
            #expect(FloatMobileOffice.officeBytes(directory: dir) == .failure(.failed), "mode \(String(mode, radix: 8))")
        }
    }

    @Test func missingOfficeIsNotConnectedAndNonObjectIsFailed() throws {
        let missing = OfficeFixture.temp()
        #expect(FloatMobileOffice.officeBytes(directory: missing) == .failure(.notConnected))
        let empty = OfficeFixture.temp()
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        #expect(FloatMobileOffice.officeBytes(directory: empty) == .failure(.notConnected))
        for text in ["[1,2,3]", "\"office\"", "not json {", ""] {
            let dir = OfficeFixture.temp()
            try OfficeFixture.write(FloatMobileOffice.officeFile(in: dir), Data(text.utf8))
            #expect(FloatMobileOffice.officeBytes(directory: dir) == .failure(.failed), "\(text)")
        }
        let dirAtPath = OfficeFixture.temp()
        try FileManager.default.createDirectory(at: FloatMobileOffice.officeFile(in: dirAtPath), withIntermediateDirectories: true)
        #expect(FloatMobileOffice.officeBytes(directory: dirAtPath) == .failure(.failed))
    }

    // FLOATTERM_OFFICE_DIR only in DEBUG/test builds.

    static let exampleHome = URL(fileURLWithPath: "/Users/example", isDirectory: true)
    static let homeOffice = "/Users/example/Library/Application Support/FloatTerm/office"

    @Test func officeDirectoryOverrideIsIgnoredWhenNotAllowed() {
        let env = [FloatMobileOffice.directoryEnvironmentKey: "/private/tmp/elsewhere"]
        let dir = FloatMobileOffice.directory(environment: env, home: Self.exampleHome, allowOverride: false)
        #expect(dir.path == Self.homeOffice)
    }

    @Test func officeDirectoryOverrideAppliesOnlyWhenAllowedAndNonEmpty() {
        let key = FloatMobileOffice.directoryEnvironmentKey
        #expect(FloatMobileOffice.directory(environment: [key: "/private/tmp/elsewhere"], home: Self.exampleHome,
                                            allowOverride: true).path == "/private/tmp/elsewhere")
        #expect(FloatMobileOffice.directory(environment: [key: ""], home: Self.exampleHome, allowOverride: true).path == Self.homeOffice)
        #expect(FloatMobileOffice.directory(environment: [:], home: Self.exampleHome, allowOverride: true).path == Self.homeOffice)
        #expect(FloatMobileOffice.directory(environment: [:], home: Self.exampleHome, allowOverride: false).path == Self.homeOffice)
    }
}

// MARK: Act parsing and text rules

struct FloatMobileOfficeActParseTests {
    @Test func textIsTrimmedAndLengthChecked() {
        #expect(FloatMobileOffice.cleanText("  run tests  ") == "run tests")
        #expect(FloatMobileOffice.cleanText("x") == "x")
        #expect(FloatMobileOffice.cleanText(String(repeating: "가", count: 500)) == String(repeating: "가", count: 500))
        #expect(FloatMobileOffice.cleanText(String(repeating: "가", count: 501)) == nil)
        #expect(FloatMobileOffice.cleanText("") == nil)
        #expect(FloatMobileOffice.cleanText("    ") == nil)
    }

    @Test func everyControlCharacterIsRefused() {
        let controls: [String] = ["\n", "\r", "\t", "\u{1B}", "\u{0}", "\u{1F}", "\u{7F}", "\u{80}", "\u{85}", "\u{9F}",
                                  "\u{2028}", "\u{2029}"]
        for control in controls {
            let scalar = String(format: "U+%04X", control.unicodeScalars.first!.value)
            #expect(FloatMobileOffice.cleanText("run" + control + "tests") == nil, "\(scalar)")
            let parsed = FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.order("run" + control + "tests")))
            #expect(parsed == .failure(.invalid), "\(scalar)")
        }
    }

    @Test func agentIDFormat() {
        #expect(FloatMobileOffice.isValidAgentID("mac-0a1b2c3d"))
        #expect(FloatMobileOffice.isValidAgentID("mac-99887766"))
        for bad in ["mac-0A1B2C3D", "mac-0a1b2c3", "mac-0a1b2c3d0", "pc-0a1b2c3d", "mac-0a1b2c3g", "mac_0a1b2c3d", "MAC-0a1b2c3d",
                    "mac-0a1b2c3\u{0661}", " mac-0a1b2c3d", "mac-0a1b2c3d\n", ""] {
            #expect(!FloatMobileOffice.isValidAgentID(bad), "\(bad.debugDescription)")
        }
    }

    @Test func decisionIDFormat() {
        // 6 characters today; the format allows 1–8. Inner dashes are fine, a leading one is not.
        for good in ["q7Hk2m", "a", "ab-cd-ef", "q7Hk2mXa", "a-------", "Z9"] {
            #expect(FloatMobileOffice.isValidDecisionID(good), "\(good)")
        }
        for bad in ["q7Hk2mXa1", "q7Hk_m", "q7H m2", "q7Hk2가", "q7Hk2m\n", "",
                    "-", "-h", "--help", "--------", "-q7Hk2m", "--"] {
            #expect(!FloatMobileOffice.isValidDecisionID(bad), "\(bad.debugDescription)")
        }
    }

    @Test func decideWithADashLeadingIDIsInvalid() {
        for id in ["-h", "--help", "--", "-q7Hk2m"] {
            let parsed = FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.decide(id, "a", label: "예")))
            #expect(parsed == .failure(.invalid), "\(id)")
        }
    }

    @Test func validActsParse() {
        let gen = OfficeFixture.actGeneratedAt
        typealias Signed = FloatMobileOffice.SignedAct
        let order = FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.order("  run tests ", session: "build")))
        #expect(order == .success(Signed(act: .order(agentID: OfficeFixture.agentID, session: "build", text: "run tests"), generatedAt: gen)))
        let todo = FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.todo("Fix login")))
        #expect(todo == .success(Signed(act: .todo(agentID: OfficeFixture.agentID, session: "build", title: "Fix login"), generatedAt: gen)))
        // Todo titles follow the to-do store: up to 200 characters.
        let longest = String(repeating: "가", count: 200)
        let todo200 = FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.todo(longest)))
        #expect(todo200 == .success(Signed(act: .todo(agentID: OfficeFixture.agentID, session: "build", title: longest), generatedAt: gen)))
        // Order text keeps the 500 limit.
        let text500 = String(repeating: "가", count: 500)
        let order500 = FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.order(text500)))
        #expect(order500 == .success(Signed(act: .order(agentID: OfficeFixture.agentID, session: "build", text: text500), generatedAt: gen)))
        let decide = FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.decide("q7Hk2m", "b", label: "아니")))
        #expect(decide == .success(Signed(act: .decide(id: "q7Hk2m", choice: "b", label: "아니"), generatedAt: gen)))
        let byLabel = FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.decide("q7Hk2mXa", "아니", label: "아니")))
        #expect(byLabel == .success(Signed(act: .decide(id: "q7Hk2mXa", choice: "아니", label: "아니"), generatedAt: gen)))
        // The label may be as long as the phone shows (200), and other ISO 8601 forms parse.
        let label200 = String(repeating: "라", count: 200)
        let long = FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.decide("q7Hk2m", "a", label: label200)))
        #expect(long == .success(Signed(act: .decide(id: "q7Hk2m", choice: "a", label: label200), generatedAt: gen)))
        for form in ["2027-01-15T08:00:00.123Z", "2027-01-15T17:00:00+09:00"] {
            let parsed = FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.order("ls", generatedAt: form)))
            #expect(parsed == .success(Signed(act: .order(agentID: OfficeFixture.agentID, session: "build", text: "ls"), generatedAt: form)), "\(form)")
        }
    }

    @Test func malformedActsAreInvalid() {
        let agent = OfficeFixture.agentID
        let act = OfficeFixture.act
        let cases: [(String, Data)] = [
            ("not json", Data("kind=order".utf8)),
            ("array", Data("[]".utf8)),
            ("empty", Data()),
            ("unknown kind", OfficeFixture.body(act("shell", ["agentId": agent, "session": "s", "text": "ls"], OfficeFixture.actGeneratedAt))),
            ("kind not string", OfficeFixture.body(act(1, ["agentId": agent, "session": "s", "text": "ls"], OfficeFixture.actGeneratedAt))),
            ("no payload", OfficeFixture.body(["kind": "order", "generatedAt": OfficeFixture.actGeneratedAt])),
            ("payload not object", OfficeFixture.body(act("order", "ls", OfficeFixture.actGeneratedAt))),
            ("extra top-level key", OfficeFixture.body(OfficeFixture.order("ls").merging(["x": 1]) { $1 })),
            ("extra payload key", OfficeFixture.body(act("order", ["agentId": agent, "session": "s", "text": "ls", "pane": "P1"],
                                                         OfficeFixture.actGeneratedAt))),
            ("text not string", OfficeFixture.body(act("order", ["agentId": agent, "session": "s", "text": 5], OfficeFixture.actGeneratedAt))),
            ("agentId not string", OfficeFixture.body(act("order", ["agentId": 7, "session": "s", "text": "ls"], OfficeFixture.actGeneratedAt))),
            ("session not string", OfficeFixture.body(act("order", ["agentId": agent, "session": ["x"], "text": "ls"], OfficeFixture.actGeneratedAt))),
            ("text missing", OfficeFixture.body(act("order", ["agentId": agent, "session": "s"], OfficeFixture.actGeneratedAt))),
            ("text too long", OfficeFixture.body(OfficeFixture.order(String(repeating: "x", count: 501)))),
            ("text blank", OfficeFixture.body(OfficeFixture.order("   "))),
            ("bad agentId", OfficeFixture.body(OfficeFixture.order("ls", agent: "mac-ZZZZZZZZ"))),
            ("todo uses text", OfficeFixture.body(act("todo", ["agentId": agent, "session": "s", "text": "x"], OfficeFixture.actGeneratedAt))),
            ("todo title too long", OfficeFixture.body(OfficeFixture.todo(String(repeating: "x", count: 201)))),
            ("todo title control", OfficeFixture.body(OfficeFixture.todo("a\u{1B}b"))),
            ("decide empty id", OfficeFixture.body(OfficeFixture.decide("", "b", label: "아니"))),
            ("decide 9-char id", OfficeFixture.body(OfficeFixture.decide("q7Hk2mXa1", "b", label: "아니"))),
            ("decide id underscore", OfficeFixture.body(OfficeFixture.decide("q7Hk_m", "b", label: "아니"))),
            ("decide id not string", OfficeFixture.body(OfficeFixture.decide(123456, "b", label: "아니"))),
            ("decide choice too long", OfficeFixture.body(OfficeFixture.decide("q7Hk2m", String(repeating: "b", count: 31), label: "아니"))),
            ("decide choice not string", OfficeFixture.body(OfficeFixture.decide("q7Hk2m", 2, label: "아니"))),
            ("decide choice empty", OfficeFixture.body(OfficeFixture.decide("q7Hk2m", "", label: "아니"))),
            ("decide choice control", OfficeFixture.body(OfficeFixture.decide("q7Hk2m", "a\u{1B}", label: "아니"))),
            ("decide extra key", OfficeFixture.body(act("decide", ["id": "q7Hk2m", "choice": "b", "label": "아니", "note": "n"],
                                                        OfficeFixture.actGeneratedAt))),
            // Valid in every field; only the size is wrong.
            ("body over 4 KB", OfficeFixture.body(OfficeFixture.order("ls", session: String(repeating: "s", count: 4200)))),
        ]
        for (name, body) in cases {
            #expect(FloatMobileOffice.parseAct(body) == .failure(.invalid), "\(name)")
        }
    }

    // The old `{kind, payload}` shape (no label, no generatedAt) is refused for every kind.
    @Test func oldShapeBodiesAreInvalid() {
        let agent = OfficeFixture.agentID
        let bodies: [[String: Any]] = [
            ["kind": "order", "payload": ["agentId": agent, "session": "s", "text": "ls"]],
            ["kind": "todo", "payload": ["agentId": agent, "session": "s", "title": "t"]],
            ["kind": "decide", "payload": ["id": "q7Hk2m", "choice": "a"]],
        ]
        for body in bodies {
            #expect(FloatMobileOffice.parseAct(OfficeFixture.body(body)) == .failure(.invalid), "\(body["kind"] ?? "")")
        }
    }

    // Decide must carry the label the phone's sheet showed.
    @Test func decideWithoutAUsableLabelIsInvalid() {
        let cases: [(String, Any?)] = [
            ("missing", nil),
            ("empty", ""),
            ("blank", "   "),
            ("not a string", 3),
            ("array", ["예"]),
            ("too long", String(repeating: "x", count: FloatMobileOffice.maxLabel + 1)),
            ("newline", "예\n아니"),
            ("escape", "예\u{1B}[0m"),
            ("C1", "예\u{85}"),
            ("line separator", "예\u{2028}"),
        ]
        for (name, label) in cases {
            let parsed = FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.decide("q7Hk2m", "a", label: label)))
            #expect(parsed == .failure(.invalid), "\(name)")
        }
    }

    // Order and todo carry no label (only decide does).
    @Test func labelOnOrderOrTodoIsInvalid() {
        let agent = OfficeFixture.agentID
        let order = OfficeFixture.act("order", ["agentId": agent, "session": "s", "text": "ls", "label": "x"])
        let todo = OfficeFixture.act("todo", ["agentId": agent, "session": "s", "title": "t", "label": "x"])
        #expect(FloatMobileOffice.parseAct(OfficeFixture.body(order)) == .failure(.invalid))
        #expect(FloatMobileOffice.parseAct(OfficeFixture.body(todo)) == .failure(.invalid))
    }

    // Every kind must carry the generatedAt of the office the sheet was built from.
    @Test func everyKindNeedsAnISOGeneratedAt() {
        let cases: [(String, Any?)] = [
            ("missing", nil),
            ("empty", ""),
            ("number", 1_800_000_000),
            ("not a date", "yesterday"),
            ("date only", "2027-01-15"),
            ("too long", "2027-01-15T08:00:00.123456789012345678901Z"),
            ("newline", "2027-01-15T08:00:00Z\n"),
            ("space padded", " 2027-01-15T08:00:00Z"),
        ]
        for (name, generatedAt) in cases {
            for body in [OfficeFixture.order("ls", generatedAt: generatedAt), OfficeFixture.todo("t", generatedAt: generatedAt),
                         OfficeFixture.decide("q7Hk2m", "a", label: "예", generatedAt: generatedAt)] {
                #expect(FloatMobileOffice.parseAct(OfficeFixture.body(body)) == .failure(.invalid), "\(name) \(body["kind"] ?? "")")
            }
        }
    }
}

// MARK: generatedAt freshness

struct FloatMobileOfficeFreshnessTests {
    static let now = OfficeFixture.clockStart

    @Test func freshWithinTenMinutesBackAndOneMinuteAhead() {
        for offset in [0.0, -1, -599, -600, 1, 59, 60] {
            let generatedAt = OfficeFixture.iso(Self.now.addingTimeInterval(offset))
            #expect(FloatMobileOffice.isFresh(generatedAt, now: Self.now), "\(offset)")
        }
        // Fractional seconds and offsets are the same instant.
        #expect(FloatMobileOffice.isFresh("2027-01-15T07:59:00.500Z", now: Self.now))
        #expect(FloatMobileOffice.isFresh("2027-01-15T17:00:00+09:00", now: Self.now))
    }

    @Test func olderThanTenMinutesOrMoreThanAMinuteAheadIsNotFresh() {
        for offset in [-601.0, -3600, -86_400, 61, 3600] {
            let generatedAt = OfficeFixture.iso(Self.now.addingTimeInterval(offset))
            #expect(!FloatMobileOffice.isFresh(generatedAt, now: Self.now), "\(offset)")
        }
        // The office.json fixture's own generatedAt is a month before the harness clock.
        #expect(!FloatMobileOffice.isFresh(OfficeFixture.generatedAt, now: Self.now))
        for junk in ["", "yesterday", "2027-01-15"] {
            #expect(!FloatMobileOffice.isFresh(junk, now: Self.now), "\(junk)")
        }
    }
}

// MARK: Agent map, decision matching, rate limit

struct FloatMobileOfficeResolveTests {
    @Test func agentResolvesToALivePane() throws {
        let dir = OfficeFixture.temp()
        try OfficeFixture.install(dir)
        #expect(FloatMobileOffice.resolvePane(agentID: OfficeFixture.agentID, directory: dir, livePaneIDs: ["P0", "P1"]) == .success("P1"))
    }

    @Test func mapFromAnotherGenerationIsNotFound() throws {
        let dir = OfficeFixture.temp()
        try OfficeFixture.install(dir, map: OfficeFixture.agentMapJSON(generatedAt: "2026-12-17T09:59:00Z"))
        #expect(FloatMobileOffice.resolvePane(agentID: OfficeFixture.agentID, directory: dir, livePaneIDs: ["P1"]) == .failure(.notFound))
    }

    @Test func paneNotLiveOrAgentUnknownIsNotFound() throws {
        let dir = OfficeFixture.temp()
        try OfficeFixture.install(dir)
        #expect(FloatMobileOffice.resolvePane(agentID: OfficeFixture.agentID, directory: dir, livePaneIDs: ["P2"]) == .failure(.notFound))
        #expect(FloatMobileOffice.resolvePane(agentID: OfficeFixture.agentID, directory: dir, livePaneIDs: []) == .failure(.notFound))
        #expect(FloatMobileOffice.resolvePane(agentID: OfficeFixture.otherAgentID, directory: dir, livePaneIDs: ["P1"]) == .failure(.notFound))
    }

    @Test func unsafeMapIsRefused() throws {
        let loose = OfficeFixture.temp()
        try OfficeFixture.install(loose)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: FloatMobileOffice.agentMapFile(in: loose).path)
        #expect(FloatMobileOffice.resolvePane(agentID: OfficeFixture.agentID, directory: loose, livePaneIDs: ["P1"]) == .failure(.failed))

        let linked = OfficeFixture.temp()
        try OfficeFixture.write(FloatMobileOffice.officeFile(in: linked), OfficeFixture.officeJSON())
        let real = linked.appendingPathComponent("elsewhere.json")
        try OfficeFixture.write(real, OfficeFixture.agentMapJSON())
        try FileManager.default.createSymbolicLink(at: FloatMobileOffice.agentMapFile(in: linked), withDestinationURL: real)
        #expect(FloatMobileOffice.resolvePane(agentID: OfficeFixture.agentID, directory: linked, livePaneIDs: ["P1"]) == .failure(.failed))
    }

    @Test func rateLimitPerDeviceSlidingMinute() {
        let limiter = FloatMobileOffice.RateLimiter()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<20 {
            #expect(limiter.allow(device: "aaaaaaaaaaaaaaaa", now: start.addingTimeInterval(Double(i))), "act \(i)")
        }
        #expect(!limiter.allow(device: "aaaaaaaaaaaaaaaa", now: start.addingTimeInterval(30)))
        // Another phone has its own budget.
        #expect(limiter.allow(device: "bbbbbbbbbbbbbbbb", now: start.addingTimeInterval(30)))
        // The oldest act leaves the window after a minute.
        #expect(limiter.allow(device: "aaaaaaaaaaaaaaaa", now: start.addingTimeInterval(60.5)))
    }
}

// MARK: decide: the decision log, choice matching, the resolver lock

struct FloatMobileOfficeDecisionTests {
    typealias Logged = FloatMobileOffice.LoggedDecision

    static func log(_ lines: [[String: Any]], extra: String = "") throws -> URL {
        let url = OfficeFixture.temp().appendingPathComponent("office-decisions.jsonl")
        try OfficeFixture.write(url, OfficeFixture.jsonl(lines) + Data(extra.utf8))
        return url
    }

    // MARK: Reading the log

    @Test func logReadsAddsSkipsMalformedAndMsgLines() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m", options: ["예", 3, "", "아니"]),
                                ["op": "msg", "id": "q7Hk2m", "message_ids": [1, 2]],
                                OfficeFixture.addLine("dn0001"),
                                OfficeFixture.resolveLine("dn0001")],
                               extra: "not json\n{\"op\":\"add\"}\n[1]\n{\"op\":\"resolve\"}\n")
        let read = try FloatMobileOffice.readDecisionLog(url).get()
        #expect(read.count == 2)
        #expect(read["q7Hk2m"] == Logged(id: "q7Hk2m", options: ["예", nil, nil, "아니"], resolved: false))
        #expect(read["dn0001"] == Logged(id: "dn0001", options: ["예", "아니"], resolved: true))
    }

    @Test func laterAddReopensAndDropsTheEarlierAnswer() throws {
        let url = try Self.log([OfficeFixture.addLine("re0pen", options: ["old"]),
                                OfficeFixture.resolveLine("re0pen", answer: "old"),
                                OfficeFixture.addLine("re0pen", options: ["예", "아니"])])
        let read = try FloatMobileOffice.readDecisionLog(url).get()
        #expect(read["re0pen"] == Logged(id: "re0pen", options: ["예", "아니"], resolved: false))
    }

    @Test func resolveBeforeItsAddIsIgnored() throws {
        let url = try Self.log([OfficeFixture.resolveLine("early1"),
                                OfficeFixture.addLine("early1"),
                                OfficeFixture.resolveLine("ghost9")])
        let read = try FloatMobileOffice.readDecisionLog(url).get()
        #expect(read["early1"]?.resolved == false)
        #expect(read["ghost9"] == nil)
    }

    @Test func unsafeOrOversizedLogIsFailed() throws {
        let dir = OfficeFixture.temp()
        let real = dir.appendingPathComponent("real.jsonl")
        try OfficeFixture.write(real, OfficeFixture.jsonl([OfficeFixture.addLine("q7Hk2m")]))
        let link = dir.appendingPathComponent("office-decisions.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(FloatMobileOffice.readDecisionLog(link) == .failure(.failed))

        let folder = dir.appendingPathComponent("folder.jsonl")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(FloatMobileOffice.readDecisionLog(folder) == .failure(.failed))

        let big = dir.appendingPathComponent("big.jsonl")
        try OfficeFixture.write(big, OfficeFixture.jsonl([OfficeFixture.addLine("q7Hk2m")]) + Data(count: FloatMobileOffice.maxDecisionLogBytes))
        #expect(FloatMobileOffice.readDecisionLog(big) == .failure(.tooLarge))
    }

    @Test func rejectsNonPrivateDecisionLogAndUnsafeOptionLabels() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m", options: ["예\n", "아\u{202E}니", "내일"])])
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        #expect(resolver.resolve(id: "q7Hk2m", choice: "a", label: "예") == .failure(.invalid))
        #expect(resolver.resolve(id: "q7Hk2m", choice: "b", label: "아니") == .failure(.invalid))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        #expect(resolver.resolve(id: "q7Hk2m", choice: "c", label: "내일") == .failure(.failed))
        #expect(runner.calls().isEmpty)
    }

    @Test func rotatesOversizedLogAndKeepsOpenDecisionsAndMessageLines() throws {
        let lines = [
            OfficeFixture.addLine("old001"), OfficeFixture.resolveLine("old001"),
            OfficeFixture.addLine("q7Hk2m"), ["op": "msg", "id": "q7Hk2m", "message_ids": [42]],
            OfficeFixture.addLine("open02"),
        ]
        let url = try Self.log(lines)
        let archive = url.appendingPathExtension("1")
        try OfficeFixture.write(archive, Data("previous archive".utf8))
        let runner = FakeDecisionRunner()
        runner.during = { OfficeFixture.appendLine(url, OfficeFixture.resolveLine(fromArgv: $0)) }
        let original = try Data(contentsOf: url)
        let resolver = FloatMobileOffice.DecisionResolver(log: url, cli: OfficeFixture.decisionCLI,
                                                          cap: original.count - 1, runner: runner.run)
        #expect(resolver.resolve(id: "q7Hk2m", choice: "a", label: "예") == .success("예"))
        #expect(try Data(contentsOf: archive) == original)
        let compact = try Data(contentsOf: url)
        #expect(compact.count < original.count)
        #expect(String(decoding: compact, as: UTF8.self).contains("message_ids"))
        let state = try FloatMobileOffice.readDecisionLog(url).get()
        #expect(state["old001"] == nil)
        #expect(state["q7Hk2m"]?.resolved == true)
        #expect(state["open02"]?.resolved == false)
    }

    @Test func officeActTextRejectsInvisibleFormatting() {
        for scalar in ["\u{200B}", "\u{202E}", "\u{E0061}"] {
            #expect(FloatMobileOffice.cleanText("run" + scalar + " build") == nil)
        }
    }

    @Test func decisionCLIIsKilledIfItIgnoresTerminate() throws {
        let directory = OfficeFixture.temp()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pidFile = directory.appendingPathComponent("pid")
        let script = #"trap '' TERM; printf '%s' "$$" > "$1"; exec /bin/sleep 30"#
        let result = FloatMobileOffice.runCLI(["/bin/sh", "-c", script, "decision-test", pidFile.path], timeout: 1)
        #expect(result == -1)
        let pid = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8)))
        #expect(Darwin.kill(pid, 0) == -1)
    }

    // MARK: Choice

    static let yesNo = Logged(id: "q7Hk2m", options: ["예", "아니"], resolved: false)

    @Test func choiceByLabel() {
        #expect(FloatMobileOffice.matchChoice(Self.yesNo, "예") == "예")
        #expect(FloatMobileOffice.matchChoice(Self.yesNo, "아니") == "아니")
    }

    @Test func choiceByPositionLetter() {
        #expect(FloatMobileOffice.matchChoice(Self.yesNo, "a") == "예")
        #expect(FloatMobileOffice.matchChoice(Self.yesNo, "b") == "아니")
    }

    @Test func singleLowercaseLetterIsAPositionBeforeALabel() {
        // The page sends position letters: "a" is index 0 even when another option's label is "a".
        let letters = Logged(id: "ltr001", options: ["b", "a"], resolved: false)
        #expect(FloatMobileOffice.matchChoice(letters, "a") == "b")
        #expect(FloatMobileOffice.matchChoice(letters, "b") == "a")
    }

    @Test func emptySlotLetterIsRefusedButLaterLettersKeepTheirPlace() {
        let gappy = Logged(id: "gap001", options: ["예", nil, nil, "아니"], resolved: false)
        #expect(FloatMobileOffice.matchChoice(gappy, "a") == "예")
        #expect(FloatMobileOffice.matchChoice(gappy, "b") == nil)
        #expect(FloatMobileOffice.matchChoice(gappy, "c") == nil)
        #expect(FloatMobileOffice.matchChoice(gappy, "d") == "아니")
    }

    @Test func labelSharedByTwoKeptOptionsIsRefused() {
        let twins = Logged(id: "twin01", options: ["같음", "같음", "다름"], resolved: false)
        #expect(FloatMobileOffice.matchChoice(twins, "같음") == nil)
        #expect(FloatMobileOffice.matchChoice(twins, "다름") == "다름")
        #expect(FloatMobileOffice.matchChoice(twins, "c") == "다름")
    }

    @Test func outOfRangeLetterOrNoMatchIsRefused() {
        for bad in ["c", "z", "A", "B", "aa", "예 ", "아", ""] {
            #expect(FloatMobileOffice.matchChoice(Self.yesNo, bad) == nil, "\(bad.debugDescription)")
        }
    }

    @Test func freeTextDecisionTakesNoChoice() {
        for options: [String?] in [[], [nil, nil]] {
            let free = Logged(id: "free01", options: options, resolved: false)
            for choice in ["a", "예", "anything"] {
                #expect(FloatMobileOffice.matchChoice(free, choice) == nil, "\(options) \(choice)")
            }
        }
    }

    // MARK: Resolver

    static func resolver(_ url: URL, _ runner: FakeDecisionRunner) -> FloatMobileOffice.DecisionResolver {
        FloatMobileOffice.DecisionResolver(log: url, cli: OfficeFixture.decisionCLI, runner: runner.run)
    }

    @Test func resolveRunsTheCLIWithAFixedArgvAndNeverWritesTheLog() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m")])
        let before = try Data(contentsOf: url)
        let runner = FakeDecisionRunner()
        #expect(Self.resolver(url, runner).resolve(id: "q7Hk2m", choice: "b", label: "아니") == .success("아니"))
        // `--` ends the CLI's options, so id and label are always positionals.
        #expect(runner.calls() == [[OfficeFixture.decisionCLI, "resolve", "--", "q7Hk2m", "아니"]])
        #expect(try Data(contentsOf: url) == before)
    }

    @Test func labelThatLooksLikeAnOptionPassesAfterTheDoubleDash() throws {
        // argparse would print help and exit 0 for `resolve <id> --help`; after `--` it is just the answer.
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m", options: ["--help", "-h"])])
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        #expect(resolver.resolve(id: "q7Hk2m", choice: "a", label: "--help") == .success("--help"))
        #expect(resolver.resolve(id: "q7Hk2m", choice: "-h", label: "-h") == .success("-h"))
        #expect(runner.calls() == [[OfficeFixture.decisionCLI, "resolve", "--", "q7Hk2m", "--help"],
                                   [OfficeFixture.decisionCLI, "resolve", "--", "q7Hk2m", "-h"]])
    }

    @Test func labelThatIsExactlyDoubleDashIsInvalidAndNeverRunsTheCLI() throws {
        // Python 3.9 argparse drops a second `--` after the first: the answer would be recorded as [].
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m", options: ["--", "아니"])])
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        // Even when the sheet showed `--` too: the `--` rule wins, never stale.
        #expect(resolver.resolve(id: "q7Hk2m", choice: "a", label: "--") == .failure(.invalid))
        #expect(resolver.resolve(id: "q7Hk2m", choice: "--", label: "--") == .failure(.invalid))
        #expect(runner.calls().isEmpty)
        // The other option of the same decision still goes through.
        #expect(resolver.resolve(id: "q7Hk2m", choice: "b", label: "아니") == .success("아니"))
        #expect(runner.calls() == [[OfficeFixture.decisionCLI, "resolve", "--", "q7Hk2m", "아니"]])
    }

    @Test func dashLeadingIDIsInvalidAndNeverRunsTheCLI() throws {
        // Even when such an id sits in the log, the resolver refuses it before the runner.
        let ids = ["-h", "--help", "-q7Hk2", "--"]
        let url = try Self.log(ids.map { OfficeFixture.addLine($0) })
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        for id in ids {
            #expect(resolver.resolve(id: id, choice: "a", label: "예") == .failure(.invalid), "\(id)")
        }
        #expect(runner.calls().isEmpty)
    }

    @Test func resolveRefusals() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m"), OfficeFixture.addLine("dn0001"), OfficeFixture.resolveLine("dn0001"),
                                OfficeFixture.addLine("free01", options: [])])
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        #expect(resolver.resolve(id: "zz9999", choice: "a", label: "예") == .failure(.notFound))
        // A prefix of a real id is not that id.
        #expect(resolver.resolve(id: "q7Hk", choice: "a", label: "예") == .failure(.notFound))
        #expect(resolver.resolve(id: "Q7HK2M", choice: "a", label: "예") == .failure(.notFound))
        #expect(resolver.resolve(id: "dn0001", choice: "a", label: "예") == .failure(.notFound))
        #expect(resolver.resolve(id: "q7Hk2m", choice: "z", label: "예") == .failure(.invalid))
        #expect(resolver.resolve(id: "free01", choice: "a", label: "예") == .failure(.invalid))
        #expect(runner.calls().isEmpty)
    }

    // The sheet showed one answer, the log names another → stale, the command never runs.
    @Test func labelThatDiffersFromTheLogIsStaleAndNeverRunsTheCLI() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m")])
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        #expect(resolver.resolve(id: "q7Hk2m", choice: "b", label: "예") == .failure(.stale))
        #expect(resolver.resolve(id: "q7Hk2m", choice: "a", label: "아니") == .failure(.stale))
        // Close is not equal: a prefix, a different case or an extra character is a different answer.
        #expect(resolver.resolve(id: "q7Hk2m", choice: "b", label: "아") == .failure(.stale))
        #expect(resolver.resolve(id: "q7Hk2m", choice: "b", label: "아니요") == .failure(.stale))
        #expect(runner.calls().isEmpty)
        // The matching label still goes through.
        #expect(resolver.resolve(id: "q7Hk2m", choice: "b", label: "아니") == .success("아니"))
        #expect(runner.calls() == [[OfficeFixture.decisionCLI, "resolve", "--", "q7Hk2m", "아니"]])
    }

    // The collector re-added the decision with a different label for the same letter before replay.
    @Test func labelChangedBeforeReplayIsStale() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m", options: ["예", "아니"])])
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        resolver.beforeRead = { OfficeFixture.appendLine(url, OfficeFixture.addLine("q7Hk2m", options: ["아니", "예"])) }
        #expect(resolver.resolve(id: "q7Hk2m", choice: "a", label: "예") == .failure(.stale))
        #expect(runner.calls().isEmpty)
    }

    // MARK: Label rule (what the phone can see: the trimmed label cut to 30 Unicode scalars, trimmed again)

    static let ascii45 = String(repeating: "abcdefghij", count: 4) + "klmno"

    @Test func longLabelMatchesItsFullTextOrItsThirtyCodePointCut() {
        #expect(Self.ascii45.unicodeScalars.count == 45)
        #expect(FloatMobileOffice.labelMatches(log: Self.ascii45, phone: Self.ascii45))
        #expect(FloatMobileOffice.labelMatches(log: Self.ascii45, phone: String(Self.ascii45.prefix(30))))
    }

    // The 30th code point is a space, so the cut is trimmed back to 29.
    @Test func cutEndingInASpaceIsTrimmed() {
        let head = String(repeating: "x", count: 29)
        let log = head + " " + "tail that is cut away"
        #expect(FloatMobileOffice.labelMatches(log: log, phone: head))
        #expect(FloatMobileOffice.labelMatches(log: log, phone: log))
    }

    // The cut counts Unicode scalars (code points), not Characters.
    @Test func cutCountsScalarsNotCharacters() {
        // 29 + 2 (flag: two regional indicators, one Character) + 2 = 33 scalars, 32 Characters.
        let flag = "\u{1F1F0}\u{1F1F7}"
        let log = String(repeating: "가", count: 29) + flag + "끝끝"
        let scalarCut = String(repeating: "가", count: 29) + "\u{1F1F0}"
        let characterCut = String(repeating: "가", count: 29) + flag
        #expect(FloatMobileOffice.labelMatches(log: log, phone: scalarCut))
        #expect(!FloatMobileOffice.labelMatches(log: log, phone: characterCut))
        // A label carrying a zero-width joiner (ZWJ family emoji) is refused like any hidden scalar.
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        #expect(!FloatMobileOffice.labelMatches(log: "가족 " + family, phone: "가족 " + family))
        // Decomposed Hangul (ᄒ ᅡ ᆫ = 3 scalars per syllable): 11 syllables = 33 scalars, cut after 10.
        let han = "\u{1112}\u{1161}\u{11AB}"
        let decomposed = String(repeating: han, count: 11)
        #expect(FloatMobileOffice.labelMatches(log: decomposed, phone: String(repeating: han, count: 10)))
    }

    @Test func labelMatchingTrimsSpacesAndRejectsControls() {
        #expect(FloatMobileOffice.labelMatches(log: "   지금 배포   ", phone: "지금 배포"))
        #expect(!FloatMobileOffice.labelMatches(log: "\n 지금 배포 \t", phone: "지금 배포"))
    }

    @Test func shorterPrefixOrEmptyNeverMatches() {
        #expect(!FloatMobileOffice.labelMatches(log: Self.ascii45, phone: String(Self.ascii45.prefix(10))))
        #expect(!FloatMobileOffice.labelMatches(log: Self.ascii45, phone: String(Self.ascii45.prefix(29))))
        #expect(!FloatMobileOffice.labelMatches(log: Self.ascii45, phone: String(Self.ascii45.prefix(31))))
        #expect(!FloatMobileOffice.labelMatches(log: Self.ascii45, phone: ""))
        #expect(!FloatMobileOffice.labelMatches(log: "   ", phone: ""))
        #expect(!FloatMobileOffice.labelMatches(log: "예", phone: "아니"))
    }

    // Through the resolver: the cut label is accepted and the command gets the exact, untrimmed log label; a shorter
    // prefix is stale.
    @Test func resolverAcceptsTheCutLabelAndPassesTheExactLogLabel() throws {
        let raw = "  " + Self.ascii45 + "  "
        let url = try Self.log([OfficeFixture.addLine("l0ng01", options: [raw, "내일"])])
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        #expect(resolver.resolve(id: "l0ng01", choice: "a", label: String(Self.ascii45.prefix(10))) == .failure(.stale))
        #expect(runner.calls().isEmpty)
        #expect(resolver.resolve(id: "l0ng01", choice: "a", label: String(Self.ascii45.prefix(30))) == .success(raw))
        #expect(runner.calls() == [[OfficeFixture.decisionCLI, "resolve", "--", "l0ng01", raw]])
    }

    // Server level: an empty or blank label never reaches the resolver (invalid at parse).
    @Test func emptyLabelIsInvalidAtParse() {
        for label in ["", "   ", "\n"] {
            let parsed = FloatMobileOffice.parseAct(OfficeFixture.body(OfficeFixture.decide("q7Hk2m", "a", label: label)))
            #expect(parsed == .failure(.invalid), "\(label.debugDescription)")
        }
    }

    @Test func runnerFailureIsFailed() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m")])
        let runner = FakeDecisionRunner()
        runner.status = 2
        #expect(Self.resolver(url, runner).resolve(id: "q7Hk2m", choice: "a", label: "예") == .failure(.failed))
        #expect(runner.calls().count == 1)
    }

    @Test func twoConcurrentDecidesForOneIDGiveOneOkAndOneNotFound() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m")])
        let runner = FakeDecisionRunner()
        // Like the real CLI: the resolve line lands, and it takes a moment.
        runner.during = { argv in
            OfficeFixture.appendLine(url, OfficeFixture.resolveLine(fromArgv: argv))
            Thread.sleep(forTimeInterval: 0.2)
        }
        let resolver = Self.resolver(url, runner)
        final class Results {
            let lock = NSLock()
            var items: [Result<String, FloatMobileOffice.ActError>] = []
            func add(_ item: Result<String, FloatMobileOffice.ActError>) { lock.lock(); items.append(item); lock.unlock() }
        }
        let box = Results()
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            box.add(resolver.resolve(id: "q7Hk2m", choice: index == 0 ? "a" : "b", label: index == 0 ? "예" : "아니"))
        }
        let results = box.items
        #expect(runner.calls().count == 1)
        #expect(results.filter { if case .success = $0 { true } else { false } }.count == 1)
        #expect(results.filter { $0 == .failure(.notFound) }.count == 1)
    }

    @Test func resolveLineAppearingBeforeReplayStopsTheCall() throws {
        let url = try Self.log([OfficeFixture.addLine("q7Hk2m")])
        let runner = FakeDecisionRunner()
        let resolver = Self.resolver(url, runner)
        // The owner answered on another device before replaying the log.
        resolver.beforeRead = { OfficeFixture.appendLine(url, OfficeFixture.resolveLine("q7Hk2m")) }
        #expect(resolver.resolve(id: "q7Hk2m", choice: "a", label: "예") == .failure(.notFound))
        #expect(runner.calls().isEmpty)
    }
}

// MARK: Through the signed server

struct FloatMobileOfficeServerTests {
    final class Todos {
        var store: FloatTodoStore?
    }

    /// The fake `decision` CLI and the temp log it reads from.
    final class Decisions {
        let runner = FakeDecisionRunner()
        var log: URL?
    }

    static let twoPanes: [[String: Any]] = [
        ["paneID": "P1", "title": "build", "isController": false, "role": "builder", "sessionName": "build", "state": "idle",
         "busy": false, "claude_running": true],
        ["paneID": "P2", "title": "misc", "isController": false, "role": NSNull(), "sessionName": "misc", "state": "idle",
         "busy": false, "claude_running": true],
    ]

    /// A paired phone with an open session; office files in the harness's temp folder.
    static func ready(todos: Todos? = nil, decisions: Decisions = Decisions(), install: Bool = true,
                      scrub: ((String) -> String)? = nil, hosts: FloatRemoteHostsConfig = .init(),
                      runner: FakeRemoteRunner? = nil,
                      cli: String? = OfficeFixture.decisionCLI) throws -> (MobileHarness, FakePhone, URL) {
        var officeDir: URL?
        let h = MobileHarness.make(panes: twoPanes) { env in
            if let scrub { env.scrub = scrub }
            env.remoteHosts = { hosts }
            if let runner { env.remoteRunner = runner }
            let root = env.devicesFile.deletingLastPathComponent()
            let dir = root.appendingPathComponent("office", isDirectory: true)
            env.officeDirectory = dir
            officeDir = dir
            let log = root.appendingPathComponent("office-decisions.jsonl")
            decisions.log = log
            env.officeDecisionLog = log
            env.officeDecisionCLI = cli
            let runner = decisions.runner
            env.officeDecisionRunner = { runner.run($0) }
            if let todos {
                let store = FloatTodoStore(file: root.appendingPathComponent("todos.json"))
                todos.store = store
                env.todos = FloatMobileTodos(store: store, live: {
                    [FloatLiveSession(sessionID: "s-111", name: "build", paneID: "P1", busy: false),
                     FloatLiveSession(sessionID: "s-222", name: "misc", paneID: "P2", busy: false)]
                }, recorder: { _, _, _, _ in })
            }
        }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        let dir = try #require(officeDir)
        if install {
            try OfficeFixture.install(dir, map: OfficeFixture.agentMapJSON(agents: [OfficeFixture.agentID: "P1",
                                                                                   OfficeFixture.otherAgentID: "P2",
                                                                                   "mac-deadbeef": "P9"]))
        }
        return (h, phone, dir)
    }

    static func act(_ h: MobileHarness, _ phone: FakePhone, _ json: [String: Any], key: String = "b") -> (status: Int, body: [String: Any]?) {
        FloatMobileChatTests.post(h, phone, "/v1/office/act", json, key: key)
    }

    /// `{"error": "code"}` or the server's usual `{"error": {"code": ...}}`.
    static func errorCode(_ body: [String: Any]?) -> String? {
        (body?["error"] as? String) ?? ((body?["error"] as? [String: Any])?["code"] as? String)
    }

    static func officeEvents(_ h: MobileHarness) -> [[String: Any]] {
        h.events.all().filter { $0.0 == "mobile_office_act" }.map(\.1)
    }

    // MARK: GET /v1/office

    @Test func officeComesBackByteForByteInsideTheSeal() throws {
        let (h, phone, _) = try Self.ready()
        let response = h.server.handle(phone.request("GET", "/v1/office", now: h.clock.now), remoteIP: phone.ip).response
        #expect(response.status == 200)
        let keys = try #require(phone.keys)
        let session = try #require(phone.session)
        let plain = try #require(FloatMobileProtocol.open(response.body, key: keys.m2c, direction: .m2c, channel: .http,
                                                          session: session, seq: phone.seq))
        #expect(plain == OfficeFixture.officeJSON())
        // The private map never rides along.
        #expect(!String(decoding: plain, as: UTF8.self).contains("P1"))
    }

    @Test func officeErrorsAreCodesOnly() throws {
        do {
            // No collector has written office.json yet.
            let (h, phone, _) = try Self.ready(install: false)
            let result = FloatMobileChatTests.get(h, phone, "/v1/office")
            #expect(result.status == 404)
            #expect(Self.errorCode(result.body) == "not_connected")
        }
        do {
            let (h, phone, dir) = try Self.ready(install: false)
            let pad = String(repeating: "x", count: 192 * 1024)
            try OfficeFixture.write(FloatMobileOffice.officeFile(in: dir), OfficeFixture.body(["generatedAt": "g", "pad": pad]))
            let result = FloatMobileChatTests.get(h, phone, "/v1/office")
            #expect(result.status != 200)
            #expect(Self.errorCode(result.body) == "too_large")
        }
        do {
            let (h, phone, dir) = try Self.ready(install: false)
            try OfficeFixture.write(FloatMobileOffice.officeFile(in: dir), Data("OFFICE-MARKER-TEXT {".utf8))
            let result = FloatMobileChatTests.get(h, phone, "/v1/office")
            #expect(Self.errorCode(result.body) == "failed")
            #expect(!String(describing: result.body ?? [:]).contains("OFFICE-MARKER-TEXT"))
        }
        do {
            let (h, phone, dir) = try Self.ready(install: false)
            try OfficeFixture.write(FloatMobileOffice.officeFile(in: dir), OfficeFixture.officeJSON(), mode: 0o644)
            #expect(Self.errorCode(FloatMobileChatTests.get(h, phone, "/v1/office").body) == "failed")
        }
    }

    @Test func officeReadAuditsOnlyFailuresWithTheirCode() throws {
        let (h, phone, dir) = try Self.ready(install: false)
        let file = FloatMobileOffice.officeFile(in: dir)
        #expect(FloatMobileChatTests.get(h, phone, "/v1/office").status == 404)
        try OfficeFixture.write(file, OfficeFixture.officeJSON())
        #expect(FloatMobileChatTests.get(h, phone, "/v1/office").status == 200)
        try OfficeFixture.write(file, Data("{".utf8))
        #expect(FloatMobileChatTests.get(h, phone, "/v1/office").status == 500)
        try OfficeFixture.write(file, Data(count: FloatMobileOffice.maxOfficeBytes + 1))
        #expect(FloatMobileChatTests.get(h, phone, "/v1/office").status == 413)
        let failures = h.events.all().filter { $0.0 == "mobile_office_failed" }.map(\.1)
        #expect(failures.compactMap { $0["code"] as? String } == ["not_connected", "failed", "too_large"])
        #expect(failures.allSatisfy { $0.count == 1 })
    }

    @Test func clientIdDeduplicatesOrderAndTodoAndReleasesRefusals() throws {
        let todos = Todos()
        let (h, phone, dir) = try Self.ready(todos: todos)
        let client = ["clientId": "retry-012345"]
        let order = OfficeFixture.order("run tests").merging(client) { $1 }
        let todo = OfficeFixture.todo("update notes").merging(client) { $1 }
        let mapFile = FloatMobileOffice.agentMapFile(in: dir)
        try OfficeFixture.write(mapFile, OfficeFixture.agentMapJSON(agents: [:]))
        #expect(Self.errorCode(Self.act(h, phone, order).body) == "not_found")
        try OfficeFixture.write(mapFile, OfficeFixture.agentMapJSON())
        for body in [order, todo] {
            #expect(Self.act(h, phone, body).status == 200)
            #expect(Self.act(h, phone, body).body?["duplicate"] as? Bool == true)
        }
        #expect(h.commands.calls() == ["send:P1:run tests"])
        #expect(todos.store?.todos.count == 1)
        #expect(Self.errorCode(Self.act(h, phone, order.merging(["clientId": "short"]) { $1 }).body) == "invalid")
    }

    @Test func miniOfficeOrdersAndTodosUseTheRegisteredRoleAndRelay() throws {
        let config = FloatRemoteHosts.parse(Data("""
        [{"name":"build-mac","ssh":"mini-box","os":"macos","roles":["mini-builder"]}]
        """.utf8))
        let runner = FakeRemoteRunner()
        let (h, phone, dir) = try Self.ready(install: false, hosts: config, runner: runner)
        let id = "mac-1234abcd"
        let office = OfficeFixture.body(["generatedAt": OfficeFixture.actGeneratedAt,
                                        "offices": [["id": "mini", "agents": [["id": id, "name": "mini-builder"]]]]])
        try OfficeFixture.write(FloatMobileOffice.officeFile(in: dir), office)
        let order = OfficeFixture.order("run smoke checks", agent: id, session: "spoofed")
            .merging(["clientId": "mini-retry-01"]) { $1 }
        let todo = OfficeFixture.todo("review notes", agent: id)
        #expect(Self.act(h, phone, order, key: "n").status == 403)
        #expect(Self.act(h, phone, order).status == 200)
        #expect(Self.act(h, phone, order).body?["duplicate"] as? Bool == true)
        #expect(Self.act(h, phone, todo).status == 200)
        #expect(runner.calls.count == 2)
        for call in runner.calls {
            #expect(call.executable == FloatRemoteHosts.sshExecutable)
            #expect(call.arguments.contains("mini-box"))
            let input = try #require(call.stdin)
            let line = try #require(try JSONSerialization.jsonObject(with: input) as? [String: Any])
            #expect(line["to"] as? String == "mini-builder")
            #expect(line["from"] as? String == "owner")
            #expect(!(line["msg"] as? String ?? "").contains("spoofed"))
        }
        #expect(h.commands.calls().isEmpty)
    }

    @Test func miniOfficeRefusesSecretsAndReportsUnknownOrUnreachableHosts() throws {
        let config = FloatRemoteHosts.parse(Data("""
        [{"name":"mini","ssh":"mini-box","os":"macos","roles":["mini-builder"]}]
        """.utf8))
        let runner = FakeRemoteRunner { _ in .init(status: 255, stdout: Data(), stderr: Data()) }
        let (h, phone, dir) = try Self.ready(install: false, scrub: { $0.replacingOccurrences(of: "filled-value", with: "[MASKED]") },
                                                 hosts: config, runner: runner)
        let id = "mac-1234abcd"
        func install(name: String, online: Bool = true) throws {
            let office = OfficeFixture.body(["generatedAt": OfficeFixture.actGeneratedAt,
                                            "offices": [["id": "mini", "online": online, "agents": [["id": id, "name": name]]]]])
            try OfficeFixture.write(FloatMobileOffice.officeFile(in: dir), office)
        }
        try install(name: "missing")
        #expect(Self.errorCode(Self.act(h, phone, OfficeFixture.order("run smoke checks", agent: id)).body) == "remote_host_unknown")
        try install(name: "mini-builder")
        for secret in ["filled-value", "ghp_" + String(repeating: "a", count: 24)] {
            #expect(Self.errorCode(Self.act(h, phone, OfficeFixture.order(secret, agent: id)).body) == "secret_like")
        }
        #expect(runner.calls.isEmpty)
        #expect(Self.errorCode(Self.act(h, phone, OfficeFixture.order("run smoke checks", agent: id)).body) == "remote_unreachable")
        #expect(runner.calls.count == 1)
    }

    // MARK: POST /v1/office/act — order

    @Test func orderSendsToTheMappedPaneThroughPaneSend() throws {
        let (h, phone, _) = try Self.ready()
        // `session` is display only: it never picks the pane.
        let result = Self.act(h, phone, OfficeFixture.order("  run the tests  ", session: "P2"))
        #expect(result.status == 200)
        #expect(result.body?["ok"] as? Bool == true)
        #expect(h.commands.calls() == ["send:P1:run the tests"])
        // Same event as pane_send, plus one office line.
        #expect(h.events.all().contains { $0.0 == "mobile_send" && $0.1["pane"] as? String == "P1" })
        let events = Self.officeEvents(h)
        #expect(events.count == 1)
        #expect(events.first?["kind"] as? String == "order")
        #expect(events.first?["target"] as? String == OfficeFixture.agentID)
        #expect(events.first?["result"] as? String == "ok")
    }

    @Test func orderNeedsTheBioKey() throws {
        let (h, phone, _) = try Self.ready()
        let result = Self.act(h, phone, OfficeFixture.order("ls"), key: "n")
        #expect(result.status == 403)
        #expect(Self.errorCode(result.body) == "biometric_required")
        #expect(h.commands.calls().isEmpty)
    }

    @Test func orderToADeadPaneOrStaleMapIsNotFound() throws {
        let (h, phone, dir) = try Self.ready()
        let dead = Self.act(h, phone, OfficeFixture.order("ls", agent: "mac-deadbeef"))
        #expect(dead.body?["ok"] as? Bool == false)
        #expect(Self.errorCode(dead.body) == "not_found")
        try OfficeFixture.write(FloatMobileOffice.agentMapFile(in: dir), OfficeFixture.agentMapJSON(generatedAt: "2026-01-01T00:00:00Z"))
        let stale = Self.act(h, phone, OfficeFixture.order("ls"))
        #expect(Self.errorCode(stale.body) == "not_found")
        #expect(h.commands.calls().isEmpty)
    }

    @Test func invalidActsNeverEchoAndNeverSend() throws {
        let (h, phone, _) = try Self.ready()
        let secret = "ESC-MARKER-TEXT"
        let bad = Self.act(h, phone, OfficeFixture.order(secret + "\u{1B}[31m"))
        #expect(bad.body?["ok"] as? Bool == false)
        #expect(Self.errorCode(bad.body) == "invalid")
        #expect(!String(describing: bad.body ?? [:]).contains(secret))
        let junk = Self.act(h, phone, OfficeFixture.order(secret, session: "s").merging(["x": 1]) { $1 })
        #expect(Self.errorCode(junk.body) == "invalid")
        let big = Self.act(h, phone, OfficeFixture.order("ls", session: String(repeating: "s", count: 4200)))
        #expect(Self.errorCode(big.body) == "invalid")
        #expect(h.commands.calls().isEmpty)
        #expect(Self.officeEvents(h).count == 3)
        #expect(Self.officeEvents(h).allSatisfy { $0["result"] as? String == "invalid" })
    }

    @Test func auditLinesNeverHoldTheText() throws {
        let (h, phone, _) = try Self.ready()
        let text = "ORDER-MARKER-TEXT please"
        _ = Self.act(h, phone, OfficeFixture.order(text))
        _ = Self.act(h, phone, OfficeFixture.order(text + "\u{2028}"))
        _ = Self.act(h, phone, OfficeFixture.todo("TODO-MARKER-TEXT", agent: "mac-deadbeef", session: "s"))
        let events = Self.officeEvents(h)
        #expect(events.count == 3)
        for event in events {
            #expect(event["kind"] is String)
            #expect(event["result"] is String)
        }
        let everything = String(describing: h.events.all())
        #expect(!everything.contains("ORDER-MARKER-TEXT"))
        #expect(!everything.contains("TODO-MARKER-TEXT"))
    }

    // MARK: todo

    @Test func todoGoesToThePanesSession() throws {
        let todos = Todos()
        let (h, phone, _) = try Self.ready(todos: todos)
        let store = try #require(todos.store)
        let first = Self.act(h, phone, OfficeFixture.todo("Fix login"))
        #expect(first.body?["ok"] as? Bool == true)
        #expect(store.todos.first { $0.title == "Fix login" }?.assignee == .session("s-111"))
        let second = Self.act(h, phone, OfficeFixture.todo("Tidy notes", agent: OfficeFixture.otherAgentID, session: "misc"))
        #expect(second.body?["ok"] as? Bool == true)
        #expect(store.todos.first { $0.title == "Tidy notes" }?.assignee == .session("s-222"))
        #expect(h.commands.calls().isEmpty)
        #expect(Self.officeEvents(h).map { $0["kind"] as? String } == ["todo", "todo"])
    }

    // MARK: decide

    static func writeLog(_ decisions: Decisions, _ lines: [[String: Any]]) throws {
        let log = try #require(decisions.log)
        try OfficeFixture.write(log, OfficeFixture.jsonl(lines))
    }

    /// decide with the label the phone's sheet showed and a fresh generatedAt (override either to test staleness).
    static func decide(_ h: MobileHarness, _ phone: FakePhone, _ id: String, _ choice: String, label: Any?,
                       generatedAt: Any? = OfficeFixture.actGeneratedAt) -> (status: Int, body: [String: Any]?) {
        act(h, phone, OfficeFixture.decide(id, choice, label: label, generatedAt: generatedAt))
    }

    static func answeredEvents(_ h: MobileHarness) -> [[String: Any]] {
        h.events.all().filter { $0.0 == "decision_answered" }.map(\.1)
    }

    @Test func answeredEventChoiceGoesThroughTheSecretScrub() throws {
        let decisions = Decisions()
        let scrub: (String) -> String = { $0.replacingOccurrences(of: "REGISTERED-SECRET", with: "[x]") }
        let (h, phone, _) = try Self.ready(decisions: decisions, scrub: scrub)
        try Self.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m", options: ["예", "use REGISTERED-SECRET"])])
        let result = Self.decide(h, phone, "q7Hk2m", "b", label: "use REGISTERED-SECRET")
        #expect(result.status == 200)
        // The CLI still gets the exact label; only the event text is scrubbed.
        #expect(decisions.runner.calls() == [[OfficeFixture.decisionCLI, "resolve", "--", "q7Hk2m", "use REGISTERED-SECRET"]])
        let choice = try #require(Self.answeredEvents(h).first?["choice"] as? String)
        #expect(!choice.contains("REGISTERED-SECRET"))
        #expect(choice.hasPrefix("use "))
    }

    @Test func answeredEventLabelIsCappedWithoutTruncatingTheCLIAnswer() throws {
        let decisions = Decisions()
        let (h, phone, _) = try Self.ready(decisions: decisions)
        let label = String(repeating: "가", count: 240)
        try Self.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m", options: [label])])
        let result = Self.decide(h, phone, "q7Hk2m", "a", label: String(label.prefix(30)))
        #expect(result.status == 200)
        #expect(decisions.runner.calls().first?.last == label)
        let choice = try #require(Self.answeredEvents(h).first?["choice"] as? String)
        #expect(choice.unicodeScalars.count == FloatMobileOffice.maxLabel)
    }

    @Test func decideRunsTheDecisionCLIWithAFixedArgv() throws {
        let decisions = Decisions()
        let (h, phone, _) = try Self.ready(decisions: decisions)
        try Self.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m")])
        let log = try #require(decisions.log)
        let before = try Data(contentsOf: log)
        let result = Self.decide(h, phone, "q7Hk2m", "b", label: "아니")
        #expect(result.status == 200)
        #expect(result.body?["ok"] as? Bool == true)
        #expect(decisions.runner.calls() == [[OfficeFixture.decisionCLI, "resolve", "--", "q7Hk2m", "아니"]])
        // The Mac never appends to the CLI's log itself.
        #expect(try Data(contentsOf: log) == before)
        // The old phone decision cards are not touched.
        #expect(h.inboxBytes == nil)
        let answered = Self.answeredEvents(h)
        #expect(answered.count == 1)
        #expect(Set(answered.first.map { Array($0.keys) } ?? []) == ["id", "source", "choice"])
        #expect(answered.first?["id"] as? String == "q7Hk2m")
        #expect(answered.first?["source"] as? String == "phone-3d")
        #expect(answered.first?["choice"] as? String == "아니")
        let event = try #require(Self.officeEvents(h).last)
        #expect(event["kind"] as? String == "decide")
        #expect(event["target"] as? String == "q7Hk2m")
        #expect(event["result"] as? String == "ok")
        #expect(!String(describing: h.events.all()).contains("CONTEXT-MARKER-TEXT"))
    }

    @Test func decideByLabelPassesTheLabel() throws {
        let decisions = Decisions()
        let (h, phone, _) = try Self.ready(decisions: decisions)
        try Self.writeLog(decisions, [OfficeFixture.addLine("lab3l1", options: ["지금 배포", "내일"])])
        #expect(Self.decide(h, phone, "lab3l1", "내일", label: "내일").body?["ok"] as? Bool == true)
        #expect(decisions.runner.calls() == [[OfficeFixture.decisionCLI, "resolve", "--", "lab3l1", "내일"]])
    }

    @Test func decideRefusals() throws {
        let decisions = Decisions()
        let (h, phone, _) = try Self.ready(decisions: decisions)
        try Self.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m"),
                                      OfficeFixture.addLine("dn0001"), OfficeFixture.resolveLine("dn0001"),
                                      OfficeFixture.addLine("free01", options: []),
                                      OfficeFixture.addLine("gap001", options: ["예", "", "아니"])])
        #expect(Self.errorCode(Self.decide(h, phone, "zz9999", "a", label: "예").body) == "not_found")
        // A prefix of a real id is not that id.
        #expect(Self.errorCode(Self.decide(h, phone, "q7Hk", "a", label: "예").body) == "not_found")
        #expect(Self.errorCode(Self.decide(h, phone, "dn0001", "b", label: "아니").body) == "not_found")
        #expect(Self.errorCode(Self.decide(h, phone, "q7Hk2m", "z", label: "예").body) == "invalid")
        #expect(Self.errorCode(Self.decide(h, phone, "free01", "a", label: "예").body) == "invalid")
        #expect(Self.errorCode(Self.decide(h, phone, "gap001", "b", label: "아니").body) == "invalid")
        #expect(decisions.runner.calls().isEmpty)
        #expect(Self.answeredEvents(h).isEmpty)
        #expect(Self.officeEvents(h).count == 6)
    }

    @Test func decideIDStartingWithADashIsInvalidAndNeverRuns() throws {
        let decisions = Decisions()
        let (h, phone, _) = try Self.ready(decisions: decisions)
        try Self.writeLog(decisions, [OfficeFixture.addLine("--help"), OfficeFixture.addLine("-h")])
        for id in ["--help", "-h"] {
            let result = Self.decide(h, phone, id, "a", label: "예")
            #expect(result.status == 400, "\(id)")
            #expect(Self.errorCode(result.body) == "invalid", "\(id)")
        }
        #expect(decisions.runner.calls().isEmpty)
        #expect(Self.answeredEvents(h).isEmpty)
        #expect(Self.officeEvents(h).allSatisfy { $0["result"] as? String == "invalid" })
    }

    @Test func decideToADoubleDashLabelIsInvalidAndNeverRuns() throws {
        let decisions = Decisions()
        let (h, phone, _) = try Self.ready(decisions: decisions)
        try Self.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m", options: ["--", "아니"])])
        #expect(Self.errorCode(Self.decide(h, phone, "q7Hk2m", "a", label: "--").body) == "invalid")
        #expect(decisions.runner.calls().isEmpty)
        #expect(Self.answeredEvents(h).isEmpty)
    }

    @Test func decideRunnerFailureIsFailed() throws {
        let decisions = Decisions()
        decisions.runner.status = 1
        let (h, phone, _) = try Self.ready(decisions: decisions)
        try Self.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m")])
        let result = Self.decide(h, phone, "q7Hk2m", "a", label: "예")
        #expect(result.body?["ok"] as? Bool == false)
        #expect(Self.errorCode(result.body) == "failed")
        #expect(decisions.runner.calls().count == 1)
        #expect(Self.answeredEvents(h).isEmpty)
        #expect(Self.officeEvents(h).last?["result"] as? String == "failed")
    }

    @Test func secondDecideAfterTheCLIResolvedIsNotFound() throws {
        let decisions = Decisions()
        let (h, phone, _) = try Self.ready(decisions: decisions)
        try Self.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m")])
        let log = try #require(decisions.log)
        decisions.runner.during = { argv in OfficeFixture.appendLine(log, OfficeFixture.resolveLine(fromArgv: argv)) }
        #expect(Self.decide(h, phone, "q7Hk2m", "a", label: "예").body?["ok"] as? Bool == true)
        #expect(Self.errorCode(Self.decide(h, phone, "q7Hk2m", "b", label: "아니").body) == "not_found")
        #expect(decisions.runner.calls().count == 1)
    }

    // MARK: stale (the office or label the phone's sheet showed no longer holds)

    // The sheet showed 「예」 but the log's option b is 「아니」 → 409 stale, the command never runs.
    @Test func decideWhoseLabelDiffersFromTheLogIsStaleAndNeverRuns() throws {
        let decisions = Decisions()
        let (h, phone, _) = try Self.ready(decisions: decisions)
        try Self.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m")])
        let result = Self.decide(h, phone, "q7Hk2m", "b", label: "예")
        #expect(result.status == 409)
        #expect(result.body?["ok"] as? Bool == false)
        #expect(Self.errorCode(result.body) == "stale")
        #expect(decisions.runner.calls().isEmpty)
        #expect(Self.answeredEvents(h).isEmpty)
        let event = try #require(Self.officeEvents(h).last)
        #expect(event["kind"] as? String == "decide")
        #expect(event["target"] as? String == "q7Hk2m")
        #expect(event["result"] as? String == "stale")
        // Neither label rides in any event.
        #expect(!String(describing: Self.officeEvents(h)).contains("예"))
    }

    // No decision command configured: decide, withdraw and note answer a fixed not_found; nothing runs.
    @Test func decisionActsWithoutAConfiguredCommandAreNotFound() throws {
        let decisions = Decisions()
        let (h, phone, _) = try Self.ready(decisions: decisions, cli: nil)
        try Self.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m")])
        let bodies: [[String: Any]] = [
            OfficeFixture.decide("q7Hk2m", "a", label: "예"),
            OfficeFixture.act("withdraw", ["id": "q7Hk2m"]),
            OfficeFixture.act("note", ["id": "q7Hk2m", "text": "내일 다시 보자"]),
        ]
        for body in bodies {
            let result = Self.act(h, phone, body)
            #expect(result.status == 404, "\(body["kind"] ?? "")")
            #expect(Self.errorCode(result.body) == "not_found", "\(body["kind"] ?? "")")
        }
        #expect(decisions.runner.calls().isEmpty)
        #expect(h.commands.calls().isEmpty)
        #expect(Self.answeredEvents(h).isEmpty)
        #expect(Self.officeEvents(h).map { $0["result"] as? String } == ["not_found", "not_found", "not_found"])
    }

    @Test func decisionCommandSettingHasNoDefault() throws {
        let defaults = try #require(UserDefaults(suiteName: "float-office-\(UUID().uuidString)"))
        #expect(FloatMobileOffice.decisionCLI(defaults) == nil)
        defaults.set("   ", forKey: FloatMobileOffice.decisionCLIKey)
        #expect(FloatMobileOffice.decisionCLI(defaults) == nil)
        defaults.set("bin/office-decide", forKey: FloatMobileOffice.decisionCLIKey)
        #expect(FloatMobileOffice.decisionCLI(defaults) == nil)
        defaults.set("/opt/example/bin/office-decide", forKey: FloatMobileOffice.decisionCLIKey)
        #expect(FloatMobileOffice.decisionCLI(defaults) == "/opt/example/bin/office-decide")
        #expect(FloatMobileOffice.decisionLog(defaults) == FloatMobileOffice.defaultDecisionLog)
        #expect(FloatMobileOffice.defaultDecisionLog.lastPathComponent == "office-decisions.jsonl")
    }

    @Test func decideWithTheMatchingLabelAndAFreshOfficeIsOk() throws {
        let decisions = Decisions()
        let (h, phone, _) = try Self.ready(decisions: decisions)
        try Self.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m")])
        let fresh = OfficeFixture.iso(OfficeFixture.clockStart.addingTimeInterval(-590))
        let result = Self.decide(h, phone, "q7Hk2m", "b", label: "아니", generatedAt: fresh)
        #expect(result.status == 200)
        #expect(result.body?["ok"] as? Bool == true)
        #expect(decisions.runner.calls() == [[OfficeFixture.decisionCLI, "resolve", "--", "q7Hk2m", "아니"]])
        #expect(Self.answeredEvents(h).count == 1)
    }

    // Acts without label or generatedAt never reach the pane, the to-do store or the decision command.
    @Test func actsWithoutLabelOrGeneratedAtAreInvalid() throws {
        let todos = Todos()
        let decisions = Decisions()
        let (h, phone, _) = try Self.ready(todos: todos, decisions: decisions)
        try Self.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m")])
        let bodies: [[String: Any]] = [
            OfficeFixture.decide("q7Hk2m", "a", label: nil),
            OfficeFixture.decide("q7Hk2m", "a", label: "예", generatedAt: nil),
            OfficeFixture.order("ls", generatedAt: nil),
            OfficeFixture.todo("Fix login", generatedAt: nil),
        ]
        for body in bodies {
            let result = Self.act(h, phone, body)
            #expect(result.status == 400, "\(body)")
            #expect(Self.errorCode(result.body) == "invalid", "\(body)")
        }
        #expect(h.commands.calls().isEmpty)
        #expect(todos.store?.todos.isEmpty ?? true)
        #expect(decisions.runner.calls().isEmpty)
        #expect(Self.answeredEvents(h).isEmpty)
        #expect(Self.officeEvents(h).allSatisfy { $0["result"] as? String == "invalid" })
    }

    // An office older than 10 minutes or more than a minute ahead is stale for every kind.
    @Test func actsFromAnOldOrFutureOfficeAreStaleAndDoNothing() throws {
        let todos = Todos()
        let decisions = Decisions()
        let (h, phone, _) = try Self.ready(todos: todos, decisions: decisions)
        try Self.writeLog(decisions, [OfficeFixture.addLine("q7Hk2m")])
        let now = h.clock.now
        for offset in [-601.0, 61] {
            let generatedAt = OfficeFixture.iso(now.addingTimeInterval(offset))
            let bodies: [[String: Any]] = [
                OfficeFixture.order("ls", generatedAt: generatedAt),
                OfficeFixture.todo("Fix login", generatedAt: generatedAt),
                OfficeFixture.decide("q7Hk2m", "a", label: "예", generatedAt: generatedAt),
            ]
            for body in bodies {
                let result = Self.act(h, phone, body)
                #expect(result.status == 409, "\(offset) \(body["kind"] ?? "")")
                #expect(Self.errorCode(result.body) == "stale", "\(offset) \(body["kind"] ?? "")")
            }
        }
        #expect(h.commands.calls().isEmpty)
        #expect(todos.store?.todos.isEmpty ?? true)
        #expect(decisions.runner.calls().isEmpty)
        #expect(Self.answeredEvents(h).isEmpty)
        let events = Self.officeEvents(h)
        #expect(events.count == 6)
        #expect(events.allSatisfy { $0["result"] as? String == "stale" })
        #expect(events.map { $0["target"] as? String } == [OfficeFixture.agentID, OfficeFixture.agentID, "q7Hk2m",
                                                            OfficeFixture.agentID, OfficeFixture.agentID, "q7Hk2m"])
    }

    // Freshness follows the server's clock, not office.json (rewritten every 30 s).
    @Test func freshnessFollowsTheServerClock() throws {
        let (h, phone, _) = try Self.ready()
        let built = OfficeFixture.iso(h.clock.now)
        #expect(Self.act(h, phone, OfficeFixture.order("first", generatedAt: built)).body?["ok"] as? Bool == true)
        h.clock.advance(600)
        #expect(Self.act(h, phone, OfficeFixture.order("still fresh", generatedAt: built)).body?["ok"] as? Bool == true)
        h.clock.advance(1)
        #expect(Self.errorCode(Self.act(h, phone, OfficeFixture.order("too old", generatedAt: built)).body) == "stale")
        #expect(h.commands.calls() == ["send:P1:first", "send:P1:still fresh"])
    }

    // MARK: rate limit

    @Test func twentyActsPerMinutePerDevice() throws {
        let (h, phone, _) = try Self.ready()
        for i in 0..<20 {
            #expect(Self.act(h, phone, OfficeFixture.order("step \(i)")).body?["ok"] as? Bool == true, "act \(i)")
        }
        let limited = Self.act(h, phone, OfficeFixture.order("step 20"))
        #expect(limited.body?["ok"] as? Bool == false)
        #expect(Self.errorCode(limited.body) == "rate_limited")
        #expect(h.commands.calls().count == 20)
        #expect(Self.officeEvents(h).last?["result"] as? String == "rate_limited")
        h.clock.advance(61)
        #expect(Self.act(h, phone, OfficeFixture.order("after a minute")).body?["ok"] as? Bool == true)
        #expect(h.commands.calls().count == 21)
    }

    @Test func refusedActsCountTowardTheLimit() throws {
        let (h, phone, _) = try Self.ready()
        for i in 0..<20 {
            let refused = Self.act(h, phone, ["kind": "shell", "payload": ["n": i]])
            #expect(Self.errorCode(refused.body) == "invalid", "act \(i)")
        }
        let limited = Self.act(h, phone, OfficeFixture.order("valid but over the limit"))
        #expect(limited.body?["ok"] as? Bool == false)
        #expect(Self.errorCode(limited.body) == "rate_limited")
        #expect(h.commands.calls().isEmpty)
        #expect(Self.officeEvents(h).count == 21)
        #expect(Self.officeEvents(h).last?["result"] as? String == "rate_limited")
    }
}
