import Foundation
import Testing
@testable import Ghostty

// The phone's top bar lists the computers (this Mac first, then hosts.json) through GET /v1/hosts.
// Only name, os, self, online and chat leave the Mac. Every file here is a temp file; the user's hosts.json is never read.

/// Records each background probe; `finish` ends the ones in flight.
final class MobileHostProbes {
    private let lock = NSLock()
    private var calls: [[String]] = []
    private var pending: [() -> Void] = []
    var count: Int { lock.lock(); defer { lock.unlock() }; return calls.count }
    var names: [[String]] { lock.lock(); defer { lock.unlock() }; return calls }
    func start(_ hosts: [FloatRemoteHost], _ done: @escaping () -> Void) {
        lock.lock(); calls.append(hosts.map(\.name)); pending.append(done); lock.unlock()
    }
    func finish() {
        lock.lock(); let all = pending; pending = []; lock.unlock()
        all.forEach { $0() }
    }
}

enum HostsFixture {
    static func file(_ json: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("float-hosts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("hosts.json")
        try Data(json.utf8).write(to: url)
        return url
    }

    /// Private markers that must never reach the phone.
    static let threeHosts = """
    {"hosts":[
      {"name":"mini","ssh":"secret-alias-mini","os":"macos","relayDir":"~/secret-relay","cdpPort":9333,
       "roles":["secret-role"],"capabilities":["panes","browser"]},
      {"name":"winbox","ssh":"secret-alias-win","os":"windows","roles":["gpu-role"]},
      {"name":"bad entry!","ssh":"x","os":"macos"},
      {"name":"linux1","ssh":"secret-alias-linux","os":"linux"}
    ]}
    """

    static func ready(file: URL?, online: [String: Bool] = [:], probes: MobileHostProbes = MobileHostProbes())
        -> (MobileHarness, FakePhone) {
        let h = MobileHarness.make { env in
            env.hostsFile = file
            env.hostOnline = { online[$0.name] }
            env.probeHosts = { probes.start($0, $1) }
        }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        return (h, phone)
    }

    static func hosts(_ h: MobileHarness, _ phone: FakePhone) throws -> [[String: Any]] {
        let answer = FloatMobileScreenTests.get(h, phone, "/v1/hosts")
        #expect(answer.status == 200)
        return try #require(answer.body?["hosts"] as? [[String: Any]])
    }
}

struct FloatMobileHostsTests {
    typealias F = HostsFixture

    @Test func routeIsReadGrade() throws {
        let route = try #require(FloatMobileServer.route(method: "GET", path: "/v1/hosts"))
        #expect(route.name == "hosts")
        #expect(route.grade == .read)
        #expect(route.implemented)
        #expect(FloatMobileServer.route(method: "POST", path: "/v1/hosts") == nil)
    }

    @Test func selfEntryComesFirst() throws {
        let (h, phone) = F.ready(file: try F.file(F.threeHosts))
        let rows = try F.hosts(h, phone)
        let first = try #require(rows.first)
        #expect(first["name"] as? String == "Test Mac")
        #expect(first["os"] as? String == "macos")
        #expect(first["self"] as? Bool == true)
        #expect(first["online"] as? Bool == true)
    }

