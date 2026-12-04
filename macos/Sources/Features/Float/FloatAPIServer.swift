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
    static let loopback = "127.0.0.1"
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
    /// Every client is loopback: a pre-auth pool plus slots reserved for requests with a valid token.
    private let slots = FloatAPIConnectionSlots()
    private var tcpSource: DispatchSourceRead?
    private var unixSource: DispatchSourceRead?
    private var unixInode: ino_t = 0
    private var started = false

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
        let wanted = registry != nil && !store.apps.isEmpty
        queue.async { [weak self] in
            guard let self else { return }
            if wanted {
                if tcpSource == nil { startTCP() }
                if unixSource == nil || !unixIntact() { stopUnix(); startUnix() }
                writeDiscovery()
            } else {
                stopAll()
            }
        }
    }

    var isListening: Bool { queue.sync { tcpSource != nil || unixSource != nil } }

    private func stopAll() {
        tcpSource?.cancel()
        tcpSource = nil
        stopUnix()
        try? FileManager.default.removeItem(at: Self.discoveryURL)
    }

    private func writeDiscovery() {
        let object: [String: Any] = [
            "apiVersion": FloatAPIRegistry.apiVersion,
            "port": tcpSource == nil ? NSNull() : Int(FloatAPIRegistry.port),
            "socket": unixSource == nil ? NSNull() : Self.socketPath,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        try? FloatPeerFiles.writePrivate(data, to: Self.discoveryURL)
    }

    private func startTCP() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = FloatAPIRegistry.port.bigEndian
        // Loopback only, never 0.0.0.0.
        guard inet_pton(AF_INET, Self.loopback, &addr.sin_addr) == 1 else { close(fd); return }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            Self.logger.error("api tcp listener not started: errno \(errno, privacy: .public)")
            close(fd)
            return
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAll(fd, transport: .tcp) }
        source.setCancelHandler { close(fd) }
        source.resume()
        tcpSource = source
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
            guard slots.enter() else {
                close(client)
                continue
            }
            let slots = self.slots
            let service = self.service
            workers.async {
                Self.serve(client, transport: transport, service: service, slots: slots)
            }
        }
    }

    // MARK: Connections

    /// Serves one accepted socket to the end and closes it (tests hand in one end of a socketpair). `slots`: the
    /// pre-auth slot this connection holds (entered by the caller) is released here, or the reserved one after a
    /// valid token moved it there.
    static func serve(_ client: Int32, transport: FloatAPITransport, service: FloatAPIService,
                      slots: FloatAPIConnectionSlots? = nil) {
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
        let connection = FloatMobileConnection(fd: client, address: transport.rawValue)
        var promoted = false
        defer {
            close(client)
            slots?.leave(promoted: promoted)
        }
        let request: FloatMobileRequest
        switch readRequest(client, deadline: Date().addingTimeInterval(readDeadline)) {
        case .request(let parsed): request = parsed
        case .refused(let error):
            connection.write(FloatAPIService.wire(error.response))
            return
        case .gone:
            return
        }
        if let slots, service.isAuthentic(request) { promoted = slots.promote() }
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
        guard path.hasPrefix("/v1/tools/") else { return callSlack }
        let tool = String(path.dropFirst("/v1/tools/".count))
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

    /// One request within the deadline.
    static func readRequest(_ fd: Int32, deadline: Date) -> Read {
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
            let wait = FloatPeerListener.remaining(deadline)
            guard wait > 0 else { return data.isEmpty ? .gone : .refused(.badRequest) }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, wait)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { return data.isEmpty ? .gone : .refused(.badRequest) }
            // Byte by byte until the head is complete, so a pipelined second request is never read.
            let count = read(fd, &buffer, min(headRead ? buffer.count : 1, limit - data.count))
            if count < 0, errno == EAGAIN || errno == EINTR { continue }
            guard count > 0 else { return .gone }
            data.append(contentsOf: buffer[0..<count])
        }
    }
}

/// The owner question for a call of a scope the app must ask for every time.
enum FloatAPIOwnerAsk {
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

    static let textHead = 120
    /// Longest text that will run or be typed which the owner can still read in full before allowing it.
    static let shownLimit = 1000
    /// Arguments that are typed, run or sent as is: shown whole, never cut, so the owner allows exactly what runs.
    static let actedOn: [String: String] = [
        "pane_send_text": "text", "client_exec_start": "prompt", "remote_send": "msg",
        "pane_open": "command", "preset_create": "command",
    ]

