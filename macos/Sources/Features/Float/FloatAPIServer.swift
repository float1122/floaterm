import AppKit
import Foundation
import OSLog

/// The local app API (docs/floaterm/API.md): HTTP/1.1 on 127.0.0.1:47823 and on `api.sock` (owner-only) in the
/// support folder. Listens only while at least one app is connected in Settings ▸ 연결된 앱; never on another
/// address. Request rules live in FloatAPIService; tools run on the main thread through FloatAPIDispatch.
final class FloatAPIServer {
    static let shared = FloatAPIServer()

    private static let logger = Logger(subsystem: "do.float.term", category: "api")
    static let readDeadline: TimeInterval = 10
    /// A connection that has sent nothing this long is dropped (its pre-auth slot frees early).
    static let firstByteDeadline: TimeInterval = 2
    static let loopback = "127.0.0.1"
    static let loopback6 = "::1"
    /// How long a connection waits for a tool past its own timeout_ms (default 15 s), and at most.
    static let callSlack: TimeInterval = 30
    static let maxCallWait: TimeInterval = 11 * 60
    /// The owner has this long to answer a per-call question.
    static let askTimeout: TimeInterval = 120

    static var socketPath: String { FloatPaths.supportDirectory.appendingPathComponent("api.sock").path }
    /// {port, socket, apiVersion}: lets a local program find the API without guessing.
    static var discoveryURL: URL { FloatPaths.supportDirectory.appendingPathComponent("api.json") }

    let store: FloatAPIAppStore
    let registry: FloatAPIRegistry?
    let service: FloatAPIService
    private let queue = DispatchQueue(label: "do.float.term.api")
    private let workers = DispatchQueue(label: "do.float.term.api.connections", attributes: .concurrent)
    /// Every client is loopback. Each transport has its own pools (a pre-auth pool plus slots reserved for
    /// requests with a valid token), so a flood on the TCP port never reaches api.sock.
    private let tcpSlots = FloatAPIConnectionSlots()
    private let unixSlots = FloatAPIConnectionSlots()
    /// The external port has its own pools: a flood through the owner's tunnel never reaches the local ones.
    private let externalSlots = FloatAPIConnectionSlots()
    /// 127.0.0.1:FloatAPIExternal.port, only while turned on and an internet app exists (never ::1: the tunnel
    /// on this Mac is told 127.0.0.1, and nothing else should reach it).
    private var externalSource: DispatchSourceRead?
    private var externalFailureLogged = false
    /// 127.0.0.1 and ::1: both are bound, so no other program can take [::1]:port and receive tokens from
    /// clients that resolve `localhost` to ::1 first. ::1 is never held without 127.0.0.1 (bindTCP).
    private var tcpSources: [DispatchSourceRead] = []
    /// Which of them are bound (true = ::1).
    private var tcpFamilies: Set<Bool> = []
    /// Addresses whose bind failure is already logged (true = ::1).
    private var tcpFailuresLogged: Set<Bool> = []
    private var unixSource: DispatchSourceRead?
    private var unixInode: ino_t = 0
    private var started = false
    /// Set on the queue at quit: no refresh after it writes api.json again.
    private var quitting = false

