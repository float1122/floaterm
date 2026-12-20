import Foundation
import OSLog

/// One machine registered in `~/.config/floaterm/hosts.json`. Reached only through the user's own
/// `~/.ssh/config` alias: the app never stores addresses, keys or network secrets.
struct FloatRemoteHost: Equatable {
    enum OS: String {
        case macos, windows, linux
    }

    enum Capability: String, CaseIterable {
        case panes, browser, gpu, phone, build
    }

    let name: String
    /// A `~/.ssh/config` alias (or a MagicDNS name), never a raw IP.
    let ssh: String
    let os: OS
    let capabilities: [Capability]
    /// Roles whose Claude sessions run there; `remote_send` routes by role.
    let roles: [String]
    /// The mailbox directory on that host (`~/...` or an absolute path).
    let relayDir: String
    /// The remote Chrome DevTools port `remote_cdp` forwards to (on the remote's loopback).
    let cdpPort: Int
    /// False when hosts.json turns the mailbox off (`"relayDir": null` or `""`): remote_replies and the phone's
    /// hub reply skip that host. A missing key keeps the default relayDir.
    var hasRelay: Bool = true
    var controllerRole: String? = nil

    var chatRole: String? {
        guard hasRelay, let controllerRole else { return nil }
        return roles.first { $0.caseInsensitiveCompare(controllerRole) == .orderedSame }
    }
}

/// The parsed file: usable hosts, plus what was dropped or looks risky.
struct FloatRemoteHostsConfig: Equatable {
    var hosts: [FloatRemoteHost] = []
    var warnings: [String] = []
    var errors: [String] = []

    /// The host that runs `role` (case-insensitive).
    func host(forRole role: String) -> FloatRemoteHost? {
        hosts.first { $0.roles.contains { $0.caseInsensitiveCompare(role) == .orderedSame } }
    }

    func host(named name: String) -> FloatRemoteHost? {
        hosts.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Every role a remote host declares, lowercased.
    var knownRoles: Set<String> {
        Set(hosts.flatMap(\.roles).map { $0.lowercased() })
    }
}

/// Reads and validates hosts.json, checks liveness over ssh and (read-only) suggests tailnet peer names.
enum FloatRemoteHosts {
    static let configFile = ".config/floaterm/hosts.json"
    static let defaultRelayDir = "~/.floaterm-relay"
    static let defaultCDPPort = 9222
    static let sshExecutable = URL(fileURLWithPath: "/usr/bin/ssh")
    /// Never prompt (no password or host-key questions in a background process) and give up fast.
    static let sshOptions = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5"]
    static let tailscaleCandidates = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
    ]

    private static let logger = Logger(subsystem: "do.float.term", category: "remote")

