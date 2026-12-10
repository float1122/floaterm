import CryptoKit
import Foundation
import LocalAuthentication
import Testing
@testable import Ghostty

// MARK: Fakes

final class MobileClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

final class MobileEvents {
    private let lock = NSLock()
    private var items: [(String, [String: Any])] = []
    func add(_ type: String, _ fields: [String: Any]) { lock.lock(); items.append((type, fields)); lock.unlock() }
    func types() -> [String] { lock.lock(); defer { lock.unlock() }; return items.map(\.0) }
    func all() -> [(String, [String: Any])] { lock.lock(); defer { lock.unlock() }; return items }
}

/// Fake pane screens, by pane id (raw text, before masking).
final class MobileScreens {
    private let lock = NSLock()
    private var texts: [String: String] = ["P1": "$ make\nok\n"]
    private(set) var reads = 0
    func set(_ id: String, _ text: String?) { lock.lock(); texts[id] = text; lock.unlock() }
    func text(_ id: String) -> String? { lock.lock(); defer { lock.unlock() }; reads += 1; return texts[id] }
}

/// Fake pane commands (stage 4): records each call and answers with `outcome`.
final class MobileCommands {
    private let lock = NSLock()
    private var items: [String] = []
    var outcome: FloatMobileCommandOutcome = .ok
    var controllerPanes: Set<String> = []
    var prompts: [String: [String: Any]] = [:]
    var profiles: [[String: Any]] = [["profileID": "p1", "profileName": "Account 1"], ["profileID": "p2", "profileName": "Account 2"]]
    /// Runs inside each call after it is recorded, outside the lock (a test can hold a send in flight).
    var during: ((String) -> Void)?
    func call(_ text: String) -> FloatMobileCommandOutcome {
        lock.lock()
        items.append(text)
        let result = outcome
        let hook = during
        lock.unlock()
        hook?(text)
        return result
    }
    func calls() -> [String] { lock.lock(); defer { lock.unlock() }; return items }
}

final class MobileWhois {
    var table: [String: String] = ["100.64.0.20": "nodekey:phone", "100.64.0.21": "nodekey:other", "100.64.0.22": "nodekey:third"]
    /// Hostinfo.OS per address; missing = "iOS" (the fake phones), an empty string = no OS reported.
    var os: [String: String] = [:]

    func node(_ ip: String) -> FloatTailnetNode? {
        table[ip].map { FloatTailnetNode(key: $0, name: "node-" + ip.split(separator: ".").last.map(String.init)!, os: os[ip] ?? "iOS", ip: ip) }
    }
}

struct MobileHarness {
    let server: FloatMobileServer
    let clock: MobileClock
    let events: MobileEvents
    let dir: URL
    let macKey: Curve25519.KeyAgreement.PrivateKey
    let whois: MobileWhois
    let screens: MobileScreens
    let registry: FloatSecretRegistry
    let eventLog: FloatEventLog
    /// Temp chat files (never the user's): inbox, chat log, decisions.
    let chatConfig: FloatMobileChatConfig
    let asks: FloatMobileAsks
    let avatars: FloatAvatarStore
    /// Temp practice records (never the user's).
    let practice: FloatPracticeStore
    let commands: MobileCommands

    static func make(code: String = "K7P2QX9M", panes: [[String: Any]]? = nil, configure: (inout FloatMobileEnvironment) -> Void = { _ in }) -> MobileHarness {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("float-mobile-\(UUID().uuidString)", isDirectory: true)
        let clock = MobileClock()
        let events = MobileEvents()
        let macKey = Curve25519.KeyAgreement.PrivateKey()
        let whois = MobileWhois()
        let screens = MobileScreens()
        let registry = FloatSecretRegistry()
        let eventLog = FloatEventLog(file: dir.appendingPathComponent("events.jsonl"))
        var env = FloatMobileEnvironment(
            devicesFile: dir.appendingPathComponent("mobile-devices.json"),
            macKey: { macKey },
            whois: { whois.table[$0] },
            now: { clock.now },
            record: { events.add($0, $1) },
            localAddress: { "100.64.0.10" },
            selfName: { "mac.example-tailnet.ts.net" },
            macName: { "Test Mac" },
            panes: {
                panes ?? [["paneID": "P1", "title": "build", "windowTitle": "W", "isController": true, "role": NSNull(),
                  "sessionName": "build", "state": "idle", "crashed": false, "busy": false, "subagents": 0,
                  "profileID": "p1", "profileName": "Account 1", "authFailing": false, "tokens1h": NSNull(),
                  "quota": NSNull(), "claude_running": true,
                  "email": "private-mail-marker", "cwd": "/tmp/project", "sessionID": "s-123", "session_id": "s-123"]]
            })
        let chatConfig = FloatMobileChatConfig(inbox: dir.appendingPathComponent("inbox.jsonl"),
                                               chat: dir.appendingPathComponent("chat/chat.jsonl"),
                                               decisions: dir.appendingPathComponent("decisions.jsonl"))
        let asks = FloatMobileAsks()
        asks.schedule = { $0() }
        let avatars = FloatAvatarStore(directory: dir.appendingPathComponent("avatars", isDirectory: true), now: { clock.now })
        env.chat = FloatMobileChat(config: chatConfig, now: { clock.now })
        env.asks = asks
        env.avatars = avatars
        let practice = FloatPracticeStore(directory: dir.appendingPathComponent("practice", isDirectory: true), config: FloatPracticeConfig(),
                                          now: { clock.now }, scrub: { registry.scrub($0) })
        env.practice = practice
        let commands = MobileCommands()
        env.sendText = { commands.call("send:\($0):\($1)") }
        env.answerPrompt = { commands.call("answer:\($0):\($1):\($2)") }
        env.resume = { commands.call("resume:\($0)") }
        env.switchAccount = { commands.call("switch:\($0):\($1)") }
        env.isController = { commands.controllerPanes.contains($0) }
        env.prompt = { commands.prompts[$0] }
        env.profiles = { commands.profiles }
        env.makeCode = { code }
        env.whoisNode = { whois.node($0) }
        env.dashboardDirectory = dir.appendingPathComponent("dashboard.d")
        env.listens = false
        env.paneText = { id, _ in screens.text(id) }
        env.scrub = { registry.scrub($0) }
        env.events = { eventLog.read(since: $0, limit: $1) }
        env.eventsEnd = {
            eventLog.flush()
            let attributes = try? FileManager.default.attributesOfItem(atPath: eventLog.file.path)
            return (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        }
        configure(&env)
        return MobileHarness(server: FloatMobileServer(environment: env), clock: clock, events: events, dir: dir,
                             macKey: macKey, whois: whois, screens: screens, registry: registry, eventLog: eventLog,
                             chatConfig: chatConfig, asks: asks, avatars: avatars, practice: practice, commands: commands)
    }

    var devicesFile: URL { dir.appendingPathComponent("mobile-devices.json") }
}

/// A software stand-in for the phone app (the real one keeps sign/bio in the Secure Enclave).
final class FakePhone {
    let sign = P256.Signing.PrivateKey()
    let bio = P256.Signing.PrivateKey()
    let kx = Curve25519.KeyAgreement.PrivateKey()
    let ip: String
    var name = "Phone"
    var session: String?
    var keys: FloatMobileProtocol.SessionKeys?
    var seq: UInt64 = 0
    var pairing: String?
    var sas: String?
    var lastNonce = Data()
    var lastCode = ""
    var lastSessionNonce = ""
    var lastSessionTS = ""

    init(ip: String = "100.64.0.20") { self.ip = ip }

    var device: String { FloatMobileProtocol.deviceID(signKey: sign.publicKey.x963Representation) }

