import Darwin
import Foundation
import Testing
@testable import Ghostty

// Rooms: one shared internal-address mask (`FloatMobileText.redactInternal`, used by the alerts store and the
// sessions room) and `GET /v1/rooms`, the room list summary. Every file lives in a temp folder.

enum RoomsFixture {
    static let base = Date(timeIntervalSince1970: 1_800_000_000)

    /// An address built at run time (no literal address in the source).
    static var email: String { "user" + "@" + "example.com" }

    static func temp(_ name: String) -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("float-\(name)-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func hubLine(_ at: Date, _ from: String, _ to: String, _ text: String, via: String = "pane") -> String {
        let object: [String: Any] = ["ts": FloatEventRecord.iso(at, fractional: true), "from": from, "to": to, "text": text, "via": via]
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// Writes hub lines as FloatHubLog would leave them: a regular file, mode 0600.
    static func writeHub(_ url: URL, _ lines: [String]) {
        try! Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        chmod(url.path, 0o600)
    }

    static func text(_ object: Any?) -> String {
        guard let object, let data = try? JSONSerialization.data(withJSONObject: object) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - redactInternal

struct FloatRedactInternalTests {
    typealias F = RoomsFixture
    static let mask = FloatMobileText.mask

    @Test func masksEachInternalPattern() {
        let cases: [(input: String, secret: String)] = [
            ("ping 10.1.2.3 now", "10.1.2.3"),
            ("addr fe80::1c2b:3a4d now", "fe80::1c2b:3a4d"),
            ("full 2001:db8:0:0:0:0:2:1 here", "2001:db8:0:0:0:0:2:1"),
            ("mail \(F.email) please", F.email),
            ("open box-1.tail1234.ts.net now", "box-1.tail1234.ts.net"),
            ("print to printer.local today", "printer.local"),
            ("nas.lan is full", "nas.lan"),
            ("db.corp.internal answers", "db.corp.internal"),
            ("router.home.arpa rebooted", "router.home.arpa"),
            ("see http://localhost:8080/admin now", "localhost:8080"),
            ("api 127.0.0.1:3000/v1 up", "127.0.0.1:3000"),
        ]
        for item in cases {
            let out = FloatMobileText.redactInternal(item.input)
            #expect(!out.contains(item.secret), "\(item.input) → \(out)")
            #expect(out.contains(Self.mask), "\(item.input) → \(out)")
        }
    }

    @Test func homePathsBecomeTilde() {
        let out = FloatMobileText.redactInternal("edit /Users/someone/project/a.swift now")
        #expect(out == "edit ~/project/a.swift now")
        #expect(!out.contains("someone"))
    }

    @Test(arguments: [
        ("open /Users/avery", "open ~"),
        ("open (/home/avery)", "open (~)"),
        ("edit /home/avery/project", "edit ~/project"),
        (#"open C:\Users\Avery"#, "open ~"),
        (#"edit c:\users\Avery\project"#, #"edit ~\project"#),
        (#"edit c:\users\Avery Lee\project"#, #"edit ~\project"#),
        (#"see "C:\Users\Avery Lee" now"#, #"see "~" now"#),
        (#"see 'C:\Users\Avery Lee' now"#, "see '~' now"),
        (#"open C:\Users\O'Brien\project"#, #"open ~\project"#),
        (#"open C:\Users\O'Brien"#, "open ~"),
        (#"edit /home/Avery\ Lee/project"#, "edit ~/project"),
        (#"cd "/Users/Avery Lee/project""#, #"cd "~/project""#),
        (#"cd '/home/Avery Lee'"#, "cd '~'"),
        ("open /Volumes/Private", "open " + FloatMobileText.mask),
        ("open /Volumes/Private/project", "open " + FloatMobileText.mask + "/project"),
        (#"open "/Volumes/Team Drive/project""#, "open \"" + FloatMobileText.mask + "/project\""),
        (#"open /Volumes/Team\ Drive/Private\ Project, next"#, "open " + FloatMobileText.mask + #"/Private\ Project, next"#),
        ("ping build.team.corp.", "ping " + FloatMobileText.mask + "."),
        ("ping build.localdomain", "ping " + FloatMobileText.mask),
        ("listen ::1", "listen " + FloatMobileText.mask),
        ("listen [::1]:80", "listen [" + FloatMobileText.mask + "]:80"),
    ])
    func masksAdditionalInternalAddresses(input: String, expected: String) {
        #expect(FloatMobileText.redactInternal(input) == expected)
    }

    /// A path followed by a sentence: only the name goes, the words after it stay.
    @Test(arguments: [
        (#"open C:\Users\Avery Lee\project is ready, see the log."#, #"open ~\project is ready, see the log."#),
        (#"files in C:\Users\avery. Then more words here."#, "files in ~. Then more words here."),
        ("see /Users/avery. Next", "see ~. Next"),
        ("open /Users/avery and then src/x", "open ~ and then src/x"),
        ("copy to /Volumes/Backup and then check the log", "copy to " + FloatMobileText.mask + " and then check the log"),
        (#"cd "/Users/avery and the rest of a sentence"#, #"cd "~ and the rest of a sentence"#),
        ("GET /api/users/42/profile", "GET /api/users/42/profile"),
    ])
    func pathMasksLeaveTheFollowingTextAlone(input: String, expected: String) {
        #expect(FloatMobileText.redactInternal(input) == expected)
    }

    /// Documented limit: an unquoted, unescaped space cannot be told apart from the next word, so it ends the name.
    @Test func anUnquotedUnescapedSpaceEndsTheName() {
        #expect(FloatMobileText.redactInternal("open /Users/Avery Lee/project") == "open ~ Lee/project")
        #expect(FloatMobileText.redactInternal(#"open C:\Users\Avery Lee now"#) == "open ~ Lee now")
    }

    @Test func leavesDotlessSSHAliasesAlone() {
        let command = "ssh studio-box"
        #expect(FloatMobileText.redactInternal(command) == command)
    }

    @Test func leavesOrdinaryTextAlone() {
        let plain = ["hello world, 안녕", "/tmp/project/file.txt", "/var/log/system.log", "at 12:30:45 sharp", "release v2.0.1",
                     "not an ip 1.2.3.400", "uuid a1b2c3d4-", "ratio 3:2"]
        for text in plain {
            #expect(FloatMobileText.redactInternal(text) == text, "\(text)")
        }
    }

    @Test func leadingZeroOctetsAreStillAnAddress() {
        let out = FloatMobileText.redactInternal("from 010.000.000.001 and 192.168.001.020 now")
        #expect(out == "from \(Self.mask) and \(Self.mask) now")
        // Values over 255 stay text even with three digits per part.
        #expect(FloatMobileText.redactInternal("not 010.000.000.256") == "not 010.000.000.256")
    }

    @Test func alertsStillMaskEverythingTheirOldPatternsMasked() throws {
        // The alerts' earlier, simpler IPv4 and email patterns.
        let oldIPv4 = try NSRegularExpression(pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#)
        let oldEmail = try NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)
        let inputs = ["host 010.000.000.001 up", "dot .10.0.0.1 here", "five 1.2.3.4.5 parts", "big 1.2.3.400 part",
                      "plain 192.168.1.20 ip", "mail \(F.email) now"]
        for input in inputs {
            let out = FloatAlerts.mask(input)
            let old = [oldIPv4, oldEmail].flatMap { regex in
                regex.matches(in: input, range: NSRange(input.startIndex..., in: input)).compactMap { Range($0.range, in: input).map { String(input[$0]) } }
            }
            #expect(!old.isEmpty, "\(input)")
            for secret in old {
                #expect(!out.contains(secret), "\(input) → \(out)")
            }
            #expect(out.contains(FloatRedact.mask), "\(input) → \(out)")
        }
        // Through the store too.
        let store = FloatAlerts(directory: FileManager.default.temporaryDirectory.appendingPathComponent("float-alerts-\(UUID().uuidString)"),
                                now: { F.base })
        let row = try #require(AlertFixture.row(store.post(kind: "server", severity: "warn", title: "at 1.2.3.400",
                                                             body: inputs.joined(separator: ", "), dedupKey: nil, source: "test")))
        #expect(!row.title.contains("1.2.3.400"))
        for secret in ["010.000.000.001", "10.0.0.1", "1.2.3.4", "1.2.3.400", "192.168.1.20", F.email] {
            #expect(!row.body.contains(secret), "\(secret)")
        }
    }

    /// The email pattern must not go back to every start on a long line with no `@` (that once took seconds).
    @Test func aLongLineWithoutAtIsMaskedQuickly() {
        let line = String(repeating: "a", count: 16384)
        let started = Date()
        let out = FloatMobileText.redactInternal(line)
        let took = Date().timeIntervalSince(started)
        #expect(took < 0.2, "took \(took) s")
        #expect(out == line)
    }

    @Test func emailsAreStillMaskedAfterTheBound() {
        let local64 = String(repeating: "b", count: 64)
        let long = String(repeating: "a", count: 16384) + " mail " + F.email + " and " + local64 + "@" + "example.com end"
        let started = Date()
        let out = FloatMobileText.redactInternal(long)
        #expect(Date().timeIntervalSince(started) < 0.2)
        #expect(!out.contains(F.email), "\(out.suffix(120))")
        #expect(!out.contains("example.com"), "\(out.suffix(120))")
        #expect(out.hasSuffix(" end"))
        for input in ["mail \(F.email) now", "(\(F.email))", "first.last+tag" + "@" + "mail.example.co.kr"] {
            let masked = FloatMobileText.redactInternal(input)
            #expect(!masked.contains("@"), "\(input) → \(masked)")
            #expect(masked.contains(Self.mask), "\(input) → \(masked)")
        }
    }

    /// BSD netstat and tcpdump print `host.port`; a fifth dotted part must not hide the address.
    @Test func anAddressWithADottedPortIsMasked() {
        let cases: [(input: String, address: String)] = [
            ("tcp 10.0.0.5.22 ESTABLISHED", "10.0.0.5"),
            ("five 1.2.3.4.5 parts", "1.2.3.4"),
        ]
        for item in cases {
            let out = FloatMobileText.redactInternal(item.input)
            #expect(out.contains(Self.mask), "\(item.input) → \(out)")
            #expect(!out.contains(item.address), "\(item.input) → \(out)")
        }
    }

    @Test func invalidUTF8IsReplacedThenMasked() {
        var bytes = Data("ip 10.1.2.3 ".utf8)
        bytes.append(contentsOf: [0xFF, 0xFE])
        bytes.append(Data(" end".utf8))
        let out = FloatMobileText.redactInternal(bytes)
        #expect(out.contains("\u{FFFD}"))
        #expect(!out.contains("10.1.2.3"))
        #expect(out.contains(Self.mask))
        #expect(out.hasSuffix(" end"))
    }

    @Test func alertsUseTheSameSet() throws {
        let store = FloatAlerts(directory: FileManager.default.temporaryDirectory.appendingPathComponent("float-alerts-\(UUID().uuidString)"),
                                now: { F.base })
        let body = "down on box-1.tail1234.ts.net (fe80::1c2b:3a4d), log /Users/someone/x.log, mail \(F.email)"
        let row = try #require(AlertFixture.row(store.post(kind: "server", severity: "warn", title: "printer.local down",
                                                             body: body, dedupKey: nil, source: "test")))
        #expect(!row.title.contains("printer.local"))
        #expect(!row.body.contains("ts.net"))
        #expect(!row.body.contains("fe80::1c2b:3a4d"))
        #expect(!row.body.contains("/Users/someone"))
        #expect(row.body.contains("~/x.log"))
        #expect(!row.body.contains(F.email))
        // Alerts keep their own stored mask token.
        #expect(row.body.contains(FloatRedact.mask))
    }
}

// MARK: - GET /v1/rooms

struct FloatMobileRoomsListTests {
    typealias F = RoomsFixture

    static func ready(hubLines: [String]? = nil, alerts: Bool = true) -> (MobileHarness, FakePhone, FloatAlerts?, URL) {
        let dir = F.temp("rooms")
        let hubFile = dir.appendingPathComponent("messages.jsonl")
        if let hubLines { F.writeHub(hubFile, hubLines) }
        var made: FloatAlerts?
        let h = MobileHarness.make { env in
            env.hub = FloatHubLog(file: hubFile, now: { F.base })
            if alerts {
                let store = FloatAlerts(directory: dir.appendingPathComponent("alerts", isDirectory: true), now: env.now)
                env.alerts = store
                made = store
            }
        }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        return (h, phone, made, hubFile)
    }

    static func rooms(_ h: MobileHarness, _ phone: FakePhone) throws -> [[String: Any]] {
        let answer = FloatMobileScreenTests.get(h, phone, "/v1/rooms")
        #expect(answer.status == 200)
        return try #require(answer.body?["rooms"] as? [[String: Any]])
    }

    @Test func roomsIsAReadRoute() throws {
        let route = try #require(FloatMobileServer.route(method: "GET", path: "/v1/rooms"))
        #expect(route.name == "rooms")
        #expect(route.grade == .read)
        #expect(route.implemented)
        #expect(FloatMobileServer.route(method: "POST", path: "/v1/rooms") == nil)
    }

    @Test func threeSummariesRedactedAndSortedByLastTs() throws {
        let token = MobileFakeSecrets.token
        let (h, phone, alerts, _) = Self.ready(hubLines: [
            F.hubLine(F.base.addingTimeInterval(30), "worker", "control-room", "key \(token) on /Users/someone/x at 10.9.8.7"),
            // A newer chat-via line is not the sessions room's.
            F.hubLine(F.base.addingTimeInterval(40), "owner", "control-room", "chat line", via: "chat"),
        ])
        let store = try #require(alerts)
        h.clock.advance(10)
        _ = try #require(AlertFixture.row(AlertFixture.post(store, title: "disk on nas.lan low")))
        h.clock.advance(10)
        _ = try #require(FloatMobileChat(config: h.chatConfig, now: { h.clock.now })
            .postController(text: "build done on 10.1.2.3 " + String(repeating: "가", count: 120), replyTo: nil))
        let rooms = try Self.rooms(h, phone)
        #expect(rooms.map { $0["id"] as? String } == ["sessions", "controller", "alerts"])
        for room in rooms {
            #expect(Set(room.keys) == ["id", "title", "lastTs", "preview", "lastID"])
            #expect((room["title"] as? String)?.isEmpty == false)
            #expect((room["preview"] as? String)?.count ?? 0 <= 80)
            #expect(room["lastID"] as? String != nil)
        }
        let all = F.text(rooms)
        #expect(!all.contains(token))
        #expect(!all.contains("/Users/someone"))
        #expect(!all.contains("10.9.8.7"))
        #expect(!all.contains("10.1.2.3"))
        #expect(!all.contains("nas.lan"))
        #expect(!all.contains("chat line"))
        #expect((rooms[1]["preview"] as? String)?.count == 80)
    }

    @Test func tiesKeepTheFixedOrder() throws {
        let (h, phone, alerts, _) = Self.ready()
        let store = try #require(alerts)
        _ = try #require(AlertFixture.row(AlertFixture.post(store, title: "same time")))
        _ = try #require(FloatMobileChat(config: h.chatConfig, now: { h.clock.now }).postController(text: "same time", replyTo: nil))
        let rooms = try Self.rooms(h, phone)
        #expect(rooms.map { $0["id"] as? String } == ["controller", "alerts", "sessions"])
    }

    @Test func worksWithNoHubFileAndNoAlertsStore() throws {
        let (h, phone, _, hubFile) = Self.ready(alerts: false)
        #expect(!FileManager.default.fileExists(atPath: hubFile.path))
        let rooms = try Self.rooms(h, phone)
        #expect(rooms.count == 3)
        #expect(Set(rooms.compactMap { $0["id"] as? String }) == ["controller", "alerts", "sessions"])
        let sessions = try #require(rooms.first { $0["id"] as? String == "sessions" })
        #expect(sessions["lastTs"] is NSNull)
        #expect(sessions["preview"] is NSNull)
        #expect(sessions["lastID"] is NSNull)
    }

    @Test func readingTheListWritesNoEvent() throws {
        let (h, phone, _, _) = Self.ready()
        let before = h.events.all().count
        _ = try Self.rooms(h, phone)
        #expect(h.events.all().count == before)
    }
}
