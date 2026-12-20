import Foundation

/// `GET /v1/hosts`: the computers for the phone chat's top bar. This Mac first, then the hosts.json
/// entries the loader accepts, in file order. Only display fields leave the Mac: never the ssh
/// alias, relay folder, CDP port, roles, capabilities, addresses or keys.
enum FloatMobileHosts {
    /// This Mac plus at most seven others.
    static let maxHosts = 8
    /// A new background liveness probe starts at most this often (from the last start).
    static let probeEvery: TimeInterval = 120

    /// The remote hosts shown after this Mac; a missing or unreadable file gives none.
    static func remoteHosts(file: URL?) -> [FloatRemoteHost] {
        guard let file else { return [] }
        return Array(FloatRemoteHosts.load(file: file).hosts.prefix(maxHosts - 1))
    }

    static func rows(selfName: String, hosts: [FloatRemoteHost], online: (FloatRemoteHost) -> Bool?) -> [[String: Any]] {
        let me: [String: Any] = ["name": selfName, "os": FloatRemoteHost.OS.macos.rawValue, "self": true, "online": true, "chat": true]
        return [me] + hosts.map { host in
            ["name": host.name, "os": host.os.rawValue, "self": false, "online": online(host) ?? false,
             "chat": host.chatRole != nil]
        }
    }

    /// One probe at a time, started at most once per `probeEvery`, only when the route is called.
    final class Probe {
        private let lock = NSLock()
        private var running = false
        private var lastStart: Date?

        /// True when the caller should start a probe now (and it is marked running).
        func begin(now: Date) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !running else { return false }
            if let lastStart, now.timeIntervalSince(lastStart) < FloatMobileHosts.probeEvery { return false }
            running = true
            lastStart = now
            return true
        }

        func end() {
            lock.lock()
            running = false
            lock.unlock()
        }
    }

    /// The live prober: the same ssh check `hosts_list` runs with check=true, off the request thread.
    /// Results land in `FloatRemoteHosts.observedAlive`, which the next answer reads.
    static func liveProbe(_ hosts: [FloatRemoteHost], _ done: @escaping () -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let runner = FloatProcessRunner()
            for host in hosts { _ = FloatRemoteHosts.isAlive(host, runner: runner) }
            done()
        }
    }
}