    static func post(_ path: String, _ object: [String: Any]) -> FloatMobileRequest {
        FloatMobileRequest(method: "POST", target: path, headers: [:],
                           body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    func pairStart(code: String) -> FloatMobileRequest {
        let nonce = FloatMobileProtocol.random(16)
        let key = FloatMobileProtocol.pairKey(code: code)
        let signPub = sign.publicKey.x963Representation, bioPub = bio.publicKey.x963Representation
        let mac = FloatMobileProtocol.hmac(FloatMobileProtocol.phoneMACMessage(sign: signPub, bio: bioPub, kx: kx.publicKey.rawRepresentation,
                                                                               nonce: nonce), key: key)
        lastNonce = nonce
        lastCode = code
        return Self.post("/v1/pair/start", ["v": 1, "name": name, "sign": signPub.base64EncodedString(), "bio": bioPub.base64EncodedString(),
                                             "kx": kx.publicKey.rawRepresentation.base64EncodedString(),
                                             "nonce": nonce.base64EncodedString(), "mac": mac.base64EncodedString()])
    }

    /// Checks the Mac's answer like the app must; stores the pairing id and SAS.
    func readPairStart(_ response: FloatMobileResponse, macKx expected: Data) -> Bool {
        guard response.status == 200, let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              let macKx = (object["kx"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let macNonce = (object["nonce"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let mac = (object["mac"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return false }
        let message = FloatMobileProtocol.macMACMessage(macKx: macKx, macNonce: macNonce, sign: sign.publicKey.x963Representation,
                                                        bio: bio.publicKey.x963Representation, kx: kx.publicKey.rawRepresentation,
                                                        phoneNonce: lastNonce)
        guard macKx == expected, FloatMobileProtocol.validHMAC(mac, for: message, key: FloatMobileProtocol.pairKey(code: lastCode)) else { return false }
        pairing = object["pairing"] as? String
        sas = FloatMobileProtocol.sas(macKx: macKx, sign: sign.publicKey.x963Representation, bio: bio.publicKey.x963Representation,
                                      kx: kx.publicKey.rawRepresentation, macNonce: macNonce, phoneNonce: lastNonce)
        return true
    }

    func pairFinish(badBio: Bool = false) -> FloatMobileRequest {
        let message = FloatMobileProtocol.finishBytes(pairing: pairing ?? "", sas: sas ?? "")
        let bioKey = badBio ? P256.Signing.PrivateKey() : bio
        return Self.post("/v1/pair/finish", ["v": 1, "pairing": pairing ?? "",
                                              "sig": (try! sign.signature(for: message)).derRepresentation.base64EncodedString(),
                                              "bioSig": (try! bioKey.signature(for: message)).derRepresentation.base64EncodedString()])
    }

    func sessionRequest(now: Date, eph: Curve25519.KeyAgreement.PrivateKey) -> FloatMobileRequest {
        let nonce = FloatMobileProtocol.hex(FloatMobileProtocol.random(16))
        let ts = String(Int(now.timeIntervalSince1970))
        let ephText = eph.publicKey.rawRepresentation.base64EncodedString()
        let sig = try! sign.signature(for: FloatMobileProtocol.sessionBytes(device: device, eph: ephText, ts: ts, nonce: nonce))
        lastSessionNonce = nonce
        lastSessionTS = ts
        return Self.post("/v1/session", ["v": 1, "device": device, "eph": ephText, "ts": ts, "nonce": nonce,
                                          "sig": sig.derRepresentation.base64EncodedString()])
    }

    func readSession(_ response: FloatMobileResponse, eph: Curve25519.KeyAgreement.PrivateKey, macKx: Curve25519.KeyAgreement.PublicKey) -> Bool {
        guard response.status == 200, let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              let id = object["session"] as? String,
              let macEph = (object["eph"] as? String).flatMap({ Data(base64Encoded: $0) }).flatMap(FloatMobileProtocol.x25519Key),
              let confirm = (object["confirm"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return false }
        let transcript = FloatMobileProtocol.transcript(device: device, session: id, ts: lastSessionTS,
                                                        nonce: FloatMobileProtocol.hexData(lastSessionNonce)!, phoneEph: eph.publicKey.rawRepresentation,
                                                        macEph: macEph.rawRepresentation, phoneKx: kx.publicKey.rawRepresentation,
                                                        macKx: macKx.rawRepresentation)
        guard let keys = try? FloatMobileProtocol.phoneSessionKeys(phoneStatic: kx, phoneEph: eph, macKx: macKx, macEph: macEph,
                                                                   transcript: transcript), keys.confirm == confirm else { return false }
        session = id
        self.keys = keys
        seq = 0
        return true
    }

    /// A signed (and, with a body, sealed) request.
    func request(_ method: String, _ target: String, json: [String: Any]? = nil, key: String = "n", now: Date,
                 tsOffset: TimeInterval = 0, seqOverride: UInt64? = nil,
                 extraHeaders: [String: String] = [:], mutate: ((inout Data) -> Void)? = nil) -> FloatMobileRequest {
        let seqValue: UInt64
        if let seqOverride {
            seqValue = seqOverride
        } else {
            seq += 1
            seqValue = seq
        }
        var body = Data()
        if let json, let keys, let session {
            body = FloatMobileProtocol.seal(try! JSONSerialization.data(withJSONObject: json), key: keys.c2m, direction: .c2m, channel: .http,
                                            session: session, seq: seqValue)!
        }
        let ts = String(Int(now.timeIntervalSince1970 + tsOffset))
        let nonce = FloatMobileProtocol.hex(FloatMobileProtocol.random(16))
        let signing = FloatMobileProtocol.requestSigningBytes(device: device, session: session ?? "", method: method, target: target,
                                                              body: body, ts: ts, nonce: nonce, seq: String(seqValue), key: key)
        let signer = key == "b" ? bio : sign
        mutate?(&body)
        var headers = ["x-ft-device": device, "x-ft-session": session ?? "", "x-ft-ts": ts, "x-ft-nonce": nonce,
                       "x-ft-seq": String(seqValue), "x-ft-key": key,
                       "x-ft-sig": (try! signer.signature(for: signing)).derRepresentation.base64EncodedString()]
        for (name, value) in extraHeaders { headers[name] = value }
        return FloatMobileRequest(method: method, target: target, headers: headers, body: body)
    }

    func open(_ response: FloatMobileResponse, seq: UInt64) -> [String: Any]? {
        guard let keys, let session,
              let plain = FloatMobileProtocol.open(response.body, key: keys.m2c, direction: .m2c, channel: .http, session: session, seq: seq)
        else { return nil }
        return try? JSONSerialization.jsonObject(with: plain) as? [String: Any]
    }
}

extension FloatMobileServer.Outcome {
    var response: FloatMobileResponse {
        switch self {
        case .response(let response): response
        case .upgrade(let response, _): response
        }
    }
}

func mobileErrorCode(_ response: FloatMobileResponse) -> String? {
    ((try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]).flatMap { ($0["error"] as? [String: Any])?["code"] as? String }
}

/// Pairs `phone` fully (invite → start → owner same → finish).
@discardableResult
func mobilePair(_ h: MobileHarness, _ phone: FakePhone) -> Bool {
    guard case .success = h.server.makeInvite() else { return false }
    let start = h.server.handle(phone.pairStart(code: "K7P2QX9M"), remoteIP: phone.ip).response
    guard phone.readPairStart(start, macKx: h.macKey.publicKey.rawRepresentation), let pairing = phone.pairing else { return false }
    h.server.ownerAnswer(pairing: pairing, same: true)
    return h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 200
}

@discardableResult
func mobileOpenSession(_ h: MobileHarness, _ phone: FakePhone) -> Bool {
    let eph = Curve25519.KeyAgreement.PrivateKey()
    let response = h.server.handle(phone.sessionRequest(now: h.clock.now, eph: eph), remoteIP: phone.ip).response
    return phone.readSession(response, eph: eph, macKx: h.macKey.publicKey)
}

// MARK: Vectors (MOBILE-PROTOCOL.md §13)

struct FloatMobileVectorTests {
    static func b(_ text: String) -> Data { Data(base64Encoded: text)! }
    static func x(_ text: String) -> Data { FloatMobileProtocol.hexData(text)! }
    static func raw(_ key: SymmetricKey) -> String { key.withUnsafeBytes { FloatMobileProtocol.hex(Data($0)) } }

    @Test func pairingVectorsMatchTheSpec() throws {
        let sign = Self.b("BDI1LzpbJ91HNnnpCnuA5SlqfmXxcmR3seV2HDykp19Ulp04QgiMqDta0JWfjrIBSXWYanxW0NOcfVCnsxaWG40=")
        let bio = Self.b("BNaDrThfxSJwICArnGn2O4C+E1oA7rMgWg5BCsjligQj/UPzmk8P+9YHnzmY/NbpTKFLs/JZzWC3uKoYx7CN3rI=")
        let phoneKx = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.x("e9e5d06fdf4d85ff981fd3a7d4012abfda9ac8e139a39aff0430b3437d834889"))
        let macKx = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.x("9383e3d35c702672d39a4e01729de705500d189136be28636e05ab18e7025176"))
        let kx = phoneKx.publicKey.rawRepresentation, mkx = macKx.publicKey.rawRepresentation
        #expect(kx.base64EncodedString() == "SeBn01H4A5ctxo6xjP1J7wA96wb5q6G3yr+Cx0drxzA=")
        #expect(mkx.base64EncodedString() == "TSy2qWCF6HRVOSIvAY+pcpNeZxSqR2KEf0y9Omqlmh8=")
        let key = FloatMobileProtocol.pairKey(code: "K7P2-QX9M")
        #expect(Self.raw(key) == "481288ba911b908a519ba4a8182a9302b06f5b7467cf02f8681878d2d764abb0")
        let nP = Data(0..<16), nM = Data(16..<32)
        #expect(FloatMobileProtocol.hmac(FloatMobileProtocol.phoneMACMessage(sign: sign, bio: bio, kx: kx, nonce: nP), key: key).base64EncodedString()
                == "tc2K7aQyxz2IETtT1B1KEYyj6lGq1ENGRQUB4rIA+P4=")
        #expect(FloatMobileProtocol.hmac(FloatMobileProtocol.macMACMessage(macKx: mkx, macNonce: nM, sign: sign, bio: bio, kx: kx, phoneNonce: nP),
                                         key: key).base64EncodedString() == "8X0vh4yKivpsmLtS749VQiJsCf/Wwq7mkkdpwBCdsLs=")
        #expect(FloatMobileProtocol.sas(macKx: mkx, sign: sign, bio: bio, kx: kx, macNonce: nM, phoneNonce: nP) == "724546")
        #expect(FloatMobileProtocol.fingerprint(macKx: mkx) == "a37f3eddbacb38f4")
        #expect(FloatMobileProtocol.deviceID(signKey: sign) == "eafb0d50567f9a04")
        #expect(FloatMobileProtocol.p256Key(sign) != nil && FloatMobileProtocol.p256Key(bio) != nil)
    }

    @Test func sessionVectorsMatchTheSpec() throws {
        let phoneKx = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.x("e9e5d06fdf4d85ff981fd3a7d4012abfda9ac8e139a39aff0430b3437d834889"))
        let macKx = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.x("9383e3d35c702672d39a4e01729de705500d189136be28636e05ab18e7025176"))
        let phoneEph = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.x("31d80fff422ef672a1bdb91634d5b8dfa240ff32b8f4234ae09659582e94ad91"))
        let macEph = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.x("c53cdbc5f542450becc88854fed63ed3efe6163f4a8286ef3f424267f99f3d40"))
        #expect(phoneEph.publicKey.rawRepresentation.base64EncodedString() == "gekboFGr6b8kOouQypLAjGe2rpofw+lYlpxhv4/nGRc=")
        #expect(macEph.publicKey.rawRepresentation.base64EncodedString() == "9FOIUsFOjxg3CUza/cC91sUsprJyPzEVIAry/1UOeCk=")
        let session = "00112233445566778899aabbccddeeff"
        let transcript = FloatMobileProtocol.transcript(device: "eafb0d50567f9a04", session: session, ts: "1800000000",
                                                        nonce: Self.x("0f0e0d0c0b0a09080706050403020100"),
                                                        phoneEph: phoneEph.publicKey.rawRepresentation, macEph: macEph.publicKey.rawRepresentation,
                                                        phoneKx: phoneKx.publicKey.rawRepresentation, macKx: macKx.publicKey.rawRepresentation)
        #expect(FloatMobileProtocol.hex(transcript) == "6a802fa1949d19ba15de3c14c88e47ccc37ae98b08599414b65f5b0473abe9a3")
        let mac = try FloatMobileProtocol.macSessionKeys(macStatic: macKx, macEph: macEph, phoneKx: phoneKx.publicKey,
                                                         phoneEph: phoneEph.publicKey, transcript: transcript)
        let phone = try FloatMobileProtocol.phoneSessionKeys(phoneStatic: phoneKx, phoneEph: phoneEph, macKx: macKx.publicKey,
                                                             macEph: macEph.publicKey, transcript: transcript)
        #expect(Self.raw(mac.c2m) == "3d39e3c2ad7714da0834c488856164a1187c842f1fffc46bc1d59601be896382")
        #expect(Self.raw(mac.m2c) == "741d0c65ed08cb66fa82dbd8d4fbc821981d472d8c91d981f107706e091672ce")
        #expect(Self.raw(phone.c2m) == Self.raw(mac.c2m) && Self.raw(phone.m2c) == Self.raw(mac.m2c))
        #expect(mac.confirm.base64EncodedString() == "eWB764N61jTsx26P4rbqyAinecskxU9uYDgaKrdxFWg=")
        let body = try #require(FloatMobileProtocol.seal(Data(#"{"text":"hi"}"#.utf8), key: mac.c2m, direction: .c2m, channel: .http,
                                                         session: session, seq: 7))
        #expect(body.base64EncodedString() == "mV8D+vfGhuoc4D36RfYk5Qf/L71U8jQtq6gCz34=")
        #expect(FloatMobileProtocol.seal(Data(#"{"ok":true}"#.utf8), key: mac.m2c, direction: .m2c, channel: .http, session: session, seq: 7)?
            .base64EncodedString() == "jGyru5eLIdLvL2bqb8aTRFEo6JeShtnkTu4U")
        #expect(FloatMobileProtocol.seal(Data(#"{"t":"hello"}"#.utf8), key: mac.m2c, direction: .m2c, channel: .ws, session: session, seq: 1)?
            .base64EncodedString() == "RKUf8fvRTslZSF37ccbtlnIiSqbURrk5kFEWXw0=")
        let signing = FloatMobileProtocol.requestSigningBytes(device: "eafb0d50567f9a04", session: session, method: "POST",
                                                              target: "/v1/panes/X/send", body: body, ts: "1800000000",
                                                              nonce: "0f0e0d0c0b0a09080706050403020100", seq: "7", key: "b")
        #expect(String(decoding: signing, as: UTF8.self) == "floaterm-mobile-req|v1\neafb0d50567f9a04\n00112233445566778899aabbccddeeff\nPOST\n"
                + "/v1/panes/X/send\n8a1fbe93f3e37b7562b33ce02bc58ca3c76edf6e7b77c9e86a6eb9acafd4ad9f\n1800000000\n"
                + "0f0e0d0c0b0a09080706050403020100\n7\nb\n")
    }

    @Test func sealRoundTripsAndRefusesTampering() throws {
        let key = SymmetricKey(size: .bits256)
        let sealed = try #require(FloatMobileProtocol.seal(Data("secret".utf8), key: key, direction: .c2m, channel: .http, session: "s", seq: 3))
        #expect(FloatMobileProtocol.open(sealed, key: key, direction: .c2m, channel: .http, session: "s", seq: 3) == Data("secret".utf8))
        var flipped = sealed
        flipped[flipped.startIndex] ^= 1
        #expect(FloatMobileProtocol.open(flipped, key: key, direction: .c2m, channel: .http, session: "s", seq: 3) == nil)
        var tag = sealed
        tag[tag.endIndex - 1] ^= 1
        #expect(FloatMobileProtocol.open(tag, key: key, direction: .c2m, channel: .http, session: "s", seq: 3) == nil)
        #expect(FloatMobileProtocol.open(sealed, key: key, direction: .c2m, channel: .http, session: "s", seq: 4) == nil)
        #expect(FloatMobileProtocol.open(sealed, key: key, direction: .m2c, channel: .http, session: "s", seq: 3) == nil)
        #expect(FloatMobileProtocol.open(sealed, key: key, direction: .c2m, channel: .ws, session: "s", seq: 3) == nil)
        #expect(FloatMobileProtocol.open(sealed, key: key, direction: .c2m, channel: .http, session: "t", seq: 3) == nil)
        #expect(FloatMobileProtocol.open(sealed, key: SymmetricKey(size: .bits256), direction: .c2m, channel: .http, session: "s", seq: 3) == nil)
        #expect(FloatMobileProtocol.open(Data(count: 5), key: key, direction: .c2m, channel: .http, session: "s", seq: 3) == nil)
    }

    @Test func qrURLCarriesTheFieldsAndNoPadding() throws {
        let url = FloatMobileProtocol.qrURL(host: "mac.example-tailnet.ts.net", port: 47822, code: "K7P2QX9M", fingerprint: "a37f3eddbacb38f4",
                                            name: "Test Mac")
        #expect(url.hasPrefix("floaterm://pair?p="))
        var payload = String(url.dropFirst("floaterm://pair?p=".count))
        #expect(!payload.contains("=") && !payload.contains("+") && !payload.contains("/"))
        payload = payload.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        let data = try #require(Data(base64Encoded: payload))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["v"] as? Int == 1 && object["port"] as? Int == 47822 && object["code"] as? String == "K7P2QX9M")
        #expect(object["fp"] as? String == "a37f3eddbacb38f4" && object["host"] as? String == "mac.example-tailnet.ts.net")
    }
}

