import CryptoKit
import Foundation
import OSLog

// MARK: Ledger (Application Support/FloatTerm/peers/ledger.json, mode 600)

/// A message waiting to go out. `seq` is fixed when it is queued; `ts` and the signature are fresh on every try.
struct FloatPeerOutItem: Codable, Equatable {
    var id: String
    var peer: String
    var seq: Int
    var type: String
    var ref: String?
    var title: String?
    var body: String?
    var state: String?
    var reason: String?
    var createdAt: Date
    var attempts = 0
    var nextAt: Date
}

/// What happened to a message this install sent (requests also collect the other side's answers).
struct FloatPeerSentRecord: Codable, Equatable {
    var id: String
    var peer: String
    var alias: String
    var type: String
    var ref: String?
    var title: String?
    /// queued | delivered | failed | expired
    var delivery: String
    var failure: String?
    var createdAt: Date
    var updatedAt: Date
    /// The other side's latest status / decline on a request.
    var remoteState: String?
    var remoteReason: String?
    var replies: [String] = []
}

/// A received message that passed both checks.
struct FloatPeerInItem: Codable, Equatable {
    var id: String
    var peer: String
    var alias: String
    var type: String
    var ref: String?
    var title: String?
    var body: String?
    var state: String?
    var reason: String?
    var receivedAt: Date
    var todoID: String?
    var answered = false
}

struct FloatPeerLedger: Codable, Equatable {
    var mySeq: [String: Int] = [:]
    var lastSeq: [String: Int] = [:]
    var seen: [String: Date] = [:]
    var received: [String: [Date]] = [:]
    var outbox: [FloatPeerOutItem] = []
    var sent: [FloatPeerSentRecord] = []
    var inbox: [FloatPeerInItem] = []
    var warned: [String: Date] = [:]

    static let keepRecords = 500

    static func load(_ url: URL) -> FloatPeerLedger {
        guard let data = try? Data(contentsOf: url) else { return .init() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(FloatPeerLedger.self, from: data)) ?? .init()
    }

    func save(_ url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try FloatPeerFiles.writePrivate(try encoder.encode(self), to: url)
    }

    /// Drops what no longer matters: seen ids and rate stamps past their windows, old records past the cap.
    mutating func prune(now: Date) {
        seen = seen.filter { now.timeIntervalSince($0.value) < FloatPeerProtocol.queueLifetime }
        received = received.mapValues { $0.filter { now.timeIntervalSince($0) < 86_400 } }.filter { !$0.value.isEmpty }
        if sent.count > Self.keepRecords { sent.removeFirst(sent.count - Self.keepRecords) }
        if inbox.count > Self.keepRecords { inbox.removeFirst(inbox.count - Self.keepRecords) }
    }
}

// MARK: Service

/// What the service needs from the outside world; tests swap every part.
struct FloatPeerEnvironment {
    var pinsFile: URL
    var ledgerFile: URL
    var identity: () -> FloatPeerIdentity?
    var resetIdentity: () -> FloatPeerIdentity?
    var transport: FloatPeerTransport
    /// Tailscale node key behind a tailnet address. Blocks; called off the main thread.
    var whois: (String) -> String?
    var checkOne: FloatPeerCheckOne.Run
    var denylist: () -> [String]
    var secrets: () -> [String]
    var todos: FloatTodoStore
    var now: () -> Date
    var record: (_ type: String, _ fields: [String: Any]) -> Void
    var localAddress: () -> String?
    var selfName: () -> String?
    /// Runs blocking work (whois) off the main thread.
    var background: (@escaping () -> Void) -> Void = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) }
    /// False in unit tests that drive `process` directly: no socket is opened.
    var listens = true
    /// Brings up the owner's screen (Settings ▸ 다른 플로텀) where the invite code and the 6-digit number are shown.
    /// Those two never go into a tool response, the event feed or a log: the model must not pair on its own.
    var showOwnerScreen: () -> Void = {}
    /// Where outgoing and incoming messages are summarized (messages.jsonl).
    var hub: FloatHubLog = .shared
    /// The current controller role, read on the main queue.
    var controllerName: () -> String = FloatHubLog.controllerName

    static var live: FloatPeerEnvironment {
        FloatPeerTailnet.selfIPCache.start()
        return FloatPeerEnvironment(
            pinsFile: FloatPeerPaths.pinsFile,
            ledgerFile: FloatPeerPaths.stateDirectory.appendingPathComponent("ledger.json"),
            identity: { FloatPeerIdentity.loadOrCreate() },
            resetIdentity: { FloatPeerIdentity.reset() },
            transport: FloatPeerNWTransport(),
            whois: { FloatPeerTailnet.whois($0) },
            checkOne: FloatPeerCheckOne.python(cli: { FloatMemory.cliURL }),
            denylist: { FloatPeerDenylist.load() },
            secrets: { FloatSecretRegistry.shared.secrets },
            todos: .shared,
            now: { Date() },
            record: { type, fields in FloatEvents.record(type, paneID: FloatController.paneID ?? "", fields: fields) },
            localAddress: { FloatPeerTailnet.localAddress() },
            selfName: { FloatPeerTailnet.selfDNSName() },
            showOwnerScreen: {
                guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
                FloatSettingsWindowController.show(.peers)
            })
    }
}

/// The messenger: pairing, the tailnet listener, the outbox, both checks on both ends, and received requests
/// turned into local to-dos (never typed into a pane, never run). Main thread only.
final class FloatPeerService {
    static let shared = FloatPeerService(environment: .live)
    static let didChange = Notification.Name("FloatPeerService.didChange")
    static let tick: TimeInterval = 30
    private static let logger = Logger(subsystem: "do.float.term", category: "peers")

    enum Failure: Error, Equatable {
        case message(String)
        var text: String { if case .message(let text) = self { return text }; return "" }
    }

    let env: FloatPeerEnvironment
    private(set) var pins: FloatPeerPinFile
    private(set) var ledger: FloatPeerLedger
    private(set) var invite: FloatPeerInvite?
    private(set) var attempts = FloatPeerAttemptBook()
    private(set) var pending: [FloatPeerPending] = []
    private var identityCache: FloatPeerIdentity?
    private var listener: FloatPeerListener?
    private var timer: Timer?
    /// Peers with a received message still in check 1; another frame from them waits (busy_retry).
    private var receiving: Set<String> = []
    /// Peers with a delivery in flight.
    private var delivering: Set<String> = []
    /// Where the listener is bound now (it follows the tailnet address and the configured port).
    private var listenerBinding: (address: String, port: UInt16)?

