import CoreFoundation
import CryptoKit
import Foundation
import OSLog

/// APNs secrets stay inside this sender; diagnostics contain fixed reasons and numeric status only.
final class FloatMobilePush {
    struct Registration: Codable, Equatable {
        let token: String
        let env: String
        let preview: Bool

        static func parse(_ body: [String: Any]) -> Registration? {
            guard let token = body["token"] as? String, (64...200).contains(token.count), token.count % 2 == 0,
                  token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let env = body["env"] as? String, ["production", "sandbox"].contains(env),
                  let flag = body["preview"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
            return .init(token: token, env: env, preview: flag.boolValue)
        }
    }

    struct Config: Codable {
        let keyPath: String
        let keyID: String
        let teamID: String
        let topic: String
    }

    enum Level: String { case normal, urgent }
    struct Item {
        let kind: String
        let id: String
        let level: Level
        var preview: String? = nil
        var passive = false
        var fromPhone = false
        /// A remote computer's host chat (`GET /v1/hosts`); only on `chat` pushes.
        var host: String? = nil
    }
    struct Response {
        let status: Int
        var reason: String? = nil
    }
    typealias Transport = (URLRequest, @escaping (Response) -> Void) -> Void
    private static let logger = Logger(subsystem: "floaterm", category: "mobile-push")
    private let queue = DispatchQueue(label: "floaterm.mobile.push", qos: .utility)
    private let lock = NSLock()
    private let file: URL
    private let config: () -> Config?
    private let keyLoader: (String) throws -> P256.Signing.PrivateKey
    private let transport: Transport
    private let now: () -> Date
    private let scrub: (String) -> String
    private let record: (String, [String: Any]) -> Void
    private let write: (Data, URL) throws -> Void
    private var registrations: [String: Registration]
    /// Devices dropped from memory whose removal has not reached the file yet (the write failed).
    /// Retried by `retryPendingRemovals` on the server tick; any later successful save also carries it.
    private var pendingRemovals: Set<String> = []
    private var lastSent: [String: Date] = [:]
    private var cachedJWT: (value: String, at: Date, config: Config)?
    private var disabledLogged = false

    init(file: URL, config: @escaping () -> Config? = { nil },
         keyLoader: @escaping (String) throws -> P256.Signing.PrivateKey = { path in
             guard let data = FloatMobilePush.privateData(URL(fileURLWithPath: path)), let pem = String(data: data, encoding: .utf8) else {
                 throw CocoaError(.fileReadNoPermission)
             }
             return try P256.Signing.PrivateKey(pemRepresentation: pem)
         }, transport: @escaping Transport = FloatMobilePush.send,
         now: @escaping () -> Date = Date.init, scrub: @escaping (String) -> String = { $0 },
         record: @escaping (String, [String: Any]) -> Void = { _, _ in },
         write: @escaping (Data, URL) throws -> Void = { try FloatPeerFiles.writePrivate($0, to: $1) }) {
        self.file = file
        self.write = write
        self.config = config
        self.keyLoader = keyLoader
        self.transport = transport
        self.now = now
        self.scrub = scrub
        self.record = record
        if let data = Self.privateData(file), let saved = try? JSONDecoder().decode([String: Registration].self, from: data) {
            registrations = saved.filter { Registration.parse(["token": $0.value.token, "env": $0.value.env, "preview": $0.value.preview]) != nil }
        } else { registrations = [:] }
    }

    /// O_NOFOLLOW + fstat checks the opened inode before any credential bytes are read.
    static func privateData(_ url: URL) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= 64 * 1024 else { return nil }
        return try? handle.readToEnd()
    }

    static func loadConfig(_ url: URL) -> Config? {
        guard let data = privateData(url), let value = try? JSONDecoder().decode(Config.self, from: data),
              value.keyPath.hasPrefix("/"), !value.keyPath.split(separator: "/").contains(".."),
              [value.keyID, value.teamID, value.topic].allSatisfy({ !$0.isEmpty && $0.count <= 200 && $0.utf8.allSatisfy {
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 46 || $0 == 45
              } }) else { return nil }
        return value
    }

