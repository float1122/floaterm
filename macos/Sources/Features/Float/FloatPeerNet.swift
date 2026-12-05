import Foundation
import Network
import OSLog

/// Tailscale facts the messenger relies on: this machine's tailnet address, and the node key behind a peer address.
enum FloatPeerTailnet {
    private static let logger = Logger(subsystem: "do.float.term", category: "peers")

    /// 100.64.0.0/10 (Tailscale's CGNAT range).
    static func isTailnetIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { UInt8($0) }
        guard octets.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.count <= 3 }) else { return false }
        return octets[0] == 100 && (octets[1] & 0xC0) == 64
    }

    /// A peer host must be on the tailnet: a 100.64/10 address or a MagicDNS name (*.ts.net).
    static func isTailnetHost(_ host: String) -> Bool {
        if isTailnetIPv4(host) { return true }
        let lower = host.lowercased()
        return lower.hasSuffix(".ts.net")
            && lower.range(of: #"^[a-z0-9-]+(\.[a-z0-9-]+)*\.ts\.net$"#, options: .regularExpression) != nil
    }

    static let selfIPCache = SelfIPCache()

    /// Background-only refresh; the bind selector only reads the locked cached value.
    final class SelfIPCache {
        private let lock = NSLock()
        private let queue = DispatchQueue(label: "do.float.term.tailnet.self", qos: .utility)
        private var timer: DispatchSourceTimer?
        private var cached: Data?
        private var checkedAt: Date?
        private let status: () -> Data?
        private let now: () -> Date

        init(now: @escaping () -> Date = Date.init,
             status: @escaping () -> Data? = { FloatRemoteHosts.tailscaleStatus(runner: FloatProcessRunner()) }) {
            self.now = now
            self.status = status
        }

        var value: Data? {
            lock.lock()
            defer { lock.unlock() }
            return cached
        }

        func start() {
            lock.lock()
            defer { lock.unlock() }
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now(), repeating: 60)
            source.setEventHandler { [weak self] in self?.refresh() }
            timer = source
            source.resume()
        }

        /// Callable by tests with an injected status source, never by localAddress().
        func refresh() {
            precondition(!Thread.isMainThread)
            lock.lock()
            let stamp = now()
            guard checkedAt.map({ stamp.timeIntervalSince($0) >= 60 }) ?? true else { lock.unlock(); return }
            checkedAt = stamp
            lock.unlock()
            guard let data = status(),
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let me = root["Self"] as? [String: Any],
                  let ips = me["TailscaleIPs"] as? [String], ips.contains(where: FloatPeerTailnet.isTailnetIPv4) else { return }
            lock.lock()
            // Cache only Self facts (tailnet IPv4s and this node's own public key), not peer metadata from status.
            var facts: [String: Any] = ["TailscaleIPs": ips.filter(FloatPeerTailnet.isTailnetIPv4)]
            if let key = FloatPeerTailnet.selfNodeKey(fromStatus: data) { facts["PublicKey"] = key }
            cached = try? JSONSerialization.data(withJSONObject: ["Self": facts])
            lock.unlock()
        }
    }

    /// `Self.PublicKey` ("nodekey:…") of a `tailscale status --json` document, or nil.
    static func selfNodeKey(fromStatus data: Data) -> String? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let me = root["Self"] as? [String: Any], let key = me["PublicKey"] as? String,
              key.hasPrefix("nodekey:"), key.count <= 100 else { return nil }
        return key
    }

    /// `Self.TailscaleIPs` of a status document (any family), or [].
    static func selfTailnetAddresses(fromStatus data: Data) -> [String] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let me = root["Self"] as? [String: Any], let ips = me["TailscaleIPs"] as? [String] else { return [] }
        return ips
    }

    /// This Mac's own Tailscale node key: the background cache, else one blocking status read.
    /// Blocks; call off the main thread. nil when Tailscale cannot tell.
    static func selfNodeKey() -> String? {
        if let cached = selfIPCache.value, let key = selfNodeKey(fromStatus: cached) { return key }
        guard let data = FloatRemoteHosts.tailscaleStatus(runner: FloatProcessRunner()) else { return nil }
        return selfNodeKey(fromStatus: data)
    }

    /// Every address on this Mac's own interfaces (IPv4 and IPv6, loopback included) plus its tailnet
    /// addresses from the status cache. Used to refuse a "phone" that is really this Mac.
    static func selfAddresses() -> [String] {
        var all = allInterfaceAddresses()
        if let cached = selfIPCache.value { all += selfTailnetAddresses(fromStatus: cached) }
        if let local = localAddress() { all.append(local) }
        return all
    }

    /// Pure: the remote end is this Mac itself, by address (any of `selfAddresses`, compared after
    /// normalization) or by Tailscale node (`remoteNode` equals `selfNode`). Unknown node facts never match.
    static func isSameMachine(remoteIP: String, remoteNode: String?, selfAddresses: [String], selfNode: String?) -> Bool {
        let remote = normalizedAddress(remoteIP)
        if !remote.isEmpty, selfAddresses.contains(where: { normalizedAddress($0) == remote }) { return true }
        if isLoopback(remote) { return true }
        if let remoteNode, let selfNode, !remoteNode.isEmpty, remoteNode == selfNode { return true }
        return false
    }

    /// Lowercased, without a zone (`%en0`), brackets, or an IPv4-mapped IPv6 prefix (`::ffff:`). Pure.
    static func normalizedAddress(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespaces).lowercased()
        if value.hasPrefix("["), value.hasSuffix("]") { value = String(value.dropFirst().dropLast()) }
        if let zone = value.firstIndex(of: "%") { value = String(value[..<zone]) }
        if value.hasPrefix("::ffff:"), isIPv4(String(value.dropFirst(7))) { value = String(value.dropFirst(7)) }
        return value
    }

    private static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.count <= 3 && UInt8($0) != nil }
    }

    private static func isLoopback(_ normalized: String) -> Bool {
        normalized == "::1" || (isIPv4(normalized) && normalized.hasPrefix("127."))
    }

    private static func allInterfaceAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) || addr.pointee.sa_family == UInt8(AF_INET6) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            addresses.append(String(cString: host))
        }
        return addresses
    }

    /// This machine's tailnet IPv4 address, or nil when Tailscale is down.
    static func localAddress() -> String? {
        localAddress(cache: selfIPCache, interfaces: interfaceAddresses)
    }

    static func localAddress(cache: SelfIPCache, interfaces: () -> [(name: String, address: String)]) -> String? {
        localAddress(interfaces: interfaces(), status: cache.value)
    }

    /// Injectable facts: only a tunnel address matching Tailscale's Self IPv4 may bind.
    static func localAddress(interfaces: [(name: String, address: String)], status: Data?) -> String? {
        let tunnels = interfaces.filter { $0.name.hasPrefix("utun") && isTailnetIPv4($0.address) }
        guard let status else { return tunnels.first?.address }
        guard let root = (try? JSONSerialization.jsonObject(with: status)) as? [String: Any],
              let me = root["Self"] as? [String: Any], let addresses = me["TailscaleIPs"] as? [String] else { return nil }
        return tunnels.first { addresses.contains($0.address) }?.address
    }

    private static func interfaceAddresses() -> [(name: String, address: String)] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var addresses: [(name: String, address: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(cString: host)
            addresses.append((String(cString: entry.pointee.ifa_name), text))
        }
        return addresses
    }

    static func tailscaleExecutable() -> URL? {
        FloatRemoteHosts.tailscaleCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map(URL.init(fileURLWithPath:))
    }

    /// `tailscale whois --json <ip>` → Node.Key ("nodekey:…"). Blocks; call off the main thread.
    static func whois(_ ip: String, runner: FloatRemoteRunning = FloatProcessRunner()) -> String? {
        guard isTailnetIPv4(ip), let exe = tailscaleExecutable() else { return nil }
        let result = runner.run(exe, ["whois", "--json", ip], stdin: nil, timeout: 5)
        guard result.status == 0 else { return nil }
        return nodeKey(fromWhois: result.stdout)
    }

    static func nodeKey(fromWhois data: Data) -> String? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let node = root["Node"] as? [String: Any], let key = node["Key"] as? String,
              key.hasPrefix("nodekey:"), key.count <= 100 else { return nil }
        return key
    }

    /// `tailscale whois --json <ip>` → the node behind the address (key, name, OS). Blocks; call off the main thread.
    static func whoisNode(_ ip: String, runner: FloatRemoteRunning = FloatProcessRunner()) -> FloatTailnetNode? {
        guard isTailnetIPv4(ip), let exe = tailscaleExecutable() else { return nil }
        let result = runner.run(exe, ["whois", "--json", ip], stdin: nil, timeout: 5)
        guard result.status == 0 else { return nil }
        return node(fromWhois: result.stdout, ip: ip)
    }

    /// The node facts of a whois document: `Node.Key` (required, as `nodeKey(fromWhois:)`), the machine name
    /// (`Node.ComputedName`, else the first label of `Node.Name`, else `Node.Hostinfo.Hostname`) and
    /// `Node.Hostinfo.OS` ("" when missing). Pure.
    static func node(fromWhois data: Data, ip: String) -> FloatTailnetNode? {
        guard let key = nodeKey(fromWhois: data),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let node = root["Node"] as? [String: Any] else { return nil }
        let hostinfo = node["Hostinfo"] as? [String: Any] ?? [:]
        let dnsLabel = (node["Name"] as? String)?.split(separator: ".").first.map(String.init)
        let name = [node["ComputedName"] as? String, dnsLabel, hostinfo["Hostname"] as? String]
            .compactMap { $0 }.first { !$0.isEmpty } ?? ""
        let os = hostinfo["OS"] as? String ?? ""
        return FloatTailnetNode(key: key, name: String(name.prefix(FloatTailnetNode.maxField)),
                                os: String(os.prefix(FloatTailnetNode.maxField)), ip: ip)
    }

    /// This machine's MagicDNS name (to tell the other side where to join), or nil.
    static func selfDNSName(runner: FloatRemoteRunning = FloatProcessRunner()) -> String? {
        guard let data = FloatRemoteHosts.tailscaleStatus(runner: runner),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let me = root["Self"] as? [String: Any], let name = me["DNSName"] as? String, !name.isEmpty else { return nil }
        return name.hasSuffix(".") ? String(name.dropLast()) : name
    }
}

