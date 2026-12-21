import CryptoKit
import Foundation

enum RemoteClientError: Error, Equatable {
    /// The Mac answered with a protocol error code (§8).
    case server(status: Int, code: String)
    /// A pane command the Mac refused, with its reason to show as is (busy pane, changed prompt, §10.4–10.6).
    case refused(status: Int, code: String, reason: String)
    case settingsConflict(RemoteSettings)
    /// Someone other than the Mac in the QR code answered (bad HMAC, fingerprint or confirm tag).
    case wrongMac
    case malformed
    case notPaired
}

/// Pairing state between `pair/start` and the owner's click on the Mac.
struct PairingInProgress {
    let link: PairingLink
    let keys: RemoteKeyStore.Keys
    let pairing: String
    let sas: String
    let macKx: Data
}

/// The phone end of the protocol: pairing (§4), session (§5), signed and sealed requests (§6) and the
/// session WebSocket (§7). Not thread-safe; the app drives it from the main actor.
final class RemoteClient {
    struct Session {
        let id: String
        let keys: RemoteProtocol.SessionKeys
        var seq: UInt64 = 0
    }

    let mac: PairedMac
    let keys: RemoteKeyStore.Keys
    /// The open session. Only `openSession` sets it in the app; tests set it to skip the handshake.
    var session: Session?
    var now: () -> Date = { Date() }
    /// Sends request bytes; replaced in tests.
    var transport: (_ host: String, _ port: UInt16, _ request: Data) async throws -> RemoteHTTPResponse = RemoteHTTP.send

    init(mac: PairedMac, keys: RemoteKeyStore.Keys) {
        self.mac = mac
        self.keys = keys
    }

    // MARK: Pairing

    static func plainPost(_ host: String, _ port: UInt16, _ path: String, _ object: [String: Any],
                          transport: (String, UInt16, Data) async throws -> RemoteHTTPResponse = RemoteHTTP.send)
    async throws -> (Int, [String: Any]) {
        let body = try JSONSerialization.data(withJSONObject: object)
        let request = RemoteHTTPResponse.requestBytes(method: "POST", target: path, host: host, port: port, headers: [], body: body, sealed: false)
        let response = try await transport(host, port, request)
        let json = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
        return (response.status, json)
    }

    /// `{"error":{"code":"…"}}`, or `{"error":"…"}` (the office act's shape, MOBILE-PROTOCOL §10.15); else "unknown".
    static func errorCode(_ object: [String: Any]) -> String {
        if let code = (object["error"] as? [String: Any])?["code"] as? String { return code }
        if let code = object["error"] as? String { return code }
        return "unknown"
    }

    /// `POST /v1/pair/start`, then checks the Mac's HMAC and fingerprint before showing any SAS.
    static func pairStart(link: PairingLink, keys: RemoteKeyStore.Keys, name: String) async throws -> PairingInProgress {
        let nonce = RemoteProtocol.random(16)
        let pairKey = RemoteProtocol.pairKey(code: link.code)
        let kx = keys.kx.publicKey.rawRepresentation
        let mac = RemoteProtocol.hmac(RemoteProtocol.phoneMACMessage(sign: keys.sign.publicKey, bio: keys.bio.publicKey, kx: kx, nonce: nonce),
                                      key: pairKey)
        let (status, object) = try await plainPost(link.host, link.port, "/v1/pair/start", [
            "v": RemoteProtocol.version, "name": name, "sign": keys.sign.publicKey.base64EncodedString(),
            "bio": keys.bio.publicKey.base64EncodedString(), "kx": kx.base64EncodedString(),
            "nonce": nonce.base64EncodedString(), "mac": mac.base64EncodedString()])
        guard status == 200 else { throw RemoteClientError.server(status: status, code: errorCode(object)) }
        return try readPairStart(object, link: link, keys: keys, phoneNonce: nonce)
    }

