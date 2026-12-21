import CryptoKit
import Foundation
import OSLog

// MARK: Devices file (~/.config/floaterm/mobile-devices.json, mode 600)

/// One paired phone. Its three public keys and its Tailscale node key are pinned at pairing.
struct FloatMobileDevice: Codable, Equatable {
    var id: String
    var name: String
    /// P-256 X9.63, base64: the everyday signing key and the Face ID-bound one.
    var sign: String
    var bio: String
    /// X25519 raw, base64.
    var kx: String
    var nodeKey: String
    var pairedAt: Date
    var expiresAt: Date

    var id8: String { String(id.prefix(8)) }
    var signKey: P256.Signing.PublicKey? { Data(base64Encoded: sign).flatMap(FloatMobileProtocol.p256Key) }
    var bioKey: P256.Signing.PublicKey? { Data(base64Encoded: bio).flatMap(FloatMobileProtocol.p256Key) }
    var kxKey: Curve25519.KeyAgreement.PublicKey? { Data(base64Encoded: kx).flatMap(FloatMobileProtocol.x25519Key) }
    func isExpired(now: Date) -> Bool { now >= expiresAt }
}

struct FloatMobileDeviceFile: Codable, Equatable {
    var port: UInt16 = FloatMobileProtocol.defaultPort
    var devices: [FloatMobileDevice] = []

    static func load(_ url: URL) -> FloatMobileDeviceFile {
        loadChecked(url) ?? .init()
    }

    /// The file as read, or nil when it could not be read or decoded (missing included): callers that act on
    /// "which devices exist" must not take a failed read for an empty list.
    static func loadChecked(_ url: URL) -> FloatMobileDeviceFile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(FloatMobileDeviceFile.self, from: data)
    }

    func save(_ url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FloatPeerFiles.writePrivate(try encoder.encode(self), to: url)
    }
}

enum FloatMobilePaths {
    static var devicesFile: URL { FloatPeerPaths.configDirectory.appendingPathComponent("mobile-devices.json") }
}

/// The Mac's static X25519 key for the session handshake, in a self-only login Keychain item.
enum FloatMobileMacKey {
    static var keychainService: String { (Bundle.main.bundleIdentifier ?? "do.float.term") + ".mobile-kx" }

    static func store() -> FloatSecretStore {
        FloatKeychainSecretStore(service: keychainService, account: "x25519", label: "Floaterm mobile key")
    }

    static func loadOrCreate(store: FloatSecretStore = store()) -> Curve25519.KeyAgreement.PrivateKey? {
        switch store.trustedRead() {
        case .found(let data):
            return try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data)
        case .missing:
            let key = Curve25519.KeyAgreement.PrivateKey()
            guard store.replace(with: key.rawRepresentation) == .added else { return nil }
            return key
        case .failed:
            return nil
        }
    }
}

// MARK: Environment

struct FloatMobileEnvironment {
    var devicesFile: URL
    var macKey: () -> Curve25519.KeyAgreement.PrivateKey?
    /// Tailscale node key behind a tailnet address. Blocks.
    var whois: (String) -> String?
    /// The node behind a tailnet address (key, name, OS) for pair/start. Blocks. nil = unknown, refused.
    var whoisNode: (String) -> FloatTailnetNode? = { _ in nil }
    var now: () -> Date
    var record: (_ type: String, _ fields: [String: Any]) -> Void
    var localAddress: () -> String?
    var selfName: () -> String?
    var macName: () -> String
    /// `panes_list` rows. Called from a connection thread; the live one hops to the main thread.
    var panes: () -> [[String: Any]]
    /// Raw text of a pane (`visible` = the screen, `tail` = screen with scrollback), nil for an unknown pane.
    /// Called from a connection thread; the live one hops to the main thread.
    var paneText: (_ paneID: String, _ scope: FloatMobileText.Scope) -> String? = { _, _ in nil }
    /// The secret registry scrub (values filled into browsers). FloatRedact runs after it.
    var scrub: (String) -> String = { $0 }
    /// A page of the event feed from a byte cursor, and the feed's current end.
    var events: (_ cursor: UInt64, _ limit: Int) -> FloatEventLog.Page = { cursor, _ in .init(lines: [], next: cursor, rotated: false) }
    var eventsEnd: () -> UInt64 = { 0 }
    /// Every address of this Mac (all interfaces, loopback, tailnet). pair/start refuses a "phone" at one of them.
    var selfAddresses: () -> [String] = { [] }
    /// This Mac's own Tailscale node key (blocks; called from a connection thread), nil when unknown.
    var selfNodeKey: () -> String? = { nil }
    var makeCode: () -> String = { FloatPeerPairing.makeCode() }
    var makeEphemeral: () -> Curve25519.KeyAgreement.PrivateKey = { Curve25519.KeyAgreement.PrivateKey() }
    var random: (Int) -> Data = { FloatMobileProtocol.random($0) }
    /// The phone chat (§10.8) and decision cards; nil answers `unavailable`. The live one reads
    /// `mobile-chat.json` once, when the server starts.
    var chat: FloatMobileChat? = nil
    /// Owner-hand request cards (§10.9). The live server uses the app-wide registry.
    var asks = FloatMobileAsks()
    /// The controller's avatar generations; nil = none.
    var avatars: FloatAvatarStore? = nil
    /// Practice records per session role (read only from the phone); nil = none.
    var practice: FloatPracticeStore? = nil
    /// Pane commands (§10.4–10.6): the Mac's own tools with their own gates. Called from a connection thread.
    var sendText: (_ paneID: String, _ text: String) -> FloatMobileCommandOutcome = { _, _ in .notFound }
    var answerPrompt: (_ paneID: String, _ hash: String, _ choice: Int) -> FloatMobileCommandOutcome = { _, _, _ in .notFound }
    var resume: (_ paneID: String) -> FloatMobileCommandOutcome = { _ in .notFound }
    var switchAccount: (_ paneID: String, _ profileID: String) -> FloatMobileCommandOutcome = { _, _ in .notFound }
    var isController: (_ paneID: String) -> Bool = { _ in false }
    /// The open permission dialog of an asking pane (masked), nil when none.
    var prompt: (_ paneID: String) -> [String: Any]? = { _ in nil }
    /// The logins a pane can switch to: `profileID` and `profileName` only.
    var profiles: () -> [[String: Any]] = { [] }
    /// The account rows for `/ㄱ` in the phone chat; nil = no list, the command goes to the controller.
    var chatAccounts: (() -> [[String: Any]])? = nil
    /// Builds each `/ㄱ` reply from the requesting server's sources and scrub.
    var accountsText: (FloatMobileEnvironment) -> String? = { env in
        guard let accounts = env.chatAccounts else { return nil }
        return FloatMobileAccountsReply.live(scrub: env.scrub, accounts: accounts, panes: env.panes)
    }
    /// Collector location and read-only local data sources, injectable in tests.
    var dashboardDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/floaterm/dashboard.d")
    var dashboardTimeout: TimeInterval = 25
    var dashboardAccounts: () -> [[String: Any]] = { [] }
    var dashboardTodos: () -> [[String: Any]] = { [] }
    var dashboardHosts: () -> [[String: Any]] = { [] }
    var dashboardPeerCount: () -> Int = { 0 }
    /// hosts.json for GET /v1/hosts; nil = no other computers. Tests point it at a temp file.
    var hostsFile: URL? = nil
    var hostChatDirectory: URL? = nil
    /// The last cached liveness of a host (never probes); nil = not checked yet.
    var hostOnline: (FloatRemoteHost) -> Bool? = { _ in nil }
    /// Starts one background liveness probe and calls `done` when it ends. Tests record the call.
    var probeHosts: (_ hosts: [FloatRemoteHost], _ done: @escaping () -> Void) -> Void = { _, done in done() }
    /// Composed by each build. Unit tests default to no providers and never open user settings.
    var settingsGroups: () -> [FloatMobileSettingsGroup] = { [] }
    var settingsOnMain = false
    var todos: FloatMobileTodos? = nil
    /// The alerts tab's store, apart from the chat; nil answers `unavailable`. Tests use a temp folder.
    var alerts: FloatAlerts? = nil
    /// The message hub read by GET /v1/hub and written by POST /v1/hub/reply. `.shared` is disabled in unit-test
    /// hosts (it reads as empty there); tests inject a temp one.
    var hub: FloatHubLog = .shared
    /// The uid the hub files must belong to; tests inject another one to stand for a foreign owner.
    var hubOwner: uid_t = getuid()
    /// Observes hub file reads by the `hub` topic, the sessions room and the room list (tests count bytes or rotate).
    var hubReads: ((URL, Int) -> Void)? = nil
    /// hosts.json and the ssh runner for a hub reply to a remote role; tests inject a parsed config and a fake runner.
    var remoteHosts: () -> FloatRemoteHostsConfig = { .init() }
    var remoteRunner: FloatRemoteRunning = FloatMobileNoRemoteRunner()
    var remoteSecrets: () -> [String] = { [] }
    /// office.json and agent-map.json for the phone's office page; tests point it at a temp folder.
    var officeDirectory: URL = FloatMobileOffice.defaultDirectory
    /// An optional resource monitor's status file, attached to the office answer as `resources`; nil = none.
    var officeResourceStatus: URL? = nil
    /// The optional decision command's log (read only), its path and how it runs (argv → exit status, no shell).
    /// No command path = decide, withdraw and note answer `not_found`.
    var officeDecisionLog: URL = FloatMobileOffice.defaultDecisionLog
    var officeDecisionCLI: String? = nil
    var officeDecisionRunner: FloatMobileOffice.DecisionResolver.Runner = { FloatMobileOffice.runCLI($0) }
    var push: FloatMobilePush? = nil
    /// False in unit tests: no socket is opened.
    var listens = true

    static var live: FloatMobileEnvironment {
        FloatPeerTailnet.selfIPCache.start()
        var env = FloatMobileEnvironment(
            devicesFile: FloatMobilePaths.devicesFile,
            macKey: { FloatMobileMacKey.loadOrCreate() },
            whois: { FloatPeerTailnet.whois($0) },
            now: { Date() },
            record: { type, fields in DispatchQueue.main.async { FloatEvents.record(type, paneID: "", fields: fields) } },
            localAddress: { FloatPeerTailnet.localAddress() },
            selfName: { FloatPeerTailnet.selfDNSName() },
            macName: { Host.current().localizedName ?? "Mac" },
            panes: {
                if Thread.isMainThread { return FloatControllerTools.panesList() }
                return DispatchQueue.main.sync { FloatControllerTools.panesList() }
            })
        env.whoisNode = { FloatPeerTailnet.whoisNode($0) }
        env.selfAddresses = { FloatPeerTailnet.selfAddresses() }
        env.selfNodeKey = { FloatPeerTailnet.selfNodeKey() }
        env.paneText = { paneID, scope in
            let read = { () -> String? in
                guard let surface = FloatControllerTools.surface(paneID) else { return nil }
                return scope == .visible ? surface.cachedVisibleContents.get() : surface.cachedScreenContents.get()
            }
            return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
        }
        env.scrub = { text in
            Thread.isMainThread ? FloatSecretRegistry.shared.scrub(text) : DispatchQueue.main.sync { FloatSecretRegistry.shared.scrub(text) }
        }
        env.events = { FloatEventLog.shared.read(since: $0, limit: $1) }
        env.chat = FloatMobileChat(config: FloatMobileChatConfig.load())
        env.asks = .shared
        env.avatars = FloatAvatarStore()
        env.practice = .shared
        env.officeResourceStatus = FloatOfficeResources.statusFile()
        env.officeDecisionLog = FloatMobileOffice.decisionLog()
        env.officeDecisionCLI = FloatMobileOffice.decisionCLI()
        env.dashboardAccounts = { FloatListBuiltIns.live("accounts") ?? [] }
        env.chatAccounts = { FloatListBuiltIns.live("accounts") ?? [] }
        env.dashboardTodos = { FloatListBuiltIns.live("todos") ?? [] }
        env.dashboardHosts = {
            FloatRemoteHosts.load().hosts.map { host in
                ["name": host.name, "alive": FloatRemoteHosts.observedAlive(host) as Any? ?? NSNull()]
            }
        }
        env.dashboardPeerCount = {
            let read = { FloatPeerService.shared.pins.peers.count }
            return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
        }
        env.hostsFile = FloatRemoteHosts.defaultFile
        env.hostChatDirectory = FloatPaths.supportDirectory.appendingPathComponent("chat-hosts", isDirectory: true)
        env.hostOnline = { FloatRemoteHosts.observedAlive($0) }
        env.probeHosts = { FloatMobileHosts.liveProbe($0, $1) }
        env.sendText = { FloatMobileLiveCommands.sendText(paneID: $0, text: $1) }
        env.answerPrompt = { FloatMobileLiveCommands.answerPrompt(paneID: $0, hash: $1, choice: $2) }
        env.resume = { FloatMobileLiveCommands.resume(paneID: $0) }
        env.switchAccount = { FloatMobileLiveCommands.switchAccount(paneID: $0, profileID: $1) }
        env.isController = { id in
            Thread.isMainThread ? FloatController.isController(id) : DispatchQueue.main.sync { FloatController.isController(id) }
        }
        env.prompt = { FloatMobileLiveCommands.prompt(paneID: $0) }
        env.profiles = { FloatMobileLiveCommands.profiles() }
        env.settingsGroups = { FloatMobileSettingsGroup.publicGroups() }
        env.settingsOnMain = true
        env.todos = FloatMobileTodos(store: .shared, live: {
            FloatTodoSessions.live().map { session in
                let name = FloatUsageMonitor.shared.byPane[session.paneID]?.sessionName
                return FloatLiveSession(sessionID: session.sessionID, name: name ?? session.name,
                                        paneID: session.paneID, busy: session.busy)
            }
        }, onMain: true, scrub: env.scrub)
        env.alerts = .shared
        env.remoteHosts = { FloatRemoteHosts.load() }
        env.remoteRunner = FloatProcessRunner()
        env.remoteSecrets = {
            let read = { FloatSecretRegistry.shared.secrets }
            return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
        }
        let mobileDirectory = env.devicesFile.deletingLastPathComponent()
        env.push = FloatMobilePush(file: mobileDirectory.appendingPathComponent("mobile-push-devices.json"),
                                   config: { FloatMobilePush.loadConfig(mobileDirectory.appendingPathComponent("mobile-push.json")) },
                                   scrub: env.scrub, record: env.record)
        env.eventsEnd = {
            let attributes = try? FileManager.default.attributesOfItem(atPath: FloatEventLog.shared.file.path)
            return (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        }
        return env
    }
}

// MARK: Server state

/// One live connection the server may need to cut (revoke, expiry, shutdown).
final class FloatMobileConnection {
    private enum State { case open, cut, closed }