// MARK: Pairing

struct FloatMobilePairingTests {
    @Test func phonePairsAfterTheOwnerSaysSameAndTheFileIsPrivate() throws {
        let h = MobileHarness.make()
        let phone = FakePhone()
        guard case .success(let invite) = h.server.makeInvite() else { Issue.record("no invite"); return }
        #expect(invite.code == "K7P2QX9M" && invite.port == FloatMobileProtocol.defaultPort)
        let start = h.server.handle(phone.pairStart(code: "k7p2-qx9m"), remoteIP: phone.ip).response
        #expect(phone.readPairStart(start, macKx: h.macKey.publicKey.rawRepresentation))
        let pending = try #require(h.server.snapshot()["pending"] as? [String: Any])
        #expect(pending["sas"] as? String == phone.sas)
        // Before the owner answers, finish waits.
        #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 202)
        h.server.ownerAnswer(pairing: try #require(phone.pairing), same: true)
        #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 200)
        let file = FloatMobileDeviceFile.load(h.devicesFile)
        #expect(file.devices.map(\.id) == [phone.device])
        #expect(file.devices.first?.nodeKey == "nodekey:phone")
        let mode = try FileManager.default.attributesOfItem(atPath: h.devicesFile.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        // The code was single-use.
        let other = FakePhone(ip: "100.64.0.21")
        #expect(mobileErrorCode(h.server.handle(other.pairStart(code: "K7P2QX9M"), remoteIP: other.ip).response) == "no_invite")
        // Events carry no SAS or code.
        let text = String(describing: h.events.all())
        #expect(!text.contains(phone.sas ?? "-") && !text.contains("K7P2QX9M"))
        #expect(h.events.types().contains("mobile_paired"))
    }

    @Test func ownerSayingDifferentRejectsThePairing() throws {
        let h = MobileHarness.make()
        let phone = FakePhone()
        _ = h.server.makeInvite()
        #expect(phone.readPairStart(h.server.handle(phone.pairStart(code: "K7P2QX9M"), remoteIP: phone.ip).response,
                                    macKx: h.macKey.publicKey.rawRepresentation))
        h.server.ownerAnswer(pairing: try #require(phone.pairing), same: false)
        #expect(mobileErrorCode(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response) == "pair_rejected")
        #expect(FloatMobileDeviceFile.load(h.devicesFile).devices.isEmpty)
    }

    @Test func finishNeedsBothKeysAndTheSameNode() throws {
        let h = MobileHarness.make()
        let phone = FakePhone()
        _ = h.server.makeInvite()
        #expect(phone.readPairStart(h.server.handle(phone.pairStart(code: "K7P2QX9M"), remoteIP: phone.ip).response,
                                    macKx: h.macKey.publicKey.rawRepresentation))
        h.server.ownerAnswer(pairing: try #require(phone.pairing), same: true)
        #expect(mobileErrorCode(h.server.handle(phone.pairFinish(), remoteIP: "100.64.0.21").response) == "node_mismatch")
        #expect(mobileErrorCode(h.server.handle(phone.pairFinish(badBio: true), remoteIP: phone.ip).response) == "bad_signature")
        #expect(mobileErrorCode(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response) == "pair_expired")
    }