    /// Pure: the acted-on argument the question cannot show faithfully, if any: too long to show whole,
    /// changed by masking, or carrying control, invisible format or bidi characters (only newline, return and
    /// tab pass). Such calls are refused before the owner is asked, so what is allowed is exactly what runs.
    static func cannotShow(tool: String, args: [String: Any], scrub: (String) -> String = { $0 }) -> String? {
        guard let key = actedOn[tool], let raw = args[key] as? String else { return nil }
        if raw.count > shownLimit || scrub(raw) != raw { return key }
        let hidden = raw.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .control: return !["\n", "\r", "\t"].contains(scalar)
            case .format, .lineSeparator, .paragraphSeparator: return true
            default: return false
            }
        }
        return hidden ? key : nil
    }

    /// Pure: what the owner sees before allowing the call — who, which tool, and what it will do: the target
    /// pane's title and role, the whole text it types, runs or sends (cannotShow keeps it short and plain),
    /// the folder and kind of a job, the peer and title of a peer message, the host of a remote call.
    static func summary(app: FloatAPIApp, tool: FloatAPITool, args: [String: Any] = [:], pane: PaneInfo? = nil,
                        scrub: (String) -> String = { $0 }) -> String {
        var lines = ["\(app.name) (\(app.id)) → \(tool.name) [\(tool.scope)]"]
        guard !args.isEmpty else { return lines[0] }
        func head(_ key: String) -> String? {
            guard let raw = args[key] as? String, !raw.isEmpty else { return nil }
            if actedOn[tool.name] == key {
                // Return and newline both act as Enter in a pane, so both show as ⏎.
                return scrub(raw).replacingOccurrences(of: "\r\n", with: " ⏎ ").replacingOccurrences(of: "\r", with: " ⏎ ")
                    .replacingOccurrences(of: "\n", with: " ⏎ ").replacingOccurrences(of: "\t", with: " ⇥ ")
            }
            let flat = scrub(raw).replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ⏎ ")
            return flat.count > textHead ? String(flat.prefix(textHead)) + "…" : flat
        }
        func plain(_ key: String) -> String? {
            switch args[key] {
            case let text as String where !text.isEmpty: return scrub(text)
            case let number as NSNumber: return number.stringValue
            default: return nil
            }
        }
        if let target = plain("paneID") ?? plain("pane") {
            let title = pane.map { $0.title.isEmpty ? "(제목 없음)" : scrub($0.title) } ?? "(없는 패널)"
            let role = pane?.role.map { "역할 \($0)" } ?? "역할 없음"
            lines.append("패널: \(title) · \(role) · \(target.prefix(8))")
        }
        switch tool.name {
        case "pane_send_text":
            lines.append("입력: " + (head("text") ?? "(빈 글)"))
        case "pane_answer_prompt":
            lines.append("선택: " + (plain("choice") ?? "?"))
        case "client_exec_start":
            let folder = plain("cwd").map { FloatAPIService.lastComponent($0) } ?? "(기본)"
            lines.append("폴더: \(folder) · 종류: \(plain("kind") ?? "?") · 클라이언트: \(plain("client") ?? "?")")
            lines.append("프롬프트: " + (head("prompt") ?? "(없음)"))
        case "peer_send":
            lines.append("피어: \(plain("alias") ?? "?") · 제목: \(head("title") ?? "(없음)")")
        case "remote_send":
            lines.append("역할: \(plain("role") ?? "?") · 글: \(head("msg") ?? "(빈 글)")")
        case "remote_cdp", "remote_replies":
            lines.append("호스트: " + (plain("host") ?? "?"))
        case "pane_open", "preset_create":
            if let command = head("command") { lines.append("명령: " + command) }
            if let folder = plain("folder") { lines.append("폴더: " + FloatAPIService.lastComponent(folder)) }
        default:
            let keys = args.keys.sorted()
            if !keys.isEmpty { lines.append("인자: " + keys.joined(separator: ", ")) }
        }
        return lines.joined(separator: "\n")
    }

    /// Main thread: the pane an argument names, for the question.
    static func paneInfo(args: [String: Any]) -> PaneInfo? {
        guard let id = (args["paneID"] as? String) ?? (args["pane"] as? String),
              let surface = FloatControllerTools.surface(id) else { return nil }
        return PaneInfo(title: surface.title, role: FloatPaneRoleStore.shared.role(of: surface.id.uuidString))
    }

    /// Main thread.
    static func ask(app: FloatAPIApp, tool: FloatAPITool, args: [String: Any], done: @escaping (Bool) -> Void) {
        let summary = summary(app: app, tool: tool, args: args, pane: paneInfo(args: args),
                              scrub: { FloatMobileText.redact($0, scrub: FloatSecretRegistry.shared.scrub).text })
        let inApp = FloatOwnerQuestion.InApp(title: "연결된 앱 확인 / Connected app", message: summary,
                                             buttons: ["허락 / Allow"], neutralButton: "거절 / Deny")
        let question = "[Floaterm 연결된 앱] 이 호출 허락할까?\n\(summary)\n(이 메시지에 예/아니 로 답장)"
        FloatOwnerQuestion.ask(paneID: nil, inApp: inApp, botText: question, timeout: FloatAPIServer.askTimeout,
                               check: FloatAssistantTools.replyCheck,
                               mobile: .init(kind: .confirm, title: inApp.title, detail: summary, choices: inApp.buttons, takesCode: false),
                               asked: { _, _ in },
                               done: { done(isApproval($0)) })
    }
}
