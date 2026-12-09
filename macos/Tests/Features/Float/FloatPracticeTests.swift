import CryptoKit
import Foundation
import Testing
@testable import Ghostty

// Practice records (stage 3b). Fake data only (`worker-a`, `commit:deadbee`); every file lives in a temp folder.

enum FakePractice {
    static func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("practice-test-\(UUID().uuidString)", isDirectory: true)
    }

    static func store(_ dir: URL = folder(), config: FloatPracticeConfig = FloatPracticeConfig(), now: @escaping () -> Date = { Date(timeIntervalSince1970: 1_800_000_000) },
                      scrub: @escaping (String) -> String = { $0 }) -> FloatPracticeStore {
        FloatPracticeStore(directory: dir.appendingPathComponent("practice", isDirectory: true), config: config, now: now, scrub: scrub)
    }

    static func draft(_ kind: FloatPracticeKind = .done, _ title: String = "made a thing", _ evidence: [(String, String)],
                      session: String = "worker-a") -> FloatPracticeDraft {
        FloatPracticeDraft(kind: kind, title: title, evidence: evidence.map { .init(type: $0.0, ref: $0.1) }, session: session)
    }

    /// Evidence `n` as a fake commit SHA (7+ hex).
    static func sha(_ n: Int) -> String { String(format: "dee%05x", n) }

    /// Checks that accept every well-formed ref.
    static let acceptAll = FloatPracticeTools.Checks(todo: { $0 }, commit: { $0 }, mem: { $0 })
}

struct FloatPracticeStoreTests {
    @Test func titlesAreMaskedBeforeTheyReachTheFile() throws {
        let fakeSecret = "fake-filled-value-7781"
        let store = FakePractice.store(scrub: { $0.replacingOccurrences(of: fakeSecret, with: "[REDACTED]") })
        let title = "used \(fakeSecret) and API_TOKEN=abcd1234efgh5678 in the run"
        _ = try store.add(FakePractice.draft(.done, title, [("commit", "deadbee")]), origin: .collector).get()
        let raw = try String(contentsOf: store.file("worker-a"), encoding: .utf8)
        #expect(!raw.contains(fakeSecret))
        #expect(!raw.contains("abcd1234efgh5678"))
        #expect(raw.contains("[REDACTED]"))
        let dirMode = try FileManager.default.attributesOfItem(atPath: store.directory.path)[.posixPermissions] as? Int
        let fileMode = try FileManager.default.attributesOfItem(atPath: store.file("worker-a").path)[.posixPermissions] as? Int
        #expect(dirMode == 0o700)
        #expect(fileMode == 0o600)
        // A newline in the title does not split the line.
        _ = try store.add(FakePractice.draft(.insight, "line one\nline two", [("mem", "12")]), origin: .collector).get()
        #expect(store.records("worker-a").count == 2)
        #expect(store.records("worker-a").last?.title == "line one line two")
    }

    @Test func titleLongerThan120IsRefused() {
        let store = FakePractice.store()
        let long = String(repeating: "가", count: 121)
        if case .success = store.add(FakePractice.draft(.done, long, [("commit", "deadbee")]), origin: .collector) {
            Issue.record("121-character title stored")
        }
        if case .failure = store.add(FakePractice.draft(.done, String(repeating: "가", count: 120), [("commit", "deadbee")]), origin: .collector) {
            Issue.record("120-character title refused")
        }
    }

    @Test func recordsWithoutEvidenceAreRefused() {
        let store = FakePractice.store()
        for kind in FloatPracticeKind.allCases {
            if case .success = store.add(FakePractice.draft(kind, "no proof", []), origin: .collector) { Issue.record("\(kind) without evidence stored") }
        }
        if case .success = store.add(FakePractice.draft(.done, "bad ref", [("commit", "xyz")]), origin: .collector) { Issue.record("bad ref stored") }
        if case .success = store.add(FakePractice.draft(.done, "bad type", [("url", "x")]), origin: .collector) { Issue.record("bad type stored") }
        #expect(!FileManager.default.fileExists(atPath: store.file("worker-a").path))
    }

