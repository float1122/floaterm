import Foundation

/// The external port (docs/floaterm/API.md "외부 AI 비서 연결"): 127.0.0.1:47824, for a tunnel the owner runs
/// (cloudflared, Tailscale Funnel …). Only `POST /v1/mcp` and only internet apps (FloatAPIService.handleExternal).
/// Off until turned on in Settings; open only while at least one internet app is live. Floaterm never starts,
/// stops or configures a tunnel: the public address is only used to build the paste text and to check it.
enum FloatAPIExternal {
    static let port: UInt16 = 47824
    static let enabledKey = "FloatAPIExternalEnabled"
    static let addressKey = "FloatAPIExternalAddress"
    /// Sent on every answer of the external port, so the check can tell it apart from the local one.
    static let portHeader = "X-Floaterm-Port"
    static let portHeaderValue = "external"
    /// Tools a new assistant app gets by default (Settings ▸ 외부 AI 비서 연결).
    static let defaultTools = ["panes_list", "todo_add", "todo_list"]
    static let defaultScopes = ["read", "todo:write"]
    static let defaultDays = 90
    static let maxAddress = 200

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// The saved public address (normalized), or nil.
    static var address: URL? {
        get { UserDefaults.standard.string(forKey: addressKey).flatMap(normalized) }
        set { UserDefaults.standard.set(newValue?.absoluteString, forKey: addressKey) }
    }

    /// Pure: listen only when turned on and an internet app that has not expired exists.
    static func shouldListen(enabled: Bool, apps: [FloatAPIApp], now: Date) -> Bool {
        enabled && apps.contains { $0.tools != nil && !$0.isExpired(now: now) }
    }

    /// Pure: an https origin the owner typed, as `https://host[:port]`, or nil. A pasted `/v1/mcp` or trailing
    /// slash is dropped; anything else in the path, user info, query, fragment or a non-https scheme is refused.
    static func normalized(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= maxAddress, !text.unicodeScalars.contains(where: { $0.value < 0x21 || $0.value == 0x7F }) else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(FloatAPIMCP.path) { path.removeLast(FloatAPIMCP.path.count) }
        while path.hasSuffix("/") { path.removeLast() }
        guard path.isEmpty else { return nil }
        var out = URLComponents()
        out.scheme = "https"
        out.host = host
        out.port = parts.port
        return out.url
    }

    /// Pure: the MCP URL to paste into the assistant.
    static func mcpURL(_ address: URL) -> String {
        address.absoluteString + FloatAPIMCP.path
    }

    /// Pure: what to paste into the assistant. The token goes in only when given (right after issuing).
    static func pasteText(address: URL?, token: String?) -> String {
        var lines = ["MCP 서버 (Streamable HTTP)"]
        lines.append("URL: " + (address.map(mcpURL) ?? "https://<공개 주소>" + FloatAPIMCP.path))
        lines.append("헤더: Authorization: Bearer " + (token ?? "<토큰>"))
        lines.append("도구: todo_list (나한테 온 할 일 보기), todo_add (결과·답 남기기, replyTo로 원래 할 일에 연결), panes_list (칸 상태 보기)")
        return lines.joined(separator: "\n")
    }

    // MARK: Reachability check


    enum Check: Equatable {
        /// Our external port answered (401 without a token, as it should).
        case connected
        /// The tunnel reaches Floaterm's local port (47823), not the external one.
        case localPort
        /// Something in front refused (an Access gate or WAF): fine if the owner put it there.
        case gate(Int)
        /// No Floaterm behind the address (wrong port or path, tunnel down).
        case notFloaterm(Int)
        case network(String)
    }

    /// Pure: what one tokenless `POST <address>/v1/mcp` answer means.
    static func classify(status: Int, headers: [String: String], body: Data) -> Check {
        let port = headers.first { $0.key.lowercased() == portHeader.lowercased() }?.value
        if port == portHeaderValue { return status == 401 ? .connected : .notFloaterm(status) }
        let code = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])
            .flatMap { $0["error"] as? [String: Any] }?["code"] as? String
        // The local port refuses any Host but its own before anything else.
        if code == FloatAPIError.badHost.code { return .localPort }
        if status == 401 || status == 403 { return .gate(status) }
        return .notFloaterm(status)
    }

    /// One tokenless request to the address; `done` on the main thread.
    static func check(_ address: URL, session: URLSession = .shared, done: @escaping (Check) -> Void) {
        guard let url = URL(string: mcpURL(address)) else { return done(.network("주소가 올바르지 않아")) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
        session.dataTask(with: request) { data, response, error in
            let result: Check
            if let http = response as? HTTPURLResponse {
                var headers: [String: String] = [:]
                for (key, value) in http.allHeaderFields {
                    if let key = key as? String, let value = value as? String { headers[key] = value }
                }
                result = classify(status: http.statusCode, headers: headers, body: data ?? Data())
            } else {
                result = .network((error as? URLError).map { "\($0.code.rawValue)" } ?? "응답 없음")
            }
            DispatchQueue.main.async { done(result) }
        }.resume()
    }
}

/// An outside assistant a to-do can be handed to ("agent:<id>"), for the to-do window's picker.
struct FloatTodoAgent: Equatable {
    let id: String
    let name: String

    /// Pure: internet apps that can read their to-dos (todo_list in their tools) and have not expired.
    static func list(_ apps: [FloatAPIApp], now: Date = Date()) -> [FloatTodoAgent] {
        let readers: [FloatAPIApp] = apps.filter { app in
            (app.tools ?? []).contains("todo_list") && !app.isExpired(now: now)
        }
        let ordered = readers.sorted { $0.createdAt < $1.createdAt }
        return ordered.map { app in FloatTodoAgent(id: app.id, name: FloatTodoAssignee.agentName(app.id, apps: apps)) }
    }
}
