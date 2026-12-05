import CryptoKit
import Foundation
import XCTest
@testable import Ghostty

final class FloatMobilePushTests: XCTestCase {
    func testDeviceListExactPublicShapeRedactionAndSelf() throws {
        let h = MobileHarness.make(configure: { env in
            env.scrub = { $0.replacingOccurrences(of: "example-private-marker", with: "‹가림›") }
        })
        let phone = FakePhone()
        phone.name = "P example-private-marker token=fake-12"
        let other = FakePhone(ip: "100.64.0.21")
        XCTAssertTrue(mobilePair(h, phone))
        XCTAssertTrue(mobilePair(h, other))
        XCTAssertTrue(mobileOpenSession(h, phone))
        let storedBefore = try Data(contentsOf: h.devicesFile)
        func list(_ caller: FakePhone) throws -> [[String: Any]] {
            let response = h.server.handle(caller.request("GET", "/v1/devices", now: h.clock.now), remoteIP: caller.ip).response
            XCTAssertEqual(response.status, 200)
            let body = try XCTUnwrap(caller.open(response, seq: caller.seq))
            XCTAssertEqual(Set(body.keys), ["devices"])
            let rows = try XCTUnwrap(body["devices"] as? [[String: Any]])
            XCTAssertEqual(rows.count, 2)
            for row in rows {
                XCTAssertEqual(Set(row.keys), ["id", "name", "pairedAt", "expiresAt", "lastSeen", "self"])
                XCTAssertTrue(FloatMobileProtocol.isLowerHex(try XCTUnwrap(row["id"] as? String), count: 16))
                XCTAssertNotNil(ISO8601DateFormatter().date(from: try XCTUnwrap(row["pairedAt"] as? String)))
                XCTAssertNotNil(ISO8601DateFormatter().date(from: try XCTUnwrap(row["expiresAt"] as? String)))
                XCTAssertEqual(row["self"] as? Bool, row["id"] as? String == caller.device)
            }
            return rows
        }
        let rows = try list(phone)
        let own = try XCTUnwrap(rows.first { $0["id"] as? String == phone.device })
        XCTAssertEqual(own["name"] as? String, FloatMobileText.redact(phone.name, scrub: {
            $0.replacingOccurrences(of: "example-private-marker", with: "‹가림›")
        }).text)
        XCTAssertFalse((own["name"] as? String ?? "").contains("example-private-marker"))
        XCTAssertFalse((own["name"] as? String ?? "").contains("fake-12"))
        XCTAssertEqual(own["lastSeen"] as? String, FloatMobileProtocol.timestamp(h.clock.now))
        XCTAssertTrue(try XCTUnwrap(rows.first { $0["id"] as? String == other.device })["lastSeen"] is NSNull)
        h.clock.advance(10)
        let refreshed = try list(phone)
        XCTAssertEqual(refreshed.first?["lastSeen"] as? String, FloatMobileProtocol.timestamp(h.clock.now))
        // Existing activity is memory-only: reads never rewrite the private devices file.
        XCTAssertEqual(try Data(contentsOf: h.devicesFile), storedBefore)
        XCTAssertTrue(mobileOpenSession(h, other))
        _ = try list(other)
    }