    init(environment: FloatPeerEnvironment) {
        env = environment
        pins = FloatPeerPinFile.load(environment.pinsFile)
        ledger = FloatPeerLedger.load(environment.ledgerFile)
    }

    var identity: FloatPeerIdentity? {
        if let identityCache { return identityCache }
        identityCache = env.identity()
        return identityCache
    }

    // MARK: Lifecycle

    /// On at launch when at least one peer is paired (or an invite is open). Never inside the XCTest host.
    func start() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, timer == nil else { return }
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in self?.tick() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        listener?.stop()
        listener = nil
        listenerBinding = nil
    }

    func tick() {
        let now = env.now()
        if let invite, invite.isExpired(now: now) { self.invite = nil }
        pending.removeAll { now >= $0.expiresAt }
        ensureListener()
        expireOutbox(now: now)
        warnExpiring(now: now)
        ledger.prune(now: now)
        save()
        deliverDue()
    }

    /// Listens while a peer is paired or an invite is open; follows the tailnet address and the configured port.
    @discardableResult
    func ensureListener() -> Bool {
        let wanted = env.listens && (!pins.peers.isEmpty || invite != nil)
        guard wanted, let address = env.localAddress() else {
            listener?.stop()
            listener = nil
            listenerBinding = nil
            return false
        }
        if let binding = listenerBinding, binding.address == address, binding.port == pins.port, listener?.isRunning == true { return true }
        listener?.stop()
        let next = FloatPeerListener(address: address, port: pins.port) { [weak self] frame, ip, reply in
            DispatchQueue.main.async { self?.receive(frame: frame, remoteIP: ip, reply: reply) }
        }
        guard next.start() else {
            listener = nil
            listenerBinding = nil
            return false
        }
        listener = next
        listenerBinding = (address, pins.port)
        return true
    }

    // MARK: Pairing (inviter)

    func makeInvite(alias: String) -> Result<[String: Any], Failure> {
        let now = env.now()
        guard FloatPeerPinFile.isValidAlias(alias) else { return .failure(.message("alias 는 영문·숫자·. _ - 32자야")) }
        guard !attempts.isLocked(FloatPeerAttemptBook.local, now: now) else { return .failure(.message("페어링 시도가 너무 많아서 1시간 잠겼어")) }
        guard identity != nil else { return .failure(.message("신원 키를 Keychain 에서 열지 못했어")) }
        guard let address = env.localAddress() else { return .failure(.message("Tailscale 이 꺼져 있어 (tailnet 주소가 없어)")) }
        let code = FloatPeerPairing.makeCode()
        invite = FloatPeerInvite(code: code, alias: alias, startedAt: now)
        let listening = ensureListener()
        changed()
        env.record("peer_invite", ["alias": alias, "expiresAt": FloatPeerProtocol.timestamp(now.addingTimeInterval(FloatPeerPairing.codeLifetime))])
        env.showOwnerScreen()
        // The code stays on the owner's screen only (ownerScreen()); the caller gets the status.
        var body: [String: Any] = [
            "alias": alias, "port": Int(pins.port), "listening": listening, "shownOnScreen": true,
            "expiresAt": FloatPeerProtocol.timestamp(now.addingTimeInterval(FloatPeerPairing.codeLifetime)),
            "protocol": FloatPeerProtocol.version, "renew": pins.pin(alias: alias) != nil,
            "next": "코드는 오너 화면(설정 ▸ 다른 플로텀)에만 떠. 오너가 상대 오너에게 주소·포트·코드를 따로(전화·직접) 전해. 상대가 참가하면 양쪽 오너 화면에 6자리 숫자가 뜨고, 오너가 화면에서 비교해 저장해",
        ]
        body["host"] = env.selfName() ?? address
        return .success(body)
    }

    /// pair1 → pair2 (or an error code). The code is single-use. Attempts and wrong codes count per remote
    /// address: 5 wrong codes lock that address out, 20 in all throw the invite away.
    func handlePair(_ object: [String: Any], remoteIP: String, nodeKey: String?) -> [String: Any] {
        let now = env.now()
        let source = FloatPeerAttemptBook.remote(remoteIP)
        guard (object["v"] as? NSNumber)?.intValue == FloatPeerProtocol.version else {
            return ["kind": "error", "code": "version", "v": FloatPeerProtocol.version]
        }
        guard var current = invite, !current.isExpired(now: now) else {
            invite = nil
            return ["kind": "error", "code": "no_invite"]
        }
        guard !attempts.isLocked(source, now: now) else { return ["kind": "error", "code": "locked"] }
        attempts.record(source, now: now)
        guard let pubB = (object["pub"] as? String).flatMap({ Data(base64Encoded: $0) }), pubB.count == 32,
              (try? Curve25519.Signing.PublicKey(rawRepresentation: pubB)) != nil,
              let nonceB = (object["nonce"] as? String).flatMap({ Data(base64Encoded: $0) }), nonceB.count == 16,
              let mac = (object["mac"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let port = (object["port"] as? NSNumber)?.intValue, (1...65_535).contains(port) else {
            return wrongCode(&current, source: source, now: now)
        }
        let key = FloatPeerPairing.key(code: current.code)
        guard FloatPeerPairing.validJoinerMAC(mac, key: key, pubB: pubB, nonceB: nonceB) else {
            return wrongCode(&current, source: source, now: now)
        }
        guard let me = identity, let nodeKey else { return ["kind": "error", "code": "node"] }
        let pubA = me.publicKey.rawRepresentation
        guard pubA != pubB else { return ["kind": "error", "code": "self"] }
        let nonceA = FloatPeerPairing.nonce()
        let sas = FloatPeerPairing.sas(pubA: pubA, pubB: pubB, nonceA: nonceA, nonceB: nonceB)
        invite = nil
        pending.removeAll { $0.alias.caseInsensitiveCompare(current.alias) == .orderedSame }
        pending.append(FloatPeerPending(alias: current.alias, publicKey: pubB, nodeKey: nodeKey, host: remoteIP, port: UInt16(port),
                                        sas: sas, expiresAt: now.addingTimeInterval(FloatPeerPairing.codeLifetime), proto: FloatPeerProtocol.version))
        changed()
        // The number is never in the event feed or a tool response: only the owner's screen shows it.
        env.record("peer_pair_pending", ["alias": current.alias])
        env.showOwnerScreen()
        return ["kind": "pair2", "v": FloatPeerProtocol.version, "pub": pubA.base64EncodedString(), "nonce": nonceA.base64EncodedString(),
                "port": Int(pins.port),
                "mac": FloatPeerPairing.inviterMAC(key: key, pubA: pubA, nonceA: nonceA, pubB: pubB, nonceB: nonceB).base64EncodedString()]
    }

    private func wrongCode(_ current: inout FloatPeerInvite, source: String, now: Date) -> [String: Any] {
        current.wrong += 1
        current.wrongBy[source, default: 0] += 1
        if current.wrongBy[source, default: 0] >= FloatPeerPairing.maxWrongCodes {
            attempts.lock(source, now: now)
            env.record("peer_pair_locked", ["alias": current.alias, "reason": "wrong_codes"])
        }
        if current.wrong >= FloatPeerPairing.maxWrongTotal {
            invite = nil
            ensureListener()
            env.record("peer_invite_discarded", ["alias": current.alias, "reason": "wrong_codes"])
        } else {
            invite = current
        }
        changed()
        return ["kind": "error", "code": "bad_code"]
    }

    // MARK: Pairing (joiner)

    func join(host: String, port: UInt16?, code: String, alias: String, completion: @escaping (Result<[String: Any], Failure>) -> Void) {
        let now = env.now()
        guard FloatPeerPinFile.isValidAlias(alias) else { return completion(.failure(.message("alias 는 영문·숫자·. _ - 32자야"))) }
        guard FloatPeerTailnet.isTailnetHost(host) else {
            return completion(.failure(.message("host 는 Tailscale 주소(100.64.0.0/10)나 MagicDNS 이름(*.ts.net)만 돼")))
        }
        guard FloatPeerPairing.isWellFormedCode(code) else { return completion(.failure(.message("코드는 8자야 (0·O·1·I·L 없음)"))) }
        guard !attempts.isLocked(FloatPeerAttemptBook.local, now: now) else {
            return completion(.failure(.message("페어링 시도가 너무 많아서 1시간 잠겼어")))
        }
        guard let me = identity else { return completion(.failure(.message("신원 키를 Keychain 에서 열지 못했어"))) }
        attempts.record(FloatPeerAttemptBook.local, now: now)
        let key = FloatPeerPairing.key(code: code)
        let pubB = me.publicKey.rawRepresentation
        let nonceB = FloatPeerPairing.nonce()
        let frame: [String: Any] = ["kind": "pair1", "v": FloatPeerProtocol.version, "pub": pubB.base64EncodedString(),
                                    "nonce": nonceB.base64EncodedString(), "port": Int(pins.port),
                                    "mac": FloatPeerPairing.joinerMAC(key: key, pubB: pubB, nonceB: nonceB).base64EncodedString()]
        guard var data = try? JSONSerialization.data(withJSONObject: frame) else { return completion(.failure(.message("요청을 만들지 못했어"))) }
        data.append(0x0A)
        let nodeBox = FloatPeerBox<String>()
        let whois = env.whois
        env.transport.exchange(host: host, port: port ?? FloatPeerProtocol.defaultPort, frame: data, verify: { ip in
            guard let node = whois(ip) else { return false }
            nodeBox.set(node)
            return true
        }) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                completion(self.finishJoin(result, alias: alias, key: key, pubB: pubB, nonceB: nonceB, nodeKey: nodeBox.get()))
            }
        }
    }

    private func finishJoin(_ result: Result<(reply: Data, remoteIP: String), FloatPeerNetError>, alias: String, key: SymmetricKey,
                            pubB: Data, nonceB: Data, nodeKey: String?) -> Result<[String: Any], Failure> {
        let now = env.now()
        guard case .success(let answer) = result else {
            if case .failure(.nodeMismatch) = result { return .failure(.message("상대 주소의 Tailscale 기기를 확인하지 못했어 (whois)")) }
            return .failure(.message("상대에 연결하지 못했어 (Tailscale·포트·상대 초대가 열려 있는지 확인)"))
        }
        guard let object = (try? JSONSerialization.jsonObject(with: answer.reply)) as? [String: Any] else {
            return .failure(.message("상대 응답 모양이 이상해"))
        }
        if object["kind"] as? String == "error" {
            switch object["code"] as? String {
            case "version": return .failure(.message("메신저 프로토콜 버전이 달라 (상대 v\((object["v"] as? NSNumber)?.intValue ?? 0), 나 v\(FloatPeerProtocol.version)). 같은 버전으로 올려"))
            case "bad_code": return .failure(.message("코드가 틀렸어"))
            case "no_invite": return .failure(.message("상대에 열린 초대가 없어 (만료됐거나 이미 썼어)"))
            case "locked": return .failure(.message("상대 쪽 페어링이 잠겨 있어 (1시간)"))
            default: return .failure(.message("상대가 페어링을 거절했어"))
            }
        }
        guard object["kind"] as? String == "pair2", (object["v"] as? NSNumber)?.intValue == FloatPeerProtocol.version,
              let pubA = (object["pub"] as? String).flatMap({ Data(base64Encoded: $0) }), pubA.count == 32,
              (try? Curve25519.Signing.PublicKey(rawRepresentation: pubA)) != nil,
              let nonceA = (object["nonce"] as? String).flatMap({ Data(base64Encoded: $0) }), nonceA.count == 16,
              let mac = (object["mac"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let port = (object["port"] as? NSNumber)?.intValue, (1...65_535).contains(port) else {
            return .failure(.message("상대 응답 모양이 이상해"))
        }
        // The other side must prove it knows the code too: otherwise someone else answered.
        guard FloatPeerPairing.validInviterMAC(mac, key: key, pubA: pubA, nonceA: nonceA, pubB: pubB, nonceB: nonceB) else {
            env.record("peer_pair_failed", ["alias": alias, "reason": "inviter_mac"])
            return .failure(.message("상대가 코드를 증명하지 못했어. 페어링하지 않았어"))
        }
        guard let nodeKey else { return .failure(.message("상대 Tailscale 기기를 확인하지 못했어")) }
        let sas = FloatPeerPairing.sas(pubA: pubA, pubB: pubB, nonceA: nonceA, nonceB: nonceB)
        pending.removeAll { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }
        pending.append(FloatPeerPending(alias: alias, publicKey: pubA, nodeKey: nodeKey, host: answer.remoteIP, port: UInt16(port),
                                        sas: sas, expiresAt: now.addingTimeInterval(FloatPeerPairing.codeLifetime), proto: FloatPeerProtocol.version))
        changed()
        env.record("peer_pair_pending", ["alias": alias])
        env.showOwnerScreen()
        // The number stays on the owner's screen only (ownerScreen()).
        return .success(["alias": alias, "pending": true, "shownOnScreen": true,
                         "next": "6자리 숫자는 오너 화면(설정 ▸ 다른 플로텀)에만 떠. 오너가 두 화면 숫자를 비교해 저장해야 페어링돼"])
    }

    // MARK: Pairing (both): the second check

    /// The one owner-approval entry point: the owner typed the other side's number on the owner screen
    /// (Settings ▸ 다른 플로텀). Never reached from a tool: peer_confirm can only open the owner screen or reject.
    /// Saves the pin only when the typed number equals this side's SAS. A wrong number throws the pairing away.
    func ownerConfirm(alias: String, sas typed: String, ownerReview: Bool) -> Result<[String: Any], Failure> {
        let now = env.now()
        guard let index = pending.firstIndex(where: { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }) else {
            return .failure(.message("\(alias) 로 기다리는 페어링이 없어"))
        }
        let candidate = pending[index]
        pending.remove(at: index)
        guard now < candidate.expiresAt else { changed(); return .failure(.message("10분이 지나서 페어링이 만료됐어. 다시 초대해")) }
        guard FloatPeerPairing.sasMatches(typed, candidate.sas) else {
            changed()
            env.record("peer_pair_failed", ["alias": alias, "reason": "sas_mismatch"])
            return .failure(.message("숫자가 달라. 중간에 누가 끼었을 수 있어서 페어링을 버렸어. 처음부터 다시 해"))
        }
        if let existing = pins.pin(id: candidate.peerID), existing.alias.caseInsensitiveCompare(alias) != .orderedSame {
            changed()
            return .failure(.message("그 상대는 이미 \(existing.alias) 로 페어링돼 있어"))
        }
        // Same alias, different key: a pinned key is never re-learned. Remove the old pairing first.
        if let existing = pins.pin(alias: alias), existing.id != candidate.peerID {
            changed()
            env.record("peer_pair_failed", ["alias": alias, "reason": "key_changed"])
            return .failure(.message("\(alias) 의 키가 바뀌었어. 바뀐 키는 받지 않아. 정말 새 기기면 peer_remove 뒤 다시 페어링해"))
        }
        let renewing = pins.pin(id: candidate.peerID) != nil
        var pin = candidate.pin(now: now)
        pin.ownerReview = ownerReview || (pins.pin(id: pin.id)?.ownerReview ?? false)
        pins.peers.removeAll { $0.id == pin.id }
        pins.peers.append(pin)
        // A renewal keeps the counters (old frames stay replays). A fresh pin starts the peer's sequence anew;
        // my own sequence never goes back.
        if !renewing { ledger.lastSeq[pin.id] = nil }
        save()
        ensureListener()
        changed()
        env.record("peer_paired", ["alias": pin.alias, "peer": pin.id, "expiresAt": FloatPeerProtocol.timestamp(pin.expiresAt)])
        return .success(["alias": pin.alias, "peer": pin.id, "expiresAt": FloatPeerProtocol.timestamp(pin.expiresAt),
                         "ownerReview": pin.ownerReview, "renewed": renewing])
    }

    /// Drops a pending pairing (the controller may say no; it can never say yes). False when none is waiting.
    @discardableResult
    func reject(alias: String) -> Bool {
        let before = pending.count
        pending.removeAll { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }
        guard pending.count != before else { return false }
        changed()
        env.record("peer_pair_failed", ["alias": alias, "reason": "rejected"])
        return true
    }

    /// Brings up the owner's screen (no secret leaves it).
    func showOwnerScreen() { env.showOwnerScreen() }

    /// What only the owner's screen shows: the open invite's code and each pending pairing's number.
    /// Never put this into a tool response, an event or a log.
    struct OwnerScreen: Equatable {
        struct Invite: Equatable { let alias: String; let host: String; let port: Int; let code: String; let expiresAt: Date }
        /// `host` and `shortID` are display-sanitized (FloatPeerDisplay).
        struct Pending: Equatable { let alias: String; let sas: String; let expiresAt: Date; var host = ""; var shortID = "" }
        var invite: Invite?
        var pending: [Pending]
    }

    func ownerScreen() -> OwnerScreen {
        let now = env.now()
        var screen = OwnerScreen(invite: nil, pending: pending.filter { now < $0.expiresAt }
            .map { OwnerScreen.Pending(alias: $0.alias, sas: $0.sas, expiresAt: $0.expiresAt,
                                       host: FloatPeerDisplay.host($0.host), shortID: FloatPeerDisplay.shortID($0.peerID)) })
        if let invite, !invite.isExpired(now: now) {
            screen.invite = OwnerScreen.Invite(alias: invite.alias, host: env.selfName() ?? env.localAddress() ?? "",
                                               port: Int(pins.port), code: invite.code, expiresAt: invite.expiresAt)
        }
        return screen
    }

    // MARK: Remove / revoke

    /// Removes the pin now (this side stops at once) and tells the other side with a signed revoke.
    /// `resetIdentity` (alias "*") also replaces this install's key, so every pairing ends.
    func remove(alias: String, resetIdentity: Bool, completion: @escaping (Result<[String: Any], Failure>) -> Void) {
        let targets: [FloatPeerPin]
        if alias == "*" {
            targets = pins.peers
        } else if let pin = pins.pin(alias: alias) {
            targets = [pin]
        } else {
            return completion(.failure(.message("\(alias) 는 페어링 목록에 없어")))
        }
        if resetIdentity, alias != "*" { return completion(.failure(.message("resetIdentity 는 alias \"*\" 와 같이 써"))) }
        let now = env.now()
        var frames: [(FloatPeerPin, Data)] = []
        if let me = identity {
            for pin in targets {
                let seq = (ledger.mySeq[pin.id] ?? 0) + 1
                ledger.mySeq[pin.id] = seq
                let message = FloatPeerMessage(id: UUID().uuidString.lowercased(), from: me.peerID, seq: seq,
                                               ts: FloatPeerProtocol.timestamp(now), type: .revoke).signed(with: me.privateKey, to: pin.id)
                if let frame = message.frame() { frames.append((pin, frame)) }
            }
        }
        let ids = Set(targets.map(\.id))
        pins.peers.removeAll { ids.contains($0.id) }
        ledger.outbox.removeAll { ids.contains($0.peer) }
        for id in ids { ledger.lastSeq[id] = nil }
        if resetIdentity {
            identityCache = env.resetIdentity()
            env.record("peer_identity_reset", [:])
        }
        save()
        ensureListener()
        changed()
        for pin in targets { env.record("peer_removed", ["alias": pin.alias, "peer": pin.id]) }
        guard !frames.isEmpty else {
            return completion(.success(["removed": targets.map(\.alias), "told": [String](), "identityReset": resetIdentity]))
        }
        let group = DispatchGroup()
        let told = FloatPeerBox<[String]>()
        told.set([])
        let whois = env.whois
        for (pin, frame) in frames {
            group.enter()
            env.transport.exchange(host: pin.host, port: pin.port, frame: frame, verify: { whois($0) == pin.nodeKey }) { result in
                if case .success(let answer) = result,
                   ((try? JSONSerialization.jsonObject(with: answer.reply)) as? [String: Any])?["kind"] as? String == "ack" {
                    told.update { $0.append(pin.alias) }
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            completion(.success(["removed": targets.map(\.alias), "told": told.get() ?? [], "identityReset": resetIdentity,
                                 "note": "상대가 꺼져 있어서 못 알렸어도 이쪽 핀은 지워졌어. 상대가 보내는 건 모두 거절돼"]))
        }
    }

    // MARK: Sending

    /// Builds, checks (2 then 1) and queues one message. Nothing is queued or sent when a check blocks it.
    func compose(alias: String, type: FloatPeerKind, title: String?, body: String?, ref: String?, state: String?, reason: String?,
                 completion: @escaping (Result<[String: Any], Failure>) -> Void) {
        let now = env.now()
        guard type != .revoke else { return completion(.failure(.message("revoke 는 peer_remove 로"))) }
        guard let pin = pins.pin(alias: alias) else { return completion(.failure(.message("\(alias) 는 페어링 목록에 없어 (peers_list)"))) }
        guard !pin.isExpired(now: now) else { return completion(.failure(.message("\(pin.alias) 페어링이 만료됐어 (90일). 다시 페어링해"))) }
        guard let me = identity else { return completion(.failure(.message("신원 키를 Keychain 에서 열지 못했어"))) }
        let draft = FloatPeerMessage(id: UUID().uuidString.lowercased(), from: me.peerID, seq: 1, ts: FloatPeerProtocol.timestamp(now),
                                     type: type, ref: ref, title: title, body: body, state: state, reason: reason).signed(with: me.privateKey, to: pin.id)
        if let rule = FloatPeerGuard.check(draft.object, denylist: env.denylist()) {
            blocked(direction: "out", rule: rule, check: 2, chars: draft.characterCount, alias: pin.alias)
            return completion(.failure(.message("검사 2에서 막혀서 안 보냈어 (\(rule))")))
        }
        let secrets = env.secrets()
        let hubFrom = FloatHubLog.controllerName()
        env.checkOne(draft.texts, secrets) { [weak self] rule in
            guard let self else { return }
            if let rule {
                self.blocked(direction: "out", rule: rule, check: 1, chars: draft.characterCount, alias: pin.alias)
                return completion(.failure(.message("검사 1에서 막혀서 안 보냈어 (\(rule))")))
            }
            guard self.pins.pin(id: pin.id) != nil else { return completion(.failure(.message("그 사이 페어링이 지워졌어"))) }
            self.enqueue(draft, pin: pin, now: self.env.now())
            let filled = secrets.filter { !$0.isEmpty }
            let texts = draft.texts.filter { !$0.isEmpty }
            self.env.hub.record(from: hubFrom, to: "peer:" + pin.alias,
                                text: texts.isEmpty ? [type.rawValue, state, reason].compactMap { $0 }.joined(separator: " ") : texts.joined(separator: "\n"),
                                via: .peer, scrub: { filled.isEmpty ? $0 : FloatSecretSource.scrub($0, secrets: filled) })
            completion(.success(["id": draft.id, "peer": pin.alias, "type": type.rawValue, "delivery": "queued",
                                 "note": "상대가 꺼져 있으면 72시간 동안 다시 보내. peer_inbox 의 sent 에서 상태를 봐"]))
            self.deliverDue()
        }
    }

    private func enqueue(_ message: FloatPeerMessage, pin: FloatPeerPin, now: Date) {
        let seq = (ledger.mySeq[pin.id] ?? 0) + 1
        ledger.mySeq[pin.id] = seq
        ledger.outbox.append(FloatPeerOutItem(id: message.id, peer: pin.id, seq: seq, type: message.type.rawValue, ref: message.ref,
                                              title: message.title, body: message.body, state: message.state, reason: message.reason,
                                              createdAt: now, nextAt: now))
        ledger.sent.append(FloatPeerSentRecord(id: message.id, peer: pin.id, alias: pin.alias, type: message.type.rawValue, ref: message.ref,
                                               title: message.title, delivery: "queued", createdAt: now, updatedAt: now))
        save()
        changed()
    }

    /// The controller's answer to a received request (reply, status or decline). Same two checks.
    func reply(to id: String, type: FloatPeerKind, body: String?, state: String?, reason: String?,
               completion: @escaping (Result<[String: Any], Failure>) -> Void) {
        guard [.reply, .status, .decline].contains(type) else { return completion(.failure(.message("type 은 reply·status·decline 이야"))) }
        guard let index = ledger.inbox.firstIndex(where: { $0.id == id && $0.type == FloatPeerKind.request.rawValue }) else {
            return completion(.failure(.message("받은 요청 중에 그 id 가 없어 (peer_inbox)")))
        }
        let item = ledger.inbox[index]
        guard let pin = pins.pin(id: item.peer) else { return completion(.failure(.message("그 상대와의 페어링이 없어"))) }
        compose(alias: pin.alias, type: type, title: nil, body: body, ref: id, state: state, reason: reason) { [weak self] result in
            if case .success = result, let self, let at = self.ledger.inbox.firstIndex(where: { $0.id == id }) {
                if type != .status || state == FloatPeerState.done.rawValue { self.ledger.inbox[at].answered = true }
                self.save()
            }
            completion(result)
        }
    }

    // MARK: Delivery

    func deliverDue() {
        let now = env.now()
        guard !ledger.outbox.isEmpty, let me = identity else { return }
        let peers = Set(ledger.outbox.map(\.peer))
        for peerID in peers where !delivering.contains(peerID) {
            guard let pin = pins.pin(id: peerID),
                  let item = ledger.outbox.filter({ $0.peer == peerID }).min(by: { $0.seq < $1.seq }),
                  item.nextAt <= now else { continue }
            let message = FloatPeerMessage(id: item.id, from: me.peerID, seq: item.seq, ts: FloatPeerProtocol.timestamp(now),
                                           type: FloatPeerKind(rawValue: item.type) ?? .request, ref: item.ref, title: item.title,
                                           body: item.body, state: item.state, reason: item.reason).signed(with: me.privateKey, to: pin.id)
            guard let frame = message.frame() else {
                finish(item, delivery: "failed", failure: "too_large")
                continue
            }
            delivering.insert(peerID)
            let whois = env.whois
            env.transport.exchange(host: pin.host, port: pin.port, frame: frame, verify: { whois($0) == pin.nodeKey }) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.delivering.remove(peerID)
                    let again = self.delivered(item, result: result)
                    if again { self.deliverDue() }
                }
            }
        }
    }

    /// Applies one delivery answer. True when the next queued message of that peer may go now.
    private func delivered(_ item: FloatPeerOutItem, result: Result<(reply: Data, remoteIP: String), FloatPeerNetError>) -> Bool {
        let now = env.now()
        guard ledger.outbox.contains(where: { $0.id == item.id }) else { return false }
        let object: [String: Any]?
        if case .success(let answer) = result {
            object = (try? JSONSerialization.jsonObject(with: answer.reply)) as? [String: Any]
        } else {
            object = nil
        }
        switch (object?["kind"] as? String, object?["code"] as? String) {
        case ("ack", _):
            finish(item, delivery: "delivered", failure: nil)
            return true
        case ("nack", "version"):
            finish(item, delivery: "failed", failure: "protocol_mismatch")
            return true
        case ("nack", "unknown_peer"), ("nack", "expired"), ("nack", "bad_sig"), ("nack", "node"), ("nack", "replay"):
            finish(item, delivery: "failed", failure: object?["code"] as? String)
            return true
        default:
            // Offline, busy or rate-limited: try again later, doubling the wait up to 30 minutes.
            guard let index = ledger.outbox.firstIndex(where: { $0.id == item.id }) else { return false }
            ledger.outbox[index].attempts += 1
            let wait = min(FloatPeerProtocol.retryFirst * pow(2, Double(ledger.outbox[index].attempts - 1)), FloatPeerProtocol.retryCap)
            ledger.outbox[index].nextAt = now.addingTimeInterval(wait)
            save()
            return false
        }
    }

    private func finish(_ item: FloatPeerOutItem, delivery: String, failure: String?) {
        let now = env.now()
        ledger.outbox.removeAll { $0.id == item.id }
        if let index = ledger.sent.firstIndex(where: { $0.id == item.id }) {
            ledger.sent[index].delivery = delivery
            ledger.sent[index].failure = failure
            ledger.sent[index].updatedAt = now
        }
        save()
        changed()
        let alias = pins.pin(id: item.peer)?.alias ?? item.peer
        if delivery == "delivered" {
            env.record("peer_delivered", ["peer": alias, "id": item.id, "type": item.type])
        } else {
            env.record("peer_send_failed", ["peer": alias, "id": item.id, "type": item.type, "reason": failure ?? delivery])
        }
    }

    /// Messages older than 72 hours (or for a pairing that expired or vanished) stop retrying: "전달 실패".
    private func expireOutbox(now: Date) {
        for item in ledger.outbox {
            if now.timeIntervalSince(item.createdAt) >= FloatPeerProtocol.queueLifetime {
                finish(item, delivery: "expired", failure: "72h")
            } else if let pin = pins.pin(id: item.peer), pin.isExpired(now: now) {
                finish(item, delivery: "failed", failure: "pair_expired")
            } else if pins.pin(id: item.peer) == nil {
                finish(item, delivery: "failed", failure: "unpaired")
            }
        }
    }

    private func warnExpiring(now: Date) {
        for pin in pins.peers where pin.expiresAt.timeIntervalSince(now) <= FloatPeerProtocol.expiryWarning {
            if let last = ledger.warned[pin.id], now.timeIntervalSince(last) < 86_400 { continue }
            ledger.warned[pin.id] = now
            let days = max(0, Int(ceil(pin.expiresAt.timeIntervalSince(now) / 86_400)))
            env.record(pin.isExpired(now: now) ? "peer_expired" : "peer_expiring", ["alias": pin.alias, "daysLeft": days])
        }
    }

    // MARK: Receiving

    /// A line from the listener. whois (a process) runs off the main thread first, but only for a frame that
    /// could be let in; everything else is answered at once. Everything after whois happens here.
    func receive(frame: Data, remoteIP: String, reply: @escaping (Data) -> Void) {
        guard needsWhois(frame, remoteIP: remoteIP) else {
            return process(frame: frame, remoteIP: remoteIP, nodeKey: nil) { reply(Self.answer($0)) }
        }
        let whois = env.whois
        env.background {
            let nodeKey = whois(remoteIP)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return reply(Self.answer(["kind": "nack", "code": "closed"])) }
                self.process(frame: frame, remoteIP: remoteIP, nodeKey: nodeKey) { reply(Self.answer($0)) }
            }
        }
    }

    /// True for a pair1 frame while an invite is open and its address is not locked out, or a frame of this
    /// protocol version from a pinned, unexpired peer. Anything else is refused without running whois.
    func needsWhois(_ frame: Data, remoteIP: String) -> Bool {
        let now = env.now()
        guard frame.count <= FloatPeerProtocol.maxFrame,
              let object = (try? JSONSerialization.jsonObject(with: frame)) as? [String: Any] else { return false }
        if object["kind"] as? String == "pair1" {
            guard let invite, !invite.isExpired(now: now) else { return false }
            return !attempts.isLocked(FloatPeerAttemptBook.remote(remoteIP), now: now)
        }
        guard (object["v"] as? NSNumber)?.intValue == FloatPeerProtocol.version, let from = object["from"] as? String,
              let pin = pins.pin(id: from) else { return false }
        return !pin.isExpired(now: now)
    }

    static func answer(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    private func nack(_ code: String) -> [String: Any] {
        ["kind": "nack", "code": code, "v": FloatPeerProtocol.version]
    }

    /// Order: frame shape → version → pin → node key → signature → time window → sequence → limits → check 2 → check 1.
    /// Nothing from the body reaches disk before both checks pass.
    func process(frame: Data, remoteIP: String, nodeKey: String?, answer: @escaping ([String: Any]) -> Void) {
        let now = env.now()
        guard frame.count <= FloatPeerProtocol.maxFrame,
              let object = (try? JSONSerialization.jsonObject(with: frame)) as? [String: Any] else { return answer(nack("bad_frame")) }
        if object["kind"] as? String == "pair1" { return answer(handlePair(object, remoteIP: remoteIP, nodeKey: nodeKey)) }
        guard (object["v"] as? NSNumber)?.intValue == FloatPeerProtocol.version else { return answer(nack("version")) }
        guard let from = object["from"] as? String, let pin = pins.pin(id: from), let publicKey = pin.key else {
            return answer(nack("unknown_peer"))
        }
        guard !pin.isExpired(now: now) else { return answer(nack("expired")) }
        guard let nodeKey, nodeKey == pin.nodeKey else {
            env.record("peer_rejected", ["alias": pin.alias, "reason": "node"])
            return answer(nack("node"))
        }
        // The signature names this install as the recipient: a frame signed for another peer never verifies here.
        guard let me = identity, let message = FloatPeerMessage(object: object), message.verify(publicKey: publicKey, to: me.peerID) else {
            env.record("peer_rejected", ["alias": pin.alias, "reason": "bad_sig"])
            return answer(nack("bad_sig"))
        }
        guard let ts = FloatPeerProtocol.parseTimestamp(message.ts), abs(ts.timeIntervalSince(now)) <= FloatPeerProtocol.clockSkew else {
            env.record("peer_rejected", ["alias": pin.alias, "reason": "stale"])
            return answer(nack("stale"))
        }
        // An id already handled is answered as delivered and never handled twice.
        if ledger.seen[message.id] != nil { return answer(["kind": "ack", "id": message.id, "dup": true]) }
        let last = ledger.lastSeq[pin.id] ?? 0
        guard message.seq > last else {
            env.record("peer_rejected", ["alias": pin.alias, "reason": "replay"])
            return answer(nack("replay"))
        }
        guard !receiving.contains(pin.id) else { return answer(nack("busy_retry")) }
        if message.type == .revoke {
            guard FloatPeerGuard.schemaRule(object) == nil else { return answer(nack("bad_frame")) }
            pins.peers.removeAll { $0.id == pin.id }
            ledger.outbox.removeAll { $0.peer == pin.id }
            ledger.lastSeq[pin.id] = nil
            save()
            ensureListener()
            changed()
            env.record("peer_revoked", ["alias": pin.alias, "peer": pin.id])
            return answer(["kind": "ack", "id": message.id])
        }
        let stamps = (ledger.received[pin.id] ?? []).filter { now.timeIntervalSince($0) < 86_400 }
        if stamps.filter({ now.timeIntervalSince($0) < 3600 }).count >= FloatPeerProtocol.hourlyLimit || stamps.count >= FloatPeerProtocol.dailyLimit {
            env.record("peer_rate_limited", ["alias": pin.alias])
            return answer(nack("rate"))
        }
        ledger.received[pin.id] = stamps + [now]
        if let rule = FloatPeerGuard.check(object, denylist: env.denylist()) {
            return answer(blockedIncoming(message, pin: pin, rule: rule, check: 2))
        }
        receiving.insert(pin.id)
        let secrets = env.secrets()
        env.checkOne(message.texts, secrets) { [weak self] rule in
            let finish = { [weak self] in
                guard let self else { return answer(["kind": "nack", "code": "closed"]) }
                self.receiving.remove(pin.id)
                guard self.pins.pin(id: pin.id) != nil else { return answer(self.nack("unknown_peer")) }
                if let rule { return answer(self.blockedIncoming(message, pin: pin, rule: rule, check: 1)) }
                self.recordIncoming(message, pin: pin, secrets: secrets)
                answer(self.accept(message, pin: pin))
            }
            if Thread.isMainThread {
                finish()
            } else {
                DispatchQueue.main.async(execute: DispatchWorkItem(block: finish))
            }
        }
    }

    /// A message that passed both checks gets one hub line, through the hub log's own append (same queue,
    /// same open rules). `from` is our own alias for the peer, never a name the peer sent; title and body are masked
    /// as for a sent line. A refused message never gets here.
    private func recordIncoming(_ message: FloatPeerMessage, pin: FloatPeerPin, secrets: [String]) {
        let filled = secrets.filter { !$0.isEmpty }
        let texts = message.texts.filter { !$0.isEmpty }
        env.hub.record(from: "peer:" + pin.alias, to: env.controllerName(),
                       text: texts.isEmpty ? [message.type.rawValue, message.state, message.reason].compactMap { $0 }.joined(separator: " ")
                           : texts.joined(separator: "\n"),
                       via: .peer, incomingPeer: true,
                       scrub: { filled.isEmpty ? $0 : FloatSecretSource.scrub($0, secrets: filled) })
    }

    /// The sender learns only `decline(blocked_by_check)` (requests only), never which rule. The text is dropped.
    private func blockedIncoming(_ message: FloatPeerMessage, pin: FloatPeerPin, rule: String, check: Int) -> [String: Any] {
        let now = env.now()
        ledger.lastSeq[pin.id] = message.seq
        ledger.seen[message.id] = now
        blocked(direction: "in", rule: rule, check: check, chars: message.characterCount, alias: pin.alias)
        if message.type == .request {
            autoDecline(message, pin: pin, reason: .blockedByCheck)
        }
        save()
        return ["kind": "ack", "id": message.id]
    }

    private func autoDecline(_ message: FloatPeerMessage, pin: FloatPeerPin, reason: FloatPeerDeclineReason) {
        guard let me = identity else { return }
        let decline = FloatPeerMessage(id: UUID().uuidString.lowercased(), from: me.peerID, seq: 1, ts: FloatPeerProtocol.timestamp(env.now()),
                                       type: .decline, ref: message.id, reason: reason.rawValue)
        enqueue(decline, pin: pin, now: env.now())
        DispatchQueue.main.async { [weak self] in self?.deliverDue() }
    }

    private func accept(_ message: FloatPeerMessage, pin: FloatPeerPin) -> [String: Any] {
        let now = env.now()
        ledger.lastSeq[pin.id] = message.seq
        ledger.seen[message.id] = now
        switch message.type {
        case .request:
            if openRequests(from: pin.id) >= FloatPeerProtocol.openLimit {
                env.record("peer_busy", ["alias": pin.alias, "id": message.id])
                autoDecline(message, pin: pin, reason: .busy)
                save()
                return ["kind": "ack", "id": message.id]
            }
            var item = FloatPeerInItem(id: message.id, peer: pin.id, alias: pin.alias, type: message.type.rawValue, ref: nil,
                                       title: message.title, body: message.body, receivedAt: now)
            item.todoID = addTodo(for: message, pin: pin, now: now)
            ledger.inbox.append(item)
            env.record("peer_request", ["alias": pin.alias, "id": message.id, "chars": message.characterCount, "todo": item.todoID ?? NSNull()])
        case .reply, .status, .decline:
            // Only answers to a request this install sent to this peer count. They never close a local to-do.
            guard let ref = message.ref,
                  let index = ledger.sent.firstIndex(where: { $0.id == ref && $0.peer == pin.id && $0.type == FloatPeerKind.request.rawValue }) else {
                env.record("peer_reply_unmatched", ["alias": pin.alias, "id": message.id])
                save()
                return ["kind": "ack", "id": message.id]
            }
            if message.type == .status { ledger.sent[index].remoteState = message.state }
            if message.type == .decline { ledger.sent[index].remoteReason = message.reason; ledger.sent[index].remoteState = "declined" }
            if message.type == .reply { ledger.sent[index].remoteState = ledger.sent[index].remoteState ?? "replied" }
            ledger.sent[index].replies.append(message.id)
            ledger.sent[index].updatedAt = now
            ledger.inbox.append(FloatPeerInItem(id: message.id, peer: pin.id, alias: pin.alias, type: message.type.rawValue, ref: ref,
                                                title: message.title, body: message.body, state: message.state, reason: message.reason,
                                                receivedAt: now, answered: true))
            env.record("peer_\(message.type.rawValue)", ["alias": pin.alias, "id": message.id, "ref": ref, "chars": message.characterCount])
        case .revoke:
            break
        }
        save()
        changed()
        return ["kind": "ack", "id": message.id]
    }

    private func openRequests(from peerID: String) -> Int {
        ledger.inbox.filter { item in
            guard item.peer == peerID, item.type == FloatPeerKind.request.rawValue, !item.answered else { return false }
            guard let todoID = item.todoID, let todo = env.todos.todo(id: todoID) else { return item.todoID == nil }
            return todo.status != .done
        }.count
    }

    /// A received request becomes a local to-do only: actor `peer`, source `peer:<alias>`, held by the controller
    /// (or the owner for an ownerReview peer). Never delivered into a pane (FloatTodoDelivery skips peer to-dos).
    private func addTodo(for message: FloatPeerMessage, pin: FloatPeerPin, now: Date) -> String? {
        // The peer's title is data: a fixed untrusted head, then the text escaped like peer_inbox shows it.
        let title = FloatPeerWrap.todoTitle(alias: pin.alias, title: message.title ?? "")
        let todo = FloatTodoRules.make(title: title, detail: Self.todoDetail(message, alias: pin.alias),
                                       assignee: pin.ownerReview ? .owner : .controller, source: "peer:\(pin.alias)", by: .peer, now: now)
        guard env.todos.add(todo) else { return nil }
        FloatTodoTools.recordEvents(old: nil, new: todo, by: .peer, live: [], now: now)
        return todo.id
    }

    static func todoDetail(_ message: FloatPeerMessage, alias: String) -> String {
        let tail = "\n할지 말지 정해서 peer_reply(id: \"\(message.id)\", type: reply|status|decline) 로 답해."
        var body = message.body ?? ""
        while true {
            let wrapped = FloatPeerWrap.message(alias: alias, id: message.id, type: message.type.rawValue, ref: nil, state: nil, reason: nil,
                                                title: nil, body: body)
            let detail = FloatPeerWrap.notice + "\n" + wrapped + tail
            if detail.count <= FloatTodoRules.maxDetail || body.isEmpty { return String(detail.prefix(FloatTodoRules.maxDetail)) }
            body = String(body.prefix(max(0, body.count - 100))) + "…(peer_inbox 로 전체)"
        }
    }

    // MARK: Output

    private func blocked(direction: String, rule: String, check: Int, chars: Int, alias: String) {
        env.record("peer_blocked", ["direction": direction, "rule": rule, "check": check, "chars": chars, "alias": alias])
    }

    func peersList() -> [String: Any] {
        let now = env.now()
        let rows = pins.peers.map { pin -> [String: Any] in
            ["alias": pin.alias, "peer": pin.id, "host": pin.host, "port": Int(pin.port), "protocol": pin.proto,
             "pairedAt": FloatPeerProtocol.timestamp(pin.pairedAt), "expiresAt": FloatPeerProtocol.timestamp(pin.expiresAt),
             "daysLeft": max(0, Int(ceil(pin.expiresAt.timeIntervalSince(now) / 86_400))), "expired": pin.isExpired(now: now),
             "ownerReview": pin.ownerReview, "queued": ledger.outbox.filter { $0.peer == pin.id }.count]
        }
        var body: [String: Any] = ["peers": rows, "me": identity?.peerID ?? NSNull(), "port": Int(pins.port),
                                   "protocol": FloatPeerProtocol.version, "listening": listener?.isRunning == true,
                                   "pending": pending.map { ["alias": $0.alias, "expiresAt": FloatPeerProtocol.timestamp($0.expiresAt),
                                                             "shownOnScreen": true] }]
        if let invite, !invite.isExpired(now: now) {
            body["invite"] = ["alias": invite.alias, "expiresAt": FloatPeerProtocol.timestamp(invite.expiresAt)]
        }
        if env.localAddress() == nil { body["warning"] = "Tailscale 이 꺼져 있어서 메신저가 쉬고 있어" }
        return body
    }

    /// Received messages as fixed notice + escaped, tagged data, newest last; plus what this install sent.
    func inboxText(peer: String?, all: Bool, limit: Int) -> String {
        let pinID = peer.flatMap { pins.pin(alias: $0)?.id ?? $0 }
        let items = ledger.inbox.filter { pinID == nil || $0.peer == pinID }.filter { all || !$0.answered }
        let shown = items.suffix(max(1, min(limit, 100)))
        var lines = [FloatPeerWrap.notice]
        if shown.isEmpty { lines.append("(받은 메시지 없음)") }
        for item in shown {
            lines.append(FloatPeerWrap.message(alias: item.alias, id: item.id, type: item.type, ref: item.ref, state: item.state,
                                               reason: item.reason, title: item.title, body: item.body))
        }
        let sent = ledger.sent.filter { pinID == nil || $0.peer == pinID }.suffix(20).map { record -> [String: Any] in
            ["id": record.id, "peer": record.alias, "type": record.type, "delivery": record.delivery, "failure": record.failure ?? NSNull(),
             "remoteState": record.remoteState ?? NSNull(), "remoteReason": record.remoteReason ?? NSNull(), "replies": record.replies]
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["sent": sent], options: [.sortedKeys])) ?? Data()
        lines.append("[내가 보낸 것] " + String(decoding: data, as: UTF8.self))
        return lines.joined(separator: "\n")
    }

    private func save() {
        do {
            try ledger.save(env.ledgerFile)
            try pins.save(env.pinsFile)
        } catch {
            Self.logger.error("peer state not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func changed() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}

/// A small locked box for values handed across queues.
final class FloatPeerBox<Value> {
    private let lock = NSLock()
    private var value: Value?

    func set(_ next: Value) { lock.lock(); value = next; lock.unlock() }
    func get() -> Value? { lock.lock(); defer { lock.unlock() }; return value }
    func update(_ change: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        if var current = value {
            change(&current)
            value = current
        }
    }
}
