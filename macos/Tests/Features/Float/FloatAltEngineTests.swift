import Foundation
import Testing
@testable import Ghostty

struct FloatAltEngineTests {
    private final class MemoryPins: FloatListPinStore {
        var state: FloatListPinState?

        func load() -> FloatListPinState? { state }
        func save(_ state: FloatListPinState) { self.state = state }
    }

    private var engine: FloatAltEngine.Engine {
        .init(name: "Free harness", summary: "Alternate coding CLI", howTo: "Start: ./start.sh <repo>", enabled: true)
    }

    @Test func configRoundTripMissingAndPermissions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = directory.appendingPathComponent("alt-engines.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(FloatAltEngine.load(from: file).isEmpty)
        try FloatAltEngine.save([engine], to: file)
        #expect(FloatAltEngine.load(from: file) == [engine])
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        try FloatAltEngine.save([], to: file)
        #expect(FloatAltEngine.load(from: file).isEmpty)
        let rewritten = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((rewritten[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func legacyConfigAndArgvRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = directory.appendingPathComponent("alt-engines.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"engines":[{"name":"Echo","summary":"","howTo":"","enabled":true}]}"#.utf8).write(to: file)
        var decoded = try #require(try FloatAltEngine.loadChecked(from: file).first)
        #expect(decoded.attachArgv == nil)
        #expect(decoded.jobArgv == nil)
        #expect(decoded.verifyArgv == nil)
        decoded.attachArgv = ["/bin/echo", "{folder}"]
        decoded.jobArgv = ["/bin/echo", "{ticket}", "--folder={folder}"]
        decoded.verifyArgv = ["/bin/echo", "{folder}", "{ticket}"]
        try FloatAltEngine.save([decoded], to: file)
        #expect(try FloatAltEngine.loadChecked(from: file) == [decoded])
    }

    @Test func enabledChangesPinnedCommandContent() throws {
        var disabled = engine
        disabled.enabled = false
        let content = try FloatAltEngine.commandContent([disabled])
        #expect(content.contains(#""enabled":false"#))
        #expect(try FloatAltEngine.commandContent([engine]) != content)
    }

    @Test func verifyArgvChangesPinnedCommandContent() throws {
        var configured = engine
        configured.verifyArgv = ["/bin/echo", "{ticket}"]
        let content = try FloatAltEngine.commandContent([configured])
        #expect(content.contains(#""verifyArgv":["/bin/echo","{ticket}"]"#))
        #expect(try FloatAltEngine.commandContent([engine]) != content)
        configured.verifyArgv = ["/bin/echo", "{folder}"]
        #expect(try FloatAltEngine.commandContent([configured]) != content)
    }

    @Test func argvPlaceholdersPreserveElements() throws {
        let rendered = try FloatAltEngine.renderArgv(
            ["/bin/echo", "{folder}", "--cwd={folder}", "{ticket}", "--id={ticket}", "{unknown}", ""],
            folder: "/tmp/a b/{ticket}", ticket: "T 42")
        #expect(rendered == ["/bin/echo", "/tmp/a b/{ticket}", "--cwd=/tmp/a b/{ticket}",
                             "T 42", "--id=T 42", "{unknown}", ""])
        #expect(try FloatAltEngine.renderArgv(["/bin/echo", "{ticket}"], folder: "/tmp") == ["/bin/echo", "{ticket}"])
    }

    @Test(arguments: ["bin/echo", "/bin/floaterm-missing-engine-test", "/bin"])
    func invalidExecutableIsRefused(_ executable: String) {
        #expect(throws: FloatAltEngine.ConfigError.invalidExecutable) {
            try FloatAltEngine.renderArgv([executable, "{folder}"], folder: "/tmp")
        }
    }

    @Test func commandPinRejectsChangesAndKeepsOneQuestionOpen() throws {
        let store = MemoryPins()
        var questions: [[String]] = []
        var answer: ((FloatListGuard.Confirmation) -> Void)?
        let pin = FloatAltEngine.makeCommandPin(store: store) { _, commands, reply in
            questions.append(commands)
            answer = reply
        }
        var configured = engine
        configured.attachArgv = ["/bin/echo", "{folder}"]
        configured.jobArgv = ["/bin/echo", "{ticket}"]
        configured.statusCommand = "/bin/echo ready"
        #expect(throws: FloatAltEngine.ConfigError.unconfirmed) {
            try FloatAltEngine.requireConfirmation([configured], pin: pin)
        }
        #expect(FloatAltEngine.ConfigError.unconfirmed.localizedDescription ==
                "alt_engine_unconfirmed: 엔진 설정이 바뀌었어. 설정 ▸ 대체 엔진에서 확인해줘")
        #expect(throws: FloatAltEngine.ConfigError.unconfirmed) {
            try FloatAltEngine.requireConfirmation([configured], pin: pin)
        }
        #expect(questions == [[
            #"{"attachArgv":["/bin/echo","{folder}"],"enabled":true,"jobArgv":["/bin/echo","{ticket}"],"name":"Free harness","statusCommand":"/bin/echo ready"}"#,
        ]])
        let approve = try #require(answer)
        approve(.approved)
        try FloatAltEngine.requireConfirmation([configured], pin: pin)
        configured.summary = "New summary"
        configured.howTo = "New instructions"
        try FloatAltEngine.requireConfirmation([configured], pin: pin)
        configured.attachArgv = ["/bin/echo", "--cwd={folder}"]
        #expect(throws: FloatAltEngine.ConfigError.unconfirmed) {
            try FloatAltEngine.requireConfirmation([configured], pin: pin)
        }
        #expect(questions.count == 2)
    }

    @Test func configuredStatusRequiresPin() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = directory.appendingPathComponent("alt-engines.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        var configured = engine
        configured.statusCommand = "/bin/echo ready"
        try FloatAltEngine.save([configured], to: file)
        let pin = FloatAltEngine.makeCommandPin(store: MemoryPins()) { _, _, _ in }
        #expect(throws: FloatAltEngine.ConfigError.unconfirmed) {
            try FloatAltEngine.configuredInfo(from: file, status: true, pin: pin) { _ in
                Issue.record("Unconfirmed status command ran")
                return ""
            }
        }
        pin.pin(try FloatAltEngine.commandContent([configured]))
        let text = try FloatAltEngine.configuredInfo(from: file, status: true, pin: pin) { command in
            #expect(command == "/bin/echo ready")
            return "ready"
        }
        #expect(text.contains(#""status":"ready""#))
    }

    @Test func symlinkConfigIsRefusedEvenWhenItsContentsArePinned() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = directory.appendingPathComponent("alt-engines.json")
        let destination = directory.appendingPathComponent("config.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        var configured = engine
        configured.statusCommand = "/bin/echo ready"
        try FloatAltEngine.save([configured], to: destination)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: destination)
        let pin = FloatAltEngine.makeCommandPin(store: MemoryPins()) { _, _, _ in }
        pin.pin(try FloatAltEngine.commandContent([configured]))
        #expect(throws: FloatAltEngine.ConfigError.unsafeFile) {
            try FloatAltEngine.configuredInfo(from: file, status: true, pin: pin) { _ in
                Issue.record("Status command ran from a symlink")
                return ""
            }
        }
    }

    @Test func invalidEntriesSkippedIndividually() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let good = try JSONSerialization.jsonObject(with: JSONEncoder().encode(engine))
        let entries: [Any] = [good, ["name": "", "summary": "", "howTo": "", "enabled": true],
                              ["name": String(repeating: "a", count: 41), "summary": "", "howTo": "", "enabled": true],
                              ["name": "bad", "enabled": "yes"], "invalid"]
        try JSONSerialization.data(withJSONObject: ["engines": entries]).write(to: file)
        #expect(FloatAltEngine.load(from: file) == [engine])
        var invalid = engine
        invalid.summary = String(repeating: "a", count: 121)
        #expect(!invalid.isValid)
        invalid = engine
        invalid.howTo = String(repeating: "a", count: 601)
        #expect(!invalid.isValid)
        invalid = engine
        invalid.statusCommand = String(repeating: "a", count: 201)
        #expect(!invalid.isValid)
    }

    @Test func instructionsSilentOrOneLine() {
        let original = "Existing instructions"
        #expect(original + FloatAltEngine.instructions(engines: []) == original)
        var disabled = engine
        disabled.enabled = false
        #expect(FloatAltEngine.instructions(engines: [disabled]).isEmpty)
        var multiline = engine
        multiline.summary = "first\nsecond"
        let instructions = FloatAltEngine.instructions(engines: [multiline])
        #expect(instructions.split(separator: "\n").count == 1)
        #expect(instructions.contains("alt_engine_info"))
        #expect(instructions.contains("ask the owner/controller before switching"))
    }

    @Test func mcpWiresInstructionsAndTool() throws {
        let source = try String(contentsOf: FloatTestSource.url("float/mcp/main.swift"), encoding: .utf8)
        #expect(source.contains("+ FloatAltEngine.instructions(engines: FloatAltEngine.load())"))
        #expect(source.contains("\"name\": \"alt_engine_info\""))
        #expect(source.contains("alt_engine_suggested"))
    }

    @Test func shouldAskQuotaAndWindows() {
        let now = Date(timeIntervalSince1970: 100_000)
        let reset = now.addingTimeInterval(3600)
        func ask(_ remaining: Int?, _ others: [Int?], engines: Bool = true,
                 previous: FloatAltEngine.Suggestion? = nil, nextReset: Date? = nil) -> Bool {
            FloatAltEngine.shouldAsk(remaining: remaining, others: others, hasEngines: engines,
                                     reset: nextReset ?? reset, previous: previous, now: now)
        }
        #expect(ask(10, [0, 10, nil]))
        #expect(!ask(10, [11, nil]))
        #expect(!ask(11, [0]))
        #expect(!ask(nil, [0]))
        #expect(!ask(0, [], engines: false))
        let previous = FloatAltEngine.Suggestion(reset: reset, sentAt: now.addingTimeInterval(-60))
        #expect(!ask(0, [], previous: previous))
        // Evaluate before #expect: its nested-initializer expansion can discard the Bool result.
        let sameWindowShouldAsk = ask(0, [], previous: .init(reset: reset, sentAt: now.addingTimeInterval(-20_000)))
        #expect(!sameWindowShouldAsk)
        #expect(ask(0, [], previous: previous, nextReset: reset.addingTimeInterval(18_000)))
        let unknown = FloatAltEngine.Suggestion(reset: nil, sentAt: now.addingTimeInterval(-60))
        #expect(!FloatAltEngine.shouldAsk(remaining: 0, others: [], hasEngines: true,
                                         reset: nil, previous: unknown, now: now))
        #expect(FloatAltEngine.shouldAsk(remaining: 0, others: [], hasEngines: true,
                                        reset: nil, previous: unknown, now: now.addingTimeInterval(18_000)))
    }

    @Test func infoOnlyEnabledAndStatusOptIn() throws {
        var configured = engine
        configured.statusCommand = "configured-command"
        var disabled = configured
        disabled.enabled = false
        let plain = FloatAltEngine.info(engines: [configured, disabled]) { _ in
            Issue.record("Status must be opt-in")
            return ""
        }
        let object = try #require(try JSONSerialization.jsonObject(with: Data(plain.utf8)) as? [String: [[String: String]]])
        #expect(object["engines"]?.count == 1)
        #expect(object["engines"]?.first?["howTo"] == engine.howTo)
        #expect(object["engines"]?.first?["status"] == nil)
        let status = FloatAltEngine.info(engines: [configured], status: true) { command in
            #expect(command == "configured-command")
            return "ready"
        }
        #expect(status.contains("ready"))
    }

    @Test func statusTruncatedAndRedacted() {
        let output = FloatAltEngine.statusOutput(command: "i=0; while [ $i -lt 50 ]; do echo line-$i; i=$((i+1)); done; printf secret-value") {
            FloatMobileText.redact($0, scrub: { $0.replacingOccurrences(of: "secret-value", with: FloatRedact.mask) }).text
        }
        #expect(!output.contains("secret-value"))
        #expect(output.contains(FloatMobileText.mask))
        #expect(!output.contains("line-0\n"))
        #expect(output.split(separator: "\n").count <= 20)
        let unicode = FloatAltEngine.boundedOutput(String(repeating: "가", count: 5000))
        #expect(unicode.utf8.count <= 4096)
        #expect(!unicode.contains("�"))
        let large = FloatAltEngine.statusOutput(command: "printf '%05000d' 0")
        #expect(large.utf8.count <= 4096)
    }

    @Test func statusTimeoutDoesNotWaitForChild() {
        let start = Date()
        let output = FloatAltEngine.statusOutput(command: "sleep 30; echo should-not-run", timeout: 0.1)
        #expect(output.contains("timed out"))
        #expect(!output.contains("should-not-run"))
        #expect(Date().timeIntervalSince(start) < 3)
    }

    @Test func statusTimeoutKillsReparentedDescendant() throws {
        let output = FloatAltEngine.statusOutput(
            command: "(/bin/sleep 30 & echo $!); /bin/sleep 30", timeout: 1)
        #expect(output.contains("timed out"))
        let pid = try #require(output.split(whereSeparator: \.isNewline).last.flatMap { Int32($0) })
        #expect(pid > 1)
        guard pid > 1 else { return }
        defer { if Self.alive(pid) { kill(pid, SIGKILL) } }
        for _ in 0..<100 where Self.alive(pid) { Thread.sleep(forTimeInterval: 0.02) }
        #expect(!Self.alive(pid))
    }

    @Test func altEnginePreNoticeSanitized() {
        let text = FloatPreNotice.text(.altEngine, at: Date(), name: "Free\n\"harness\"\\\u{001B}", why: "10")
        #expect(text.contains("Tokens low (10% left"))
        #expect(text.contains("Ask the owner/controller"))
        #expect(!text.contains("\n"))
        #expect(!text.contains("\""))
        #expect(!text.contains("\\"))
        #expect(!text.contains("\u{001B}"))
    }

    /// A timed-out status command dies with all its children (proc_listchildpids returns a count, not bytes).
    @Test func terminateTreeKillsEveryChild() throws {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "sleep 60 & sleep 60 & sleep 60 & sleep 60 & wait"]
        try shell.run()
        var children: [Int32] = []
        for _ in 0..<200 where children.count < 4 {
            Thread.sleep(forTimeInterval: 0.02)
            children = FloatProcessTable.children(of: shell.processIdentifier).map(\.pid)
        }
        #expect(children.count == 4)
        defer { for pid in children { kill(pid, SIGKILL) } }
        FloatAltEngine.terminateTree(shell.processIdentifier) { shell.isRunning }
        shell.waitUntilExit()
        for _ in 0..<100 where children.contains(where: { Self.alive($0) }) { Thread.sleep(forTimeInterval: 0.02) }
        #expect(children.filter { Self.alive($0) }.isEmpty)
    }

    @Test func terminateTreeRechecksTheRootBeforeKillingIt() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
        }
        var checks = 0
        FloatAltEngine.terminateTree(child.processIdentifier) {
            checks += 1
            return checks == 1
        }
        #expect(checks == 2)
        #expect(Self.alive(child.processIdentifier))
    }

    /// Running and not a zombie (a killed orphan waits for launchd to reap it).
    private static func alive(_ pid: Int32) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-o", "stat=", "-p", String(pid)]
        let out = Pipe()
        ps.standardOutput = out
        try? ps.run()
        ps.waitUntilExit()
        let stat = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return !stat.isEmpty && !stat.hasPrefix("Z")
    }
}