    init(store: FloatAPIAppStore = .shared) {
        self.store = store
        let overlay = Bundle.main.url(forResource: "tools", withExtension: "private.json").flatMap { try? Data(contentsOf: $0) }
        do {
            registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8), overlay: overlay)
        } catch {
            Self.logger.error("api registry not loaded: \(String(describing: error), privacy: .public)")
            registry = nil
        }
        service = FloatAPIService(Self.liveDependencies(store: store, registry: registry))
    }

    static func liveDependencies(store: FloatAPIAppStore, registry: FloatAPIRegistry?) -> FloatAPIService.Dependencies {
        var version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        if version.isEmpty { version = "dev" }
        return FloatAPIService.Dependencies(
            store: store,
            registry: { registry },
            isAvailable: { FloatAPIDispatch.handles($0) },
            execute: { tool, args, app, done in execute(tool: tool, args: args, app: app, done: done) },
            ask: { app, tool, args, done in
                DispatchQueue.main.async { FloatAPIOwnerAsk.ask(app: app, tool: tool, args: args, done: done) }
            },
            audit: { type, fields in DispatchQueue.main.async { FloatEvents.record(type, paneID: "api", fields: fields) } },
            askScrub: FloatAPIOwnerAsk.liveScrub,
            scrub: { text in
                let run = { FloatMobileText.redact(text, scrub: FloatSecretRegistry.shared.scrub).text }
                return Thread.isMainThread ? run() : DispatchQueue.main.sync(execute: run)
            },
            readEvents: { FloatEventLog.shared.read(since: $0, limit: $1) },
            eventsEnd: { FloatEventLog.shared.endOffset() },
            version: version)
    }

    /// Main thread work with the control socket's stall rule: a call the main thread has not started within
    /// FloatMainStallRules.busyReplyAfter is answered busy and never runs late.
    private static func execute(tool: FloatAPITool, args: [String: Any], app: FloatAPIApp,
                                done: @escaping (FloatAPIService.ToolResult) -> Void) {
        let ticket = FloatControlTicket()
        let once = FloatPeerOnce()
        let finish: (FloatAPIService.ToolResult) -> Void = { result in if once.claim() { done(result) } }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + FloatMainStallRules.busyReplyAfter) {
            guard ticket.expire() else { return }
            finish(.failure(.init(message: FloatMainStallRules.busyMessage(waited: FloatMainStallRules.busyReplyAfter))))
        }
        DispatchQueue.main.async {
            guard ticket.start() else { return }
            FloatAPIDispatch.run(tool: tool.name, args: args, app: app, completion: finish)
        }
    }

    // MARK: Lifecycle

    /// Main thread. Listens while apps exist; follows Settings changes. Never in the unit-test host.
    func start() {
        guard !FloatTerm.isUnitTestHost, !started else { return }
        started = true
        store.observe { [weak self] in self?.refresh() }
        refresh()
    }

    func refresh() {
        FloatAPIIssueTool.removeExpired(store.apps)
        let wanted = registry != nil && !store.apps.isEmpty
        let external = wanted && FloatAPIExternal.shouldListen(enabled: FloatAPIExternal.isEnabled, apps: store.apps, now: Date())
        queue.async { [weak self] in
            guard let self else { return }
            if wanted && !quitting {
                // Also retries a family that failed to bind before (::1 taken at launch, review L-A4).
                if tcpFamilies.count < 2 { startTCP() }
                if unixSource == nil || !unixIntact() { stopUnix(); startUnix() }
                if external { startExternal() } else { stopExternal() }
                writeDiscovery()
            } else {
                stopAll()
            }
        }
    }

    var isListening: Bool { queue.sync { !tcpSources.isEmpty || unixSource != nil } }
    /// True while the external port is open (Settings shows it).
    var isExternalListening: Bool { queue.sync { externalSource != nil } }

    func slots(for transport: FloatAPITransport) -> FloatAPIConnectionSlots {
        switch transport {
        case .unix: unixSlots
        case .tcp: tcpSlots
        case .external: externalSlots
        }
    }

    /// App quit: closes the listeners and removes api.json, so a client never finds a port Floaterm no longer holds.
    /// A crash or kill still leaves the file; its `pid` lets clients tell (docs/floaterm/API.md).
    /// Main thread. The file goes right here: no `queue.sync`, since a request on the queue may be waiting on main.
    func stopForQuit() {
        guard started else { return }
        try? FileManager.default.removeItem(at: Self.discoveryURL)
        queue.async { [weak self] in
            self?.quitting = true
            self?.stopAll()
        }
    }

    private func stopAll() {
        stopTCP()
        stopUnix()
        stopExternal()
        try? FileManager.default.removeItem(at: Self.discoveryURL)
    }

    private func writeDiscovery() {
        let object = Self.discovery(families: tcpFamilies, socket: unixSource == nil ? nil : Self.socketPath)
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        try? FloatPeerFiles.writePrivate(data, to: Self.discoveryURL)
    }

    /// Pure: api.json. The port is written only while 127.0.0.1 is held: clients connect there.
    /// `pid` is this process, so a client can check the file is not left over from a Floaterm that crashed.
    static func discovery(families: Set<Bool>, socket: String?,
                          pid: Int32 = ProcessInfo.processInfo.processIdentifier) -> [String: Any] {
        [
            "apiVersion": FloatAPIRegistry.apiVersion,
            "port": families.contains(false) ? Int(FloatAPIRegistry.port) : NSNull(),
            "socket": socket.map { $0 as Any } ?? NSNull(),
            "pid": Int(pid),
        ]
    }

    private func stopTCP() {
        tcpSources.forEach { $0.cancel() }
        tcpSources = []
        tcpFamilies = []
    }

    private func startTCP() {
        // ::1 is never held alone: a listener left from before goes, and 127.0.0.1 is bound first again.
        if !tcpFamilies.contains(false) { stopTCP() }
        let plan = Self.bindTCP(bound: tcpFamilies, port: FloatAPIRegistry.port)
        for failure in plan.failed where tcpFailuresLogged.insert(failure.ipv6).inserted {
            // Once per address while it keeps failing: refresh retries on every app list change.
            Self.logger.error("api tcp listener not started (\(failure.ipv6 ? "::1" : "127.0.0.1", privacy: .public)): errno \(failure.code, privacy: .public)")
        }
        for listener in plan.added {
            let fd = listener.fd
            tcpFailuresLogged.remove(listener.ipv6)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptAll(fd, transport: .tcp) }
            source.setCancelHandler { close(fd) }
            source.resume()
            tcpSources.append(source)
            tcpFamilies.insert(listener.ipv6)
        }
    }

    /// What startTCP binds (true = ::1).
    struct TCPPlan {
        var added: [(ipv6: Bool, fd: Int32)] = []
        var failed: [(ipv6: Bool, code: Int32)] = []
    }

    /// Pure apart from `bind` (injected in tests). `bound` is what is held now: nothing, or 127.0.0.1 and maybe
    /// ::1. Clients must connect to 127.0.0.1 (the TCP Host rule), so when it cannot be bound nothing is opened,
    /// ::1 included, and api.json gets no port: a program that took 127.0.0.1:port first would otherwise receive
    /// every token sent there.
    static func bindTCP(bound: Set<Bool>, port: UInt16,
                        bind: (Bool, UInt16) -> Int32? = { bindLoopback(ipv6: $0, port: $1) }) -> TCPPlan {
        var plan = TCPPlan()
        if !bound.contains(false) {
            guard let v4 = bind(false, port) else {
                plan.failed.append((false, errno))
                return plan
            }
            plan.added.append((false, v4))
        }
        if !bound.contains(true) {
            if let v6 = bind(true, port) { plan.added.append((true, v6)) } else { plan.failed.append((true, errno)) }
        }
        return plan
    }

    /// A listening, non-blocking socket on 127.0.0.1 or ::1 (IPv6 only, never 0.0.0.0 or ::), or nil.
    static func bindLoopback(ipv6: Bool, port: UInt16) -> Int32? {
        let fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let bound: Int32
        if ipv6 {
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            guard inet_pton(AF_INET6, loopback6, &addr.sin6_addr) == 1 else { close(fd); return nil }
            bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        } else {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            // Loopback only, never 0.0.0.0.
            guard inet_pton(AF_INET, loopback, &addr.sin_addr) == 1 else { close(fd); return nil }
            bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            let saved = errno
            close(fd)
            errno = saved
            return nil
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        return fd
    }

    private func startExternal() {
        guard externalSource == nil else { return }
        guard let fd = Self.bindLoopback(ipv6: false, port: FloatAPIExternal.port) else {
            if !externalFailureLogged {
                externalFailureLogged = true
                Self.logger.error("api external listener not started: errno \(errno, privacy: .public)")
            }
            return
        }
        externalFailureLogged = false
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAll(fd, transport: .external) }
        source.setCancelHandler { close(fd) }
        source.resume()
        externalSource = source
    }

    private func stopExternal() {
        externalSource?.cancel()
        externalSource = nil
    }

    private func unixIntact() -> Bool {
        var info = stat()
        return stat(Self.socketPath, &info) == 0 && info.st_ino == unixInode
    }

    private func stopUnix() {
        unixSource?.cancel()
        unixSource = nil
        if unixInode != 0, unixIntact() { unlink(Self.socketPath) }
        unixInode = 0
    }

    private func startUnix() {
        try? FloatPaths.ensureSupportDirectory()
        let path = Self.socketPath
        // Never take a live socket from another running Floaterm.
        guard !Self.isServed(path) else { return Self.logger.info("api socket already served; not taking over") }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        // Owner-only from the first moment the file exists.
        let oldMask = umask(0o077)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
        }
        umask(oldMask)
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            close(fd)
            return Self.logger.error("api socket bind/listen failed: \(errno, privacy: .public)")
        }
        chmod(path, 0o600)
        var info = stat()
        if stat(path, &info) == 0 { unixInode = info.st_ino }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAll(fd, transport: .unix) }
        source.setCancelHandler { close(fd) }
        source.resume()
        unixSource = source
    }

    private static func isServed(_ path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
        } == 0
    }

    private func acceptAll(_ fd: Int32, transport: FloatAPITransport) {
        while true {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            // api.sock: only this user's processes (the file is 600 too).
            guard transport != .unix || Self.peerIsSelf(client) else {
                close(client)
                continue
            }
            let slots = self.slots(for: transport)
            let ticket = slots.enter(peer: Self.peerKey(client, transport: transport)) { shutdown(client, SHUT_RDWR) }
            let service = self.service
            workers.async {
                Self.serve(client, transport: transport, service: service, slots: slots, ticket: ticket)
            }
        }
    }

    /// Who holds a connection, for sharing the pre-auth pool fairly: the peer's process on api.sock
    /// (LOCAL_PEERPID), one shared key for TCP (loopback gives no process).
    static func peerKey(_ fd: Int32, transport: FloatAPITransport) -> String {
        guard transport == .unix else { return transport.rawValue }
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 else { return "unix" }
        return "pid:\(pid)"
    }

    /// True when the Unix-socket peer runs as this user (getpeereid).
    static func peerIsSelf(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    // MARK: Connections

    /// Serves one accepted socket to the end and closes it (tests hand in one end of a socketpair). `slots` and
    /// `ticket`: the slot this connection holds (entered by the caller), released here before the socket closes.
    static func serve(_ client: Int32, transport: FloatAPITransport, service: FloatAPIService,
                      slots: FloatAPIConnectionSlots? = nil, ticket: FloatAPIConnectionSlots.Ticket? = nil) {
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
        let connection = FloatMobileConnection(fd: client, address: transport.rawValue)
        defer {
            // Leave first: a full pool may cut this connection only while its socket is still open.
            if let slots, let ticket { slots.leave(ticket) }
            close(client)
        }
        let request: FloatMobileRequest
        let now = Date()
        var firstByte: (() -> Void)?
        if let slots, let ticket { firstByte = { slots.started(ticket) } }
        switch readRequest(client, deadline: now.addingTimeInterval(readDeadline),
                           firstByteBy: now.addingTimeInterval(firstByteDeadline), onFirstByte: firstByte) {
        case .request(let parsed): request = parsed
        case .refused(let error):
            connection.write(FloatAPIService.wire(error.response))
            return
        case .gone:
            return
        }
        if let slots, let ticket, service.isAuthentic(request, transport: transport) { _ = slots.promote(ticket) }
        let semaphore = DispatchSemaphore(value: 0)
        let box = OutcomeBox()
        service.handle(request, transport: transport) { outcome in
            box.set(outcome)
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + callWait(request, service: service)) == .success, let outcome = box.get() else {
            connection.write(FloatAPIService.wire(FloatAPIError.timedOut.response))
            return
        }
        switch outcome {
        case .response(let response):
            connection.write(FloatAPIService.wire(response))
        case .stream(let head, var state):
            defer { service.streamClosed(state) }
            guard connection.write(FloatAPIService.streamHead(head)) else { return }
            while !connection.isCut {
                guard let chunk = service.streamStep(&state) else { return }
                if !chunk.isEmpty, !connection.write(chunk) { return }
                if peerClosed(client, wait: FloatAPIService.streamTick) { return }
            }
        }
    }

    /// How long a connection waits for its answer: the tool's fixed cap (FloatAPITimeouts, never the body's
    /// timeout_ms), the owner question when the tool's scope is dangerous, and slack; at most `maxCallWait`.
    /// Failed tokens are tarpitted for at most a few seconds, well inside this.
    static func callWait(_ request: FloatMobileRequest, service: FloatAPIService) -> TimeInterval {
        let path = request.path
        let tool: String
        if path.hasPrefix("/v1/tools/") {
            tool = String(path.dropFirst("/v1/tools/".count))
        } else if path == FloatAPIMCP.path, let name = FloatAPIMCP.toolName(in: request.body) {
            tool = name
        } else {
            return callSlack
        }
        return min(maxCallWait, FloatAPITimeouts.connectionWait(tool: tool, asks: service.mayAsk(tool: tool), askTimeout: askTimeout))
    }

    private final class OutcomeBox {
        private let lock = NSLock()
        private var value: FloatAPIService.Outcome?
        func set(_ outcome: FloatAPIService.Outcome) {
            lock.lock()
            if value == nil { value = outcome }
            lock.unlock()
        }
        func get() -> FloatAPIService.Outcome? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    /// Waits up to `wait` seconds; true when the client hung up (or sent more, which a stream never expects).
    private static func peerClosed(_ fd: Int32, wait: TimeInterval) -> Bool {
        var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&poller, 1, Int32(wait * 1000))
        guard ready > 0 else { return false }
        if poller.revents & Int16(POLLHUP | POLLERR) != 0 { return true }
        var byte: UInt8 = 0
        return read(fd, &byte, 1) <= 0
    }

    enum Read {
        case request(FloatMobileRequest)
        case refused(FloatAPIError)
        /// The client went away or sent nothing: nothing to answer.
        case gone
    }

    /// One request within the deadline. `firstByteBy`: the client must have sent something by then, or it is
    /// gone. `onFirstByte` runs once, when the first byte arrives.
    static func readRequest(_ fd: Int32, deadline: Date, firstByteBy: Date? = nil, onFirstByte: (() -> Void)? = nil) -> Read {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var limit = FloatAPIHTTP.maxHeaderBytes + 1
        var headRead = false
        while true {
            if !headRead {
                switch FloatAPIHTTP.parseHead(data) {
                case .needMore: break
                case .invalid(let error): return .refused(error)
                case .done(_, let headerLength, let contentLength):
                    limit = headerLength + contentLength
                    headRead = true
                }
            }
            if headRead, data.count == limit {
                switch FloatAPIHTTP.parse(data) {
                case .success(let request): return .request(request)
                case .failure(let error): return .refused(error)
                case nil: return .refused(.badRequest)
                }
            }
            guard data.count < limit else { return .refused(.tooLarge) }
            let wait = FloatPeerListener.remaining(data.isEmpty ? min(deadline, firstByteBy ?? deadline) : deadline)
            guard wait > 0 else { return data.isEmpty ? .gone : .refused(.badRequest) }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, wait)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { return data.isEmpty ? .gone : .refused(.badRequest) }
            // Byte by byte until the head is complete, so a pipelined second request is never read.
            let count = read(fd, &buffer, min(headRead ? buffer.count : 1, limit - data.count))
            if count < 0, errno == EAGAIN || errno == EINTR { continue }
            guard count > 0 else { return .gone }
            if data.isEmpty { onFirstByte?() }
            data.append(contentsOf: buffer[0..<count])
        }
    }
}

