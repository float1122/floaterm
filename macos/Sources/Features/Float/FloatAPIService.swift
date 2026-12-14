import Foundation

/// Where a request came in: the loopback TCP port, the api.sock Unix socket, or the external port (127.0.0.1 on
/// FloatAPIServer.externalPort, meant to sit behind the owner's own tunnel: /v1/mcp for internet apps only).
enum FloatAPITransport: String {
    case tcp, unix, external
}

/// An API refusal: status, a stable code and a short fixed message (never request data or secrets).
struct FloatAPIError: Error, Equatable {
    let status: Int
    let code: String
    let message: String
    var scope: String? = nil

    static let badRequest = FloatAPIError(status: 400, code: "bad_request", message: "malformed request")
    static let badJSON = FloatAPIError(status: 400, code: "bad_json", message: "body must be a JSON object")
    static let unauthorized = FloatAPIError(status: 401, code: "unauthorized", message: "missing, unknown or revoked token")
    static let expired = FloatAPIError(status: 401, code: "token_expired", message: "token expired")
    static let badHost = FloatAPIError(status: 403, code: "bad_host", message: "Host must be 127.0.0.1:\(FloatAPIRegistry.port) (connect to 127.0.0.1, not localhost)")
    static let originRefused = FloatAPIError(status: 403, code: "origin_refused", message: "Origin is not allowed for this app")
    static let ownerDenied = FloatAPIError(status: 403, code: "owner_denied", message: "the owner did not allow this call")
    static let notFound = FloatAPIError(status: 404, code: "not_found", message: "no such route or tool")
    static let methodNotAllowed = FloatAPIError(status: 405, code: "method_not_allowed", message: "method not allowed")
    static let tooLarge = FloatAPIError(status: 413, code: "too_large", message: "request too large")
    static let badPaneID = FloatAPIError(status: 400, code: "bad_pane_id", message: "pane must be a pane UUID from panes_list, exactly")
    static let tooLongToConfirm = FloatAPIError(status: 413, code: "too_long_to_confirm",
                                                message: "everything the owner must approve must show as is: plain, at most 1000 characters per value, no control, invisible or masked parts")
    static let unsupportedMedia = FloatAPIError(status: 415, code: "unsupported_media_type", message: "send Content-Type: application/json")
    static let rateLimited = FloatAPIError(status: 429, code: "rate_limited", message: "too many requests")
    static let notAvailable = FloatAPIError(status: 501, code: "not_available", message: "this tool is reserved and not available yet")
    static let busy = FloatAPIError(status: 503, code: "app_busy", message: "Floaterm is busy; the call did not run")
    static let timedOut = FloatAPIError(status: 504, code: "timed_out", message: "no answer in time; the call may still finish")

    static func scopeRequired(_ scope: String) -> FloatAPIError {
        FloatAPIError(status: 403, code: "scope_required", message: "this token lacks the scope", scope: scope)
    }

    var response: FloatMobileResponse {
        var error: [String: Any] = ["code": code, "message": message]
        if let scope { error["scope"] = scope }
        // RFC 6750: a 401 names the scheme, so MCP clients read it as "token rejected", not "server broken".
        let extra: [(String, String)] = status == 401 ? [("WWW-Authenticate", "Bearer error=\"invalid_token\"")] : []
        return FloatMobileResponse.json(status, ["error": error], extra: extra)
    }
}

/// A strict HTTP/1.1 parser for the API (like the mobile one, plus OPTIONS and a 1 MB body): one request per
/// connection, Content-Length bodies only, no repeated headers, ASCII header block of at most 8 KB.
enum FloatAPIHTTP {
    static let methods: Set<String> = ["GET", "POST", "OPTIONS"]
    static let maxHeaderBytes = 8 * 1024
    static let maxBodyBytes = 1_000_000
    static let maxHeaders = 40
    static let maxTarget = 2048

    enum Head: Equatable {
        case needMore
        case done(request: FloatMobileRequest, headerLength: Int, contentLength: Int)
        case invalid(FloatAPIError)
    }