    @Test func phoneRefusesAnAnswerFromTheWrongMac() {
        let h = MobileHarness.make()
        let phone = FakePhone()
        _ = h.server.makeInvite()
        let start = h.server.handle(phone.pairStart(code: "K7P2QX9M"), remoteIP: phone.ip).response
        #expect(!phone.readPairStart(start, macKx: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation))
    }

    @Test func inviteExpiresAfterTenMinutes() {
        let h = MobileHarness.make()
        let phone = FakePhone()
        _ = h.server.makeInvite()
        h.clock.advance(601)
        #expect(mobileErrorCode(h.server.handle(phone.pairStart(code: "K7P2QX9M"), remoteIP: phone.ip).response) == "no_invite")
    }

    @Test func fiveWrongCodesLockOneAddress() {
        let h = MobileHarness.make()
        _ = h.server.makeInvite()
        let bad = FakePhone(ip: "100.64.0.21")
        for _ in 0..<5 {
            #expect(mobileErrorCode(h.server.handle(bad.pairStart(code: "AAAAAAAA"), remoteIP: bad.ip).response) == "bad_code")
        }
        #expect(mobileErrorCode(h.server.handle(bad.pairStart(code: "K7P2QX9M"), remoteIP: bad.ip).response) == "locked")
        #expect(h.events.types().contains("mobile_pair_locked"))
        #expect(h.server.snapshot()["inviteOpen"] as? Bool == true)
        // Another address still pairs.
        let good = FakePhone()
        #expect(good.readPairStart(h.server.handle(good.pairStart(code: "K7P2QX9M"), remoteIP: good.ip).response,
                                   macKx: h.macKey.publicKey.rawRepresentation))
    }

    @Test func twentyWrongCodesInAllDiscardTheInvite() {
        let h = MobileHarness.make()
        _ = h.server.makeInvite()
        for index in 0..<20 {
            let ip = "100.64.1.\(index / 4)"
            _ = h.server.handle(FakePhone(ip: ip).pairStart(code: "AAAAAAAA"), remoteIP: ip)
        }
        #expect(h.events.types().contains("mobile_invite_discarded"))
        let good = FakePhone()
        #expect(mobileErrorCode(h.server.handle(good.pairStart(code: "K7P2QX9M"), remoteIP: good.ip).response) == "no_invite")
    }

    @Test func malformedPairBodiesCountAsWrongCodes() {
        let h = MobileHarness.make()
        _ = h.server.makeInvite()
        let ip = "100.64.0.21"
        let bodies: [Data] = [Data(), Data("not json".utf8), Data("[]".utf8), Data(#"{"v":1,"name":"","sign":"x"}"#.utf8),
                              Data(#"{"v":1,"name":"P","sign":"AA==","bio":"AA==","kx":"AA==","nonce":"AA==","mac":"AA=="}"#.utf8)]
        for body in bodies {
            let response = h.server.handle(FloatMobileRequest(method: "POST", target: "/v1/pair/start", headers: [:], body: body), remoteIP: ip).response
            #expect(mobileErrorCode(response) == "bad_code")
        }
        #expect(mobileErrorCode(h.server.handle(FakePhone(ip: ip).pairStart(code: "K7P2QX9M"), remoteIP: ip).response) == "locked")
        #expect(mobileErrorCode(h.server.handle(FakePhone.post("/v1/pair/start", ["v": 2]), remoteIP: "100.64.0.22").response) == "version")
    }

    @Test func atMostTwoDevices() {
        let h = MobileHarness.make()
        #expect(mobilePair(h, FakePhone(ip: "100.64.0.20")))
        #expect(mobilePair(h, FakePhone(ip: "100.64.0.21")))
        guard case .failure = h.server.makeInvite() else { Issue.record("third invite should be refused"); return }
        #expect((h.server.snapshot()["devices"] as? [[String: Any]])?.count == 2)
    }

    @Test func nonTailnetSourcesAreRefused() {
        let h = MobileHarness.make()
        _ = h.server.makeInvite()
        for ip in ["127.0.0.1", "192.168.1.5", "10.0.0.2", "100.128.0.1", "0.0.0.0"] {
            #expect(mobileErrorCode(h.server.handle(FakePhone(ip: ip).pairStart(code: "K7P2QX9M"), remoteIP: ip).response) == "not_tailnet")
        }
    }

    @Test func sameMachineComparisonIsPure() {
        let mine = ["127.0.0.1", "::1", "192.168.1.5", "fe80::1%en0", "100.64.0.10", "fd7a:115c:a1e0::10"]
        func same(_ ip: String, node: String? = nil, selfNode: String? = "nodekey:mac") -> Bool {
            FloatPeerTailnet.isSameMachine(remoteIP: ip, remoteNode: node, selfAddresses: mine, selfNode: selfNode)
        }
        #expect(same("100.64.0.10"))
        #expect(same(" 100.64.0.10 "))
        #expect(same("::ffff:100.64.0.10"))
        #expect(same("[::1]"))
        #expect(same("FE80::1"))
        #expect(same("fd7a:115c:a1e0::10"))
        #expect(same("127.0.0.2"))  // loopback even when not listed
        #expect(same("100.64.0.20", node: "nodekey:mac"))
        #expect(!same("100.64.0.20", node: "nodekey:phone"))
        #expect(!same("100.64.0.20"))
        #expect(!same("100.64.0.20", node: "nodekey:mac", selfNode: nil))
        #expect(!same("100.64.0.20", node: "", selfNode: ""))
        #expect(!same("100.64.0.100"))
        #expect(!FloatPeerTailnet.isSameMachine(remoteIP: "100.64.0.10", remoteNode: nil, selfAddresses: [], selfNode: nil))
        #expect(FloatPeerTailnet.normalizedAddress("::FFFF:100.64.0.1") == "100.64.0.1")
        #expect(FloatPeerTailnet.normalizedAddress("fe80::1%utun3") == "fe80::1")
        let status = Data(#"{"Self":{"PublicKey":"nodekey:abc","TailscaleIPs":["100.64.0.10","fd7a::1"]}}"#.utf8)
        #expect(FloatPeerTailnet.selfNodeKey(fromStatus: status) == "nodekey:abc")
        #expect(FloatPeerTailnet.selfTailnetAddresses(fromStatus: status) == ["100.64.0.10", "fd7a::1"])
        #expect(FloatPeerTailnet.selfNodeKey(fromStatus: Data(#"{"Self":{"PublicKey":"mkey:x"}}"#.utf8)) == nil)
    }

    @Test func pairStartFromTheMacsOwnAddressIsRefused() {
        let h = MobileHarness.make { $0.selfAddresses = { ["127.0.0.1", "100.64.0.10", "192.168.1.5"] } }
        h.whois.table["100.64.0.10"] = "nodekey:mac"
        _ = h.server.makeInvite()
        let me = FakePhone(ip: "100.64.0.10")
        #expect(mobileErrorCode(h.server.handle(me.pairStart(code: "K7P2QX9M"), remoteIP: me.ip).response) == "self_pairing")
        #expect(h.server.handle(me.pairStart(code: "K7P2QX9M"), remoteIP: me.ip).response.status == 403)
        #expect(h.server.pendingPairings().isEmpty)
        let failures = h.events.all().filter { $0.0 == "mobile_pair_failed" }
        #expect(failures.count == 2 && failures.allSatisfy { $0.1["reason"] as? String == "self" })
        // The invite is untouched: the real phone still pairs with the same code.
        #expect(h.server.snapshot()["inviteOpen"] as? Bool == true)
        let phone = FakePhone(ip: "100.64.0.20")
        #expect(phone.readPairStart(h.server.handle(phone.pairStart(code: "K7P2QX9M"), remoteIP: phone.ip).response,
                                    macKx: h.macKey.publicKey.rawRepresentation))
    }

    @Test func pairStartFromTheMacsOwnTailscaleNodeIsRefused() {
        // Another address, but whois says it is this Mac's own node.
        let h = MobileHarness.make { $0.selfNodeKey = { "nodekey:mac" } }
        h.whois.table["100.64.0.30"] = "nodekey:mac"
        _ = h.server.makeInvite()
        let me = FakePhone(ip: "100.64.0.30")
        #expect(mobileErrorCode(h.server.handle(me.pairStart(code: "K7P2QX9M"), remoteIP: me.ip).response) == "self_pairing")
        #expect(h.server.pendingPairings().isEmpty)
        #expect(h.events.all().contains { $0.0 == "mobile_pair_failed" && $0.1["reason"] as? String == "self" })
        #expect(h.server.snapshot()["inviteOpen"] as? Bool == true)
        // A different node still pairs.
        #expect(mobilePair(h, FakePhone(ip: "100.64.0.20")))
    }

    // MARK: HIGH-1: only iOS nodes may pair, and the owner sees where the request came from

    @Test func pairStartFromANonIOSNodeIsRefusedAndTheInviteStays() {
        let h = MobileHarness.make()
        h.whois.os["100.64.0.21"] = "macOS"
        h.whois.os["100.64.0.22"] = ""
        _ = h.server.makeInvite()
        let mac = FakePhone(ip: "100.64.0.21")
        let response = h.server.handle(mac.pairStart(code: "K7P2QX9M"), remoteIP: mac.ip).response
        #expect(mobileErrorCode(response) == "not_phone")
        #expect(response.status == 403)
        // No OS reported at all: refused too (fail closed).
        let unknown = FakePhone(ip: "100.64.0.22")
        #expect(mobileErrorCode(h.server.handle(unknown.pairStart(code: "K7P2QX9M"), remoteIP: unknown.ip).response) == "not_phone")
        #expect(h.server.pendingPairings().isEmpty)
        #expect(h.events.all().filter { $0.0 == "mobile_pair_failed" && $0.1["reason"] as? String == "not_ios" }.count == 2)
        // The invite is untouched: the real phone still pairs with the same code.
        #expect(h.server.snapshot()["inviteOpen"] as? Bool == true)
        #expect(mobilePair(h, FakePhone(ip: "100.64.0.20")))
    }

    @Test func pairStartWithoutAWhoisAnswerIsRefused() {
        let h = MobileHarness.make()
        _ = h.server.makeInvite()
        let phone = FakePhone(ip: "100.64.0.20")
        h.whois.table[phone.ip] = nil
        #expect(mobileErrorCode(h.server.handle(phone.pairStart(code: "K7P2QX9M"), remoteIP: phone.ip).response) == "node_mismatch")
        #expect(h.server.pendingPairings().isEmpty)
    }

    @Test func theOSCheckIgnoresCaseAndTakesIPadOSAsIOS() {
        func node(_ os: String) -> FloatTailnetNode { FloatTailnetNode(key: "nodekey:x", name: "n", os: os, ip: "100.64.0.20") }
        #expect(node("iOS").isIOS && node("ios").isIOS && node("IOS").isIOS && node(" iOS ").isIOS)
        for other in ["macOS", "", "iPadOS", "tvOS", "linux", "windows", "iOS-ish", "android"] {
            #expect(!node(other).isIOS, "\(other)")
        }
        let h = MobileHarness.make()
        h.whois.os["100.64.0.20"] = "ios"
        #expect(mobilePair(h, FakePhone(ip: "100.64.0.20")))
    }

    @Test func whoisNodeParsingReadsKeyNameAndOS() throws {
        let full = Data(#"{"Node":{"Key":"nodekey:abc","Name":"my-iphone.example-tailnet.ts.net.","ComputedName":"my-iphone","Hostinfo":{"OS":"iOS","Hostname":"iPhone"}},"UserProfile":{"LoginName":"x@example.com"}}"#.utf8)
        #expect(FloatPeerTailnet.node(fromWhois: full, ip: "100.64.0.20")
                == FloatTailnetNode(key: "nodekey:abc", name: "my-iphone", os: "iOS", ip: "100.64.0.20"))
        // No ComputedName: the first label of Name.
        let named = Data(#"{"Node":{"Key":"nodekey:abc","Name":"build-mac.example-tailnet.ts.net.","Hostinfo":{"OS":"macOS"}}}"#.utf8)
        let mac = try #require(FloatPeerTailnet.node(fromWhois: named, ip: "100.64.0.21"))
        #expect(mac.name == "build-mac" && mac.os == "macOS" && !mac.isIOS)
        // No Hostinfo: empty OS, which is not iOS.
        let bare = Data(#"{"Node":{"Key":"nodekey:abc"}}"#.utf8)
        let unknown = try #require(FloatPeerTailnet.node(fromWhois: bare, ip: "100.64.0.22"))
        #expect(unknown.os.isEmpty && unknown.name.isEmpty && !unknown.isIOS)
        // No valid node key: no node, as before.
        #expect(FloatPeerTailnet.node(fromWhois: Data(#"{"Node":{"Key":"mkey:x","Hostinfo":{"OS":"iOS"}}}"#.utf8), ip: "100.64.0.20") == nil)
        #expect(FloatPeerTailnet.node(fromWhois: Data("nope".utf8), ip: "100.64.0.20") == nil)
    }

    @Test func thePendingPairingCarriesItsSource() throws {
        let h = MobileHarness.make()
        _ = h.server.makeInvite()
        let phone = FakePhone(ip: "100.64.0.20")
        #expect(phone.readPairStart(h.server.handle(phone.pairStart(code: "K7P2QX9M"), remoteIP: phone.ip).response,
                                    macKx: h.macKey.publicKey.rawRepresentation))
        let pending = try #require(h.server.snapshot()["pending"] as? [String: Any])
        #expect(pending["source"] as? String == "node-20 · iOS · 100.64.0.20")
        let info = try #require(h.server.pendingPairings().first)
        #expect(info.source == "node-20 · iOS · 100.64.0.20")
        // Unknown parts show as "?"; invisible characters in a node name become a visible marker.
        #expect(FloatMobileServer.sourceLine(name: "", os: "", address: "100.64.0.9") == "? · ? · 100.64.0.9")
        #expect(FloatMobileServer.sourceLine(name: "a\u{202E}b", os: "iOS", address: "100.64.0.9") == "a\u{FFFD}b · iOS · 100.64.0.9")
        // The controller's tool still shows no node facts and no digits.
        let tool = try #require(try? FloatMobileTools.result(tool: "mobile_pair_pending", args: [:], server: h.server).get())
        #expect(!tool.text.contains(phone.sas ?? "-"))
    }
}

// MARK: HIGH-1: the Mac's 「같아」 needs owner presence

/// A fake owner-presence check: answers with `result` and counts the calls.
final class FakeOwnerPresence: FloatOwnerPresence {
    let result: FloatOwnerPresenceResult
    private(set) var calls = 0
    private(set) var reasons: [String] = []
    init(_ result: FloatOwnerPresenceResult) { self.result = result }
    func verify(reason: String, completion: @escaping (FloatOwnerPresenceResult) -> Void) {
        calls += 1
        reasons.append(reason)
        completion(result)
    }
}

struct FloatOwnerPresenceTests {
    private func waiting() throws -> (MobileHarness, FakePhone, String) {
        let h = MobileHarness.make()
        _ = h.server.makeInvite()
        let phone = FakePhone()
        #expect(phone.readPairStart(h.server.handle(phone.pairStart(code: "K7P2QX9M"), remoteIP: phone.ip).response,
                                    macKx: h.macKey.publicKey.rawRepresentation))
        return (h, phone, try #require(phone.pairing))
    }

    @Test func sameApprovesOnlyAfterPresenceApproves() throws {
        let (h, phone, pairing) = try waiting()
        let presence = FakeOwnerPresence(.approved)
        var applied: Bool?
        FloatMobileSettingsView.ownerAnswer(server: h.server, pairing: pairing, same: true, presence: presence) { applied = $0 }
        #expect(applied == true)
        #expect(presence.calls == 1)
        #expect(presence.reasons == [FloatMobileSettingsView.presenceReason])
        #expect(h.server.pendingPairings().first?.ownerSaysSame == true)
        #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 200)
    }

    @Test func aFailedOrCancelledPresenceApprovesNothing() throws {
        for result in [FloatOwnerPresenceResult.failed, .cancelled] {
            let (h, phone, pairing) = try waiting()
            let presence = FakeOwnerPresence(result)
            var applied: Bool?
            FloatMobileSettingsView.ownerAnswer(server: h.server, pairing: pairing, same: true, presence: presence) { applied = $0 }
            #expect(applied == false)
            #expect(presence.calls == 1)
            // Still waiting, not approved and not thrown away: the owner can try again or say no.
            #expect(h.server.pendingPairings().first?.ownerSaysSame == nil)
            #expect(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response.status == 202)
        }
    }

    @Test func differentRejectsWithoutAskingForPresence() throws {
        let (h, phone, pairing) = try waiting()
        let presence = FakeOwnerPresence(.approved)
        var applied: Bool?
        FloatMobileSettingsView.ownerAnswer(server: h.server, pairing: pairing, same: false, presence: presence) { applied = $0 }
        #expect(applied == true)
        #expect(presence.calls == 0)
        #expect(mobileErrorCode(h.server.handle(phone.pairFinish(), remoteIP: phone.ip).response) == "pair_rejected")
    }

    @Test func theGateTurnsOnlyAnApprovedYesIntoYes() {
        for (result, expected) in [(FloatOwnerPresenceResult.approved, true), (.failed, false), (.cancelled, false)] {
            let presence = FakeOwnerPresence(result)
            var yes: Bool?
            FloatOwnerPresenceGate.confirm(true, reason: "r", presence: presence) { yes = $0 }
            #expect(yes == expected)
            var no: Bool?
            FloatOwnerPresenceGate.confirm(false, reason: "r", presence: presence) { no = $0 }
            #expect(no == false)
            #expect(presence.calls == 1)
        }
    }

    @Test func localAuthenticationAnswersMapToResults() {
        #expect(FloatLocalOwnerPresence.result(ok: true, error: nil) == .approved)
        #expect(FloatLocalOwnerPresence.result(ok: false, error: LAError(.userCancel)) == .cancelled)
        #expect(FloatLocalOwnerPresence.result(ok: false, error: LAError(.systemCancel)) == .cancelled)
        #expect(FloatLocalOwnerPresence.result(ok: false, error: LAError(.appCancel)) == .cancelled)
        #expect(FloatLocalOwnerPresence.result(ok: false, error: LAError(.authenticationFailed)) == .failed)
        #expect(FloatLocalOwnerPresence.result(ok: false, error: LAError(.passcodeNotSet)) == .failed)
        #expect(FloatLocalOwnerPresence.result(ok: false, error: nil) == .failed)
    }

    @Test func theUnitTestHostNeverApproves() async {
        let yes = await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                FloatOwnerPresenceGate.confirm(true, reason: "r") { continuation.resume(returning: $0) }
            }
        }
        #expect(!yes)
    }

    /// Every owner-only Mac confirm a synthetic click could press goes through the presence gate,
    /// and 「같아」 has no Return shortcut.
    @Test func ownerOnlyConfirmsAreGated() throws {
        func source(_ path: String) throws -> String {
            try String(contentsOf: try FloatTestSource.url(path), encoding: .utf8)
        }
        let settings = try source("macos/Sources/Features/Float/FloatMobileSettingsView.swift")
        #expect(!settings.contains(".keyboardShortcut(.defaultAction)"))
        #expect(settings.contains("FloatOwnerPresenceGate.confirm(true"))
        for path in ["macos/Sources/Features/Float/FloatPromptAnswer.swift",
                     "macos/Sources/Features/Float/Browser/FloatAssistantTools.swift",
                     "macos/Sources/Features/Float/Browser/FloatOwnerBot.swift"] {
            #expect(try source(path).contains("FloatOwnerPresenceGate.confirm("), "\(path)")
        }
    }
}