/// A tailnet node as `tailscale whois` describes it. `name` and `os` are what that node's Tailscale client
/// reports (the tailnet admin can rename the machine); they help the owner recognise a request, they are
/// not proof of identity. The key is what gets pinned.
struct FloatTailnetNode: Equatable {
    static let maxField = 64

    let key: String
    let name: String
    let os: String
    let ip: String

    /// Pair/start takes only iOS nodes. Tailscale reports iPadOS as "iOS" too. Unknown or empty: no.
    var isIOS: Bool { os.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("iOS") == .orderedSame }
}

enum FloatPeerNetError: Error, Equatable {
    case connect(String)
    case notTailnet
    case nodeMismatch
    case timeout
    case tooLarge
    case closed
}

/// One request, one answer: connect, check who answered, send a line, read a line.
protocol FloatPeerTransport {
    /// `verify(remoteIP)` runs after the connection is up and before anything is sent; false aborts.
    func exchange(host: String, port: UInt16, frame: Data, verify: @escaping (String) -> Bool,
                  completion: @escaping (Result<(reply: Data, remoteIP: String), FloatPeerNetError>) -> Void)
}

enum FloatPeerLines {
    /// Reads one newline-terminated line of at most `limit` bytes.
    static func receiveLine(_ connection: NWConnection, limit: Int, buffer: Data = Data(),
                            completion: @escaping (Result<Data, FloatPeerNetError>) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: limit + 1) { content, _, isComplete, error in
            var data = buffer
            if let content { data.append(content) }
            if let newline = data.firstIndex(of: 0x0A) { return completion(.success(data.prefix(upTo: newline))) }
            if data.count > limit { return completion(.failure(.tooLarge)) }
            if error != nil || isComplete { return completion(data.isEmpty ? .failure(.closed) : .success(data)) }
            receiveLine(connection, limit: limit, buffer: data, completion: completion)
        }
    }

    static func remoteIP(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _)? = endpoint else { return nil }
        switch host {
        case .ipv4(let address):
            return address.rawValue.map(String.init).joined(separator: ".")
        default:
            return nil
        }
    }
}