    static func parseHead(_ buffer: Data, bodyLimit: Int = maxBodyBytes) -> Head {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return buffer.count > maxHeaderBytes ? .invalid(.tooLarge) : .needMore
        }
        let headerLength = end.upperBound - buffer.startIndex
        guard headerLength <= maxHeaderBytes else { return .invalid(.tooLarge) }
        let headBytes = buffer[buffer.startIndex..<end.lowerBound]
        guard headBytes.allSatisfy({ ($0 >= 0x20 && $0 < 0x7F) || $0 == 0x0D || $0 == 0x0A || $0 == 0x09 }),
              let text = String(data: headBytes, encoding: .ascii) else { return .invalid(.badRequest) }
        var lines = text.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, requestLine[2] == "HTTP/1.1" else { return .invalid(.badRequest) }
        let method = String(requestLine[0])
        let target = String(requestLine[1])
        guard methods.contains(method) else { return .invalid(.methodNotAllowed) }
        guard target.hasPrefix("/"), target.count <= maxTarget, !target.contains("#") else { return .invalid(.badRequest) }
        guard lines.count <= maxHeaders else { return .invalid(.tooLarge) }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), line.first != " ", line.first != "\t" else { return .invalid(.badRequest) }
            let name = line[..<colon].lowercased()
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return .invalid(.badRequest) }
            guard headers[name] == nil else { return .invalid(.badRequest) }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil else { return .invalid(.badRequest) }
        var contentLength = 0
        if let raw = headers["content-length"] {
            guard !raw.isEmpty, raw.count <= 10, raw.allSatisfy({ ("0"..."9").contains($0) }), let value = Int(raw) else {
                return .invalid(.badRequest)
            }
            contentLength = value
        }
        guard contentLength <= bodyLimit else { return .invalid(.tooLarge) }
        return .done(request: FloatMobileRequest(method: method, target: target, headers: headers, body: Data()),
                     headerLength: headerLength, contentLength: contentLength)
    }

    /// A whole request held in memory; nil while more bytes are needed.
    static func parse(_ buffer: Data, bodyLimit: Int = maxBodyBytes) -> Result<FloatMobileRequest, FloatAPIError>? {
        switch parseHead(buffer, bodyLimit: bodyLimit) {
        case .needMore: return nil
        case .invalid(let error): return .failure(error)
        case .done(var request, let headerLength, let contentLength):
            let available = buffer.count - headerLength
            guard available >= contentLength else { return nil }
            guard available == contentLength else { return .failure(.badRequest) }
            request.body = Data(buffer.suffix(contentLength))
            return .success(request)
        }
    }
}

/// The local API's request handling, apart from sockets: Host/Origin checks, tokens, scopes, limits, the owner
/// ask for dangerous calls, audit events and output scrubbing. The tools themselves run through `execute`.
final class FloatAPIService {
    typealias ToolResult = Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError>