// MARK: Sessions and signed requests

struct FloatMobileRequestTests {
    static func ready() -> (MobileHarness, FakePhone) {
        let h = MobileHarness.make()
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        return (h, phone)
    }

    @Test func panesComeBackSealedWithoutPrivateFields() throws {
        let (h, phone) = Self.ready()
        let response = h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now), remoteIP: phone.ip).response
        #expect(response.status == 200)
        #expect(response.headers.contains { $0.0 == "Content-Type" && $0.1 == "application/octet-stream" })
        #expect((try? JSONSerialization.jsonObject(with: response.body)) == nil)
        let object = try #require(phone.open(response, seq: phone.seq))
        let panes = try #require(object["panes"] as? [[String: Any]])
        #expect(panes.first?["paneID"] as? String == "P1")
        #expect(panes.first?["claudeRunning"] as? Bool == true)
        for key in ["email", "cwd", "sessionID", "session_id"] { #expect(panes.first?[key] == nil) }
        #expect(!String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self).contains("private-mail-marker"))
    }

    @Test func sessionsAndSignedRequestsFromTheMacItselfAreRefused() {
        // A device whose pinned node is this Mac's own (as a line planted in mobile-devices.json would be)
        // gets no session from this Mac's address or node (audit 12/11).
        final class Box { var node: String?; var addresses: [String] = [] }
        let me = Box()
        let h = MobileHarness.make { env in
            env.selfNodeKey = { me.node }
            env.selfAddresses = { me.addresses }
        }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        me.node = "nodekey:phone"
        let eph = Curve25519.KeyAgreement.PrivateKey()
        #expect(mobileErrorCode(h.server.handle(phone.sessionRequest(now: h.clock.now, eph: eph), remoteIP: phone.ip).response) == "node_mismatch")
        me.node = nil
        me.addresses = [phone.ip]
        let eph2 = Curve25519.KeyAgreement.PrivateKey()
        #expect(mobileErrorCode(h.server.handle(phone.sessionRequest(now: h.clock.now, eph: eph2), remoteIP: phone.ip).response) == "node_mismatch")
        #expect(h.events.all().contains { $0.0 == "mobile_denied" && $0.1["route"] as? String == "self" })
        me.addresses = []
        #expect(mobileOpenSession(h, phone))
    }

    @Test func sessionNeedsAFreshSignedRequestFromThePinnedNode() {
        let h = MobileHarness.make()
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        let eph = Curve25519.KeyAgreement.PrivateKey()
        #expect(mobileErrorCode(h.server.handle(phone.sessionRequest(now: h.clock.now, eph: eph), remoteIP: "100.64.0.21").response) == "node_mismatch")
        #expect(mobileErrorCode(h.server.handle(phone.sessionRequest(now: h.clock.now.addingTimeInterval(-61), eph: eph), remoteIP: phone.ip).response)
                == "stale_ts")
        let request = phone.sessionRequest(now: h.clock.now, eph: eph)
        #expect(h.server.handle(request, remoteIP: phone.ip).response.status == 200)
        #expect(mobileErrorCode(h.server.handle(request, remoteIP: phone.ip).response) == "replay")
        #expect(mobileErrorCode(h.server.handle(FakePhone().sessionRequest(now: h.clock.now, eph: eph), remoteIP: phone.ip).response) == "unknown_device")
        // A session answer checked against another Mac key fails the confirm check.
        let eph2 = Curve25519.KeyAgreement.PrivateKey()
        let answer = h.server.handle(phone.sessionRequest(now: h.clock.now, eph: eph2), remoteIP: phone.ip).response
        #expect(!phone.readSession(answer, eph: eph2, macKx: Curve25519.KeyAgreement.PrivateKey().publicKey))
    }

    @Test func timestampWindowIsSixtySeconds() {
        let (h, phone) = Self.ready()
        #expect(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now, tsOffset: 59), remoteIP: phone.ip).response.status == 200)
        #expect(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now, tsOffset: -59), remoteIP: phone.ip).response.status == 200)
        #expect(mobileErrorCode(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now, tsOffset: 61), remoteIP: phone.ip).response)
                == "stale_ts")
        #expect(mobileErrorCode(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now, tsOffset: -61), remoteIP: phone.ip).response)
                == "stale_ts")
    }

    @Test func nonceIsOneTimeAndSeqSlidesForward() {
        let (h, phone) = Self.ready()
        let request = phone.request("GET", "/v1/panes", now: h.clock.now)
        #expect(h.server.handle(request, remoteIP: phone.ip).response.status == 200)
        #expect(mobileErrorCode(h.server.handle(request, remoteIP: phone.ip).response) == "replay")
        func status(_ seq: UInt64) -> FloatMobileResponse {
            h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now, seqOverride: seq), remoteIP: phone.ip).response
        }
        #expect(mobileErrorCode(status(phone.seq)) == "bad_seq")
        #expect(status(100).status == 200)
        #expect(status(50).status == 200)
        #expect(mobileErrorCode(status(50)) == "bad_seq")
        #expect(mobileErrorCode(status(36)) == "bad_seq")
        #expect(mobileErrorCode(status(0)) == "unknown_device")
    }

    @Test func signatureCoversEveryPart() {
        let (h, phone) = Self.ready()
        let tampered = phone.request("POST", "/v1/chat/messages", json: ["text": "hi"], now: h.clock.now) { $0[$0.startIndex] ^= 1 }
        #expect(mobileErrorCode(h.server.handle(tampered, remoteIP: phone.ip).response) == "bad_signature")
        var moved = phone.request("GET", "/v1/panes", now: h.clock.now)
        moved.target = "/v1/panes?x=1"
        #expect(mobileErrorCode(h.server.handle(moved, remoteIP: phone.ip).response) == "bad_signature")
        var swapped = phone.request("GET", "/v1/panes", now: h.clock.now)
        swapped.headers["x-ft-key"] = "b"
        #expect(mobileErrorCode(h.server.handle(swapped, remoteIP: phone.ip).response) == "bad_signature")
        let stranger = FakePhone()
        stranger.session = phone.session
        var foreign = stranger.request("GET", "/v1/panes", now: h.clock.now)
        foreign.headers["x-ft-device"] = phone.device
        #expect(mobileErrorCode(h.server.handle(foreign, remoteIP: phone.ip).response) == "bad_signature")
        #expect(mobileErrorCode(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now, extraHeaders: ["x-ft-sig": "AAAA"]),
                                                remoteIP: phone.ip).response) == "bad_signature")
    }

    @Test func sealedBodyMustOpenAndWritesNeedTheBioKey() throws {
        let (h, phone) = Self.ready()
        let realKeys = try #require(phone.keys)
        phone.keys = FloatMobileProtocol.SessionKeys(c2m: SymmetricKey(size: .bits256), m2c: realKeys.m2c, confirm: Data())
        let response = h.server.handle(phone.request("POST", "/v1/chat/messages", json: ["text": "hi"], key: "b", now: h.clock.now),
                                       remoteIP: phone.ip).response
        phone.keys = realKeys
        #expect(response.status == 400)
        let opened = try #require(phone.open(response, seq: phone.seq))
        #expect((opened["error"] as? [String: Any])?["code"] as? String == "bad_seal")
        let write = h.server.handle(phone.request("POST", "/v1/panes/P1/send", json: ["text": "ls"], now: h.clock.now), remoteIP: phone.ip).response
        #expect(write.status == 403)
        #expect((phone.open(write, seq: phone.seq)?["error"] as? [String: Any])?["code"] as? String == "biometric_required")
        #expect(h.events.types().contains("mobile_denied"))
        let later = h.server.handle(phone.request("POST", "/v1/panes/P1/send", json: ["text": "ls"], key: "b", now: h.clock.now),
                                    remoteIP: phone.ip).response
        #expect(later.status == 200)
        #expect(h.server.handle(phone.request("GET", "/v1/nope", now: h.clock.now), remoteIP: phone.ip).response.status == 404)
    }

    @Test func requestsWithoutAuthLearnNothing() {
        let (h, phone) = Self.ready()
        let bare = FloatMobileRequest(method: "GET", target: "/v1/panes", headers: [:], body: Data())
        #expect(mobileErrorCode(h.server.handle(bare, remoteIP: phone.ip).response) == "unknown_device")
        let unknownPath = FloatMobileRequest(method: "GET", target: "/v1/zzz", headers: [:], body: Data())
        #expect(mobileErrorCode(h.server.handle(unknownPath, remoteIP: phone.ip).response) == "unknown_device")
        #expect(mobileErrorCode(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now), remoteIP: "100.64.0.21").response)
                == "node_mismatch")
        // A whois failure (Tailscale down) is a mismatch too.
        h.whois.table[phone.ip] = nil
        #expect(mobileErrorCode(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now), remoteIP: phone.ip).response)
                == "node_mismatch")
    }

    @Test func sessionsExpireAndAreCapped() throws {
        let (h, phone) = Self.ready()
        h.clock.advance(FloatMobileProtocol.sessionIdle + 1)
        #expect(mobileErrorCode(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now), remoteIP: phone.ip).response) == "session_expired")
        #expect(mobileOpenSession(h, phone))
        let first = phone.session
        for _ in 0..<FloatMobileProtocol.maxSessionsPerDevice { #expect(mobileOpenSession(h, phone)) }
        phone.session = first
        #expect(mobileErrorCode(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now), remoteIP: phone.ip).response) == "session_unknown")
    }

    @Test func rateLimitStopsFloods() {
        let (h, phone) = Self.ready()
        var limited = 0
        for _ in 0..<(FloatMobileProtocol.requestsPerMinute + 5) {
            if h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now), remoteIP: phone.ip).response.status == 429 { limited += 1 }
        }
        #expect(limited == 5)
        h.clock.advance(61)
        #expect(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now), remoteIP: phone.ip).response.status == 200)
    }

    @Test func nonceBookIsBounded() {
        var book = FloatMobileDeviceBook()
        let now = Date()
        var accepted = 0
        for index in 0..<FloatMobileProtocol.maxNoncesPerDevice where book.useNonce(String(index), now: now) { accepted += 1 }
        #expect(accepted == FloatMobileProtocol.maxNoncesPerDevice)
        let overflow = book.useNonce("one-more", now: now)
        #expect(!overflow)
        let later = book.useNonce("later", now: now.addingTimeInterval(FloatMobileProtocol.nonceMemory + 1))
        #expect(later)
    }

    @Test func sessionCreationIsRateLimited() {
        var book = FloatMobileDeviceBook()
        let now = Date()
        var allowed = 0
        for _ in 0..<FloatMobileProtocol.sessionsPerHour where book.allowSession(now: now) { allowed += 1 }
        #expect(allowed == FloatMobileProtocol.sessionsPerHour)
        let extra = book.allowSession(now: now)
        #expect(!extra)
    }

    @Test func revokeEndsEverything() {
        let (h, phone) = Self.ready()
        #expect(h.server.revoke(phone.device))
        #expect(mobileErrorCode(h.server.handle(phone.request("GET", "/v1/panes", now: h.clock.now), remoteIP: phone.ip).response) == "unknown_device")
        #expect(FloatMobileDeviceFile.load(h.devicesFile).devices.isEmpty)
        #expect(h.events.types().contains("mobile_revoked"))
        #expect(!h.server.revoke(phone.device))
    }

    @Test func revokeAllRemovesEveryDevice() {
        let h = MobileHarness.make()
        #expect(mobilePair(h, FakePhone(ip: "100.64.0.20")))
        #expect(mobilePair(h, FakePhone(ip: "100.64.0.21")))
        #expect(h.server.revokeAll() == 2)
        #expect(FloatMobileDeviceFile.load(h.devicesFile).devices.isEmpty)
    }

    @Test func deviceExpiresAfterNinetyDays() {
        let (h, phone) = Self.ready()
        h.clock.advance(FloatMobileProtocol.deviceLifetime + 1)
        let eph = Curve25519.KeyAgreement.PrivateKey()
        #expect(mobileErrorCode(h.server.handle(phone.sessionRequest(now: h.clock.now, eph: eph), remoteIP: phone.ip).response) == "device_expired")
    }

    @Test func routeTableGradesEveryEndpoint() {
        #expect(FloatMobileServer.route(method: "GET", path: "/v1/panes")?.implemented == true)
        #expect(FloatMobileServer.route(method: "GET", path: "/v1/ws")?.implemented == true)
        for (method, path) in [("POST", "/v1/panes/X/send"), ("POST", "/v1/panes/X/prompt-answer"), ("POST", "/v1/panes/X/resume"),
                               ("POST", "/v1/panes/X/switch-account"), ("POST", "/v1/todos"), ("PATCH", "/v1/settings"),
                               ("DELETE", "/v1/devices/abc"), ("POST", "/v1/asks/k1/answer"), ("POST", "/v1/decisions/d1/answer"),
                               ("POST", "/v1/push/register"), ("POST", "/v1/chat/messages"), ("POST", "/v1/chat/files")] {
            #expect(FloatMobileServer.route(method: method, path: path)?.grade == .write, "\(method) \(path)")
        }
        #expect(FloatMobileServer.route(method: "POST", path: "/v1/chat/ack")?.grade == .chat)
        for path in ["/v1/panes/X/text", "/v1/events", "/v1/todos", "/v1/chat", "/v1/chat/search", "/v1/asks", "/v1/decisions",
                     "/v1/dashboard", "/v1/dashboard/k", "/v1/settings", "/v1/devices", "/v1/avatar"] {
            #expect(FloatMobileServer.route(method: "GET", path: path)?.grade == .read, "\(path)")
        }
        #expect(FloatMobileServer.route(method: "GET", path: "/v2/panes") == nil)
        #expect(FloatMobileServer.route(method: "PUT", path: "/v1/panes") == nil)
    }
}