/// Network.framework transport (TCP inside the WireGuard tunnel Tailscale gives).
final class FloatPeerNWTransport: FloatPeerTransport {
    static let timeout: TimeInterval = 15
    private let queue = DispatchQueue(label: "do.float.term.peers.client")

    func exchange(host: String, port: UInt16, frame: Data, verify: @escaping (String) -> Bool,
                  completion: @escaping (Result<(reply: Data, remoteIP: String), FloatPeerNetError>) -> Void) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return completion(.failure(.connect("port"))) }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let once = FloatPeerOnce()
        let finish = { (result: Result<(reply: Data, remoteIP: String), FloatPeerNetError>) in
            guard once.claim() else { return }
            connection.cancel()
            completion(result)
        }
        queue.asyncAfter(deadline: .now() + Self.timeout) { finish(.failure(.timeout)) }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard let ip = FloatPeerLines.remoteIP(connection.currentPath?.remoteEndpoint),
                      FloatPeerTailnet.isTailnetIPv4(ip) else { return finish(.failure(.notTailnet)) }
                DispatchQueue.global(qos: .userInitiated).async {
                    guard verify(ip) else { return finish(.failure(.nodeMismatch)) }
                    connection.send(content: frame, completion: .contentProcessed { error in
                        if let error { return finish(.failure(.connect(String(describing: error).prefix(80).description))) }
                        FloatPeerLines.receiveLine(connection, limit: FloatPeerProtocol.maxFrame) { result in
                            finish(result.map { (reply: $0, remoteIP: ip) })
                        }
                    })
                }
            case .failed(let error):
                finish(.failure(.connect(String(describing: error).prefix(80).description)))
            case .waiting(let error):
                finish(.failure(.connect(String(describing: error).prefix(80).description)))
            default:
                break
            }
        }
        connection.start(queue: queue)
    }
}