    static var defaultFile: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(configFile)
    }

    // MARK: Loading

    /// A missing file is no hosts and no error (the feature is off).
    static func load(file: URL = defaultFile) -> FloatRemoteHostsConfig {
        guard let data = try? Data(contentsOf: file) else { return .init() }
        return parse(data)
    }

    /// `{"hosts": [...]}` or a bare array. A bad entry is skipped with an error; the rest still load.
    static func parse(_ data: Data) -> FloatRemoteHostsConfig {
        var config = FloatRemoteHostsConfig()
        let root = try? JSONSerialization.jsonObject(with: data)
        guard let entries = (root as? [String: Any])?["hosts"] as? [Any] ?? root as? [Any] else {
            config.errors.append("hosts.json 을 읽지 못했어: {\"hosts\": [...]} 모양의 JSON 이어야 해")
            return config
        }
        if containsTailnetAddress(String(decoding: data, as: UTF8.self)) {
            config.warnings.append("hosts.json 에 tailnet 주소(100.64.0.0/10)가 있어. 스크린샷·이슈로 새지 않게 ~/.ssh/config 별칭이나 MagicDNS 이름을 써")
        }
        var claimedRoles: Set<String> = []
        for (index, entry) in entries.enumerated() {
            let label = "hosts[\(index)]"
            guard let object = entry as? [String: Any] else {
                config.errors.append("\(label): 객체가 아니야")
                continue
            }
            switch host(from: object, label: label) {
            case .failure(let message):
                config.errors.append(message)
            case .success(let parsed):
                if config.host(named: parsed.host.name) != nil {
                    config.errors.append("\(label): 이름 \(parsed.host.name) 이 겹쳐")
                    continue
                }
                config.warnings += parsed.warnings
                var roles: [String] = []
                for role in parsed.host.roles {
                    if claimedRoles.insert(role.lowercased()).inserted {
                        roles.append(role)
                    } else {
                        config.warnings.append("\(label): 역할 \(role) 은 앞의 호스트가 이미 써서 뺐어")
                    }
                }
                let host = parsed.host
                let controllerRole = host.controllerRole.flatMap { roles.contains($0) ? $0 : nil }
                config.hosts.append(FloatRemoteHost(name: host.name, ssh: host.ssh, os: host.os, capabilities: host.capabilities,
                                                    roles: roles, relayDir: host.relayDir, cdpPort: host.cdpPort,
                                                    hasRelay: host.hasRelay, controllerRole: controllerRole))
            }
        }
        return config
    }

    private enum EntryResult {
        case success((host: FloatRemoteHost, warnings: [String]))
        case failure(String)
    }

    private static func host(from object: [String: Any], label: String) -> EntryResult {
        guard let name = object["name"] as? String, isValidName(name) else {
            return .failure("\(label): name 이 없거나 글자·숫자·. _ - 40자를 넘어")
        }
        let label = "\(label) (\(name))"
        guard let ssh = object["ssh"] as? String, !ssh.isEmpty else {
            return .failure("\(label): ssh 별칭이 필요해")
        }
        if let message = aliasProblem(ssh) { return .failure("\(label): \(message)") }
        guard let rawOS = object["os"] as? String, let os = FloatRemoteHost.OS(rawValue: rawOS.lowercased()) else {
            return .failure("\(label): os 는 macos, windows, linux 중 하나야")
        }
        // null or "" = no mailbox on that host; the default path stays only as an unused placeholder.
        let rawRelay = object["relayDir"]
        let hasRelay = !(rawRelay is NSNull || (rawRelay as? String)?.isEmpty == true)
        let relayDir = hasRelay ? (rawRelay as? String ?? defaultRelayDir) : defaultRelayDir
        guard isValidRelayDir(relayDir) else {
            return .failure("\(label): relayDir 은 ~/... 나 /... 경로이고 글자·숫자·. _ - / 만 돼 (.. 안 됨)")
        }
        var cdpPort = defaultCDPPort
        if let raw = object["cdpPort"] {
            guard let port = (raw as? NSNumber)?.intValue, (1...65535).contains(port) else {
                return .failure("\(label): cdpPort 는 1~65535 야")
            }
            cdpPort = port
        }
        var warnings: [String] = []
        var capabilities: [FloatRemoteHost.Capability] = []
        for raw in object["capabilities"] as? [Any] ?? [] {
            if let text = raw as? String, let capability = FloatRemoteHost.Capability(rawValue: text.lowercased()) {
                if !capabilities.contains(capability) { capabilities.append(capability) }
            } else {
                warnings.append("\(label): 모르는 capability \(raw) 은 뺐어 (panes, browser, gpu, phone, build)")
            }
        }
        var roles: [String] = []
        for raw in object["roles"] as? [Any] ?? [] {
            if let role = raw as? String, isValidRole(role) {
                if !roles.contains(where: { $0.caseInsensitiveCompare(role) == .orderedSame }) { roles.append(role) }
            } else {
                warnings.append("\(label): 역할 이름이 이상해서 뺐어 (글자·숫자·. _ - 40자)")
            }
        }
        var controllerRole: String?
        if let raw = object["controllerRole"], !(raw is NSNull) {
            if let role = raw as? String, let canonical = roles.first(where: { $0.caseInsensitiveCompare(role) == .orderedSame }) {
                controllerRole = canonical
            } else {
                warnings.append("\(label): controllerRole 은 이 호스트의 roles 중 하나여야 해")
            }
        }
        return .success((FloatRemoteHost(name: name, ssh: ssh, os: os, capabilities: capabilities, roles: roles,
                                         relayDir: relayDir, cdpPort: cdpPort, hasRelay: hasRelay, controllerRole: controllerRole), warnings))
    }

    // MARK: Validation (pure)

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    static func isValidName(_ name: String) -> Bool {
        matches(name, #"\A[A-Za-z0-9][A-Za-z0-9._-]{0,39}\z"#)
    }

    /// Roles travel in JSON and in the remote relay's grep pattern: a strict charset, 40 at most.
    static func isValidRole(_ role: String) -> Bool {
        matches(role, #"^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$"#)
    }

    /// An ssh alias or DNS name: no user@, no port, no spaces, never starting with "-" (an ssh option).
    static func isValidAlias(_ alias: String) -> Bool {
        matches(alias, #"^[A-Za-z0-9_][A-Za-z0-9._-]{0,252}$"#) && ipv4Octets(alias) == nil
    }

    /// Why `alias` is refused, or nil when it is fine.
    static func aliasProblem(_ alias: String) -> String? {
        if isTailnetIPv4(alias) {
            return "tailnet IP(100.64.0.0/10)는 받지 않아. ~/.ssh/config 별칭이나 MagicDNS 이름을 써"
        }
        if ipv4Octets(alias) != nil || alias.contains(":") {
            return "IP 주소는 받지 않아. ~/.ssh/config 에 Host 별칭을 만들어 그 이름을 써"
        }
        return isValidAlias(alias) ? nil : "ssh 는 ~/.ssh/config 별칭이어야 해 (user@, 포트, 띄어쓰기, - 로 시작 안 됨)"
    }

    static func ipv4Octets(_ text: String) -> [Int]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let octets = parts.compactMap { part -> Int? in
            guard (1...3).contains(part.count), part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber) else { return nil }
            return Int(part).flatMap { $0 <= 255 ? $0 : nil }
        }
        return octets.count == 4 ? octets : nil
    }

    /// 100.64.0.0/10, the CGNAT range Tailscale hands out.
    static func isTailnetIPv4(_ text: String) -> Bool {
        guard let octets = ipv4Octets(text) else { return false }
        return octets[0] == 100 && (64...127).contains(octets[1])
    }

    private static let addressPattern = try! NSRegularExpression(pattern: #"(?<![0-9.])\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}(?![0-9])"#)

    static func containsTailnetAddress(_ text: String) -> Bool {
        addressPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).contains { match in
            Range(match.range, in: text).map { isTailnetIPv4(String(text[$0])) } ?? false
        }
    }

    /// Goes into remote shell / PowerShell commands unquoted, so only a safe charset and no "..".
    static func isValidRelayDir(_ dir: String) -> Bool {
        guard dir == "~" || matches(dir, #"^(~/|/)[A-Za-z0-9._/-]*$"#) else { return false }
        return !dir.split(separator: "/").contains("..")
    }

    // MARK: Liveness

    static func livenessArguments(_ host: FloatRemoteHost) -> [String] {
        sshOptions + [host.ssh, host.os == .windows ? "exit 0" : "true"]
    }

    private static let observationLock = NSLock()
    private static var observations: [String: Bool] = [:]

    /// Last result of an existing host check; reading this never opens a connection.
    static func observedAlive(_ host: FloatRemoteHost) -> Bool? {
        observationLock.lock()
        defer { observationLock.unlock() }
        return observations[host.ssh]
    }

    /// `ssh -o BatchMode=yes -o ConnectTimeout=5 <alias> true`. Blocks: call off the main thread.
    static func isAlive(_ host: FloatRemoteHost, runner: FloatRemoteRunning) -> Bool {
        let alive = runner.run(sshExecutable, livenessArguments(host), stdin: nil, timeout: 10).status == 0
        observationLock.lock()
        observations[host.ssh] = alive
        observationLock.unlock()
        return alive
    }

    // MARK: Tailscale (read-only, optional)

    /// `tailscale status --json`, or nil when Tailscale is not installed or answers nothing useful.
    static func tailscaleStatus(runner: FloatRemoteRunning, candidates: [String] = tailscaleCandidates,
                                exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> Data? {
        guard let path = candidates.first(where: exists) else { return nil }
        let result = runner.run(URL(fileURLWithPath: path), ["status", "--json"], stdin: nil, timeout: 5)
        guard result.status == 0, !result.stdout.isEmpty else {
            logger.debug("tailscale status unavailable")
            return nil
        }
        return result.stdout
    }

    /// Peer names to put in `~/.ssh/config` / hosts.json. Never addresses or keys.
    static func tailscaleSuggestions(statusJSON: Data, configured: [FloatRemoteHost]) -> [[String: Any]] {
        guard let root = (try? JSONSerialization.jsonObject(with: statusJSON)) as? [String: Any],
              let peers = root["Peer"] as? [String: Any] else { return [] }
        let aliases = Set(configured.map { $0.ssh.lowercased() })
        return peers.values.compactMap { $0 as? [String: Any] }.compactMap { peer -> [String: Any]? in
            let hostName = peer["HostName"] as? String ?? ""
            var dnsName = peer["DNSName"] as? String ?? ""
            if dnsName.hasSuffix(".") { dnsName.removeLast() }
            guard !hostName.isEmpty || !dnsName.isEmpty else { return nil }
            let short = dnsName.split(separator: ".").first.map(String.init) ?? ""
            let configured = [hostName, dnsName, short].contains { !$0.isEmpty && aliases.contains($0.lowercased()) }
            return [
                "hostName": hostName,
                "dnsName": dnsName,
                "os": peer["OS"] as? String ?? "",
                "online": peer["Online"] as? Bool ?? false,
                "configured": configured,
            ]
        }.sorted { ($0["hostName"] as? String ?? "") < ($1["hostName"] as? String ?? "") }
    }
}

// MARK: Process running

struct FloatRemoteRunResult: Equatable {
    /// Exit status; -1 when the process could not start or timed out.
    var status: Int32
    var stdout: Data
    var stderr: Data
}

/// Runs a program with an argument array (never through a shell). Injected so tests never touch ssh.
protocol FloatRemoteRunning {
    func run(_ executable: URL, _ arguments: [String], stdin: Data?, timeout: TimeInterval) -> FloatRemoteRunResult
}

/// The real runner: Process with an argv array, stdin piped in, killed after `timeout`. Blocks the caller.
/// Output is collected from readability handlers into capped, locked buffers and snapshotted once the process
/// ends, so an ssh multiplexing master that keeps the pipes open can neither hang the call nor race the result.
struct FloatProcessRunner: FloatRemoteRunning {
    /// Most bytes kept per stream; a remote host cannot make the app hold more.
    static let outputCap = 4 * 1024 * 1024

    /// A capped byte buffer filled from a pipe's readability handler.
    private final class Sink {
        private let lock = NSLock()
        private var data = Data()
        private var ended = false
        private let endSignal = DispatchSemaphore(value: 0)

        func attach(_ handle: FileHandle) {
            handle.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                guard let self else { handle.readabilityHandler = nil; return }
                self.lock.lock()
                defer { self.lock.unlock() }
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    if !self.ended { self.ended = true; self.endSignal.signal() }
                } else if self.data.count < FloatProcessRunner.outputCap {
                    self.data.append(chunk.prefix(FloatProcessRunner.outputCap - self.data.count))
                }
            }
        }

        /// Waits up to `grace` for end of file, then returns what arrived.
        func snapshot(grace: TimeInterval) -> Data {
            _ = endSignal.wait(timeout: .now() + grace)
            lock.lock()
            defer { lock.unlock() }
            return data
        }
    }

    func run(_ executable: URL, _ arguments: [String], stdin: Data?, timeout: TimeInterval) -> FloatRemoteRunResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = stdin == nil ? FileHandle.nullDevice : input
        process.standardOutput = output
        process.standardError = errors
        let out = Sink()
        let err = Sink()
        out.attach(output.fileHandleForReading)
        err.attach(errors.fileHandleForReading)
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            return .init(status: -1, stdout: Data(), stderr: Data())
        }
        if let stdin {
            // Only the child keeps the read end, so a write after ssh exits fails with EPIPE instead of blocking;
            // F_SETNOSIGPIPE keeps that from killing the app. The write runs off this thread, so the timeout
            // below covers it too.
            try? input.fileHandleForReading.close()
            let writer = input.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            DispatchQueue.global(qos: .utility).async {
                try? writer.write(contentsOf: stdin)
                try? writer.close()
            }
        }
        let timedOut = finished.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            process.terminate()
            _ = finished.wait(timeout: .now() + 2)
        }
        let stdout = out.snapshot(grace: 1)
        let stderr = err.snapshot(grace: 0.2)
        return .init(status: timedOut ? -1 : process.terminationStatus, stdout: stdout, stderr: stderr)
    }
}