// MARK: HTTP, WebSocket and the listener

struct FloatMobileWireTests {
    @Test func parsesAStrictRequest() {
        let raw = Data("POST /v1/session?a=b%20c HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\nX-FT-Seq: 3\r\n\r\n{}".utf8)
        guard case .success(let request)? = FloatMobileRequest.parse(raw) else { Issue.record("parse"); return }
        #expect(request.method == "POST" && request.path == "/v1/session" && request.query["a"] == "b c")
        #expect(request.header("X-FT-Seq") == "3" && request.body == Data("{}".utf8))
        #expect(FloatMobileRequest.parse(Data("GET /v1/panes HTTP/1.1\r\n".utf8)) == nil)
        #expect(FloatMobileRequest.parse(Data("POST /v1/x HTTP/1.1\r\nContent-Length: 5\r\n\r\nab".utf8)) == nil)
    }

    @Test func refusesMalformedRequests() {
        let cases: [(String, FloatMobileError)] = [
            ("GET /v1/panes HTTP/1.0\r\n\r\n", .badRequest),
            ("BREW /v1/panes HTTP/1.1\r\n\r\n", .methodNotAllowed),
            ("GET v1/panes HTTP/1.1\r\n\r\n", .badRequest),
            ("GET /v1/panes HTTP/1.1\r\nBad Header\r\n\r\n", .badRequest),
            ("GET /v1/panes HTTP/1.1\r\nA: 1\r\nA: 2\r\n\r\n", .badRequest),
            ("POST /v1/x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", .badRequest),
            ("POST /v1/x HTTP/1.1\r\nContent-Length: -1\r\n\r\n", .badRequest),
            ("POST /v1/x HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n", .tooLarge),
            ("GET /v1/panes HTTP/1.1\r\n x: folded\r\n\r\n", .badRequest),
            ("GET /v1/p\u{1}anes HTTP/1.1\r\n\r\n", .badRequest),
            ("GET /v1/panes  HTTP/1.1\r\n\r\n", .badRequest),
        ]
        for (raw, expected) in cases {
            guard case .failure(let error)? = FloatMobileRequest.parse(Data(raw.utf8)) else {
                Issue.record("accepted: \(raw.debugDescription)")
                continue
            }
            #expect(error == expected, "\(raw.debugDescription)")
        }
        let long = "GET /v1/panes HTTP/1.1\r\nX-Pad: " + String(repeating: "a", count: 9000)
        #expect(FloatMobileRequest.parse(Data(long.utf8)) == .failure(.tooLarge))
        #expect(FloatMobileRequest.parse(Data((long + "\r\n\r\n").utf8)) == .failure(.tooLarge))
        #expect(FloatMobileRequest.parse(Data("POST /x HTTP/1.1\r\nContent-Length: 1\r\n\r\nab".utf8)) == .failure(.badRequest))
        let many = "GET /v1/panes HTTP/1.1\r\n" + (0..<50).map { "H\($0): v\r\n" }.joined() + "\r\n"
        #expect(FloatMobileRequest.parse(Data(many.utf8)) == .failure(.tooLarge))
    }