/// The owner question for a call of a scope the app must ask for every time.
enum FloatAPIOwnerAsk {
    /// How a question ended: allowed, denied (or unanswered), or never asked because it could not show the call
    /// faithfully.
    enum Verdict: Equatable {
        case allowed, denied, cannotShow
        case refused(String)
    }

    /// Only the in-app dispatcher can attach a typed approval. Incoming HTTP arguments are JSON.
    static let engineApprovalKey = "_approvedEngine"

    /// Pure: only the in-app Allow button (or a paired phone's), or a clear yes to the owner bot. The external
    /// link inbox never approves: any local program — the very apps this guards against — can write it.
    static func isApproval(_ answer: FloatOwnerQuestion.Answer?) -> Bool {
        switch answer {
        case .button(let index): index == 0
        case .bot(let text): FloatAssistant.isYes(text)
        case .link, .typed, .dismissed, .none: false
        }
    }

    struct PaneInfo: Equatable {
        var title: String
        var role: String?
    }

    /// The preset a preset_launch call names, as it stands now.
    struct PresetInfo: Equatable {
        var name: String
        var command: String
        var folder: String
        var profileID: String?
        /// Which preset it is, so one renamed into its place between the question and the run is not taken for it.
        var id: UUID? = nil
    }

    /// The permission dialog a pane_answer_prompt call answers: its command (policy text) and the label of the
    /// chosen option (nil when the dialog has no such option), both as on screen. The question masks them and
    /// refuses the call when masking would change them.
    struct PromptInfo: Equatable {
        var command: String
        var choiceLabel: String?
    }

