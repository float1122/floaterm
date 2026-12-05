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
        #expect(rows.first?["sas"] as? String == phone.sas)
        #expect(rows.first?["name"] as? String == phone.name)
        #expect(rows.first?["expiresAt"] is String)
        #expect(rows.first?["ownerSaysSame"] is NSNull)
    }

    @Test func expiredPairingIsHiddenAndCannotBeAnswered() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        h.clock.advance(FloatPeerPairing.codeLifetime + 1)
        #expect((object(call(h, "mobile_pair_pending"))?["pending"] as? [Any])?.isEmpty == true)
        let pairing = try #require(phone.pairing)
        #expect(failed(call(h, "mobile_pair_answer", ["pairing": pairing, "same": true])) != nil)
        #expect(mobileErrorCode(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response) == "pair_expired")
        #expect(FloatMobileDeviceFile.load(h.devicesFile).devices.isEmpty)
    }

    @Test func wrongOrMissingPairingChangesNothing() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        let before = h.server.pendingPairings()
        let eventsBefore = h.events.types()
        #expect(failed(call(h, "mobile_pair_answer", ["pairing": "0000000000000000", "same": true])) != nil)
        #expect(failed(call(h, "mobile_pair_answer", ["pairing": "0000000000000000", "same": false])) != nil)
        #expect(failed(call(h, "mobile_pair_answer", ["same": true])) != nil)
        let pairing = try #require(phone.pairing)
        #expect(failed(call(h, "mobile_pair_answer", ["pairing": pairing])) != nil)
        #expect(h.server.pendingPairings() == before)
        #expect(h.events.types() == eventsBefore)
        // Still waiting for the owner.
        #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 202)
    }

    @Test func answeringSameSavesThePhoneLikeTheSettingsButton() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        let pairing = try #require(phone.pairing)
        let body = try #require(object(call(h, "mobile_pair_answer", ["pairing": pairing, "same": true])))
        #expect(body["answered"] as? String == "same")
        #expect(h.server.pendingPairings().first?.ownerSaysSame == true)
        #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 200)
        #expect(FloatMobileDeviceFile.load(h.devicesFile).devices.map(\.id) == [phone.device])
    }

    @Test func answeringDifferentRejectsLikeTheSettingsButton() throws {
        let h = MobileHarness.make()
        let phone = try startPairing(h)
        let pairing = try #require(phone.pairing)
        #expect(object(call(h, "mobile_pair_answer", ["pairing": pairing, "same": false])) != nil)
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
        _ = call(h, "mobile_pair_answer", ["pairing": try #require(phone.pairing), "same": true])
        let sas = try #require(phone.sas)
        let text = String(describing: h.events.all())
        #expect(!text.contains("CANRY7Q2") && !text.contains(url) && !text.contains(sas))
        #expect(h.events.types().contains("mobile_invite") && h.events.types().contains("mobile_pair_pending"))
    }
}
