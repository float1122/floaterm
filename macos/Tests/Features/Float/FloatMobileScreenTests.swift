import CryptoKit
import Foundation
import Testing
@testable import Ghostty

// Stage 2: pane text, the event feed and WebSocket subscriptions (MOBILE-PROTOCOL.md §7, §10.2, §10.3).

/// Fake secrets: shaped like real ones so the detectors fire, never valid anywhere.
enum MobileFakeSecrets {
    static let token = "ghp_" + String(repeating: "A1b2C3d4", count: 5)
    static let dbPassword = "db_password=fake-pass-1234"
    static let filled = "fill-value-9876"
}

/// Opens a WebSocket session without a socket: the server's `.upgrade` outcome carries the session.
func mobileWSSession(_ h: MobileHarness, _ phone: FakePhone) -> FloatMobileSession? {
    let outcome = h.server.handle(phone.request("GET", "/v1/ws", now: h.clock.now, extraHeaders: FloatMobileWireTests.upgradeHeaders),
                                  remoteIP: phone.ip)
    guard case .upgrade(_, let session) = outcome else { return nil }
    return session
}

extension FakePhone {
    /// One phone → Mac WebSocket message payload: uint64 seq ‖ sealed JSON.
    func wsPayload(_ object: [String: Any]) -> Data {
        seq += 1
        let sealed = FloatMobileProtocol.seal(try! JSONSerialization.data(withJSONObject: object), key: keys!.c2m, direction: .c2m,
                                              channel: .ws, session: session!, seq: seq)!
        var prefix = seq.bigEndian
        return Data(bytes: &prefix, count: 8) + sealed
    }

    /// Opens one Mac → phone payload.
    func openWS(_ payload: Data) -> [String: Any]? {
        guard payload.count > 8, let keys, let session else { return nil }
        let seq = payload.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard let plain = FloatMobileProtocol.open(Data(payload.dropFirst(8)), key: keys.m2c, direction: .m2c, channel: .ws,
                                                   session: session, seq: seq) else { return nil }
        return try? JSONSerialization.jsonObject(with: plain) as? [String: Any]
    }

    func openWS(_ result: FloatMobileServer.WSResult) -> [String: Any]? {
        guard case .reply(let payload) = result else { return nil }
        return openWS(payload)
    }
}

struct FloatMobileScreenTests {
    static let secretScreen = """
    $ export GITHUB_TOKEN=\(MobileFakeSecrets.token)
    $ psql "\(MobileFakeSecrets.dbPassword)"
    typed \(MobileFakeSecrets.filled) into the form
    plain line stays
    """

    static func assertMasked(_ text: String) {
        #expect(!text.contains(MobileFakeSecrets.token))
        #expect(!text.contains("A1b2C3d4A1b2"))
        #expect(!text.contains("fake-pass-1234"))
        #expect(!text.contains(MobileFakeSecrets.filled))
        #expect(!text.contains(FloatRedact.mask))
        #expect(text.contains(FloatMobileText.mask))
        #expect(text.contains("plain line stays"))
    }

    static func get(_ h: MobileHarness, _ phone: FakePhone, _ target: String) -> (status: Int, body: [String: Any]?) {
        let response = h.server.handle(phone.request("GET", target, now: h.clock.now), remoteIP: phone.ip).response
        return (response.status, phone.open(response, seq: phone.seq))
    }

    // MARK: Pane text