    /// Longest value (argument or described thing) the owner can still read in full before allowing the call.
    static let shownLimit = 1000
    /// Longest whole question (UTF-16 units), so it still fits one Telegram message (4096) with its framing.
    static let summaryLimit = 3500
    /// Arguments any call may carry whether or not its schema lists them (still shown as `인자 key: value`).
    static let commonArgs: Set<String> = ["timeout_ms"]
    /// Arguments that are typed, run or sent as is; checked first, so a refusal names them.
    static let actedOn: [String: String] = [
        "pane_send_text": "text", "client_exec_start": "prompt", "job_handoff": "ticket", "remote_send": "msg", "remote_wake": "msg",
        "pane_open": "command", "preset_create": "command",
    ]

    /// Pure: true when the text carries control, invisible format, bidi or line/paragraph separator characters,
    /// or one of FloatInvisibleScalars (fillers, blanks, variation selectors).
    /// Only newline, return and tab pass; the question shows them as ⏎ and ⇥.
    /// U+FE0F right after an emoji base (❤️) is the one variation selector shown as is.
    static func hides(_ text: String) -> Bool {
        if FloatInvisibleScalars.hidesIn(text) { return true }
        return text.unicodeScalars.contains { scalar in
            if FloatInvisibleScalars.contains(scalar) { return false } // decided in context just above
            switch scalar.properties.generalCategory {
            case .control: return !["\n", "\r", "\t"].contains(scalar)
            case .format, .lineSeparator, .paragraphSeparator: return true
            default: return false
            }
        }
    }