    let fd: Int32
    let address: String
    /// Guards state and device, and serializes shutdown and close.
    private let lock = NSLock()
    /// Serializes writers so frames never interleave. `cut()` never takes it, so cutting a stuck phone does not wait.
    private let writeLock = NSLock()
    private var state: State = .open
    private var device: String?

    init(fd: Int32, address: String) {
        self.fd = fd
        self.address = address
    }

    func attach(device: String) {
        lock.lock()
        self.device = device
        lock.unlock()
    }

    var deviceID: String? {
        lock.lock()
        defer { lock.unlock() }
        return device
    }

    /// Writes all bytes (serialized with other writers); false when closed or not every byte went out in time.
    @discardableResult
    func write(_ data: Data, timeout: TimeInterval = 10) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !isCut else { return false }
        let ok = FloatPeerListener.write(all: data, to: fd, deadline: Date().addingTimeInterval(timeout))
        // A cut during the write shut the socket down: never report that write as complete.
        return ok && !isCut
    }

    /// Wakes any reader and any blocked writer and stops further writes, without waiting for a writer.
    /// The serving thread closes the descriptor.
    func cut() {
        lock.lock()
        defer { lock.unlock() }
        guard state == .open else { return }
        state = .cut
        _ = shutdown(fd, SHUT_RDWR)
    }

    /// Called by the serving thread once it is done with socket I/O.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard state != .closed else { return }
        state = .closed
        _ = Darwin.close(fd)
    }

    var isCut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state != .open
    }
}

/// An end-to-end session (MOBILE-PROTOCOL.md §5).
final class FloatMobileSession {
    let id: String
    let device: String
    let keys: FloatMobileProtocol.SessionKeys
    let createdAt: Date
    /// Creation order; ties on `createdAt` (same clock tick) still evict the oldest first.
    var order: UInt64 = 0
    var lastUsed: Date
    var highSeq: UInt64 = 0
    var usedSeqs: Set<UInt64> = []
    var wsSeq: UInt64 = 0
    var subscriptions = FloatMobileSubscriptions()
    var settingsRevision: Int?
    var todosFingerprint: String?
    var todosCheckedAt: Date?
    weak var socket: FloatMobileConnection?

    init(id: String, device: String, keys: FloatMobileProtocol.SessionKeys, now: Date) {
        self.id = id
        self.device = device
        self.keys = keys
        createdAt = now
        lastUsed = now
    }

    func isAlive(now: Date) -> Bool {
        now.timeIntervalSince(createdAt) < FloatMobileProtocol.sessionLifetime
            && now.timeIntervalSince(lastUsed) < FloatMobileProtocol.sessionIdle
    }

    /// Sliding window: above high-64 and never used. Records the seq when accepted.
    func accept(seq: UInt64) -> Bool {
        guard seq >= 1, seq + FloatMobileProtocol.seqWindow > highSeq, !usedSeqs.contains(seq) else { return false }
        usedSeqs.insert(seq)
        if seq > highSeq {
            highSeq = seq
            usedSeqs = usedSeqs.filter { $0 + FloatMobileProtocol.seqWindow > highSeq }
        }
        return true
    }
}

/// Per-device replay and rate books.
struct FloatMobileDeviceBook {
    var nonces: [String: Date] = [:]
    var requests: [Date] = []
    var sessionsMade: [Date] = []

    /// False when the nonce was seen in the last 120 s, or the book is full.
    mutating func useNonce(_ nonce: String, now: Date) -> Bool {
        nonces = nonces.filter { now.timeIntervalSince($0.value) < FloatMobileProtocol.nonceMemory }
        guard nonces[nonce] == nil, nonces.count < FloatMobileProtocol.maxNoncesPerDevice else { return false }
        nonces[nonce] = now
        return true
    }

    mutating func allowRequest(now: Date) -> Bool {
        requests = requests.filter { now.timeIntervalSince($0) < 60 }
        guard requests.count < FloatMobileProtocol.requestsPerMinute else { return false }
        requests.append(now)
        return true
    }

    mutating func allowSession(now: Date) -> Bool {
        sessionsMade = sessionsMade.filter { now.timeIntervalSince($0) < 3600 }
        guard sessionsMade.count < FloatMobileProtocol.sessionsPerHour else { return false }
        sessionsMade.append(now)
        return true
    }
}

/// A pairing whose code matched, waiting for the owner's 「같아」 and the phone's finish signatures.
struct FloatMobilePending: Equatable {
    let pairing: String
    let name: String
    let sign: Data
    let bio: Data
    let kx: Data
    let nodeKey: String
    let address: String
    /// The Tailscale machine name and OS of the requesting node (whois), shown to the owner.
    var nodeName = ""
    var nodeOS = ""
    let sas: String
    let expiresAt: Date
    /// nil until the owner answers on the Mac.
    var ownerSaysSame: Bool?
    /// Wrong six-digit codes typed through `ownerConfirm`; at `FloatMobileServer.maxWrongSAS` the pairing is thrown away.
    var sasWrong = 0

    var deviceID: String { FloatMobileProtocol.deviceID(signKey: sign) }
}

// MARK: Server

/// The mobile remote server (MOBILE-PROTOCOL.md): pairing, sessions, signed and sealed requests, the
/// tailnet-only listener, revoking. Thread-safe: connection threads call `handle`, the UI calls the rest.
final class FloatMobileServer {
    static let shared = FloatMobileServer(environment: .live)
    static let didChange = Notification.Name("FloatMobileServer.didChange")
    static let tick: TimeInterval = 30
    private static let logger = Logger(subsystem: "do.float.term", category: "mobile")

    let env: FloatMobileEnvironment
    private let lock = NSLock()
    private(set) var file: FloatMobileDeviceFile
    private var invite: FloatPeerInvite?
    private var attempts = FloatPeerAttemptBook()
    private var pending: FloatMobilePending?
    private var rejected: [String: Date] = [:]
    /// Devices revoked while the device file could not be written: gone from `file` in memory and refused for
    /// pairing and requests until a save (retried each tick) goes through.
    private(set) var revokedUnsaved: Set<String> = []
    private var sessions: [String: FloatMobileSession] = [:]
    private var sessionCounter: UInt64 = 0
    private var largeUploadInFlight = false
    private var books: [String: FloatMobileDeviceBook] = [:]
    private var lastSeen: [String: Date] = [:]
    private var connections: [ObjectIdentifier: FloatMobileConnection] = [:]
    private var macKeyCache: Curve25519.KeyAgreement.PrivateKey?
    private var listener: FloatMobileListener?
    private var listenerBinding: (address: String, port: UInt16)?
    private var timer: Timer?
    private var pushTimer: Timer?
    private var hostChatTimer: Timer?
    private let hostChatWorker = DispatchQueue(label: "floaterm.mobile.host-chat", qos: .utility)
    private let hostChatPollGate = DispatchSemaphore(value: 1)
    private let hostChat: FloatMobileHostChat
    /// clientIDs of sends that went through (a retry never types twice).
    let sentBook = FloatMobileSentBook()
    /// clientIDs of hub replies that went through, for 7 days (a retry never delivers twice).
    let hubReplies = FloatMobileHubReplyBook()
    /// Office page acts per device (every attempt counts).
    let officeLimiter = FloatMobileOffice.RateLimiter()
    let dashboard = FloatMobileDashboard()
    /// GET /v1/hosts liveness: one background probe at a time, at most every 2 minutes.
    let hostsProbe = FloatMobileHosts.Probe()
    let settings: FloatMobileSettings
    let push: FloatMobilePush
    private let pushMonitor = FloatMobilePushMonitor()