    @Test func dedupeOnTypeAndRefWithOneDonePerEvidence() throws {
        let store = FakePractice.store()
        let first = FakePractice.draft(.done, "first", [("todo", "AB12CD34-0000"), ("commit", "deadbee")])
        guard case .added = try store.add(first, origin: .collector).get() else { Issue.record("first not added"); return }
        // The same evidence collected again: no new line.
        #expect(try store.add(first, origin: .collector).get() == .duplicate)
        // A different done sharing one ref (the commit): still one done per evidence ref.
        #expect(try store.add(FakePractice.draft(.done, "other", [("commit", "DEADBEE")]), origin: .collector).get() == .duplicate)
        // Same evidence, another kind: allowed.
        guard case .added = try store.add(FakePractice.draft(.insight, "learned", [("commit", "deadbee")]), origin: .collector).get() else {
            Issue.record("other kind refused"); return
        }
        let lines = try String(contentsOf: store.file("worker-a"), encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
        // practice_add gets the reason.
        if case .success = store.add(first, origin: .tool) { Issue.record("duplicate tool add accepted") }
    }

    @Test func dailyCapsRefuseTheSixthInsightAndTheTwentyFirstAdd() throws {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = FakePractice.store(now: { clock })
        for n in 0..<5 {
            _ = try FloatPracticeTools.add(args: ["kind": "insight", "title": "i\(n)", "evidence": [["type": "mem", "ref": "\(n + 1)"]]],
                                           role: "worker-a", store: store, checks: FakePractice.acceptAll).get()
        }
        let sixth = FloatPracticeTools.add(args: ["kind": "insight", "title": "i6", "evidence": [["type": "mem", "ref": "99"]]],
                                           role: "worker-a", store: store, checks: FakePractice.acceptAll)
        guard case .failure(let insightProblem) = sixth else { Issue.record("6th insight accepted"); return }
        #expect(insightProblem.message.contains("insight"))
        for n in 0..<15 {
            _ = try FloatPracticeTools.add(args: ["kind": "done", "title": "d\(n)", "evidence": [["type": "commit", "ref": FakePractice.sha(n)]]],
                                           role: "worker-a", store: store, checks: FakePractice.acceptAll).get()
        }
        let twentyFirst = FloatPracticeTools.add(args: ["kind": "done", "title": "d21", "evidence": [["type": "commit", "ref": FakePractice.sha(500)]]],
                                                 role: "worker-a", store: store, checks: FakePractice.acceptAll)
        guard case .failure(let totalProblem) = twentyFirst else { Issue.record("21st add accepted"); return }
        #expect(totalProblem.message.contains("20"))
        // Collectors are not capped.
        guard case .added = try store.add(FakePractice.draft(.done, "collected", [("commit", FakePractice.sha(600))]), origin: .collector).get() else {
            Issue.record("collector capped"); return
        }
        // Another role has its own count; the next day starts again.
        _ = try FloatPracticeTools.add(args: ["kind": "insight", "title": "b", "evidence": [["type": "mem", "ref": "1"]]],
                                       role: "worker-b", store: store, checks: FakePractice.acceptAll).get()
        clock = clock.addingTimeInterval(86_400)
        _ = try FloatPracticeTools.add(args: ["kind": "insight", "title": "next day", "evidence": [["type": "mem", "ref": "77"]]],
                                       role: "worker-a", store: store, checks: FakePractice.acceptAll).get()
    }

    @Test func practiceAddVerifiesEveryRefAndWritesOnlyTheCallersRole() throws {
        let store = FakePractice.store()
        let checks = FloatPracticeTools.Checks(
            todo: { FloatPracticeTools.todoID($0, in: ["AB12CD34-1111-2222-3333-444455556666"]) },
            commit: { $0.lowercased().hasPrefix("deadbee") ? "deadbeef00000000000000000000000000000000" : nil },
            mem: { $0 == "42" ? $0 : nil })
        func add(_ evidence: [[String: String]], role: String? = "worker-a") -> Result<(record: FloatPracticeRecord, stageUp: Int?), FloatPracticeProblem> {
            FloatPracticeTools.add(args: ["kind": "done", "title": "t", "evidence": evidence], role: role, store: store, checks: checks)
        }
        // Fake refs.
        if case .success = add([["type": "todo", "ref": "ffffffff"]]) { Issue.record("unknown to-do accepted") }
        if case .success = add([["type": "commit", "ref": "1234abc"]]) { Issue.record("unknown commit accepted") }
        if case .success = add([["type": "mem", "ref": "41"]]) { Issue.record("unknown memory accepted") }
        if case .success = add([["type": "reward", "ref": "r1"]]) { Issue.record("reward ref accepted from a session") }
        // One good ref with one fake ref: refused as a whole.
        if case .success = add([["type": "mem", "ref": "42"], ["type": "commit", "ref": "1234abc"]]) { Issue.record("mixed accepted") }
        // No role: refused.
        if case .success = add([["type": "mem", "ref": "42"]], role: nil) { Issue.record("role-less accepted") }
        #expect(!FileManager.default.fileExists(atPath: store.file("worker-a").path))
        // Good refs are stored in their full form.
        let record = try add([["type": "todo", "ref": "ab12cd34"], ["type": "commit", "ref": "deadbee"]]).get().record
        #expect(record.session == "worker-a")
        #expect(record.evidence == [.init(type: "todo", ref: "AB12CD34-1111-2222-3333-444455556666"),
                                    .init(type: "commit", ref: "deadbeef00000000000000000000000000000000")])
        #expect(FloatPracticeRules.isValidID(record.id))
    }

    @Test func todoPrefixMustBeUniqueAndEightLong() {
        let ids = ["AB12CD34-AAAA", "AB12CD34-BBBB", "EF56AB78-CCCC"]
        #expect(FloatPracticeTools.todoID("ab12cd34", in: ids) == nil)
        #expect(FloatPracticeTools.todoID("ef56ab78", in: ids) == "EF56AB78-CCCC")
        #expect(FloatPracticeTools.todoID("ef56ab7", in: ids) == nil)
        #expect(FloatPracticeTools.todoID("ab12cd34-bbbb", in: ids) == "AB12CD34-BBBB")
    }
}