    @Test func paneTextIsMaskedBeforeItLeavesTheMac() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        h.registry.record(origin: "https://login.example.com", value: MobileFakeSecrets.filled)
        h.screens.set("P1", Self.secretScreen)
        let (status, body) = Self.get(h, phone, "/v1/panes/P1/text?scope=visible")
        #expect(status == 200)
        let object = try #require(body)
        let text = try #require(object["text"] as? String)
        Self.assertMasked(text)
        #expect((object["redacted"] as? NSNumber)?.intValue ?? 0 >= 3)
        #expect(object["pane"] as? String == "P1" && object["scope"] as? String == "visible")
        #expect(object["truncated"] as? Bool == false)
        // The hash is of the masked text, never of the raw screen.
        #expect(object["hash"] as? String == FloatMobileText.hash(text))
        #expect(object["hash"] as? String != FloatMobileText.hash(Self.secretScreen))
    }

    @Test func lowercaseKeyValueSecretsAreMasked() {
        let shown = FloatMobileText.shown("conn db_password=hunter2-fake ok", scope: .visible, lines: 1, scrub: { $0 })
        #expect(!shown.text.contains("hunter2-fake"))
        #expect(shown.text.contains(FloatMobileText.mask))
        #expect(shown.redacted == 1)
    }

    @Test func tailScopeKeepsTheLastLines() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        h.screens.set("P1", (1...3000).map { "line \($0)" }.joined(separator: "\n") + "\n\n   \n")
        let (status, body) = Self.get(h, phone, "/v1/panes/P1/text?scope=tail&lines=2000")
        #expect(status == 200)
        let lines = try #require(body?["text"] as? String).components(separatedBy: "\n")
        #expect(lines.count == 2000)
        #expect(lines.first == "line 1001" && lines.last == "line 3000")
        let fallback = Self.get(h, phone, "/v1/panes/P1/text?scope=tail")
        #expect((fallback.body?["text"] as? String)?.components(separatedBy: "\n").count == FloatMobileText.defaultTailLines)
    }

    @Test func paneTextQueryLimits() {
        let (h, phone) = FloatMobileRequestTests.ready()
        for target in ["/v1/panes/P1/text?scope=tail&lines=0", "/v1/panes/P1/text?scope=tail&lines=2001",
                       "/v1/panes/P1/text?scope=tail&lines=-1", "/v1/panes/P1/text?scope=tail&lines=12x",
                       "/v1/panes/P1/text?scope=visible&lines=5", "/v1/panes/P1/text?scope=everything",
                       "/v1/panes/a.b/text", "/v1/panes/%2e%2e/text"] {
            #expect(Self.get(h, phone, target).status == 400, "\(target)")
        }
        #expect(Self.get(h, phone, "/v1/panes/NOPE/text").status == 404)
    }

    @Test func paneTextIsCappedAtTheEnd() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        // About 200 KiB of screen, with multi-byte characters near the cut.
        let line = String(repeating: "가", count: 30) + String(repeating: "x", count: 10)
        h.screens.set("P1", (1...2000).map { "\($0) \(line)" }.joined(separator: "\n"))
        let (status, body) = Self.get(h, phone, "/v1/panes/P1/text?scope=tail&lines=2000")
        #expect(status == 200)
        let text = try #require(body?["text"] as? String)
        #expect(text.utf8.count <= FloatMobileText.maxTextBytes)
        #expect(body?["truncated"] as? Bool == true)
        #expect(text.hasSuffix("2000 \(line)"))
        // Starts at a whole line.
        let first = text.components(separatedBy: "\n").first ?? ""
        #expect(first.hasSuffix(line))
        #expect(first.split(separator: " ").first.flatMap { Int($0) } != nil)
    }

    @Test func capNeverSplitsACharacter() {
        let cut = FloatMobileText.capped(String(repeating: "가", count: 100), maxBytes: 10)
        #expect(cut.truncated)
        #expect(cut.text == "가가가")
        #expect(FloatMobileText.capped("short", maxBytes: 10) == ("short", false))
    }

    @Test func cleanDropsControlCharactersAndTrailingBlankLines() {
        #expect(FloatMobileText.clean("a\u{1B}[31mb   \n\u{7}c\t\n\n  \n") == "a[31mb\nc\t")
    }

    // MARK: Auth on every new endpoint

    @Test func newEndpointsRequireTheFullSignedRequest() {
        let (h, phone) = FloatMobileRequestTests.ready()
        h.screens.set("P1", Self.secretScreen)
        for target in ["/v1/panes/P1/text?scope=visible", "/v1/events?cursor=0"] {
            // No headers at all.
            let bare = h.server.handle(FloatMobileRequest(method: "GET", target: target, headers: [:], body: Data()), remoteIP: phone.ip).response
            #expect(bare.status == 401 && mobileErrorCode(bare) == "unknown_device", "\(target)")
            #expect(!String(decoding: bare.body, as: UTF8.self).contains("psql"))
            // A signature from another key.
            let forged = phone.request("GET", target, now: h.clock.now, extraHeaders: [
                "x-ft-sig": (try! P256.Signing.PrivateKey().signature(for: Data("x".utf8))).derRepresentation.base64EncodedString()])
            #expect(mobileErrorCode(h.server.handle(forged, remoteIP: phone.ip).response) == "bad_signature", "\(target)")
            // The right signature from another tailnet node.
            let moved = h.server.handle(phone.request("GET", target, now: h.clock.now), remoteIP: "100.64.0.21").response
            #expect(mobileErrorCode(moved) == "node_mismatch", "\(target)")
            // Unknown session.
            let saved = phone.session
            phone.session = String(repeating: "0", count: 32)
            #expect(mobileErrorCode(h.server.handle(phone.request("GET", target, now: h.clock.now), remoteIP: phone.ip).response)
                    == "session_unknown", "\(target)")
            phone.session = saved
            // Replayed request.
            let once = phone.request("GET", target, now: h.clock.now)
            #expect(h.server.handle(once, remoteIP: phone.ip).response.status == 200, "\(target)")
            #expect(mobileErrorCode(h.server.handle(once, remoteIP: phone.ip).response) == "replay", "\(target)")
        }
        #expect(FloatMobileServer.route(method: "GET", path: "/v1/panes/P1/text")?.implemented == true)
        #expect(FloatMobileServer.route(method: "GET", path: "/v1/events")?.implemented == true)
    }

    @Test func webSocketSubscriptionsNeedTheSignedUpgrade() {
        let (h, phone) = FloatMobileRequestTests.ready()
        let unsigned = FloatMobileRequest(method: "GET", target: "/v1/ws", headers: FloatMobileWireTests.upgradeHeaders, body: Data())
        guard case .response(let response) = h.server.handle(unsigned, remoteIP: phone.ip) else {
            Issue.record("an unsigned upgrade must not open a socket")
            return
        }
        #expect(response.status == 401)
    }

    // MARK: Events

    static func appendEvent(_ h: MobileHarness, _ type: String, fields: [String: Any]) {
        let context = FloatEventRecord.Context(sessionID: "s-private", sessionName: "build", cwd: "/Users/someone/private-project",
                                               profileID: "p1", profileName: "Account 1", email: "private-mail-marker")
        h.eventLog.append(FloatEventRecord.line(type: type, paneID: "P1", context: context, fields: fields, at: h.clock.now)!)
        h.eventLog.flush()
    }

    @Test func eventsComeWithoutPrivateFieldsAndMasked() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        Self.appendEvent(h, "permission_prompt", fields: ["detail": "curl -H 'X-Api: \(MobileFakeSecrets.token)'",
                                                          "folder": "/Users/someone/x", "options": ["1. Yes", MobileFakeSecrets.dbPassword]])
        Self.appendEvent(h, "claude_exited", fields: ["unexpected": true])
        let (status, body) = Self.get(h, phone, "/v1/events?cursor=0&limit=10")
        #expect(status == 200)
        let object = try #require(body)
        let events = try #require(object["events"] as? [[String: Any]])
        #expect(events.map { $0["type"] as? String } == ["permission_prompt", "claude_exited"])
        let wire = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        for leak in ["private-mail-marker", "private-project", "s-private", "/Users/someone", "A1b2C3d4A1b2", "fake-pass-1234"] {
            #expect(!wire.contains(leak), "\(leak)")
        }
        let fields = try #require(events.first?["fields"] as? [String: Any])
        #expect((fields["detail"] as? String)?.contains(FloatMobileText.mask) == true)
        #expect(events.first?["paneID"] as? String == "P1" && events.first?["sessionName"] as? String == "build")
        // The next page from the returned cursor is empty.
        let cursor = try #require(object["cursor"] as? String)
        #expect((Self.get(h, phone, "/v1/events?cursor=\(cursor)").body?["events"] as? [Any])?.isEmpty == true)
        // Limits.
        for target in ["/v1/events?limit=0", "/v1/events?limit=501", "/v1/events?cursor=abc", "/v1/events?cursor=-1"] {
            #expect(Self.get(h, phone, target).status == 400, "\(target)")
        }
        #expect((Self.get(h, phone, "/v1/events?limit=1").body?["events"] as? [Any])?.count == 1)
    }

    @Test func eventCursorsPointAfterEachLine() {
        #expect(FloatMobileText.cursors(lines: ["ab", "cde"], start: 10, next: 17) == [13, 17])
        #expect(FloatMobileText.cursors(lines: [], start: 4, next: 4).isEmpty)
    }

    @Test func oversizedEventsBecomeStubs() throws {
        let big = String(repeating: "a b ", count: 10_000)
        let event = try #require(FloatMobileText.event(line: "{\"type\":\"todo_updated\",\"ts\":\"t\",\"paneID\":\"P1\",\"note\":\"\(big)\"}", scrub: { $0 }))
        #expect((event["fields"] as? [String: Any])?["truncated"] as? Bool == true)
    }

    /// Fields outside the allowlist never leave the Mac, whatever their name.
    @Test func eventFieldsOutsideTheAllowlistStayOnTheMac() throws {
        let line = #"{"ts":"t","type":"turn_done","paneID":"P1","sessionName":"build","state":"done","home":"/Users/someone","#
            + #""pwd":"/Users/someone/w","dir":"/tmp/x","anything":"secret-ish","nested":{"state":"x"}}"#
        let event = try #require(FloatMobileText.event(line: line, scrub: { $0 }))
        let fields = try #require(event["fields"] as? [String: Any])
        #expect(Set(fields.keys) == ["state"])
        #expect(fields["state"] as? String == "done")
        // Allowlisted keys holding objects are dropped too.
        let nested = #"{"ts":"t","type":"permission_prompt","paneID":"P1","title":{"path":"/Users/someone"},"options":[{"cwd":"/x"}]}"#
        #expect((try #require(FloatMobileText.event(line: nested, scrub: { $0 }))["fields"] as? [String: Any])?.isEmpty == true)
    }

    /// Every event type the Mac records: listed ones send only their listed keys, the rest only the minimum.
    @Test(.needsSourceTree) func everyRecordedEventTypeSendsOnlyAllowedFields() throws {
        let sources = try FloatTestSource.url("macos/Sources")
        let call = try Regex(#"FloatEvents\.record\("([a-z0-9_]+)""#)
        var types: Set<String> = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift", let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for match in text.matches(of: call) { if let name = match.output[1].substring { types.insert(String(name)) } }
        }
        #expect(types.count > 20)
        let extra: [String: Any] = ["email": "private-mail-marker", "cwd": "/Users/someone", "sessionID": "s-private", "home": "/h",
                                    "pwd": "/p", "dir": "/d", "folder": "/f", "path": "/q", "target": "chat-private", "pid": 42]
        for type in types {
            var record: [String: Any] = ["ts": "t", "type": type, "paneID": "P1", "sessionName": "build"]
            for key in FloatMobileText.eventFieldAllowlist[type] ?? [] { record[key] = "v" }
            record.merge(extra) { old, _ in old }
            let line = String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
            let event = try #require(FloatMobileText.event(line: line, scrub: { $0 }))
            #expect(Set(event.keys) == ["ts", "type", "paneID", "sessionName", "fields"], "\(type)")
            let keys = Set((event["fields"] as? [String: Any] ?? [:]).keys)
            #expect(keys == (FloatMobileText.eventFieldAllowlist[type] ?? []), "\(type)")
            let wire = String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
            for leak in ["private-mail-marker", "/Users/someone", "s-private", "chat-private"] { #expect(!wire.contains(leak), "\(type) \(leak)") }
        }
    }

    // MARK: Masking before cutting

    static let pemBody = (1...30).map { _ in "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7" }.joined(separator: "\n")

    /// A key block that straddles the tail boundary: only its END half is in the last lines.
    @Test func keyBlockAcrossTheTailBoundaryIsMasked() {
        let raw = "before\n-----BEGIN RSA PRIVATE KEY-----\n\(Self.pemBody)\n-----END RSA PRIVATE KEY-----\nafter"
        let shown = FloatMobileText.shown(raw, scope: .tail, lines: 5, scrub: { $0 })
        #expect(!shown.text.contains("MIIEvQIBADAN"))
        #expect(!shown.text.contains("PRIVATE KEY"))
        #expect(shown.text.hasSuffix("after"))
        #expect(shown.redacted >= 1)
    }

    /// The raw text is over the pre-cut size, so its start (and the key's BEGIN line) is cut off.
    @Test func keyBlockWhoseBeginWasCutOffIsMasked() {
        let filler = String(repeating: "x", count: 100)
        let head = (1...3000).map { "\($0) \(filler)" }.joined(separator: "\n")
        let raw = "-----BEGIN PRIVATE KEY-----\n" + head + "\n" + Self.pemBody + "\n-----END PRIVATE KEY-----\nafter"
        #expect(raw.utf8.count > FloatMobileText.maxRawBytes)
        let shown = FloatMobileText.shown(raw, scope: .tail, lines: 2000, scrub: { $0 })
        #expect(!shown.text.contains("MIIEvQIBADAN"))
        #expect(!shown.text.contains("END PRIVATE KEY"))
        #expect(shown.text.hasSuffix("after"))
        // An unpaired BEGIN masks to the end.
        let open = FloatMobileText.maskUnpairedKeyBlocks("a\n-----BEGIN EC KEY-----\nsecret-body\nb")
        #expect(open == "a\n\(FloatMobileText.mask)")
        let paired = "-----BEGIN PUBLIC KEY-----\nabc\n-----END PUBLIC KEY-----"
        #expect(FloatMobileText.maskUnpairedKeyBlocks(paired) == paired)
    }

    /// A long token cut in half by the byte cap or the line tail is masked before the cut, so no half survives.
    @Test func longTokenAtTheCutIsMaskedWhole() {
        let token = String(repeating: "Zq9", count: 40)
        let filler = String(repeating: "y", count: 60)
        let raw = (1...200).map { "\($0) \(filler)" }.joined(separator: "\n") + " " + token + "\nlast"
        // Cap lands inside the token's line.
        let byCap = FloatMobileText.shown(raw, scope: .visible, lines: 0, maxBytes: 70, scrub: { $0 })
        #expect(!byCap.text.contains("Zq9Zq9"))
        let byTail = FloatMobileText.shown(raw, scope: .tail, lines: 2, scrub: { $0 })
        #expect(!byTail.text.contains("Zq9Zq9"))
        #expect(byTail.text.contains(FloatMobileText.mask))
        // A token over the pre-cut boundary: its first part is in the dropped partial line, its rest is masked.
        let huge = String(repeating: "w", count: FloatMobileText.maxRawBytes) + String(repeating: "Kp7", count: 30) + "\ntail line"
        let pre = FloatMobileText.shown(huge, scope: .visible, lines: 0, scrub: { $0 })
        #expect(!pre.text.contains("Kp7"))
        #expect(pre.text.hasSuffix("tail line"))
    }

    // MARK: WebSocket subscriptions and their throttle

    @Test func paneSubscriptionSendsAtMostOnceASecondAndOnlyOnChange() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        h.registry.record(origin: "https://login.example.com", value: MobileFakeSecrets.filled)
        let session = try #require(mobileWSSession(h, phone))
        h.screens.set("P1", "start\n" + Self.secretScreen)
        let first = try #require(phone.openWS(h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "pane", "pane": "P1"]), session: session)))
        #expect(first["t"] as? String == "pane" && first["pane"] as? String == "P1")
        Self.assertMasked(try #require(first["text"] as? String))

        // Nothing changed: nothing is sent, however often the loop ticks.
        for _ in 0..<8 {
            h.clock.advance(0.25)
            #expect(h.server.wsTick(session).isEmpty)
        }
        // The screen changes every quarter second for 5 s: at most one message per second.
        var sent: [[String: Any]] = []
        for step in 1...20 {
            h.clock.advance(0.25)
            h.screens.set("P1", "step \(step)\n" + Self.secretScreen)
            sent += h.server.wsTick(session).compactMap { phone.openWS($0) }
        }
        #expect(sent.count >= 4 && sent.count <= 5)
        for message in sent {
            #expect(message["t"] as? String == "pane")
            Self.assertMasked(try #require(message["text"] as? String))
        }
        // Unsubscribed: quiet again.
        #expect(h.server.wsMessage(phone.wsPayload(["t": "unsub", "topic": "pane"]), session: session) == .none)
        h.clock.advance(2)
        h.screens.set("P1", "changed again")
        #expect(h.server.wsTick(session).isEmpty)
    }

    @Test func closedPaneEndsItsSubscriptionOnce() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let session = try #require(mobileWSSession(h, phone))
        _ = h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "pane", "pane": "P1"]), session: session)
        h.screens.set("P1", nil)
        h.clock.advance(1)
        let gone = h.server.wsTick(session).compactMap { phone.openWS($0) }
        #expect(gone.count == 1 && gone.first?["code"] as? String == "not_found")
        h.clock.advance(1)
        #expect(h.server.wsTick(session).isEmpty)
        // Subscribing to an unknown pane is refused at once.
        let refused = phone.openWS(h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "pane", "pane": "NOPE"]), session: session))
        #expect(refused?["t"] as? String == "error" && refused?["code"] as? String == "not_found")
        let bad = phone.openWS(h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "pane", "pane": "../x"]), session: session))
        #expect(bad?["code"] as? String == "bad_request")
    }

    @Test func panesSubscriptionEveryFiveSecondsWithMaskedTails() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        h.registry.record(origin: "https://login.example.com", value: MobileFakeSecrets.filled)
        h.screens.set("P1", (1...30).map { "row \($0)" }.joined(separator: "\n") + "\n" + Self.secretScreen)
        let session = try #require(mobileWSSession(h, phone))
        let first = try #require(phone.openWS(h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "panes", "tail": 12]), session: session)))
        let rows = try #require(first["panes"] as? [[String: Any]])
        let tail = try #require(rows.first?["tail"] as? String)
        #expect(tail.components(separatedBy: "\n").count == 12)
        Self.assertMasked(tail)
        for key in ["email", "cwd", "sessionID", "session_id"] { #expect(rows.first?[key] == nil) }
        var count = 0
        for _ in 0..<40 {  // 10 s in quarter seconds
            h.clock.advance(0.25)
            count += h.server.wsTick(session).compactMap { phone.openWS($0) }.filter { $0["t"] as? String == "panes" }.count
        }
        #expect(count == 2)
        let tooMany = phone.openWS(h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "panes", "tail": 21]), session: session))
        #expect(tooMany?["code"] as? String == "bad_request")
    }

    @Test func eventsSubscriptionStartsAtTheEndAndDeliversNewOnes() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        Self.appendEvent(h, "old_event", fields: [:])
        let session = try #require(mobileWSSession(h, phone))
        #expect(h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "events"]), session: session) == .none)
        #expect(h.server.wsTick(session).isEmpty)
        Self.appendEvent(h, "todo_updated", fields: ["note": MobileFakeSecrets.dbPassword])
        // Within the same second: not checked yet.
        h.clock.advance(0.5)
        #expect(h.server.wsTick(session).isEmpty)
        h.clock.advance(0.5)
        let messages = h.server.wsTick(session).compactMap { phone.openWS($0) }
        #expect(messages.count == 1)
        let event = try #require(messages.first?["event"] as? [String: Any])
        #expect(event["type"] as? String == "todo_updated")
        let note = try #require((event["fields"] as? [String: Any])?["note"] as? String)
        #expect(!note.contains("fake-pass-1234"))
        #expect(note.contains(FloatMobileText.mask))
        #expect(messages.first?["cursor"] as? String == String(h.server.env.eventsEnd()))
        h.clock.advance(1)
        #expect(h.server.wsTick(session).isEmpty)
        // An explicit cursor replays from there.
        _ = h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "events", "cursor": "0"]), session: session)
        #expect(h.server.wsTick(session).compactMap { phone.openWS($0) }.count == 2)
    }

    @Test func laterTopicsStayNotImplemented() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let session = try #require(mobileWSSession(h, phone))
        for topic in ["todos", "settings"] {
            let answer = phone.openWS(h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": topic]), session: session))
            #expect(answer?["code"] as? String == "not_implemented", "\(topic)")
        }
    }

    /// Over a real socket: the loop's tick delivers a subscription's messages.
    @Test func socketLoopDeliversSubscribedEvents() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let fd = FloatMobileWireTests.openWS(h, phone)
        defer { close(fd) }
        Self.appendEvent(h, "first", fields: [:])
        FloatMobileWireTests.sendWS(fd, phone, ["t": "sub", "topic": "events", "cursor": "0"])
        let data = FloatMobileWireTests.read(fd) { !Self.frames($0).isEmpty }
        let message = try #require(Self.frames(data).first.flatMap { phone.openWS($0) })
        #expect(message["t"] as? String == "event")
        #expect((message["event"] as? [String: Any])?["type"] as? String == "first")
    }

    /// Unmasked binary server frames in `data`, with 7- and 16-bit lengths.
    static func frames(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var out: [Data] = []
        var index = 0
        while index + 2 <= bytes.count {
            var length = Int(bytes[index + 1] & 0x7F)
            var start = index + 2
            if length == 126 {
                guard index + 4 <= bytes.count else { break }
                length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
                start = index + 4
            }
            guard start + length <= bytes.count else { break }
            if bytes[index] == 0x82 { out.append(Data(bytes[start..<start + length])) }
            index = start + length
        }
        return out
    }
}