/// A thread-safe "only the first caller wins".
final class FloatPeerOnce {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// How many connections may be open at once, in all and per remote address. Thread-safe.
final class FloatPeerConnectionGate {
    static let total = 8
    static let perAddress = 2

    private let lock = NSLock()
    private var open: [String: Int] = [:]
    let total: Int
    let perAddress: Int

    init(total: Int = FloatPeerConnectionGate.total, perAddress: Int = FloatPeerConnectionGate.perAddress) {
        self.total = total
        self.perAddress = perAddress
    }

    /// True (and counted) when there is room for one more connection from `address`.
    func enter(_ address: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard open.values.reduce(0, +) < total, open[address, default: 0] < perAddress else { return false }
        open[address, default: 0] += 1
        return true
    }

    func leave(_ address: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let count = open[address] else { return }
        open[address] = count > 1 ? count - 1 : nil
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return open.values.reduce(0, +)
    }
}

/// Listens on the tailnet address only (never 0.0.0.0) and hands each line to `handler`, which answers once.
/// A plain BSD socket bound to that one address: Network.framework's listener with a required local endpoint
/// cannot complete inbound connections, and an interface-bound one never sees connections from this Mac.
/// Each connection gets `readDeadline` in all to send its line (not per read, so a slow sender cannot hold a
/// thread), and at most `FloatPeerConnectionGate.total` connections (`perAddress` per address) are open at once.
final class FloatPeerListener {
    private static let logger = Logger(subsystem: "do.float.term", category: "peers")
    static let readDeadline: TimeInterval = 10
    static let answerTimeout: TimeInterval = 30

