import Foundation
import Testing
@testable import Ghostty

/// allowQuietRunning: with 5-7 busy panes a scheduled update never found an idle moment.
struct FloatQuietRunningTests {
    @Test func onlyARunningPaneWithNothingInFlightIsQuiet() {
        #expect(FloatQuietRunning.isQuiet(phase: .running, subagents: 0, noToolInFlight: true, laterChildren: 0))
        #expect(!FloatQuietRunning.isQuiet(phase: .running, subagents: 1, noToolInFlight: true, laterChildren: 0))
        #expect(!FloatQuietRunning.isQuiet(phase: .running, subagents: 0, noToolInFlight: false, laterChildren: 0))
        #expect(!FloatQuietRunning.isQuiet(phase: .running, subagents: 0, noToolInFlight: true, laterChildren: 1))
        // The owner's answer is pending: never cut.
        #expect(!FloatQuietRunning.isQuiet(phase: .question, subagents: 0, noToolInFlight: true, laterChildren: 0))
        #expect(!FloatQuietRunning.isQuiet(phase: nil, subagents: 0, noToolInFlight: true, laterChildren: 0))
    }

    @Test func noToolIsInFlightOnlyWithNoOpenCallAndAMarkFromThisSession() {
        let started: Int64 = 1_793_214_000
        let parse = FloatQuietRunning.Flight.parse
        #expect(parse("0 1793214100 1793214200\n") == .init(openCalls: 0, lastStart: 1_793_214_100))
        #expect(FloatQuietRunning.noToolInFlight(parse("0 1793214100 1793214200\n"), claudeStartSeconds: started))
        // Two parallel calls, one finished: still in flight.
        #expect(!FloatQuietRunning.noToolInFlight(parse("1 1793214100 1793214200\n"), claudeStartSeconds: started))
        // Last call started before this Claude: an old-hook session or a previous one, never proof.
        #expect(!FloatQuietRunning.noToolInFlight(parse("0 1793213000 1793214200\n"), claudeStartSeconds: started))
        #expect(!FloatQuietRunning.noToolInFlight(nil, claudeStartSeconds: started))
        #expect(parse("pre 1 Bash") == nil)
    }

    @Test func quietPanesStopBlockingOnlyWhenAllowedAndAfterTheWait() {
        let busy = ["aaaa", "BBBB"]
        let quiet: Set<String> = ["AAAA"]
        let wait = FloatQuietRunning.waitBeforeQuiet
        #expect(FloatQuietRunning.blocking(busy: busy, quiet: quiet, allowed: false, waited: wait) == busy)
        #expect(FloatQuietRunning.blocking(busy: busy, quiet: quiet, allowed: true, waited: wait - 1) == busy)
        #expect(FloatQuietRunning.blocking(busy: busy, quiet: quiet, allowed: true, waited: wait) == ["BBBB"])
    }

    private func process(_ pid: Int32, parent: Int32, startSeconds: Int64, zombie: Bool = false,
                         path: String = "/bin/x") -> FloatProcessCandidate {
        FloatProcessCandidate(pid: pid, parentPID: parent, args: .init(execPath: path, argv: [path], environment: []),
                              startTime: startSeconds * 1_000_000, isZombie: zombie)
    }

    /// Every running pane had Claude Code's own caffeinate (and sometimes a language server)
    /// started mid-session, so no pane was ever quiet and 880170cf6 waited out its two hours.
    @Test func claudesOwnHelpersDoNotCountAsLaterChildren() {
        let claudeStart: Int64 = 1_000 * 1_000_000
        let lsp = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/sourcekit-lsp"
        let helpers = [
            process(11, parent: 10, startSeconds: 2_000, path: "/usr/bin/caffeinate"),
            process(12, parent: 10, startSeconds: 2_000, path: lsp),
            process(13, parent: 12, startSeconds: 2_001, path: "/usr/bin/xcrun"),  // inside the helper's tree
            process(14, parent: 10, startSeconds: 2_000, path: "/opt/homebrew/bin/typescript-language-server"),
        ]
        #expect(FloatQuietRunning.laterChildren(claudePID: 10, claudeStart: claudeStart, candidates: helpers) == 0)
        let build = process(15, parent: 10, startSeconds: 2_000, path: "/usr/bin/xcodebuild")
        #expect(FloatQuietRunning.laterChildren(claudePID: 10, claudeStart: claudeStart, candidates: helpers + [build]) == 1)
    }

