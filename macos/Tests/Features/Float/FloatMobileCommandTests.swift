import CryptoKit
import Foundation
import Testing
@testable import Ghostty

// Stage 4: pane commands from the phone (MOBILE-PROTOCOL.md §10.4–10.6). The Mac-side tools are fakes
// (MobileCommands); these tests check the gate in front of them: signatures, replay, the bio key, body
// checks, refusal reasons and the event each command leaves.

struct FloatMobileCommandTests {
    static func post(_ h: MobileHarness, _ phone: FakePhone, _ target: String, _ json: [String: Any], key: String = "b")
        -> (status: Int, body: [String: Any]?) {
        FloatMobileChatTests.post(h, phone, target, json, key: key)
    }

    static func error(_ body: [String: Any]?) -> (code: String?, reason: String?) {
        let error = body?["error"] as? [String: Any]
        return (error?["code"] as? String, body?["reason"] as? String)
    }

    static func commandEvents(_ h: MobileHarness) -> [(String, [String: Any])] {
        h.events.all().filter { ["mobile_send", "mobile_prompt_answer", "mobile_resume", "mobile_switch_account"].contains($0.0) }
    }

    @Test func switchAccountRequiresAClaudePaneWithLiveOrRecordedSession() {
        for client: FloatClient in [.codex, .gemini, .custom, .unknown("future")] {
            #expect(FloatMobileLiveCommands.switchAccountRefusal(client: client, liveClaude: true, sessionID: "s1") != nil)
        }
        for client: FloatClient? in [nil, .claude] {
            #expect(FloatMobileLiveCommands.switchAccountRefusal(client: client, liveClaude: false, sessionID: nil) != nil)
            #expect(FloatMobileLiveCommands.switchAccountRefusal(client: client, liveClaude: false, sessionID: "") != nil)
            #expect(FloatMobileLiveCommands.switchAccountRefusal(client: client, liveClaude: true, sessionID: nil) == nil)
            #expect(FloatMobileLiveCommands.switchAccountRefusal(client: client, liveClaude: false, sessionID: "s1") == nil)
        }
        let reply = FloatMobileServer.answer(.refused("Claude 세션이 없어"), ok: [:])
        #expect(reply.status == 409)
        #expect(Self.error(reply.body).code == "busy")
    }

    @Test func switchAccountEventOmitsUnvalidatedProfileID() {
        let (h, phone) = FloatMobileRequestTests.ready()
        h.commands.outcome = .invalid("그런 계정이 없어")
        let result = Self.post(h, phone, "/v1/panes/P1/switch-account", ["profileID": "unregistered@example.invalid"])
        #expect(result.status == 400)
        let event = Self.commandEvents(h).last
        #expect(event?.1["profileID"] == nil)
        #expect(event?.1["result"] as? String == "bad_request")
    }

    // MARK: Routes

    @Test func commandRoutesAreLiveWriteRoutes() {
        for path in ["/v1/panes/P1/send", "/v1/panes/P1/prompt-answer", "/v1/panes/P1/resume", "/v1/panes/P1/switch-account"] {
            let route = FloatMobileServer.route(method: "POST", path: path)
            #expect(route?.grade == .write, "\(path)")
            #expect(route?.implemented == true, "\(path)")
        }
    }

    // MARK: Send