    func register(device: String, body: [String: Any]) -> Int {
        guard let value = Registration.parse(body) else { return 400 }
        lock.lock()
        defer { lock.unlock() }
        var next = registrations
        next[device] = value
        guard save(next) else { return 500 }
        registrations = next
        pendingRemovals = []
        return 200
    }

    /// Drops the device's token. It always leaves memory at once (no more pushes to it); false means the file
    /// write failed, so the removal waits in `pendingRemovals` for `retryPendingRemovals`.
    @discardableResult
    func remove(device: String, matching: Registration? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let matching, registrations[device] != matching { return true }
        // Nothing stored for it: no write needed (a device that never registered cannot fail its revoke here).
        guard registrations[device] != nil else { return true }
        var next = registrations
        next[device] = nil
        registrations = next
        lastSent = lastSent.filter { !$0.key.hasPrefix(device + ":") }
        guard save(next) else {
            pendingRemovals.insert(device)
            return false
        }
        pendingRemovals = []
        return true
    }

    /// Drops every registration whose device is not in `devices` (the paired list, read from the device file).
    /// Callers pass only a list that was actually read: an empty list from a failed read must not reach here.
    /// Returns how many were dropped; a failed write leaves them out of memory and pending, as `remove` does.
    @discardableResult
    func prune(keeping devices: Set<String>) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let stale = Set(registrations.keys).subtracting(devices)
        guard !stale.isEmpty else { return 0 }
        var next = registrations
        for device in stale { next[device] = nil }
        registrations = next
        lastSent = lastSent.filter { key, _ in !stale.contains { key.hasPrefix($0 + ":") } }
        if save(next) {
            pendingRemovals = []
        } else {
            pendingRemovals.formUnion(stale)
        }
        return stale.count
    }

    /// Writes the file again when an earlier removal did not reach it. True when nothing is left pending.
    @discardableResult
    func retryPendingRemovals() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !pendingRemovals.isEmpty else { return true }
        guard save(registrations) else { return false }
        pendingRemovals = []
        return true
    }

    var pendingRemovalCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingRemovals.count
    }

    func registration(device: String) -> Registration? {
        lock.lock()
        defer { lock.unlock() }
        return registrations[device]
    }

    private func save(_ values: [String: Registration]) -> Bool {
        guard let data = try? JSONEncoder().encode(values) else { return false }
        return (try? write(data, file)) != nil
    }

    static func payload(_ item: Item, registration: Registration, scrub: (String) -> String) -> [String: Any] {
        var aps: [String: Any] = ["alert": ["body": "1 new message"],
                                  "interruption-level": item.level == .urgent ? "time-sensitive" : item.passive ? "passive" : "active"]
        if !item.passive { aps["sound"] = "default" }
        // Ask titles can contain one-time codes: never preview a code/CAPTCHA card.
        if registration.preview, let preview = item.preview {
            aps["alert"] = ["body": String(FloatMobileText.redact(preview, scrub: scrub).text.prefix(120))]
        }
        var payload: [String: Any] = ["aps": aps, "kind": item.kind, "id": item.id, "level": item.level.rawValue]
        if item.kind == "chat", let host = item.host, FloatRemoteHosts.isValidName(host) { payload["host"] = host }
        return payload
    }

    private static func b64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func jwt(_ config: Config) throws -> String {
        let stamp = now()
        if let cached = cachedJWT, stamp >= cached.at, stamp.timeIntervalSince(cached.at) < 50 * 60,
           cached.config.keyPath == config.keyPath, cached.config.keyID == config.keyID,
           cached.config.teamID == config.teamID, cached.config.topic == config.topic { return cached.value }
        let header = try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": config.keyID])
        let claims = try JSONSerialization.data(withJSONObject: ["iss": config.teamID, "iat": Int(stamp.timeIntervalSince1970)])
        let signing = Self.b64(header) + "." + Self.b64(claims)
        let signature = try keyLoader(config.keyPath).signature(for: Data(signing.utf8)).rawRepresentation
        let value = signing + "." + Self.b64(signature)
        cachedJWT = (value, stamp, config)
        return value
    }

    static let kinds: Set<String> = ["chat", "ask", "decision", "pane", "alert"]

    /// `completion` (optional) hears once whether the push reached at least one device: APNs accepted it, or the
    /// device already got one of this kind within the 10-second coalescing window.
    func enqueue(_ item: Item, devices: Set<String>, completion: ((Bool) -> Void)? = nil) {
        guard !item.fromPhone, Self.kinds.contains(item.kind), !devices.isEmpty else { completion?(false); return }
        queue.async { self.deliver(item, devices: devices, completion: completion) }
    }

    /// Calls `completion` once, after every target answered: true when any of them was ok.
    private final class Tally {
        private let lock = NSLock()
        private var left: Int
        private var ok = false
        private let completion: ((Bool) -> Void)?

        init(_ count: Int, completion: ((Bool) -> Void)?) {
            left = count
            self.completion = completion
        }

        func done(_ success: Bool) {
            lock.lock()
            ok = ok || success
            left -= 1
            let finished = left == 0
            let result = ok
            lock.unlock()
            if finished { completion?(result) }
        }
    }

    /// Internal for injected-transport tests; production always calls it on the utility queue.
    func deliver(_ item: Item, devices: Set<String>, completion: ((Bool) -> Void)? = nil) {
        guard !item.fromPhone, Self.kinds.contains(item.kind),
              (1...64).contains(item.id.count), item.id.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
              }) else { completion?(false); return }
        guard let config = config() else { disabled("config_missing_or_unsafe"); completion?(false); return }
        guard let jwt = try? jwt(config) else { disabled("key_missing_or_unsafe"); completion?(false); return }
        lock.lock()
        let targets = registrations.filter { devices.contains($0.key) }
        lock.unlock()
        guard !targets.isEmpty else { completion?(false); return }
        let tally = Tally(targets.count, completion: completion)
        for (device, registration) in targets {
            let key = device + ":" + item.kind + (item.host.map { ":" + $0 } ?? "")
            let stamp = now()
            lock.lock()
            let due = stamp.timeIntervalSince(lastSent[key] ?? .distantPast) >= 10
            if due { lastSent[key] = stamp }
            lock.unlock()
            guard due else { tally.done(true); continue }
            let host = registration.env == "sandbox" ? "api.sandbox.push.apple.com" : "api.push.apple.com"
            guard let url = URL(string: "https://\(host)/3/device/\(registration.token)"),
                  let body = try? JSONSerialization.data(withJSONObject: Self.payload(item, registration: registration, scrub: scrub))
            else { tally.done(false); continue }
            var request = URLRequest(url: url, timeoutInterval: 10)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("bearer " + jwt, forHTTPHeaderField: "authorization")
            request.setValue(config.topic, forHTTPHeaderField: "apns-topic")
            request.setValue("alert", forHTTPHeaderField: "apns-push-type")
            request.setValue(item.passive ? "5" : "10", forHTTPHeaderField: "apns-priority")
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            transport(request) { [weak self] response in
                tally.done(response.status == 200)
                guard let self else { return }
                self.record("mobile_push", ["kind": item.kind, "level": item.level.rawValue, "status": response.status])
                if response.status == 410 || (response.status == 400 && response.reason == "BadDeviceToken") {
                    self.remove(device: device, matching: registration)
                }
            }
        }
    }

    /// Waits only for already queued sender work; used by deterministic injected-transport tests.
    func flush() { queue.sync {} }

    private func disabled(_ reason: String) {
        guard !disabledLogged else { return }
        disabledLogged = true
        Self.logger.notice("push disabled: \(reason, privacy: .public)")
    }

    /// URLSession negotiates HTTP/2 with APNs over TLS; ephemeral sessions never persist credentials.
    static func send(_ request: URLRequest, completion: @escaping (Response) -> Void) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        session.dataTask(with: request) { data, response, _ in
            let reason = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["reason"] as? String
            completion(Response(status: (response as? HTTPURLResponse)?.statusCode ?? 0, reason: reason))
            session.finishTasksAndInvalidate()
        }.resume()
    }
}
