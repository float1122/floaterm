import Foundation
import OSLog

/// Local Unix socket (owner-only) that the `floatterm-mcp` helper talks to.
/// Protocol: one JSON object per line in, one per line out, one request per
/// connection: {"pane": "<uuid>", "tool": "browser_x", "args": {...}}
/// → {"ok": true, "text": "...", "image": "/path.png"} | {"ok": false, "error": "..."}
final class FloatControlServer {
    static let shared = FloatControlServer()

    private static let logger = Logger(subsystem: "do.float.term", category: "control")
    private static let maxRequestBytes = 1_000_000
    private static let requestReadTimeout = 10

    static var socketPath: String { FloatPaths.supportDirectory.appendingPathComponent("control.sock").path }

    private let queue = DispatchQueue(label: "do.float.term.control")
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var healthTimer: DispatchSourceTimer?
    /// Inode of the socket file we bound, to notice when someone replaced it.
    private var boundInode: ino_t = 0
    private static let healthInterval = 15

    func start() {
        // The unit-test host launches a second FloatTerm; it must never take the
        // running app's socket away.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        queue.async {
            self.listen()
            self.startHealthCheck()
        }
    }

    /// Re-binds when the socket file vanished or was replaced (e.g. by another
    /// FloatTerm instance that has since quit), so browser tools recover on their own.
    private func startHealthCheck() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(Self.healthInterval), repeating: .seconds(Self.healthInterval))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            var info = stat()
            let intact = listenFD >= 0 && stat(Self.socketPath, &info) == 0 && info.st_ino == boundInode
            guard !intact else { return }
            stopListening()
            listen()
        }
        timer.resume()
        healthTimer = timer
    }

    private func stopListening() {
        acceptSource?.cancel()
        acceptSource = nil
        if listenFD >= 0 { close(listenFD) }
        listenFD = -1
        boundInode = 0
    }

    /// True when another live server already answers on `path`.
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

    private func listen() {
        guard listenFD < 0 else { return }
        try? FloatPaths.ensureSupportDirectory()
        let path = Self.socketPath
        // Never steal a live socket from another running FloatTerm; the health
        // check retries once it is gone.
        guard !Self.isServed(path) else { return Self.logger.info("control socket already served; not taking over") }
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return Self.logger.error("socket() failed: \(errno)") }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < capacity else {
            close(fd)
            return Self.logger.error("socket path too long")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8) + [0])
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            close(fd)
            return Self.logger.error("bind/listen failed: \(errno)")
        }
        chmod(path, 0o600)
        listenFD = fd
        var info = stat()
        if stat(path, &info) == 0 { boundInode = info.st_ino }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptOne() }
        source.resume()
        acceptSource = source
    }

    private func acceptOne() {
        let client = accept(listenFD, nil, nil)
        guard client >= 0 else { return }
        var noSigPipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // A client that connects and never sends must not pin a thread.
        var readTimeout = timeval(tv_sec: Self.requestReadTimeout, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &readTimeout, socklen_t(MemoryLayout<timeval>.size))

        // The kernel's view of who connected; the request's pane ID is only a claim until verified.
        let peerPID = Self.peerPID(of: client)
        DispatchQueue.global(qos: .userInitiated).async {
            guard let request = Self.readLine(client) else {
                close(client)
                return
            }
            Self.handle(request, peerPID: peerPID) { response in
                Self.write(response, to: client)
                close(client)
            }
        }
    }

    /// PID of the process on the other end of an AF_UNIX connection (nil when unavailable).
    private static func peerPID(of fd: Int32) -> Int32? {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else { return nil }
        return pid
    }

    /// Runs on the background queue: the process-table scan must not touch the main thread.
    private static func handle(_ data: Data, peerPID: Int32?, reply: @escaping ([String: Any]) -> Void) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let pane = object["pane"] as? String,
              let tool = object["tool"] as? String else {
            return reply(["ok": false, "error": "bad request"])
        }
        let args = object["args"] as? [String: Any] ?? [:]
        let root = FloatPaneRoots.shared.root(for: pane)
        let trusted = FloatPeerAuth.trustedClaudeExecutables()
        let candidates = FloatProcessTable.candidates()
        // A stalled main thread (it has stood still for minutes) must not leave callers hanging nor run their tools late.
        let ticket = FloatControlTicket()
        let queuedAt = Date()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + FloatMainStallRules.busyReplyAfter) {
            guard ticket.expire() else { return }
            logger.error("control busy tool=\(tool, privacy: .public): main thread did not start it")
            reply(["ok": false, "error": FloatMainStallRules.busyMessage(waited: Date().timeIntervalSince(queuedAt))])
        }
        DispatchQueue.main.async {
            guard ticket.start() else { return }
            // Surface launch metadata is main-thread-owned. Never infer the client from argv/env.
            let client = FloatControllerTools.surface(pane)?.floatLaunch?.client
            let peer = FloatPeerAuth.verdict(
                peerPID: peerPID, claimedPaneID: pane, root: root, trusted: trusted, in: candidates,
                client: client, helperPath: FloatMCPRegistration.helperURL.path)
            if tool == "_client_lifecycle" {
                let accepted = peer == .allowed && FloatClientState.shared.receive(
                    paneID: pane, client: client, command: FloatControllerTools.surface(pane)?.floatLaunch?.command ?? "",
                    peerPID: peerPID, args: args, candidates: candidates, helper: FloatMCPRegistration.helperURL.path)
                reply(["ok": accepted, "text": accepted ? "recorded" : "refused",
                       "retry": peer == .noRecordedShell && args["event"] as? String == "launch"])
                return
            }
            FloatBrowserControl.run(tool: tool, paneID: pane, args: args, peer: peer) { result in
                switch result {
                case .success(let output):
                    var response: [String: Any] = ["ok": true, "text": output.text]
                    if let image = output.imagePath { response["image"] = image }
                    reply(response)
                case .failure(let error):
                    var response: [String: Any] = ["ok": false, "error": error.message]
                    if let image = error.imagePath { response["image"] = image }
                    reply(response)
                }
            }
        }
    }

    private static func readLine(_ fd: Int32) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < maxRequestBytes {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
            if let newline = data.firstIndex(of: 0x0A) { return data.prefix(upTo: newline) }
        }
        return data.isEmpty ? nil : data
    }

    private static func write(_ object: [String: Any], to fd: Int32) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n <= 0 { break }
                offset += n
            }
        }
    }
}
