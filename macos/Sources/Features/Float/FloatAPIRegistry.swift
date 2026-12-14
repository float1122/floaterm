import Foundation

// Pure Foundation: compiled into the app and into the float/api/generate.sh tool, so it must not use app types.

/// One permission an app token can hold (tools.json `scopes`).
struct FloatAPIScope: Equatable {
    let name: String
    /// Dangerous scopes are granted only after a confirmation in Settings and can ask the owner on every call.
    let danger: Bool
    /// Shown in Settings ▸ 연결된 앱.
    let label: String
    /// True when it came from the private overlay (tools.private.json).
    let isPrivate: Bool
}

/// One tool of tools.json: the single source for the MCP helper's tool list, the local API and the OpenAPI export.
struct FloatAPITool {
    let name: String
    /// An API scope, or `pane` (pane-bound: MCP only) or `never` (never over the API under any scope).
    let scope: String
    /// Listed by the floatterm-mcp helper.
    let mcp: Bool
    let description: String
    let inputSchema: [String: Any]
    let isPrivate: Bool
}

struct FloatAPIRegistry {
    static let apiVersion = 1
    static let port: UInt16 = 47823
    /// Pane-bound tools: they need the calling pane's identity, so they stay MCP-only.
    static let paneScope = "pane"
    /// Never reachable over the API.
    static let neverScope = "never"

    /// These scopes are dangerous whatever a tools file says.
    /// "accounts" has no tools yet; listed so a future account-switching scope can never ship as safe.
    static let alwaysDangerous: Set<String> = ["todo:delete", "pane:input", "pane:manage", "exec", "remote", "remote:wake", "peer",
                                               "app:update", "messenger:admin", "accounts"]
    /// These scopes ask the owner before every call, whatever the app's settings say: typing into panes, running
    /// commands (pane_open takes a command) and reaching other machines (remote_cdp included) is as good as running code here.
    /// Applying an update is too. The peer scope is per tool: see `forcedAskPeerWrites`.
    static let forcedAsk: Set<String> = ["pane:input", "pane:manage", "exec", "remote", "app:update"]
    /// Scopes a token with allowedOrigins (a browser page may use it) can never hold. remote:wake does not ask,
    /// so it is only for local runners, never for a web page.
    static let noOriginScopes: Set<String> = ["remote:wake"]
    static let peerScope = "peer"
    /// Peer tools that only read: they keep the app's own ask setting (Settings ▸ 매번 나한테 묻기).
    /// peer_presets reads unless `addPanePresets` is true, which adds pane presets (a write, asked below).
    static let peerReadTools: Set<String> = ["peer_inbox", "peer_presets"]
    /// The peer tools that change state today (pairing, messaging, cutting a pairing). Documentation and tests
    /// only: the rule below asks for every peer tool outside `peerReadTools`, so a new peer tool asks by default.
    static let forcedAskPeerWrites: Set<String> = ["peer_invite", "peer_join", "peer_confirm", "peer_remove", "peer_send",
                                                   "peer_reply"]

    /// True when this call asks the owner whatever the app's settings say: a forced scope, or a peer write
    /// (an app must never pair, message or cut a pairing with another Floaterm alone).
    static func isForcedAsk(tool: String, scope: String, args: [String: Any]) -> Bool {
        if forcedAsk.contains(scope) { return true }
        guard scope == peerScope else { return false }
        if tool == "peer_presets" { return args["addPanePresets"] as? Bool == true }
        return !peerReadTools.contains(tool)
    }

    // MARK: Never-list (enforced here, independent of the tools files)

    /// Browser tools (pane-bound, secret filling, eval), pane memory notes, private socket requests.
    static let neverPrefixes = ["browser_", "note", "mem_", "_", "messenger_send"]
    /// Secret filling, Keychain and login files, owner memory settings, owner questions, token reads.
    static let neverWords = ["secret", "keychain", "login", "password", "credential", "memory", "owner", "token",
                             "auto_reply", "unmask"]
    /// Tools that run owner-configured commands, approve installs or act for the owner.
    static let neverNames: Set<String> = ["assistant_confirm", "alt_engine_info", "preset_save_session",
                                          "list_define", "list_approve", "pane_prompt_ask_owner",
                                          "approve_script", "run_approved_script"]

