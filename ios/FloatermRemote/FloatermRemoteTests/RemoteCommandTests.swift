import CryptoKit
import XCTest
@testable import FloatermRemote

/// Stage 4 pane commands on the phone side: request shape, the bio-key signature and refusal reasons.
final class RemoteCommandTests: XCTestCase {
    let sign = P256.Signing.PrivateKey()
    let bio = P256.Signing.PrivateKey()
    let session = RemoteClient.Session(id: "00112233445566778899aabbccddeeff",
                                       keys: RemoteProtocol.SessionKeys(c2m: SymmetricKey(size: .bits256), m2c: SymmetricKey(size: .bits256),
                                                                        confirm: Data()))

    struct SentRequest {
        let line: String
        let headers: [String: String]
        let body: Data
    }

    static func parse(_ bytes: Data) -> SentRequest? {
        guard let split = bytes.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: bytes[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return SentRequest(line: head.first ?? "", headers: headers, body: Data(bytes[split.upperBound...]))
    }

    /// A client with software keys and an open session; `answer` is the Mac's plaintext reply and status.
    func client(status: Int = 200, answer: String, sent: @escaping (SentRequest) -> Void) -> RemoteClient {
        let keys = RemoteKeyStore.Keys(sign: SoftwareSigner(key: sign), bio: SoftwareSigner(key: bio), kx: Curve25519.KeyAgreement.PrivateKey())
        let mac = PairedMac(host: "mac.example-tailnet.ts.net", port: 47822, name: "Work Mac", device: keys.device, macKx: "",
                            expiresAt: "2027-03-01T00:00:00Z")
        let client = RemoteClient(mac: mac, keys: keys)
        client.session = session
        let m2c = session.keys.m2c, id = session.id
        client.transport = { _, _, bytes in
            let request = try XCTUnwrap(Self.parse(bytes))
            sent(request)
            let seq = try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))
            let sealed = try XCTUnwrap(RemoteProtocol.seal(Data(answer.utf8), key: m2c, direction: .m2c, channel: .http, session: id, seq: seq))
            return RemoteHTTPResponse(status: status, headers: ["content-type": "application/octet-stream", "x-ft-seq": String(seq)], body: sealed)
        }
        return client
    }

    func testSendIsSignedWithTheBioKeyAndSealed() async throws {
        var captured: SentRequest?
        let client = client(answer: #"{"sent":true}"#) { captured = $0 }
        let object = try await client.run(.send(text: "make test", clientID: "client-0001"), pane: "6F1C-AB")
        XCTAssertEqual(object["sent"] as? Bool, true)
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.line, "POST /v1/panes/6F1C-AB/send HTTP/1.1")
        XCTAssertEqual(request.headers["x-ft-key"], "b")
        // The signature is over §6's signing string and verifies with the bio key only.
        let signing = RemoteProtocol.requestSigningBytes(device: client.keys.device, session: session.id, method: "POST",
                                                         target: "/v1/panes/6F1C-AB/send", body: request.body,
                                                         ts: try XCTUnwrap(request.headers["x-ft-ts"]), nonce: try XCTUnwrap(request.headers["x-ft-nonce"]),
                                                         seq: try XCTUnwrap(request.headers["x-ft-seq"]), key: "b")
        let sig = try P256.Signing.ECDSASignature(derRepresentation: XCTUnwrap(Data(base64Encoded: XCTUnwrap(request.headers["x-ft-sig"]))))
        XCTAssertTrue(bio.publicKey.isValidSignature(sig, for: signing))
        XCTAssertFalse(sign.publicKey.isValidSignature(sig, for: signing))
        // The body is sealed, never plain JSON, and opens to exactly the command.
        XCTAssertNil(try? JSONSerialization.jsonObject(with: request.body))
        let plain = try XCTUnwrap(RemoteProtocol.open(request.body, key: session.keys.c2m, direction: .c2m, channel: .http, session: session.id,
                                                      seq: try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))))
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: plain) as? [String: Any])
        XCTAssertEqual(body["text"] as? String, "make test")
        XCTAssertEqual(body["clientID"] as? String, "client-0001")
    }

    func testEveryCommandHasItsPathAndBody() async throws {
        var lines: [String] = []
        var bodies: [[String: Any]] = []
        let client = client(answer: "{}") { request in
            lines.append(request.line)
            let seq = UInt64(request.headers["x-ft-seq"] ?? "") ?? 0
            let plain = RemoteProtocol.open(request.body, key: self.session.keys.c2m, direction: .c2m, channel: .http, session: self.session.id, seq: seq)
            bodies.append(plain.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? ["unopened": true])
        }
        try await client.run(.answer(hash: "ab12", choice: 2, label: "No"), pane: "P1")
        try await client.run(.resume, pane: "P1")
        try await client.run(.switchAccount(profileID: "p2", name: "Account 2"), pane: "P1")
        XCTAssertEqual(lines, ["POST /v1/panes/P1/prompt-answer HTTP/1.1", "POST /v1/panes/P1/resume HTTP/1.1",
                               "POST /v1/panes/P1/switch-account HTTP/1.1"])
        XCTAssertEqual(bodies[0]["hash"] as? String, "ab12")
        XCTAssertEqual(bodies[0]["choice"] as? Int, 2)
        XCTAssertEqual(bodies[0].count, 2)
        XCTAssertTrue(bodies[1].isEmpty)
        XCTAssertEqual(bodies[2] as? [String: String], ["profileID": "p2"])
        // A pane id is escaped into one path segment.
        XCTAssertEqual(RemoteCommand.resume.target(pane: "a/b c"), "/v1/panes/a%2Fb%20c/resume")
    }

    @MainActor
    func testBusyRefusalCarriesTheMacsReason() async throws {
        let reason = "Claude가 아직 작업 중이거나 답을 기다리는 중이라 안 보냈어 (state: running)"
        let client = client(status: 409, answer: #"{"error":{"code":"busy","message":"busy"},"reason":"\#(reason)"}"#) { _ in }
        do {
            try await client.run(.send(text: "ls", clientID: "client-0002"), pane: "P1")
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? RemoteClientError, .refused(status: 409, code: "busy", reason: reason))
            XCTAssertEqual(AppModel.describeCommand(error), reason)
        }
        // Without a reason it stays a plain server error.
        let plain = self.client(status: 404, answer: #"{"error":{"code":"not_found"}}"#) { _ in }
        do {
            try await plain.run(.resume, pane: "P9")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? RemoteClientError, .server(status: 404, code: "not_found"))
            XCTAssertEqual(AppModel.describeCommand(error), "그 패널이 맥에 없어")
        }
    }

    func testAnswerConfirmationShowsTheWholeDetailButSendsOnlyHashAndChoice() {
        let long = "echo " + String(repeating: "x", count: 1200) + " && make release-tail-marker"
        let command = RemoteCommand.answer(hash: "ab12", choice: 1, label: "Yes", detail: long)
        // The sheet shows every character of the command and the choice, nothing cut.
        XCTAssertTrue(command.preview.contains(long))
        XCTAssertTrue(command.preview.hasSuffix("1. Yes"))
        XCTAssertEqual(command.body.count, 2)
        XCTAssertEqual(command.body["hash"] as? String, "ab12")
        XCTAssertEqual(command.body["choice"] as? Int, 1)
        XCTAssertEqual(RemoteCommand.answer(hash: "ab12", choice: 2, label: "No").preview, "2. No")
    }

    func testSendTextIsCheckedBeforeFaceID() {
        XCTAssertNil(RemoteCommand.sendProblem("make test"))
        XCTAssertNil(RemoteCommand.sendProblem(String(repeating: "가", count: 500)))
        for bad in ["", "   ", "two\nlines", "tab\there", "esc\u{1B}[0m", "zero\u{200B}width", "bidi\u{202E}x", String(repeating: "a", count: 501)] {
            XCTAssertNotNil(RemoteCommand.sendProblem(bad), bad.debugDescription)
        }
    }

    func testPaneRowsCarryPromptAndProfilesParse() throws {
        let row: [String: Any] = ["paneID": "P1", "title": "docs", "state": "question", "profileID": "p1", "claudeRunning": true,
                                  "prompt": ["hash": "ab12", "question": "Do you want to proceed?", "title": "Bash command", "detail": "make",
                                             "options": [["number": 1, "label": "Yes"], ["number": 2, "label": "No"], ["number": 12, "label": "x"]]]]
        let pane = try XCTUnwrap(RemotePane(row))
        XCTAssertEqual(pane.prompt?.hash, "ab12")
        XCTAssertEqual(pane.prompt?.options.map(\.number), [1, 2])
        XCTAssertFalse(pane.canResume)
        XCTAssertNil(RemotePane(["paneID": "P2", "prompt": NSNull()])?.prompt)
        XCTAssertNil(RemotePrompt(["hash": "ab12", "options": []]))
        XCTAssertTrue(RemotePane(["paneID": "P3", "claudeRunning": false])?.canResume == true)
        XCTAssertEqual(RemoteProfile(["profileID": "p2", "profileName": "Account 2"]), RemoteProfile(id: "p2", name: "Account 2"))
        XCTAssertNil(RemoteProfile(["profileName": "no id"]))
    }

    @MainActor
    func testFakeDataRefusesOnlyAWorkingPane() async {
        let defaults = UserDefaults(suiteName: "command-tests-\(UUID().uuidString)")!
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults)
        let working = try! XCTUnwrap(model.panes.first { $0.state == "working" })
        let idle = try! XCTUnwrap(model.panes.first { $0.state == "idle" })
        let refused = await model.run(.send(text: "ls", clientID: "client-0003"), on: working)
        XCTAssertNotNil(refused)
        let sent = await model.run(.send(text: "ls", clientID: "client-0004"), on: idle)
        XCTAssertNil(sent)
        let bad = await model.run(.send(text: "a\nb", clientID: "client-0005"), on: idle)
        XCTAssertNotNil(bad)
    }
}