    @Test func onlyChildrenStartedAfterTheSessionStartUpCount() {
        let claudeStart: Int64 = 1_000 * 1_000_000
        let candidates = [
            process(11, parent: 10, startSeconds: 1_005),          // MCP server, started with the session
            process(12, parent: 10, startSeconds: 2_000),          // background shell from a Bash call
            process(13, parent: 12, startSeconds: 2_001),          // its build
            process(14, parent: 10, startSeconds: 2_100, zombie: true),
            process(20, parent: 1, startSeconds: 3_000),           // another pane's process
        ]
        #expect(FloatQuietRunning.laterChildren(claudePID: 10, claudeStart: claudeStart, candidates: candidates) == 2)
        #expect(FloatQuietRunning.laterChildren(claudePID: 10, claudeStart: claudeStart, candidates: Array(candidates.prefix(1))) == 0)
    }

    // MARK: Hook script flight marks

    private func run(_ home: URL, event: String, input: String) throws -> Int32 {
        let script = home.appendingPathComponent("hook.sh")
        try FloatClaudeBridge.hookScript.write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, event]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "FLOATTERM_PANE_ID": "Q-1"]
        let stdin = Pipe()
        process.standardInput = stdin
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func usage(_ home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/FloatTerm/usage")
    }

    private func read(_ home: URL, _ name: String) -> String? {
        try? String(contentsOf: usage(home).appendingPathComponent("Q-1.\(name)"), encoding: .utf8)
    }

    private func flight(_ home: URL) -> FloatQuietRunning.Flight? {
        FloatQuietRunning.Flight.parse(read(home, "toolflight"))
    }

    @Test func everyToolCallMarksItsFlightWithoutTouchingTheState() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("float-quiet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        #expect(try run(home, event: "UserPromptSubmit", input: "{}") == 0)
        #expect(read(home, "state")?.hasPrefix("running ") == true)

        let bash = #"{"tool_name":"Bash","tool_input":{"command":"ls"}}"#
        #expect(try run(home, event: "PreToolUse", input: bash) == 0)
        #expect(try run(home, event: "PreToolUse", input: #"{"tool_name":"mcp__floatterm-browser__note_set"}"#) == 0)
        #expect(flight(home)?.openCalls == 2)
        // An ordinary tool neither turns the pane into a question nor records a pending call.
        #expect(read(home, "state")?.hasPrefix("running ") == true)
        #expect(read(home, "tool") == nil)

        // Parallel calls: one finishing leaves the other in flight.
        #expect(try run(home, event: "PostToolUse", input: bash) == 0)
        #expect(flight(home)?.openCalls == 1)
        #expect(try run(home, event: "PostToolUseFailure", input: "{}") == 0)
        #expect(flight(home)?.openCalls == 0)
        #expect((flight(home)?.lastStart ?? 0) > 0)

        // AskUserQuestion keeps its old meaning: a question, with its call kept as a per-call record
        // (`<pane>.tools/<tool_use_id>.json`; the old per-pane `.tool` slot is gone).
        let ask = #"{"tool_name":"AskUserQuestion","tool_use_id":"toolu_ask1","tool_input":{}}"#
        #expect(try run(home, event: "PreToolUse", input: ask) == 0)
        #expect(read(home, "state")?.hasPrefix("question ") == true)
        #expect(read(home, "tool") == nil)
        #expect(read(home, "tools/toolu_ask1.json") != nil)

        #expect(flight(home)?.openCalls == 1)
        // The turn's end clears any open call.
        #expect(try run(home, event: "Stop", input: "{}") == 0)
        #expect(flight(home)?.openCalls == 0)
    }

    @Test func subagentCallsAreNeverRefused() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("float-quiet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: usage(home), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        // A leftover cap file from an older build no longer limits anything.
        try "0 3 0 0 1\n".write(to: usage(home).appendingPathComponent("Q-1.subcap"), atomically: true, encoding: .utf8)
        #expect(try run(home, event: "PreToolUse", input: #"{"tool_name":"Agent","tool_input":{"prompt":"x"}}"#) == 0)
        #expect(flight(home)?.openCalls == 1)
        #expect(try run(home, event: "PostToolUse", input: "{}") == 0)
        #expect(flight(home)?.openCalls == 0)
    }

    @Test func hooksRegisterOnePreToolUseForEveryTool() {
        let pre = FloatClaudeBridge.hookEvents.filter { $0.event == "PreToolUse" }
        #expect(pre.count == 1)
        #expect(pre.first?.matcher == "*")
    }
}
