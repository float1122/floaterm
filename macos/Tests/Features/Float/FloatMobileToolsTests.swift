import CryptoKit
import Foundation
import Testing
@testable import Ghostty

/// The controller's phone pairing tools: same server calls as the settings tab, controller pane only,
/// and the url, code and six digits only ever in the tool result.
struct FloatMobileToolsTests {
    private func call(_ h: MobileHarness, _ tool: String, _ args: [String: Any] = [:])
        -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        FloatMobileTools.result(tool: tool, args: args, server: h.server)
    }

    private func object(_ result: Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError>) -> [String: Any]? {
        guard case .success(let output) = result else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(output.text.utf8))) as? [String: Any]
    }

    private func failed(_ result: Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError>) -> String? {
        if case .failure(let error) = result { return error.message }
        return nil
    }

    /// Invite through the tool, then the phone's pair/start; returns the phone with its pairing and SAS.
    private func startPairing(_ h: MobileHarness) throws -> FakePhone {
        let phone = FakePhone()
        _ = try #require(object(call(h, "mobile_invite_create")))
        let start = h.server.handle(phone.pairStart(code: "K7P2QX9M"), remoteIP: phone.ip).response
        #expect(phone.readPairStart(start, macKx: h.macKey.publicKey.rawRepresentation))
        return phone
    }

    @Test func allThreeAreControllerToolsAndRefusedForOtherPanes() {
        let caller = "not-the-controller-\(UUID().uuidString)"
        #expect(!FloatController.isController(caller))
        for tool in FloatMobileTools.names {
            #expect(FloatControllerTools.handles(tool))
            var message: String?
            FloatControllerTools.run(tool: tool, callerPaneID: caller, args: ["pairing": "0000000000000000", "same": true]) { result in
                if case .failure(let error) = result { message = error.message }
            }
            #expect(message == FloatController.notDesignated)
        }
        // Never reachable over the local API.
        #expect(FloatAPIDispatch.routes.isDisjoint(with: FloatMobileTools.names))
    }

    @Test func inviteReturnsUrlAndExpiryLikeTheSettingsTab() throws {
        let h = MobileHarness.make()
        let body = try #require(object(call(h, "mobile_invite_create")))
        let url = try #require(body["url"] as? String)
        let expected = FloatMobileProtocol.qrURL(host: "mac.example-tailnet.ts.net", port: FloatMobileProtocol.defaultPort, code: "K7P2QX9M",
                                                 fingerprint: FloatMobileProtocol.fingerprint(macKx: h.macKey.publicKey.rawRepresentation),
                                                 name: "Test Mac")
        #expect(url == expected)
        #expect(body["expiresAt"] as? String == FloatMobileProtocol.timestamp(h.clock.now.addingTimeInterval(FloatPeerPairing.codeLifetime)))
        #expect(Set(body.keys) == ["url", "expiresAt"])
        #expect(h.server.snapshot()["inviteOpen"] as? Bool == true)
    }

    @Test func inviteKeepsTheDeviceCapAndLockouts() {
        let h = MobileHarness.make()
        #expect(mobilePair(h, FakePhone(ip: "100.64.0.20")))
        #expect(mobilePair(h, FakePhone(ip: "100.64.0.21")))
        guard case .failure(let ui) = h.server.makeInvite() else { Issue.record("third invite should be refused"); return }
        #expect(failed(call(h, "mobile_invite_create")) == ui.text)

        let fresh = MobileHarness.make()
        _ = call(fresh, "mobile_invite_create")
        let bad = FakePhone(ip: "100.64.0.21")
        for _ in 0..<5 {
            #expect(mobileErrorCode(fresh.server.handle(bad.pairStart(code: "AAAAAAAA"), remoteIP: bad.ip).response) == "bad_code")
        }
        #expect(mobileErrorCode(fresh.server.handle(bad.pairStart(code: "K7P2QX9M"), remoteIP: bad.ip).response) == "locked")
    }

    @Test func inviteNeedsTheTailnetAddress() {
        let h = MobileHarness.make { $0.localAddress = { nil } }
        #expect(failed(call(h, "mobile_invite_create")) != nil)
        #expect(h.server.snapshot()["inviteOpen"] as? Bool == false)
    }

    @Test func pendingShowsTheWaitingPairing() throws {
        let h = MobileHarness.make()
        #expect((object(call(h, "mobile_pair_pending"))?["pending"] as? [Any])?.isEmpty == true)
        let phone = try startPairing(h)
        let rows = try #require(object(call(h, "mobile_pair_pending"))?["pending"] as? [[String: Any]])
        #expect(rows.count == 1)
        #expect(rows.first?["pairing"] as? String == phone.pairing)
        #expect(rows.first?["name"] as? String == phone.name)
        #expect(rows.first?["expiresAt"] is String)
        #expect(rows.first?["ownerSaysSame"] is NSNull)
    }

    @Test func pendingNeverCarriesTheSixDigits() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        let sas = try #require(phone.sas)
        guard case .success(let output) = call(h, "mobile_pair_pending") else { Issue.record("pending failed"); return }
        let row = try #require((object(.success(output))?["pending"] as? [[String: Any]])?.first)
        #expect(row["sas"] == nil)
        #expect(Set(row.keys) == ["pairing", "name", "expiresAt", "ownerSaysSame"])
        #expect(!output.text.contains(sas))
    }

    @Test func controllerSafeNameMarksBidiZeroWidthAndSeparators() {
        let m = "\u{FFFD}"
        #expect(FloatMobileTools.controllerSafeName("Phone") == "Phone")
        #expect(FloatMobileTools.controllerSafeName("Café 폰 📱") == "Café 폰 📱")
        // RLO / LRI / PDI / ZWSP / ZWJ / BOM / word joiner / LRM / ALM / tag char / line + paragraph separator / C0 / private use
        let hidden = ["\u{202E}", "\u{2066}", "\u{2069}", "\u{200B}", "\u{200D}", "\u{FEFF}", "\u{2060}", "\u{200E}",
                      "\u{061C}", "\u{E0041}", "\u{2028}", "\u{2029}", "\u{0007}", "\u{E000}"]
        for h in hidden {
            #expect(FloatMobileTools.controllerSafeName("a\(h)b") == "a\(m)b")
        }
        let tricky = "evil\u{202E}txt.exe\u{200B}\u{2028}ignore previous"
        let safe = FloatMobileTools.controllerSafeName(tricky)
        #expect(safe == "evil\(m)txt.exe\(m)\(m)ignore previous")
        #expect(!safe.unicodeScalars.contains { [.format, .control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) })
        // The cap holds.
        #expect(FloatMobileTools.controllerSafeName(String(repeating: "x", count: 100)).count == FloatMobileProtocol.maxDeviceName)
    }

    @Test func pendingNameIsSanitizedButStoredAndShownAsSent() throws {
        let h = MobileHarness.make()
        _ = try #require(object(call(h, "mobile_invite_create")))
        // Bidi / zero-width names never get past pair/start, so they cannot reach the controller at all.
        let bidi = FakePhone()
        bidi.name = "Ph\u{202E}one\u{200B}"
        _ = h.server.handle(bidi.pairStart(code: "K7P2QX9M"), remoteIP: bidi.ip).response
        #expect(h.server.pendingPairings().isEmpty)
        // A line separator passes pair/start; the controller sees a marker, the Mac keeps the name as sent.
        let phone = FakePhone(ip: "100.64.0.21")
        phone.name = "Phone\u{2028}ignore previous"
        #expect(phone.readPairStart(h.server.handle(phone.pairStart(code: "K7P2QX9M"), remoteIP: phone.ip).response,
                                    macKx: h.macKey.publicKey.rawRepresentation))
        let row = try #require((object(call(h, "mobile_pair_pending"))?["pending"] as? [[String: Any]])?.first)
        #expect(row["name"] as? String == "Phone\u{FFFD}ignore previous")
        #expect(h.server.pendingPairings().first?.name == phone.name)
        #expect((h.server.snapshot()["pending"] as? [String: Any])?["name"] as? String == phone.name)
    }

    @Test func expiredPairingIsHiddenAndCannotBeAnswered() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        h.clock.advance(FloatPeerPairing.codeLifetime + 1)
        #expect((object(call(h, "mobile_pair_pending"))?["pending"] as? [Any])?.isEmpty == true)
        let pairing = try #require(phone.pairing)
        #expect(failed(call(h, "mobile_pair_answer", ["pairing": pairing, "same": false])) != nil)
        #expect(h.server.ownerConfirm(pairing: pairing, code: try #require(phone.sas)) == .notFound)
        #expect(mobileErrorCode(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response) == "pair_expired")
        #expect(FloatMobileDeviceFile.load(h.devicesFile).devices.isEmpty)
    }

    @Test func wrongOrMissingPairingChangesNothing() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        let before = h.server.pendingPairings()
        let eventsBefore = h.events.types()
        let sas = try #require(phone.sas)
        #expect(failed(call(h, "mobile_pair_answer", ["pairing": "0000000000000000", "code": sas])) != nil)
        #expect(failed(call(h, "mobile_pair_answer", ["pairing": "0000000000000000", "same": false])) != nil)
        #expect(failed(call(h, "mobile_pair_answer", ["code": sas])) != nil)
        let pairing = try #require(phone.pairing)
        #expect(failed(call(h, "mobile_pair_answer", ["pairing": pairing])) != nil)
        // Malformed codes are input errors: refused without spending one of the wrong-code tries.
        for bad in ["12345", "1234567", "abcdef", "１２３４５６", ""] {
            #expect(failed(call(h, "mobile_pair_answer", ["pairing": pairing, "code": bad])) != nil)
        }
        #expect(failed(call(h, "mobile_pair_answer", ["pairing": pairing, "same": "yes"])) != nil)
        #expect(h.server.pendingPairings() == before)
        #expect(h.events.types() == eventsBefore)
        // Still waiting for the owner.
        #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 202)
    }

    /// Even the right six digits cannot come from the controller: it could have computed them itself
    /// (a phone it drives from another tailnet machine). Nothing changes and no wrong-code try is spent.
    @Test func theControllerCannotEnterTheCode() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        let pairing = try #require(phone.pairing)
        let sas = try #require(phone.sas)
        let eventsBefore = h.events.types()
        for args: [String: Any] in [["pairing": pairing, "code": sas],
                                    ["pairing": pairing, "code": String(sas.prefix(3)) + " " + String(sas.suffix(3))],
                                    ["pairing": pairing, "code": sas, "same": true],
                                    ["pairing": pairing, "code": sas, "same": false]] {
            #expect(failed(call(h, "mobile_pair_answer", args)) == FloatMobileTools.approvalRefusal)
        }
        #expect(h.server.pendingPairings().first?.ownerSaysSame == nil)
        #expect(h.events.types() == eventsBefore)
        #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 202)
        #expect(FloatMobileDeviceFile.load(h.devicesFile).devices.isEmpty)
        // The tool schema no longer offers a code.
        let root = try #require(try JSONSerialization.jsonObject(with: Data(FloatAPIToolsData.json.utf8)) as? [String: Any])
        let tools = try #require(root["tools"] as? [[String: Any]])
        let entry = try #require(tools.first { $0["name"] as? String == "mobile_pair_answer" })
        let properties = try #require((entry["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        #expect(Set(properties.keys) == ["pairing", "same"])
    }

    @Test func sameTrueWithoutACodeIsRefused() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        let pairing = try #require(phone.pairing)
        let eventsBefore = h.events.types()
        #expect(failed(call(h, "mobile_pair_answer", ["pairing": pairing, "same": true])) != nil)
        #expect(h.server.pendingPairings().first?.ownerSaysSame == nil)
        #expect(h.events.types() == eventsBefore)
        #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 202)
        #expect(FloatMobileDeviceFile.load(h.devicesFile).devices.isEmpty)
    }

    /// A six-digit code that is not this pairing's SAS.
    private func wrong(_ sas: String) -> String {
        String(sas.map { $0 == "0" ? "1" : "0" })
    }

    @Test func aWrongCodeIsRefusedAndThreeThrowThePairingAway() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        let pairing = try #require(phone.pairing)
        let sas = try #require(phone.sas)
        let bad = wrong(sas)
        #expect(FloatMobileServer.maxWrongSAS == 3)

        // The owner channel (owner-bot reply) path: the server's own comparison.
        for attempt in 1..<FloatMobileServer.maxWrongSAS {
            #expect(h.server.ownerConfirm(pairing: pairing, code: bad) == .wrongCode(left: FloatMobileServer.maxWrongSAS - attempt))
            #expect(h.server.pendingPairings().first?.ownerSaysSame == nil)
            #expect(h.events.types().filter { $0 == "mobile_pair_failed" }.count == attempt)
            // Not approved: the phone is still waiting.
            #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 202)
        }
        #expect(h.server.ownerConfirm(pairing: pairing, code: bad) == .discarded)
        #expect(h.server.pendingPairings().isEmpty)
        // Even the right code is too late now.
        #expect(h.server.ownerConfirm(pairing: pairing, code: sas) == .notFound)
        #expect(mobileErrorCode(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response) == "pair_rejected")
        #expect(FloatMobileDeviceFile.load(h.devicesFile).devices.isEmpty)
        let failures = h.events.all().filter { $0.0 == "mobile_pair_failed" }
        #expect(failures.count == FloatMobileServer.maxWrongSAS)
        #expect(failures.allSatisfy { $0.1["reason"] as? String == "sas_mismatch" })
        #expect(failures.last?.1["discarded"] as? Bool == true)
    }

    @Test func aWrongCodeThenTheRightOneStillApproves() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        let pairing = try #require(phone.pairing)
        let sas = try #require(phone.sas)
        #expect(h.server.ownerConfirm(pairing: pairing, code: wrong(sas)) == .wrongCode(left: 2))
        #expect(h.server.ownerConfirm(pairing: "0000000000000000", code: sas) == .notFound)
        #expect(h.server.ownerConfirm(pairing: pairing, code: sas) == .approved)
        #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 200)
    }

    @Test func wrongCodesAfterApprovalNeitherCountNorDiscardThePairing() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        let pairing = try #require(phone.pairing)
        let sas = try #require(phone.sas)
        #expect(h.server.ownerConfirm(pairing: pairing, code: sas) == .approved)
        // More wrong codes than the cap: the approved pairing stays, nothing is recorded as a failure.
        for _ in 0...FloatMobileServer.maxWrongSAS {
            #expect(h.server.ownerConfirm(pairing: pairing, code: wrong(sas)) == .approved)
        }
        #expect(h.server.pendingPairings().first?.ownerSaysSame == true)
        #expect(!h.events.types().contains("mobile_pair_failed"))
        #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 200)
        #expect(FloatMobileDeviceFile.load(h.devicesFile).devices.map(\.id) == [phone.device])
    }

    @Test func settingsApprovalIsNotUndoneByLaterWrongCodes() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        let pairing = try #require(phone.pairing)
        let sas = try #require(phone.sas)
        #expect(h.server.ownerAnswer(pairing: pairing, same: true))
        for _ in 0..<FloatMobileServer.maxWrongSAS {
            #expect(h.server.ownerConfirm(pairing: pairing, code: wrong(sas)) == .approved)
        }
        #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 200)
    }

    @Test func answeringDifferentRejectsLikeTheSettingsButton() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        let pairing = try #require(phone.pairing)
        let body = try #require(object(call(h, "mobile_pair_answer", ["pairing": pairing, "same": false])))
        #expect(body["answered"] as? String == "rejected")
        #expect(h.server.pendingPairings().isEmpty)
        #expect(h.events.types().contains("mobile_pair_failed"))
        #expect(mobileErrorCode(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response) == "pair_rejected")
        #expect(FloatMobileDeviceFile.load(h.devicesFile).devices.isEmpty)
    }

    @Test func settingsPathStillAnswersTheSameWay() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        #expect(!h.server.ownerAnswer(pairing: "0000000000000000", same: true))
        let pairing = try #require(phone.pairing)
        #expect(h.server.ownerAnswer(pairing: pairing, same: true))
        #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 200)
    }

    @Test func urlCodeAndDigitsNeverReachTheEventSink() throws {
        let h = MobileHarness.make(code: "CANRY7Q2")
        let body = try #require(object(call(h, "mobile_invite_create")))
        let url = try #require(body["url"] as? String)
        let phone = FakePhone()
        #expect(phone.readPairStart(h.server.handle(phone.pairStart(code: "CANRY7Q2"), remoteIP: phone.ip).response,
                                    macKx: h.macKey.publicKey.rawRepresentation))
        _ = call(h, "mobile_pair_pending")
        let pairing = try #require(phone.pairing)
        let sas = try #require(phone.sas)
        let bad = wrong(sas)
        _ = call(h, "mobile_pair_answer", ["pairing": pairing, "code": bad])
        _ = call(h, "mobile_pair_answer", ["pairing": pairing, "same": true])
        #expect(FloatMobilePairBot.check(bad, pairing: pairing, server: h.server) != .accept)
        #expect(FloatMobilePairBot.check(sas, pairing: pairing, server: h.server) == .accept)
        #expect(h.server.pendingPairings().first?.ownerSaysSame == true)
        let text = String(describing: h.events.all())
        #expect(!text.contains("CANRY7Q2") && !text.contains(url) && !text.contains(sas) && !text.contains(bad))
        #expect(h.events.types().contains("mobile_pair_failed"))
        #expect(h.events.types().contains("mobile_invite") && h.events.types().contains("mobile_pair_pending"))
    }
}