struct FloatPracticeStageTests {
    private func records(_ n: Int, kind: FloatPracticeKind = .done) -> [FloatPracticeRecord] {
        (0..<n).map { i in
            let evidence = [FloatPracticeEvidence(type: "commit", ref: FakePractice.sha(i))]
            return FloatPracticeRecord(id: FloatPracticeRules.recordID(session: "w", kind: kind, evidence: evidence), ts: Date(), kind: kind,
                                       title: "r", evidence: evidence, session: "w")
        }
    }

    @Test func stageBoundaries() {
        let t = FloatPracticeRules.defaultThresholds
        #expect(t == [0, 20, 80, 250, 600])
        let cases: [(Int, Int)] = [(0, 1), (19, 1), (20, 2), (79, 2), (80, 3), (249, 3), (250, 4), (599, 4), (600, 5), (5000, 5)]
        for (score, stage) in cases {
            #expect(FloatPracticeRules.stage(score: score, thresholds: t) == stage, "score \(score)")
        }
        #expect(FloatPracticeRules.remaining(score: 19, stage: 1, thresholds: t) == 1)
        #expect(FloatPracticeRules.remaining(score: 20, stage: 2, thresholds: t) == 60)
        #expect(FloatPracticeRules.remaining(score: 700, stage: 5, thresholds: t) == nil)
        #expect(FloatPracticeRules.stageName(1) == "입문")
        #expect(FloatPracticeRules.stageName(5) == "두루")
    }

    @Test func fixedMistakesCountUnfixedDoNot() {
        let shared = FloatPracticeEvidence(type: "mem", ref: "10")
        let other = FloatPracticeEvidence(type: "mem", ref: "11")
        func r(_ kind: FloatPracticeKind, _ e: FloatPracticeEvidence) -> FloatPracticeRecord {
            FloatPracticeRecord(id: FloatPracticeRules.recordID(session: "w", kind: kind, evidence: [e]), ts: Date(), kind: kind,
                                title: "x", evidence: [e], session: "w")
        }
        #expect(FloatPracticeRules.score([r(.mistake, shared)]) == 0)
        #expect(FloatPracticeRules.score([r(.mistake, shared), r(.fix, shared)]) == 2)
        #expect(FloatPracticeRules.score([r(.mistake, shared), r(.fix, other)]) == 1)
        #expect(FloatPracticeRules.score(records(3) + records(2, kind: .insight)) == 5)
    }