    static func readPairStart(_ object: [String: Any], link: PairingLink, keys: RemoteKeyStore.Keys, phoneNonce: Data) throws -> PairingInProgress {
        guard let pairing = object["pairing"] as? String, RemoteProtocol.isLowerHex(pairing, count: 16),
              let macKx = (object["kx"] as? String).flatMap({ Data(base64Encoded: $0) }), macKx.count == 32,
              let macNonce = (object["nonce"] as? String).flatMap({ Data(base64Encoded: $0) }), macNonce.count == 16,
              let macMAC = (object["mac"] as? String).flatMap({ Data(base64Encoded: $0) }) else { throw RemoteClientError.malformed }
        let kx = keys.kx.publicKey.rawRepresentation
        let message = RemoteProtocol.macMACMessage(macKx: macKx, macNonce: macNonce, sign: keys.sign.publicKey, bio: keys.bio.publicKey,
                                                   kx: kx, phoneNonce: phoneNonce)
        guard RemoteProtocol.validHMAC(macMAC, for: message, key: RemoteProtocol.pairKey(code: link.code)),
              RemoteProtocol.fingerprint(macKx: macKx) == link.fingerprint else { throw RemoteClientError.wrongMac }
        let sas = RemoteProtocol.sas(macKx: macKx, sign: keys.sign.publicKey, bio: keys.bio.publicKey, kx: kx,
                                     macNonce: macNonce, phoneNonce: phoneNonce)
        return PairingInProgress(link: link, keys: keys, pairing: pairing, sas: sas, macKx: macKx)
    }

    enum FinishState: Equatable {
        case waiting
        case paired(PairedMac)
    }

    /// The two pair/finish signatures. Made once per pairing (the bio one asks for Face ID), then reused while polling.
    static func finishSignatures(_ progress: PairingInProgress) throws -> (sig: Data, bioSig: Data) {
        let message = RemoteProtocol.finishBytes(pairing: progress.pairing, sas: progress.sas)
        return (try progress.keys.sign.sign(message), try progress.keys.bio.sign(message))
    }

    /// One `POST /v1/pair/finish`. Poll every 2 s while `.waiting`.
    static func pairFinish(_ progress: PairingInProgress, signatures: (sig: Data, bioSig: Data)) async throws -> FinishState {
        let (status, object) = try await plainPost(progress.link.host, progress.link.port, "/v1/pair/finish", [
            "v": RemoteProtocol.version, "pairing": progress.pairing,
            "sig": signatures.sig.base64EncodedString(), "bioSig": signatures.bioSig.base64EncodedString()])
        switch status {
        case 202: return .waiting
        case 200:
            guard let device = object["device"] as? String, device == progress.keys.device else { throw RemoteClientError.malformed }
            return .paired(PairedMac(host: progress.link.host, port: progress.link.port, name: progress.link.name, device: device,
                                     macKx: progress.macKx.base64EncodedString(), expiresAt: object["expiresAt"] as? String ?? ""))
        default:
            throw RemoteClientError.server(status: status, code: errorCode(object))
        }
    }

    // MARK: Session

    /// `POST /v1/session`, then checks the confirm tag (§5.2).
    func openSession() async throws {
        guard let macKxData = Data(base64Encoded: mac.macKx), let macKx = RemoteProtocol.x25519Key(macKxData) else {
            throw RemoteClientError.notPaired
        }
        let eph = Curve25519.KeyAgreement.PrivateKey()
        let ephText = eph.publicKey.rawRepresentation.base64EncodedString()
        let ts = RemoteProtocol.timestamp(now())
        let nonceData = RemoteProtocol.random(16)
        let nonce = RemoteProtocol.hex(nonceData)
        let sig = try keys.sign.sign(RemoteProtocol.sessionBytes(device: mac.device, eph: ephText, ts: ts, nonce: nonce))
        let (status, object) = try await Self.plainPost(mac.host, mac.port, "/v1/session", [
            "v": RemoteProtocol.version, "device": mac.device, "eph": ephText, "ts": ts, "nonce": nonce,
            "sig": sig.base64EncodedString()], transport: transport)
        guard status == 200 else { throw RemoteClientError.server(status: status, code: Self.errorCode(object)) }
        session = try Self.readSession(object, device: mac.device, ts: ts, nonce: nonceData, eph: eph, phoneKx: keys.kx, macKx: macKx)
    }

