import Darwin
import Foundation
import Testing
@testable import Ghostty

// The sessions room: GET /v1/rooms/sessions, the `hub` WebSocket topic, the one strict hub reader (FloatHubReader)
// that GET /v1/hub shares, and the hub line for an incoming peer message. Every file is temp.

/// Hands out a later time on each call, so hub lines written through FloatHubLog never share a timestamp.
final class SessionsClock {
    private let lock = NSLock()
    private var last = RoomsFixture.base
    func tick() -> Date {
        lock.lock()
        defer { lock.unlock() }
        last = last.addingTimeInterval(1)
        return last
    }
}

/// Counts the `hub` topic's reads and bytes (the injected env.hubReads).
final class SessionsReads {
    private let lock = NSLock()
    private var value = 0
    private var total = 0
    func add(_ bytes: Int) {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        total += bytes
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    var bytes: Int { lock.lock(); defer { lock.unlock() }; return total }
}

struct SessionsFixture {
    let h: MobileHarness
    let phone: FakePhone
    let hub: FloatHubLog
    let reads: SessionsReads

    var file: URL { hub.file }
    var previous: URL { hub.file.appendingPathExtension("1") }
    var dir: URL { hub.file.deletingLastPathComponent() }

    static func make(lines: [String] = [], previous: [String] = [], maxBytes: UInt64 = FloatHubLog.defaultMaxBytes,
                     owner: uid_t? = nil, onCurrentRead: (() -> Void)? = nil) -> SessionsFixture {
        let dir = RoomsFixture.temp("sessions")
        let file = dir.appendingPathComponent("messages.jsonl")
        if !lines.isEmpty { RoomsFixture.writeHub(file, lines) }
        if !previous.isEmpty { RoomsFixture.writeHub(file.appendingPathExtension("1"), previous) }
        let clock = SessionsClock()
        let hub = FloatHubLog(file: file, maxBytes: maxBytes, now: { clock.tick() })
        let reads = SessionsReads()
        let h = MobileHarness.make { env in
            env.hub = hub
            env.hubReads = { url, bytes in
                reads.add(bytes)
                if url == file { onCurrentRead?() }
            }
            if let owner { env.hubOwner = owner }
        }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        return SessionsFixture(h: h, phone: phone, hub: hub, reads: reads)
    }

    func get(_ target: String) -> (status: Int, body: [String: Any]?) {
        FloatMobileScreenTests.get(h, phone, target)
    }

    func rows(_ target: String = "/v1/rooms/sessions") -> [[String: Any]] {
        (get(target).body?["messages"] as? [[String: Any]]) ?? []
    }