    /// Pure: text the owner cannot read as is: hidden characters (`hides`), or text the mask changes. The owner
    /// never allows anything over a `[REDACTED]` or a hidden character they could not read. Shared by the
    /// connected-app question and the phone's permission answers (FloatPromptAnswer.phoneRefusal).
    static func unreadable(_ text: String, scrub: (String) -> String) -> Bool {
        hides(text) || scrub(text) != text
    }

    /// The question's mask: the secret registry, then FloatRedact, with canonical UUID tokens kept (a session,
    /// pane, preset or profile id is never a secret by its shape alone). Main thread or not.
    static let liveScrub: (String) -> String = { scrub($0) }

    static func scrub(_ text: String, compacted: Bool = false) -> String {
        let run = { scrub(text, registry: FloatSecretRegistry.shared, compacted: compacted) }
        return Thread.isMainThread ? run() : DispatchQueue.main.sync(execute: run)
    }

    static func scrub(_ text: String, registry: FloatSecretRegistry, compacted: Bool) -> String {
        FloatMobileText.redact(text, scrub: { value in
            let masked = registry.scrub(value)
            guard compacted, masked == value else { return masked }
            let secrets = registry.secrets.map { $0.precomposedStringWithCompatibilityMapping.filter { !$0.isWhitespace } }
                .filter { $0.count >= FloatSecretRegistry.minMaskedSecretLength }
            return FloatSecretSource.scrub(value, secrets: secrets)
        }, keepUUIDs: true, compacted: compacted).text
    }

    /// Pure: exactly a UUID (a pane, preset or profile id). The secret mask's long-run rule would hide it, and a
    /// UUID is never a secret, so it is shown as is.
    static func isUUID(_ text: String) -> Bool { text.count == 36 && UUID(uuidString: text) != nil }