    @Test func storeRaisesStageAtTwentyAndNeverDrops() throws {
        let store = FakePractice.store()
        for i in 0..<19 {
            guard case .added(_, let up) = try store.add(FakePractice.draft(.done, "d", [("commit", FakePractice.sha(i))]), origin: .collector).get() else {
                Issue.record("not added"); return
            }
            #expect(up == nil)
        }
        #expect(store.status("worker-a").stage == 1)
        #expect(store.status("worker-a").nextAt == 1)
        guard case .added(_, let up) = try store.add(FakePractice.draft(.done, "d", [("commit", FakePractice.sha(19))]), origin: .collector).get() else {
            Issue.record("20th not added"); return
        }
        #expect(up == 2)
        #expect(store.status("worker-a").stage == 2)
        #expect(store.status("worker-a").stageName == "익힘")
        #expect(store.status("worker-a").nextAt == 60)
        // An unfixed mistake changes nothing.
        guard case .added(_, let none) = try store.add(FakePractice.draft(.mistake, "m", [("mem", "5")]), origin: .collector).get() else {
            Issue.record("mistake not added"); return
        }
        #expect(none == nil)
        // The records file is lost: the stage stays at the highest reached.
        try FileManager.default.removeItem(at: store.file("worker-a"))
        #expect(store.status("worker-a").stage == 2)
        #expect(store.highestStage("worker-a") == 2)
        let fresh = FloatPracticeStore(directory: store.directory, config: FloatPracticeConfig(), now: store.now, scrub: { $0 })
        #expect(fresh.status("worker-a").stage == 2)
        #expect(fresh.status("worker-b").stage == 1)
    }