    struct Dependencies {
        var store: FloatAPIAppStore
        var registry: () -> FloatAPIRegistry?
        var limiter = FloatAPIRateLimiter()
        /// The whole external port together (every caller there is the tunnel on 127.0.0.1).
        var externalGate = FloatAPIRateLimiter(normal: .init(perSecond: 5, burst: 20))
        var throttle = FloatAPIAuthThrottle()
        /// True when a tool has a handler (reserved tools answer 501).
        var isAvailable: (String) -> Bool
        /// Runs one tool for the app; calls back once, on any thread.
        var execute: (FloatAPITool, [String: Any], FloatAPIApp, @escaping (ToolResult) -> Void) -> Void
        /// Asks the owner before a call that asks every time (FloatAPIRegistry.mustAsk(tool:args:app:)); gets the call's
        /// arguments so the question can say what it will do. `.cannotShow`: the question could not show
        /// everything faithfully (FloatAPIOwnerAsk.summary), so the owner was never asked.
        /// The owner question; answers the verdict and the arguments an allowed call runs with.
        var ask: (FloatAPIApp, FloatAPITool, [String: Any], @escaping (FloatAPIOwnerAsk.Verdict, [String: Any]) -> Void) -> Void
        /// One event-feed record (type, fields). Never request arguments or tool output.
        var audit: (String, [String: Any]) -> Void
        /// The owner question's mask (FloatAPIOwnerAsk.liveScrub: UUID tokens kept); nil = `scrub`.
        var askScrub: ((String) -> String)? = nil
        /// Secret registry scrub + text redaction for everything a tool returns.
        var scrub: (String) -> String
        /// Event feed pages (byte cursor, limit) and the current end of the feed.
        var readEvents: (UInt64, Int) -> FloatEventLog.Page
        var eventsEnd: () -> UInt64
        var readImage: (String) -> Data? = { path in
            guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber,
                  size.intValue <= 8 * 1024 * 1024 else { return nil }
            return FileManager.default.contents(atPath: path)
        }
        var now: () -> Date = Date.init
        /// Runs a block after a delay (the tarpit for failed tokens). Tests run it at once.
        var after: (TimeInterval, @escaping () -> Void) -> Void = { delay, block in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: block)
        }
        var version: String = ""
        var port: UInt16 = FloatAPIRegistry.port
    }

    enum Outcome {
        case response(FloatMobileResponse)
        /// GET /v1/events: the listener sends `head`, then runs the stream with `stream(_:)` steps.
        case stream(head: FloatMobileResponse, state: StreamState)
    }

    let deps: Dependencies
    private let deniedLock = NSLock()
    private var lastDenied: [String: Date] = [:]

    init(_ deps: Dependencies) {
        self.deps = deps
    }

    // MARK: Wire

    /// The bytes of a whole response: like FloatMobileResponse.serialized, with the API's status texts and no
    /// Content-Length on 204.
    static func wire(_ response: FloatMobileResponse) -> Data {
        var head = "HTTP/1.1 \(response.status) \(reason(response.status))\r\n"
        for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
        if response.status != 204 { head += "Content-Length: \(response.body.count)\r\n" }
        if !response.headers.contains(where: { $0.0.lowercased() == "cache-control" }) { head += "Cache-Control: no-store\r\n" }
        head += "Connection: close\r\nX-Content-Type-Options: nosniff\r\n\r\n"
        return Data(head.utf8) + (response.status == 204 ? Data() : response.body)
    }

    /// The head of an event stream: no length, the connection stays open until either side ends it.
    static func streamHead(_ response: FloatMobileResponse) -> Data {
        var head = "HTTP/1.1 \(response.status) \(reason(response.status))\r\n"
        for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
        head += "Connection: close\r\nX-Content-Type-Options: nosniff\r\n\r\n"
        return Data(head.utf8)
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 204: "No Content"
        case 415: "Unsupported Media Type"
        case 504: "Gateway Timeout"
        default: FloatMobileResponse.reason(status)
        }
    }

    // MARK: Requests

    func handle(_ request: FloatMobileRequest, transport: FloatAPITransport, completion: @escaping (Outcome) -> Void) {
        let reply: (FloatMobileResponse) -> Void = { completion(.response($0)) }
        if transport == .external {
            return handleExternal(request, reply: reply)
        }
        guard Self.isAllowedHost(request.header("host"), transport: transport, port: deps.port) else {
            recordDenied("bad_host", app: nil)
            return reply(FloatAPIError.badHost.response)
        }
        let origin = request.header("origin")
        let knownOrigins = Set(deps.store.apps.flatMap(\.allowedOrigins))
        if let origin, !knownOrigins.contains(origin.lowercased()) {
            recordDenied("origin", app: nil)
            return reply(FloatAPIError.originRefused.response)
        }
        if request.method == "OPTIONS" {
            guard let origin else { return reply(FloatAPIError.methodNotAllowed.response) }
            return reply(Self.preflight(origin: origin.lowercased(), privateNetwork: request.header("access-control-request-private-network") == "true"))
        }
        let app: FloatAPIApp
        let secretHash: String
        switch authenticate(request) {
        case .failure(let refusal):
            // Failed tokens wait (tarpit); a valid token is never delayed or refused here.
            guard refusal.delay > 0 else { return reply(refusal.error.response) }
            return deps.after(refusal.delay) { reply(refusal.error.response) }
        case .success(let found):
            app = found.app
            secretHash = found.secretHash
        }
        var cors: [(String, String)] = []
        if let origin {
            guard app.allowedOrigins.contains(origin.lowercased()) else {
                audit(app: app, tool: nil, outcome: "denied", reason: "origin")
                return reply(FloatAPIError.originRefused.response)
            }
            cors = [("Access-Control-Allow-Origin", origin.lowercased()), ("Vary", "Origin")]
        }
        guard let registry = deps.registry() else { return reply(FloatAPIError.busy.response) }
        let send: (FloatMobileResponse) -> Void = { response in
            var out = response
            out.headers += cors + [("X-Floaterm-API", "\(FloatAPIRegistry.apiVersion)")]
            reply(out)
        }
        let path = request.path
        switch (request.method, path) {
        case ("GET", "/v1/meta"):
            guard deps.limiter.take(app: app.id, dangerous: false, now: deps.now()) else { return send(FloatAPIError.rateLimited.response) }
            send(.json(200, meta(app, transport: transport)))
        case ("GET", "/v1/tools"):
            guard deps.limiter.take(app: app.id, dangerous: false, now: deps.now()) else { return send(FloatAPIError.rateLimited.response) }
            send(.json(200, ["tools": Self.toolList(registry, granted: Set(app.scopes), app: app)]))
        case ("GET", "/v1/events"):
            switch openStream(request, app: app, secretHash: secretHash) {
            case .failure(let error): send(error.response)
            case .success(let state):
                var head = FloatMobileResponse(status: 200, headers: [("Content-Type", "text/event-stream"), ("Cache-Control", "no-store"),
                                                                      ("X-Accel-Buffering", "no")], body: Data())
                head.headers += cors + [("X-Floaterm-API", "\(FloatAPIRegistry.apiVersion)")]
                completion(.stream(head: head, state: state))
            }
        case ("POST", _) where path.hasPrefix("/v1/tools/"):
            callTool(String(path.dropFirst("/v1/tools/".count)), request: request, app: app, registry: registry, reply: send)
        case ("POST", FloatAPIMCP.path):
            handleMCP(request, app: app, registry: registry, reply: send)
        case (_, "/v1/meta"), (_, "/v1/tools"), (_, "/v1/events"), (_, FloatAPIMCP.path):
            send(FloatAPIError.methodNotAllowed.response)
        case (_, _) where path.hasPrefix("/v1/tools/"):
            send(FloatAPIError.methodNotAllowed.response)
        default:
            send(FloatAPIError.notFound.response)
        }
    }

    /// The external port: only `POST /v1/mcp`, only internet apps (a token whose app has a tool list), no Origin,
    /// and a cap for the whole port on top of each app's own. Host is not checked: the port sits behind a proxy
    /// that names its own host, and it holds no cookie or ambient right a rebinding page could use (a Bearer is
    /// required and any Origin is refused). Everything else answers 404 with no hint of the other routes.
    private func handleExternal(_ request: FloatMobileRequest, reply send: @escaping (FloatMobileResponse) -> Void) {
        // Every answer says which port it came from: the Settings check tells "reached the external port" apart
        // from a tunnel pointed at the local one.
        let reply: (FloatMobileResponse) -> Void = { response in
            var out = response
            out.headers.append((FloatAPIExternal.portHeader, FloatAPIExternal.portHeaderValue))
            send(out)
        }
        guard request.method == "POST", request.path == FloatAPIMCP.path else {
            recordDenied("external_route", app: nil)
            return reply(FloatAPIError.notFound.response)
        }
        guard request.header("origin") == nil else {
            recordDenied("external_origin", app: nil)
            return reply(FloatAPIError.originRefused.response)
        }
        guard deps.externalGate.take(app: Self.externalKey, dangerous: false, now: deps.now()) else {
            recordDenied("external_rate", app: nil)
            return reply(FloatAPIError.rateLimited.response)
        }
        let app: FloatAPIApp
        // A Settings app's token never works here, whatever its scopes: it answers like an unknown token, and its
        // lastUsedAt is not touched (review L4).
        switch authenticate(request, internetOnly: true) {
        case .failure(let refusal):
            guard refusal.delay > 0 else { return reply(refusal.error.response) }
            return deps.after(refusal.delay) { reply(refusal.error.response) }
        case .success(let found):
            app = found.app
        }
        guard let registry = deps.registry() else { return reply(FloatAPIError.busy.response) }
        handleMCP(request, app: app, registry: registry) { response in
            var out = response
            out.headers += [("X-Floaterm-API", "\(FloatAPIRegistry.apiVersion)")]
            reply(out)
        }
    }

    /// The external port's shared bucket in `externalGate`.
    static let externalKey = "external-port"

    /// Strict Host: over TCP only 127.0.0.1 on the API port. `localhost` is refused there: a client that uses it
    /// may reach ::1, where another program can listen if Floaterm could not bind it (review L-A4), so such a
    /// client fails at once instead of working until the day its token goes elsewhere. Over the Unix socket
    /// (no address to take) also localhost, with or without the port.
    static func isAllowedHost(_ raw: String?, transport: FloatAPITransport, port: UInt16) -> Bool {
        guard let host = raw?.lowercased(), !host.isEmpty else { return false }
        if host == "127.0.0.1:\(port)" { return true }
        return transport == .unix && ["localhost", "127.0.0.1", "localhost:\(port)"].contains(host)
    }

    static func preflight(origin: String, privateNetwork: Bool) -> FloatMobileResponse {
        var headers: [(String, String)] = [
            ("Access-Control-Allow-Origin", origin), ("Vary", "Origin"),
            ("Access-Control-Allow-Methods", "GET, POST"),
            ("Access-Control-Allow-Headers", "Authorization, Content-Type, Last-Event-ID, MCP-Protocol-Version"),
            ("Access-Control-Max-Age", "600"),
        ]
        if privateNetwork { headers.append(("Access-Control-Allow-Private-Network", "true")) }
        return FloatMobileResponse(status: 204, headers: headers, body: Data())
    }

    struct Refusal: Error {
        var error: FloatAPIError
        /// Wait this long before answering (failed tokens only).
        var delay: TimeInterval = 0
    }

    /// Bearer token → app. The token is checked first, so a valid one always passes; only failures count, and
    /// they are slowed down (FloatAPIAuthThrottle), never locked out.
    /// `internetOnly` (the external port): a Settings app's token fails like an unknown one, before it is touched.
    private func authenticate(_ request: FloatMobileRequest, internetOnly: Bool = false) -> Result<(app: FloatAPIApp, secretHash: String), Refusal> {
        let now = deps.now()
        guard let token = Self.bearer(request.header("authorization")) else {
            recordDenied("no_token", app: nil)
            return .failure(Refusal(error: .unauthorized, delay: deps.throttle.fail("?", now: now)))
        }
        let claimed = FloatAPIAppStore.parse(token)?.id ?? "?"
        switch deps.store.authenticate(token) {
        case .ok(let app, let secretHash):
            if internetOnly, app.tools == nil {
                recordDenied("external_local_app", app: app.id)
                return .failure(Refusal(error: .unauthorized, delay: deps.throttle.fail(app.id, now: now)))
            }
            deps.store.touch(id: app.id)
            return .success((app, secretHash))
        case .expired(let id8):
            recordDenied("expired", app: id8)
            return .failure(Refusal(error: .expired))
        case .malformed, .unknown:
            recordDenied("bad_token", app: claimed == "?" ? nil : claimed)
            return .failure(Refusal(error: .unauthorized, delay: deps.throttle.fail(claimed, now: now)))
        }
    }

    /// True when the request carries a token that opens an app (no counting, no audit): the listener moves such
    /// connections into its reserved slots (FloatAPIConnectionSlots).
    /// On the external port only an internet app's token counts.
    func isAuthentic(_ request: FloatMobileRequest, transport: FloatAPITransport = .tcp) -> Bool {
        guard let token = Self.bearer(request.header("authorization")),
              case .ok(let app, _) = deps.store.authenticate(token) else { return false }
        return transport != .external || app.tools != nil
    }

    /// Whether a call of this tool may wait for the owner (for the listener's connection wait).
    func mayAsk(tool name: String) -> Bool {
        guard let tool = deps.registry()?.tool(named: name) else { return false }
        return deps.registry()?.isDangerous(scope: tool.scope) ?? true
    }

    static func bearer(_ header: String?) -> String? {
        guard let header else { return nil }
        let parts = header.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        let token = parts[1].trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }

    private func meta(_ app: FloatAPIApp, transport: FloatAPITransport) -> [String: Any] {
        var info: [String: Any] = ["id": app.id, "name": app.name, "scopes": app.scopes, "askScopes": app.askScopes]
        info["expiresAt"] = app.expiresAt.map { FloatEventRecord.iso($0, fractional: false) as Any } ?? NSNull()
        return ["api": FloatAPIRegistry.apiVersion, "floaterm": deps.version, "transport": transport.rawValue, "app": info]
    }

    /// The only panes_list fields an internet app (one with a tool allowlist) gets. Anything else is dropped,
    /// a field added later included: titles, session names, account names and paths name the Mac user, projects
    /// and people. Unparsable output, or output that is not a list of rows, gives nothing.
    static let internetPaneFields: Set<String> = [
        "paneID", "role", "isController", "state", "busy", "subagents", "claude_running", "crashed", "quota",
        "authFailing", "pinned", "tokens1h", "subagentCap",
    ]
    /// The fields kept inside a row's `quota` (FloatEvents.quotaFields), same rule.
    static let internetQuotaFields: Set<String> = ["remaining5h", "remaining7d", "resetsAt", "source"]

    static func internetText(_ text: String, tool: String) -> String {
        if tool == "todo_add" { return internetTodoAdded(text) }
        guard tool == "panes_list" else { return text }
        guard let rows = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any] else { return "[]" }
        // Only plain values: a list or object under an allowed name could carry anything.
        func keep(_ dict: [String: Any], _ allowed: Set<String>) -> [String: Any] {
            dict.filter { allowed.contains($0.key) && ($0.key == "quota" || $0.value is String
                || $0.value is NSNumber || $0.value is NSNull) }
        }
        let out: [[String: Any]] = rows.compactMap { item in
            guard let row = item as? [String: Any] else { return nil }
            var kept = keep(row, internetPaneFields)
            if let quota = kept["quota"] {
                if let fields = quota as? [String: Any] { kept["quota"] = keep(fields, internetQuotaFields) }
                else if !(quota is NSNull) { kept.removeValue(forKey: "quota") }
            }
            return kept
        }
        guard let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    /// todo_add for an internet app: the new to-do's id and title only (no assignee, session names, warnings or
    /// history). Anything else gives `{"ok":false}`.
    static func internetTodoAdded(_ text: String) -> String {
        var out: [String: Any] = ["ok": false]
        if let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
           object["ok"] as? Bool == true, let todo = object["todo"] as? [String: Any],
           let id = todo["id"] as? String, let title = todo["title"] as? String {
            out = ["ok": true, "todo": ["id": id, "title": title]]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return "{\"ok\":false}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Tools a token may call: never-listed and pane-bound tools are never in it, nor tools outside the app's
    /// allowlist.
    static func toolList(_ registry: FloatAPIRegistry, granted: Set<String>, app: FloatAPIApp? = nil) -> [[String: Any]] {
        registry.tools(granted: granted).filter { app?.allows(tool: $0.name) ?? true }.map { tool in
            ["name": tool.name, "description": tool.description, "scope": tool.scope,
             "danger": registry.isDangerous(scope: tool.scope), "inputSchema": tool.inputSchema]
        }
    }

    // MARK: Tools

    /// One tool call for an app (also reached from POST /v1/mcp, FloatAPIMCP).
    func callTool(_ name: String, request: FloatMobileRequest, app: FloatAPIApp, registry: FloatAPIRegistry,
                          reply: @escaping (FloatMobileResponse) -> Void) {
        let deny = { [self] (tool: String?, reason: String, error: FloatAPIError) in
            audit(app: app, tool: tool, outcome: "denied", reason: reason, error: error)
            reply(error.response)
        }
        // Unknown, pane-bound and never-listed tools all look the same: not found.
        guard let tool = registry.tool(named: name), registry.isExposed(tool), !FloatAPIRegistry.isNeverName(name) else {
            return deny(nil, "not_found", .notFound)
        }
        // An internet app's allowlist: a tool outside it does not exist for that app (not listed either).
        guard app.allows(tool: tool.name) else {
            return deny(nil, "not_found", .notFound)
        }
        guard app.scopes.contains(tool.scope) else {
            return deny(tool.name, "scope", .scopeRequired(tool.scope))
        }
        // Scopes like remote:wake never run for tokens that browser pages may use, whatever the tool does itself.
        guard !(FloatAPIRegistry.noOriginScopes.contains(tool.scope) && !app.allowedOrigins.isEmpty) else {
            return deny(tool.name, "origin_scope", .originRefused)
        }
        var args: [String: Any] = [:]
        if !request.body.isEmpty {
            guard request.header("content-type")?.lowercased().hasPrefix("application/json") == true else {
                return reply(FloatAPIError.unsupportedMedia.response)
            }
            guard let object = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] else {
                return reply(FloatAPIError.badJSON.response)
            }
            args = object
        }
        guard let canonical = FloatAPIDispatch.canonicalPaneArgs(tool: tool.name, args: args) else {
            return deny(tool.name, "bad_pane_id", .badPaneID)
        }
        args = canonical
        let dangerous = registry.isDangerous(scope: tool.scope)
        guard deps.limiter.take(app: app.id, dangerous: dangerous, now: deps.now()) else {
            return deny(tool.name, "rate", .rateLimited)
        }
        guard deps.isAvailable(tool.name) else {
            audit(app: app, tool: tool.name, outcome: "not_available", reason: nil, error: .notAvailable)
            return reply(FloatAPIError.notAvailable.response)
        }
        let asks = dangerous && FloatAPIRegistry.mustAsk(tool: tool, args: args, app: app)
        // The handoff ask validates the engine, folder and ticket before checking its summary.
        if asks, tool.name != "job_handoff",
           FloatAPIOwnerAsk.cannotShow(tool: tool.name, args: args, scrub: deps.askScrub ?? deps.scrub) != nil {
            return deny(tool.name, "too_long_to_confirm", .tooLongToConfirm)
        }
        guard deps.limiter.enter(app: app.id) else {
            return deny(tool.name, "concurrency", .rateLimited)
        }
        let run = { [self] (args: [String: Any]) in
            deps.execute(tool, args, app) { [self] result in
                deps.limiter.leave(app: app.id)
                switch result {
                case .success(let output):
                    audit(app: app, tool: tool.name, outcome: "ok", reason: nil)
                    let text = app.tools == nil ? output.text : Self.internetText(output.text, tool: tool.name)
                    var body: [String: Any] = ["ok": true, "text": Self.toolText(text, tool: tool.name, scrub: deps.scrub)]
                    if let path = output.imagePath, let png = deps.readImage(path) { body["image"] = png.base64EncodedString() }
                    reply(.json(200, body))
                case .failure(let error):
                    let message = deps.scrub(error.message)
                    // The app got this same text back; the log keeps a short one-line copy (never args or output).
                    audit(app: app, tool: tool.name, outcome: "error", reason: Self.shortReason(message),
                          status: 200, code: "tool_error")
                    reply(.json(200, ["ok": false, "error": message]))
                }
            }
        }
        guard asks else { return run(args) }
        deps.ask(app, tool, args) { [self] verdict, pinned in
            switch verdict {
            case .allowed:
                run(pinned)
            case .denied:
                deps.limiter.leave(app: app.id)
                audit(app: app, tool: tool.name, outcome: "owner_denied", reason: nil, error: .ownerDenied)
                reply(FloatAPIError.ownerDenied.response)
            case .cannotShow:
                deps.limiter.leave(app: app.id)
                deny(tool.name, "too_long_to_confirm", .tooLongToConfirm)
            case .refused(let message):
                deps.limiter.leave(app: app.id)
                let text = deps.scrub(message)
                audit(app: app, tool: tool.name, outcome: "error", reason: Self.shortReason(text),
                      status: 200, code: "tool_error")
                reply(.json(200, ["ok": false, "error": text]))
            }
        }
    }

    /// Preserve generated job and schedule identifiers after masking tool output.
    static func toolText(_ text: String, tool: String, scrub: (String) -> String) -> String {
        if tool == "pane_wake",
           let original = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
           let id = (original["schedule"] as? [String: Any])?["id"] as? String, UUID(uuidString: id) != nil,
           var cleaned = scrubbed(original, scrub: scrub) as? [String: Any],
           var schedule = cleaned["schedule"] as? [String: Any] {
            // The schedule ID is generated here. The app name and tag still pass through the secret scrub.
            schedule["id"] = id
            cleaned["schedule"] = schedule
            if let data = try? JSONSerialization.data(withJSONObject: cleaned, options: [.sortedKeys]) {
                return String(decoding: data, as: UTF8.self)
            }
        }
        if tool == "client_exec_status" {
            guard var row = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return "{}" }
            if let log = row["log"] as? String { row["log"] = (log as NSString).lastPathComponent }
            guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return "{}" }
            let masked = scrub(String(decoding: data, as: UTF8.self))
            guard let log = row["log"] as? String, log.hasSuffix(".log"),
                  FloatClientJobLog.validID(String(log.dropLast(4))),
                  var cleaned = (try? JSONSerialization.jsonObject(with: Data(masked.utf8))) as? [String: Any] else {
                return masked
            }
            cleaned["log"] = log
            guard let cleanData = try? JSONSerialization.data(withJSONObject: cleaned, options: [.sortedKeys]) else {
                return masked
            }
            return String(decoding: cleanData, as: UTF8.self)
        }
        let masked = scrub(text)
        guard ["job_view", "job_handoff"].contains(tool)
                || (tool == "events_since" && text.contains(FloatEvents.altJobDone)),
              let original = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              var row = (try? JSONSerialization.jsonObject(with: Data(masked.utf8))) as? [String: Any] else { return masked }
        if tool == "events_since" {
            guard let events = original["events"] as? [[String: Any]],
                  events.contains(where: { $0["type"] as? String == FloatEvents.altJobDone }),
                  let cleaned = row["events"] as? [[String: Any]], events.count == cleaned.count else { return masked }
            row["events"] = zip(events, cleaned).map { preserveAltJobID(from: $0.0, in: $0.1) }
        } else {
            for key in ["job_id", "paneID"] {
                if let id = original[key] as? String, FloatClientJobLog.validID(id) { row[key] = id }
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return masked }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Audit

    /// api_call {app, tool, outcome, reason, status, code}: never arguments or output. A refusal carries its HTTP
    /// status and error code; a tool error carries status 200, code tool_error and a short reason.
    private func audit(app: FloatAPIApp, tool: String?, outcome: String, reason: String?,
                       error: FloatAPIError? = nil, status: Int? = nil, code: String? = nil) {
        var fields: [String: Any] = ["app": app.id, "outcome": outcome]
        if let tool { fields["tool"] = tool }
        if let reason { fields["reason"] = reason }
        if let status = status ?? error?.status { fields["status"] = status }
        if let code = code ?? error?.code { fields["code"] = code }
        deps.audit("api_call", fields)
    }

    static let shortReasonLimit = 80

    /// One line, control characters dropped, at most `shortReasonLimit` characters.
    static func shortReason(_ text: String) -> String {
        let line = String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        }))
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count <= shortReasonLimit ? trimmed : String(trimmed.prefix(shortReasonLimit - 1)) + "…"
    }

    /// api_denied {reason, app?} for requests without a valid token, at most once a minute per reason.
    private func recordDenied(_ reason: String, app: String?) {
        let now = deps.now()
        deniedLock.lock()
        let last = lastDenied[reason]
        let due = last.map { now.timeIntervalSince($0) >= 60 } ?? true
        if due { lastDenied[reason] = now }
        deniedLock.unlock()
        guard due else { return }
        var fields: [String: Any] = ["reason": reason]
        if let app, FloatAPIAppStore.isHex8(app) { fields["app"] = app }
        deps.audit("api_denied", fields)
    }

    // MARK: Event stream

    struct StreamState {
        let appID: String
        /// Stored hash of the secret that opened the stream: it ends when that secret stops working (rotation
        /// grace over, app revoked or expired).
        let secretHash: String
        var cursor: UInt64
        let openedAt: Date
        var lastWrite: Date
    }

    static let streamTick: TimeInterval = 1
    static let streamKeepAlive: TimeInterval = 15
    static let streamMaxDuration: TimeInterval = 60 * 60
    static let streamPage = 100

    private func openStream(_ request: FloatMobileRequest, app: FloatAPIApp, secretHash: String) -> Result<StreamState, FloatAPIError> {
        guard app.scopes.contains("read") || app.scopes.contains("messenger:read") else {
            audit(app: app, tool: nil, outcome: "denied", reason: "scope")
            return .failure(.scopeRequired("read"))
        }
        // An internet app (tool allowlist) never gets the event stream: it is events_since by another door.
        guard app.tools == nil else {
            audit(app: app, tool: nil, outcome: "denied", reason: "tools")
            return .failure(.notFound)
        }
        guard deps.limiter.take(app: app.id, dangerous: false, now: deps.now()) else { return .failure(.rateLimited) }
        let raw = request.header("last-event-id") ?? request.query["cursor"]
        let cursor: UInt64
        if let raw {
            guard let value = UInt64(raw) else { return .failure(.badRequest) }
            cursor = value
        } else {
            cursor = deps.eventsEnd()  // no cursor: new events only
        }
        guard deps.limiter.openStream(app: app.id) else { return .failure(.rateLimited) }
        audit(app: app, tool: nil, outcome: "stream_open", reason: nil)
        let now = deps.now()
        return .success(StreamState(appID: app.id, secretHash: secretHash, cursor: cursor, openedAt: now, lastWrite: now))
    }

    /// One tick of an open stream: the bytes to send now, or nil to close it (app revoked or expired, the secret
    /// that opened it no longer works, or the stream is an hour old: the client reconnects with Last-Event-ID).
    func streamStep(_ state: inout StreamState) -> Data? {
        let now = deps.now()
        guard let app = deps.store.app(id: state.appID), !app.isExpired(now: now), app.tools == nil,
              deps.store.isSecretLive(appID: state.appID, secretHash: state.secretHash),
              now.timeIntervalSince(state.openedAt) < Self.streamMaxDuration else { return nil }
        let page = deps.readEvents(state.cursor, Self.streamPage)
        let start = page.rotated ? 0 : state.cursor
        var out = Data()
        if page.rotated { out += Self.sseFrame(id: 0, event: "rotated", data: "{}") }
        let cursors = FloatMobileText.cursors(lines: page.lines, start: start, next: page.next)
        for (line, cursor) in zip(page.lines, cursors) {
            if let event = Self.streamEvent(line: line, app: app, scrub: deps.scrub) {
                out += Self.sseFrame(id: cursor, event: event.type, data: event.json)
            }
        }
        state.cursor = page.next
        if out.isEmpty, now.timeIntervalSince(state.lastWrite) >= Self.streamKeepAlive {
            // A comment: keeps proxies and clients from timing out, and tells the cursor so far.
            out = Data(": keepalive \(state.cursor)\n\n".utf8)
        }
        if !out.isEmpty { state.lastWrite = now }
        return out
    }

    func streamClosed(_ state: StreamState) {
        deps.limiter.closeStream(app: state.appID)
    }

    static func sseFrame(id: UInt64, event: String, data: String) -> Data {
        let safeEvent = event.filter { $0 != "\n" && $0 != "\r" }
        let dataLines = data.components(separatedBy: "\n").map { "data: " + $0 }.joined(separator: "\n")
        return Data("id: \(id)\nevent: \(safeEvent)\n\(dataLines)\n\n".utf8)
    }

    /// One feed line → (type, JSON) for this app, or nil when its scopes do not cover it. api_* audit lines
    /// only reach the app they are about. Every string value is scrubbed.
    static func streamEvent(line: String, app: FloatAPIApp, scrub: (String) -> String) -> (type: String, json: String)? {
        guard let data = line.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        if type.hasPrefix("api_") {
            guard object["app"] as? String == app.id else { return nil }
        } else if type.hasPrefix("messenger.") {
            guard app.scopes.contains("messenger:read") else { return nil }
        } else {
            guard app.scopes.contains("read") else { return nil }
        }
        func scrubEventText(_ text: String) -> String {
            let scrubbed = scrub(text)
            guard scrubbed.contains("@") else { return scrubbed }
            return emailPattern.stringByReplacingMatches(
                in: scrubbed, range: NSRange(scrubbed.startIndex..., in: scrubbed), withTemplate: "[email]")
        }
        guard let cleaned = scrubbed(sanitized(object), scrub: scrubEventText) as? [String: Any] else { return nil }
        let event = preserveAltJobID(from: object, in: cleaned)
        guard let encoded = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]) else { return nil }
        return (scrubEventText(type), String(decoding: encoded, as: UTF8.self))
    }

    private static let emailPattern = try! NSRegularExpression(
        pattern: #"[\p{L}\p{M}\p{N}.!#$%&'*+/=?^_`{|}~-]+@[\p{L}\p{M}\p{N}-]+(?:\.[\p{L}\p{M}\p{N}-]+)+"#)

    /// Keep the generated job ID readable so callers can match this event with a status request.
    private static func preserveAltJobID(from original: [String: Any], in cleaned: [String: Any]) -> [String: Any] {
        guard original["type"] as? String == FloatEvents.altJobDone,
              let id = original["job_id"] as? String, FloatClientJobLog.validID(id) else { return cleaned }
        var row = cleaned
        row["job_id"] = id
        return row
    }

    /// Fields an app never gets from the event feed, at any depth: account emails and profile names go, a working
    /// folder keeps only its last component.
    static func isDroppedEventKey(_ key: String) -> Bool {
        key == "profileName" || key.lowercased().contains("mail")
    }

    static func sanitized(_ value: Any) -> Any {
        switch value {
        case let list as [Any]:
            return list.map(sanitized)
        case let object as [String: Any]:
            var out: [String: Any] = [:]
            for (key, inner) in object where !isDroppedEventKey(key) {
                if key == "cwd", let path = inner as? String {
                    out[key] = lastComponent(path)
                } else {
                    out[key] = sanitized(inner)
                }
            }
            return out
        default:
            return value
        }
    }

    /// "/a/b/project/" → "project"; "" stays "".
    static func lastComponent(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
    }

    /// events_since for an app: the same per-line filter as the stream (scopes, api_* lines of other apps,
    /// sanitized fields). Same JSON shape as the controller's: {events, next, rotated}.
    static func eventsPage(_ page: FloatEventLog.Page, app: FloatAPIApp, scrub: (String) -> String) -> String {
        let events = page.lines.compactMap { streamEvent(line: $0, app: app, scrub: scrub)?.json }.joined(separator: ",")
        return "{\"events\":[\(events)],\"next\":\(page.next),\"rotated\":\(page.rotated)}"
    }

    static func scrubbed(_ value: Any, scrub: (String) -> String) -> Any {
        switch value {
        case let text as String: return scrub(text)
        case let list as [Any]: return list.map { scrubbed($0, scrub: scrub) }
        case let object as [String: Any]: return object.mapValues { scrubbed($0, scrub: scrub) }
        default: return value
        }
    }
}