    /// Pure: an argument value the question cannot show as is: too long, hidden characters, or changed by masking.
    static func unshowable(_ raw: String, scrub: (String) -> String) -> Bool {
        raw.count > shownLimit || hides(raw) || (!isUUID(raw) && scrub(raw) != raw)
    }

    /// Pure: every string inside an argument value (nested arrays and objects included, object keys too).
    private static func strings(in value: Any) -> [String] {
        switch value {
        case let text as String: return [text]
        case let list as [Any]: return list.flatMap { strings(in: $0) }
        case let object as [String: Any]: return object.flatMap { [$0.key] + strings(in: $0.value) }
        default: return []
        }
    }

    /// Pure: the argument the question cannot show faithfully, if any. Every argument is shown, so every one is
    /// checked: its name and every string in it must be plain (unshowable). The acted-on argument is checked
    /// first. Such calls are refused before the owner is asked, so what is allowed is exactly what runs.
    static func cannotShow(tool: String, args: [String: Any], scrub: (String) -> String = { $0 }) -> String? {
        let first = actedOn[tool]
        let keys = args.keys.sorted { a, b in a == first ? b != first : (b == first ? false : a < b) }
        return keys.first { key in
            key.count > shownLimit || hides(key) ||
                strings(in: args[key] ?? "").contains { unshowable($0, scrub: scrub) }
        }
    }