    @Test func thresholdsComeFromTheConfigFile() throws {
        let dir = FakePractice.folder()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("practice.json")
        try Data(#"{"thresholds":[0,2,4,6,8],"dailyInsight":1,"dailyTotal":3,"repos":["/tmp/x","relative"]}"#.utf8).write(to: file)
        let config = FloatPracticeConfig.load(from: file)
        #expect(config.thresholds == [0, 2, 4, 6, 8])
        #expect(config.dailyInsight == 1 && config.dailyTotal == 3)
        #expect(config.repos == ["/tmp/x"])
        try Data(#"{"thresholds":[5,2]}"#.utf8).write(to: file)
        #expect(FloatPracticeConfig.load(from: file).thresholds == FloatPracticeRules.defaultThresholds)
    }

    @Test func hintThirdLineOnlyWhenTheStageIsAboveTheLatestGeneration() {
        #expect(FloatPracticeHint.pending(controllerStage: 1, latestAvatarStage: nil) == nil)
        #expect(FloatPracticeHint.pending(controllerStage: 2, latestAvatarStage: nil)?.stage == 2)
        #expect(FloatPracticeHint.pending(controllerStage: 3, latestAvatarStage: 3) == nil)
        #expect(FloatPracticeHint.pending(controllerStage: 3, latestAvatarStage: 2)?.name == "다짐")
        #expect(FloatAvatarStore.hintText(controllerPaneID: "P", latestModelID: "m", practiceStage: (3, "다짐")) == "P\nm\n3 다짐\n")
        #expect(FloatAvatarStore.hintText(controllerPaneID: "P", latestModelID: "m") == "P\nm\n")
    }
}

struct FloatPracticeCollectorTests {
    /// A private (700) folder with one script.
    private func folder() throws -> URL {
        let dir = FakePractice.folder().appendingPathComponent("practice.d", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        return dir
    }

    @discardableResult
    private func script(_ dir: URL, _ name: String, _ body: String, mode: mode_t = 0o700) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
        chmod(url.path, mode)
        return url
    }

    private static let goodLine = #"{"kind":"done","title":"shipped the parser","evidence":[{"type":"commit","ref":"deadbee"}],"session":"worker-a"}"#

    @Test func aSafeCollectorRunsAndBadLinesAreDropped() throws {
        let dir = try folder()
        try script(dir, "example", """
        echo '\(Self.goodLine)'
        echo 'not json'
        echo '{"kind":"done","title":"no evidence","evidence":[],"session":"worker-a"}'
        echo '{"kind":"boast","title":"x","evidence":[{"type":"mem","ref":"1"}],"session":"worker-a"}'
        echo '{"kind":"done","title":"x","evidence":[{"type":"mem","ref":"1"}],"session":"../etc"}'
        echo '{"kind":"done","title":"x","evidence":[{"type":"mem","ref":"1"}],"session":"worker-a","extra":1}'
        """)
        let store = FakePractice.store()
        let summary = FloatPracticeCollector.collect(folder: dir, builtIn: [], store: store)
        #expect(summary.ran == 1)
        #expect(summary.added == 1)
        #expect(summary.dropped == 5)
        #expect(store.records("worker-a").map(\.title) == ["shipped the parser"])
        // Running again adds nothing.
        #expect(FloatPracticeCollector.collect(folder: dir, builtIn: [], store: store).added == 0)
        #expect(store.records("worker-a").count == 1)
    }

    @Test func groupWritableWrongOwnerAndOpenFolderAreRefused() throws {
        let dir = try folder()
        try script(dir, "group-writable", "echo '\(Self.goodLine)'", mode: 0o770)
        let store = FakePractice.store()
        var summary = FloatPracticeCollector.collect(folder: dir, builtIn: [], store: store)
        #expect(summary.ran == 0 && summary.refused == 1)
        // Wrong owner: the same safe file checked against another uid.
        let safe = try script(dir, "group-writable", "echo '\(Self.goodLine)'", mode: 0o700)
        if case .success = FloatPracticeCollector.runnable(safe, uid: getuid() + 1) { Issue.record("wrong owner accepted") }
        #expect(!FloatPracticeCollector.folderIsPrivate(dir, uid: getuid() + 1))
        // The folder open to others: nothing runs.
        chmod(dir.path, 0o755)
        summary = FloatPracticeCollector.collect(folder: dir, builtIn: [], store: store)
        #expect(summary.ran == 0)
        #expect(store.records("worker-a").isEmpty)
        chmod(dir.path, 0o700)
        #expect(FloatPracticeCollector.collect(folder: dir, builtIn: [], store: store).added == 1)
    }

    @Test func symlinksAreFollowedOnlyToSafeTargets() throws {
        let dir = try folder()
        let elsewhere = FakePractice.folder()
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        // A target in an open (755) folder.
        chmod(elsewhere.path, 0o755)
        let openTarget = try script(elsewhere, "target", "echo '\(Self.goodLine)'")
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link"), withDestinationURL: openTarget)
        if case .success = FloatPracticeCollector.runnable(dir.appendingPathComponent("link")) { Issue.record("target in open folder accepted") }
        // A group-writable target in a private folder.
        chmod(elsewhere.path, 0o700)
        chmod(openTarget.path, 0o720)
        if case .success = FloatPracticeCollector.runnable(dir.appendingPathComponent("link")) { Issue.record("writable target accepted") }
        // A dangling link.
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("dangling"),
                                                   withDestinationURL: elsewhere.appendingPathComponent("missing"))
        if case .success = FloatPracticeCollector.runnable(dir.appendingPathComponent("dangling")) { Issue.record("dangling accepted") }
        let store = FakePractice.store()
        #expect(FloatPracticeCollector.collect(folder: dir, builtIn: [], store: store).ran == 0)
        // Safe target: followed.
        chmod(openTarget.path, 0o700)
        let resolved = try FloatPracticeCollector.runnable(dir.appendingPathComponent("link")).get()
        #expect(resolved.resolvingSymlinksInPath().path == openTarget.resolvingSymlinksInPath().path)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("dangling"))
        #expect(FloatPracticeCollector.collect(folder: dir, builtIn: [], store: store).added == 1)
    }

    @Test func timeoutAndOversizeOutputGiveNothing() throws {
        let dir = try folder()
        try script(dir, "slow", "echo '\(Self.goodLine)'\nsleep 5")
        let store = FakePractice.store()
        let limits = FloatPracticeCollector.Limits(timeout: 0.5, maxOutput: 4096, maxLines: 50)
        let started = Date()
        var summary = FloatPracticeCollector.collect(folder: dir, builtIn: [], store: store, limits: limits)
        #expect(Date().timeIntervalSince(started) < 4)
        #expect(summary.failed == 1 && summary.added == 0)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("slow"))
        try script(dir, "loud", "echo '\(Self.goodLine)'\nyes '\(Self.goodLine)' | head -c 100000")
        summary = FloatPracticeCollector.collect(folder: dir, builtIn: [], store: store, limits: limits)
        #expect(summary.failed == 1 && summary.added == 0)
        // A non-zero exit gives nothing either.
        try FileManager.default.removeItem(at: dir.appendingPathComponent("loud"))
        try script(dir, "fails", "echo '\(Self.goodLine)'\nexit 3")
        summary = FloatPracticeCollector.collect(folder: dir, builtIn: [], store: store, limits: limits)
        #expect(summary.failed == 1)
        #expect(store.records("worker-a").isEmpty)
    }

    @Test func finishedTodosWithACommitInTheNoteBecomeDone() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func todo(_ title: String, note: String, done: Bool = true, assignee: FloatTodoAssignee = .session("s-1"),
                  by: FloatTodoActor = .controller) -> FloatTodo {
            var t = FloatTodoRules.make(id: UUID().uuidString, title: title, assignee: assignee, source: nil, by: by, now: now)
            t = FloatTodoRules.setNote(t, to: note, by: .session, now: now)
            return done ? FloatTodoRules.setStatus(t, to: .done, by: .session, now: now) : t
        }
        // An app's or a peer's finished to-do is skipped even with a commit in its note.
        let todos = [todo("with sha", note: "fixed in 1a2b3c4d"), todo("no sha", note: "done 20261202"),
                     todo("open", note: "1a2b3c4", done: false), todo("owner", note: "abc1234", assignee: .owner),
                     todo("from app", note: "fixed in 1a2b3c4d", by: .app), todo("from peer", note: "fixed in 1a2b3c4d", by: .peer)]
        let drafts = FloatPracticeCollector.todoDrafts(todos) { assignee in
            if case .session = assignee { return "worker-a" }
            return nil
        }
        #expect(drafts.count == 1)
        #expect(drafts.first?.evidence.map(\.type) == ["todo", "commit"])
        #expect(drafts.first?.evidence.last?.ref == "1a2b3c4d")
        #expect(FloatPracticeCollector.commitSHA(in: "see deadbee") == "deadbee")
        #expect(FloatPracticeCollector.commitSHA(in: "1234567") == nil)
    }
}