/// The vectors file the phone app's tests read too (MOBILE-PROTOCOL.md §13).
struct FloatMobileFixtureTests {
    @Test(.needsSourceTree) func sharedVectorsFileMatchesTheMacSide() throws {
        let url = try FloatTestSource.url("macos/Tests/Features/Float/Fixtures/mobile-vectors.json")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let input = try #require(root["inputs"] as? [String: String])
        let output = try #require(root["outputs"] as? [String: String])
        let request = try #require(root["request"] as? [String: String])
        let b = { (key: String) in Data(base64Encoded: input[key]!)! }
        let x = { (key: String) in FloatMobileProtocol.hexData(input[key]!)! }

        let sign = b("sign"), bio = b("bio"), phoneNonce = b("phoneNonce"), macNonce = b("macNonce")
        let phoneKx = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: x("phoneKxPriv"))
        let macKx = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: x("macKxPriv"))
        let phoneEph = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: x("phoneEphPriv"))
        let macEph = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: x("macEphPriv"))
        let kx = phoneKx.publicKey.rawRepresentation, mkx = macKx.publicKey.rawRepresentation
        #expect(FloatMobileProtocol.normalizedCode(input["code"]!) == input["codeNormalized"])
        let pairKey = FloatMobileProtocol.pairKey(code: input["code"]!)
        #expect(pairKey.withUnsafeBytes { FloatMobileProtocol.hex(Data($0)) } == output["K"])
        #expect(kx.base64EncodedString() == output["kx"] && mkx.base64EncodedString() == output["macKx"])
        #expect(FloatMobileProtocol.hmac(FloatMobileProtocol.phoneMACMessage(sign: sign, bio: bio, kx: kx, nonce: phoneNonce), key: pairKey)
            .base64EncodedString() == output["phoneMAC"])
        #expect(FloatMobileProtocol.hmac(FloatMobileProtocol.macMACMessage(macKx: mkx, macNonce: macNonce, sign: sign, bio: bio, kx: kx,
                                                                           phoneNonce: phoneNonce), key: pairKey).base64EncodedString() == output["macMAC"])
        #expect(FloatMobileProtocol.sas(macKx: mkx, sign: sign, bio: bio, kx: kx, macNonce: macNonce, phoneNonce: phoneNonce) == output["SAS"])
        #expect(FloatMobileProtocol.fingerprint(macKx: mkx) == output["fp"])
        #expect(FloatMobileProtocol.deviceID(signKey: sign) == output["device"])
        let transcript = FloatMobileProtocol.transcript(device: output["device"]!, session: input["session"]!, ts: input["ts"]!,
                                                        nonce: x("nonce"), phoneEph: phoneEph.publicKey.rawRepresentation,
                                                        macEph: macEph.publicKey.rawRepresentation, phoneKx: kx, macKx: mkx)
        #expect(FloatMobileProtocol.hex(transcript) == output["transcript"])
        let keys = try FloatMobileProtocol.macSessionKeys(macStatic: macKx, macEph: macEph, phoneKx: phoneKx.publicKey,
                                                          phoneEph: phoneEph.publicKey, transcript: transcript)
        #expect(keys.confirm.base64EncodedString() == output["confirm"])
        #expect(keys.c2m.withUnsafeBytes { FloatMobileProtocol.hex(Data($0)) } == output["kc2m"])

        for seal in try #require(root["seals"] as? [[String: Any]]) {
            let key = seal["key"] as? String == "kc2m" ? keys.c2m : keys.m2c
            let sealed = FloatMobileProtocol.seal(Data((seal["plain"] as! String).utf8), key: key,
                                                  direction: FloatMobileProtocol.Direction(rawValue: seal["dir"] as! String)!,
                                                  channel: FloatMobileProtocol.Channel(rawValue: seal["chan"] as! String)!,
                                                  session: input["session"]!, seq: (seal["seq"] as! NSNumber).uint64Value)
            #expect(sealed?.base64EncodedString() == seal["sealed"] as? String)
        }

        let body = Data(base64Encoded: request["body"]!)!
        #expect(FloatMobileProtocol.hex(FloatMobileProtocol.sha256(body)) == request["bodySHA256"])
        let signing = FloatMobileProtocol.requestSigningBytes(device: output["device"]!, session: input["session"]!, method: request["method"]!,
                                                              target: request["target"]!, body: body, ts: input["ts"]!, nonce: input["nonce"]!,
                                                              seq: request["seq"]!, key: request["key"]!)
        #expect(String(decoding: signing, as: UTF8.self) == request["signingString"])
        let pub = try #require(FloatMobileProtocol.p256Key(Data(base64Encoded: request["testSigningKeyPub"]!)!))
        #expect(FloatMobileProtocol.verify(signature: Data(base64Encoded: request["signature"]!)!, of: signing, key: pub))
        let priv = try P256.Signing.PrivateKey(rawRepresentation: FloatMobileProtocol.hexData(request["testSigningKeyPriv"]!)!)
        #expect(priv.publicKey.x963Representation == pub.x963Representation)
    }
}