    @Test func webSocketFramesFollowRFC6455() {
        #expect(FloatMobileWebSocket.acceptKey("dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
        let payload = Data("hello".utf8)
        let frame = FloatMobileWebSocket.encodeMasked(.binary, payload)
        #expect(FloatMobileWebSocket.decode(frame) == .frame(.init(fin: true, opcode: .binary, payload: payload), consumed: frame.count))
        #expect(FloatMobileWebSocket.decode(frame.prefix(3)) == .needMore)
        let big = Data(repeating: 7, count: 70_000)
        let bigFrame = FloatMobileWebSocket.encodeMasked(.binary, big)
        #expect(FloatMobileWebSocket.decode(bigFrame) == .frame(.init(fin: true, opcode: .binary, payload: big), consumed: bigFrame.count))
        #expect(FloatMobileWebSocket.decode(FloatMobileWebSocket.encode(.binary, payload)) == .fail(1002))
        var rsv = frame
        rsv[0] |= 0x40
        #expect(FloatMobileWebSocket.decode(rsv) == .fail(1002))
        var opcode = frame
        opcode[0] = 0x83
        #expect(FloatMobileWebSocket.decode(opcode) == .fail(1002))
        #expect(FloatMobileWebSocket.decode(FloatMobileWebSocket.encodeMasked(.binary, Data(count: 300)), limit: 100) == .fail(1009))
        #expect(FloatMobileWebSocket.decode(FloatMobileWebSocket.encodeMasked(.ping, Data(count: 200))) == .fail(1002))
        #expect(FloatMobileWebSocket.decode(FloatMobileWebSocket.encodeMasked(.ping, Data(), fin: false)) == .fail(1002))
        let huge = Data([0x82, 0xFF, 0x80, 0, 0, 0, 0, 0, 0, 1, 1, 2, 3, 4])
        #expect(FloatMobileWebSocket.decode(huge) == .fail(1002))
    }