    @Test func sendTypesOnceAndRecordsOnlyTheLength() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let (status, body) = Self.post(h, phone, "/v1/panes/P1/send", ["text": "make test", "clientID": "client-0001"])
        #expect(status == 200)
        #expect(body?["sent"] as? Bool == true)
        #expect(h.commands.calls() == ["send:P1:make test"])
        let event = try #require(Self.commandEvents(h).first)
        #expect(event.0 == "mobile_send")
        #expect(event.1["length"] as? Int == 9)
        #expect(event.1["result"] as? String == "ok")
        #expect(event.1["pane"] as? String == "P1")
        #expect(event.1["by"] as? String == "mobile:" + phone.device.prefix(8))
        #expect(!String(describing: event.1).contains("make test"))
    }

    @Test func sendNeedsTheBioKey() {
        let (h, phone) = FloatMobileRequestTests.ready()
        let (status, body) = Self.post(h, phone, "/v1/panes/P1/send", ["text": "ls"], key: "n")
        #expect(status == 403)
        #expect(Self.error(body).code == "biometric_required")
        #expect(h.commands.calls().isEmpty)
        #expect(Self.commandEvents(h).isEmpty)
    }

    @Test func badSignatureStaleTimeAndReplayNeverType() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        func send(_ request: FloatMobileRequest) -> FloatMobileResponse { h.server.handle(request, remoteIP: phone.ip).response }
        // A signature from a key that is not the device's.
        var forged = phone.request("POST", "/v1/panes/P1/send", json: ["text": "ls"], key: "b", now: h.clock.now)
        forged.headers["x-ft-sig"] = (try P256.Signing.PrivateKey().signature(for: Data("x".utf8))).derRepresentation.base64EncodedString()
        #expect(mobileErrorCode(send(forged)) == "bad_signature")
        // No signature headers at all.
        let bare = FloatMobileRequest(method: "POST", target: "/v1/panes/P1/send", headers: [:], body: Data())
        #expect(mobileErrorCode(send(bare)) == "unknown_device")
        // The body changed after signing.
        let tampered = phone.request("POST", "/v1/panes/P1/send", json: ["text": "ls"], key: "b", now: h.clock.now) { $0[$0.startIndex] ^= 1 }
        #expect(mobileErrorCode(send(tampered)) == "bad_signature")
        // Old timestamp.
        let stale = phone.request("POST", "/v1/panes/P1/send", json: ["text": "ls"], key: "b", now: h.clock.now, tsOffset: -61)
        #expect(mobileErrorCode(send(stale)) == "stale_ts")
        #expect(h.commands.calls().isEmpty)
        // A good request goes through once; the same bytes again are a replay.
        let once = phone.request("POST", "/v1/panes/P1/send", json: ["text": "ls"], key: "b", now: h.clock.now)
        #expect(send(once).status == 200)
        #expect(mobileErrorCode(send(once)) == "replay")
        #expect(h.commands.calls() == ["send:P1:ls"])
        #expect(Self.commandEvents(h).count == 1)
    }

    @Test func busyPaneRefusalReasonComesBackAndIsRecorded() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let reason = "Claude가 아직 작업 중이거나 답을 기다리는 중이라 안 보냈어 (state: running)"
        h.commands.outcome = .refused(reason)
        let (status, body) = Self.post(h, phone, "/v1/panes/P1/send", ["text": "next step"])
        #expect(status == 409)
        #expect(Self.error(body).code == "busy")
        #expect(Self.error(body).reason == reason)
        let event = try #require(Self.commandEvents(h).first)
        #expect(event.0 == "mobile_send")
        #expect(event.1["result"] as? String == "busy")
        #expect(event.1["length"] as? Int == 9)
    }

    @Test func sendTextIsCheckedBeforeTheMacTool() {
        let (h, phone) = FloatMobileRequestTests.ready()
        let peer = "<peer-message trust=\"untrusted\">x</peer-message>"
        for text in ["two\nlines", String(repeating: "a", count: 501), "   ", "tab\there", "esc\u{1B}[0m", "zero\u{200B}width", peer] {
            let (status, body) = Self.post(h, phone, "/v1/panes/P1/send", ["text": text])
            #expect(status == 400, "\(text.debugDescription)")
            #expect(Self.error(body).code == "bad_request")
            #expect(Self.error(body).reason?.isEmpty == false)
        }
        for json: [String: Any] in [[:], ["text": 5], ["text": "ls", "extra": 1], ["text": "ls", "clientID": "short"]] {
            #expect(Self.post(h, phone, "/v1/panes/P1/send", json).status == 400, "\(json)")
        }
        #expect(Self.post(h, phone, "/v1/panes/bad!id/send", ["text": "ls"]).status == 400)
        #expect(h.commands.calls().isEmpty)
    }

    @Test func aRepeatedClientIDTypesOnlyOnce() {
        let (h, phone) = FloatMobileRequestTests.ready()
        #expect(Self.post(h, phone, "/v1/panes/P1/send", ["text": "ls", "clientID": "client-0002"]).status == 200)
        let again = Self.post(h, phone, "/v1/panes/P1/send", ["text": "ls", "clientID": "client-0002"])
        #expect(again.status == 200)
        #expect(again.body?["duplicate"] as? Bool == true)
        #expect(h.commands.calls().count == 1)
        // A refused send is not remembered: retrying the same clientID tries again.
        h.commands.outcome = .refused("busy")
        #expect(Self.post(h, phone, "/v1/panes/P1/send", ["text": "pwd", "clientID": "client-0003"]).status == 409)
        h.commands.outcome = .ok
        #expect(Self.post(h, phone, "/v1/panes/P1/send", ["text": "pwd", "clientID": "client-0003"]).status == 200)
        #expect(h.commands.calls().count == 3)
    }

    @Test func twoConcurrentSendsWithTheSameClientIDTypeOnce() {
        let (h, phone) = FloatMobileRequestTests.ready()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        // The first send stays inside the Mac tool until the second request has its answer.
        h.commands.during = { _ in
            entered.signal()
            _ = release.wait(timeout: .now() + 30)
        }
        let payload: [String: Any] = ["text": "ls", "clientID": "client-0009"]
        let firstDone = DispatchSemaphore(value: 0)
        let firstBox = FloatMobileOutcomeBox()
        // A thread of its own: a busy GCD pool (the whole suite runs in parallel) must not delay it.
        Thread {
            let first = h.server.commandAnswer("pane_send", paneID: "P1", payload: payload, device: phone.device)
            firstBox.set(first.status == 200 ? .ok : .failed("\(first.status)"))
            firstDone.signal()
        }.start()
        #expect(entered.wait(timeout: .now() + 30) == .success)
        h.commands.during = nil
        let second = h.server.commandAnswer("pane_send", paneID: "P1", payload: payload, device: phone.device)
        release.signal()
        #expect(firstDone.wait(timeout: .now() + 30) == .success)
        #expect(firstBox.value == .ok)
        #expect(second.status == 409)
        #expect(Self.error(second.body).code == "busy")
        #expect(Self.error(second.body).reason?.isEmpty == false)
        #expect(h.commands.calls() == ["send:P1:ls"])
        // Once the first went through, the same clientID is a duplicate, still typed once.
        let third = h.server.commandAnswer("pane_send", paneID: "P1", payload: payload, device: phone.device)
        #expect(third.status == 200)
        #expect(third.body["duplicate"] as? Bool == true)
        #expect(h.commands.calls().count == 1)
    }

    @Test func aRefusedSendReleasesItsClientIDReservation() {
        let book = FloatMobileSentBook()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(book.reserve("k", now: now) == .reserved)
        #expect(book.reserve("k", now: now) == .inFlight)
        book.release("k")
        #expect(book.reserve("k", now: now) == .reserved)
        book.confirm("k", now: now)
        #expect(book.reserve("k", now: now) == .sent)
        #expect(book.reserve("k", now: now.addingTimeInterval(FloatMobileSentBook.memory + 1)) == .reserved)
    }

    @Test func unknownPaneIsNotFound() {
        let (h, phone) = FloatMobileRequestTests.ready()
        h.commands.outcome = .notFound
        let (status, body) = Self.post(h, phone, "/v1/panes/P9/send", ["text": "ls"])
        #expect(status == 404)
        #expect(Self.error(body).code == "not_found")
    }

    // MARK: Prompt answer

    @Test func promptAnswerPressesTheChoiceWithItsHash() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let (status, body) = Self.post(h, phone, "/v1/panes/P2/prompt-answer", ["hash": "ab12cd34ef56", "choice": 1])
        #expect(status == 200)
        #expect(body?["answered"] as? Bool == true)
        #expect(h.commands.calls() == ["answer:P2:ab12cd34ef56:1"])
        let event = try #require(Self.commandEvents(h).first)
        #expect(event.0 == "mobile_prompt_answer")
        #expect(event.1["choice"] as? Int == 1)
        #expect(event.1["result"] as? String == "ok")
    }

    @Test func promptAnswerRefusesTheControllerPaneAndBadBodies() {
        let (h, phone) = FloatMobileRequestTests.ready()
        h.commands.controllerPanes = ["P1"]
        let own = Self.post(h, phone, "/v1/panes/P1/prompt-answer", ["hash": "ab12", "choice": 1])
        #expect(own.status == 403)
        #expect(Self.error(own.body).code == "forbidden")
        for json: [String: Any] in [["choice": 1], ["hash": "", "choice": 1], ["hash": "ab12"], ["hash": "ab12", "choice": 0],
                                    ["hash": "ab12", "choice": 10], ["hash": "ab12", "choice": "1"], ["hash": "a b", "choice": 1],
                                    ["hash": "ab12", "choice": 1, "extra": true]] {
            #expect(Self.post(h, phone, "/v1/panes/P2/prompt-answer", json).status == 400, "\(json)")
        }
        #expect(h.commands.calls().isEmpty)
        #expect(Self.commandEvents(h).first?.1["result"] as? String == "forbidden")
    }

    @Test func aChangedPromptIsAConflictWithItsReason() {
        let (h, phone) = FloatMobileRequestTests.ready()
        h.commands.outcome = .conflict("권한 창이 바뀌었어")
        let (status, body) = Self.post(h, phone, "/v1/panes/P2/prompt-answer", ["hash": "ab12", "choice": 2])
        #expect(status == 409)
        #expect(Self.error(body).code == "conflict")
        #expect(Self.error(body).reason == "권한 창이 바뀌었어")
    }

    // MARK: Resume and switch account

    @Test func resumeTakesAnEmptyBody() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let (status, body) = Self.post(h, phone, "/v1/panes/P1/resume", [:])
        #expect(status == 200)
        #expect(body?["resumed"] as? Bool == true)
        #expect(Self.post(h, phone, "/v1/panes/P1/resume", ["force": true]).status == 400)
        h.commands.outcome = .refused("이 패널의 세션 ID를 아직 몰라서 안 보냈어")
        let refused = Self.post(h, phone, "/v1/panes/P1/resume", [:])
        #expect(refused.status == 409)
        #expect(Self.error(refused.body).reason == "이 패널의 세션 ID를 아직 몰라서 안 보냈어")
        #expect(h.commands.calls() == ["resume:P1", "resume:P1"])
        #expect(Self.commandEvents(h).map { $0.1["result"] as? String } == ["ok", "busy"])
    }

    @Test func switchAccountNeedsAProfileID() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let (status, body) = Self.post(h, phone, "/v1/panes/P1/switch-account", ["profileID": "p2"])
        #expect(status == 200)
        #expect(body?["profileID"] as? String == "p2")
        for json: [String: Any] in [[:], ["profileID": ""], ["profileID": 2], ["best": true], ["profileID": "p2", "best": true],
                                    ["profileID": String(repeating: "p", count: 65)]] {
            #expect(Self.post(h, phone, "/v1/panes/P1/switch-account", json).status == 400, "\(json)")
        }
        h.commands.outcome = .invalid("그런 계정이 없어")
        let unknown = Self.post(h, phone, "/v1/panes/P1/switch-account", ["profileID": "p9"])
        #expect(unknown.status == 400)
        #expect(Self.error(unknown.body).reason == "그런 계정이 없어")
        h.commands.outcome = .refused("작업 중이라 지금은 계정을 바꿀 수 없어")
        #expect(Self.post(h, phone, "/v1/panes/P1/switch-account", ["profileID": "p2"]).status == 409)
        #expect(h.commands.calls() == ["switch:P1:p2", "switch:P1:p9", "switch:P1:p2"])
        let event = try #require(Self.commandEvents(h).first)
        #expect(event.0 == "mobile_switch_account")
        #expect(event.1["profileID"] as? String == "p2")
    }

    // MARK: What the phone needs to build the commands

    @Test func panesCarryTheOpenPromptAndTheProfiles() throws {
        let h = MobileHarness.make(panes: [
            ["paneID": "P1", "title": "build", "state": "question", "isController": false, "claude_running": true],
            ["paneID": "P2", "title": "docs", "state": "idle", "isController": false, "claude_running": true],
        ])
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        h.commands.prompts = ["P1": ["hash": "ab12", "question": "Do you want to proceed?", "title": "Bash command",
                                     "detail": "make test", "options": [["number": 1, "label": "Yes"], ["number": 2, "label": "No"]]],
                              "P2": ["hash": "never"]]
        let (status, body) = FloatMobileScreenTests.get(h, phone, "/v1/panes")
        #expect(status == 200)
        let panes = try #require(body?["panes"] as? [[String: Any]])
        let prompt = try #require(panes.first { $0["paneID"] as? String == "P1" }?["prompt"] as? [String: Any])
        #expect(prompt["hash"] as? String == "ab12")
        #expect((prompt["options"] as? [[String: Any]])?.count == 2)
        // Only a pane that is asking gets a prompt.
        #expect(panes.first { $0["paneID"] as? String == "P2" }?["prompt"] is NSNull)
        let profiles = try #require(body?["profiles"] as? [[String: Any]])
        #expect(profiles.map { $0["profileID"] as? String } == ["p1", "p2"])
    }
}


extension FloatMobileCommandTests {
    @Test func refusedPromptRecordsOneDenialWithoutAnswerValues() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        h.commands.outcome = .forbidden("private-label-do-not-record")
        let result = Self.post(h, phone, "/v1/panes/P2/prompt-answer", ["hash": "ab12", "choice": 2])
        #expect(result.status == 403)
        let denied = h.events.all().filter { $0.0 == "mobile_denied" }
        #expect(denied.count == 1)
        let fields = try #require(denied.first?.1)
        #expect(Set(fields.keys) == ["route", "reason", "paneID"])
        #expect(fields["paneID"] as? String == "P2")
        #expect(fields["reason"] as? String == "phone_refusal")
        #expect(!String(describing: fields).contains("private-label"))
    }

    @Test func malformedWriteRecordsDenialWithoutPayload() {
        let (h, phone) = FloatMobileRequestTests.ready()
        let result = Self.post(h, phone, "/v1/panes/P2/send", ["unexpected": "private-answer-value"])
        #expect(result.status == 400)
        let denied = h.events.all().filter { $0.0 == "mobile_denied" }
        #expect(denied.count == 1)
        #expect(!String(describing: denied).contains("private-answer-value"))
    }
}