struct FloatPracticeAvatarTests {
    @Test func generationWithStageAndRefsPassesAndOverLimitFails() throws {
        let store = FloatAvatarStore(directory: FakeAvatar.temp())
        let refs = (0..<10).map { String(format: "p%012x", $0) }
        let gen = try store.save(modelID: "model-a", note: "", shape: FakeAvatar.face, stage: 3, practiceRefs: refs).get()
        #expect(gen.stage == 3 && gen.practiceRefs == refs)
        let loaded = try #require(store.load(gen.gen))
        #expect(loaded.stage == 3 && loaded.practiceRefs == refs)
        #expect(loaded.json()["stage"] as? Int == 3)
        // Over the limits: 11 refs, bad ids, stage out of range, a boolean stage.
        if case .success = store.save(modelID: "m", note: "", shape: FakeAvatar.face, practiceRefs: refs + ["p00000000000a"]) { Issue.record("11 refs saved") }
        if case .success = store.save(modelID: "m", note: "", shape: FakeAvatar.face, practiceRefs: ["../x"]) { Issue.record("bad ref saved") }
        if case .success = store.save(modelID: "m", note: "", shape: FakeAvatar.face, practiceRefs: [refs[0], refs[0]]) { Issue.record("repeat saved") }
        if case .success = store.save(modelID: "m", note: "", shape: FakeAvatar.face, stage: 6) { Issue.record("stage 6 saved") }
        if case .success = store.save(modelID: "m", note: "", shape: FakeAvatar.face, stage: true) { Issue.record("bool stage saved") }
        // The shape limits still hold with the new fields.
        var many = FakeAvatar.face
        many["elements"] = Array(repeating: ["type": "circle", "cx": 1, "cy": 1, "r": 1] as [String: Any], count: FloatAvatarShape.maxElements + 1)
        if case .success = store.save(modelID: "m", note: "", shape: many, stage: 2) { Issue.record("257 elements saved") }
        #expect(store.list().count == 1)
        // The tool passes them through; older generations without them still load.
        _ = try store.save(modelID: "model-b", note: "", shape: FakeAvatar.face).get()
        #expect(store.load(2)?.stage == nil)
        if case .failure = FloatAvatarTools.reply(tool: "avatar_save", args: ["modelID": "model-c", "shape": FakeAvatar.face, "stage": 2,
                                                                                "practiceRefs": [refs[1]]], isController: true, store: store) {
            Issue.record("tool refused stage")
        }
        #expect(store.load(3)?.practiceRefs == [refs[1]])
    }

