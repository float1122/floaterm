import Darwin
import Foundation

/// api_app_issue (controller only): connects an app to the local API like Settings ▸ 연결된 앱 does, but the
/// token is written only to `~/.config/floaterm/api-apps/<app id>.token` (0600, new file, never followed
/// through a link) and never returned. Dangerous scopes are refused: granting them stays a Settings-only step
/// with its own confirmation. The owner later copies the token from Settings (토큰 복사, concealed clipboard).
enum FloatAPIIssueTool {
    static let name = "api_app_issue"
    static let names: Set<String> = [name]
    static let defaultDays = 90
    static let maxDays = 365
    /// A token file is one short line; anything larger is not ours.
    static let maxTokenBytes = 256

    static var directory: URL { FloatPeerPaths.configDirectory.appendingPathComponent("api-apps", isDirectory: true) }

    static func tokenFile(id: String, in directory: URL = directory) -> URL {
        directory.appendingPathComponent(id + ".token")
    }

    /// Every tool an internet app may have at all (FloatAPIApp.internetTools). panes_list keeps only the allowed
    /// fields and todo_add answers with id and title only (FloatAPIService.internetText).
    static let defaultTools = FloatAPIApp.internetTools.sorted()

    /// What an app gets when the caller names no tools: those of `defaultTools` inside its scopes, so todo_add
    /// comes only with todo:write.
    static func defaultTools(for scopes: [String], registry: FloatAPIRegistry) -> [String] {
        defaultTools.filter { name in registry.tool(named: name).map { scopes.contains($0.scope) } ?? false }
    }

    struct Request: Equatable {
        var name: String
        var scopes: [String]
        var days: Int
        var tools: [String]
    }

