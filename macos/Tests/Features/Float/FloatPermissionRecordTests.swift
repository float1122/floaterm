import Foundation
import Testing
@testable import Ghostty

/// M4 (audit 12/11): the pending-call record is kept per tool call (tool_use_id), so a subagent's
/// PreToolUse can no longer replace the call a dialog shows, and the controller or an app may approve
/// a dialog only when the screen shows one of the recorded calls exactly.
struct FloatPermissionRecordTests {
    private let paneID = "11111111-2222-3333-4444-555555555555"

    private func screen(title: String = "Bash command", _ lines: [String]) -> String {
        var rows = [String(repeating: "─", count: 60), " \(title)", ""]
        rows += lines.map { "   " + $0 }
        rows += ["", " Do you want to proceed?", " ❯ 1. Yes",
                 "   2. Yes, and don't ask again for this command",
                 "   3. No, and tell Claude what to do differently (esc)"]
        return rows.joined(separator: "\n")
    }

    private func prompt(title: String = "Bash command", _ lines: [String]) throws -> FloatPermissionPrompt {
        try #require(FloatPermissionPrompt.parse(screen(title: title, lines), paneID: paneID))
    }

    private func json(id: String?, tool: String = "Bash", input: [String: Any]) -> Data {
        var object: [String: Any] = ["hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": input]
        if let id { object["tool_use_id"] = id }
        return try! JSONSerialization.data(withJSONObject: object)
    }

    private func bash(_ id: String, _ command: String, _ description: String? = nil) -> FloatPromptAnswer.ToolRecord {
        var input: [String: Any] = ["command": command]
        if let description { input["description"] = description }
        return FloatPromptAnswer.toolRecord(json(id: id, input: input))!
    }

    private func records(_ list: [FloatPromptAnswer.ToolRecord], unreadable: Int = 0) -> FloatPromptAnswer.ToolRecords {
        FloatPromptAnswer.ToolRecords(records: list, unreadable: unreadable)
    }

    private func judge(_ p: FloatPermissionPrompt, _ r: FloatPromptAnswer.ToolRecords, by: FloatPromptAnswer.Answerer = .controller,
                       choice: Int = 1, cwd: String? = nil) -> String? {
        FloatPromptAnswer.answerRefusal(current: p, hash: p.hash, choice: choice, by: by, records: r, cwd: cwd, scrub: { $0 })
    }

    // MARK: Record parsing

    @Test func aRecordIsKeyedByItsToolUseID() throws {
        let record = try #require(FloatPromptAnswer.toolRecord(json(id: "toolu_01A", input: ["command": "npm test", "description": "Run"])))
        #expect(record.id == "toolu_01A")
        #expect(record.call == FloatPromptAnswer.ToolCall(name: "Bash", command: "npm test", description: "Run"))
        #expect(record.filePath == nil)
        let edit = try #require(FloatPromptAnswer.toolRecord(json(id: "toolu_02", tool: "Edit", input: ["file_path": "/p/a.swift"])))
        #expect(edit.filePath == "/p/a.swift")
        // No id, no name, or not JSON: not a record.
        #expect(FloatPromptAnswer.toolRecord(json(id: nil, input: ["command": "npm test"])) == nil)
        #expect(FloatPromptAnswer.toolRecord(Data(#"{"tool_use_id":"x"}"#.utf8)) == nil)
        #expect(FloatPromptAnswer.toolRecord(Data("nope".utf8)) == nil)
    }

    // MARK: A subagent call does not replace the main call