    func testDeviceDeleteRefusesOtherAndRequiresBiometricForSelf() throws {
        let h = MobileHarness.make()
        let phone = FakePhone()
        let other = FakePhone(ip: "100.64.0.21")
        XCTAssertTrue(mobilePair(h, phone))
        XCTAssertTrue(mobilePair(h, other))
        XCTAssertTrue(mobileOpenSession(h, phone))
        let refused = h.server.handle(phone.request("DELETE", "/v1/devices/" + other.device, key: "b", now: h.clock.now),
                                      remoteIP: phone.ip).response
        XCTAssertEqual(refused.status, 403)
        XCTAssertEqual((phone.open(refused, seq: phone.seq)?["error"] as? [String: Any])?["code"] as? String, "forbidden")
        XCTAssertEqual(FloatMobileDeviceFile.load(h.devicesFile).devices.count, 2)
        let ordinary = h.server.handle(phone.request("DELETE", "/v1/devices/" + phone.device, now: h.clock.now), remoteIP: phone.ip).response
        XCTAssertEqual(ordinary.status, 403)
        let accepted = h.server.handle(phone.request("DELETE", "/v1/devices/" + phone.device, key: "b", now: h.clock.now),
                                       remoteIP: phone.ip).response
        XCTAssertEqual(accepted.status, 200)
        XCTAssertEqual(phone.open(accepted, seq: phone.seq)?.count, 0)
        XCTAssertEqual(FloatMobileDeviceFile.load(h.devicesFile).devices.map(\.id), [other.device])
    }

    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MobilePushTests-\(UUID().uuidString)")
        let clock = MobileClock()
        let key = P256.Signing.PrivateKey()
        var keyReads = 0
        var requests: [URLRequest] = []
        var events: [[String: Any]] = []
        var response = FloatMobilePush.Response(status: 200)
        var enabled = true
        let config = FloatMobilePush.Config(keyPath: "/example/key.p8", keyID: "EXAMPLEKEY", teamID: "EXAMPLETEAM", topic: "com.example.floatermremote")
        lazy var sender = FloatMobilePush(file: root.appendingPathComponent("push-devices.json"), config: { self.enabled ? self.config : nil },
                                         keyLoader: { _ in self.keyReads += 1; return self.key },
                                         transport: { request, completion in self.requests.append(request); completion(self.response) },
                                         now: { self.clock.now }, scrub: { $0.replacingOccurrences(of: "private-marker", with: "•••") },
                                         record: { _, fields in self.events.append(fields) })
        func body(preview: Bool = false) -> [String: Any] { ["token": String(repeating: "ab", count: 32), "env": "sandbox", "preview": preview] }
        func register(preview: Bool = false) { XCTAssertEqual(sender.register(device: "phone", body: body(preview: preview)), 200) }
        func deliver(_ kind: String = "chat", level: FloatMobilePush.Level = .normal, passive: Bool = false, phone: Bool = false) {
            sender.deliver(.init(kind: kind, id: "example", level: level, preview: "private-marker " + String(repeating: "x", count: 150), passive: passive, fromPhone: phone), devices: ["phone"])
        }
        func payload(_ index: Int = 0) throws -> [String: Any] {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(requests[index].httpBody)) as? [String: Any])
        }
    }

    func testRegistrationValidationAndPrivatePersistence() throws {
        let f = Fixture()
        for bad in [["token": "short"], ["env": "other"], ["preview": "true"], ["preview": 1], ["token": String(repeating: "g", count: 64)]] as [[String: Any]] {
            XCTAssertEqual(f.sender.register(device: "phone", body: f.body().merging(bad) { _, new in new }), 400)
        }
        f.register()
        let file = f.root.appendingPathComponent("push-devices.json")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: f.root.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let restart = FloatMobilePush(file: file)
        XCTAssertNotNil(restart.registration(device: "phone"))
        XCTAssertTrue(restart.remove(device: "phone"))
        XCTAssertNil(FloatMobilePush(file: file).registration(device: "phone"))
    }

    func testHeadersPayloadLevelsPreviewAndRedaction() throws {
        let f = Fixture()
        f.register()
        f.deliver()
        let request = try XCTUnwrap(f.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.host, "api.sandbox.push.apple.com")
        XCTAssertEqual(request.timeoutInterval, 10)
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-topic"), f.config.topic)
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-push-type"), "alert")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-priority"), "10")
        XCTAssertTrue(request.value(forHTTPHeaderField: "authorization")?.hasPrefix("bearer ") == true)
        let authorization = try XCTUnwrap(request.value(forHTTPHeaderField: "authorization"))
        let parts = String(authorization.dropFirst("bearer ".count)).split(separator: ".").map(String.init)
        XCTAssertEqual(parts.count, 3)
        func decode(_ part: String) throws -> Data {
            let base = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            return try XCTUnwrap(Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4)))
        }
        let header = try XCTUnwrap(try JSONSerialization.jsonObject(with: decode(parts[0])) as? [String: Any])
        let claims = try XCTUnwrap(try JSONSerialization.jsonObject(with: decode(parts[1])) as? [String: Any])
        XCTAssertEqual(header["alg"] as? String, "ES256")
        XCTAssertEqual(header["kid"] as? String, f.config.keyID)
        XCTAssertEqual(claims["iss"] as? String, f.config.teamID)
        XCTAssertEqual(claims["iat"] as? Int, Int(f.clock.now.timeIntervalSince1970))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: decode(parts[2]))
        XCTAssertTrue(f.key.publicKey.isValidSignature(signature, for: Data((parts[0] + "." + parts[1]).utf8)))
        let first = try f.payload()
        XCTAssertEqual(Set(first.keys), ["aps", "kind", "id", "level"])
        let aps = try XCTUnwrap(first["aps"] as? [String: Any])
        XCTAssertEqual((aps["alert"] as? [String: String])?["body"], "1 new message")
        XCTAssertEqual(aps["interruption-level"] as? String, "active")
        f.clock.advance(10)
        f.register(preview: true)
        f.deliver("decision", level: .urgent)
        let urgent = try XCTUnwrap(try f.payload(1)["aps"] as? [String: Any])
        let preview = try XCTUnwrap((urgent["alert"] as? [String: String])?["body"])
        XCTAssertTrue(preview.hasPrefix("‹가림›"))
        XCTAssertLessThanOrEqual(preview.count, 120)
        XCTAssertEqual(urgent["interruption-level"] as? String, "time-sensitive")
        f.deliver("pane", passive: true)
        let passive = try XCTUnwrap(try f.payload(2)["aps"] as? [String: Any])
        XCTAssertEqual(passive["interruption-level"] as? String, "passive")
        XCTAssertNil(passive["sound"])
        XCTAssertEqual(Set(try XCTUnwrap(f.events.first).keys), ["kind", "level", "status"])
        XCTAssertFalse(String(describing: f.events).contains("private-marker"))
        XCTAssertFalse(String(describing: f.events).contains(String(repeating: "ab", count: 32)))
    }

    func testJWTReuseExpiryCoalescingPhoneSuppressionAndInvalidation() throws {
        let f = Fixture()
        f.register()
        f.deliver()
        f.deliver()
        XCTAssertEqual(f.requests.count, 1)
        f.clock.advance(10)
        f.deliver()
        XCTAssertEqual(f.keyReads, 1)
        XCTAssertEqual(f.requests[0].value(forHTTPHeaderField: "authorization"), f.requests[1].value(forHTTPHeaderField: "authorization"))
        f.clock.advance(50 * 60)
        f.deliver()
        XCTAssertEqual(f.keyReads, 2)
        f.deliver("ask", phone: true)
        XCTAssertEqual(f.requests.count, 3)
        f.clock.advance(10)
        f.response = .init(status: 400, reason: "BadDeviceToken")
        f.deliver()
        XCTAssertNil(f.sender.registration(device: "phone"))
        f.register()
        f.response = .init(status: 410)
        f.deliver("pane", level: .urgent)
        XCTAssertNil(f.sender.registration(device: "phone"))
        let bearer = try XCTUnwrap(f.requests[0].value(forHTTPHeaderField: "authorization"))
        XCTAssertFalse(String(describing: f.events).contains(bearer))
    }

    func testMissingUnsafeConfigAndDisabledRegistration() throws {
        let f = Fixture()
        f.enabled = false
        f.register()
        f.deliver()
        XCTAssertTrue(f.requests.isEmpty)
        XCTAssertEqual(f.keyReads, 0)
        let file = f.root.appendingPathComponent("mobile-push.json")
        XCTAssertNil(FloatMobilePush.loadConfig(file))
        try FloatPeerFiles.writePrivate(try JSONEncoder().encode(f.config), to: file)
        XCTAssertNotNil(FloatMobilePush.loadConfig(file))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertNil(FloatMobilePush.loadConfig(file))
    }

    func testSignedRegistrationAndRevokeRemoveToken() throws {
        let f = Fixture()
        let h = MobileHarness.make(configure: { $0.push = f.sender })
        let phone = FakePhone()
        XCTAssertTrue(mobilePair(h, phone))
        XCTAssertTrue(mobileOpenSession(h, phone))
        let denied = h.server.handle(phone.request("POST", "/v1/push/register", json: f.body(), now: h.clock.now), remoteIP: phone.ip).response
        XCTAssertEqual(denied.status, 403)
        XCTAssertNil(f.sender.registration(device: phone.device))
        let accepted = h.server.handle(phone.request("POST", "/v1/push/register", json: f.body(), key: "b", now: h.clock.now), remoteIP: phone.ip).response
        XCTAssertEqual(accepted.status, 200)
        XCTAssertNotNil(f.sender.registration(device: phone.device))
        XCTAssertTrue(h.server.revoke(phone.device))
        XCTAssertNil(f.sender.registration(device: phone.device))
    }

    /// A push store whose token-file writes fail on demand.
    private final class FlakyPushFile {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("MobilePushFlaky-\(UUID().uuidString)/push-devices.json")
        /// Every write fails while true.
        var failAll = false
        /// The next N writes fail.
        var failNext = 0
        lazy var sender = FloatMobilePush(file: file, write: { [unowned self] data, url in
            if self.failAll { throw CocoaError(.fileWriteNoPermission) }
            if self.failNext > 0 { self.failNext -= 1; throw CocoaError(.fileWriteNoPermission) }
            try FloatPeerFiles.writePrivate(data, to: url)
        })
        let token = String(repeating: "cd", count: 32)
        func register(_ device: String) { XCTAssertEqual(sender.register(device: device, body: ["token": token, "env": "sandbox", "preview": false]), 200) }
        /// What a fresh launch would load from disk.
        func onDisk(_ device: String) -> Bool { FloatMobilePush(file: file).registration(device: device) != nil }
    }

    func testRevokeCutsDeviceAndSessionEvenWhenTheTokenFileWriteFails() throws {
        let p = FlakyPushFile()
        let h = MobileHarness.make(configure: { $0.push = p.sender })
        let phone = FakePhone()
        XCTAssertTrue(mobilePair(h, phone))
        XCTAssertTrue(mobileOpenSession(h, phone))
        p.register(phone.device)
        XCTAssertTrue(p.onDisk(phone.device))

        p.failAll = true
        XCTAssertTrue(h.server.revoke(phone.device))
        XCTAssertTrue(FloatMobileDeviceFile.load(h.devicesFile).devices.isEmpty)
        XCTAssertEqual(mobileErrorCode(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now), remoteIP: phone.ip).response),
                       "unknown_device")
        XCTAssertTrue(h.events.types().contains("mobile_revoked"))
        // Out of memory at once (nothing more is pushed to it); the file still has it until a write works.
        XCTAssertNil(p.sender.registration(device: phone.device))
        XCTAssertEqual(p.sender.pendingRemovalCount, 1)
        XCTAssertTrue(p.onDisk(phone.device))
        let failures = h.events.all().filter { $0.0 == "mobile_push_cleanup_failed" }
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures.first?.1["by"] as? String, "mobile:" + String(phone.device.prefix(8)))
        XCTAssertFalse(String(describing: h.events.all()).contains(p.token))

        // Still failing: the tick keeps it pending and records nothing new.
        h.server.tickNow()
        XCTAssertEqual(p.sender.pendingRemovalCount, 1)
        XCTAssertEqual(h.events.types().filter { $0 == "mobile_push_cleanup_failed" }.count, 1)
        // Disk works again: the next tick finishes the cleanup.
        p.failAll = false
        h.server.tickNow()
        XCTAssertEqual(p.sender.pendingRemovalCount, 0)
        XCTAssertFalse(p.onDisk(phone.device))
    }

    func testRevokeAllWithOneFailingTokenRemovalRevokesEveryDevice() throws {
        let p = FlakyPushFile()
        let h = MobileHarness.make(configure: { $0.push = p.sender })
        let phones = [FakePhone(ip: "100.64.0.20"), FakePhone(ip: "100.64.0.21")]
        for phone in phones {
            XCTAssertTrue(mobilePair(h, phone))
            XCTAssertTrue(mobileOpenSession(h, phone))
            p.register(phone.device)
        }

        p.failNext = 1
        XCTAssertEqual(h.server.revokeAll(), phones.count)
        XCTAssertTrue(FloatMobileDeviceFile.load(h.devicesFile).devices.isEmpty)
        for phone in phones {
            XCTAssertEqual(mobileErrorCode(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now), remoteIP: phone.ip).response),
                           "unknown_device")
            XCTAssertNil(p.sender.registration(device: phone.device))
        }
        XCTAssertEqual(h.events.types().filter { $0 == "mobile_revoked" }.count, phones.count)
        XCTAssertEqual(h.events.types().filter { $0 == "mobile_push_cleanup_failed" }.count, 1)
        // The second removal's successful write carried the first one too.
        XCTAssertEqual(p.sender.pendingRemovalCount, 0)
        for phone in phones { XCTAssertFalse(p.onDisk(phone.device)) }
    }

    /// Makes the harness folder read-only so the device file cannot be written; `false` puts it back.
    private func lockDeviceFolder(_ h: MobileHarness, _ locked: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: locked ? 0o500 : 0o700], ofItemAtPath: h.dir.path)
    }

    func testRevokeFailsClosedWhenTheDeviceFileCannotBeSaved() throws {
        let p = FlakyPushFile()
        let h = MobileHarness.make(configure: { $0.push = p.sender })
        let phone = FakePhone()
        XCTAssertTrue(mobilePair(h, phone))
        XCTAssertTrue(mobileOpenSession(h, phone))
        p.register(phone.device)

        try lockDeviceFolder(h, true)
        defer { try? lockDeviceFolder(h, false) }
        XCTAssertTrue(h.server.revoke(phone.device))
        // Still on disk, but revoked in memory: requests, sessions and pairing back in are refused.
        XCTAssertEqual(FloatMobileDeviceFile.load(h.devicesFile).devices.map(\.id), [phone.device])
        XCTAssertEqual(h.server.revokedUnsaved, [phone.device])
        XCTAssertEqual(mobileErrorCode(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now), remoteIP: phone.ip).response),
                       "unknown_device")
        XCTAssertFalse(mobileOpenSession(h, phone))
        XCTAssertNil(p.sender.registration(device: phone.device))
        guard case .success = h.server.makeInvite() else { return XCTFail("no invite") }
        XCTAssertEqual(mobileErrorCode(h.server.handle(phone.pairStart(code: "K7P2QX9M"), remoteIP: phone.ip).response), "pair_rejected")
        let unsaved = h.events.all().filter { $0.0 == "mobile_revoke_unsaved" }
        XCTAssertEqual(unsaved.count, 1)
        XCTAssertEqual(unsaved.first?.1["by"] as? String, "mobile:" + String(phone.device.prefix(8)))
        XCTAssertFalse(String(describing: h.events.all()).contains(p.token))
        XCTAssertTrue(h.events.types().contains("mobile_revoked"))

        // Still read-only: the tick keeps it pending.
        h.server.tickNow()
        XCTAssertEqual(h.server.revokedUnsaved, [phone.device])
        // Writable again: the next tick saves the removal and lifts the deny list.
        try lockDeviceFolder(h, false)
        h.server.tickNow()
        XCTAssertTrue(h.server.revokedUnsaved.isEmpty)
        XCTAssertTrue(FloatMobileDeviceFile.load(h.devicesFile).devices.isEmpty)
        XCTAssertEqual(h.events.types().filter { $0 == "mobile_revoke_unsaved" }.count, 1)
    }

    func testASavedRevokeRecordsNoUnsavedEvent() throws {
        let h = MobileHarness.make()
        let phone = FakePhone()
        XCTAssertTrue(mobilePair(h, phone))
        XCTAssertTrue(h.server.revoke(phone.device))
        XCTAssertTrue(h.server.revokedUnsaved.isEmpty)
        XCTAssertFalse(h.events.types().contains("mobile_revoke_unsaved"))
    }

    func testStartPrunesTokensOfDevicesNoLongerInTheDeviceFile() throws {
        let p = FlakyPushFile()
        let h = MobileHarness.make(configure: { $0.push = p.sender })
        let phone = FakePhone()
        XCTAssertTrue(mobilePair(h, phone))
        let ghost = "0123456789abcdef"
        p.register(phone.device)
        p.register(ghost)
        // A restart: the device file is read, so the token of a device it no longer has is dropped from disk.
        var env = h.server.env
        env.push = FloatMobilePush(file: p.file)
        _ = FloatMobileServer(environment: env)
        XCTAssertTrue(p.onDisk(phone.device))
        XCTAssertFalse(p.onDisk(ghost))
    }

    func testStartKeepsTokensWhenTheDeviceFileCannotBeRead() throws {
        let p = FlakyPushFile()
        let h = MobileHarness.make(configure: { $0.push = p.sender })
        let phone = FakePhone()
        XCTAssertTrue(mobilePair(h, phone))
        p.register(phone.device)
        // Unreadable (corrupt) and missing device files are not "no devices": nothing is pruned.
        try Data("not json".utf8).write(to: h.devicesFile)
        var env = h.server.env
        env.push = FloatMobilePush(file: p.file)
        _ = FloatMobileServer(environment: env)
        XCTAssertTrue(p.onDisk(phone.device))
        env.devicesFile = h.dir.appendingPathComponent("missing/mobile-devices.json")
        env.push = FloatMobilePush(file: p.file)
        _ = FloatMobileServer(environment: env)
        XCTAssertTrue(p.onDisk(phone.device))
    }

    func testPruneKeepsListedDevicesAndRetriesAFailedWrite() throws {
        let p = FlakyPushFile()
        p.register("aaaaaaaaaaaaaaaa")
        p.register("bbbbbbbbbbbbbbbb")
        p.failAll = true
        XCTAssertEqual(p.sender.prune(keeping: ["aaaaaaaaaaaaaaaa"]), 1)
        XCTAssertNil(p.sender.registration(device: "bbbbbbbbbbbbbbbb"))
        XCTAssertNotNil(p.sender.registration(device: "aaaaaaaaaaaaaaaa"))
        XCTAssertEqual(p.sender.pendingRemovalCount, 1)
        XCTAssertTrue(p.onDisk("bbbbbbbbbbbbbbbb"))
        p.failAll = false
        XCTAssertTrue(p.sender.retryPendingRemovals())
        XCTAssertFalse(p.onDisk("bbbbbbbbbbbbbbbb"))
        XCTAssertTrue(p.onDisk("aaaaaaaaaaaaaaaa"))
        XCTAssertEqual(p.sender.prune(keeping: ["aaaaaaaaaaaaaaaa"]), 0)
    }

    func testRevokeOfADeviceWithoutATokenNeverTouchesTheTokenFile() throws {
        let p = FlakyPushFile()
        let h = MobileHarness.make(configure: { $0.push = p.sender })
        let phone = FakePhone()
        XCTAssertTrue(mobilePair(h, phone))
        p.failAll = true
        XCTAssertTrue(h.server.revoke(phone.device))
        XCTAssertFalse(h.events.types().contains("mobile_push_cleanup_failed"))
        XCTAssertEqual(p.sender.pendingRemovalCount, 0)
    }
    func testExistingSignalsDriveAllPushKindsWithoutSocketAndSkipPhoneItems() throws {
        let f = Fixture()
        f.register(preview: true)
        var captured: FloatMobileEnvironment?
        let h = MobileHarness.make(configure: { captured = $0 })
        var env = try XCTUnwrap(captured)
        var lines: [String] = []
        env.events = { _, _ in .init(lines: lines, next: UInt64(lines.count), rotated: false) }
        env.eventsEnd = { 0 }
        let monitor = FloatMobilePushMonitor()
        monitor.poll(environment: env, sender: f.sender, devices: ["phone"])
        XCTAssertNotNil(env.chat?.postController(text: "Example reply", replyTo: nil))
        _ = env.asks.add(.init(kind: .code, title: "Do not preview this code", detail: "Private", choices: [], takesCode: true),
                         paneID: "P1", sessionName: "example", now: h.clock.now, timeout: 60, deliver: { _ in })
        XCTAssertTrue(FloatMobileChat.appendLine(["id": "decision-example", "title": "Example decision", "from": "example",
                                                  "options": [["id": "a", "label": "Example"]], "createdAt": "2026-01-01T00:00:00Z"],
                                                 to: h.chatConfig.decisions))
        // EventLog records fields at the top level, not nested under `fields`.
        lines = ["{\"type\":\"claude_exited\",\"paneID\":\"P1\",\"unexpected\":true}"]
        monitor.poll(environment: env, sender: f.sender, devices: ["phone"])
        f.sender.flush()
        XCTAssertEqual(f.requests.count, 4)
        let payloads = try f.requests.indices.map { try f.payload($0) }
        XCTAssertEqual(Set(payloads.compactMap { $0["kind"] as? String }), ["chat", "ask", "decision", "pane"])
        let ask = try XCTUnwrap(payloads.first { $0["kind"] as? String == "ask" }?["aps"] as? [String: Any])
        XCTAssertEqual((ask["alert"] as? [String: String])?["body"], "1 new message")
        XCTAssertFalse(String(describing: payloads).contains("Do not preview this code"))
        monitor.poll(environment: env, sender: f.sender, devices: ["phone"])
        f.sender.flush()
        XCTAssertEqual(f.requests.count, 4)
        f.clock.advance(10)
        _ = env.chat?.postOwner(text: "Phone message", replyTo: nil, clientID: UUID().uuidString)
        XCTAssertTrue(FloatMobileChat.appendLine(["id": "phone-decision", "title": "Phone item", "source": "app",
                                                  "options": [["id": "a", "label": "Example"]]], to: h.chatConfig.decisions))
        lines = ["{\"type\":\"turn_done\",\"paneID\":\"P1\",\"state\":\"done\"}"]
        monitor.poll(environment: env, sender: f.sender, devices: ["phone"])
        f.sender.flush()
        XCTAssertEqual(f.requests.count, 5)
        let passive = try XCTUnwrap(try f.payload(4)["aps"] as? [String: Any])
        XCTAssertEqual(passive["interruption-level"] as? String, "passive")
    }

    func testCoalescingIsPerDeviceAndLateFailureKeepsReplacement() throws {
        let f = Fixture()
        f.register()
        var replies: [(FloatMobilePush.Response) -> Void] = []
        let sender = FloatMobilePush(file: f.root.appendingPathComponent("other-push.json"), config: { f.config },
                                     keyLoader: { _ in f.key }, transport: { _, completion in replies.append(completion) }, now: { f.clock.now })
        XCTAssertEqual(sender.register(device: "one", body: f.body()), 200)
        XCTAssertEqual(sender.register(device: "two", body: f.body()), 200)
        let item = FloatMobilePush.Item(kind: "chat", id: "example", level: .normal)
        sender.deliver(item, devices: ["one", "two"])
        sender.deliver(item, devices: ["one", "two"])
        XCTAssertEqual(replies.count, 2)
        var replacement = f.body()
        replacement["token"] = String(repeating: "cd", count: 32)
        XCTAssertEqual(sender.register(device: "one", body: replacement), 200)
        // Whichever device the old response belongs to, it cannot delete a changed registration.
        replies.forEach { $0(.init(status: 400, reason: "BadDeviceToken")) }
        XCTAssertNotNil(sender.registration(device: "one"))
        XCTAssertNil(sender.registration(device: "two"))
    }

}