    @Test func listenerBindsOnlyToATailnetAddress() {
        let h = MobileHarness.make()
        for address in ["0.0.0.0", "127.0.0.1", "192.168.1.10", "10.1.2.3", "100.128.0.1", "::", "", "mac.local"] {
            let listener = FloatMobileListener(address: address, port: 47_899, server: h.server)
            #expect(!listener.start(), "\(address)")
            #expect(!listener.isRunning)
        }
        #expect(!FloatMobileListener(address: "100.64.0.10", port: 0, server: h.server).start())
    }

    @Test func connectionGateCapsTotalAndPerAddress() {
        let gate = FloatPeerConnectionGate()
        #expect(gate.enter("100.64.0.1") && gate.enter("100.64.0.1"))
        #expect(!gate.enter("100.64.0.1"))
        for octet in 2...7 { #expect(gate.enter("100.64.0.\(octet)")) }
        #expect(gate.count == 8)
        #expect(!gate.enter("100.64.0.9"))
        gate.leave("100.64.0.1")
        #expect(gate.enter("100.64.0.9"))
    }

    // MARK: Socket helpers (one end of a socketpair goes to `serve`)

    static func serve(_ server: FloatMobileServer, ip: String) -> Int32 {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return -1 }
        let serverEnd = fds[0]
        // A dedicated thread: the shared GCD pool can be saturated by other suites running in parallel.
        let thread = Thread { FloatMobileListener.serve(serverEnd, ip: ip, server: server) }
        thread.start()
        return fds[1]
    }

    static func send(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { _ = Darwin.write(fd, $0.baseAddress!, $0.count) }
    }

    /// Reads until `done` says so, the other side closes, or 15 s pass.
    static func read(_ fd: Int32, done: (Data) -> Bool = { _ in false }) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 200) > 0 else { continue }
            let count = Darwin.read(fd, &buffer, buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer[0..<count])
            if done(data) { break }
        }
        return data
    }

    static func headDone(_ data: Data) -> Bool { data.range(of: Data("\r\n\r\n".utf8)) != nil }

    static func wire(_ request: FloatMobileRequest) -> Data {
        var head = "\(request.method) \(request.target) HTTP/1.1\r\n"
        for (name, value) in request.headers { head += "\(name): \(value)\r\n" }
        if !request.body.isEmpty { head += "Content-Length: \(request.body.count)\r\n" }
        return Data((head + "\r\n").utf8) + request.body
    }

    static let upgradeHeaders = ["upgrade": "websocket", "connection": "Upgrade", "sec-websocket-version": "13",
                                 "sec-websocket-key": "dGhlIHNhbXBsZSBub25jZQ=="]

    @Test func socketServesOneSignedRequestAndCloses() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let fd = Self.serve(h.server, ip: phone.ip)
        #expect(fd >= 0)
        defer { close(fd) }
        Self.send(fd, Self.wire(phone.request("GET", "/v1/panes", now: h.clock.now)))
        let answer = Self.read(fd)
        #expect(String(decoding: answer.prefix(17), as: UTF8.self) == "HTTP/1.1 200 OK\r\n")
        let split = try #require(answer.range(of: Data("\r\n\r\n".utf8)))
        let response = FloatMobileResponse(status: 200, headers: [], body: Data(answer[split.upperBound...]))
        #expect(phone.open(response, seq: phone.seq)?["panes"] != nil)
    }

    @Test func socketAnswersGarbageAndOversizedHeads() {
        let h = MobileHarness.make()
        let fd = Self.serve(h.server, ip: "100.64.0.20")
        Self.send(fd, Data("NOT HTTP\r\n\r\n".utf8))
        #expect(String(decoding: Self.read(fd), as: UTF8.self).hasPrefix("HTTP/1.1 400"))
        close(fd)
        let fd2 = Self.serve(h.server, ip: "100.64.0.20")
        Self.send(fd2, Data(("GET /v1/panes HTTP/1.1\r\nX: " + String(repeating: "a", count: 9000)).utf8))
        #expect(String(decoding: Self.read(fd2), as: UTF8.self).hasPrefix("HTTP/1.1 413"))
        close(fd2)
    }

    /// Opens the WebSocket for `phone` and returns the client end.
    static func openWS(_ h: MobileHarness, _ phone: FakePhone) -> Int32 {
        let fd = serve(h.server, ip: phone.ip)
        send(fd, wire(phone.request("GET", "/v1/ws", now: h.clock.now, extraHeaders: upgradeHeaders)))
        let head = String(decoding: read(fd, done: headDone), as: UTF8.self)
        #expect(head.hasPrefix("HTTP/1.1 101"))
        #expect(head.contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="))
        return fd
    }

    static func sendWS(_ fd: Int32, _ phone: FakePhone, _ object: [String: Any]) {
        phone.seq += 1
        guard let keys = phone.keys, let session = phone.session,
              let sealed = FloatMobileProtocol.seal(try! JSONSerialization.data(withJSONObject: object), key: keys.c2m, direction: .c2m,
                                                    channel: .ws, session: session, seq: phone.seq) else { return }
        var prefix = phone.seq.bigEndian
        send(fd, FloatMobileWebSocket.encodeMasked(.binary, Data(bytes: &prefix, count: 8) + sealed))
    }

    static func readWS(_ fd: Int32, _ phone: FakePhone) -> [String: Any]? {
        let frame = read(fd) { $0.count >= 2 && $0.count >= 2 + Int($0[$0.startIndex + 1] & 0x7F) }
        guard frame.count > 2, frame[frame.startIndex] == 0x82, let keys = phone.keys, let session = phone.session else { return nil }
        let length = Int(frame[frame.startIndex + 1] & 0x7F)
        let payload = Data(frame.dropFirst(2).prefix(length))
        let seq = payload.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard let plain = FloatMobileProtocol.open(Data(payload.dropFirst(8)), key: keys.m2c, direction: .m2c, channel: .ws,
                                                   session: session, seq: seq) else { return nil }
        return try? JSONSerialization.jsonObject(with: plain) as? [String: Any]
    }

    static func closeCode(_ data: Data) -> UInt16? {
        guard data.count >= 4, data[data.startIndex] == 0x88 else { return nil }
        return UInt16(data[data.startIndex + 2]) << 8 | UInt16(data[data.startIndex + 3])
    }

    @Test func webSocketHelloPingAndRevokeClosesIt() throws {
        let (h, phone) = FloatMobileRequestTests.ready()
        let fd = Self.openWS(h, phone)
        defer { close(fd) }
        Self.sendWS(fd, phone, ["t": "hello"])
        let hello = try #require(Self.readWS(fd, phone))
        #expect(hello["t"] as? String == "hello" && hello["device"] as? String == phone.device)
        Self.sendWS(fd, phone, ["t": "ping", "id": 9])
        let pong = try #require(Self.readWS(fd, phone))
        #expect(pong["t"] as? String == "pong" && (pong["id"] as? NSNumber)?.intValue == 9)
        #expect((h.server.snapshot()["devices"] as? [[String: Any]])?.first?["connected"] as? Bool == true)
        // Revoking the device closes the socket at once.
        #expect(h.server.revoke(phone.device))
        let rest = Self.read(fd)
        #expect(rest.isEmpty || rest.first == 0x88)
        var byte: UInt8 = 0
        #expect(Darwin.read(fd, &byte, 1) <= 0)
    }

    @Test func webSocketClosesOnTextFramesAndBadSeals() {
        let (h, phone) = FloatMobileRequestTests.ready()
        let fd = Self.openWS(h, phone)
        defer { close(fd) }
        Self.send(fd, FloatMobileWebSocket.encodeMasked(.text, Data("hi".utf8)))
        #expect(Self.closeCode(Self.read(fd)) == 1003)

        let fd2 = Self.openWS(h, phone)
        defer { close(fd2) }
        Self.send(fd2, FloatMobileWebSocket.encodeMasked(.binary, Data(repeating: 1, count: 40)))
        #expect(Self.closeCode(Self.read(fd2)) == 1008)
    }

    @Test func secondWebSocketForTheSameSessionClosesTheFirst() {
        let (h, phone) = FloatMobileRequestTests.ready()
        let first = Self.openWS(h, phone)
        defer { close(first) }
        let second = Self.openWS(h, phone)
        defer { close(second) }
        let rest = Self.read(first)
        #expect(rest.isEmpty || rest.first == 0x88)
    }
}