    @Test func aSubagentCallRecordedAfterTheMainCallDoesNotReplaceIt() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("float-records-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        try json(id: "toolu_main", input: ["command": "npm test", "description": "Run tests"])
            .write(to: dir.appendingPathComponent("toolu_main.json"))
        try json(id: "toolu_sub", input: ["command": "ls", "description": "List"])
            .write(to: dir.appendingPathComponent("toolu_sub.json"))
        let loaded = FloatPromptAnswer.toolRecords(in: dir, now: Date())
        #expect(Set(loaded.records.map(\.id)) == ["toolu_main", "toolu_sub"])
        #expect(loaded.unreadable == 0)
        // The dialog shows the main call: it still matches, the later subagent call does not.
        let p = try prompt(["npm test", "Run tests"])
        #expect(FloatPromptAnswer.matchingRecords(p, records: loaded.records, cwd: nil).map(\.id) == ["toolu_main"])
        #expect(judge(p, loaded) == nil)
        // Old records (over 10 minutes) and leftover temp files are not read; a cut file counts as unreadable.
        let old = dir.appendingPathComponent("toolu_old.json")
        try json(id: "toolu_old", input: ["command": "rm -rf build"]).write(to: old)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-700)], ofItemAtPath: old.path)
        try Data("{\"tool_use_id\":\"toolu_cut\",\"tool_na".utf8).write(to: dir.appendingPathComponent("toolu_cut.json"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("toolu_tmp.tmp"))
        let again = FloatPromptAnswer.toolRecords(in: dir, now: Date())
        #expect(!again.records.contains { $0.id == "toolu_old" })
        #expect(again.unreadable == 1)
        // A missing folder is no records.
        #expect(FloatPromptAnswer.toolRecords(in: dir.appendingPathComponent("none"), now: Date()).records.isEmpty)
    }

    @Test func theHookKeepsEveryCallByItsIDAndNoLongerAPerPaneSlot() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("floatterm-tests-\(UUID().uuidString)/home")
        let usage = home.appendingPathComponent("Library/Application Support/FloatTerm/usage")
        try fm.createDirectory(at: usage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home.deletingLastPathComponent()) }
        let script = home.appendingPathComponent("hook.sh")
        try FloatClaudeBridge.hookScript.write(to: script, atomically: true, encoding: .utf8)
        func run(_ input: Data) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [script.path, "PreToolUse"]
            process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "FLOATTERM_PANE_ID": "S-1"]
            let stdin = Pipe()
            process.standardInput = stdin
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            try process.run()
            stdin.fileHandleForWriting.write(input)
            try stdin.fileHandleForWriting.close()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
        // The main call, then a subagent's call in the same Claude process.
        try run(json(id: "toolu_main", input: ["command": "npm test", "description": "Run tests"]))
        try run(json(id: "toolu_sub", input: ["command": "ls", "description": "List"]))
        let dir = usage.appendingPathComponent("S-1.tools")
        let loaded = FloatPromptAnswer.toolRecords(in: dir, now: Date())
        #expect(Set(loaded.records.map(\.id)) == ["toolu_main", "toolu_sub"])
        #expect(!fm.fileExists(atPath: usage.appendingPathComponent("S-1.tool").path))
        // A call with an id the hook cannot use as a file name, or none, is not recorded.
        try run(json(id: "../x", input: ["command": "id"]))
        try run(json(id: nil, input: ["command": "id"]))
        #expect(FloatPromptAnswer.toolRecords(in: dir, now: Date()).records.count == 2)
        // Bounded: only the newest records stay.
        for n in 0..<(FloatPromptAnswer.maxToolRecords + 4) {
            try run(json(id: "toolu_n\(n)", input: ["command": "echo \(n)"]))
        }
        let files = try fm.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".json") }
        #expect(files.count <= FloatPromptAnswer.maxToolRecords)
        #expect(files.contains("toolu_n\(FloatPromptAnswer.maxToolRecords + 3).json"))
    }

    // MARK: Matching the screen against the records

    @Test func aScreenCommandEqualToARecordedCallIsAllowed() throws {
        let main = bash("toolu_main", "npm test", "Run tests")
        let sub = bash("toolu_sub", "ls -la", "List")
        #expect(judge(try prompt(["npm test", "Run tests"]), records([main, sub])) == nil)
        // The subagent's own dialog matches its own record.
        #expect(judge(try prompt(["ls -la", "List"]), records([main, sub])) == nil)
        // A command the screen wrapped, at a space or inside a word, and a multi-line command.
        let long = bash("toolu_long", "grep -n someRatherLongPatternName a.swift b.swift", "Search")
        #expect(judge(try prompt(["grep -n someRatherLongPatternName", "a.swift b.swift", "Search"]), records([long])) == nil)
        #expect(judge(try prompt(["grep -n someRatherLongPatt", "ernName a.swift b.swift", "Search"]), records([long])) == nil)
        let two = bash("toolu_two", "npm ci\nnpm test", "Install and test")
        #expect(judge(try prompt(["npm ci", "npm test", "Install and test"]), records([two])) == nil)
        // A file dialog: the path on screen, relative to the pane's folder, is the recorded file_path.
        let proj = NSHomeDirectory() + "/float-test-proj"
        let edit = try #require(FloatPromptAnswer.toolRecord(json(id: "toolu_e", tool: "Edit",
                                                                      input: ["file_path": proj + "/src/a.swift", "old_string": "a", "new_string": "b"])))
        #expect(judge(try prompt(title: "Edit file", ["src/a.swift"]), records([edit]), cwd: proj) == nil)
        #expect(judge(try prompt(title: "Edit file", [proj + "/src/a.swift"]), records([edit]), cwd: proj) == nil)
    }

    @Test func aScreenCommandThatDiffersFromEveryRecordIsRefused() throws {
        let main = bash("toolu_main", "npm test", "Run tests")
        let mismatch = FloatPromptAnswer.recordMismatchRefusal
        // Extra text on the screen, on the same line or on its own line.
        #expect(judge(try prompt(["npm test; rm -rf build", "Run tests"]), records([main])) == mismatch)
        #expect(judge(try prompt(["npm test", "rm -rf build", "Run tests"]), records([main])) == mismatch)
        // A truncated screen command: the record is longer than what shows.
        let long = bash("toolu_long", "npm test && git push origin main", "Test and push")
        #expect(judge(try prompt(["npm test && git", "Test and push"]), records([long])) == mismatch)
        // Spacing inside a word differs: not the same command.
        #expect(judge(try prompt(["np m test", "Run tests"]), records([main])) == mismatch)
        // Another description, or a record for another tool.
        #expect(judge(try prompt(["npm test", "Something else"]), records([main])) == mismatch)
        let read = try #require(FloatPromptAnswer.toolRecord(json(id: "toolu_r", tool: "Read", input: ["file_path": "/x"])))
        #expect(judge(try prompt(["npm test", "Run tests"]), records([read])) == mismatch)
        // A file dialog for another file.
        let proj = NSHomeDirectory() + "/float-test-proj"
        let edit = try #require(FloatPromptAnswer.toolRecord(json(id: "toolu_e", tool: "Edit", input: ["file_path": proj + "/src/a.swift"])))
        #expect(judge(try prompt(title: "Edit file", ["src/b.swift"]), records([edit]), cwd: proj) == mismatch)
        // A dialog kind with no matcher (no command or file to compare): refused.
        #expect(judge(try prompt(title: "Tool use", ["server - do_it(x: 1) (MCP)"]), records([main])) == mismatch)
    }

    @Test func noRecordIsRefused() throws {
        let p = try prompt(["npm test", "Run tests"])
        #expect(judge(p, records([])) == FloatPromptAnswer.recordMismatchRefusal)
        #expect(judge(p, records([]), by: .app) == FloatPromptAnswer.recordMismatchRefusal)
        // The owner answers from the screen itself, and a denial never needs a record.
        #expect(judge(p, records([]), by: .owner) == nil)
        #expect(judge(p, records([]), choice: 3) == nil)
        // An unreadable recent record (cut at 64 KB) may be the call on screen: owner-only.
        let main = bash("toolu_main", "npm test", "Run tests")
        #expect(judge(p, records([main], unreadable: 1))?.contains("도구 입력 확인 불가") == true)
        // Dialog checks still come first.
        #expect(FloatPromptAnswer.answerRefusal(current: p, hash: "other", choice: 1, by: .controller,
                                                records: records([main]), cwd: nil, scrub: { $0 })?.contains("바뀌었") == true)
    }

    @Test func theMatchedRecordIsWhatThePolicyReads() throws {
        // Two recorded calls fit the same screen (a forged split of command and description):
        // every match is judged and any refusal wins.
        let p = try prompt(["npm test", "git push --force"])
        let honest = bash("toolu_a", "npm test\ngit push --force", nil)
        let forged = bash("toolu_b", "npm test", "git push --force")
        #expect(Set(FloatPromptAnswer.matchingRecords(p, records: [honest, forged], cwd: nil).map(\.id)) == ["toolu_a", "toolu_b"])
        #expect(judge(p, records([honest, forged]))?.contains("강제 푸시") == true)
        // A matched record's input is read by the owner-only rules (an edit's new content).
        let proj = NSHomeDirectory() + "/float-test-proj"
        let edit = try #require(FloatPromptAnswer.toolRecord(json(id: "toolu_e", tool: "Edit",
                                                                      input: ["file_path": proj + "/src/a.sh", "new_string": "sudo rm x"])))
        #expect(judge(try prompt(title: "Edit file", ["src/a.sh"]), records([edit]), cwd: proj)?.contains("키·권한") == true)
    }
}