    static func readSession(_ object: [String: Any], device: String, ts: String, nonce: Data, eph: Curve25519.KeyAgreement.PrivateKey,
                            phoneKx: Curve25519.KeyAgreement.PrivateKey, macKx: Curve25519.KeyAgreement.PublicKey) throws -> Session {
        guard let id = object["session"] as? String, RemoteProtocol.isLowerHex(id, count: 32),
              let macEph = (object["eph"] as? String).flatMap({ Data(base64Encoded: $0) }).flatMap(RemoteProtocol.x25519Key),
              let confirm = (object["confirm"] as? String).flatMap({ Data(base64Encoded: $0) }) else { throw RemoteClientError.malformed }
        let transcript = RemoteProtocol.transcript(device: device, session: id, ts: ts, nonce: nonce, phoneEph: eph.publicKey.rawRepresentation,
                                                   macEph: macEph.rawRepresentation, phoneKx: phoneKx.publicKey.rawRepresentation,
                                                   macKx: macKx.rawRepresentation)
        let keys = try RemoteProtocol.phoneSessionKeys(phoneStatic: phoneKx, phoneEph: eph, macKx: macKx, macEph: macEph, transcript: transcript)
        guard keys.confirm == confirm else { throw RemoteClientError.wrongMac }
        return Session(id: id, keys: keys)
    }

    // MARK: Signed requests

    private func nextSeq() throws -> (Session, UInt64) {
        guard var current = session else { throw RemoteClientError.notPaired }
        current.seq += 1
        session = current
        return (current, current.seq)
    }

    /// Builds one signed request (and seals its body). `write` = the bio key (Face ID).
    func buildRequest(method: String, target: String, json: [String: Any]?, write: Bool,
                      ifMatch: Int? = nil) throws -> (bytes: Data, seq: UInt64, session: Session) {
        let (current, seq) = try nextSeq()
        var body = Data()
        if let json {
            guard let sealed = RemoteProtocol.seal(try JSONSerialization.data(withJSONObject: json), key: current.keys.c2m, direction: .c2m,
                                                   channel: .http, session: current.id, seq: seq) else { throw RemoteClientError.malformed }
            body = sealed
        }
        let cap = method == "POST" && target == "/v1/chat/files" ? RemoteAttachment.bodyCap : 64 * 1024
        guard body.count <= cap else { throw RemoteClientError.malformed }
        let signer = write ? keys.bio : keys.sign
        let headers = try RemoteProtocol.signedHeaders(device: mac.device, session: current.id, method: method, target: target, body: body,
                                                       ts: RemoteProtocol.timestamp(now()), nonce: RemoteProtocol.hex(RemoteProtocol.random(16)),
                                                       seq: seq, keyClass: write ? "b" : "n", sign: signer.sign)
        let conditional = ifMatch.map { [("If-Match", String($0))] } ?? []
        let bytes = RemoteHTTPResponse.requestBytes(method: method, target: target, host: mac.host, port: mac.port, headers: headers + conditional,
                                                    body: body, sealed: true)
        return (bytes, seq, current)
    }

    /// Sends a signed request and opens the sealed answer. Opens a new session once if the old one is gone.
    /// `beforeSend` runs right before signing and again right before the bytes go out; throwing stops the request.
    func request(_ method: String, _ target: String, json: [String: Any]? = nil, write: Bool = false,
                 ifMatch: Int? = nil, beforeSend: (@MainActor () throws -> Void)? = nil) async throws -> [String: Any] {
        if session == nil { try await openSession() }
        do {
            return try await sendOnce(method, target, json: json, write: write, ifMatch: ifMatch, beforeSend: beforeSend)
        } catch RemoteClientError.server(401, let code) where code == "session_expired" || code == "session_unknown" {
            try await beforeSend?()
            try await openSession()
            return try await sendOnce(method, target, json: json, write: write, ifMatch: ifMatch, beforeSend: beforeSend)
        }
    }

