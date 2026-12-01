import Foundation
import OSLog

/// A running tunnel process (Process in the app, a fake in tests).
protocol FloatTunnelHandle: AnyObject {
    var isRunning: Bool { get }
    func terminate()
}

extension Process: FloatTunnelHandle {}

/// `remote_cdp`: one `ssh -N -L` tunnel per host from a free local port to the remote Chrome DevTools port on the
/// remote's loopback. Only the local endpoint is handed out. Remote Chrome is never started or stopped here.
/// Tunnels are reused while alive and all closed when the app quits.
final class FloatRemoteTunnels {
    static let shared = FloatRemoteTunnels()

    typealias Launcher = ([String]) throws -> FloatTunnelHandle

    private static let logger = Logger(subsystem: "do.float.term", category: "remote")
    private let launcher: Launcher
    private let portPicker: () -> Int?
    private let waitReady: (Int, FloatTunnelHandle) -> Bool
    private let lock = NSLock()
    private var tunnels: [String: (handle: FloatTunnelHandle, port: Int)] = [:]
    /// Hosts whose tunnel is starting right now (the lock is not held while ssh starts).
    private var opening: Set<String> = []
    /// Bumped by closeAll, so a tunnel that finishes starting after a quit is closed at once.
    private var generation = 0

    init(launcher: @escaping Launcher = FloatRemoteTunnels.launchSSH,
         portPicker: @escaping () -> Int? = FloatRemoteTunnels.freeLocalPort,
         waitReady: @escaping (Int, FloatTunnelHandle) -> Bool = FloatRemoteTunnels.waitForPort) {
        self.launcher = launcher
        self.portPicker = portPicker
        self.waitReady = waitReady
    }

    var openCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return tunnels.values.filter { $0.handle.isRunning }.count
    }

    static func arguments(host: FloatRemoteHost, localPort: Int) -> [String] {
        ["-N"] + FloatRemoteHosts.sshOptions + ["-o", "ExitOnForwardFailure=yes",
                                                "-L", "127.0.0.1:\(localPort):127.0.0.1:\(host.cdpPort)", host.ssh]
    }

    /// The local port of a live tunnel to `host`, opening one if needed. Blocks while it starts: call off main.
    /// The lock is only held around the bookkeeping, so closeAll (app quit) never waits on a starting ssh.
    func open(_ host: FloatRemoteHost) -> Result<Int, FloatBrowserControl.ControlError> {
        let key = host.name.lowercased()
        lock.lock()
        if let existing = tunnels[key] {
            if existing.handle.isRunning {
                lock.unlock()
                return .success(existing.port)
            }
            tunnels[key] = nil
        }
        guard opening.insert(key).inserted else {
            lock.unlock()
            return .failure(.init(message: "\(host.name) 터널을 여는 중이야. 잠시 뒤 다시 불러"))
        }
        let started = generation
        lock.unlock()

        let result = start(host)

        lock.lock()
        opening.remove(key)
        guard case .success(let tunnel) = result else {
            lock.unlock()
            if case .failure(let error) = result { return .failure(error) }
            return .failure(.init(message: "ssh 터널을 시작하지 못했어"))
        }
        guard generation == started else {
            lock.unlock()
            tunnel.handle.terminate()
            return .failure(.init(message: "앱이 터널을 닫는 중이야"))
        }
        tunnels[key] = tunnel
        lock.unlock()
        Self.logger.info("cdp tunnel up for \(host.name, privacy: .public)")
        return .success(tunnel.port)
    }

    private func start(_ host: FloatRemoteHost) -> Result<(handle: FloatTunnelHandle, port: Int), FloatBrowserControl.ControlError> {
        guard let port = portPicker() else {
            return .failure(.init(message: "빈 로컬 포트를 찾지 못했어"))
        }
        let handle: FloatTunnelHandle
        do {
            handle = try launcher(Self.arguments(host: host, localPort: port))
        } catch {
            return .failure(.init(message: "ssh 터널을 시작하지 못했어"))
        }
        guard waitReady(port, handle) else {
            handle.terminate()
            return .failure(.init(message: "\(host.name) 터널이 열리지 않았어 (ssh 접속, 원격 Chrome 이 127.0.0.1:\(host.cdpPort) 에서 듣는지 확인)"))
        }
        return .success((handle, port))
    }

    /// Closes every tunnel (app quit).
    func closeAll() {
        lock.lock()
        let all = tunnels.values.map(\.handle)
        tunnels.removeAll()
        generation += 1
        lock.unlock()
        all.forEach { $0.terminate() }
    }

    // MARK: Real process pieces

    static func launchSSH(_ arguments: [String]) throws -> FloatTunnelHandle {
        let process = Process()
        process.executableURL = FloatRemoteHosts.sshExecutable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    /// A port the kernel says is free on 127.0.0.1 right now.
    static func freeLocalPort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Bool in
                bind(fd, pointer, length) == 0 && getsockname(fd, pointer, &length) == 0
            }
        }
        return bound ? Int(UInt16(bigEndian: addr.sin_port)) : nil
    }

    /// True once 127.0.0.1:`port` accepts a connection; false if ssh exits or 8 seconds pass.
    static func waitForPort(_ port: Int, handle: FloatTunnelHandle) -> Bool {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            guard handle.isRunning else { return false }
            // Something else may have taken the port before ssh bound it: ssh then exits on
            // ExitOnForwardFailure, so only a connect that ssh outlives counts.
            if canConnect(port) {
                usleep(300_000)
                return handle.isRunning
            }
            usleep(200_000)
        }
        return false
    }

    private static func canConnect(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = UInt16(port).bigEndian
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }
}