    @Test func hostsComeInFileOrderWithOnlyPublicKeys() throws {
        let (h, phone) = F.ready(file: try F.file(F.threeHosts))
        let rows = try F.hosts(h, phone)
        // The loader drops "bad entry!"; the rest keep the file order.
        #expect(rows.map { $0["name"] as? String } == ["Test Mac", "mini", "winbox", "linux1"])
        #expect(rows.map { $0["os"] as? String } == ["macos", "macos", "windows", "linux"])
        #expect(rows.dropFirst().allSatisfy { $0["self"] as? Bool == false })
        for row in rows {
            #expect(Set(row.keys) == ["name", "os", "self", "online", "chat"])
            #expect(row["online"] is Bool)
        }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: ["hosts": rows]), as: UTF8.self)
        for marker in ["secret-alias", "secret-relay", "secret-role", "gpu-role", "9333", "relayDir", "ssh", "cdpPort",
                       "roles", "capabilities"] {
            #expect(!text.contains(marker), "\(marker)")
        }
    }

    @Test func missingOrUnreadableFileAnswersSelfOnly() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("float-hosts-missing-\(UUID().uuidString).json")
        let (h, phone) = F.ready(file: missing)
        let rows = try F.hosts(h, phone)
        #expect(rows.count == 1)
        #expect(rows.first?["self"] as? Bool == true)
        let (h2, phone2) = F.ready(file: try F.file("not json"))
        #expect(try F.hosts(h2, phone2).count == 1)
        let (h3, phone3) = F.ready(file: nil)
        #expect(try F.hosts(h3, phone3).count == 1)
    }

    @Test func atMostEightHosts() throws {
        let entries = (1...12).map { #"{"name":"h\#($0)","ssh":"alias\#($0)","os":"linux"}"# }.joined(separator: ",")
        let (h, phone) = F.ready(file: try F.file(#"{"hosts":["# + entries + "]}"))
        let rows = try F.hosts(h, phone)
        #expect(rows.count == 8)
        #expect(rows.first?["self"] as? Bool == true)
        #expect(rows.last?["name"] as? String == "h7")
    }

    @Test func signKeySessionCanReadItAndNoEventIsWritten() throws {
        let (h, phone) = F.ready(file: try F.file(F.threeHosts))
        let before = h.events.types()
        let response = h.server.handle(phone.request("GET", "/v1/hosts", key: "n", now: h.clock.now), remoteIP: phone.ip).response
        #expect(response.status == 200)
        let body = try #require(phone.open(response, seq: phone.seq))
        #expect((body["hosts"] as? [Any])?.isEmpty == false)
        #expect(h.events.types() == before)
    }

    // MARK: online (cached probe, never inside the request)

    @Test func onlineComesFromTheCacheAndIsFalseWithoutOne() throws {
        let (h, phone) = F.ready(file: try F.file(F.threeHosts), online: ["mini": true, "winbox": false])
        let rows = try F.hosts(h, phone)
        #expect(rows.map { $0["online"] as? Bool } == [true, true, false, false])
    }

    @Test func firstCallStartsExactlyOneProbeAndASecondWithinTwoMinutesDoesNot() throws {
        let probes = MobileHostProbes()
        let (h, phone) = F.ready(file: try F.file(F.threeHosts), probes: probes)
        let first = try F.hosts(h, phone)
        #expect(first.dropFirst().allSatisfy { $0["online"] as? Bool == false })
        #expect(probes.count == 1)
        #expect(probes.names.first == ["mini", "winbox", "linux1"])
        // Still running after 2 minutes: never stacked.
        h.clock.advance(150)
        _ = try F.hosts(h, phone)
        #expect(probes.count == 1)
        // Finished and the last start is over 2 minutes old: a new one.
        probes.finish()
        _ = try F.hosts(h, phone)
        #expect(probes.count == 2)
        // Finished, but within 2 minutes of that start: none.
        probes.finish()
        h.clock.advance(60)
        _ = try F.hosts(h, phone)
        #expect(probes.count == 2)
        h.clock.advance(61)
        _ = try F.hosts(h, phone)
        #expect(probes.count == 3)
    }

    @Test func noOtherHostsMeansNoProbe() throws {
        let probes = MobileHostProbes()
        let (h, phone) = F.ready(file: try F.file(#"{"hosts":[]}"#), probes: probes)
        _ = try F.hosts(h, phone)
        #expect(probes.count == 0)
    }
}

struct FloatMobileHostChatTests {
    private static let hosts = """
    {"hosts":[
      {"name":"mini","ssh":"mini-alias","os":"macos","roles":["lead","helper"],"controllerRole":"LEAD"},
      {"name":"nocontroller","ssh":"other-alias","os":"linux","roles":["other"]},
      {"name":"norelay","ssh":"no-relay-alias","os":"linux","roles":["no-relay"],"controllerRole":"no-relay","relayDir":null}
    ]}
    """
    private let chat = "/v1/hosts/mini/chat"
    private let messages = "/v1/hosts/mini/messages"
    private let clientID = "11111111-2222-3333-4444-555555555555"

    private final class Relay: FloatRemoteRunning {
        var sent: [Data] = []
        var polled: [[String]] = []
        var reachable = true
        var outbox = ""
        func run(_ executable: URL, _ arguments: [String], stdin: Data?, timeout: TimeInterval) -> FloatRemoteRunResult {
            if let stdin { sent.append(stdin) } else { polled.append(arguments) }
            return .init(status: reachable ? 0 : 255, stdout: Data(outbox.utf8), stderr: Data())
        }
    }

    private func ready(_ relay: Relay) throws -> (MobileHarness, FakePhone) {
        let file = try HostsFixture.file(Self.hosts)
        let h = MobileHarness.make { env in
            env.hostsFile = file
            env.remoteRunner = relay
            env.remoteSecrets = { ["test-private-marker"] }
            env.scrub = { $0.replacingOccurrences(of: "test-private-marker", with: "•••") }
        }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        return (h, phone)
    }

    private func send(_ h: MobileHarness, _ phone: FakePhone, text: String, path: String? = nil,
                      key: String = "b") -> (status: Int, body: [String: Any]?) {
        let request = phone.request("POST", path ?? messages, json: ["text": text, "clientID": clientID], key: key, now: h.clock.now)
        let response = h.server.handle(request, remoteIP: phone.ip).response
        return (response.status, phone.open(response, seq: phone.seq))
    }

    @Test func routeGradesAndBiometricDenial() throws {
        #expect(FloatMobileServer.route(method: "GET", path: chat)?.grade == .read)
        #expect(FloatMobileServer.route(method: "POST", path: messages)?.grade == .write)
        let relay = Relay()
        let (h, phone) = try ready(relay)
        let answer = send(h, phone, text: "hello", key: "n")
        #expect(answer.status == 403)
        #expect((answer.body?["error"] as? [String: String])?["code"] == "biometric_required")
        #expect(relay.sent.isEmpty)
        #expect(FloatMobileScreenTests.get(h, phone, chat).status == 200)
        let rows = try HostsFixture.hosts(h, phone)
        #expect(rows.map { $0["chat"] as? Bool } == [true, true, false, false])
        #expect(rows.allSatisfy { $0["controllerRole"] == nil })
    }

    @Test func controllerRoleMustBelongToTheHostAfterRoleDeduplication() {
        let config = FloatRemoteHosts.parse(Data("""
        {"hosts":[
          {"name":"first","ssh":"first-alias","os":"macos","roles":["lead"],"controllerRole":"LEAD"},
          {"name":"second","ssh":"second-alias","os":"macos","roles":["lead"],"controllerRole":"lead"},
          {"name":"third","ssh":"third-alias","os":"linux","roles":["helper"],"controllerRole":"lead"}
        ]}
        """.utf8))
        #expect(config.hosts.map(\.controllerRole) == ["lead", nil, nil])
    }

    @Test func hostsWithoutChatReturn404() throws {
        let relay = Relay()
        let (h, phone) = try ready(relay)
        for host in ["nocontroller", "norelay", "missing"] {
            #expect(FloatMobileScreenTests.get(h, phone, "/v1/hosts/\(host)/chat").status == 404)
            #expect(send(h, phone, text: "hello", path: "/v1/hosts/\(host)/messages").status == 404)
        }
        #expect(relay.sent.isEmpty)
    }

    @Test func refusesSecretBeforeRelay() throws {
        let relay = Relay()
        let (h, phone) = try ready(relay)
        // Built at run time so the source never holds a key-shaped literal.
        for text in ["-----BEGIN " + "PRIVATE KEY-----", "test-private-marker"] {
            let answer = send(h, phone, text: text)
            #expect(answer.status == 400)
            #expect((answer.body?["error"] as? [String: String])?["code"] == "secret_like")
        }
        #expect(relay.sent.isEmpty)
    }

    @Test func unreachableSendIs503AndCanBeRetriedWithTheSameID() throws {
        let relay = Relay()
        let (h, phone) = try ready(relay)
        relay.reachable = false
        let failed = send(h, phone, text: "hello")
        #expect(failed.status == 503)
        #expect((failed.body?["error"] as? [String: String])?["code"] == "host_unreachable")
        let page = FloatMobileScreenTests.get(h, phone, chat)
        #expect((page.body?["messages"] as? [Any])?.isEmpty == true)
        relay.reachable = true
        #expect(send(h, phone, text: "hello").status == 201)
        #expect(send(h, phone, text: "hello").status == 200)
        #expect(relay.sent.count == 2)
        let line = try #require(relay.sent.last)
        let inbox = try #require(try JSONSerialization.jsonObject(with: line) as? [String: String])
        #expect(inbox["from"] == "owner-phone")
        #expect(inbox["to"] == "lead")
        #expect(inbox["msg"] == "hello")
    }

    @Test func pollingWithNoPairedPhoneNeverOpensTheRelay() throws {
        let relay = Relay()
        let file = try HostsFixture.file(Self.hosts)
        let h = MobileHarness.make { env in
            env.hostsFile = file
            env.remoteRunner = relay
        }
        h.server.pollHostChats()
        #expect(relay.polled.isEmpty)
    }

    @Test func pollFiltersSenderAndRecipientAndStoresOnlyMaskedCappedText() throws {
        let relay = Relay()
        let (h, phone) = try ready(relay)
        // Spaced words, so only the marker is masked and the rest survives to be capped.
        let long = "test-private-marker " + String(repeating: "가나다 ", count: 1125)
        let rows = [("helper", "owner-phone", "wrong sender"), ("lead", "other", "wrong recipient"),
                    ("lead", "owner-phone", long)]
        relay.outbox = "3\n" + rows.map { from, to, msg in
            String(decoding: FloatRemoteRelay.inboxLine(to: to, from: from, msg: msg, todoID: nil, now: h.clock.now), as: UTF8.self)
        }.joined()
        h.server.pollHostChats()
        #expect(relay.polled.count == 1)
        #expect(relay.polled.first?.contains("mini-alias") == true)
        let answer = FloatMobileScreenTests.get(h, phone, chat)
        let history = try #require(answer.body?["messages"] as? [[String: String]])
        #expect(history.count == 1)
        #expect(history.first?["from"] == "controller")
        let text = try #require(history.first?["text"])
        #expect(text.hasPrefix(FloatMobileText.mask))
        #expect(text.count == 4000)
        let log = try String(contentsOf: h.dir.appendingPathComponent("chat-hosts/mini.jsonl"), encoding: .utf8)
        #expect(!log.contains("test-private-marker"))
    }

    @Test func chatPushIncludesTheHostName() {
        let registration = FloatMobilePush.Registration(token: String(repeating: "ab", count: 32), env: "sandbox", preview: false)
        let payload = FloatMobilePush.payload(.init(kind: "chat", id: "message-id", level: .normal, host: "mini"),
                                              registration: registration, scrub: { $0 })
        #expect(payload["kind"] as? String == "chat")
        #expect(payload["host"] as? String == "mini")
    }

    @Test func storeUsesPrivateModesAndRefusesSymlinks() throws {
        let relay = Relay()
        let (h, phone) = try ready(relay)
        #expect(send(h, phone, text: "hello").status == 201)
        let dir = h.dir.appendingPathComponent("chat-hosts")
        let log = dir.appendingPathComponent("mini.jsonl")
        for (url, mode) in [(dir, 0o700), (log, 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == mode)
        }

        let (other, otherPhone) = try ready(relay)
        let linkedDir = other.dir.appendingPathComponent("chat-hosts")
        try FileManager.default.createDirectory(at: linkedDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: linkedDir.appendingPathComponent("mini.jsonl"), withDestinationURL: log)
        #expect(send(other, otherPhone, text: "symlink").status == 500)
        #expect(FloatMobileScreenTests.get(other, otherPhone, chat).status == 500)
        #expect(relay.sent.count == 1)
    }
}