/// Pane titles can carry a whole command line (a shell sets the window title): they are masked too.
struct FloatMobilePaneTitleTests {
    static func panes() -> [[String: Any]] {
        [["paneID": "P1", "title": "curl -H 'Authorization: token \(MobileFakeSecrets.token)' api",
          "windowTitle": "psql \(MobileFakeSecrets.dbPassword)", "isController": false, "role": "worker",
          "sessionName": "build \(MobileFakeSecrets.token)", "state": "idle", "crashed": false, "busy": false, "subagents": 0,
          "profileID": "p1", "profileName": "Account 1", "authFailing": false, "tokens1h": NSNull(), "quota": NSNull(),
          "claude_running": true]]
    }

    static func assertMasked(_ row: [String: Any]) throws {
        let text = String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self)
        #expect(!text.contains(MobileFakeSecrets.token))
        #expect(!text.contains("fake-pass-1234"))
        #expect((row["title"] as? String)?.contains(FloatMobileText.mask) == true)
        #expect((row["windowTitle"] as? String)?.contains(FloatMobileText.mask) == true)
        #expect(row["paneID"] as? String == "P1")
        #expect(row["profileName"] as? String == "Account 1")
    }

    @Test func panesEndpointMasksTitles() throws {
        let h = MobileHarness.make(panes: Self.panes())
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        let response = h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now), remoteIP: phone.ip).response
        let object = try #require(phone.open(response, seq: phone.seq))
        try Self.assertMasked(try #require((object["panes"] as? [[String: Any]])?.first))
    }

    @Test func panesSubscriptionMasksTitles() throws {
        let h = MobileHarness.make(panes: Self.panes())
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        let session = try #require(mobileWSSession(h, phone))
        let first = try #require(phone.openWS(h.server.wsMessage(phone.wsPayload(["t": "sub", "topic": "panes", "tail": 0]), session: session)))
        try Self.assertMasked(try #require((first["panes"] as? [[String: Any]])?.first))
    }
}
