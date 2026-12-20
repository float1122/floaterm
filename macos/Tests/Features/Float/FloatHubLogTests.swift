import Darwin
import Foundation
import Testing
@testable import Ghostty

// The message hub: every inter-session message Floaterm carries lands as one redacted JSON line in
// messages.jsonl ({ts, from, to, text, via}, ts = YYYY-MM-DDTHH:MM:SS[.fff]Z), which other local tools may read.
// Every hub here writes into its own temp folder; nothing touches the real Application Support folder.

enum HubFixture {
    static let clockDate = Date(timeIntervalSince1970: 1_800_000_000.25)

    static func dir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("float-hub-\(UUID().uuidString)", isDirectory: true)
    }

    static func hub(_ dir: URL = dir(), maxBytes: UInt64 = FloatHubLog.defaultMaxBytes) -> FloatHubLog {
        FloatHubLog(file: dir.appendingPathComponent("sub/messages.jsonl"), maxBytes: maxBytes, now: { clockDate })
    }

    static func raw(_ url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    static func lines(_ hub: FloatHubLog) -> [[String: Any]] {
        hub.flush()
        return raw(hub.file).split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    /// A plain ISO 8601 UTC timestamp, the shape readers of the hub file parse.
    static let isoPattern = #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z$"#

    /// A GitHub-token-shaped value built at run time (no literal secret in the source).
    static var githubToken: String { "ghp_" + String(repeating: "A1b2", count: 9) }
}

struct FloatHubLogTests {
    // MARK: Line format

    @Test func lineCarriesTsFromToTextAndVia() throws {
        let hub = HubFixture.hub()
        hub.record(from: "worker", to: "control-room", text: "안녕\n두 번째 줄", via: .pane)
        let lines = HubFixture.lines(hub)
        #expect(lines.count == 1)
        let line = try #require(lines.first)
        #expect(Set(line.keys) == ["ts", "from", "to", "text", "via"])
        let ts = try #require(line["ts"] as? String)
        #expect(ts.range(of: HubFixture.isoPattern, options: .regularExpression) != nil)
        #expect(ts.hasPrefix("2027-01-15T08:00:00"))
        #expect(line["from"] as? String == "worker")
        #expect(line["to"] as? String == "control-room")
        #expect(line["text"] as? String == "안녕\n두 번째 줄")
        #expect(line["via"] as? String == "pane")
        // One physical line per message.
        #expect(HubFixture.raw(hub.file).filter { $0 == "\n" }.count == 1)
    }

    @Test func everyViaNameIsWrittenAsIs() {
        let hub = HubFixture.hub()
        for via in [FloatHubLog.Via.pane, .peer, .remote, .chat] {
            hub.record(from: "a", to: "b", text: "t", via: via)
        }
        #expect(HubFixture.lines(hub).compactMap { $0["via"] as? String } == ["pane", "peer", "remote", "chat"])
    }

    @Test func emptyTextOrNamesWriteNothing() {
        let hub = HubFixture.hub()
        hub.record(from: "a", to: "b", text: "   \n", via: .pane)
        hub.record(from: "", to: "b", text: "t", via: .pane)
        hub.record(from: "a", to: " ", text: "t", via: .pane)
        #expect(HubFixture.lines(hub).isEmpty)
    }

    // MARK: Redaction

    @Test func secretsAreMaskedBeforeTheLineIsWritten() throws {
        let hub = HubFixture.hub()
        let filled = "Zq9filledValue-7781"
        let token = HubFixture.githubToken
        hub.record(from: "worker", to: "control-room", text: "토큰 \(token) 그리고 비번 \(filled) 끝", via: .pane,
                   scrub: { FloatSecretSource.scrub($0, secrets: [filled]) })
        hub.flush()
        let raw = HubFixture.raw(hub.file)
        #expect(!raw.contains(token))
        #expect(!raw.contains(filled))
        let text = try #require(HubFixture.lines(hub).first?["text"] as? String)
        #expect(text.contains(FloatMobileText.mask))
        #expect(text.hasPrefix("토큰 ") && text.hasSuffix(" 끝"))
    }

    @Test func secretsInNamesAreMaskedToo() {
        let hub = HubFixture.hub()
        let token = HubFixture.githubToken
        hub.record(from: token, to: "control-room", text: "hi", via: .peer)
        hub.flush()
        #expect(!HubFixture.raw(hub.file).contains(token))
    }

    @Test func paneUUIDsStayReadable() throws {
        let hub = HubFixture.hub()
        let id = "6F1C2B9A-0D4E-4A51-9E1B-2C3D4E5F6A7B"
        hub.record(from: "a", to: "b", text: "todo \(id) 끝냈어", via: .pane)
        #expect(try #require(HubFixture.lines(hub).first?["text"] as? String).contains(id))
    }

    // MARK: File

    @Test func folderIsCreatedAndTheFileIs0600() throws {
        let hub = HubFixture.hub()
        #expect(!FileManager.default.fileExists(atPath: hub.file.deletingLastPathComponent().path))
        hub.record(from: "a", to: "b", text: "t", via: .chat)
        hub.flush()
        let attributes = try FileManager.default.attributesOfItem(atPath: hub.file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func appendsKeepEarlierLines() {
        let hub = HubFixture.hub()
        hub.record(from: "a", to: "b", text: "one", via: .pane)
        hub.record(from: "b", to: "a", text: "two", via: .pane)
        // Each hub has its own queue: land the first two before the second hub appends.
        hub.flush()
        let second = FloatHubLog(file: hub.file, now: { HubFixture.clockDate })
        second.record(from: "a", to: "b", text: "three", via: .pane)
        second.flush()
        #expect(HubFixture.lines(hub).compactMap { $0["text"] as? String } == ["one", "two", "three"])
    }

    @Test func aVeryLongMessageIsCutToTheLineLimit() throws {
        let hub = HubFixture.hub()
        hub.record(from: String(repeating: "n", count: 500), to: "b", text: String(repeating: "가\u{1}", count: 60_000), via: .pane)
        hub.flush()
        let raw = HubFixture.raw(hub.file)
        #expect(raw.utf8.count <= FloatHubLog.maxLineBytes)
        let line = try #require(HubFixture.lines(hub).first)
        #expect((line["from"] as? String)?.count ?? 0 <= FloatHubLog.maxNameLength)
        #expect(!((line["text"] as? String) ?? "").isEmpty)
    }

    @Test func onlyAdjacentIncomingLinesFromTheSameSenderToTheSameRecipientAreFolded() {
        let hub = HubFixture.hub()
        func incoming(_ from: String, _ to: String = "controller") {
            hub.record(from: from, to: to, text: "same body", via: .peer, incomingPeer: true)
        }

        incoming("peer:alice")
        incoming("peer:alice")
        hub.record(from: "worker", to: "controller", text: "pane message", via: .pane)
        incoming("peer:alice")
        incoming("peer:bob")
        incoming("peer:bob", "renamed-controller")
        incoming("peer:bob", "renamed-controller")

        let rows = HubFixture.lines(hub)
        #expect(rows.compactMap { $0["from"] as? String } == ["peer:alice", "worker", "peer:alice", "peer:bob", "peer:bob"])
        #expect(rows.last?["to"] as? String == "renamed-controller")
    }

    /// Folding compares the whole masked body, not the clipped line; outgoing peer lines are never folded.
    @Test func foldingNeedsTheSameFullBodyAndOnlyAppliesToIncomingLines() {
        let hub = HubFixture.hub()
        let shared = String(repeating: "word ", count: 600)
        hub.record(from: "peer:alice", to: "controller", text: shared + "one", via: .peer, incomingPeer: true)
        hub.record(from: "peer:alice", to: "controller", text: shared + "two", via: .peer, incomingPeer: true)
        hub.record(from: "controller", to: "peer:alice", text: "sent twice", via: .peer)
        hub.record(from: "controller", to: "peer:alice", text: "sent twice", via: .peer)
        let rows = HubFixture.lines(hub)
        #expect(rows.count == 4)
        #expect(rows.prefix(2).allSatisfy { ($0["text"] as? String)?.hasPrefix("word word") == true })
    }

    /// Folding has no time window: an identical adjacent incoming line stays folded however late it comes.
    @Test func incomingDuplicateIsFoldedWhateverTheTimeGap() {
        var now = HubFixture.clockDate
        let file = HubFixture.dir().appendingPathComponent("messages.jsonl")
        let hub = FloatHubLog(file: file, now: { now })
        func incoming() {
            hub.record(from: "peer:alice", to: "controller", text: "same body", via: .peer, incomingPeer: true)
        }

        incoming()
        now = now.addingTimeInterval(61)
        incoming()
        #expect(HubFixture.lines(hub).count == 1)
        now = now.addingTimeInterval(5 * 3600)
        incoming()
        #expect(HubFixture.lines(hub).count == 1)
        now = now.addingTimeInterval(-3600)
        incoming()
        #expect(HubFixture.lines(hub).count == 1)
    }

    @Test func rotatesAtTheCapKeepingOneBackup() throws {
        let hub = HubFixture.hub(maxBytes: 1_000)
        // Plain words: a 40-character run of one letter is masked as a possible secret.
        let filler = String(repeating: "word ", count: 8)
        for index in 0..<40 {
            hub.record(from: "a", to: "b", text: "message number \(index) " + filler, via: .pane)
        }
        hub.flush()
        let fm = FileManager.default
        let backup = hub.file.appendingPathExtension("1")
        #expect(fm.fileExists(atPath: backup.path))
        #expect(!fm.fileExists(atPath: hub.file.appendingPathExtension("2").path))
        let size = try #require((try fm.attributesOfItem(atPath: hub.file.path)[.size] as? NSNumber)?.uint64Value)
        #expect(size <= 1_000)
        let backupSize = try #require((try fm.attributesOfItem(atPath: backup.path)[.size] as? NSNumber)?.uint64Value)
        #expect(backupSize <= 1_000)
        // The newest message is in the live file; both files hold whole lines only.
        #expect(HubFixture.lines(hub).last?["text"] as? String == "message number 39 " + filler)
        #expect(HubFixture.raw(hub.file).hasSuffix("\n") && HubFixture.raw(backup).hasSuffix("\n"))
        let mode = (try fm.attributesOfItem(atPath: hub.file.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
    }

    @Test func aFailedRotationPreservesTheBackup() throws {
        let hub = HubFixture.hub(maxBytes: 200)
        let original = "first " + String(repeating: "word ", count: 10)
        let next = "second " + String(repeating: "word ", count: 10)
        hub.record(from: "a", to: "b", text: original, via: .pane)
        hub.flush()
        // A regular file cannot be renamed over a directory. Make the backup nonempty to detect removal.
        let backup = hub.file.appendingPathExtension("1")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        let marker = backup.appendingPathComponent("kept")
        try Data("keep this".utf8).write(to: marker)
        hub.record(from: "a", to: "b", text: next, via: .pane)
        #expect(HubFixture.lines(hub).compactMap { $0["text"] as? String } == [original, next])
        #expect(HubFixture.raw(marker) == "keep this")
    }

    @Test func aFailedRenameAlsoPreservesARegularBackup() throws {
        let hub = HubFixture.hub(maxBytes: 200)
        let original = "first " + String(repeating: "word ", count: 10)
        hub.record(from: "a", to: "b", text: original, via: .pane)
        hub.flush()
        let current = HubFixture.raw(hub.file)
        #expect(!current.isEmpty)
        let backup = hub.file.appendingPathExtension("1")
        try Data("previous backup".utf8).write(to: backup)
        // An immutable source blocks rename without protecting the backup from a separate removal.
        try #require(chflags(hub.file.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(hub.file.path, 0) }
        hub.record(from: "a", to: "b", text: original, via: .pane)
        hub.flush()
        #expect(HubFixture.raw(backup) == "previous backup")
        #expect(HubFixture.raw(hub.file) == current)
    }

    @Test func anUnwritablePlaceFailsQuietly() throws {
        let dir = HubFixture.dir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // The parent "folder" is a plain file: nothing can be created under it.
        let blocker = dir.appendingPathComponent("sub")
        try Data("x".utf8).write(to: blocker)
        let hub = HubFixture.hub(dir)
        hub.record(from: "a", to: "b", text: "t", via: .pane)
        hub.flush()
        #expect(!FileManager.default.fileExists(atPath: hub.file.path))
    }

    @Test func aDisabledHubWritesNothingAndTheSharedOneIsOffInTests() {
        let dir = HubFixture.dir()
        let hub = FloatHubLog(file: dir.appendingPathComponent("messages.jsonl"), enabled: false)
        hub.record(from: "a", to: "b", text: "t", via: .pane)
        hub.flush()
        #expect(!FileManager.default.fileExists(atPath: hub.file.path))
        #expect(FloatHubLog.shared.isEnabled == false)
        #expect(FloatHubLog.shared.file.lastPathComponent == "messages.jsonl")
        #expect(FloatHubLog.shared.file.deletingLastPathComponent() == FloatPaths.supportDirectory)
    }

    // MARK: Hooked paths: exactly one line each

    @Test func paneSendTextRecordsOneLineWithBothSessionNames() throws {
        let hub = HubFixture.hub()
        let names = ["CALLER": "control-room", "TARGET": "worker"]
        FloatControllerTools.recordHub(text: "빌드 돌려줘", toPaneID: "TARGET", callerPaneID: "CALLER", hub: hub,
                                       scrub: { $0 }, name: { names[$0] ?? "?" })
        let lines = HubFixture.lines(hub)
        #expect(lines.count == 1)
        #expect(lines.first?["from"] as? String == "control-room")
        #expect(lines.first?["to"] as? String == "worker")
        #expect(lines.first?["text"] as? String == "빌드 돌려줘")
        #expect(lines.first?["via"] as? String == "pane")
    }

    @Test func paneSendTextFromAnAPIAppNamesTheApp() throws {
        let hub = HubFixture.hub()
        FloatControllerTools.recordHub(text: "hello", toPaneID: "TARGET", callerPaneID: "api:pickle", hub: hub,
                                       scrub: { $0 }, name: { _ in "worker" })
        #expect(HubFixture.lines(hub).first?["from"] as? String == "api:pickle")
    }

    @Test func paneSendTextCannotUseAReservedSenderName() throws {
        let hub = HubFixture.hub()
        FloatControllerTools.recordHub(text: "hello", toPaneID: "TARGET", callerPaneID: "ABCDEF12-PANE", hub: hub,
                                       scrub: { $0 }, name: { $0 == "TARGET" ? "worker" : " peer:alice " })
        let row = try #require(HubFixture.lines(hub).first)
        #expect(row["from"] as? String == "pane-abcdef12")
        #expect(row["to"] as? String == "worker")
    }

    @MainActor @Test func controllerSenderNameFallsBackForAReservedOrMissingRole() {
        let paneID = "TEST-CONTROLLER"
        let roles = FloatPaneRoleStore(fileURL: HubFixture.dir().appendingPathComponent("pane-roles.json"))
        roles.set(paneID, role: "lead-desk")
        #expect(FloatHubLog.controllerName(paneID: paneID, role: roles.role(of:)) == "lead-desk")
        roles.set(paneID, role: "peer:alice")
        #expect(FloatHubLog.controllerName(paneID: paneID, role: roles.role(of:)) == FloatPaneRoleRules.controllerDefault)
        #expect(FloatHubLog.controllerName(paneID: nil, role: roles.role(of:)) == FloatPaneRoleRules.controllerDefault)
        #expect(FloatHubLog.controllerName(paneID: "UNKNOWN", role: roles.role(of:)) == FloatPaneRoleRules.controllerDefault)
    }

    @Test func paneSendTextCallsTheHubOnceAfterTheExistingRecord() throws {
        let source = try String(contentsOf: try FloatTestSource.url("macos/Sources/Features/Float/FloatController.swift"), encoding: .utf8)
        let start = try #require(source.range(of: "private static func sent(_ text: String"))
        // Stop before recordHub's own definition, which follows sent().
        let end = try #require(source.range(of: "static func recordHub(", range: start.upperBound..<source.endIndex))
        let body = String(source[start.upperBound..<end.lowerBound])
        #expect(body.components(separatedBy: "recordHub(").count == 2)
        let memory = try #require(body.range(of: "recordPeer("))
        let hubCall = try #require(body.range(of: "recordHub("))
        #expect(memory.lowerBound < hubCall.lowerBound)
    }

    @Test func remoteSendRecordsOneLineOnlyWhenDelivered() throws {
        let config = FloatRemoteHosts.parse(Data("""
        [{"name": "studio", "ssh": "studio-box", "os": "macos", "roles": ["builder"]}]
        """.utf8))
        let hub = HubFixture.hub()
        let ok = FloatRemoteTools.send(["role": "builder", "msg": "빌드해줘"], config: config, runner: FakeRemoteRunner(),
                                       secrets: [], now: HubFixture.clockDate, hub: hub, hubFrom: "control-room")
        guard case .success = ok else { Issue.record("send failed"); return }
        var lines = HubFixture.lines(hub)
        #expect(lines.count == 1)
        #expect(lines.first?["from"] as? String == "control-room")
        #expect(lines.first?["to"] as? String == "builder")
        #expect(lines.first?["text"] as? String == "빌드해줘")
        #expect(lines.first?["via"] as? String == "remote")
        // ssh failure and refusals write nothing more.
        let failing = FakeRemoteRunner { _ in .init(status: 255, stdout: Data(), stderr: Data()) }
        _ = FloatRemoteTools.send(["role": "builder", "msg": "again"], config: config, runner: failing,
                                  secrets: [], now: HubFixture.clockDate, hub: hub, hubFrom: "control-room")
        _ = FloatRemoteTools.send(["role": "nobody", "msg": "x"], config: config, runner: FakeRemoteRunner(),
                                  secrets: [], now: HubFixture.clockDate, hub: hub, hubFrom: "control-room")
        lines = HubFixture.lines(hub)
        #expect(lines.count == 1)
    }

    @Test func phoneChatRecordsOneLinePerNewMessage() throws {
        let dir = HubFixture.dir()
        let config = FloatMobileChatConfig(inbox: dir.appendingPathComponent("chat-inbox.jsonl"),
                                           chat: dir.appendingPathComponent("chat/chat.jsonl"),
                                           decisions: dir.appendingPathComponent("decisions.jsonl"))
        let hub = HubFixture.hub(dir)
        let chat = FloatMobileChat(config: config, now: { HubFixture.clockDate }, hub: hub)
        guard case .created = chat.postOwner(text: "오너가 보냄", replyTo: nil, clientID: "client-0001") else {
            Issue.record("owner post failed"); return
        }
        #expect(HubFixture.lines(hub).count == 1)
        // The same clientID again is the same message: no second line.
        _ = chat.postOwner(text: "오너가 보냄", replyTo: nil, clientID: "client-0001")
        #expect(HubFixture.lines(hub).count == 1)
        // Invalid input writes nothing.
        _ = chat.postOwner(text: "   ", replyTo: nil, clientID: nil)
        #expect(HubFixture.lines(hub).count == 1)
        #expect(chat.postController(text: "컨트롤러 답", replyTo: nil) != nil)
        #expect(chat.postApp(text: "앱 답", replyTo: nil, appName: "pickle") != nil)
        let lines = HubFixture.lines(hub)
        #expect(lines.count == 3)
        #expect(lines.allSatisfy { $0["via"] as? String == "chat" })
        #expect(lines[0]["from"] as? String == "owner")
        #expect(lines[0]["text"] as? String == "오너가 보냄")
        #expect(lines[1]["to"] as? String == "owner")
        #expect(lines[1]["text"] as? String == "컨트롤러 답")
        #expect(lines[2]["from"] as? String == "app:pickle")
        #expect(lines[2]["to"] as? String == "owner")
    }

    @Test func phoneChatRedactsTheHubLineOnly() throws {
        let dir = HubFixture.dir()
        let config = FloatMobileChatConfig(inbox: dir.appendingPathComponent("chat-inbox.jsonl"),
                                           chat: dir.appendingPathComponent("chat/chat.jsonl"),
                                           decisions: dir.appendingPathComponent("decisions.jsonl"))
        let hub = HubFixture.hub(dir)
        let chat = FloatMobileChat(config: config, now: { HubFixture.clockDate }, hub: hub)
        let token = HubFixture.githubToken
        #expect(chat.postController(text: "키는 \(token)", replyTo: nil) != nil)
        hub.flush()
        #expect(!HubFixture.raw(hub.file).contains(token))
        // The chat log itself is unchanged by the hub (no behaviour change to the send).
        #expect(HubFixture.raw(config.chat).contains(token))
    }

    @MainActor @Test func peerSendAndReplyRecordOneLineEach() async throws {
        let net = PeerNet(), clock = PeerClock()
        let hubA = HubFixture.hub(), hubB = HubFixture.hub()
        let a = PeerFixture.node("100.64.0.1", net: net, clock: clock, hub: hubA)
        let b = PeerFixture.node("100.64.0.2", net: net, clock: clock, blockWord: "BLOCKME", hub: hubB)
        try await PeerFixture.pair(a, b)
        var sent: Result<[String: Any], FloatPeerService.Failure>?
        b.service.compose(alias: "ay", type: .request, title: "버그 같이 보기", body: "로그 봐줘", ref: nil, state: nil, reason: nil) { sent = $0 }
        await PeerFixture.drain()
        let requestID = try #require(try sent?.get()["id"] as? String)
        var linesB = HubFixture.lines(hubB)
        #expect(linesB.count == 1)
        #expect(linesB.first?["to"] as? String == "peer:ay")
        #expect(linesB.first?["text"] as? String == "버그 같이 보기\n로그 봐줘")
        #expect(linesB.first?["via"] as? String == "peer")
        // Receiving writes one line too, from our own alias for the sender.
        var linesA = HubFixture.lines(hubA)
        #expect(linesA.count == 1)
        #expect(linesA.first?["from"] as? String == "peer:bee")
        #expect(linesA.first?["text"] as? String == "버그 같이 보기\n로그 봐줘")
        var replied: Result<[String: Any], FloatPeerService.Failure>?
        a.service.reply(to: requestID, type: .reply, body: "원인은 설정 순서였어", state: nil, reason: nil) { replied = $0 }
        await PeerFixture.drain()
        _ = try #require(try replied?.get())
        linesA = HubFixture.lines(hubA)
        #expect(linesA.count == 2)
        #expect(linesA.last?["to"] as? String == "peer:bee")
        #expect(linesA.last?["text"] as? String == "원인은 설정 순서였어")
        // B recorded the reply it received.
        linesB = HubFixture.lines(hubB)
        #expect(linesB.count == 2)
        #expect(linesB.last?["from"] as? String == "peer:ay")
        // A blocked send is not sent, so it is not recorded.
        b.service.compose(alias: "ay", type: .request, title: "BLOCKME", body: nil, ref: nil, state: nil, reason: nil) { sent = $0 }
        await PeerFixture.drain()
        linesB = HubFixture.lines(hubB)
        #expect(linesB.count == 2)
    }
}