    static func parse(_ args: [String: Any], registry: FloatAPIRegistry) -> Result<Request, FloatBrowserControl.ControlError> {
        guard let name = args["name"] as? String else { return .failure(.init(message: "name (앱 이름) 이 필요해")) }
        guard let scopes = args["scopes"] as? [String], !scopes.isEmpty else {
            return .failure(.init(message: "scopes 는 권한 이름 배열이야 (예: [\"read\"])"))
        }
        if let unknown = scopes.first(where: { registry.scope(named: $0) == nil }) {
            return .failure(.init(message: "모르는 권한: \(unknown)"))
        }
        let dangerous = scopes.filter { registry.isDangerous(scope: $0) }
        guard dangerous.isEmpty else {
            return .failure(.init(message: "위험한 권한(\(dangerous.sorted().joined(separator: ", ")))은 설정 ▸ 연결된 앱에서만 줄 수 있어"))
        }
        var days = defaultDays
        if let raw = args["expiresDays"] {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), !CFNumberIsFloatType(number),
                  (1...maxDays).contains(number.intValue) else {
                return .failure(.init(message: "expiresDays 는 1~\(maxDays) 정수야"))
            }
            days = number.intValue
        }
        var tools = defaultTools(for: scopes, registry: registry)
        if let raw = args["tools"] {
            guard let list = raw as? [String], !list.isEmpty else {
                return .failure(.init(message: "tools 는 도구 이름 배열이야 (예: [\"todo_list\"])"))
            }
            if let refused = list.first(where: { !FloatAPIApp.internetTools.contains($0) }) {
                return .failure(.init(message: "\(refused) 는 인터넷 앱에 줄 수 없어. 줄 수 있는 도구: "
                                          + defaultTools.joined(separator: ", ")))
            }
            tools = list
        }
        return .success(Request(name: name, scopes: scopes, days: days, tools: tools))
    }

    static func run(_ args: [String: Any], store: FloatAPIAppStore = .shared, registry: FloatAPIRegistry? = FloatAPIServer.shared.registry,
                    directory: URL = directory, now: Date = Date(),
                    refresh: () -> Void = { FloatAPIServer.shared.refresh() },
                    audit: (String, [String: Any]) -> Void = { FloatEvents.record($0, paneID: "api", fields: $1) })
        -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        guard let registry else { return .failure(.init(message: "API 도구 목록을 못 읽었어")) }
        let request: Request
        switch parse(args, registry: registry) {
        case .failure(let error): return .failure(error)
        case .success(let parsed): request = parsed
        }
        removeExpired(store.apps, now: now, directory: directory)
        let expiresAt = now.addingTimeInterval(TimeInterval(request.days) * 86_400)
        let created: (app: FloatAPIApp, token: String)
        switch store.create(name: request.name, scopes: request.scopes, expiresAt: expiresAt, tools: request.tools,
                            registry: registry, confirmedDangerous: false) {
        case .failure(let problem): return .failure(.init(message: message(problem)))
        case .success(let pair): created = pair
        }
        let file = tokenFile(id: created.app.id, in: directory)
        guard write(created.token, to: file, directory: directory) else {
            // No file, no app: a token nobody can read must not stay valid.
            store.revoke(id: created.app.id)
            refresh()
            return .failure(.init(message: "토큰 파일을 못 써서 앱 연결을 되돌렸어"))
        }
        refresh()
        // The owner sees it: an api_app_issued event, and the app is listed in Settings ▸ 연결된 앱 as one.
        audit("api_app_issued", ["app": created.app.id, "name": created.app.name, "scopes": created.app.scopes,
                                 "tools": created.app.tools ?? []])
        // No file path in the reply: the owner moves the token from Settings.
        let reply: [String: Any] = [
            "app_id": created.app.id, "name": created.app.name, "scopes": created.app.scopes,
            "tools": created.app.tools ?? [],
            "expiresAt": FloatEventRecord.iso(expiresAt, fractional: false),
            "note": "토큰 값은 화면·답에 안 나와. 오너는 설정 ▸ 연결된 앱 ▸ 토큰 복사로 옮겨",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys]) else {
            return .failure(.init(message: "encode failed"))
        }
        return .success(.init(text: String(decoding: data, as: UTF8.self)))
    }

    /// Creates the directory (0700) and a new 0600 file holding exactly `token`. Refuses an existing file and a
    /// link in the last path component; a directory that is a link or another user's is refused too.
    static func write(_ token: String, to file: URL, directory: URL) -> Bool {
        let dir = directory.path
        if mkdir(dir, 0o700) != 0 && errno != EEXIST { return false }
        var info = stat()
        guard lstat(dir, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else { return false }
        if info.st_mode & 0o077 != 0 { guard chmod(dir, 0o700) == 0 else { return false } }
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let bytes = Array(token.utf8)
        let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        let synced = fsync(fd) == 0
        close(fd)
        guard written == bytes.count, synced else {
            unlink(file.path)
            return false
        }
        return true
    }

    /// The issued token of `app`, read back for Settings ▸ 토큰 복사: only a regular 0600 file of this user, no
    /// link, at most `maxTokenBytes`, that still opens exactly this app. nil otherwise (rotated, revoked, edited).
    static func issuedToken(for app: FloatAPIApp, store: FloatAPIAppStore = .shared, directory: URL = directory) -> String? {
        let path = tokenFile(id: app.id, in: directory).path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= maxTokenBytes else { return nil }
        var buffer = [UInt8](repeating: 0, count: maxTokenBytes)
        let count = read(fd, &buffer, maxTokenBytes)
        guard count > 0, let token = String(bytes: buffer[0..<count], encoding: .utf8) else { return nil }
        // The current secret only: during a rotation's grace the old token still opens the app (review L-2).
        guard case .ok(let found, let secretHash) = store.authenticate(token), found.id == app.id,
              secretHash == found.secret.hash else { return nil }
        return token
    }

    /// Deletes the app's token file (revoke, rotate, copy-and-delete; review L-1). Only a regular file or a
    /// link in that exact place is removed (unlink never follows a link). Missing is fine.
    @discardableResult
    static func removeIssued(id: String, directory: URL = directory) -> Bool {
        guard FloatAPIAppStore.isHex8(id) else { return false }
        let path = tokenFile(id: id, in: directory).path
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFLNK else { return false }
        return unlink(path) == 0
    }

    /// Deletes the token files of expired apps (review LOW): run on each issue, when Settings opens the list
    /// and when the API server refreshes. Returns the ids whose file went.
    @discardableResult
    static func removeExpired(_ apps: [FloatAPIApp], now: Date = Date(), directory: URL = directory) -> [String] {
        apps.filter { $0.isExpired(now: now) }.compactMap { app in
            var info = stat()
            guard lstat(tokenFile(id: app.id, in: directory).path, &info) == 0 else { return nil }
            return removeIssued(id: app.id, directory: directory) ? app.id : nil
        }
    }

    /// True when Settings should offer 토큰 복사 for the app (a file is there; it is checked again on copy).
    static func hasIssuedFile(_ app: FloatAPIApp, directory: URL = directory) -> Bool {
        var info = stat()
        return lstat(tokenFile(id: app.id, in: directory).path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    static func message(_ problem: FloatAPIAppStore.Problem) -> String {
        switch problem {
        case .badName: "이름은 1~\(FloatAPIAppStore.maxName)자, 한 줄로 써 줘"
        case .unknownScope(let scope): "모르는 권한: \(scope)"
        case .noScopes: "권한을 하나 이상 줘"
        case .dangerNotConfirmed: "위험한 권한은 설정 ▸ 연결된 앱에서만 줄 수 있어"
        case .badOrigin(let origin): "출처 형식이 틀렸어: \(origin)"
        case .scopeWithOrigins(let scope): "\(scope) 권한은 출처가 있는 앱에 줄 수 없어"
        case .badTool(let tool): tool.isEmpty ? "도구를 하나 이상 줘" : "이 앱에 줄 수 없는 도구: \(tool) (권한 밖이거나 API로 못 부르는 도구)"
        case .tooMany: "앱은 \(FloatAPIAppStore.maxApps)개까지야"
        case .notFound: "그 앱이 없어"
        case .saveFailed: "저장하지 못했어"
        }
    }
}