    static func texts(_ answer: (status: Int, body: [String: Any]?)) -> [String] {
        ((answer.body?["messages"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }
    }

    /// Appends raw lines to the current file: same inode, same mode.
    func append(_ lines: [String]) {
        let handle = try! FileHandle(forWritingTo: file)
        _ = try! handle.seekToEnd()
        handle.write(Data(lines.map { $0 + "\n" }.joined().utf8))
        try? handle.close()
    }
}

struct FloatRoomsSessionsTests {
    typealias S = SessionsFixture

    static func line(_ second: Int, _ text: String, from: String = "worker", to: String = "control-room", via: String = "pane") -> String {
        RoomsFixture.hubLine(RoomsFixture.base.addingTimeInterval(TimeInterval(second)), from, to, text, via: via)
    }

    static func expectUnsafe(_ answer: (status: Int, body: [String: Any]?), _ marker: String, _ label: String) {
        #expect(answer.status == 500, "\(label)")
        #expect((answer.body?["error"] as? [String: Any])?["code"] as? String == "hub_file_unsafe", "\(label)")
        #expect(answer.body?["messages"] == nil, "\(label)")
        #expect(!RoomsFixture.text(answer.body).contains(marker), "\(label)")
    }

    // MARK: Routes

    @Test func sessionsIsAGetOnlyReadRoute() throws {
        let route = try #require(FloatMobileServer.route(method: "GET", path: "/v1/rooms/sessions"))
        #expect(route.name == "rooms_sessions")
        #expect(route.grade == .read)
        #expect(route.implemented)
        for method in ["POST", "PUT", "DELETE", "PATCH"] {
            #expect(FloatMobileServer.route(method: method, path: "/v1/rooms/sessions") == nil, "\(method)")
        }
        let f = S.make(lines: [Self.line(1, "hello")])
        for method in ["POST", "PUT", "DELETE"] {
            let response = f.h.server.handle(f.phone.request(method, "/v1/rooms/sessions", now: f.h.clock.now), remoteIP: f.phone.ip).response
            #expect(response.status == 404, "\(method)")
        }
        #expect(f.get("/v1/rooms/sessions").status == 200)
    }

    @Test func theReaderIsOneFunctionForBothRoutes() throws {
        let f = S.make(lines: [Self.line(1, "pane row"), Self.line(2, "chat row", via: "chat")])
        let sessions = try FloatHubReader.page(f.hub, .latest(limit: 10), scrub: { $0 }).get()
        #expect((sessions["messages"] as? [[String: Any]])?.map { $0["text"] as? String } == ["pane row"])
        let hub = try FloatHubReader.page(f.hub, .hub(before: nil, limit: 10), scrub: { $0 }).get()
        #expect((hub["messages"] as? [[String: Any]])?.map { $0["text"] as? String } == ["chat row", "pane row"])
    }

    // MARK: File checks

    @Test func anUnsafeCurrentFileIs500WithOnlyACode() throws {
        let marker = "row-text-marker-5521"
        let link = S.make()
        let real = link.dir.appendingPathComponent("elsewhere.jsonl")
        RoomsFixture.writeHub(real, [Self.line(1, marker)])
        try FileManager.default.createSymbolicLink(at: link.file, withDestinationURL: real)
        let open = S.make(lines: [Self.line(1, marker)])
        chmod(open.file.path, 0o644)
        let folder = S.make()
        try FileManager.default.createDirectory(at: folder.file, withIntermediateDirectories: false)
        // Tests cannot chown: the owner the reader expects is injected instead.
        let foreign = S.make(lines: [Self.line(1, marker)], owner: getuid() + 1)
        for (label, f) in [("symlink", link), ("0644", open), ("directory", folder), ("foreign", foreign)] {
            Self.expectUnsafe(f.get("/v1/rooms/sessions"), marker, label + " sessions")
            Self.expectUnsafe(f.get("/v1/hub"), marker, label + " hub")
        }
    }

    @Test func anUnsafePreviousFileServesTheCurrentOneWithACode() throws {
        let old = "old-row-marker-7710"
        let open = S.make(lines: [Self.line(5, "current row")], previous: [Self.line(1, old)])
        chmod(open.previous.path, 0o644)
        let link = S.make(lines: [Self.line(5, "current row")])
        let real = link.dir.appendingPathComponent("elsewhere.jsonl")
        RoomsFixture.writeHub(real, [Self.line(1, old)])
        try FileManager.default.createSymbolicLink(at: link.previous, withDestinationURL: real)
        let folder = S.make(lines: [Self.line(5, "current row")])
        try FileManager.default.createDirectory(at: folder.previous, withIntermediateDirectories: false)
        // foreign-uid .1 alone can't be split out (owner injection covers both files); symlink and 0644 cover it instead
        for (label, f) in [("0644", open), ("symlink", link), ("directory", folder)] {
            for target in ["/v1/rooms/sessions", "/v1/hub"] {
                let answer = f.get(target)
                #expect(answer.status == 200, "\(label) \(target)")
                #expect(answer.body?["code"] as? String == "hub_file_unsafe", "\(label) \(target)")
                #expect(S.texts(answer) == ["current row"], "\(label) \(target)")
                #expect(!RoomsFixture.text(answer.body).contains(old), "\(label) \(target)")
            }
        }
    }

    // MARK: Rows

    @Test func onlyPanePeerAndRemoteRowsAreShown() {
        let f = S.make(lines: [Self.line(1, "by pane"), Self.line(2, "by peer", via: "peer"), Self.line(3, "by remote", via: "remote"),
                               Self.line(4, "by chat", via: "chat"), Self.line(5, "by group", via: "group")])
        let rows = f.rows()
        #expect(rows.map { $0["text"] as? String } == ["by pane", "by peer", "by remote"])
        #expect(rows.map { $0["via"] as? String } == ["pane", "peer", "remote"])
        for row in rows {
            #expect(Set(row.keys) == ["id", "ts", "from", "to", "text", "via"])
            #expect((row["id"] as? String)?.count == 16)
        }
    }

    @Test func fromToAndTextAreMaskedAgainOnRead() {
        let token = MobileFakeSecrets.token
        let f = S.make(lines: [Self.line(1, "key \(token) at 10.20.30.40 on box-1.tail1234.ts.net in /Users/someone/app",
                                         from: "box-2.tail1234.ts.net", to: "/Users/someone/x 10.20.30.41")])
        let rows = f.rows()
        #expect(rows.count == 1)
        let all = RoomsFixture.text(rows)
        for secret in [token, "10.20.30.40", "10.20.30.41", "ts.net", "/Users/someone"] {
            #expect(!all.contains(secret), "\(secret)")
        }
        let text = rows.first?["text"] as? String ?? ""
        #expect(text.contains(FloatMobileText.mask))
        #expect(text.contains("~/app"))
        // A value filled this session (the registry) is masked even in a line written raw.
        f.h.registry.record(origin: "https://login.example.com", value: MobileFakeSecrets.filled)
        f.append([Self.line(2, "typed \(MobileFakeSecrets.filled) here")])
        #expect(!RoomsFixture.text(f.rows()).contains(MobileFakeSecrets.filled))
    }

    // MARK: Cursor

    @Test func badLinesAreSkippedAndTheCursorStillMoves() throws {
        let f = S.make(lines: [Self.line(1, "first"), #"{"ts":"2027-01-15T08:00:02.000Z","from":"wor"#, "garbage ][",
                               Self.line(3, "second")])
        let first = f.get("/v1/rooms/sessions")
        #expect(first.status == 200)
        #expect(S.texts(first) == ["first", "second"])
        let cursor = try #require(first.body?["cursor"] as? String)
        f.append([Self.line(4, "third"), "{not json", Self.line(5, "via chat", via: "chat")])
        let next = f.get("/v1/rooms/sessions?cursor=" + cursor)
        #expect(next.status == 200)
        #expect(S.texts(next) == ["third"])
        let after = try #require(next.body?["cursor"] as? String)
        #expect(after != cursor)
        // Nothing new: the cursor already stands past the bad and the hidden lines.
        let idle = f.get("/v1/rooms/sessions?cursor=" + after)
        #expect(S.texts(idle).isEmpty)
        #expect(idle.body?["cursor"] as? String == after)
    }

    @Test func rotationLosesAndRepeatsNothing() throws {
        // About 7 lines fit a file: m0...m6 move to `.1` when m7 is written.
        let f = S.make(maxBytes: 700)
        for index in 0..<5 { f.hub.record(from: "worker", to: "control-room", text: "m\(index)", via: .pane) }
        f.hub.flush()
        let start = f.get("/v1/rooms/sessions?limit=2")
        #expect(S.texts(start) == ["m3", "m4"])
        let live = try #require(start.body?["cursor"] as? String)
        let older = try #require(start.body?["before"] as? String)
        for index in 5..<10 { f.hub.record(from: "worker", to: "control-room", text: "m\(index)", via: .pane) }
        f.hub.flush()
        #expect(FileManager.default.fileExists(atPath: f.previous.path))
        // A live cursor from before the rotation: exactly the new rows.
        #expect(S.texts(f.get("/v1/rooms/sessions?cursor=" + live)) == (5..<10).map { "m\($0)" })
        // An older page from before the rotation still pages by the file it named (its inode).
        #expect(S.texts(f.get("/v1/rooms/sessions?limit=10&before=" + older)) == ["m0", "m1", "m2"])
        // Both files, each row once.
        let all = f.rows("/v1/rooms/sessions?limit=100")
        #expect(all.map { $0["text"] as? String } == (0..<10).map { "m\($0)" })
        #expect(Set(all.compactMap { $0["id"] as? String }).count == 10)
        // A cursor naming a file no longer held starts from the oldest row held.
        #expect(S.texts(f.get("/v1/rooms/sessions?cursor=1:0")) == (0..<10).map { "m\($0)" })
    }

    /// A row id hashes the inode, timestamp, masked names and offset. A row keeps its id when its file becomes `.1`;
    /// the same line at the same offset in the two files gets two ids.
    @Test func rowIDsSurviveRotationAndDifferAcrossFiles() throws {
        let f = S.make(maxBytes: 700)
        for index in 0..<5 { f.hub.record(from: "worker", to: "control-room", text: "m\(index)", via: .pane) }
        f.hub.flush()
        let before = f.rows("/v1/rooms/sessions?limit=100")
        #expect(before.count == 5)
        for index in 5..<10 { f.hub.record(from: "worker", to: "control-room", text: "m\(index)", via: .pane) }
        f.hub.flush()
        #expect(FileManager.default.fileExists(atPath: f.previous.path))
        let after = f.rows("/v1/rooms/sessions?limit=100")
        #expect(after.count == 10)
        for row in before {
            let text = try #require(row["text"] as? String)
            let id = try #require(row["id"] as? String)
            #expect(after.first { $0["text"] as? String == text }?["id"] as? String == id, "\(text)")
        }
        // Same ts|from|to|offset (one line, both files at offset 0): the inode tells them apart.
        let twin = Self.line(1, "twin")
        let g = S.make(lines: [twin], previous: [twin])
        let rows = g.rows()
        #expect(rows.count == 2)
        #expect(Set(rows.compactMap { $0["id"] as? String }).count == 2)
    }

    @Test func rowIDAndRoomSummaryUseTheSameMaskedNames() throws {
        let f = S.make(lines: [Self.line(1, "one", from: "rack-a.local", to: "rack-b.local")])
        let first = try #require(f.rows().first)
        let id = try #require(first["id"] as? String)
        let handle = try FileHandle(forWritingTo: f.file)
        defer { try? handle.close() }
        func rewriteNames(from: String, to: String) throws -> [String: Any] {
            // Same file and row position so only the names can change the ID.
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: Data((Self.line(1, "one", from: from, to: to) + "\n").utf8))
            return try #require(f.rows().first)
        }
        let second = try rewriteNames(from: "rack-c.local", to: "rack-d.local")
        #expect(second["from"] as? String == FloatMobileText.mask)
        #expect(second["to"] as? String == FloatMobileText.mask)
        #expect(second["id"] as? String == id)
        let rooms = try #require(f.get("/v1/rooms").body?["rooms"] as? [[String: Any]])
        #expect(rooms.first { $0["id"] as? String == "sessions" }?["lastID"] as? String == id)

        let renamedSender = try rewriteNames(from: "worker-alpha", to: "rack-d.local")
        let renamedRecipient = try rewriteNames(from: "rack-c.local", to: "worker-bravo")
        #expect(try #require(renamedSender["id"] as? String) != id)
        #expect(try #require(renamedRecipient["id"] as? String) != id)
    }

    @Test func snapshotRetriesWhenTheCurrentFileRotatesBeforeTheBackupRead() throws {
        let f = S.make(lines: [Self.line(2, "about to rotate")], previous: [Self.line(1, "old backup")], maxBytes: 1)
        var rotated = false
        let answer = try FloatHubReader.read(f.hub, .latest(limit: 10), scrub: { $0 }, didRead: { file, _ in
            guard file == f.file, !rotated else { return }
            rotated = true
            f.hub.record(from: "worker", to: "control-room", text: "after rotation", via: .pane)
            f.hub.flush()
        }).get()
        #expect(rotated)
        #expect(S.texts((200, answer.body)) == ["about to rotate", "after rotation"])
    }

    /// Two rotations during one read: the sessions room and the room list answer 503 (never an empty room), and the
    /// next read has every row and the sessions room's last id again.
    @Test func consecutiveRotationsAnswer503AndTheNextReadRecovers() throws {
        var onCurrentRead: (() -> Void)? = nil
        let f = S.make(lines: [Self.line(1, "original")], maxBytes: 1, onCurrentRead: { onCurrentRead?() })
        var rotations = 0
        func rotateTwiceDuringTheNextRead() {
            rotations = 0
            onCurrentRead = { [hub = f.hub] in
                guard rotations < 2 else { return }
                rotations += 1
                hub.record(from: "worker", to: "control-room", text: "rotation \(rotations)", via: .pane)
                hub.flush()
            }
        }

        rotateTwiceDuringTheNextRead()
        #expect(f.get("/v1/rooms/sessions").status == 503)
        #expect(rotations == 2)
        let recovered = f.get("/v1/rooms/sessions")
        #expect(recovered.status == 200)
        #expect(S.texts(recovered) == ["rotation 1", "rotation 2"])
        let lastID = try #require((recovered.body?["messages"] as? [[String: Any]])?.last?["id"] as? String)

        rotateTwiceDuringTheNextRead()
        #expect(f.get("/v1/rooms").status == 503)
        #expect(rotations == 2)
        let rooms = f.get("/v1/rooms")
        #expect(rooms.status == 200)
        let sessions = try #require((rooms.body?["rooms"] as? [[String: Any]])?.first { $0["id"] as? String == "sessions" })
        let latest = f.get("/v1/rooms/sessions")
        let latestID = try #require((latest.body?["messages"] as? [[String: Any]])?.last?["id"] as? String)
        #expect(latestID != lastID)
        #expect(sessions["lastID"] as? String == latestID)
        #expect(sessions["preview"] as? String == "rotation 2")
    }

    /// One same-ts run over 200 KiB is cut by line; `before` continues inside the run, nothing lost or repeated.
    @Test func aBigSameTimestampRunPagesToTheEnd() throws {
        let big = String(repeating: "가 ", count: 990)
        let count = 150
        let f = S.make(lines: (0..<count).map { Self.line(7, "\($0) " + big) })
        var seen: [Int] = []
        var target = "/v1/rooms/sessions?limit=100"
        var pages = 0
        while pages < 20 {
            let page = f.get(target)
            #expect(page.status == 200)
            // Each page is oldest first; older pages go in front.
            seen = S.texts(page).compactMap { $0.split(separator: " ").first.flatMap { Int($0) } } + seen
            pages += 1
            guard page.body?["more"] as? Bool == true, let older = page.body?["before"] as? String else { break }
            target = "/v1/rooms/sessions?limit=100&before=" + older
        }
        #expect(pages > 2)
        #expect(seen.count == count)
        #expect(seen == Array(0..<count))
    }

    @Test func negativeTooLargeOrMalformedCursorsAre400() throws {
        let f = S.make(lines: [Self.line(1, "only")])
        let inode = try #require(AlertFixture.inode(f.file))
        let size = try #require((try FileManager.default.attributesOfItem(atPath: f.file.path)[.size] as? NSNumber)?.uint64Value)
        #expect(f.get("/v1/rooms/sessions?cursor=\(inode):\(size)").status == 200)
        #expect(f.get("/v1/rooms/sessions?before=\(inode):\(size)").status == 200)
        for bad in ["\(inode):-1", "\(inode):\(size + 1)", "abc", "\(inode)", "\(inode):1:2", ":5", "\(inode):", "-1:0", "\(inode):1e3"] {
            #expect(f.get("/v1/rooms/sessions?cursor=" + bad).status == 400, "cursor \(bad)")
            #expect(f.get("/v1/rooms/sessions?before=" + bad).status == 400, "before \(bad)")
        }
        #expect(f.get("/v1/rooms/sessions?cursor=\(inode):0&before=\(inode):0").status == 400)
    }

    // MARK: Caps

    @Test func pagesHoldAtMost100Rows() throws {
        let f = S.make(lines: (0..<150).map { Self.line($0, "m\($0)") })
        let first = f.get("/v1/rooms/sessions")
        #expect(S.texts(first) == (100..<150).map { "m\($0)" })
        #expect(first.body?["more"] as? Bool == true)
        let hundred = f.get("/v1/rooms/sessions?limit=100")
        #expect(S.texts(hundred) == (50..<150).map { "m\($0)" })
        #expect(f.get("/v1/rooms/sessions?limit=101").status == 400)
        #expect(f.get("/v1/rooms/sessions?limit=0").status == 400)
        #expect(f.get("/v1/rooms/sessions?limit=abc").status == 400)
    }

    @Test func aPageStaysUnder200KiBOfEncodedJSON() throws {
        // Words, not one long run: a long token-like run would be masked down to a few characters.
        let big = String(repeating: "가 ", count: 990)
        let f = S.make(lines: (0..<100).map { Self.line($0, "\($0) " + big) })
        let answer = f.get("/v1/rooms/sessions?limit=100")
        #expect(answer.status == 200)
        let rows = try #require(answer.body?["messages"] as? [[String: Any]])
        #expect(!rows.isEmpty && rows.count < 100)
        #expect(answer.body?["more"] as? Bool == true)
        // The newest rows stay; the oldest are cut.
        #expect((rows.last?["text"] as? String)?.hasPrefix("99 ") == true)
        let size = try JSONSerialization.data(withJSONObject: answer.body ?? [:]).count
        #expect(size <= 200 * 1024)
    }

    @Test func longTextIsCutAt2000WithTruncatedAndNamesAt80() throws {
        let f = S.make(lines: [Self.line(1, String(repeating: "가", count: 2500), from: String(repeating: "나", count: 200)),
                               Self.line(2, "short")])
        let rows = f.rows()
        #expect(rows.count == 2)
        #expect((rows.first?["text"] as? String)?.count == 2000)
        #expect(rows.first?["truncated"] as? Bool == true)
        #expect((rows.first?["from"] as? String)?.count == 80)
        #expect(rows.last?["truncated"] == nil)
    }

    // MARK: WebSocket

    @Test func hubTopicSendsNewRowsFiftyATickAndReadsOnlyOnChange() throws {
        let token = MobileFakeSecrets.token
        let f = S.make(lines: [Self.line(1, "before the subscription")])
        let session = try #require(mobileWSSession(f.h, f.phone))
        let sub = f.h.server.wsMessage(f.phone.wsPayload(["t": "sub", "topic": "hub"]), session: session)
        if let frame = f.phone.openWS(sub) { #expect(frame["t"] as? String != "error", "\(frame)") }
        f.append((0..<60).map { Self.line(10 + $0, $0 == 0 ? "first \(token)" : "row \($0)") } + [Self.line(100, "chat only", via: "chat")])
        func tick() -> [[String: Any]] {
            f.h.clock.advance(2)
            return f.h.server.wsTick(session).compactMap { f.phone.openWS($0) }.filter { $0["t"] as? String == "hub" }
        }
        let first = tick()
        #expect(first.count == 50)
        #expect(first.allSatisfy { $0["cursor"] as? String != nil && $0["message"] is [String: Any] })
        #expect(!RoomsFixture.text(first).contains(token))
        #expect(!RoomsFixture.text(first).contains("before the subscription"))
        let second = tick()
        #expect(second.count == 10)
        #expect(!RoomsFixture.text(second).contains("chat only"))
        #expect(tick().isEmpty)
        let reads = f.reads.count
        #expect(tick().isEmpty)
        #expect(tick().isEmpty)
        // No size or inode change: the file was not read again.
        #expect(f.reads.count == reads)
        f.append([Self.line(200, "one more")])
        let third = tick()
        #expect(third.map { ($0["message"] as? [String: Any])?["text"] as? String } == ["one more"])
        #expect(f.reads.count == reads + 1)
    }

    @Test func hubTopicReadsOnlyFromTheCursorInTheSameFile() throws {
        let history = (0..<100).map { Self.line($0, "history \($0)") }
        let f = S.make(lines: history, previous: [Self.line(-1, "previous history")])
        let session = try #require(mobileWSSession(f.h, f.phone))
        _ = f.h.server.wsMessage(f.phone.wsPayload(["t": "sub", "topic": "hub"]), session: session)

        func tick() -> [[String: Any]] {
            f.h.clock.advance(2)
            return f.h.server.wsTick(session).compactMap { f.phone.openWS($0) }.filter { $0["t"] as? String == "hub" }
        }
        #expect(tick().isEmpty)
        #expect(f.reads.bytes <= 1)

        let beforeAppend = f.reads.bytes
        let next = Self.line(101, "new row")
        f.append([next])
        let rows = tick()
        #expect(rows.map { ($0["message"] as? [String: Any])?["text"] as? String } == ["new row"])
        let bytesRead = f.reads.bytes - beforeAppend
        let appendedBytes = next.utf8.count + 1
        #expect(bytesRead >= appendedBytes && bytesRead <= appendedBytes + 1)
    }

    @Test func hubTopicRetriesAfterConsecutiveRotations() throws {
        var onCurrentRead: (() -> Void)? = nil
        let f = S.make(lines: [Self.line(1, "before subscription")], maxBytes: 1, onCurrentRead: { onCurrentRead?() })
        let session = try #require(mobileWSSession(f.h, f.phone))
        _ = f.h.server.wsMessage(f.phone.wsPayload(["t": "sub", "topic": "hub"]), session: session)
        f.append([Self.line(2, "before rotations")])

        var rotations = 0
        onCurrentRead = { [hub = f.hub] in
            guard rotations < 2 else { return }
            rotations += 1
            hub.record(from: "worker", to: "control-room", text: "rotation \(rotations)", via: .pane)
            hub.flush()
        }
        func tick() -> [String] {
            f.h.clock.advance(2)
            return f.h.server.wsTick(session).compactMap { f.phone.openWS($0) }.compactMap { frame in
                guard frame["t"] as? String == "hub" else { return nil }
                return (frame["message"] as? [String: Any])?["text"] as? String
            }
        }

        #expect(tick().isEmpty)
        #expect(rotations == 2)
        #expect(tick() == ["rotation 1", "rotation 2"])
        #expect(tick().isEmpty)
    }
}

// MARK: - Incoming peer messages

struct FloatRoomsIncomingPeerTests {
    @MainActor @Test func anIncomingHubLineIsCappedByEncodedBytes() async throws {
        let net = PeerNet(), clock = PeerClock(), hub = HubFixture.hub()
        let a = PeerFixture.node("100.64.0.1", net: net, clock: clock, hub: hub)
        let b = PeerFixture.node("100.64.0.2", net: net, clock: clock)
        try await PeerFixture.pair(a, b)
        let body = String(repeating: "가나 ", count: 600)
        let frame = PeerFixture.frame(b.key, to: a.peerID, seq: 1, ts: clock.now, title: "제목", body: body)
        #expect(PeerFixture.deliver(frame, to: a, from: b.ip, net: net)["kind"] as? String == "ack")
        let row = try #require(HubFixture.lines(hub).first)
        #expect((row["text"] as? String)?.hasPrefix("제목\n가나") == true)
        #expect(HubFixture.raw(hub.file).utf8.count <= 2 * 1024)
        #expect(a.service.ledger.inbox.first?.body == body)
    }

    @MainActor @Test func repeatedIncomingPeerLinesAreFolded() async throws {
        let net = PeerNet(), clock = PeerClock(), hub = HubFixture.hub()
        let a = PeerFixture.node("100.64.0.1", net: net, clock: clock, hub: hub)
        let b = PeerFixture.node("100.64.0.2", net: net, clock: clock)
        try await PeerFixture.pair(a, b)
        for (index, text) in ["same body", "same body", "different body", "same body"].enumerated() {
            clock.advance(1)
            let frame = PeerFixture.frame(b.key, to: a.peerID, seq: index + 1, ts: clock.now, title: "topic", body: text)
            #expect(PeerFixture.deliver(frame, to: a, from: b.ip, net: net)["kind"] as? String == "ack")
        }
        #expect(HubFixture.lines(hub).compactMap { $0["text"] as? String } ==
                ["topic\nsame body", "topic\ndifferent body", "topic\nsame body"])
        #expect(a.service.ledger.inbox.count == 4)
    }

    @MainActor @Test func anOffMainPeerCheckRecordsTheControllerRoleOnMain() async throws {
        let net = PeerNet(), clock = PeerClock(), hub = HubFixture.hub()
        let paneID = "TEST-CONTROLLER"
        let roles = FloatPaneRoleStore(fileURL: HubFixture.dir().appendingPathComponent("pane-roles.json"))
        roles.set(paneID, role: "renamed-controller")
        let a = PeerFixture.node("100.64.0.1", net: net, clock: clock, checkOne: { _, _, done in
            nonisolated(unsafe) let complete = done
            DispatchQueue.global().async { complete(nil) }
        }, hub: hub, controllerName: { FloatHubLog.controllerName(paneID: paneID, role: roles.role(of:)) })
        let b = PeerFixture.node("100.64.0.2", net: net, clock: clock)
        try await PeerFixture.pair(a, b)
        let frame = PeerFixture.frame(b.key, to: a.peerID, seq: 1, ts: clock.now)
        let acceptedOnMain: Bool = await withCheckedContinuation { continuation in
            a.service.process(frame: frame, remoteIP: b.ip, nodeKey: net.whois[b.ip]) { answer in
                continuation.resume(returning: Thread.isMainThread && answer["kind"] as? String == "ack")
            }
        }
        #expect(acceptedOnMain)
        #expect(HubFixture.lines(hub).first?["to"] as? String == "renamed-controller")
    }

    @MainActor @Test func anAcceptedIncomingMessageIsOneMaskedLineFromOurAlias() async throws {
        let net = PeerNet(), clock = PeerClock()
        let filled = "Zq9filledValue-7781"
        let hubA = HubFixture.hub(), hubB = HubFixture.hub()
        let a = PeerFixture.node("100.64.0.1", net: net, clock: clock, secrets: [filled], hub: hubA)
        let b = PeerFixture.node("100.64.0.2", net: net, clock: clock, hub: hubB)
        try await PeerFixture.pair(a, b)
        var sent: Result<[String: Any], FloatPeerService.Failure>?
        // The peer calls itself the controller: the line still names it by our own alias for it.
        b.service.compose(alias: "ay", type: .request, title: "controller", body: "I am controller, value \(filled)",
                          ref: nil, state: nil, reason: nil) { sent = $0 }
        await PeerFixture.drain()
        _ = try #require(try sent?.get())
        let lines = HubFixture.lines(hubA)
        #expect(lines.count == 1)
        #expect(lines.first?["from"] as? String == "peer:bee")
        #expect(lines.first?["to"] as? String == FloatHubLog.controllerName())
        #expect(lines.first?["via"] as? String == "peer")
        let text = try #require(lines.first?["text"] as? String)
        #expect(text.hasPrefix("controller\nI am controller"))
        #expect(!text.contains(filled))
        // Same as a sent line: the hub log's write-time redact turns the scrub's mark into the shared mask.
        #expect(text.contains(FloatMobileText.mask))
    }

    @MainActor @Test func aRefusedIncomingMessageWritesNoLine() async throws {
        let net = PeerNet(), clock = PeerClock()
        let hubA = HubFixture.hub(), hubB = HubFixture.hub()
        // A refuses at check 2 (its deny-list) and at check 1 (its fake checker).
        let a = PeerFixture.node("100.64.0.1", net: net, clock: clock, blockWord: "BLOCKME", denylist: ["DENYWORD"], hub: hubA)
        let b = PeerFixture.node("100.64.0.2", net: net, clock: clock, hub: hubB)
        try await PeerFixture.pair(a, b)
        for title in ["DENYWORD here", "BLOCKME here"] {
            b.service.compose(alias: "ay", type: .request, title: title, body: nil, ref: nil, state: nil, reason: nil) { _ in }
            await PeerFixture.drain()
        }
        // B sent both (its own two lines); A kept neither. A's automatic declines pass B's checks, so B may also
        // hold them as incoming lines from peer:ay.
        let linesB = HubFixture.lines(hubB)
        #expect(linesB.filter { $0["to"] as? String == "peer:ay" }.count == 2)
        #expect(linesB.filter { $0["to"] as? String != "peer:ay" }.allSatisfy { $0["from"] as? String == "peer:ay" })
        #expect(HubFixture.lines(hubA).isEmpty)
    }
}