    private func sendOnce(_ method: String, _ target: String, json: [String: Any]?, write: Bool, ifMatch: Int?,
                          beforeSend: (@MainActor () throws -> Void)?) async throws -> [String: Any] {
        try await beforeSend?()
        let built = try buildRequest(method: method, target: target, json: json, write: write, ifMatch: ifMatch)
        try await beforeSend?()
        let response = try await transport(mac.host, mac.port, built.bytes)
        return try Self.openResponse(response, session: built.session, seq: built.seq)
    }

    /// §6: an answer to a signed request is sealed with km2c under the request's seq. A 2xx is accepted only
    /// sealed (`application/octet-stream`, matching `X-FT-Seq`, opens); plain JSON is read only as an error body
    /// (errors before the Mac authenticated the request are plain), and anything else is `wrongMac`.
    static func openResponse(_ response: RemoteHTTPResponse, session: Session, seq: UInt64) throws -> [String: Any] {
        let object: [String: Any]
        if response.header("content-type") == "application/octet-stream" {
            guard response.header("x-ft-seq") == String(seq),
                  let plain = RemoteProtocol.open(response.body, key: session.keys.m2c, direction: .m2c, channel: .http, session: session.id, seq: seq),
                  let opened = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any] else { throw RemoteClientError.wrongMac }
            object = opened
        } else {
            guard !(200..<300).contains(response.status) else { throw RemoteClientError.wrongMac }
            object = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
        }
        guard (200..<300).contains(response.status) else {
            if response.status == 409, errorCode(object) == "conflict",
               response.header("content-type") == "application/octet-stream",
               let latest = object["latest"] as? [String: Any], let settings = RemoteSettings(latest) {
                throw RemoteClientError.settingsConflict(settings)
            }
            if let reason = object["reason"] as? String, !reason.isEmpty {
                throw RemoteClientError.refused(status: response.status, code: errorCode(object), reason: String(reason.prefix(500)))
            }
            throw RemoteClientError.server(status: response.status, code: errorCode(object))
        }
        return object
    }

    // MARK: Read API (stage 2)

    func panes() async throws -> [RemotePane] {
        let object = try await request("GET", "/v1/panes")
        return (object["panes"] as? [[String: Any]] ?? []).compactMap(RemotePane.init)
    }

    func paneText(_ paneID: String, tailLines: Int? = nil) async throws -> RemotePaneText {
        let id = paneID.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-"))) ?? paneID
        let target = tailLines.map { "/v1/panes/\(id)/text?scope=tail&lines=\($0)" } ?? "/v1/panes/\(id)/text?scope=visible"
        guard let text = RemotePaneText(try await request("GET", target)) else { throw RemoteClientError.malformed }
        return text
    }

    // MARK: WebSocket

    private var socket: RemoteSocket?
    private var lastMacWSSeq: UInt64 = 0

    /// Opens the session WebSocket; `onMessage` gets each opened JSON message (on the socket's queue).
    func openSocket(onMessage: @escaping ([String: Any]) -> Void, onClose: @escaping () -> Void) async throws {
        if session == nil { try await openSession() }
        let (current, seq) = try nextSeq()
        let headers = try RemoteProtocol.signedHeaders(device: mac.device, session: current.id, method: "GET", target: "/v1/ws", body: Data(),
                                                       ts: RemoteProtocol.timestamp(now()), nonce: RemoteProtocol.hex(RemoteProtocol.random(16)),
                                                       seq: seq, keyClass: "n", sign: keys.sign.sign)
        guard let socket = RemoteSocket(host: mac.host, port: mac.port, headers: headers) else { throw RemoteClientError.malformed }
        lastMacWSSeq = 0
        socket.onMessage = { [weak self] payload in
            guard let self, let object = self.openWSMessage(payload, session: current) else { return }
            onMessage(object)
        }
        socket.onClose = onClose
        self.socket = socket
        socket.start()
    }

    /// Drops any Mac frame whose seq is not above the last accepted one (§7).
    func openWSMessage(_ payload: Data, session: Session) -> [String: Any]? {
        guard payload.count > 8 + 16 else { return nil }
        let seq = payload.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard seq > lastMacWSSeq,
              let plain = RemoteProtocol.open(Data(payload.dropFirst(8)), key: session.keys.m2c, direction: .m2c, channel: .ws,
                                              session: session.id, seq: seq),
              let object = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any] else { return nil }
        lastMacWSSeq = seq
        return object
    }

    func wsPayload(_ object: [String: Any]) throws -> Data {
        let (current, seq) = try nextSeq()
        guard let sealed = RemoteProtocol.seal(try JSONSerialization.data(withJSONObject: object), key: current.keys.c2m, direction: .c2m,
                                               channel: .ws, session: current.id, seq: seq) else { throw RemoteClientError.malformed }
        var prefix = seq.bigEndian
        return Data(bytes: &prefix, count: 8) + sealed
    }

    func wsSend(_ object: [String: Any]) {
        guard let socket, let payload = try? wsPayload(object) else { return }
        socket.send(payload)
    }

    func closeSocket() {
        socket?.close()
        socket = nil
    }
}

