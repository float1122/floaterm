import Foundation
import Testing
@testable import Ghostty

struct FloatAltEngineTests {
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

    @Test func altEnginePreNoticeSanitized() {
        let text = FloatPreNotice.text(.altEngine, at: Date(), name: "Free\n\"harness\"\\\u{001B}", why: "10")
        #expect(text.contains("Tokens low (10% left"))
        #expect(text.contains("Ask the owner/controller"))
        #expect(!text.contains("\n"))
        #expect(!text.contains("\""))
        #expect(!text.contains("\\"))
        #expect(!text.contains("\u{001B}"))
    }
}