    let address: String
    let port: UInt16
    let gate = FloatPeerConnectionGate()
    private let queue = DispatchQueue(label: "do.float.term.peers.listener")
    private let workers = DispatchQueue(label: "do.float.term.peers.connections", attributes: .concurrent)
    private var source: DispatchSourceRead?
    private let handler: (_ frame: Data, _ remoteIP: String, _ reply: @escaping (Data) -> Void) -> Void

    init(address: String, port: UInt16, handler: @escaping (_ frame: Data, _ remoteIP: String, _ reply: @escaping (Data) -> Void) -> Void) {
        self.address = address
        self.port = port
        self.handler = handler
    }

    var isRunning: Bool { source != nil }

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
            Self.logger.error("peer listener not started: errno \(errno, privacy: .public)")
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
            // Tailnet peers only, and only while there is room: anything else is closed before a byte is read.
            guard FloatPeerTailnet.isTailnetIPv4(ip), gate.enter(ip) else {
                close(client)
                continue
            }
            let gate = self.gate
            workers.async { [handler] in Self.serve(client, ip: ip, gate: gate, handler: handler) }
        }
    }

    /// Reads one line before the deadline, hands it over, writes the single answer and closes.
    private static func serve(_ client: Int32, ip: String, gate: FloatPeerConnectionGate,
                              handler: (_ frame: Data, _ remoteIP: String, _ reply: @escaping (Data) -> Void) -> Void) {
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
        let once = FloatPeerOnce()
        let finish: (Data?) -> Void = { answer in
            guard once.claim() else { return }
            if var line = answer {
                line.append(0x0A)
                write(all: line, to: client, deadline: Date().addingTimeInterval(readDeadline))
            }
            close(client)
            gate.leave(ip)
        }
        guard let frame = readLine(client, limit: FloatPeerProtocol.maxFrame, deadline: Date().addingTimeInterval(readDeadline)) else {
            return finish(nil)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + answerTimeout) { finish(nil) }
        handler(frame, ip) { finish($0) }
    }

    /// Milliseconds left before `deadline` (0 when it has passed).
    static func remaining(_ deadline: Date) -> Int32 {
        Int32(max(0, min(Double(Int32.max), deadline.timeIntervalSinceNow * 1000)).rounded(.up))
    }

    /// One line from a non-blocking socket, or nil when the deadline passes, the peer closes first or the
    /// line is longer than `limit`. The deadline covers the whole line, however the bytes trickle in.
    static func readLine(_ fd: Int32, limit: Int, deadline: Date) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 2048)
        while data.count <= limit {
            let wait = remaining(deadline)
            guard wait > 0 else { return nil }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, wait)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { return nil }
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EAGAIN || errno == EINTR { continue }
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer[0..<count])
            if let newline = data.firstIndex(of: 0x0A) { return Data(data.prefix(upTo: newline)) }
        }
        return nil
    }

    /// True only when every byte went out before the deadline.
    @discardableResult
    static func write(all data: Data, to fd: Int32, deadline: Date) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let wait = remaining(deadline)
                guard wait > 0 else { return false }
                var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                guard poll(&poller, 1, wait) > 0 else { return false }
                let sent = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if sent < 0, errno == EAGAIN || errno == EINTR { continue }
                guard sent > 0 else { return false }
                offset += sent
            }
            return true
        }
    }
}