// MARK: Models

/// One row of `GET /v1/panes` / the `panes` topic (§10.1, §7).
struct RemotePane: Identifiable, Equatable {
    let id: String
    var title: String
    var sessionName: String?
    var role: String?
    var state: String
    var isController: Bool
    var busy: Bool
    var crashed: Bool
    var profileName: String?
    var remaining5h: Int?
    var tail: String?
    var profileID: String?
    var claudeRunning: Bool
    /// The permission dialog the pane shows now, when it is asking (§10.1, S4).
    var prompt: RemotePrompt?

    init(id: String, title: String, sessionName: String?, role: String?, state: String, isController: Bool, busy: Bool = false,
         crashed: Bool = false, profileName: String? = nil, remaining5h: Int? = nil, tail: String? = nil, profileID: String? = nil,
         claudeRunning: Bool = true, prompt: RemotePrompt? = nil) {
        self.id = id
        self.title = title
        self.sessionName = sessionName
        self.role = role
        self.state = state
        self.isController = isController
        self.busy = busy
        self.crashed = crashed
        self.profileName = profileName
        self.remaining5h = remaining5h
        self.tail = tail
        self.profileID = profileID
        self.claudeRunning = claudeRunning
        self.prompt = prompt
    }

    init?(_ row: [String: Any]) {
        guard let id = row["paneID"] as? String else { return nil }
        self.init(id: id, title: row["title"] as? String ?? "", sessionName: row["sessionName"] as? String, role: row["role"] as? String,
                  state: row["state"] as? String ?? "unknown", isController: row["isController"] as? Bool ?? false,
                  busy: row["busy"] as? Bool ?? false, crashed: row["crashed"] as? Bool ?? false,
                  profileName: row["profileName"] as? String,
                  remaining5h: ((row["quota"] as? [String: Any])?["remaining5h"] as? NSNumber)?.intValue,
                  tail: row["tail"] as? String, profileID: row["profileID"] as? String,
                  claudeRunning: row["claudeRunning"] as? Bool ?? true, prompt: RemotePrompt(row["prompt"] as? [String: Any]))
    }

    /// A pane whose Claude stopped and can be brought back (`resume`).
    var canResume: Bool { crashed || state == "crashed" || !claudeRunning }

    var displayName: String { sessionName ?? (title.isEmpty ? String(id.prefix(8)) : title) }
}

/// `GET /v1/panes/{id}/text` / the `pane` topic (§10.2). Never stored on the phone.
struct RemotePaneText: Equatable {
    let pane: String
    let hash: String
    let text: String
    let redacted: Int
    let truncated: Bool

    init(pane: String, hash: String, text: String, redacted: Int, truncated: Bool) {
        self.pane = pane
        self.hash = hash
        self.text = text
        self.redacted = redacted
        self.truncated = truncated
    }

    init?(_ object: [String: Any]) {
        guard let pane = object["pane"] as? String, let text = object["text"] as? String else { return nil }
        self.init(pane: pane, hash: object["hash"] as? String ?? "", text: text, redacted: (object["redacted"] as? NSNumber)?.intValue ?? 0,
                  truncated: object["truncated"] as? Bool ?? false)
    }
}
