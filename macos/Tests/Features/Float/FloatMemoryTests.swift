import Foundation
import Testing
@testable import Ghostty

private func scratch(_ name: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("floatterm-mem-tests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent(name)
}

/// Mirrors float/mem/roles.json rules on a small table (the bundled file is copied after xcodebuild).
private let roleJSON = """
{"roles": [
 {"key": "controller", "label": "컨트롤러", "aliases": ["컨트롤러"], "session_patterns": ["^control-room(-[0-9a-z]+)?$"], "cwd_patterns": ["/control-room(/|$)"]},
 {"key": "appa", "label": "앱A", "aliases": ["앱A"], "session_patterns": ["^appa-main(-[0-9a-z]+)?$", "^앱A 지표 조사$"], "cwd_patterns": ["/appa-main(/|$)", "/appa-(?!academy)[a-z0-9-]+(/|$)"]},
 {"key": "appb", "label": "앱B", "aliases": ["앱B"], "session_patterns": [], "cwd_patterns": []},
 {"key": "appe", "label": "앱E공부", "aliases": [], "session_patterns": [], "cwd_patterns": ["/appa-academy[a-z0-9-]*(/|$)"]},
 {"key": "owner", "label": "오너", "aliases": ["오너"], "session_patterns": [], "cwd_patterns": []}
]}
"""

private func table() throws -> FloatMemoryRoleTable {
    try JSONDecoder().decode(FloatMemoryRoleTable.self, from: Data(roleJSON.utf8))
}

@Suite struct FloatMemoryTests {
    @Test func presetIsTheScopeAndNewPresetsGetOne() throws {
        let url = scratch("scopes.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"presets": {"앱B": "appb", "앱E공부": "appe", "bad": "Owner!", "x": "owner"}}"#.utf8).write(to: url)
        var scopes = FloatMemoryScopes.load(url)
        #expect(scopes.presets == ["앱B": "appb", "앱E공부": "appe"])
        let existing = scopes.ensure("앱B")
        #expect(existing.key == "appb" && !existing.changed)
        let added = scopes.ensure("sideproj")
        #expect(added.key == "sideproj" && added.changed)
        let hashed = scopes.ensure("새 프리셋")
        #expect(hashed.key == "p8e656d72dc")   // same rule as the CLI (roles.scope_key_for)
        #expect(scopes.label("sideproj") == "sideproj")
        try scopes.save(to: url)
        #expect(FloatMemoryScopes.load(url) == scopes)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func scopeKeyRule() {
        #expect(FloatMemoryScopes.key(forPreset: "sideproj", taken: []) == "sideproj")
        #expect(FloatMemoryScopes.key(forPreset: "Float IDE 2", taken: []) == "floatide2")
        #expect(FloatMemoryScopes.key(forPreset: "sideproj", taken: ["sideproj"]).hasPrefix("p"))
        #expect(FloatMemoryScopes.key(forPreset: "owner", taken: []).hasPrefix("p"))
    }

    @Test func fallbackTableForPanesWithoutPreset() throws {
        let roles = try table()
        #expect(roles.resolve(sessionName: nil, cwd: "/Users/x/appa-main/api") == "appa")
    }

    @Test func volatileSessionNamesMapToFixedRoles() throws {
        let roles = try table()
        for name in ["control-room-54", "control-room-f6", "control-room-d3"] {
            #expect(roles.resolve(sessionName: name, cwd: nil) == "controller")
        }
        #expect(roles.resolve(sessionName: "appa-main-c2", cwd: nil) == "appa")
        #expect(roles.resolve(sessionName: "앱A세션", cwd: nil) == "appa")
        #expect(roles.resolve(sessionName: nil, cwd: "/Users/x/appa-academy-r4") == "appe")
        #expect(roles.label("appb") == "앱B")
    }

    @Test func aPaneIsNeverTheOwner() throws {
        let roles = try table()
        #expect(roles.resolve(sessionName: "오너", cwd: nil) == nil)
        #expect(roles.resolve(sessionName: "random", cwd: "/tmp") == nil)
    }

    @Test func peerTextCarriesRoleLabels() {
        #expect(FloatMemoryText.peer(fromLabel: "컨트롤러", toLabel: "앱B", text: "배포해") == "[컨트롤러 → 앱B] 배포해")
    }

    @Test func todoLinesUseOwnerChannelOnlyForOwnerTodos() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        var todo = FloatTodoRules.make(id: "T1", title: "환율 고치기", detail: "쿠폰", assignee: .controller,
                                       source: nil, by: .owner, now: now)
        todo.ownerReply = "그대로 가"
        let line = FloatMemoryText.todoLine(todo, assignee: "컨트롤러")
        #expect(line["source"] as? String == "todo:T1")
        #expect(line["from"] as? String == "owner")
        #expect(line["channel"] as? String == "todo-owner")
        #expect(line["replace_source"] as? Bool == true)
        #expect((line["text"] as? String)?.contains("오너 답: 그대로 가") == true)
        let byController = FloatTodoRules.make(id: "T2", title: "x", assignee: .controller, source: nil, by: .controller, now: now)
        let other = FloatMemoryText.todoLine(byController, assignee: "컨트롤러")
        #expect(other["from"] as? String == "controller")
        #expect(other["channel"] == nil)
        // Only a rewritten title or detail asks mem to delete the old rows.
        #expect(other["purge_previous"] == nil)
        let edited = FloatMemoryText.todoLine(byController, assignee: "컨트롤러", textEdited: true)
        #expect(edited["purge_previous"] as? Bool == true)
        var renamed = byController
        renamed.title = "y"
        var moved = byController
        moved.status = .done
        #expect(FloatMemoryText.todoText(renamed) != FloatMemoryText.todoText(byController))
        #expect(FloatMemoryText.todoText(moved) == FloatMemoryText.todoText(byController))
    }

    @Test func todoSignatureChangesOnlyWithContent() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let a = FloatTodoRules.make(id: "T", title: "a", assignee: .controller, source: nil, by: .owner, now: now)
        var b = a
        b.updatedAt = now.addingTimeInterval(60)
        #expect(FloatMemoryText.todoSignature(a) == FloatMemoryText.todoSignature(b))
        b.status = .done
        #expect(FloatMemoryText.todoSignature(a) != FloatMemoryText.todoSignature(b))
    }

    @Test func onlyClaudeTranscriptsAreFed() {
        let home = "/Users/x"
        #expect(FloatMemoryText.isTranscriptPath("/Users/x/.claude/projects/-Users-x-appa/abc.jsonl", home: home))
        #expect(FloatMemoryText.isTranscriptPath("/Users/x/.claude-profiles/a3/projects/-Users-x-appa/a.jsonl", home: home))
        #expect(!FloatMemoryText.isTranscriptPath("/etc/passwd", home: home))
        #expect(!FloatMemoryText.isTranscriptPath("/tmp/projects/a.jsonl", home: home))          // other folder
        #expect(!FloatMemoryText.isTranscriptPath("/Users/x/notes/projects/a.jsonl", home: home))
        #expect(!FloatMemoryText.isTranscriptPath("/Users/x/.claude/projects/../secrets/a.jsonl", home: home))  // ../ bypass
        #expect(!FloatMemoryText.isTranscriptPath("/Users/x/.claude-profiles/projects/a.jsonl", home: home))
        #expect(!FloatMemoryText.isTranscriptPath("relative/projects/a.jsonl", home: home))
        #expect(FloatMemoryText.isSafe("8F2A-11", FloatMemoryText.paneIDPattern))
        #expect(!FloatMemoryText.isSafe("../x", FloatMemoryText.paneIDPattern))
        #expect(!FloatMemoryText.isSafe("In ta", FloatMemoryText.roleKeyPattern))
    }

    @Test func onlyThePanesOwnTranscriptCountsAsOwner() {
        let home = "/Users/x"
        let mine = "/Users/x/.claude/projects/-Users-x-appa/mine.jsonl"
        let other = "/Users/x/.claude/projects/-Users-x-appb/other.jsonl"
        #expect(FloatMemoryText.turnFeed(path: mine, paneTranscript: mine, home: home) == .owner)
        #expect(FloatMemoryText.turnFeed(path: other, paneTranscript: mine, home: home) == .untrusted)  // another pane's
        #expect(FloatMemoryText.turnFeed(path: mine, paneTranscript: nil, home: home) == .untrusted)
        #expect(FloatMemoryText.turnFeed(path: "/tmp/projects/x.jsonl", paneTranscript: "/tmp/projects/x.jsonl", home: home) == .reject)
        #expect(FloatMemoryText.turnFeed(path: "/Users/x/.claude/projects/../x.jsonl", paneTranscript: mine, home: home) == .reject)
    }

    @Test func statusLineCarriesTranscriptPath() throws {
        let json = #"{"session_id": "s1", "transcript_path": "/Users/x/.claude/projects/p/s1.jsonl"}"#
        let status = try #require(FloatClaudeStatus.parse(Data(json.utf8), paneID: "P", updatedAt: Date()))
        #expect(status.transcriptPath == "/Users/x/.claude/projects/p/s1.jsonl")
    }

    @Test func hookMergeKeepsOtherHooksAndIsIdempotent() {
        let foreign: [String: Any] = ["Stop": [["hooks": [["type": "command", "command": "/usr/local/bin/other Stop"]]]]]
        let installed = FloatMemoryBridge.adding(to: FloatMemoryBridge.removing(from: foreign))
        #expect(!FloatMemoryBridge.hooksNeedInstall(installed))
        #expect((installed["Stop"] as? [[String: Any]])?.count == 2)
        let again = FloatMemoryBridge.adding(to: FloatMemoryBridge.removing(from: installed))
        #expect((again["Stop"] as? [[String: Any]])?.count == 2)
        #expect((again["SessionStart"] as? [[String: Any]])?.count == 1)
        let removed = FloatMemoryBridge.removing(from: again)
        #expect((removed["Stop"] as? [[String: Any]])?.count == 1)
        #expect(removed["SessionStart"] == nil)
        #expect(FloatMemoryBridge.hooksNeedInstall(removed))
    }

    @Test func memoryHookDoesNotTouchStatusBridgeHooks() {
        let status = FloatClaudeBridge.addingOurHooks(to: [:])
        let both = FloatMemoryBridge.adding(to: status)
        let onlyStatus = FloatMemoryBridge.removing(from: both)
        #expect(!FloatClaudeBridge.hooksNeedUpgrade(onlyStatus))
        let onlyMemory = FloatClaudeBridge.removingOurHooks(from: both)
        #expect(!FloatMemoryBridge.hooksNeedInstall(onlyMemory))
    }

    @Test func hookScriptIsSilentOutsidePanesAndNeverPrintsOnStop() {
        let script = FloatMemoryBridge.hookScript
        #expect(script.hasPrefix("#!/bin/sh"))
        #expect(script.contains(#"case "$id" in ""|*[!A-Za-z0-9-]*) cat >/dev/null; exit 0 ;; esac"#))
        #expect(script.contains("recall --scope \"$role\" --usage \"$usage\" 2>/dev/null"))   // count comes from the owner config
        #expect(script.contains("topic --hook-json --scope \"$role\" --usage \"$usage\" 2>/dev/null"))
        #expect(script.contains(#"usage="$HOME/Library/Application Support/FloatTerm/usage/$id.json""#))
        #expect(!script.contains("--k "))
        #expect(script.contains("feed-transcript") == false)   // only FloatTerm feeds turns (owner token)
        #expect(script.hasSuffix("exit 0\n"))
    }

    @Test func autoMemoryFlagIsAFilePresence() throws {
        let flag = scratch("auto-memory-off")
        try FileManager.default.createDirectory(at: flag.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(!FloatAutoMemory.isOff(flag: flag))
        try Data().write(to: flag)
        #expect(FloatAutoMemory.isOff(flag: flag))
    }

    @Test func ownerTokenIsPrivateAndStable() throws {
        let url = scratch("owner.token")
        try FloatMemory.ensureOwnerToken(at: url)
        let first = FloatMemory.ownerToken(at: url)
        try FloatMemory.ensureOwnerToken(at: url)
        #expect(FloatMemory.ownerToken(at: url) == first)
        #expect(first?.count == 64)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func cliEnvironmentHasNoPaneIdentity() {
        let env = FloatMemoryCLI.environment(token: nil)
        #expect(env["FLOATTERM_PANE_ID"] == nil)
        #expect(env["MEM_OWNER_TOKEN"] == nil)
        #expect(FloatMemoryCLI.environment(token: "abc")["MEM_OWNER_TOKEN"] == "abc")
    }

    @Test func privateWritesAre0600() throws {
        let url = scratch("panes/P1")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FloatMemory.writePrivately("appa\n", to: url)
        try FloatMemory.writePrivately("appb\n", to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == "appb\n")
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func ownerConfigDefaultsAndBounds() throws {
        let url = scratch("config.json")
        #expect(FloatMemoryConfig.load(url) == FloatMemoryConfig.ownerDefaults)
        #expect(FloatMemoryConfig.ownerDefaults.recallK == 20 && FloatMemoryConfig.ownerDefaults.bundleWindowSec == 180)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"recall_k": 7, "bundle_window_sec": 99999}"#.utf8).write(to: url)
        let loaded = FloatMemoryConfig.load(url)
        #expect(loaded.recallK == 7 && loaded.bundleWindowSec == 180)
        #expect(loaded.contextTotalPct == 0)   // an older config.json without the key: off
        #expect(loaded.arguments == ["config", "--recall-k", "7", "--bundle-window", "180", "--context-total-pct", "0"])
    }

    @Test func contextTotalPercentRoundTrips() throws {
        let url = scratch("config.json")
        #expect(FloatMemoryConfig.ownerDefaults.contextTotalPct == 0)
        #expect(FloatMemoryConfig.contextTotalRange == 0...95)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"recall_k": 20, "bundle_window_sec": 180, "context_total_pct": 40}"#.utf8).write(to: url)
        let loaded = FloatMemoryConfig.load(url)
        #expect(loaded.contextTotalPct == 40)
        #expect(Array(loaded.arguments.suffix(2)) == ["--context-total-pct", "40"])
        try Data(#"{"context_total_pct": 96}"#.utf8).write(to: url)
        #expect(FloatMemoryConfig.load(url).contextTotalPct == 0)   // out of range: off
    }

    @Test func hookWithoutUsageIsNotCurrent() throws {
        let root = scratch("bridge")
        let location = FloatClaudeBridge.Location(settingsURL: root.appendingPathComponent("claude/settings.json"),
                                                  supportDirectory: root.appendingPathComponent("support"))
        try FileManager.default.createDirectory(at: location.settingsURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FloatMemoryBridge.install(at: location)
        #expect(FloatMemoryBridge.isCurrent(at: location))
        // The hook from before the context total: recall/topic without --usage.
        let old = FloatMemoryBridge.hookScript
            .replacingOccurrences(of: #" --usage "$usage""#, with: "")
        #expect(old != FloatMemoryBridge.hookScript)
        try old.write(to: FloatMemoryBridge.hookScriptURL(at: location), atomically: true, encoding: .utf8)
        #expect(!FloatMemoryBridge.isCurrent(at: location))
        try FloatMemoryBridge.install(at: location)
        #expect(FloatMemoryBridge.isCurrent(at: location))
    }

    @Test func searchArgumentsAndRowParsing() throws {
        let args = FloatMemoryModel.searchArguments(query: " 환율 ", scope: "appa", fromRole: "", kind: "rule", all: true)
        #expect(args == ["search", "환율", "--scope", "appa", "--kind", "rule", "--all", "--k", "200", "--json"])
        let json = #"[{"id": 3, "ts": "2026-10-16T01:00:00+09:00", "scope": "appa", "kind": "rule", "source": "tg:1", "text": "요약(최종): a\n[오너] a", "tags": ["환율/2", "경로_slash_x"], "from_role": "owner", "to_role": "controller", "superseded_by": null}, {"bad": 1}]"#
        let rows = FloatMemoryRow.parse(Data(json.utf8))
        #expect(rows.count == 1)
        #expect(rows[0].tags == ["환율", "경로_slash_x"])
        #expect(rows[0].headline == "요약(최종): a")
        #expect(rows[0].isSuperseded == false)
    }
}

struct FloatRecallInjectionTests {
    /// Runs the real hook script with a fake home and a fake `mem` that echoes its arguments.
    private func runHook(recallOn: Bool, avatarHint: String? = nil, input stdin: String = "{}", lists: [String] = []) throws -> String {
        try runHookLogged(recallOn: recallOn, avatarHint: avatarHint, input: stdin, lists: lists).output
    }

    /// Also returns what each `mem` call got: its arguments and its stdin, one line per call.
    private func runHookLogged(event: String = "SessionStart", recallOn: Bool, avatarHint: String? = nil,
                               input stdin: String = "{}", lists: [String] = []) throws -> (output: String, calls: String) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("recall-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent("Library/Application Support/FloatTerm/mem")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("panes"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let pane = "AAAA-1111"
        try Data("appa\n".utf8).write(to: dir.appendingPathComponent("panes/\(pane)"))
        let cli = dir.appendingPathComponent("bin/mem")
        try Data("""
        import os, sys
        print('MEM ' + ' '.join(sys.argv[1:3]))
        with open(os.path.join(os.environ['HOME'], 'mem-calls.log'), 'a') as f:
            f.write(' '.join(sys.argv[1:]) + ' <<' + sys.stdin.read() + '\\n')

        """.utf8).write(to: cli)
        if recallOn { try FloatRecallInjection.set(true, flag: dir.appendingPathComponent("recall-on")) }
        if let avatarHint { try Data(avatarHint.utf8).write(to: dir.deletingLastPathComponent().appendingPathComponent("avatar-hint")) }
        if !lists.isEmpty {
            let folder = home.appendingPathComponent(".config/floaterm/lists", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in lists { try Data("{}".utf8).write(to: folder.appendingPathComponent(name)) }
        }
        let script = home.appendingPathComponent("hook.sh")
        try FloatMemoryBridge.hookScript.write(to: script, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, event]
        process.environment = ["HOME": home.path, "FLOATTERM_PANE_ID": pane, "PATH": "/usr/bin:/bin"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(Data(stdin.utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        let out = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let calls = (try? String(contentsOf: home.appendingPathComponent("mem-calls.log"), encoding: .utf8)) ?? ""
        return (out, calls)
    }

    @Test func recallAndTopicGetThePanesStatusLineAndTheHookInput() throws {
        let usage = "Library/Application Support/FloatTerm/usage/AAAA-1111.json"
        let start = try runHookLogged(recallOn: true, input: #"{"session_id":"S1","source":"resume"}"#).calls
        let recall = start.split(separator: "\n").first { $0.hasPrefix("recall ") }.map(String.init) ?? ""
        #expect(recall.contains("--usage ") && recall.contains(usage))
        #expect(recall.hasSuffix(#"<<{"session_id":"S1","source":"resume"}"#))
        // Memo slots (note render) run with or without room left: no --usage there.
        #expect(start.split(separator: "\n").contains { $0.hasPrefix("note render") && !$0.contains("--usage") })
        let prompt = try runHookLogged(event: "UserPromptSubmit", recallOn: true,
                                       input: #"{"session_id":"S1","prompt":"배포 어떻게 됐어?"}"#).calls
        #expect(prompt.hasPrefix("topic --hook-json --scope appa --usage "))
        #expect(prompt.contains(usage) && prompt.contains(#"<<{"session_id":"S1","prompt":"배포 어떻게 됐어?"}"#))
    }

    @Test func sessionStartSkipsRecallByDefaultButKeepsNotesAndSaysHowToSearch() throws {
        let out = try runHook(recallOn: false)
        #expect(!out.contains("MEM recall"))
        #expect(out.contains("MEM note render"))
        #expect(out.contains("[기억] 자동 주입은 꺼져 있어"))
        #expect(out.contains("search \"키워드\" --scope appa"))
    }

    @Test func sessionStartNamesTheAutoListsOnly() throws {
        #expect(!(try runHook(recallOn: false)).contains("[목록]"))
        let out = try runHook(recallOn: false, lists: ["accounts.json", "demo-hosts.json", "jobs.json", "panes.json",
                                                       "Bad Name.json", ".tmp.json.x", "notes.txt"])
        // panes and accounts are controller-only, so the card does not offer them.
        #expect(out.contains("[목록] 쓸 수 있는 목록: demo-hosts, jobs. 직접 조사하기 전에 list_get 먼저"))
        #expect(!out.contains("accounts") && !out.contains("panes"))
        #expect(!(try runHook(recallOn: false, lists: ["panes.json", "accounts.json"])).contains("[목록]"))
        #expect(!out.contains("Bad Name") && !out.contains("notes"))
    }

    @Test func avatarNoticeOnlyForTheControllerWhenItsModelChanged() throws {
        // Not the controller: silent.
        #expect(!(try runHook(recallOn: false, avatarHint: "BBBB-2222\nmodel-a\n", input: #"{"model":"model-b"}"#)).contains("[아바타]"))
        // Controller, same model: silent.
        #expect(!(try runHook(recallOn: false, avatarHint: "aaaa-1111\nmodel-a\n", input: #"{"model":"model-a"}"#)).contains("[아바타]"))
        // Controller, new model: names both.
        let changed = try runHook(recallOn: false, avatarHint: "AAAA-1111\nmodel-a\n", input: #"{"model": {"id": "model-b", "display_name": "B"}}"#)
        #expect(changed.contains("[아바타] 모델이 바뀌었어 (model-a → model-b)"))
        // Controller, no generation yet.
        #expect(try runHook(recallOn: false, avatarHint: "AAAA-1111\n\n").contains("[아바타] 아직 네 아바타가 없어"))
        // Controller, model unknown: a softer hint naming the latest.
        #expect(try runHook(recallOn: false, avatarHint: "AAAA-1111\nmodel-a\n").contains("최신 세대는 model-a"))
        // No hint file at all: silent.
        #expect(!(try runHook(recallOn: false)).contains("[아바타]"))
        // A practice stage above the latest generation (third line): the controller is asked for a new one.
        let staged = try runHook(recallOn: false, avatarHint: "AAAA-1111\nmodel-a\n2 익힘\n", input: #"{"model":"model-a"}"#)
        #expect(staged.contains("[아바타] 수행 단계가 올랐어 (2 익힘)"))
        #expect(staged.contains("practice_summary"))
        #expect(!(try runHook(recallOn: false, avatarHint: "BBBB-2222\nmodel-a\n2 익힘\n")).contains("[아바타]"))
    }

    @Test func recallComesBackWhenTheFlagIsOn() throws {
        let out = try runHook(recallOn: true)
        #expect(out.contains("MEM recall"))
        #expect(out.contains("MEM note render"))
        #expect(!out.contains("자동 주입은 꺼져"))
    }

    @Test func theFlagIsAFileThatComesAndGoes() throws {
        let flag = FileManager.default.temporaryDirectory.appendingPathComponent("recall-\(UUID().uuidString)/recall-on")
        defer { try? FileManager.default.removeItem(at: flag.deletingLastPathComponent()) }
        #expect(!FloatRecallInjection.isOn(flag: flag))
        try FloatRecallInjection.set(true, flag: flag)
        #expect(FloatRecallInjection.isOn(flag: flag))
        try FloatRecallInjection.set(false, flag: flag)
        #expect(!FloatRecallInjection.isOn(flag: flag))
        try FloatRecallInjection.set(false, flag: flag)
    }
}