    @Test func hintFileCarriesThePendingStage() throws {
        let dir = FakeAvatar.temp()
        let store = FloatAvatarStore(directory: dir)
        let hint = dir.deletingLastPathComponent().appendingPathComponent("avatar-hint")
        _ = try store.save(modelID: "model-a", note: "", shape: FakeAvatar.face, stage: 1).get()
        FloatAvatarStore.refreshHint(store: store, controllerPaneID: "PANE-1",
                                     practice: { FloatPracticeHint.pending(controllerStage: 2, latestAvatarStage: $0) }, to: hint)
        #expect(try String(contentsOf: hint, encoding: .utf8) == "PANE-1\nmodel-a\n2 익힘\n")
        _ = try store.save(modelID: "model-a", note: "", shape: FakeAvatar.face, stage: 2).get()
        FloatAvatarStore.refreshHint(store: store, controllerPaneID: "PANE-1",
                                     practice: { FloatPracticeHint.pending(controllerStage: 2, latestAvatarStage: $0) }, to: hint)
        #expect(try String(contentsOf: hint, encoding: .utf8) == "PANE-1\nmodel-a\n")
    }
}

// MARK: GET /v1/practice

struct FloatMobilePracticeEndpointTests {
    @Test func stageNextAtAndRecordsSealedForTheSession() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        h.registry.record(origin: "https://login.example.com", value: "fake-filled-value-9921")
        let empty = FloatMobileChatTests.get(h, phone, "/v1/practice?session=worker-a")
        #expect(empty.status == 200)
        #expect(empty.body?["stage"] as? Int == 1)
        #expect(empty.body?["stageName"] as? String == "입문")
        #expect(empty.body?["nextAt"] as? Int == 20)
        #expect((empty.body?["records"] as? [Any])?.isEmpty == true)
        for i in 0..<25 {
            _ = try h.practice.add(FakePractice.draft(.done, "task \(i) fake-filled-value-9921", [("commit", FakePractice.sha(i))]), origin: .collector).get()
        }
        let page = FloatMobileChatTests.get(h, phone, "/v1/practice?session=worker-a")
        let rows = try #require(page.body?["records"] as? [[String: Any]])
        #expect(rows.count == 20)
        let newest = rows.first?["title"] as? String ?? ""
        #expect(newest.hasPrefix("task 24"))
        #expect(newest.contains("fake-filled-value-9921") == false)
        #expect(page.body?["stage"] as? Int == 2)
        #expect(page.body?["nextAt"] as? Int == 55)
        #expect(page.body?["score"] == nil)
        // limit: capped at 100, at least 1; bad values refused.
        for i in 25..<130 {
            _ = try h.practice.add(FakePractice.draft(.done, "more", [("commit", FakePractice.sha(i))]), origin: .collector).get()
        }
        #expect((FloatMobileChatTests.get(h, phone, "/v1/practice?session=worker-a&limit=500").body?["records"] as? [Any])?.count == 100)
        #expect((FloatMobileChatTests.get(h, phone, "/v1/practice?session=worker-a&limit=3").body?["records"] as? [Any])?.count == 3)
        #expect(FloatMobileChatTests.get(h, phone, "/v1/practice?session=worker-a&limit=x").status == 400)
        #expect(FloatMobileChatTests.get(h, phone, "/v1/practice").status == 400)
        #expect(FloatMobileChatTests.get(h, phone, "/v1/practice?session=..%2Fetc").status == 400)
    }

    @Test func noSignatureBadSignatureAndExpiredSessionAreRefused() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        _ = try h.practice.add(FakePractice.draft(.done, "secret-free title", [("commit", "deadbee")]), origin: .collector).get()
        func send(_ request: FloatMobileRequest) -> FloatMobileResponse { h.server.handle(request, remoteIP: phone.ip).response }
        // No signature at all.
        var unsigned = phone.request("GET", "/v1/practice?session=worker-a", now: h.clock.now)
        unsigned.headers["x-ft-sig"] = nil
        let none = send(unsigned)
        #expect(none.status != 200)
        #expect(!String(decoding: none.body, as: UTF8.self).contains("secret-free title"))
        // A signature from another key.
        var forged = phone.request("GET", "/v1/practice?session=worker-a", now: h.clock.now)
        forged.headers["x-ft-sig"] = (try P256.Signing.PrivateKey().signature(for: Data("x".utf8))).derRepresentation.base64EncodedString()
        #expect(mobileErrorCode(send(forged)) == "bad_signature")
        // A good request: sealed (the plain title is not in the bytes).
        let good = send(phone.request("GET", "/v1/practice?session=worker-a", now: h.clock.now))
        #expect(good.status == 200)
        #expect(!String(decoding: good.body, as: UTF8.self).contains("secret-free title"))
        #expect((phone.open(good, seq: phone.seq)?["records"] as? [Any])?.count == 1)
        // The session expired.
        h.clock.advance(FloatMobileProtocol.sessionIdle + 1)
        #expect(mobileErrorCode(send(phone.request("GET", "/v1/practice?session=worker-a", now: h.clock.now))) == "session_expired")
    }

    /// End to end: one finished to-do whose note names a commit becomes a record the phone reads.
    @Test func aFinishedTodoWithAShaShowsUpOnThePhone() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let todos = FloatTodoStore(file: h.dir.appendingPathComponent("todos.json"))
        let now = h.clock.now
        var todo = FloatTodoRules.make(title: "split the parser", assignee: .session("s-worker"), source: nil, by: .controller, now: now)
        #expect(todos.add(todo))
        todo = FloatTodoRules.setNote(todo, to: "done, commit deadbee", by: .session, now: now)
        todo = FloatTodoRules.setStatus(todo, to: .done, by: .session, now: now)
        #expect(todos.replace(todo))
        let drafts = FloatPracticeCollector.todoDrafts(todos.archived) { $0 == .session("s-worker") ? "worker-a" : nil }
        let summary = FloatPracticeCollector.collect(folder: h.dir.appendingPathComponent("no-practice.d"), builtIn: drafts, store: h.practice)
        #expect(summary.added == 1)
        let body = try #require(FloatMobileChatTests.get(h, phone, "/v1/practice?session=worker-a").body)
        let rows = try #require(body["records"] as? [[String: Any]])
        #expect(rows.count == 1)
        #expect(rows[0]["kind"] as? String == "done")
        #expect(rows[0]["title"] as? String == "split the parser")
        let evidence = try #require(rows[0]["evidence"] as? [[String: String]])
        #expect(evidence.contains(["type": "todo", "ref": todo.id.uppercased()]))
        #expect(evidence.contains(["type": "commit", "ref": "deadbee"]))
    }
}