    /// True for a name the API must never expose, under any scope (fails closed for new tools that match).
    static func isNeverName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return neverNames.contains(lower)
            || neverPrefixes.contains { lower.hasPrefix($0) }
            || neverWords.contains { lower.contains($0) }
    }

    let scopes: [FloatAPIScope]
    let tools: [FloatAPITool]

    enum LoadError: Error, Equatable, CustomStringConvertible {
        case malformed(String)
        case duplicateTool(String)
        case duplicateScope(String)
        case unknownScope(tool: String, scope: String)
        case neverExposed(String)
        case notDangerous(String)

        var description: String {
            switch self {
            case .malformed(let what): "malformed tools file: \(what)"
            case .duplicateTool(let name): "tool defined twice: \(name)"
            case .duplicateScope(let name): "scope defined twice: \(name)"
            case .unknownScope(let tool, let scope): "tool \(tool) has unknown scope \(scope)"
            case .neverExposed(let name): "tool \(name) is on the never-list and must have scope never"
            case .notDangerous(let name): "scope \(name) must be dangerous"
            }
        }
    }

    // MARK: Loading

    /// Parses one tools file (base or overlay).
    static func parse(_ data: Data, isPrivate: Bool) throws -> (scopes: [FloatAPIScope], tools: [FloatAPITool]) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw LoadError.malformed("not a JSON object")
        }
        guard let rawScopes = (root["scopes"] ?? []) as? [[String: Any]] else { throw LoadError.malformed("scopes") }
        var scopes: [FloatAPIScope] = []
        for (index, raw) in rawScopes.enumerated() {
            guard let name = raw["name"] as? String, isValidScopeName(name) else { throw LoadError.malformed("scopes[\(index)].name") }
            scopes.append(FloatAPIScope(name: name, danger: raw["danger"] as? Bool ?? true,
                                        label: raw["label"] as? String ?? name, isPrivate: isPrivate))
        }
        guard let rawTools = root["tools"] as? [[String: Any]] else { throw LoadError.malformed("tools") }
        var tools: [FloatAPITool] = []
        for (index, raw) in rawTools.enumerated() {
            guard let name = raw["name"] as? String, isValidToolName(name) else { throw LoadError.malformed("tools[\(index)].name") }
            guard let scope = raw["scope"] as? String, !scope.isEmpty else { throw LoadError.malformed("\(name).scope") }
            guard let description = raw["description"] as? String else { throw LoadError.malformed("\(name).description") }
            guard let schema = raw["inputSchema"] as? [String: Any] else { throw LoadError.malformed("\(name).inputSchema") }
            tools.append(FloatAPITool(name: name, scope: scope, mcp: raw["mcp"] as? Bool ?? true, description: description,
                                      inputSchema: schema, isPrivate: isPrivate))
        }
        return (scopes, tools)
    }

    /// Base tools plus the optional private overlay, validated. The overlay can only add scopes and tools.
    static func load(base: Data, overlay: Data? = nil) throws -> FloatAPIRegistry {
        let first = try parse(base, isPrivate: false)
        let second = try overlay.map { try parse($0, isPrivate: true) } ?? (scopes: [], tools: [])
        var scopes: [FloatAPIScope] = []
        var seenScopes = Set<String>()
        for scope in first.scopes + second.scopes {
            guard seenScopes.insert(scope.name).inserted, scope.name != paneScope, scope.name != neverScope else {
                throw LoadError.duplicateScope(scope.name)
            }
            if alwaysDangerous.contains(scope.name), !scope.danger { throw LoadError.notDangerous(scope.name) }
            scopes.append(scope)
        }
        var tools: [FloatAPITool] = []
        var seenTools = Set<String>()
        for tool in first.tools + second.tools {
            guard seenTools.insert(tool.name).inserted else { throw LoadError.duplicateTool(tool.name) }
            guard tool.scope == paneScope || tool.scope == neverScope || seenScopes.contains(tool.scope) else {
                throw LoadError.unknownScope(tool: tool.name, scope: tool.scope)
            }
            if isNeverName(tool.name), tool.scope != neverScope { throw LoadError.neverExposed(tool.name) }
            tools.append(tool)
        }
        return FloatAPIRegistry(scopes: scopes, tools: tools)
    }

    static func isValidToolName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && name.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_") }
    }

    static func isValidScopeName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 40 && name.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == ":" || $0 == "_") }
    }

    // MARK: Queries

    func tool(named name: String) -> FloatAPITool? { tools.first { $0.name == name } }

    func scope(named name: String) -> FloatAPIScope? { scopes.first { $0.name == name } }

    /// Reachable over the API (by a token holding its scope).
    func isExposed(_ tool: FloatAPITool) -> Bool {
        tool.scope != Self.paneScope && tool.scope != Self.neverScope && !Self.isNeverName(tool.name) && scope(named: tool.scope) != nil
    }

    var apiTools: [FloatAPITool] { tools.filter(isExposed) }

    var mcpTools: [FloatAPITool] { tools.filter(\.mcp) }

    func isDangerous(scope name: String) -> Bool {
        Self.alwaysDangerous.contains(name) || (scope(named: name)?.danger ?? true)
    }

    /// API tools a token holding `granted` may call.
    func tools(granted: Set<String>) -> [FloatAPITool] {
        apiTools.filter { granted.contains($0.scope) }
    }

    /// Without the private overlay: what the public repository exports.
    var publicOnly: FloatAPIRegistry {
        FloatAPIRegistry(scopes: scopes.filter { !$0.isPrivate }, tools: tools.filter { !$0.isPrivate })
    }

    // MARK: Generated: MCP helper tool table

    static let beginMarker = "// BEGIN GENERATED TOOLS"
    static let endMarker = "// END GENERATED TOOLS"

    /// The `let tools` table of float/mcp/main.swift (between the markers, markers included).
    static func swiftTable(_ tools: [FloatAPITool]) -> String {
        var out = beginMarker + " (float/api/generate.sh from float/api/tools.json; do not edit by hand)\n"
        out += "let tools: [[String: Any]] = [\n"
        for tool in tools {
            out += "    [\"name\": \(quote(tool.name)), \"description\": \(quote(tool.description)),\n"
            out += "     \"inputSchema\": \(schemaCall(tool.inputSchema))],\n"
        }
        out += "]\n" + endMarker + "\n"
        return out
    }

    /// `schema(...)` (the helper's own builder) when the schema has its shape, else a literal.
    static func schemaCall(_ schema: [String: Any]) -> String {
        guard Set(schema.keys) == ["type", "properties", "required"], schema["type"] as? String == "object",
              let properties = schema["properties"] as? [String: Any],
              properties.values.allSatisfy({ $0 is [String: Any] }),
              let required = schema["required"] as? [String] else {
            return literal(schema)
        }
        let requiredText = required.isEmpty ? "" : "required: " + literal(required)
        guard !properties.isEmpty else { return "schema(\(requiredText.isEmpty ? "" : "[:], " + requiredText))" }
        var out = "schema([\n"
        for key in properties.keys.sorted() {
            out += "        \(quote(key)): \(literal(properties[key]!)),\n"
        }
        out += "     ]" + (requiredText.isEmpty ? "" : ", " + requiredText) + ")"
        return out
    }

    /// Schema keys first in this order, then the rest alphabetically.
    static let keyOrder = ["type", "enum", "default", "description", "items", "properties", "required"]

    static func orderedKeys(_ object: [String: Any]) -> [String] {
        keyOrder.filter { object[$0] != nil } + object.keys.filter { !keyOrder.contains($0) }.sorted()
    }

    /// A Swift literal for a JSON value (strings, numbers, booleans, arrays, objects).
    static func literal(_ value: Any) -> String {
        switch value {
        case let text as String:
            return quote(text)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            if CFNumberIsFloatType(number) { return "\(number.doubleValue)" }
            return "\(number.int64Value)"
        case let list as [Any]:
            return list.isEmpty ? "[Any]()" : "[" + list.map(literal).joined(separator: ", ") + "]"
        case let object as [String: Any]:
            guard !object.isEmpty else { return "[String: Any]()" }
            return "[" + orderedKeys(object).map { quote($0) + ": " + literal(object[$0]!) }.joined(separator: ", ") + "]"
        default:
            return "NSNull()"
        }
    }

    /// A Swift string literal (escapes backslash, quote and control characters).
    static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F:
                out += "\\u{\(String(scalar.value, radix: 16))}"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    /// Replaces the generated block of `source` with `table`; nil when the markers are missing.
    static func replacingTable(in source: String, with table: String) -> String? {
        guard let begin = source.range(of: beginMarker),
              let end = source.range(of: endMarker, range: begin.upperBound..<source.endIndex) else { return nil }
        let lineStart = source[..<begin.lowerBound].lastIndex(of: "\n").map { source.index(after: $0) } ?? source.startIndex
        let lineEnd = source[end.upperBound...].firstIndex(of: "\n").map { source.index(after: $0) } ?? source.endIndex
        return String(source[..<lineStart]) + table + String(source[lineEnd...])
    }

    /// Tool names declared in a generated block (or any `["name": "x"` lines).
    static func declaredNames(in source: String) -> [String] {
        source.components(separatedBy: "\n").compactMap { line -> String? in
            guard let range = line.range(of: "[\"name\": \"") else { return nil }
            let rest = line[range.upperBound...]
            return rest.firstIndex(of: "\"").map { String(rest[..<$0]) }
        }
    }

    // MARK: Generated: embedded base file

    /// FloatAPIToolsData.swift: the base tools file, embedded so the app needs no resource file.
    static func embeddedSource(json: String) -> String {
        var body = json
        while body.hasSuffix("\n") { body.removeLast() }
        precondition(!body.contains("\"\"\"##"), "tools.json contains the raw string delimiter")
        return """
        // Generated from float/api/tools.json by float/api/generate.sh; do not edit by hand.
        // swiftlint:disable all

        enum FloatAPIToolsData {
            static let json = ##\"\"\"
        \(body)
        \"\"\"##
        }

        """
    }

    // MARK: Generated: OpenAPI

    /// OpenAPI 3.1 description of the local API: one POST path per API tool.
    func openAPI() -> [String: Any] {
        let error: [String: Any] = ["$ref": "#/components/schemas/Error"]
        func response(_ text: String, _ schema: [String: Any] = error) -> [String: Any] {
            ["description": text, "content": ["application/json": ["schema": schema]]]
        }
        let common: [String: Any] = [
            "401": response("Missing, unknown, expired or revoked token"),
            "403": response("Scope not granted, owner said no, or Host/Origin refused"),
            "429": response("Rate limited or too many failed tokens"),
        ]
        var paths: [String: Any] = [
            "/v1/meta": ["get": [
                "operationId": "meta", "summary": "API version, app version and this token's app and scopes",
                "responses": common.merging(["200": response("Meta", ["$ref": "#/components/schemas/Meta"])]) { $1 },
            ] as [String: Any]],
            "/v1/tools": ["get": [
                "operationId": "listTools", "summary": "Tools this token may call, with input schemas",
                "responses": common.merging(["200": response("Tools", ["$ref": "#/components/schemas/ToolList"])]) { $1 },
            ] as [String: Any]],
            "/v1/events": ["get": [
                "operationId": "events",
                "summary": "Server-sent events from the Floaterm event feed (same feed as events_since), filtered by scope",
                "parameters": [
                    ["name": "cursor", "in": "query", "required": false, "schema": ["type": "integer", "minimum": 0],
                     "description": "Byte cursor (the id of the last event received). Last-Event-ID wins when both are sent."],
                ],
                "responses": common.merging([
                    "200": ["description": "Event stream: `id` = cursor, `event` = type, `data` = event JSON",
                            "content": ["text/event-stream": ["schema": ["type": "string"]]]] as [String: Any],
                ]) { $1 },
            ] as [String: Any]],
        ]
        for tool in apiTools {
            var operation: [String: Any] = [
                "operationId": tool.name,
                "summary": Self.summary(tool.description),
                "description": tool.description,
                "x-floaterm-scope": tool.scope,
                "x-floaterm-danger": isDangerous(scope: tool.scope),
                "requestBody": ["required": false, "content": ["application/json": ["schema": tool.inputSchema]]],
                "responses": common.merging([
                    "200": response("Tool result (ok=false carries the tool's own error)", ["$ref": "#/components/schemas/ToolResult"]),
                    "404": response("No such tool (or not available over the API)"),
                    "501": response("Reserved tool, not available yet"),
                ]) { $1 },
            ]
            if isDangerous(scope: tool.scope) {
                operation["description"] = tool.description + "\n\nDangerous scope: granted only in Settings with a confirmation; the owner may be asked on every call."
            }
            paths["/v1/tools/\(tool.name)"] = ["post": operation]
        }
        let scopeList = scopes.map { ["name": $0.name, "danger": isDangerous(scope: $0.name)] as [String: Any] }
        return [
            "openapi": "3.1.0",
            "info": [
                "title": "Floaterm local API",
                "version": "\(Self.apiVersion)",
                "description": "Local HTTP API of the Floaterm app for other apps on the same Mac. Listens on 127.0.0.1:\(Self.port) and on the api.sock Unix socket in Floaterm's Application Support folder, only while at least one app is connected in Settings ▸ 연결된 앱. Bearer tokens (ftk_…) are issued there.",
            ] as [String: Any],
            "servers": [["url": "http://127.0.0.1:\(Self.port)"]],
            "security": [["bearer": [String]()]],
            "x-floaterm-scopes": scopeList,
            "paths": paths,
            "components": [
                "securitySchemes": ["bearer": ["type": "http", "scheme": "bearer", "bearerFormat": "ftk_<id>_<secret>"]],
                "schemas": [
                    "Error": ["type": "object", "required": ["error"], "properties": [
                        "error": ["type": "object", "required": ["code", "message"], "properties": [
                            "code": ["type": "string"], "message": ["type": "string"],
                            "scope": ["type": "string", "description": "The scope a 403 scope_required needs"],
                        ] as [String: Any]] as [String: Any],
                    ] as [String: Any]] as [String: Any],
                    "ToolResult": ["type": "object", "required": ["ok"], "properties": [
                        "ok": ["type": "boolean"], "text": ["type": "string"], "error": ["type": "string"],
                        "image": ["type": "string", "description": "Base64 PNG, when the tool returns one"],
                    ] as [String: Any]] as [String: Any],
                    "ToolList": ["type": "object", "properties": [
                        "tools": ["type": "array", "items": ["type": "object", "properties": [
                            "name": ["type": "string"], "description": ["type": "string"], "scope": ["type": "string"],
                            "danger": ["type": "boolean"], "inputSchema": ["type": "object"],
                        ] as [String: Any]] as [String: Any]] as [String: Any],
                    ] as [String: Any]] as [String: Any],
                    "Meta": ["type": "object", "properties": [
                        "api": ["type": "integer"], "app": ["type": "object"], "floaterm": ["type": "string"],
                    ] as [String: Any]] as [String: Any],
                ] as [String: Any],
            ] as [String: Any],
        ]
    }

    /// First sentence (or line) of a description, at most 120 characters.
    static func summary(_ description: String) -> String {
        let firstLine = description.components(separatedBy: "\n").first ?? description
        let sentence = firstLine.range(of: ". ").map { String(firstLine[..<$0.lowerBound]) + "." } ?? firstLine
        return sentence.count <= 120 ? sentence : String(sentence.prefix(119)) + "…"
    }

    /// Stable pretty JSON text (sorted keys, trailing newline).
    static func jsonText(_ object: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self) + "\n"
    }
}