    init(environment: FloatMobileEnvironment) {
        env = environment
        hostChat = FloatMobileHostChat(directory: environment.hostChatDirectory ??
            environment.devicesFile.deletingLastPathComponent().appendingPathComponent("chat-hosts", isDirectory: true))
        push = environment.push ?? FloatMobilePush(file: environment.devicesFile.deletingLastPathComponent().appendingPathComponent("mobile-push-devices.json"),
                                                   now: environment.now, scrub: environment.scrub, record: environment.record)
        let loaded = FloatMobileDeviceFile.loadChecked(environment.devicesFile)
        file = loaded ?? .init()
        let groups = environment.settingsOnMain && !Thread.isMainThread
            ? DispatchQueue.main.sync { environment.settingsGroups() } : environment.settingsGroups()
        settings = FloatMobileSettings(file: environment.devicesFile.deletingLastPathComponent().appendingPathComponent("mobile-settings.json"),
                                       groups: groups, onMain: environment.settingsOnMain, scrub: environment.scrub)
        // Only a device file that was read can say which push registrations are stale (a revoke whose token
        // cleanup never reached disk before a restart): a failed read is not "no devices", so nothing is pruned.
        if let loaded { push.prune(keeping: Set(loaded.devices.map(\.id))) }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func changed() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    private var macKey: Curve25519.KeyAgreement.PrivateKey? {
        if let macKeyCache { return macKeyCache }
        macKeyCache = env.macKey()
        return macKeyCache
    }

    // MARK: Lifecycle (main thread)

    func start() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, timer == nil else { return }
        tickNow()
        pushTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.pollPush() }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in self?.tickNow() }
        hostChatTimer = Timer.scheduledTimer(withTimeInterval: FloatMobileHostChat.interval, repeats: true) { [weak self] _ in
            guard let self, self.hasLiveDevice(now: self.env.now()), self.hostChatPollGate.wait(timeout: .now()) == .success else { return }
            self.hostChatWorker.async { [weak self] in
                guard let self else { return }
                defer { self.hostChatPollGate.signal() }
                self.pollHostChats()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        pushTimer?.invalidate()
        pushTimer = nil
        hostChatTimer?.invalidate()
        hostChatTimer = nil
        let (old, open) = locked { () -> (FloatMobileListener?, [FloatMobileConnection]) in
            let old = listener
            listener = nil
            listenerBinding = nil
            return (old, Array(connections.values))
        }
        old?.stop()
        open.forEach { $0.cut() }
    }

    func tickNow() {
        let now = env.now()
        let expiredSockets: [FloatMobileConnection] = locked {
            if let invite, invite.isExpired(now: now) { self.invite = nil }
            if let pending, now >= pending.expiresAt { self.pending = nil }
            rejected = rejected.filter { now < $0.value }
            attempts.prune(now: now)
            let dead = sessions.values.filter { !$0.isAlive(now: now) || (deviceLocked($0.device)?.isExpired(now: now) ?? true) }
            for session in dead { sessions[session.id] = nil }
            let liveDevices = Set(file.devices.filter { !$0.isExpired(now: now) }.map(\.id))
            return connections.values.filter { $0.deviceID.map { !liveDevices.contains($0) } ?? false }
        }
        expiredSockets.forEach { $0.cut() }
        retryRevokeSave()
        push.retryPendingRemovals()
        pollPush()
        alertDelivery?.tick()
        ensureListener()
    }

    private func pollPush() {
        pushMonitor.schedule(environment: env, sender: push) { [weak self] in
            guard let self else { return [] }
            return self.locked { Set(self.file.devices.filter { !$0.isExpired(now: self.env.now()) }.map(\.id)) }
        }
    }

    /// Reads each chat-enabled host's outbox once (polling worker). Nothing is read without a live paired phone.
    func pollHostChats() {
        guard hasLiveDevice(now: env.now()) else { return }
        hostChat.poll(hosts: FloatMobileHosts.remoteHosts(file: env.hostsFile), env: env, devices: {
            self.locked { Set(self.file.devices.filter { !$0.isExpired(now: self.env.now()) }.map(\.id)) }
        }, push: push)
    }

    /// Whether a paired device that has not expired is trusted now.
    func hasLiveDevice(now: Date) -> Bool {
        locked { file.devices.contains { !$0.isExpired(now: now) } }
    }

    /// Listens while a device is paired or an invite is open, on the tailnet address only.
    @discardableResult
    func ensureListener() -> Bool {
        let (wanted, port) = locked { (env.listens && (!file.devices.isEmpty || invite != nil), file.port) }
        guard wanted, let address = env.localAddress() else {
            let old = locked { () -> FloatMobileListener? in
                let old = listener
                listener = nil
                listenerBinding = nil
                return old
            }
            old?.stop()
            return false
        }
        if let binding = locked({ listenerBinding }), binding.address == address, binding.port == port,
           locked({ listener?.isRunning == true }) { return true }
        let old = locked { listener }
        old?.stop()
        let next = FloatMobileListener(address: address, port: port, server: self)
        guard next.start() else {
            locked {
                listener = nil
                listenerBinding = nil
            }
            Self.logger.error("mobile listener not started")
            return false
        }
        locked {
            listener = next
            listenerBinding = (address, port)
        }
        return true
    }

    var isListening: Bool { locked { listener?.isRunning == true } }

    // MARK: Owner side (settings tab)

    struct InviteInfo: Equatable {
        let code: String
        let url: String
        let host: String
        let port: UInt16
        let expiresAt: Date
    }

    enum Failure: Error, Equatable {
        case message(String)
        var text: String { if case .message(let text) = self { return text }; return "" }
    }

    func makeInvite() -> Result<InviteInfo, Failure> {
        let now = env.now()
        let full = locked { file.devices.filter { !$0.isExpired(now: now) }.count >= FloatMobileProtocol.maxDevices }
        guard !full else { return .failure(.message("기기는 \(FloatMobileProtocol.maxDevices)대까지야. 하나 끊고 다시 해")) }
        guard let key = macKey else { return .failure(.message("모바일 키를 Keychain 에서 열지 못했어")) }
        guard let address = env.localAddress() else { return .failure(.message("Tailscale 이 꺼져 있어 (tailnet 주소가 없어)")) }
        let code = env.makeCode()
        let port = locked { () -> UInt16 in
            invite = FloatPeerInvite(code: code, alias: "phone", startedAt: now)
            pending = nil
            return file.port
        }
        ensureListener()
        changed()
        let expires = now.addingTimeInterval(FloatPeerPairing.codeLifetime)
        env.record("mobile_invite", ["expiresAt": FloatMobileProtocol.timestamp(expires)])
        let host = env.selfName() ?? address
        let url = FloatMobileProtocol.qrURL(host: host, port: port, code: code,
                                            fingerprint: FloatMobileProtocol.fingerprint(macKx: key.publicKey.rawRepresentation),
                                            name: env.macName())
        return .success(InviteInfo(code: code, url: url, host: host, port: port, expiresAt: expires))
    }

    func cancelInvite() {
        locked {
            invite = nil
            pending = nil
        }
        ensureListener()
        changed()
    }

    /// A pairing waiting for the owner's comparison, as the controller tools show it. Deliberately has no SAS:
    /// the six digits must come from the owner reading their phone, never from the server to the controller.
    struct PendingInfo: Equatable {
        let pairing: String
        let name: String
        let expiresAt: Date
        let ownerSaysSame: Bool?
        /// Where the request came from (Tailscale whois): machine name, OS, tailnet IP.
        var nodeName = ""
        var nodeOS = ""
        var address = ""

        var source: String { FloatMobileServer.sourceLine(name: nodeName, os: nodeOS, address: address) }
    }

    /// 「name · OS · IP」 of the requesting node for the owner (settings tab, owner-bot question). Pure.
    static func sourceLine(name: String, os: String, address: String) -> String {
        let parts = [FloatMobileTools.controllerSafeName(name), FloatMobileTools.controllerSafeName(os), address]
        return parts.map { $0.isEmpty ? "?" : $0 }.joined(separator: " · ")
    }

    /// The pairing that waits for the owner's answer, if it has not expired.
    func pendingPairings() -> [PendingInfo] {
        let now = env.now()
        return locked {
            guard let pending, now < pending.expiresAt else { return [] }
            return [PendingInfo(pairing: pending.pairing, name: pending.name,
                                expiresAt: pending.expiresAt, ownerSaysSame: pending.ownerSaysSame,
                                nodeName: pending.nodeName, nodeOS: pending.nodeOS, address: pending.address)]
        }
    }

    /// Wrong six-digit codes `ownerConfirm` takes before it throws the pairing away.
    static let maxWrongSAS = 3

    enum ConfirmResult: Equatable {
        /// The code matched: same effect as the settings tab's 「같아」.
        case approved
        /// Wrong code; `left` more tries before the pairing is thrown away.
        case wrongCode(left: Int)
        /// Wrong code and the cap was reached: the pairing is thrown away (the phone gets pair_rejected).
        case discarded
        /// No live pairing has that id.
        case notFound
    }

    /// The controller path: approves only when `code` (the digits the owner read off their phone) equals this
    /// pairing's SAS, compared in constant time. The code is never recorded.
    func ownerConfirm(pairing: String, code: String) -> ConfirmResult {
        let now = env.now()
        let result = locked { () -> ConfirmResult in
            guard var current = pending, current.pairing == pairing, now < current.expiresAt else { return .notFound }
            // Already approved: a later wrong code neither counts nor can throw the approved pairing away.
            if current.ownerSaysSame == true { return .approved }
            if FloatPeerPairing.sasMatches(code, current.sas) {
                current.ownerSaysSame = true
                pending = current
                return .approved
            }
            current.sasWrong += 1
            if current.sasWrong >= Self.maxWrongSAS {
                pending = nil
                rejected[pairing] = current.expiresAt
                return .discarded
            }
            pending = current
            return .wrongCode(left: Self.maxWrongSAS - current.sasWrong)
        }
        switch result {
        case .notFound, .approved:
            break
        case .wrongCode:
            env.record("mobile_pair_failed", ["reason": "sas_mismatch", "discarded": false])
        case .discarded:
            env.record("mobile_pair_failed", ["reason": "sas_mismatch", "discarded": true])
        }
        if result != .notFound { changed() }
        return result
    }

    /// The owner compared the six digits: same → the phone's next finish saves it; different → thrown away.
    /// False (nothing changed) when no live pairing has that id.
    @discardableResult
    func ownerAnswer(pairing: String, same: Bool) -> Bool {
        let now = env.now()
        let ok = locked { () -> Bool in
            guard var current = pending, current.pairing == pairing, now < current.expiresAt else { return false }
            if same {
                current.ownerSaysSame = true
                pending = current
            } else {
                pending = nil
                rejected[pairing] = current.expiresAt
            }
            return true
        }
        guard ok else { return false }
        if !same { env.record("mobile_pair_failed", ["reason": "sas_mismatch"]) }
        changed()
        return true
    }

    func setPort(_ port: UInt16) -> Result<Void, Failure> {
        guard port >= 1024 else { return .failure(.message("포트는 1024~65535 야")) }
        let result: Result<Void, Failure> = locked {
            var next = file
            next.port = port
            do {
                try next.save(env.devicesFile)
                file = next
                return .success(())
            } catch {
                return .failure(.message("설정 파일을 저장하지 못했어"))
            }
        }
        ensureListener()
        changed()
        return result
    }

    /// Removes the device, drops its sessions and cuts its open connections at once.
    @discardableResult
    func revoke(_ deviceID: String) -> Bool { revoke(where: { $0.id == deviceID }) > 0 }

    @discardableResult
    func revokeAll() -> Int { revoke(where: { _ in true }) }

    private func revoke(where match: (FloatMobileDevice) -> Bool) -> Int {
        let (removed, sockets, unsaved) = locked { () -> ([FloatMobileDevice], [FloatMobileConnection], Bool) in
            let removed = file.devices.filter(match)
            guard !removed.isEmpty else { return ([], [], false) }
            let ids = Set(removed.map(\.id))
            var next = file
            next.devices.removeAll { ids.contains($0.id) }
            // Fail closed: a failed write still revokes in memory (sessions, sockets, a deny list for pairing
            // and requests); the save is retried each tick (`retryRevokeSave`).
            var unsaved = false
            do { try next.save(env.devicesFile) } catch {
                unsaved = true
                revokedUnsaved.formUnion(ids)
            }
            file = next
            sessions = sessions.filter { !ids.contains($0.value.device) }
            for id in ids {
                books[id] = nil
                lastSeen[id] = nil
            }
            return (removed, connections.values.filter { $0.deviceID.map(ids.contains) ?? false }, unsaved)
        }
        sockets.forEach { $0.cut() }
        for device in removed { env.record("mobile_revoked", ["by": "mobile:" + device.id8]) }
        if unsaved {
            for device in removed { env.record("mobile_revoke_unsaved", ["by": "mobile:" + device.id8, "retry": "tick"]) }
        }
        // Push cleanup is best-effort and per device: the device is already revoked and its sessions gone, and
        // pushes only ever go to live devices. A failed token-file write is retried on the next tick.
        for device in removed where !push.remove(device: device.id) {
            env.record("mobile_push_cleanup_failed", ["by": "mobile:" + device.id8, "retry": "tick"])
        }
        if !removed.isEmpty {
            ensureListener()
            changed()
        }
        return removed.count
    }

    /// Writes the device file again while a revoke has not reached it. True when nothing is left unsaved.
    @discardableResult
    func retryRevokeSave() -> Bool {
        locked {
            guard !revokedUnsaved.isEmpty else { return true }
            do { try file.save(env.devicesFile) } catch { return false }
            revokedUnsaved = []
            return true
        }
    }

    /// What the settings tab shows. Never includes keys; the SAS only while a pairing waits.
    func snapshot() -> [String: Any] {
        let now = env.now()
        return locked {
            var out: [String: Any] = [
                "port": Int(file.port),
                "listening": listener?.isRunning == true,
                "devices": file.devices.map { device -> [String: Any] in
                    [
                        "id": device.id, "id8": device.id8, "name": device.name,
                        "pairedAt": device.pairedAt, "expiresAt": device.expiresAt,
                        "expired": device.isExpired(now: now),
                        "daysLeft": max(0, Int(device.expiresAt.timeIntervalSince(now) / 86_400)),
                        "lastSeen": lastSeen[device.id].map { $0 as Any } ?? NSNull(),
                        "connected": connections.values.contains { $0.deviceID == device.id },
                    ]
                },
                "inviteOpen": invite.map { !$0.isExpired(now: now) } ?? false,
            ]
            if let pending, now < pending.expiresAt {
                out["pending"] = ["pairing": pending.pairing, "name": pending.name, "sas": pending.sas,
                                  "ownerSaysSame": pending.ownerSaysSame.map { $0 as Any } ?? NSNull(),
                                  "source": Self.sourceLine(name: pending.nodeName, os: pending.nodeOS, address: pending.address)]
            }
            return out
        }
    }

    // MARK: Connections

    func register(_ connection: FloatMobileConnection) {
        locked { connections[ObjectIdentifier(connection)] = connection }
    }

    func unregister(_ connection: FloatMobileConnection) {
        let hadDevice = locked { () -> Bool in
            connections[ObjectIdentifier(connection)] = nil
            return connection.deviceID != nil
        }
        if hadDevice { changed() }
    }

    // MARK: Requests

    enum Outcome {
        case response(FloatMobileResponse)
        /// 101: the connection becomes this session's WebSocket.
        case upgrade(FloatMobileResponse, FloatMobileSession)
    }

    private func deviceLocked(_ id: String) -> FloatMobileDevice? {
        guard !revokedUnsaved.contains(id) else { return nil }
        return file.devices.first { $0.id == id }
    }

    /// One request from `remoteIP` (already checked to be a tailnet address by the listener).
    func handle(_ request: FloatMobileRequest, remoteIP: String, connection: FloatMobileConnection? = nil) -> Outcome {
        guard FloatPeerTailnet.isTailnetIPv4(remoteIP) else { return .response(.error(.notTailnet)) }
        var nodeCache: String??
        let nodeKey: () -> String? = { [env] in
            if let cached = nodeCache { return cached }
            let value = env.whois(remoteIP)
            nodeCache = .some(value)
            return value
        }
        // A "phone" on this Mac itself is refused on every route, not only at pairing: a device line
        // planted in mobile-devices.json by a local process would otherwise get full phone powers
        // from this Mac's own tailnet address (audit 12/11). pair/start answers with its own error.
        if request.path != "/v1/pair/start",
           FloatPeerTailnet.isSameMachine(remoteIP: remoteIP, remoteNode: nil, selfAddresses: env.selfAddresses(), selfNode: nil)
            || FloatPeerTailnet.isSameMachine(remoteIP: remoteIP, remoteNode: nodeKey(), selfAddresses: [], selfNode: env.selfNodeKey()) {
            return .response(denied(.nodeMismatch, route: "self"))
        }
        switch (request.method, request.path) {
        case ("POST", "/v1/pair/start"):
            return .response(pairStart(request, remoteIP: remoteIP))
        case ("POST", "/v1/pair/finish"):
            return .response(pairFinish(request, nodeKey: nodeKey))
        case ("POST", "/v1/session"):
            return .response(openSession(request, nodeKey: nodeKey))
        default:
            return signed(request, nodeKey: nodeKey, connection: connection)
        }
    }

    private func object(_ body: Data) -> [String: Any]? {
        guard !body.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    private func denied(_ error: FloatMobileError, route: String, device: String? = nil) -> FloatMobileResponse {
        var fields: [String: Any] = ["code": error.rawValue, "reason": error.rawValue, "route": route]
        if let device { fields["by"] = "mobile:" + device.prefix(8) }
        env.record("mobile_denied", fields)
        return .error(error)
    }

    // MARK: Pairing

    private func pairStart(_ request: FloatMobileRequest, remoteIP: String) -> FloatMobileResponse {
        let now = env.now()
        let source = FloatPeerAttemptBook.remote(remoteIP)
        let object = object(request.body)
        if let object, let v = (object["v"] as? NSNumber)?.intValue, v != FloatMobileProtocol.version {
            return .error(.version)
        }
        // A "phone" on this Mac itself (its own tailnet IP, any interface address, loopback) is refused
        // before the invite is touched: whoever has a shell here must not be able to pair as the phone.
        if FloatPeerTailnet.isSameMachine(remoteIP: remoteIP, remoteNode: nil,
                                          selfAddresses: env.selfAddresses(), selfNode: nil) {
            return selfPairing()
        }
        // Gate first (no whois for anyone while no invite is open).
        let gate: FloatMobileError? = locked {
            guard let current = invite, !current.isExpired(now: now) else {
                invite = nil
                return .noInvite
            }
            guard !attempts.isLocked(source, now: now) else { return .locked }
            attempts.record(source, now: now)
            return attempts.isLocked(source, now: now) ? .locked : nil
        }
        if let gate { return denied(gate, route: "pair/start") }
        guard let object, (object["v"] as? NSNumber)?.intValue == FloatMobileProtocol.version,
              let name = object["name"] as? String, FloatMobileProtocol.isValidDeviceName(name),
              let sign = (object["sign"] as? String).flatMap({ Data(base64Encoded: $0) }), FloatMobileProtocol.p256Key(sign) != nil,
              let bio = (object["bio"] as? String).flatMap({ Data(base64Encoded: $0) }), FloatMobileProtocol.p256Key(bio) != nil,
              sign != bio,
              let kx = (object["kx"] as? String).flatMap({ Data(base64Encoded: $0) }), FloatMobileProtocol.x25519Key(kx) != nil,
              let nonce = (object["nonce"] as? String).flatMap({ Data(base64Encoded: $0) }), nonce.count == 16,
              let mac = (object["mac"] as? String).flatMap({ Data(base64Encoded: $0) }), mac.count == 32 else {
            return wrongCode(source: source, now: now)
        }
        let code = locked { invite?.code }
        guard let code else { return .error(.noInvite) }
        let key = FloatMobileProtocol.pairKey(code: code)
        guard FloatMobileProtocol.validHMAC(mac, for: FloatMobileProtocol.phoneMACMessage(sign: sign, bio: bio, kx: kx, nonce: nonce), key: key) else {
            return wrongCode(source: source, now: now)
        }
        guard let whois = env.whoisNode(remoteIP) else { return denied(.nodeMismatch, route: "pair/start") }
        let node = whois.key
        // Same rule by Tailscale node: the whois answer is this Mac's own node.
        if FloatPeerTailnet.isSameMachine(remoteIP: remoteIP, remoteNode: node,
                                          selfAddresses: [], selfNode: env.selfNodeKey()) {
            return selfPairing()
        }
        // Only a phone may pair: the node's Tailscale client must report iOS (iPadOS reports iOS too).
        // Unknown or missing OS is refused. The invite stays open for the real phone.
        guard whois.isIOS else {
            env.record("mobile_pair_failed", ["reason": "not_ios"])
            return denied(.notPhone, route: "pair/start")
        }
        guard let macKey else { return .error(.internalError) }
        let deviceID = FloatMobileProtocol.deviceID(signKey: sign)
        // A device revoked while its removal is not on disk yet cannot pair back in.
        if locked({ revokedUnsaved.contains(deviceID) }) { return denied(.pairRejected, route: "pair/start") }
        let full = locked {
            file.devices.filter { !$0.isExpired(now: now) && $0.id != deviceID }.count >= FloatMobileProtocol.maxDevices
        }
        if full { return denied(.deviceLimit, route: "pair/start") }
        let macKx = macKey.publicKey.rawRepresentation
        let macNonce = env.random(16)
        let sas = FloatMobileProtocol.sas(macKx: macKx, sign: sign, bio: bio, kx: kx, macNonce: macNonce, phoneNonce: nonce)
        let pairing = FloatMobileProtocol.hex(env.random(8))
        let expires = locked { () -> Date? in
            // The invite is single-use: the first correct code takes it.
            guard let current = invite, current.code == code else { return nil }
            invite = nil
            let expires = current.expiresAt
            pending = FloatMobilePending(pairing: pairing, name: name, sign: sign, bio: bio, kx: kx, nodeKey: node,
                                         address: remoteIP, nodeName: whois.name, nodeOS: whois.os,
                                         sas: sas, expiresAt: expires, ownerSaysSame: nil)
            return expires
        }
        guard let expires else { return .error(.noInvite) }
        changed()
        // The six digits are never in the event feed.
        env.record("mobile_pair_pending", ["nameLength": name.count])
        let macMAC = FloatMobileProtocol.hmac(
            FloatMobileProtocol.macMACMessage(macKx: macKx, macNonce: macNonce, sign: sign, bio: bio, kx: kx, phoneNonce: nonce), key: key)
        return .json(200, ["v": FloatMobileProtocol.version, "pairing": pairing, "kx": macKx.base64EncodedString(),
                           "nonce": macNonce.base64EncodedString(), "mac": macMAC.base64EncodedString(),
                           "expiresAt": FloatMobileProtocol.timestamp(expires)])
    }

    /// pair/start from this Mac itself: refused, the invite stays as it was.
    private func selfPairing() -> FloatMobileResponse {
        env.record("mobile_pair_failed", ["reason": "self"])
        return .error(.selfPairing)
    }

    private func wrongCode(source: String, now: Date) -> FloatMobileResponse {
        let (lockedOut, discarded) = locked { () -> (Bool, Bool) in
            guard var current = invite else { return (false, false) }
            current.wrong += 1
            current.wrongBy[source, default: 0] += 1
            var lockedOut = false
            if current.wrongBy[source, default: 0] >= FloatPeerPairing.maxWrongCodes {
                attempts.lock(source, now: now)
                lockedOut = true
            }
            if current.wrong >= FloatPeerPairing.maxWrongTotal {
                invite = nil
                return (lockedOut, true)
            }
            invite = current
            return (lockedOut, false)
        }
        if lockedOut { env.record("mobile_pair_locked", ["reason": "wrong_codes"]) }
        if discarded {
            env.record("mobile_invite_discarded", ["reason": "wrong_codes"])
            ensureListener()
        }
        changed()
        return denied(.badCode, route: "pair/start")
    }

    private func pairFinish(_ request: FloatMobileRequest, nodeKey: () -> String?) -> FloatMobileResponse {
        let now = env.now()
        guard let object = object(request.body), (object["v"] as? NSNumber)?.intValue == FloatMobileProtocol.version,
              let pairing = object["pairing"] as? String, FloatMobileProtocol.isLowerHex(pairing, count: 16),
              let sig = (object["sig"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let bioSig = (object["bioSig"] as? String).flatMap({ Data(base64Encoded: $0) }) else {
            return .error(.badRequest)
        }
        if locked({ rejected[pairing] != nil }) { return .error(.pairRejected) }
        guard let current = locked({ pending }), current.pairing == pairing else { return .error(.pairExpired) }
        guard now < current.expiresAt else {
            locked { pending = nil }
            changed()
            return .error(.pairExpired)
        }
        guard nodeKey() == current.nodeKey else { return denied(.nodeMismatch, route: "pair/finish") }
        let message = FloatMobileProtocol.finishBytes(pairing: pairing, sas: current.sas)
        guard let signKey = FloatMobileProtocol.p256Key(current.sign), let bioKey = FloatMobileProtocol.p256Key(current.bio),
              FloatMobileProtocol.verify(signature: sig, of: message, key: signKey),
              FloatMobileProtocol.verify(signature: bioSig, of: message, key: bioKey) else {
            locked { if pending?.pairing == pairing { pending = nil } }
            env.record("mobile_pair_failed", ["reason": "finish_signature"])
            changed()
            return .error(.badSignature)
        }
        guard current.ownerSaysSame == true else {
            return .json(202, ["state": "waiting", "expiresAt": FloatMobileProtocol.timestamp(current.expiresAt)])
        }
        let device = FloatMobileDevice(id: current.deviceID, name: current.name, sign: current.sign.base64EncodedString(),
                                       bio: current.bio.base64EncodedString(), kx: current.kx.base64EncodedString(),
                                       nodeKey: current.nodeKey, pairedAt: now,
                                       expiresAt: now.addingTimeInterval(FloatMobileProtocol.deviceLifetime))
        let saved: FloatMobileError? = locked {
            guard pending?.pairing == pairing else { return .pairExpired }
            guard !revokedUnsaved.contains(device.id) else { return .pairRejected }
            guard file.devices.filter({ !$0.isExpired(now: now) && $0.id != device.id }).count < FloatMobileProtocol.maxDevices else {
                return .deviceLimit
            }
            var next = file
            next.devices.removeAll { $0.id == device.id }
            next.devices.append(device)
            do { try next.save(env.devicesFile) } catch { return .internalError }
            file = next
            pending = nil
            // A re-paired device starts with no sessions.
            sessions = sessions.filter { $0.value.device != device.id }
            return nil
        }
        if let saved { return .error(saved) }
        ensureListener()
        changed()
        env.record("mobile_paired", ["by": "mobile:" + device.id8, "expiresAt": FloatMobileProtocol.timestamp(device.expiresAt)])
        return .json(200, ["state": "paired", "device": device.id, "expiresAt": FloatMobileProtocol.timestamp(device.expiresAt)])
    }

    // MARK: Sessions

    private func validTS(_ ts: String, now: Date) -> Bool {
        guard !ts.isEmpty, ts.count <= 12, ts.allSatisfy({ ("0"..."9").contains($0) }), !(ts.count > 1 && ts.hasPrefix("0")),
              let value = Double(ts) else { return false }
        return abs(value - now.timeIntervalSince1970) <= FloatMobileProtocol.clockSkew
    }

    private func openSession(_ request: FloatMobileRequest, nodeKey: () -> String?) -> FloatMobileResponse {
        let now = env.now()
        guard let object = object(request.body), (object["v"] as? NSNumber)?.intValue == FloatMobileProtocol.version,
              let deviceID = object["device"] as? String, FloatMobileProtocol.isLowerHex(deviceID, count: 16),
              let ephText = object["eph"] as? String, let ephData = Data(base64Encoded: ephText),
              let phoneEph = FloatMobileProtocol.x25519Key(ephData),
              let ts = object["ts"] as? String,
              let nonce = object["nonce"] as? String, FloatMobileProtocol.isLowerHex(nonce, count: 32),
              let nonceData = FloatMobileProtocol.hexData(nonce),
              let sig = (object["sig"] as? String).flatMap({ Data(base64Encoded: $0) }) else {
            return .error(.badRequest)
        }
        guard let device = locked({ deviceLocked(deviceID) }) else { return denied(.unknownDevice, route: "session") }
        guard !device.isExpired(now: now) else { return denied(.deviceExpired, route: "session", device: deviceID) }
        guard nodeKey() == device.nodeKey else { return denied(.nodeMismatch, route: "session", device: deviceID) }
        guard validTS(ts, now: now) else { return denied(.staleTS, route: "session", device: deviceID) }
        guard let signKey = device.signKey, let phoneKx = device.kxKey,
              FloatMobileProtocol.verify(signature: sig, of: FloatMobileProtocol.sessionBytes(device: deviceID, eph: ephText, ts: ts, nonce: nonce),
                                         key: signKey) else {
            return denied(.badSignature, route: "session", device: deviceID)
        }
        let gate: FloatMobileError? = locked {
            guard books[deviceID, default: .init()].useNonce(nonce, now: now) else { return .replay }
            guard books[deviceID, default: .init()].allowSession(now: now) else { return .rateLimited }
            return nil
        }
        if let gate { return denied(gate, route: "session", device: deviceID) }
        guard let macKey else { return .error(.internalError) }
        let macEph = env.makeEphemeral()
        let sessionID = FloatMobileProtocol.hex(env.random(16))
        let transcript = FloatMobileProtocol.transcript(device: deviceID, session: sessionID, ts: ts, nonce: nonceData,
                                                        phoneEph: ephData, macEph: macEph.publicKey.rawRepresentation,
                                                        phoneKx: phoneKx.rawRepresentation, macKx: macKey.publicKey.rawRepresentation)
        guard let keys = try? FloatMobileProtocol.macSessionKeys(macStatic: macKey, macEph: macEph, phoneKx: phoneKx,
                                                                 phoneEph: phoneEph, transcript: transcript) else {
            return .error(.badRequest)
        }
        let session = FloatMobileSession(id: sessionID, device: deviceID, keys: keys, now: now)
        let evicted: [FloatMobileConnection] = locked {
            sessionCounter &+= 1
            session.order = sessionCounter
            sessions[sessionID] = session
            lastSeen[deviceID] = now
            let mine = sessions.values.filter { $0.device == deviceID }.sorted { $0.order < $1.order }
            guard mine.count > FloatMobileProtocol.maxSessionsPerDevice else { return [] }
            let drop = mine.prefix(mine.count - FloatMobileProtocol.maxSessionsPerDevice)
            for old in drop { sessions[old.id] = nil }
            return drop.compactMap(\.socket)
        }
        evicted.forEach { $0.cut() }
        env.record("mobile_session", ["by": "mobile:" + device.id8])
        let expires = now.addingTimeInterval(FloatMobileProtocol.sessionLifetime)
        return .json(200, ["v": FloatMobileProtocol.version, "session": sessionID,
                           "eph": macEph.publicKey.rawRepresentation.base64EncodedString(),
                           "expiresAt": FloatMobileProtocol.timestamp(expires), "idle": Int(FloatMobileProtocol.sessionIdle),
                           "confirm": keys.confirm.base64EncodedString()])
    }

    // MARK: Signed requests

    enum Grade { case read, chat, write }

    /// Every /v1 route of MOBILE-PROTOCOL.md §10 with its grade; `implemented` false answers 501.
    static func route(method: String, path: String) -> (name: String, grade: Grade, implemented: Bool)? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts[0].isEmpty, parts[1] == "v1" else { return nil }
        let rest = Array(parts.dropFirst(2))
        switch (method, rest.count, rest.first ?? "") {
        case ("GET", 1, "ws"): return ("ws", .read, true)
        case ("GET", 1, "panes"): return ("panes", .read, true)
        case ("GET", 3, "panes") where rest[2] == "text": return ("pane_text", .read, true)
        case ("POST", 3, "panes") where ["send", "prompt-answer", "resume", "switch-account"].contains(rest[2]):
            return ("pane_" + rest[2], .write, true)
        case ("GET", 1, "events"): return ("events", .read, true)
        case ("GET", 1, "todos"): return ("todos", .read, true)
        case ("POST", 1, "todos"): return ("todo_add", .write, true)
        case ("GET", 1, "chat"): return ("chat", .read, true)
        case ("GET", 2, "chat") where rest[1] == "search": return ("chat_search", .read, true)
        // An owner message reaches the controller's inbox: only with the biometric key.
        case ("POST", 2, "chat") where rest[1] == "messages": return ("chat_messages", .write, true)
        case ("POST", 2, "chat") where rest[1] == "files": return ("chat_files", .write, true)
        case ("POST", 2, "chat") where rest[1] == "ack": return ("chat_ack", .chat, true)
        // Alerts are read and acked here; they are posted only through the local API (alert_post).
        case ("GET", 1, "alerts"): return ("alerts", .read, true)
        case ("POST", 2, "alerts") where rest[1] == "ack": return ("alerts_ack", .chat, true)
        // Inter-session messages (masked again on read); an owner reply reaches sessions: only with the biometric key.
        case ("GET", 1, "hub"): return ("hub", .read, true)
        case ("POST", 2, "hub") where rest[1] == "reply": return ("hub_reply", .write, true)
        // Rooms: the room list summary.
        case ("GET", 1, "rooms"): return ("rooms", .read, true)
        // The sessions room, read only (other methods are unknown routes: 404).
        case ("GET", 2, "rooms") where rest[1] == "sessions": return ("rooms_sessions", .read, true)
        case ("GET", 1, "asks"), ("GET", 1, "decisions"): return (rest[0], .read, true)
        case ("POST", 3, "asks") where rest[2] == "answer", ("POST", 3, "decisions") where rest[2] == "answer":
            return (rest[0] + "_answer", .write, true)
        case ("GET", 1, "avatar"): return ("avatar", .read, true)
        case ("GET", 2, "mini") where rest[1] == "accounts": return ("mini_accounts", .read, true)
        case ("GET", 1, "practice"): return ("practice", .read, true)
        case ("GET", 1, "dashboard"), ("GET", 2, "dashboard"): return ("dashboard", .read, true)
        case ("GET", 1, "settings"): return ("settings", .read, true)
        case ("PATCH", 1, "settings"): return ("settings_patch", .write, true)
        case ("GET", 1, "hosts"): return ("hosts", .read, true)
        case ("GET", 3, "hosts") where rest[2] == "chat": return ("host_chat", .read, true)
        case ("POST", 3, "hosts") where rest[2] == "messages": return ("host_messages", .write, true)
        case ("GET", 1, "devices"): return ("devices", .read, true)
        case ("DELETE", 2, "devices"): return ("device_delete", .write, true)
        case ("POST", 2, "push") where rest[1] == "register": return ("push_register", .write, true)
        case ("GET", 1, "office"): return ("office", .read, true)
        case ("POST", 2, "office") where rest[1] == "act": return ("office_act", .write, true)
        default: return nil
        }
    }

    private func signed(_ request: FloatMobileRequest, nodeKey: () -> String?, connection: FloatMobileConnection?) -> Outcome {
        let now = env.now()
        let route = Self.route(method: request.method, path: request.path)
        let routeName = route?.name ?? "unknown"
        guard let deviceID = request.header("x-ft-device"), FloatMobileProtocol.isLowerHex(deviceID, count: 16),
              let sessionID = request.header("x-ft-session"), FloatMobileProtocol.isLowerHex(sessionID, count: 32),
              let ts = request.header("x-ft-ts"),
              let nonce = request.header("x-ft-nonce"), FloatMobileProtocol.isLowerHex(nonce, count: 32),
              let seqText = request.header("x-ft-seq"), seqText.count <= 19, seqText.allSatisfy({ ("0"..."9").contains($0) }),
              let seq = UInt64(seqText), seq >= 1,
              let keyClass = request.header("x-ft-key"), keyClass == "n" || keyClass == "b",
              let sig = request.header("x-ft-sig").flatMap({ Data(base64Encoded: $0) }) else {
            return .response(denied(.unknownDevice, route: routeName))
        }
        // 1-2: device and its node.
        guard let device = locked({ deviceLocked(deviceID) }) else { return .response(denied(.unknownDevice, route: routeName)) }
        guard nodeKey() == device.nodeKey else { return .response(denied(.nodeMismatch, route: routeName, device: deviceID)) }
        guard !device.isExpired(now: now) else { return .response(denied(.deviceExpired, route: routeName, device: deviceID)) }
        // 3: session.
        let found = locked { () -> (FloatMobileSession?, Bool) in
            guard let session = sessions[sessionID], session.device == deviceID else { return (nil, false) }
            guard session.isAlive(now: now) else {
                sessions[sessionID] = nil
                return (nil, true)
            }
            return (session, false)
        }
        guard let session = found.0 else {
            return .response(denied(found.1 ? .sessionExpired : .sessionUnknown, route: routeName, device: deviceID))
        }
        // 4-5: time and signature.
        guard validTS(ts, now: now) else { return .response(denied(.staleTS, route: routeName, device: deviceID)) }
        let signing = FloatMobileProtocol.requestSigningBytes(device: deviceID, session: sessionID, method: request.method,
                                                              target: request.target, body: request.body, ts: ts, nonce: nonce,
                                                              seq: seqText, key: keyClass)
        guard let key = keyClass == "b" ? device.bioKey : device.signKey,
              FloatMobileProtocol.verify(signature: sig, of: signing, key: key) else {
            return .response(denied(.badSignature, route: routeName, device: deviceID))
        }
        // 6-7, 10: nonce, seq window, rate.
        let gate: FloatMobileError? = locked {
            guard books[deviceID, default: .init()].useNonce(nonce, now: now) else { return .replay }
            guard session.accept(seq: seq) else { return .badSeq }
            guard books[deviceID, default: .init()].allowRequest(now: now) else { return .rateLimited }
            session.lastUsed = now
            lastSeen[deviceID] = now
            return nil
        }
        if let gate {
            if gate == .rateLimited {
                env.record("mobile_denied", ["route": routeName, "reason": "rate_limited"])
                return .response(.error(.rateLimited, extra: ["retryAfter": 60]))
            }
            return .response(denied(gate, route: routeName, device: deviceID))
        }
        // From here on, answers are sealed for this session.
        func sealed(_ status: Int, _ object: [String: Any]) -> Outcome {
            .response(seal(status, object, session: session, seq: seq))
        }
        guard let route else { return sealed(404, FloatMobileError.notFound.body) }
        // 8: grade.
        if route.grade == .write, keyClass != "b" {
            env.record("mobile_denied", ["code": FloatMobileError.biometricRequired.rawValue, "reason": "biometric_required", "route": route.name, "by": "mobile:" + device.id8])
            return sealed(403, FloatMobileError.biometricRequired.body)
        }
        // 9: body.
        var payload: [String: Any] = [:]
        // The office act checks its own opened bytes (size cap, exact shape) and answers `invalid` itself.
        var openedBody = Data()
        if !request.body.isEmpty {
            let opened = FloatMobileProtocol.open(request.body, key: session.keys.c2m, direction: .c2m, channel: .http,
                                                  session: sessionID, seq: seq)
            if route.name == "office_act", let opened {
                openedBody = opened
            } else {
                guard let opened, let object = (try? JSONSerialization.jsonObject(with: opened)) as? [String: Any] else {
                    if route.grade == .write { env.record("mobile_denied", ["route": route.name, "reason": "bad_seal"]) }
                    return sealed(400, FloatMobileError.badSeal.body)
                }
                payload = object
            }
        }
        guard route.implemented else {
            if route.grade == .write { env.record("mobile_denied", ["route": route.name, "reason": "not_implemented"]) }
            return sealed(501, FloatMobileError.notImplemented.body)
        }
        switch route.name {
        case "ws":
            guard FloatMobileWebSocket.isUpgrade(request), let wsKey = request.header("sec-websocket-key") else {
                return sealed(400, FloatMobileError.badRequest.body)
            }
            let previous = locked { () -> FloatMobileConnection? in
                let previous = session.socket
                session.socket = connection
                return previous
            }
            previous?.cut()
            connection?.attach(device: deviceID)
            env.record("mobile_ws_open", ["by": "mobile:" + device.id8])
            changed()
            return .upgrade(FloatMobileWebSocket.upgradeResponse(key: wsKey), session)
        case "panes":
            return sealed(200, ["panes": mobilePaneRows(), "profiles": env.profiles()])
        case "pane_send", "pane_prompt-answer", "pane_resume", "pane_switch-account":
            let answer = commandAnswer(route.name, paneID: request.path.split(separator: "/")[2].description, payload: payload,
                                       device: deviceID)
            return sealed(answer.status, answer.body)
        case "pane_text":
            let answer = paneTextAnswer(paneID: request.path.split(separator: "/")[2].description, query: request.query)
            return sealed(answer.status, answer.body)
        case "events":
            let answer = eventsAnswer(query: request.query)
            return sealed(answer.status, answer.body)
        case "chat", "chat_search", "chat_files", "chat_messages", "chat_ack", "decisions", "decisions_answer":
            let answer = chatAnswer(route.name, path: request.path, query: request.query, payload: payload, by: "mobile:" + device.id8)
            return sealed(answer.status, answer.body)
        case "alerts", "alerts_ack":
            let answer = alertsAnswer(route.name, query: request.query, payload: payload)
            return sealed(answer.status, answer.body)
        case "hub":
            let answer = hubAnswer(query: request.query)
            return sealed(answer.status, answer.body)
        case "hub_reply":
            let answer = hubReplyAnswer(payload: payload, device: deviceID)
            return sealed(answer.status, answer.body)
        case "rooms":
            let answer = roomsAnswer()
            return sealed(answer.status, answer.body)
        case "rooms_sessions":
            let answer = roomsSessionsAnswer(query: request.query)
            return sealed(answer.status, answer.body)
        case "asks":
            return sealed(200, ["asks": env.asks.list(now: now)])
        case "asks_answer":
            let answer = askAnswer(id: request.path.split(separator: "/")[2].description, payload: payload, by: "mobile:" + device.id8)
            return sealed(answer.status, answer.body)
        case "avatar":
            let answer = avatarAnswer(query: request.query)
            return sealed(answer.status, answer.body)
        case "mini_accounts":
            let answer = FloatMobileMini.answer(route.name, target: request.target, env: env)
            return sealed(answer.status, answer.body)
        case "dashboard":
            let key = request.path.split(separator: "/").dropFirst(2).first.map(String.init)
            let answer = dashboard.answer(key: key, environment: env)
            return sealed(answer.status, answer.body)
        case "todos":
            guard let todos = env.todos else { return sealed(503, FloatMobileError.unavailable.body) }
            let answer = todos.get(query: request.query)
            return sealed(answer.status, answer.body)
        case "todo_add":
            guard let todos = env.todos else { return sealed(503, FloatMobileError.unavailable.body) }
            let answer = todos.post(payload, device: deviceID, now: now)
            if answer.created {
                env.record("mobile_todo_added", ["by": "mobile:" + device.id8, "titleLength": (payload["title"] as? String)?.count ?? 0])
            } else if answer.status >= 400 {
                env.record("mobile_denied", ["route": "todo_add", "reason": "bad_request"])
            }
            return sealed(answer.status, answer.body)
        case "hosts":
            return sealed(200, hostsAnswer(now: now))
        case "host_chat", "host_messages":
            let name = request.path.split(separator: "/", omittingEmptySubsequences: false)[3]
            guard FloatRemoteHosts.isValidName(String(name)),
                  let host = FloatMobileHosts.remoteHosts(file: env.hostsFile).first(where: { $0.name == name }),
                  let role = host.chatRole else { return sealed(404, FloatMobileError.notFound.body) }
            let answer = route.name == "host_chat" ? hostChat.history(host, scrub: env.scrub) :
                hostChat.send(payload, host: host, role: role, env: env)
            return sealed(answer.status, answer.body)
        case "devices":
            // Copy under the lock; registry redaction can dispatch to the main thread.
            let rows = locked { file.devices.map { ($0, lastSeen[$0.id]) } }
            return sealed(200, ["devices": rows.map { device, seen -> [String: Any] in
                ["id": device.id, "name": FloatMobileText.redact(device.name, scrub: env.scrub).text,
                 "pairedAt": FloatMobileProtocol.timestamp(device.pairedAt),
                 "expiresAt": FloatMobileProtocol.timestamp(device.expiresAt),
                 "lastSeen": seen.map { FloatMobileProtocol.timestamp($0) as Any } ?? NSNull(),
                 "self": device.id == deviceID]
            }])
        case "device_delete":
            guard request.path.split(separator: "/").last.map(String.init) == deviceID else {
                return sealed(403, FloatMobileError.forbidden.body)
            }
            let answer = sealed(200, [:])
            guard revoke(deviceID) else { return sealed(500, FloatMobileError.unavailable.body) }
            return answer
        case "push_register":
            let status = locked {
                guard deviceLocked(deviceID) != nil else { return 401 }
                return push.register(device: deviceID, body: payload)
            }
            if status != 200 { env.record("mobile_denied", ["route": "push_register", "reason": "registration_refused"]) }
            return sealed(status, status == 200 ? [:] : FloatMobileError.badRequest.body)
        case "settings":
            let answer = settings.get()
            return sealed(answer.status, answer.body)
        case "settings_patch":
            let answer = settings.patch(ifMatch: request.header("if-match"), payload: payload)
            let keys = (payload["changes"] as? [String: Any]).map { Array($0.keys).sorted() } ?? []
            // Invalid request keys are untrusted too. Record only keys present in the public schema on success.
            var fields: [String: Any] = ["by": "mobile:" + device.id8, "result": answer.status]
            if answer.status == 200 { fields["keys"] = keys }
            env.record("mobile_settings_patch", fields)
            return sealed(answer.status, answer.body)
        case "practice":
            let answer = practiceAnswer(query: request.query)
            return sealed(answer.status, answer.body)
        case "office":
            switch FloatMobileOffice.officeBytes(directory: env.officeDirectory) {
            case .success(let bytes):
                let resources = FloatOfficeResources.read(env.officeResourceStatus, now: now)
                let response = sealRaw(200, FloatOfficeResources.attach(resources, to: bytes), session: session, seq: seq)
                if response.status == 500 { env.record("mobile_office_failed", ["code": FloatMobileError.internalError.rawValue]) }
                return .response(response)
            case .failure(let error):
                env.record("mobile_office_failed", ["code": error.rawValue])
                let status = switch error {
                case .tooLarge: 413
                case .notConnected: 404
                case .failed: 500
                }
                return sealed(status, ["error": ["code": error.rawValue]])
            }
        case "office_act":
            let answer = officeActAnswer(openedBody, device: deviceID, now: now)
            return sealed(answer.status, answer.body)
        default:
            return sealed(501, FloatMobileError.notImplemented.body)
        }
    }

    /// `GET /v1/hosts`: answers from the cache right away; a stale cache starts one background probe. No event.
    func hostsAnswer(now: Date) -> [String: Any] {
        let hosts = FloatMobileHosts.remoteHosts(file: env.hostsFile)
        if !hosts.isEmpty, hostsProbe.begin(now: now) {
            let probe = hostsProbe
            env.probeHosts(hosts) { probe.end() }
        }
        return ["hosts": FloatMobileHosts.rows(selfName: env.macName(), hosts: hosts, online: env.hostOnline)]
    }

    /// Leave room for the sealed envelope below the phone's 256 KiB transport cap.
    static func cappedChatPage(messages: [[String: Any]], cursor: UInt64) -> [String: Any] {
        var rows = messages
        var body: [String: Any] = ["cursor": String(cursor), "messages": rows]
        while ((try? JSONSerialization.data(withJSONObject: body).count) ?? Int.max) > 200 * 1024 {
            guard !rows.isEmpty else { break }
            rows.removeFirst()
            body = ["cursor": String(cursor), "messages": rows, "truncated": true]
        }
        return body
    }

    // MARK: Chat, asks, decisions, avatar (stage 3)

    /// §10.8 and §10.10. Owner text only gets here after every signature check passed with the bio key.
    func chatAnswer(_ name: String, path: String, query: [String: String], payload: [String: Any], by: String)
        -> (status: Int, body: [String: Any]) {
        var denialReason = "bad_request"
        var accepted = false
        defer {
            if !accepted && ["chat_messages", "chat_ack", "decisions_answer"].contains(name) {
                env.record("mobile_denied", ["route": name, "reason": denialReason])
            }
        }
        let bad = (400, FloatMobileError.badRequest.body)
        guard let chat = env.chat else { denialReason = "unavailable"; return (503, FloatMobileError.unavailable.body) }
        switch name {
        case "chat":
            guard let cursorValue = Self.decimal(query["cursor"], maxDigits: 19), let limitValue = Self.decimal(query["limit"], maxDigits: 3)
            else { return bad }
            let limit = limitValue.map { Int($0) } ?? 50
            guard (1...FloatMobileChat.maxPage).contains(limit) else { return bad }
            let page = chat.page(cursor: cursorValue, limit: limit)
            return (200, Self.cappedChatPage(messages: page.messages, cursor: page.cursor))
        case "chat_search":
            guard let q = query["q"], (1...100).contains(q.count), let limitValue = Self.decimal(query["limit"], maxDigits: 2) else { return bad }
            let limit = limitValue.map { Int($0) } ?? 20
            guard (1...FloatMobileChat.maxSearch).contains(limit) else { return bad }
            if let before = query["before"], !FloatMobileChat.isValidID(before) { return bad }
            let found = chat.search(q, before: query["before"], limit: limit)
            return (200, ["messages": found.messages, "more": found.more])
        case "chat_files":
            guard Set(payload.keys).isSubset(of: ["name", "type", "data", "text", "clientID"]),
                  let display = payload["name"] as? String, let type = payload["type"] as? String,
                  let encoded = payload["data"] as? String, let clientID = payload["clientID"] as? String,
                  payload["text"] == nil || payload["text"] is String else { return bad }
            switch chat.postFile(name: display, type: type, encoded: encoded, text: payload["text"] as? String ?? "", clientID: clientID,
                                 scrub: env.scrub, orphan: { self.env.record("mobile_chat_file_orphan", ["count": 1]) }) {
            case .created(let message):
                accepted = true
                let attachment = message["attachment"] as? [String: Any] ?? [:]
                env.record("mobile_chat_file", ["by": by, "type": type, "size": attachment["size"] ?? 0])
                return (201, ["message": message])
            case .existing(let message): accepted = true; return (200, ["message": message, "duplicate": true])
            case .invalid: return bad
            case .failed:
                return (500, FloatMobileError.internalError.body)
            }
        case "chat_messages":
            guard Set(payload.keys).isSubset(of: ["text", "replyTo", "clientID"]), let text = payload["text"] as? String,
                  payload["replyTo"] == nil || payload["replyTo"] is String, payload["clientID"] == nil || payload["clientID"] is String
            else { return bad }
            // /ㄱ · /계정: the Mac answers with the account list itself. The list is read only for a new message;
            // no list, or the answer cannot be written → the owner line goes to the controller after all.
            let isAccounts = FloatMobileAccountsReply.isCommand(text)
            switch chat.postOwner(text: text, replyTo: payload["replyTo"] as? String, clientID: payload["clientID"] as? String,
                                  toController: !isAccounts) {
            case .created(let message):
                accepted = true
                env.record("mobile_chat_message", ["by": by, "length": text.count])
                if isAccounts, let ownerID = message["id"] as? String {
                    let posted = env.accountsText(env).map {
                        chat.postApp(text: $0, replyTo: ownerID, appName: FloatMobileAccountsReply.appName) != nil
                    } ?? false
                    var fields: [String: Any] = ["by": by, "posted": posted]
                    if !posted { fields["forwarded"] = chat.forwardOwnerToController(id: ownerID) }
                    env.record("mobile_chat_accounts", fields)
                }
                return (201, ["message": message])
            case .existing(let message):
                accepted = true
                return (200, ["message": message, "duplicate": true])
            case .invalid:
                return bad
            case .failed:
                denialReason = "internal_error"
                return (500, FloatMobileError.internalError.body)
            }
        case "chat_ack":
            guard payload.count == 1, let upTo = payload["upTo"] as? String else { return bad }
            accepted = chat.ack(upTo: upTo)
            denialReason = "not_found"
            return accepted ? (200, [:]) : (404, FloatMobileError.notFound.body)
        case "decisions":
            let status = query["status"] ?? "open"
            guard status == "open" || status == "all" else { return bad }
            return (200, ["decisions": FloatMobileDecisions.list(file: chat.config.decisions, includeAnswered: status == "all")])
        case "decisions_answer":
            let id = path.split(separator: "/")[2].description
            guard Set(payload.keys).isSubset(of: ["option", "note"]), let option = payload["option"] as? String,
                  payload["note"] == nil || payload["note"] is String else { return bad }
            let note = payload["note"] as? String
            switch FloatMobileDecisions.answer(id: id, option: option, note: note, file: chat.config.decisions, chat: chat) {
            case .answered:
                accepted = true
                env.record("mobile_decision_answered", ["by": by, "noteLength": note?.count ?? 0])
                return (200, ["answered": true])
            case .notFound: denialReason = "not_found"; return (404, FloatMobileError.notFound.body)
            case .invalid: return bad
            case .failed: denialReason = "internal_error"; return (500, FloatMobileError.internalError.body)
            }
        default:
            return (501, FloatMobileError.notImplemented.body)
        }
    }

    // MARK: Alerts

    /// `GET /v1/alerts?cursor=&limit=` and `POST /v1/alerts/ack {upTo}`. Events carry no alert text, only the route.
    func alertsAnswer(_ name: String, query: [String: String], payload: [String: Any]) -> (status: Int, body: [String: Any]) {
        let bad = (400, FloatMobileError.badRequest.body)
        guard let alerts = env.alerts else {
            if name == "alerts_ack" { env.record("mobile_denied", ["route": name, "reason": "unavailable"]) }
            return (503, FloatMobileError.unavailable.body)
        }
        switch name {
        case "alerts":
            guard let cursorValue = Self.decimal(query["cursor"], maxDigits: 19), let limitValue = Self.decimal(query["limit"], maxDigits: 3)
            else { return bad }
            let limit = limitValue.map { Int($0) } ?? FloatAlerts.maxPage
            guard (1...FloatAlerts.maxPage).contains(limit) else { return bad }
            let page = alerts.page(cursor: cursorValue, limit: limit)
            return (200, ["alerts": page.rows.map { $0.json() }, "cursor": String(page.cursor)])
        case "alerts_ack":
            guard payload.count == 1, let upTo = payload["upTo"] as? String else {
                env.record("mobile_denied", ["route": name, "reason": "bad_request"])
                return bad
            }
            guard alerts.ack(upTo: upTo) else {
                env.record("mobile_denied", ["route": name, "reason": "not_found"])
                return (404, FloatMobileError.notFound.body)
            }
            alertDelivery?.dropAcked()
            return (200, [:])
        default:
            return (501, FloatMobileError.notImplemented.body)
        }
    }

    /// Paired, unexpired devices that registered a push token.
    func alertPushDevices() -> Set<String> {
        let now = env.now()
        let devices = locked { Set(file.devices.filter { !$0.isExpired(now: now) }.map(\.id)) }
        return devices.filter { push.registration(device: $0) != nil }
    }

    /// Pushes a new alert row (kind `alert`). What the phone did not get is held on the Mac and pushed on the next
    /// tick that has a push target (FloatAlertDelivery).
    private(set) lazy var alertDelivery: FloatAlertDelivery? = env.alerts.map { store in
        FloatAlertDelivery(store: store, hasPushTarget: { [weak self] in !(self?.alertPushDevices().isEmpty ?? true) },
                           push: { [weak self] item, done in
                               guard let self else { return done(false) }
                               self.push.enqueue(item, devices: self.alertPushDevices(), completion: done)
                           }, record: env.record, now: env.now)
    }

    /// Main thread (the local API's alert_post).
    func deliverAlert(_ result: FloatAlerts.PostResult) {
        alertDelivery?.deliver(result)
    }

    /// `POST /v1/asks/{id}/answer`. The code goes to the waiting question only; the record keeps its length.
    func askAnswer(id: String, payload: [String: Any], by: String) -> (status: Int, body: [String: Any]) {
        var denied: String? = "bad_request"
        defer {
            if let denied { env.record("mobile_denied", ["route": "asks_answer", "reason": denied]) }
        }
        guard (2...12).contains(id.count), id.hasPrefix("k"), id.dropFirst().allSatisfy({ ("0"..."9").contains($0) }),
              let reply = FloatMobileAsks.Reply.parse(payload) else { return (400, FloatMobileError.badRequest.body) }
        switch env.asks.answer(id, reply, now: env.now()) {
        case .delivered(let kind):
            denied = nil
            var fields = reply.recordFields
            fields["by"] = by
            fields["kind"] = kind.rawValue
            env.record("mobile_ask_answered", fields)
            return (200, ["delivered": true])
        case .notFound: denied = "not_found"; return (404, FloatMobileError.notFound.body)
        case .invalid: return (400, FloatMobileError.badRequest.body)
        case .forbidden(let reason):
            denied = "phone_refusal"
            return Self.refusal(.forbidden, reason: reason)
        }
    }

    /// `GET /v1/avatar[?gen=N]`: the latest generation with its drawing, and the list of all of them
    /// (drawings included while the answer stays small).
    func avatarAnswer(query: [String: String]) -> (status: Int, body: [String: Any]) {
        guard let genValue = Self.decimal(query["gen"], maxDigits: 6) else { return (400, FloatMobileError.badRequest.body) }
        let generations = env.avatars?.list() ?? []
        if let gen = genValue {
            guard let found = generations.first(where: { $0.gen == Int(gen) }) else { return (404, FloatMobileError.notFound.body) }
            return (200, ["generation": found.json()])
        }
        var budget = 160 * 1024
        let rows = generations.reversed().map { generation -> [String: Any] in
            let bytes = FloatAvatarShape.summary(generation.drawing)["bytes"] as? Int ?? Int.max
            let include = bytes <= budget
            if include { budget -= bytes }
            return generation.json(includeShape: include)
        }
        return (200, ["current": generations.last.map { $0.json() } ?? NSNull(), "generations": rows])
    }

    static let practiceDefaultLimit = 20
    static let practiceMaxLimit = 100

    /// `GET /v1/practice?session=<role>&limit=N`: the role's stage, how many records the next stage needs, and the
    /// newest records (titles masked again on the way out). No scores, no other roles.
    func practiceAnswer(query: [String: String]) -> (status: Int, body: [String: Any]) {
        guard let role = query["session"], FloatPracticeRules.isValidSession(role) else { return (400, FloatMobileError.badRequest.body) }
        guard let limitValue = Self.decimal(query["limit"], maxDigits: 6) else { return (400, FloatMobileError.badRequest.body) }
        let limit = min(max(limitValue.map { Int($0) } ?? Self.practiceDefaultLimit, 1), Self.practiceMaxLimit)
        let records = env.practice?.records(role) ?? []
        let status = env.practice?.status(role)
            ?? .init(stage: 1, stageName: FloatPracticeRules.stageName(1),
                     nextAt: FloatPracticeRules.remaining(score: 0, stage: 1, thresholds: FloatPracticeRules.defaultThresholds), score: 0)
        let rows = records.suffix(limit).reversed().map { record -> [String: Any] in
            var row = record.json()
            row["title"] = FloatPracticeRules.maskedTitle(record.title, scrub: env.scrub)
            return row
        }
        return (200, ["stage": status.stage, "stageName": status.stageName,
                      "nextAt": status.nextAt.map { $0 as Any } ?? NSNull(), "records": rows])
    }

    func asksMessage() -> [String: Any] {
        let decisions = env.chat.map { FloatMobileDecisions.list(file: $0.config.decisions, includeAnswered: false) } ?? []
        return ["t": "asks", "asks": env.asks.list(now: env.now()), "decisions": decisions]
    }

    /// A change stamp for the asks topic: the registry revision and the decisions file's size and date.
    func asksStamp() -> String {
        var stamp = String(env.asks.currentRevision)
        if let file = env.chat?.config.decisions, let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) {
            stamp += "-\((attributes[.size] as? NSNumber)?.intValue ?? 0)-\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }
        return stamp
    }

    static func decimal(_ text: String?, maxDigits: Int) -> UInt64?? {
        guard let text else { return .some(nil) }
        guard !text.isEmpty, text.count <= maxDigits, text.allSatisfy({ ("0"..."9").contains($0) }), let value = UInt64(text) else { return nil }
        return .some(value)
    }

    /// GET /v1/panes/{id}/text?scope=visible|tail&lines=N (§10.2).
    func paneTextAnswer(paneID: String, query: [String: String]) -> (status: Int, body: [String: Any]) {
        let bad = (400, FloatMobileError.badRequest.body)
        guard FloatMobileText.isValidPaneID(paneID), let scope = FloatMobileText.Scope(rawValue: query["scope"] ?? "visible"),
              let linesValue = Self.decimal(query["lines"], maxDigits: 4) else { return bad }
        if scope == .visible, linesValue != nil { return bad }
        let lines = linesValue.map { Int($0) } ?? FloatMobileText.defaultTailLines
        guard (1...FloatMobileText.maxTailLines).contains(lines) else { return bad }
        guard let raw = env.paneText(paneID, scope) else { return (404, FloatMobileError.notFound.body) }
        let shown = FloatMobileText.shown(raw, scope: scope, lines: lines, scrub: env.scrub)
        return (200, ["pane": paneID, "scope": scope.rawValue, "hash": shown.hash, "text": shown.text,
                      "redacted": shown.redacted, "truncated": shown.truncated])
    }

    /// GET /v1/events?cursor=<c>&limit=N (§10.3).
    func eventsAnswer(query: [String: String]) -> (status: Int, body: [String: Any]) {
        guard let cursorValue = Self.decimal(query["cursor"], maxDigits: 19), let limitValue = Self.decimal(query["limit"], maxDigits: 3)
        else { return (400, FloatMobileError.badRequest.body) }
        let limit = limitValue.map { Int($0) } ?? 100
        guard (1...500).contains(limit) else { return (400, FloatMobileError.badRequest.body) }
        let page = env.events(cursorValue ?? 0, limit)
        return (200, ["cursor": String(page.next), "rotated": page.rotated,
                      "events": page.lines.compactMap { FloatMobileText.event(line: $0, scrub: env.scrub) }])
    }

    /// The `panes` topic rows: the GET /v1/panes fields plus, when asked, each card's last lines.
    func panesMessage(tail: Int) -> [String: Any] {
        var rows = mobilePaneRows()
        if tail > 0 {
            rows = rows.map { row in
                var row = row
                if let id = row["paneID"] as? String, FloatMobileText.isValidPaneID(id), let raw = env.paneText(id, .visible) {
                    let shown = FloatMobileText.shown(raw, scope: .tail, lines: tail, maxBytes: FloatMobileText.maxCardBytes, scrub: env.scrub)
                    row["tail"] = shown.text
                    row["tailRedacted"] = shown.redacted
                } else {
                    row["tail"] = NSNull()
                }
                return row
            }
        }
        return ["t": "panes", "panes": rows]
    }

    /// The pane fields a phone gets: no e-mail, working folder or Claude session id. Every text field is
    /// masked like pane text (a shell can put a whole command line, token and all, in a window title).
    static func mobilePane(_ row: [String: Any], scrub: (String) -> String) -> [String: Any] {
        let keep = ["paneID", "title", "windowTitle", "isController", "role", "sessionName", "state", "crashed", "busy",
                    "subagents", "profileID", "profileName", "authFailing", "tokens1h", "quota"]
        var out: [String: Any] = [:]
        for key in keep {
            if let text = row[key] as? String, key != "paneID" {
                out[key] = FloatMobileText.redact(text, scrub: scrub).text
            } else {
                out[key] = row[key] ?? NSNull()
            }
        }
        out["claudeRunning"] = row["claude_running"] ?? false
        return out
    }

    private func seal(_ status: Int, _ object: [String: Any], session: FloatMobileSession, seq: UInt64) -> FloatMobileResponse {
        let plain = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return sealRaw(status, plain, session: session, seq: seq)
    }

    /// Seals bytes as they are (office.json goes out unchanged, never re-serialized).
    private func sealRaw(_ status: Int, _ plain: Data, session: FloatMobileSession, seq: UInt64) -> FloatMobileResponse {
        guard let body = FloatMobileProtocol.seal(plain, key: session.keys.m2c, direction: .m2c, channel: .http,
                                                  session: session.id, seq: seq) else { return .error(.internalError) }
        return FloatMobileResponse(status: status, headers: [("Content-Type", "application/octet-stream"), ("X-FT-Seq", String(seq))],
                                   body: body)
    }

    // MARK: WebSocket messages

    enum WSResult: Equatable {
        case reply(Data)
        case none
        case close(UInt16)
    }

    /// One binary message from the phone: uint64 seq ‖ sealed JSON. Returns the sealed answer frame payload.
    func wsMessage(_ message: Data, session: FloatMobileSession) -> WSResult {
        let now = env.now()
        guard message.count >= 8 + 16 else { return .close(1008) }
        let seq = message.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let alive = locked { () -> Bool in
            guard sessions[session.id] === session, session.isAlive(now: now), session.accept(seq: seq) else { return false }
            guard books[session.device, default: .init()].allowRequest(now: now) else { return false }
            session.lastUsed = now
            lastSeen[session.device] = now
            return true
        }
        guard alive,
              let opened = FloatMobileProtocol.open(Data(message.dropFirst(8)), key: session.keys.c2m, direction: .c2m, channel: .ws,
                                                    session: session.id, seq: seq),
              let object = (try? JSONSerialization.jsonObject(with: opened)) as? [String: Any],
              let type = object["t"] as? String else { return .close(1008) }
        switch type {
        case "hello":
            return wsSend(["t": "hello", "v": FloatMobileProtocol.version, "device": session.device, "server": "floaterm"], session: session)
        case "ping":
            var answer: [String: Any] = ["t": "pong"]
            if let id = object["id"] as? NSNumber { answer["id"] = id }
            return wsSend(answer, session: session)
        case "sub":
            return subscribe(object, session: session)
        case "unsub":
            let topic = object["topic"] as? String
            locked {
                switch topic {
                case "events": session.subscriptions.events = nil
                case "panes": session.subscriptions.panes = nil
                case "pane": session.subscriptions.pane = nil
                case "chat": session.subscriptions.chat = nil
                case "asks": session.subscriptions.asks = nil
                case "alerts": session.subscriptions.alerts = nil
                case "hub": session.subscriptions.hub = nil
                default: break
                }
            }
            return .none
        default:
            return wsSend(["t": "error", "code": FloatMobileError.notImplemented.rawValue, "message": FloatMobileError.notImplemented.message],
                          session: session)
        }
    }

    private func wsError(_ error: FloatMobileError, session: FloatMobileSession) -> WSResult {
        wsSend(["t": "error", "code": error.rawValue, "message": error.message], session: session)
    }

    /// `{"t":"sub", ...}`: `pane` and `panes` answer at once with their first message; `events` starts
    /// at the given cursor (or the feed's end) and is delivered by `wsTick`.
    private func subscribe(_ object: [String: Any], session: FloatMobileSession) -> WSResult {
        let now = env.now()
        switch object["topic"] as? String {
        case "events":
            var cursor = env.eventsEnd()
            if let text = object["cursor"] as? String {
                guard let value = Self.decimal(text, maxDigits: 19), let value else { return wsError(.badRequest, session: session) }
                cursor = value
            }
            locked {
                session.subscriptions.events = cursor
                session.subscriptions.eventsCheckedAt = nil
            }
            return .none
        case "panes":
            let tail = (object["tail"] as? NSNumber)?.intValue ?? 0
            guard (0...FloatMobileText.maxCardLines).contains(tail) else { return wsError(.badRequest, session: session) }
            locked { session.subscriptions.panes = (tail, now) }
            return wsFrame(panesMessage(tail: tail), session: session)
        case "pane":
            guard let paneID = object["pane"] as? String, FloatMobileText.isValidPaneID(paneID),
                  let scope = FloatMobileText.Scope(rawValue: object["scope"] as? String ?? "visible") else {
                return wsError(.badRequest, session: session)
            }
            let lines = (object["lines"] as? NSNumber)?.intValue ?? FloatMobileText.defaultTailLines
            guard (1...FloatMobileText.maxTailLines).contains(lines) else { return wsError(.badRequest, session: session) }
            guard let raw = env.paneText(paneID, scope) else {
                locked { session.subscriptions.pane = nil }
                return wsError(.notFound, session: session)
            }
            let shown = FloatMobileText.shown(raw, scope: scope, lines: lines, scrub: env.scrub)
            locked {
                session.subscriptions.pane = .init(id: paneID, scope: scope, lines: lines, hash: shown.hash, sentAt: now, checkedAt: now)
            }
            return wsFrame(Self.paneMessage(paneID, shown), session: session)
        case "chat":
            guard let chat = env.chat else { return wsError(.unavailable, session: session) }
            let end = chat.fileSize(chat.config.chat)
            var cursor = end
            if let text = object["cursor"] as? String {
                guard let value = Self.decimal(text, maxDigits: 19), let value else { return wsError(.badRequest, session: session) }
                cursor = min(value, end)
            }
            locked {
                session.subscriptions.chat = cursor
                session.subscriptions.chatCheckedAt = nil
            }
            return .none
        case "asks":
            let stamp = asksStamp()
            locked {
                session.subscriptions.asks = stamp
                session.subscriptions.asksCheckedAt = now
            }
            return wsFrame(asksMessage(), session: session)
        case "alerts":
            guard let alerts = env.alerts else { return wsError(.unavailable, session: session) }
            let end = alerts.end()
            var cursor = end
            if let text = object["cursor"] as? String {
                guard let value = Self.decimal(text, maxDigits: 19), let value else { return wsError(.badRequest, session: session) }
                cursor = min(value, end)
            }
            locked {
                session.subscriptions.alerts = cursor
                session.subscriptions.alertsCheckedAt = nil
            }
            return .none
        case "hub":
            // The sessions room live. Without a cursor it starts at the hub's current end.
            let cursor: FloatHubReader.Position
            if let text = object["cursor"] as? String {
                guard let value = FloatHubReader.Position(text: text) else { return wsError(.badRequest, session: session) }
                cursor = value
            } else {
                guard case .success(let end) = FloatHubReader.end(env.hub, owner: env.hubOwner) else {
                    return wsError(.internalError, session: session)
                }
                cursor = end
            }
            locked {
                session.subscriptions.hub = cursor
                session.subscriptions.hubStamp = nil
                session.subscriptions.hubCheckedAt = nil
            }
            return .none
        default:
            return wsError(.notImplemented, session: session)
        }
    }

    static func paneMessage(_ paneID: String, _ shown: FloatMobileText.Shown) -> [String: Any] {
        ["t": "pane", "pane": paneID, "hash": shown.hash, "text": shown.text, "redacted": shown.redacted, "truncated": shown.truncated]
    }

    /// Seals `object`, or answers `too_large` when it would not fit one WebSocket message.
    private func wsFrame(_ object: [String: Any], session: FloatMobileSession) -> WSResult {
        let size = (try? JSONSerialization.data(withJSONObject: object))?.count ?? Int.max
        guard size <= FloatMobileProtocol.maxWSMessage - 64 else { return wsError(.tooLarge, session: session) }
        return wsSend(object, session: session)
    }

    /// Called by the WebSocket loop about every quarter second: what the subscriptions owe the phone now.
    /// Throttled per topic (FloatMobileSubscriptions), so calling it more often sends nothing extra.
    func wsTick(_ session: FloatMobileSession) -> [Data] {
        let now = env.now()
        let subs = locked { session.subscriptions }
        var out: [Data] = []
        func push(_ result: WSResult) { if case .reply(let data) = result { out.append(data) } }

        if let revision = settings.revision(now: now) {
            let send = locked { () -> Bool in
                guard session.settingsRevision != revision else { return false }
                session.settingsRevision = revision
                return true
            }
            if send { push(wsFrame(["t": "settings_changed", "revision": revision], session: session)) }
        }
        let checkTodos = locked { () -> Bool in
            guard now.timeIntervalSince(session.todosCheckedAt ?? .distantPast) >= 1 else { return false }
            session.todosCheckedAt = now
            return true
        }
        if let todos = env.todos, checkTodos {
            let fingerprint = todos.fingerprint()
            let changed = locked { () -> Bool in
                session.todosCheckedAt = now
                guard session.todosFingerprint != fingerprint else { return false }
                session.todosFingerprint = fingerprint
                return true
            }
            if changed { push(wsFrame(["t": "todos_changed"], session: session)) }
        }
        guard !subs.isEmpty else { return out }

        if let pane = subs.pane, now.timeIntervalSince(pane.checkedAt ?? .distantPast) >= FloatMobileSubscriptions.paneEvery {
            locked { session.subscriptions.pane?.checkedAt = now }
            if let raw = env.paneText(pane.id, pane.scope) {
                let shown = FloatMobileText.shown(raw, scope: pane.scope, lines: pane.lines, scrub: env.scrub)
                if shown.hash != pane.hash {
                    let current = locked { () -> Bool in
                        guard session.subscriptions.pane?.id == pane.id else { return false }
                        session.subscriptions.pane?.hash = shown.hash
                        session.subscriptions.pane?.sentAt = now
                        return true
                    }
                    if current { push(wsFrame(Self.paneMessage(pane.id, shown), session: session)) }
                }
            } else {
                // The pane closed: say so once and drop the subscription.
                locked { session.subscriptions.pane = nil }
                push(wsError(.notFound, session: session))
            }
        }
        if let panes = subs.panes, now.timeIntervalSince(panes.sentAt ?? .distantPast) >= FloatMobileSubscriptions.panesEvery {
            locked { if session.subscriptions.panes != nil { session.subscriptions.panes?.sentAt = now } }
            push(wsFrame(panesMessage(tail: panes.tail), session: session))
        }
        if let cursor = subs.events, now.timeIntervalSince(subs.eventsCheckedAt ?? .distantPast) >= FloatMobileSubscriptions.eventsEvery {
            let page = env.events(cursor, FloatMobileSubscriptions.eventsPerTick)
            let start = page.rotated ? 0 : cursor
            let cursors = FloatMobileText.cursors(lines: page.lines, start: start, next: page.next)
            locked {
                session.subscriptions.eventsCheckedAt = now
                if session.subscriptions.events == cursor { session.subscriptions.events = page.next }
            }
            for (line, next) in zip(page.lines, cursors) {
                guard let event = FloatMobileText.event(line: line, scrub: env.scrub) else { continue }
                push(wsFrame(["t": "event", "cursor": String(next), "event": event], session: session))
            }
        }
        if let cursor = subs.chat, let chat = env.chat,
           now.timeIntervalSince(subs.chatCheckedAt ?? .distantPast) >= FloatMobileSubscriptions.chatEvery {
            let items = chat.after(cursor: cursor, limit: FloatMobileSubscriptions.chatPerTick)
            locked {
                session.subscriptions.chatCheckedAt = now
                if session.subscriptions.chat == cursor, let last = items.last { session.subscriptions.chat = last.end }
            }
            for item in items { push(wsFrame(["t": "chat", "cursor": String(item.end), "message": item.message], session: session)) }
        }
        if let cursor = subs.alerts, let alerts = env.alerts,
           now.timeIntervalSince(subs.alertsCheckedAt ?? .distantPast) >= FloatMobileSubscriptions.alertsEvery {
            let items = alerts.after(cursor: cursor, limit: FloatMobileSubscriptions.alertsPerTick)
            locked {
                session.subscriptions.alertsCheckedAt = now
                if session.subscriptions.alerts == cursor, let last = items.last { session.subscriptions.alerts = last.end }
            }
            for item in items { push(wsFrame(["t": "alert", "cursor": String(item.end), "alert": item.row.json()], session: session)) }
        }
        if let cursor = subs.hub, now.timeIntervalSince(subs.hubCheckedAt ?? .distantPast) >= FloatMobileSubscriptions.hubEvery {
            hubStep(session, cursor: cursor, stamp: subs.hubStamp, now: now).forEach(push)
        }
        if let stamp = subs.asks, now.timeIntervalSince(subs.asksCheckedAt ?? .distantPast) >= FloatMobileSubscriptions.asksEvery {
            let current = asksStamp()
            locked {
                session.subscriptions.asksCheckedAt = now
                if session.subscriptions.asks != nil { session.subscriptions.asks = current }
            }
            if current != stamp { push(wsFrame(asksMessage(), session: session)) }
        }
        return out
    }

    /// One `hub` topic check: an fstat of the current hub file; the files are read only when its inode or size
    /// changed since the last read (or the last read left rows over). At most 50 rows, oldest first, each masked as
    /// in GET /v1/rooms/sessions with the cursor just after it.
    private func hubStep(_ session: FloatMobileSession, cursor: FloatHubReader.Position, stamp: String?, now: Date) -> [WSResult] {
        let current = FloatHubReader.stamp(env.hub)
        guard current != stamp else {
            locked { session.subscriptions.hubCheckedAt = now }
            return []
        }
        let result = FloatHubReader.read(env.hub, .after(cursor, limit: FloatMobileSubscriptions.hubPerTick), scrub: env.scrub,
                                         owner: env.hubOwner, didRead: env.hubReads)
        switch result {
        case .success(let answer):
            let mine = locked { () -> Bool in
                session.subscriptions.hubCheckedAt = now
                guard session.subscriptions.hub == cursor else { return false }
                session.subscriptions.hub = answer.cursor
                session.subscriptions.hubStamp = answer.more ? nil : current
                return true
            }
            guard mine else { return [] }
            return answer.items.map { wsFrame(["t": "hub", "cursor": $0.after.text, "message": $0.message], session: session) }
        case .failure(.badRequest):
            // The file shrank under the cursor without a rotation: carry on from its end.
            let end = try? FloatHubReader.end(env.hub, owner: env.hubOwner).get()
            locked {
                session.subscriptions.hubCheckedAt = now
                if session.subscriptions.hub == cursor, let end { session.subscriptions.hub = end }
            }
            return []
        case .failure(.rotationInProgress):
            // Cursor and stamp stay as they were (the stamp differs from the file now), so the next tick reads again.
            locked { session.subscriptions.hubCheckedAt = now }
            return []
        case .failure(.file):
            // An unsafe file sends nothing; it is looked at again when it changes.
            locked {
                session.subscriptions.hubCheckedAt = now
                session.subscriptions.hubStamp = current
            }
            return []
        }
    }

    /// Seals one Mac → phone message with the session's own WebSocket counter.
    func wsSend(_ object: [String: Any], session: FloatMobileSession) -> WSResult {
        let seq = locked { () -> UInt64 in
            session.wsSeq += 1
            return session.wsSeq
        }
        guard let plain = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let sealed = FloatMobileProtocol.seal(plain, key: session.keys.m2c, direction: .m2c, channel: .ws, session: session.id, seq: seq)
        else { return .close(1011) }
        var prefix = seq.bigEndian
        return .reply(Data(bytes: &prefix, count: 8) + sealed)
    }

    /// True while the session (and its device) may keep its WebSocket.
    func sessionIsLive(_ session: FloatMobileSession) -> Bool {
        let now = env.now()
        return locked {
            sessions[session.id] === session && (deviceLocked(session.device).map { !$0.isExpired(now: now) } ?? false)
        }
    }

    /// Resource admission only; handle still performs every signature, grade and replay check.
    func beginLargeUpload(_ head: FloatMobileRequest) -> Result<Bool, FloatMobileError> {
        let now = env.now()
        return locked {
            guard let deviceID = head.header("x-ft-device"), let device = deviceLocked(deviceID),
                  !device.isExpired(now: now), let sessionID = head.header("x-ft-session"), !sessionID.isEmpty,
                  let session = sessions[sessionID], session.device == deviceID, session.isAlive(now: now) else {
                return .success(false)
            }
            guard !largeUploadInFlight else { return .failure(.rateLimited) }
            largeUploadInFlight = true
            return .success(true)
        }
    }

    func endLargeUpload() { locked { largeUploadInFlight = false } }

    func wsClosed(_ session: FloatMobileSession, connection: FloatMobileConnection) {
        locked { if session.socket === connection { session.socket = nil } }
        env.record("mobile_ws_close", ["by": "mobile:" + session.device.prefix(8)])
    }
}

// MARK: Listener

/// Tailnet-only TCP listener (plain BSD socket bound to the one tailnet address, like the peer messenger's):
/// at most 8 connections, 2 per address; one HTTP request per connection, or one WebSocket.
final class FloatMobileListener {
    static let readDeadline: TimeInterval = 10
    static let pingEvery: TimeInterval = 30
    static let idleLimit: TimeInterval = 90

    let address: String
    let port: UInt16
    let gate = FloatPeerConnectionGate()
    private weak var server: FloatMobileServer?
    private let queue = DispatchQueue(label: "do.float.term.mobile.listener")
    private let workers = DispatchQueue(label: "do.float.term.mobile.connections", attributes: .concurrent)
    private var source: DispatchSourceRead?

    init(address: String, port: UInt16, server: FloatMobileServer) {
        self.address = address
        self.port = port
        self.server = server
    }

    var isRunning: Bool { source != nil }

    /// Refuses anything but a tailnet IPv4 address (never 0.0.0.0, loopback or LAN).
    func start() -> Bool {
        guard source == nil, FloatPeerTailnet.isTailnetIPv4(address), port > 0 else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else { close(fd); return false }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            close(fd)
            return false
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAll(fd) }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
        return true
    }

    func stop() {
        source?.cancel()
        source = nil
    }

    private func acceptAll(_ fd: Int32) {
        while true {
            var peer = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &length) }
            }
            guard client >= 0 else { return }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let ip = inet_ntop(AF_INET, &peer.sin_addr, &text, socklen_t(INET_ADDRSTRLEN)).map { _ in String(cString: text) } ?? ""
            guard FloatPeerTailnet.isTailnetIPv4(ip), gate.enter(ip), let server else {
                close(client)
                continue
            }
            let gate = self.gate
            workers.async {
                Self.serve(client, ip: ip, server: server)
                gate.leave(ip)
            }
        }
    }

    /// Serves one accepted socket to the end and closes it. Public to tests (they hand in one end of a socketpair).
    static func serve(_ client: Int32, ip: String, server: FloatMobileServer) {
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
        let connection = FloatMobileConnection(fd: client, address: ip)
        server.register(connection)
        defer {
            server.unregister(connection)
            connection.close()
        }
        let request: FloatMobileRequest
        switch readRequest(client, deadline: Date().addingTimeInterval(readDeadline), server: server) {
        case .success(let parsed): request = parsed
        case .failure(let error):
            if error != .unavailable { connection.write(FloatMobileResponse.error(error).serialized()) }
            return
        }
        switch server.handle(request, remoteIP: ip, connection: connection) {
        case .response(let response):
            connection.write(response.serialized())
        case .upgrade(let response, let session):
            guard connection.write(response.serialized()) else { return }
            webSocketLoop(connection, session: session, server: server)
            server.wsClosed(session, connection: connection)
        }
    }

    /// Reads one request within the deadline; `.unavailable` means the peer went away (nothing to answer).
    static func readRequest(_ fd: Int32, deadline: Date, server: FloatMobileServer? = nil) -> Result<FloatMobileRequest, FloatMobileError> {
        var effectiveDeadline = deadline
        var largeWindow = false
        defer { if largeWindow { server?.endLargeUpload() } }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var headRead = false
        var limit = FloatMobileProtocol.maxHeaderBytes + 1
        while true {
            if !headRead {
                switch FloatMobileRequest.parseHead(data) {
                case .needMore: break
                case .invalid(let error): return .failure(error)
                case .done(let head, let headerLength, let contentLength):
                    if head.method == "POST", head.target == "/v1/chat/files" {
                        switch server?.beginLargeUpload(head) ?? .success(false) {
                        case .failure(let error): return .failure(error)
                        case .success(let granted): largeWindow = granted
                        }
                        if largeWindow { effectiveDeadline = deadline.addingTimeInterval(110) }
                    }
                    let bodyCap = largeWindow ? FloatMobileChat.maxFileBody : FloatMobileProtocol.maxBodyBytes
                    guard contentLength <= bodyCap else { return .failure(.tooLarge) }
                    limit = headerLength + contentLength
                    headRead = true
                }
            }
            if headRead, data.count == limit {
                return FloatMobileRequest.parse(data) ?? .failure(.badRequest)
            }
            guard data.count < limit else { return .failure(.tooLarge) }
            let wait = FloatPeerListener.remaining(effectiveDeadline)
            guard wait > 0 else { return .failure(data.isEmpty ? .unavailable : .badRequest) }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, wait)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { return .failure(data.isEmpty ? .unavailable : .badRequest) }
            let count = read(fd, &buffer, min(headRead ? buffer.count : 1, limit - data.count))
            if count < 0, errno == EAGAIN || errno == EINTR { continue }
            guard count > 0 else { return .failure(.unavailable) }
            data.append(contentsOf: buffer[0..<count])
        }
    }

    /// Reads client frames until close, revoke, idle timeout or a protocol error; pings every 30 s.
    static func webSocketLoop(_ connection: FloatMobileConnection, session: FloatMobileSession, server: FloatMobileServer,
                              pingEvery: TimeInterval = pingEvery, idleLimit: TimeInterval = idleLimit) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var lastFrame = Date()
        var lastPing = Date()
        func close(_ code: UInt16) { connection.write(FloatMobileWebSocket.closeFrame(code), timeout: 2) }
        while true {
            guard server.sessionIsLive(session), !connection.isCut else { return close(1008) }
            while true {
                switch FloatMobileWebSocket.decode(data) {
                case .needMore:
                    break
                case .fail(let code):
                    return close(code)
                case .frame(let frame, let consumed):
                    data.removeFirst(consumed)
                    lastFrame = Date()
                    switch frame.opcode {
                    case .binary where frame.fin:
                        switch server.wsMessage(frame.payload, session: session) {
                        case .reply(let payload):
                            // A frame cut short leaves the stream unreadable: stop.
                            guard connection.write(FloatMobileWebSocket.encode(.binary, payload)) else { return }
                        case .none: break
                        case .close(let code): return close(code)
                        }
                    case .ping:
                        guard connection.write(FloatMobileWebSocket.encode(.pong, frame.payload)) else { return }
                    case .pong:
                        break
                    case .close:
                        return close(1000)
                    default:
                        // Text frames and fragments are not part of the protocol.
                        return close(1003)
                    }
                    continue
                }
                break
            }
            for payload in server.wsTick(session) {
                guard connection.write(FloatMobileWebSocket.encode(.binary, payload)) else { return }
            }
            let now = Date()
            if now.timeIntervalSince(lastFrame) >= idleLimit { return close(1001) }
            if now.timeIntervalSince(lastPing) >= pingEvery {
                guard connection.write(FloatMobileWebSocket.encode(.ping, Data())) else { return }
                lastPing = now
            }
            var poller = pollfd(fd: connection.fd, events: Int16(POLLIN), revents: 0)
            // A quarter second, so subscriptions (throttled in wsTick) go out on time.
            let wait = Int32(min(pingEvery, 0.25) * 1000)
            let ready = poll(&poller, 1, wait)
            if ready < 0, errno == EINTR { continue }
            if ready == 0 { continue }
            guard ready > 0 else { return }
            let count = read(connection.fd, &buffer, buffer.count)
            if count < 0, errno == EAGAIN || errno == EINTR { continue }
            guard count > 0 else { return }
            data.append(contentsOf: buffer[0..<count])
            guard data.count <= FloatMobileProtocol.maxWSMessage + 14 else { return close(1009) }
        }
    }
}