    /// Pure: one line. Return and newline both act as Enter in a pane, so both show as ⏎; tab shows as ⇥.
    static func oneLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: " ⏎ ").replacingOccurrences(of: "\r", with: " ⏎ ")
            .replacingOccurrences(of: "\n", with: " ⏎ ").replacingOccurrences(of: "\t", with: " ⇥ ")
    }

    /// Pure: an argument value as the question shows it, whole and on one line.
    static func render(_ value: Any, scrub: (String) -> String = { $0 }) -> String {
        switch value {
        case let text as String:
            if text.isEmpty { return "(빈 값)" }
            return isUUID(text) ? text : oneLine(scrub(text))
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            return number.stringValue
        case is NSNull:
            return "null"
        default:
            guard JSONSerialization.isValidJSONObject(value),
                  let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
            else { return "?" }
            return oneLine(String(decoding: data, as: UTF8.self))
        }
    }

    /// Pure: what the owner sees before allowing the call, or nil when it cannot show everything faithfully.
    /// Who and which tool; then every argument with its value, whole, each on one line (paths in full): the
    /// target pane's title and role, the text it types, runs or sends, the role it sets or clears, the preset it
    /// launches and that preset's command, the dialog and option it answers, force, and any other argument by
    /// name. Described things (pane title and role, preset, dialog) must be plain too, and masking must leave them
    /// as they are: the owner never allows a call over a `[REDACTED]` they could not read.
    static func summary(app: FloatAPIApp, tool: FloatAPITool, args: [String: Any] = [:], pane: PaneInfo? = nil,
                        preset: PresetInfo? = nil, prompt: PromptInfo? = nil, jobLog: URL? = nil,
                        handoff: FloatJobHandoff.Approval? = nil,
                        scrub: (String) -> String = { $0 }) -> String? {
        guard cannotShow(tool: tool.name, args: args, scrub: scrub) == nil else { return nil }
        // An argument the tool does not take is never shown in place of one it does (review L-A1).
        if let properties = tool.inputSchema["properties"] as? [String: Any],
           args.keys.contains(where: { properties[$0] == nil && !commonArgs.contains($0) }) {
            return nil
        }
        var lines = ["\(app.name) (\(app.id)) → \(tool.name) [\(tool.scope)]"]
        var shown: Set<String> = []
        var described: [String] = []
        func value(_ key: String) -> String? {
            guard let raw = args[key], !(raw is NSNull) else { return nil }
            shown.insert(key)
            return render(raw, scrub: scrub)
        }
        var masked = false
        func describe(_ text: String) -> String {
            let shown = scrub(text)
            if unreadable(text, scrub: scrub) { masked = true }
            described.append(shown)
            return oneLine(shown)
        }
        if let target = value("paneID") ?? value("pane") {
            let title = pane.map { $0.title.isEmpty ? "(제목 없음)" : describe($0.title) } ?? "(없는 패널)"
            let role = pane?.role.map { "역할 " + describe($0) } ?? "역할 없음"
            lines.append("패널: \(title) · \(role) · \(target)")
        }
        switch tool.name {
        case "pane_send_text":
            lines.append("입력: " + (value("text") ?? "(빈 글)"))
        case "pane_answer_prompt":
            // The owner must see what the choice allows; without the dialog there is nothing faithful to show.
            guard let prompt, let label = prompt.choiceLabel else { return nil }
            shown.insert("hash")
            lines.append("권한 창: " + describe(prompt.command))
            lines.append("선택: \(value("choice") ?? "?"). " + describe(label))
        case "client_exec_start":
            lines.append("폴더: \(value("cwd") ?? "(기본)") · 종류: \(value("kind") ?? "?") · 클라이언트: \(value("client") ?? "?")")
            lines.append("프롬프트: " + (value("prompt") ?? "(없음)"))
        case "job_handoff":
            guard let handoff, let name = value("engine"), args["ticket"] is String,
                  let ticket = value("ticket"),
                  handoff.argv.allSatisfy({ !unreadable($0, scrub: scrub) }) else { return nil }
            shown.insert("folder")
            lines.append("엔진: " + name)
            lines.append("폴더: " + describe(handoff.folder))
            lines.append("명령(argv): " + describe(render(handoff.argv)))
            let verifyArgv = FloatAltEngine.substituteArgv(handoff.verifyArgv, folder: handoff.folder)
            guard verifyArgv.allSatisfy({ !unreadable($0, scrub: scrub) }) else { return nil }
            lines.append("검증 명령(argv): " + describe(render(verifyArgv)))
            lines.append("티켓: " + ticket)
        case "job_view":
            let command = jobLog.map { describe(FloatJobViewTools.command(for: $0)) } ?? "(로그 없음)"
            lines.append("작업: \(value("job_id") ?? "?") · 명령: " + command)
            lines.append("열 곳(target): " + (value("target") ?? "tab"))
        case "peer_send":
            lines.append("피어: \(value("alias") ?? "?") · 제목: \(value("title") ?? "(없음)")")
            lines.append("본문: " + (value("body") ?? "(없음)"))
        case "remote_send", "remote_wake":
            lines.append("역할: \(value("role") ?? "?") · 글: \(value("msg") ?? "(빈 글)")")
        case "remote_cdp", "remote_replies":
            lines.append("호스트: " + (value("host") ?? "?"))
        case "pane_open", "preset_create":
            if tool.name == "pane_open", let engine = value("engine") {
                guard let preset else { return nil }
                lines.append("엔진: " + engine)
                lines.append("명령: " + describe(preset.command))
                _ = value("folder")
                lines.append("폴더: " + describe(preset.folder))
            } else {
                if let command = value("command") { lines.append("명령: " + command) }
                if let folder = value("folder") { lines.append("폴더: " + folder) }
            }
            if let name = value("name") { lines.append("이름: " + name) }
            if let profile = value("profileID") { lines.append("계정(profileID): " + profile) }
            if let save = value("savePreset") { lines.append("프리셋 저장(savePreset): " + save) }
            if let target = value("target") { lines.append("열 곳(target): " + target) }
        case "pane_set_role":
            // As the handler reads it: a trimmed string; nothing left, no role or a non-string clears it.
            let raw = (args["role"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            shown.insert("role")
            lines.append(raw.isEmpty ? "새 역할: (없음 — 역할을 지움)" : "새 역할: " + oneLine(raw))
            // An assistant role hands the pane the owner's logins and errands.
            if FloatAssistant.isAssistantRole(raw) {
                lines.append("⚠ 이 역할이면 이 패널은 비서 칸이 돼 (오너 로그인·심부름 권한)")
            }
        case "preset_launch":
            lines.append("프리셋: " + (value("preset") ?? "?"))
            if let preset {
                lines.append("프리셋 이름: " + describe(preset.name))
                lines.append("명령: " + (preset.command.isEmpty ? "(셸만)" : describe(preset.command)))
                lines.append("폴더: " + (preset.folder.isEmpty ? "(홈)" : describe(preset.folder)))
                lines.append("계정(profileID): " + (preset.profileID.map(describe) ?? "(기본)"))
            } else {
                lines.append("명령: (그런 프리셋 없음 — 실행되지 않음)")
            }
            if let target = value("target") { lines.append("열 곳(target): " + target) }
        default:
            break
        }
        if let force = value("force") { lines.append("강제(force): " + force) }
        for key in args.keys.sorted() where !shown.contains(key) {
            lines.append("인자 \(key): " + render(args[key] ?? NSNull(), scrub: scrub))
        }
        guard !masked, !described.contains(where: { $0.count > shownLimit || hides($0) }) else { return nil }
        // Whole, or not at all: a question longer than a chat message holds would show only part of the call.
        let text = lines.joined(separator: "\n")
        return text.utf16.count <= summaryLimit ? text : nil
    }

    /// Main thread: the pane an argument names, for the question.
    static func paneInfo(args: [String: Any]) -> PaneInfo? {
        guard let id = (args["paneID"] as? String) ?? (args["pane"] as? String),
              let surface = FloatControllerTools.surface(id) else { return nil }
        return PaneInfo(title: surface.title, role: FloatPaneRoleStore.shared.role(of: surface.id.uuidString))
    }

    /// Main thread: the preset a preset_launch call would start, resolved the way the handler resolves it.
    /// The command shown is the one FloatPresetLauncher.launch will run: the safe shape for an unverified preset.
    static func presetInfo(tool: String, args: [String: Any], store: FloatPresetStore = .shared) -> PresetInfo? {
        guard tool == "preset_launch" else { return nil }
        let key = (args["preset"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, case .success(let saved) = FloatControllerPresets.resolve(key, in: store.presets)
        else { return nil }
        let preset = store.launchable(saved).preset
        return PresetInfo(name: preset.name, command: preset.command, folder: preset.folder, profileID: preset.profileID, id: preset.id)
    }

    /// Main thread: the dialog a pane_answer_prompt call answers, only when it is the one its hash names.
    static func promptInfo(tool: String, args: [String: Any]) -> PromptInfo? {
        guard tool == "pane_answer_prompt", let paneID = args["paneID"] as? String, let hash = args["hash"] as? String,
              let current = FloatPermissionWatch.currentUnmasked(paneID: paneID), current.hash == hash else { return nil }
        let choice = (args["choice"] as? NSNumber)?.intValue
        let label = current.options.first { $0.number == choice }.map(\.label)
        // As on screen: summary masks both and refuses the call when masking changes either.
        return PromptInfo(command: current.policyText, choiceLabel: label)
    }

    /// Main thread.
    /// `done` gets the verdict and, when allowed, the arguments to run with (`pinned`).
    static func ask(app: FloatAPIApp, tool: FloatAPITool, args: [String: Any],
                    handoffEnvironment: FloatJobHandoff.Environment = .init(),
                    done: @escaping (Verdict, _ run: [String: Any]) -> Void) {
        let handoff: FloatJobHandoff.Approval?
        if tool.name == "job_handoff" {
            do {
                handoff = try FloatJobHandoff.prepare(args, environment: handoffEnvironment).approval
            } catch {
                return done(.refused((error as? FloatClientJobs.InputError)?.localizedDescription
                                     ?? "alt_engine_invalid_config"), args)
            }
        } else {
            handoff = nil
        }
        let engine = tool.name == "pane_open" && FloatPaneOpenRules.usesEngine(args)
        let preset: PresetInfo?
        if engine {
            switch FloatPaneOpenRules.parseOpen(args, FloatPaneOpenTools.environment()) {
            case .failure(let refusal): return done(.refused(refusal.message), args)
            case .success(let request):
                let launch = request.preset
                preset = PresetInfo(name: launch.name, command: launch.command, folder: launch.folder, profileID: launch.profileID)
            }
        } else {
            preset = presetInfo(tool: tool.name, args: args)
        }
        let jobLog: URL?
        if tool.name == "job_view", let id = args["job_id"] as? String {
            jobLog = try? FloatClientJobs.shared.viewLog(id).get()
        } else {
            jobLog = nil
        }
        guard let summary = summary(app: app, tool: tool, args: args, pane: paneInfo(args: args),
                                    preset: preset, prompt: promptInfo(tool: tool.name, args: args),
                                    jobLog: jobLog, handoff: handoff, scrub: liveScrub)
        else { return done(.cannotShow, args) }
        let inApp = FloatOwnerQuestion.InApp(title: "연결된 앱 확인 / Connected app", message: summary,
                                             buttons: ["허락 / Allow"], neutralButton: "거절 / Deny")
        let question = "[Floaterm 연결된 앱] 이 호출 허락할까?\n\(summary)\n(이 메시지에 예/아니 로 답장)"
        FloatOwnerQuestion.ask(paneID: nil, inApp: inApp, botText: question, timeout: FloatAPIServer.askTimeout,
                               check: FloatAssistantTools.replyCheck,
                               mobile: .init(kind: .confirm, title: inApp.title, detail: summary, choices: inApp.buttons, takesCode: false),
                               asked: { _, _ in },
                               done: { answer in
                                   // The preset may have changed while the owner looked: run only the one shown (review L-A2).
                                   let settle = {
                                       if let handoff {
                                           guard isApproval(answer) else { return done(.denied, args) }
                                           var run = args
                                           run[engineApprovalKey] = handoff
                                           return done(.allowed, run)
                                       }
                                       if engine, let preset {
                                           guard isApproval(answer) else { return done(.denied, args) }
                                           var run = args
                                           run[engineApprovalKey] = preset
                                           return done(.allowed, run)
                                       }
                                       done(verdict(approved: isApproval(answer), shown: preset, now: presetInfo(tool: tool.name, args: args)),
                                            pinned(args, preset: preset))
                                   }
                                   if Thread.isMainThread { settle() } else { DispatchQueue.main.async(execute: settle) }
                               })
    }

    /// Pure: the arguments an allowed call runs with. A preset is named by the id of the one the question showed,
    /// so the run resolves exactly that preset, never another one given its name in between.
    static func pinned(_ args: [String: Any], preset: PresetInfo?) -> [String: Any] {
        guard let id = preset?.id, args["preset"] != nil else { return args }
        var out = args
        out["preset"] = id.uuidString
        return out
    }

    /// Pure: an approval holds only while the preset the call names is still the one the question showed.
    static func verdict(approved: Bool, shown: PresetInfo?, now: PresetInfo?) -> Verdict {
        approved && shown == now ? .allowed : .denied
    }
}
