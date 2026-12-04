import CryptoKit
import Foundation
import XCTest
@testable import Ghostty

/// Shared fixture: a temporary token store, the embedded registry and a service whose tools, owner question,
/// audit sink and event feed are fakes.
final class FloatAPIFixture {
    let root: URL
    let registry: FloatAPIRegistry
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    /// The integrity key a test store uses (the real one lives in the Keychain, closed to the test host).
    static let macKey = SymmetricKey(data: Data(repeating: 7, count: 32))
    lazy var store = FloatAPIAppStore(file: root.appendingPathComponent("config/api-apps.json"), now: { [unowned self] in self.clock },
                                      macKey: { FloatAPIFixture.macKey })
    var limiter = FloatAPIRateLimiter()
    var throttle = FloatAPIAuthThrottle()
    /// Tarpit delays asked for (the fixture answers at once).
    var delays: [TimeInterval] = []
    var askedArgs: [[String: Any]] = []
    var available: (String) -> Bool = { !$0.hasPrefix("messenger_") }
    var result: FloatAPIService.ToolResult = .success(.init(text: "done"))
    var askAnswer = true
    var asked: [String] = []
    var executed: [(tool: String, args: [String: Any], app: String)] = []
    var audits: [(type: String, fields: [String: Any])] = []
    /// The fake event feed: complete JSON lines.
    var lines: [String] = []

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("float-api-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var feed: Data { Data(lines.map { $0 + "\n" }.joined().utf8) }

    /// Same contract as FloatEventLog.read: complete lines from `cursor`, restart at 0 past the end.
    func read(since cursor: UInt64, limit: Int) -> FloatEventLog.Page {
        let data = feed
        let rotated = cursor > UInt64(data.count)
        var offset = rotated ? 0 : Int(cursor)
        var out: [String] = []
        while out.count < limit, offset < data.count, let newline = data[offset...].firstIndex(of: 0x0A) {
            out.append(String(decoding: data[offset..<newline], as: UTF8.self))
            offset = newline + 1
        }
        return FloatEventLog.Page(lines: out, next: UInt64(offset), rotated: rotated)
    }

    func service() -> FloatAPIService {
        let registry = registry
        return FloatAPIService(.init(
            store: store,
            registry: { registry },
            limiter: limiter,
            throttle: throttle,
            isAvailable: { [unowned self] in self.available($0) },
            execute: { [unowned self] tool, args, app, done in
                self.executed.append((tool.name, args, app.id))
                done(self.result)
            },
            ask: { [unowned self] _, tool, args, done in
                self.asked.append(tool.name)
                self.askedArgs.append(args)
                done(self.askAnswer)
            },
            audit: { [unowned self] type, fields in self.audits.append((type, fields)) },
            scrub: { $0.replacingOccurrences(of: "hunter2", with: "[masked]") },
            readEvents: { [unowned self] in self.read(since: $0, limit: $1) },
            eventsEnd: { [unowned self] in UInt64(self.feed.count) },
            now: { [unowned self] in self.clock },
            after: { [unowned self] delay, block in
                self.delays.append(delay)
                block()
            }))
    }

    func app(_ scopes: [String], ask: [String] = [], origins: [String] = [], expires: Date? = nil,
             name: String = "Builder") throws -> (app: FloatAPIApp, token: String) {
        switch store.create(name: name, scopes: scopes, askScopes: ask, allowedOrigins: origins, expiresAt: expires,
                            registry: registry, confirmedDangerous: true) {
        case .success(let made): return (made.app, made.token)
        case .failure(let problem): throw problem
        }
    }

    static func request(_ method: String, _ target: String, token: String?, json: [String: Any]? = nil,
                        headers: [String: String] = [:]) -> FloatMobileRequest {
        var all = ["host": "127.0.0.1:47823"]
        if let token { all["authorization"] = "Bearer " + token }
        var body = Data()
        if let json {
            body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
            all["content-type"] = "application/json"
        }
        for (name, value) in headers { all[name.lowercased()] = value }
        return FloatMobileRequest(method: method, target: target, headers: all, body: body)
    }

    struct Reply {
        var status: Int
        var headers: [(String, String)]
        var json: [String: Any]
        func header(_ name: String) -> String? { headers.first { $0.0.lowercased() == name.lowercased() }?.1 }
        var code: String? { (json["error"] as? [String: Any])?["code"] as? String }
    }

    func send(_ request: FloatMobileRequest, transport: FloatAPITransport = .tcp, service: FloatAPIService? = nil) -> FloatAPIService.Outcome? {
        var outcome: FloatAPIService.Outcome?
        (service ?? self.service()).handle(request, transport: transport) { outcome = $0 }
        return outcome
    }

    func reply(_ request: FloatMobileRequest, transport: FloatAPITransport = .tcp, service: FloatAPIService? = nil) -> Reply? {
        guard case .response(let response)? = send(request, transport: transport, service: service) else { return nil }
        let json = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
        return Reply(status: response.status, headers: response.headers, json: json)
    }
}

private extension Result {
    var failureValue: Failure? { if case .failure(let error) = self { return error } else { return nil } }
    var successValue: Success? { try? get() }
}

// MARK: Registry

final class FloatAPIRegistryTests: XCTestCase {
    private func file(scopes: [[String: Any]], tools: [[String: Any]]) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["version": 1, "scopes": scopes, "tools": tools])) ?? Data()
    }

    private func tool(_ name: String, _ scope: String) -> [String: Any] {
        ["name": name, "scope": scope, "description": "d", "inputSchema": ["type": "object", "properties": [String: Any]()]]
    }

    func testEmbeddedRegistryLoadsAndEveryToolHasAKnownScope() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        XCTAssertFalse(registry.tools.isEmpty)
        for tool in registry.tools {
            XCTAssertTrue(tool.scope == FloatAPIRegistry.paneScope || tool.scope == FloatAPIRegistry.neverScope
                          || registry.scope(named: tool.scope) != nil, tool.name)
        }
        XCTAssertEqual(registry.tool(named: "panes_list")?.scope, "read")
        XCTAssertEqual(registry.tool(named: "todo_delete")?.scope, "todo:delete")
        XCTAssertTrue(registry.isDangerous(scope: "todo:delete"))
        XCTAssertFalse(registry.isDangerous(scope: "read"))
        XCTAssertTrue(registry.isDangerous(scope: "no-such-scope"), "unknown scopes count as dangerous")
    }

    func testDangerousScopesCannotBeDeclaredSafe() {
        let data = file(scopes: [["name": "exec", "danger": false, "label": "x"]], tools: [])
        XCTAssertThrowsError(try FloatAPIRegistry.load(base: data)) { error in
            XCTAssertEqual(error as? FloatAPIRegistry.LoadError, .notDangerous("exec"))
        }
    }

    func testDuplicatesAndUnknownScopesAreRefused() {
        let scopes: [[String: Any]] = [["name": "read", "danger": false, "label": "r"]]
        XCTAssertThrowsError(try FloatAPIRegistry.load(base: file(scopes: scopes, tools: [tool("a_b", "read"), tool("a_b", "read")]))) {
            XCTAssertEqual($0 as? FloatAPIRegistry.LoadError, .duplicateTool("a_b"))
        }
        XCTAssertThrowsError(try FloatAPIRegistry.load(base: file(scopes: scopes, tools: [tool("a_b", "write")]))) {
            XCTAssertEqual($0 as? FloatAPIRegistry.LoadError, .unknownScope(tool: "a_b", scope: "write"))
        }
        XCTAssertThrowsError(try FloatAPIRegistry.load(base: file(scopes: scopes + scopes, tools: []))) {
            XCTAssertEqual($0 as? FloatAPIRegistry.LoadError, .duplicateScope("read"))
        }
        // The overlay cannot define the pseudo-scopes either.
        XCTAssertThrowsError(try FloatAPIRegistry.load(base: file(scopes: scopes, tools: []),
                                                       overlay: file(scopes: [["name": "pane", "danger": false]], tools: []))) {
            XCTAssertEqual($0 as? FloatAPIRegistry.LoadError, .duplicateScope("pane"))
        }
        XCTAssertThrowsError(try FloatAPIRegistry.load(base: Data("[]".utf8)))
    }

    func testToolsForGrantedScopesSkipPaneAndNeverTools() throws {
        let scopes: [[String: Any]] = [["name": "read", "danger": false, "label": "r"]]
        let registry = try FloatAPIRegistry.load(base: file(scopes: scopes, tools: [
            tool("a_list", "read"), tool("a_mine", "pane"), tool("browser_x", "never"),
        ]))
        XCTAssertEqual(registry.tools(granted: ["read", "pane", "never"]).map(\.name), ["a_list"])
        XCTAssertEqual(registry.mcpTools.map(\.name), ["a_list", "a_mine", "browser_x"])
    }

    func testGeneratedSwiftTableRoundTripsNames() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        let table = FloatAPIRegistry.swiftTable(registry.mcpTools)
        XCTAssertTrue(table.hasPrefix(FloatAPIRegistry.beginMarker))
        XCTAssertEqual(FloatAPIRegistry.declaredNames(in: table), registry.mcpTools.map(\.name))
        let source = "a\n\(FloatAPIRegistry.beginMarker)\nold\n\(FloatAPIRegistry.endMarker)\nb\n"
        XCTAssertEqual(FloatAPIRegistry.replacingTable(in: source, with: "NEW\n"), "a\nNEW\nb\n")
        XCTAssertNil(FloatAPIRegistry.replacingTable(in: "no markers", with: "x"))
    }

    func testReservedMessengerToolsAreApiOnlyAndHaveNoRoute() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        let messenger = registry.tools.filter { $0.name.hasPrefix("messenger_") }
        XCTAssertEqual(Set(messenger.map(\.scope)), ["messenger:read", "messenger:reply", "messenger:admin"])
        XCTAssertTrue(messenger.allSatisfy { !$0.mcp })
        XCTAssertTrue(messenger.allSatisfy { !FloatAPIDispatch.handles($0.name) })
        XCTAssertTrue(registry.isDangerous(scope: "messenger:admin"))
    }
}

// MARK: Never-list

final class FloatAPINeverListTests: XCTestCase {
    func testNeverNamesMatchTheForbiddenFamilies() {
        for name in ["browser_fill_secret", "browser_eval", "note_set", "notes_all", "mem_search", "_client_lifecycle",
                     "keychain_read", "login_file", "owner_memory_set", "auth_token_get", "assistant_confirm",
                     "pane_prompt_ask_owner", "preset_save_session", "list_define", "list_approve", "alt_engine_info"] {
            XCTAssertTrue(FloatAPIRegistry.isNeverName(name), name)
        }
        for name in ["panes_list", "todo_add", "chat_send", "events_since", "messenger_threads_list"] {
            XCTAssertFalse(FloatAPIRegistry.isNeverName(name), name)
        }
    }

    func testEveryNeverNameInTheRegistryHasScopeNeverAndIsNotExposed() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        for tool in registry.tools where FloatAPIRegistry.isNeverName(tool.name) || tool.name.hasPrefix("browser_") {
            XCTAssertEqual(tool.scope, FloatAPIRegistry.neverScope, tool.name)
            XCTAssertFalse(registry.isExposed(tool), tool.name)
        }
        let everything = Set(registry.scopes.map(\.name))
        XCTAssertTrue(registry.tools(granted: everything).allSatisfy { !FloatAPIRegistry.isNeverName($0.name) })
    }

    func testAToolsFileCannotExposeANeverName() throws {
        for name in ["browser_fill_secret", "keychain_dump", "note_list"] {
            let data = try JSONSerialization.data(withJSONObject: [
                "scopes": [["name": "read", "danger": false]],
                "tools": [["name": name, "scope": "read", "description": "", "inputSchema": ["type": "object"]]],
            ])
            XCTAssertThrowsError(try FloatAPIRegistry.load(base: data)) {
                XCTAssertEqual($0 as? FloatAPIRegistry.LoadError, .neverExposed(name))
            }
        }
    }

    func testNoTokenCanReachANeverOrPaneTool() throws {
        let f = try FloatAPIFixture()
        let all = f.registry.scopes.map(\.name)
        let (_, token) = try f.app(all)
        for name in ["browser_fill_secret", "browser_snapshot", "note_set", "notes_all", "assistant_confirm",
                     "preset_save_session", "pane_prompt_ask_owner", "list_define", "alt_engine_info", "todo_mine_list"] {
            let reply = try XCTUnwrap(f.reply(FloatAPIFixture.request("POST", "/v1/tools/\(name)", token: token)))
            XCTAssertEqual(reply.status, 404, name)
        }
        XCTAssertTrue(f.executed.isEmpty)
        let listed = try XCTUnwrap(f.reply(FloatAPIFixture.request("GET", "/v1/tools", token: token)))
        let names = (listed.json["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        XCTAssertFalse(names.isEmpty)
        XCTAssertTrue(names.allSatisfy { !FloatAPIRegistry.isNeverName($0) })
        XCTAssertTrue(names.allSatisfy { f.registry.tool(named: $0)?.scope != FloatAPIRegistry.paneScope })
    }

    func testDispatchHasNoRouteForANeverOrPaneTool() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        for name in FloatAPIDispatch.routes {
            XCTAssertFalse(FloatAPIRegistry.isNeverName(name), name)
            let tool = try XCTUnwrap(registry.tool(named: name), name)
            XCTAssertTrue(registry.isExposed(tool), name)
        }
    }

    func testNeverAndPaneScopesCannotBeGranted() throws {
        let f = try FloatAPIFixture()
        for scope in [FloatAPIRegistry.neverScope, FloatAPIRegistry.paneScope] {
            let made = f.store.create(name: "x", scopes: [scope], registry: f.registry, confirmedDangerous: true)
            XCTAssertEqual(made.failureValue, .unknownScope(scope))
        }
        XCTAssertTrue(f.store.apps.isEmpty)
    }
}

// MARK: Token store

final class FloatAPIAppStoreTests: XCTestCase {
    func testCreateKeepsOnlyAHashInAnOwnerOnlyFile() throws {
        let f = try FloatAPIFixture()
        let (app, token) = try f.app(["read"])
        let parts = try XCTUnwrap(FloatAPIAppStore.parse(token))
        XCTAssertEqual(parts.id, app.id)
        XCTAssertTrue(token.hasPrefix("ftk_"))
        let text = try String(contentsOf: f.store.file, encoding: .utf8)
        XCTAssertFalse(text.contains(parts.secret))
        XCTAssertFalse(text.contains(token))
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: f.store.file.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o600)
        // A fresh store reads the same app back.
        let again = FloatAPIAppStore(file: f.store.file, macKey: { FloatAPIFixture.macKey })
        XCTAssertEqual(again.app(id: app.id)?.name, "Builder")
        if case .ok = again.authenticate(token) {} else { XCTFail("token not accepted after reload") }
    }

    func testAuthenticateRefusesMalformedUnknownAndExpired() throws {
        let f = try FloatAPIFixture()
        let (app, token) = try f.app(["read"], expires: f.clock.addingTimeInterval(60))
        if case .ok(let found, _) = f.store.authenticate(token) { XCTAssertEqual(found.id, app.id) } else { XCTFail("not ok") }
        XCTAssertEqual(f.store.authenticate("nope"), .malformed)
        XCTAssertEqual(f.store.authenticate(token + "x"), .malformed)
        let wrong = "ftk_\(app.id)_" + String(repeating: "A", count: 43)
        XCTAssertEqual(f.store.authenticate(wrong), .unknown(id8: app.id))
        f.clock = f.clock.addingTimeInterval(120)
        XCTAssertEqual(f.store.authenticate(token), .expired(id8: app.id))
    }

    func testRevokeStopsTheTokenAtOnce() throws {
        let f = try FloatAPIFixture()
        let (app, token) = try f.app(["read"])
        XCTAssertTrue(f.store.revoke(id: app.id))
        XCTAssertEqual(f.store.authenticate(token), .unknown(id8: app.id))
        XCTAssertFalse(f.store.revoke(id: app.id))
    }

    func testRotateKeepsTheOldTokenForTheGraceWindowOnly() throws {
        let f = try FloatAPIFixture()
        let (app, old) = try f.app(["read"])
        let new = try f.store.rotate(id: app.id).get()
        XCTAssertNotEqual(old, new)
        if case .ok = f.store.authenticate(new) {} else { XCTFail("new token refused") }
        if case .ok = f.store.authenticate(old) {} else { XCTFail("old token refused inside the grace window") }
        f.clock = f.clock.addingTimeInterval(FloatAPIAppStore.rotationGrace + 1)
        XCTAssertEqual(f.store.authenticate(old), .unknown(id8: app.id))
        if case .ok = f.store.authenticate(new) {} else { XCTFail("new token refused after the grace window") }
    }

    func testDangerousScopesNeedTheSettingsConfirmation() throws {
        let f = try FloatAPIFixture()
        let refused = f.store.create(name: "x", scopes: ["read", "pane:input", "exec"], registry: f.registry, confirmedDangerous: false)
        XCTAssertEqual(refused.failureValue, .dangerNotConfirmed(["exec", "pane:input"]))
        XCTAssertTrue(f.store.apps.isEmpty)
        let (app, _) = try f.app(["read", "pane:input"], ask: ["pane:input", "read"])
        XCTAssertEqual(app.askScopes, ["pane:input"], "only dangerous scopes can ask every call")
    }

    // H1: pane:input, pane:manage, exec and remote always ask, whatever Settings sent.
    func testForcedAskScopesAreAlwaysAskScopes() throws {
        let f = try FloatAPIFixture()
        let (app, _) = try f.app(["read", "pane:input", "exec", "remote", "pane:manage"], ask: [], name: "F")
        XCTAssertEqual(app.askScopes, ["exec", "pane:input", "pane:manage", "remote"])
        XCTAssertEqual(FloatAPIRegistry.forcedAsk, ["pane:input", "pane:manage", "exec", "remote"])
        var stale = app
        stale.askScopes = []
        XCTAssertTrue(FloatAPIRegistry.mustAsk(scope: "exec", app: stale), "an entry without them still asks")
        XCTAssertTrue(FloatAPIRegistry.mustAsk(scope: "pane:manage", app: stale), "pane_open takes a command, so it asks too")
        XCTAssertTrue(FloatAPIRegistry.alwaysDangerous.contains("accounts"))
    }

    // M4: entries carry an HMAC; edited or unsigned entries are dropped on load.
    func testTamperedEntriesAreDroppedOnLoad() throws {
        let f = try FloatAPIFixture()
        let (good, goodToken) = try f.app(["read"], name: "Good")
        let (bad, _) = try f.app(["read"], name: "Bad")
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: f.store.file)) as? [String: Any])
        var apps = try XCTUnwrap(object["apps"] as? [[String: Any]])
        XCTAssertTrue(apps.allSatisfy { ($0["mac"] as? String)?.count == 64 })
        let index = try XCTUnwrap(apps.firstIndex { $0["id"] as? String == bad.id })
        apps[index]["scopes"] = ["read", "exec"]  // another program widens its own grant
        object["apps"] = apps
        try JSONSerialization.data(withJSONObject: object).write(to: f.store.file)
        let reloaded = FloatAPIAppStore(file: f.store.file, macKey: { FloatAPIFixture.macKey })
        XCTAssertEqual(reloaded.apps.map(\.id), [good.id])
        if case .ok = reloaded.authenticate(goodToken) {} else { XCTFail("untouched entry refused") }
        // Another key (or none) trusts nothing.
        XCTAssertTrue(FloatAPIAppStore(file: f.store.file, macKey: { SymmetricKey(data: Data(repeating: 9, count: 32)) }).apps.isEmpty)
        XCTAssertTrue(FloatAPIAppStore(file: f.store.file, macKey: { nil }).apps.isEmpty)
        // An entry with its mac taken out is dropped too.
        apps[index]["mac"] = NSNull()
        apps[index]["scopes"] = ["read"]
        object["apps"] = apps
        try JSONSerialization.data(withJSONObject: object).write(to: f.store.file)
        XCTAssertEqual(FloatAPIAppStore(file: f.store.file, macKey: { FloatAPIFixture.macKey }).apps.map(\.id), [good.id])
    }

    func testNoKeyMeansNothingIsSaved() throws {
        let f = try FloatAPIFixture()
        let store = FloatAPIAppStore(file: f.root.appendingPathComponent("nokey/api-apps.json"), macKey: { nil })
        let made = store.create(name: "x", scopes: ["read"], registry: f.registry, confirmedDangerous: false)
        XCTAssertEqual(made.failureValue, .saveFailed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.file.path))
    }

    // LOW 3: a stream knows which secret opened it.
    func testSecretLivenessFollowsRotationGrace() throws {
        let f = try FloatAPIFixture()
        let (app, old) = try f.app(["read"])
        guard case .ok(_, let oldHash) = f.store.authenticate(old) else { return XCTFail("not ok") }
        XCTAssertTrue(f.store.isSecretLive(appID: app.id, secretHash: oldHash))
        let new = try f.store.rotate(id: app.id).get()
        guard case .ok(_, let newHash) = f.store.authenticate(new) else { return XCTFail("not ok") }
        XCTAssertNotEqual(oldHash, newHash)
        XCTAssertTrue(f.store.isSecretLive(appID: app.id, secretHash: oldHash))
        f.clock = f.clock.addingTimeInterval(FloatAPIAppStore.rotationGrace + 1)
        XCTAssertFalse(f.store.isSecretLive(appID: app.id, secretHash: oldHash))
        XCTAssertTrue(f.store.isSecretLive(appID: app.id, secretHash: newHash))
        XCTAssertFalse(f.store.isSecretLive(appID: app.id, secretHash: ""))
    }

    func testNamesScopesAndOriginsAreValidated() throws {
        let f = try FloatAPIFixture()
        XCTAssertEqual(f.store.create(name: " ", scopes: ["read"], registry: f.registry, confirmedDangerous: false).failureValue, .badName)
        XCTAssertEqual(f.store.create(name: "a\nb", scopes: ["read"], registry: f.registry, confirmedDangerous: false).failureValue, .badName)
        XCTAssertEqual(f.store.create(name: "a", scopes: [], registry: f.registry, confirmedDangerous: false).failureValue, .noScopes)
        XCTAssertEqual(f.store.create(name: "a", scopes: ["root"], registry: f.registry, confirmedDangerous: false).failureValue,
                       .unknownScope("root"))
        XCTAssertEqual(FloatAPIAppStore.normalizedOrigins(["HTTP://LocalHost:5173", "https://example.com"]).successValue,
                       ["http://localhost:5173", "https://example.com"])
        for bad in ["null", "file:///x", "https://example.com/path", "https://example.com?q=1", "ws://example.com"] {
            XCTAssertEqual(FloatAPIAppStore.normalizedOrigins([bad]).failureValue, .badOrigin(bad), bad)
        }
    }

    func testTokenParsingIsStrict() {
        let secret = String(repeating: "a", count: 43)
        XCTAssertNotNil(FloatAPIAppStore.parse("ftk_0123abcd_" + secret))
        XCTAssertNil(FloatAPIAppStore.parse("ftk_0123ABCD_" + secret))
        XCTAssertNil(FloatAPIAppStore.parse("ftk_0123abcd-" + secret))
        XCTAssertNil(FloatAPIAppStore.parse("ftk_0123abcd_" + String(repeating: "a", count: 42) + "!"))
        XCTAssertNil(FloatAPIAppStore.parse("xtk_0123abcd_" + secret))
    }
}

// MARK: Service

final class FloatAPIServiceTests: XCTestCase {
    typealias R = FloatAPIFixture

    func testHostMustBeLoopbackOnTheApiPort() throws {
        let f = try FloatAPIFixture()
        let (_, token) = try f.app(["read"])
        for host in ["evil.example", "127.0.0.1", "localhost", "127.0.0.1:80", "0.0.0.0:47823", ""] {
            let reply = try XCTUnwrap(f.reply(R.request("GET", "/v1/meta", token: token, headers: ["Host": host])))
            XCTAssertEqual(reply.status, 403, host)
            XCTAssertEqual(reply.code, "bad_host", host)
        }
        XCTAssertEqual(f.reply(R.request("GET", "/v1/meta", token: token, headers: ["Host": "localhost:47823"]))?.status, 200)
        XCTAssertEqual(f.reply(R.request("GET", "/v1/meta", token: token, headers: ["Host": "localhost"]), transport: .unix)?.status, 200)
        XCTAssertTrue(f.audits.contains { $0.type == "api_denied" && $0.fields["reason"] as? String == "bad_host" })
    }

    func testOriginIsRefusedUnlessTheTokensAppAllowsIt() throws {
        let f = try FloatAPIFixture()
        let (_, plain) = try f.app(["read"], name: "CLI")
        let (_, web) = try f.app(["read"], origins: ["http://localhost:5173"], name: "Web")
        let evil = try XCTUnwrap(f.reply(R.request("GET", "/v1/meta", token: web, headers: ["Origin": "https://evil.example"])))
        XCTAssertEqual(evil.status, 403)
        XCTAssertEqual(evil.code, "origin_refused")
        let other = try XCTUnwrap(f.reply(R.request("GET", "/v1/meta", token: plain, headers: ["Origin": "http://localhost:5173"])))
        XCTAssertEqual(other.status, 403, "another app's origin does not cover this token")
        let ok = try XCTUnwrap(f.reply(R.request("GET", "/v1/meta", token: web, headers: ["Origin": "http://localhost:5173"])))
        XCTAssertEqual(ok.status, 200)
        XCTAssertEqual(ok.header("Access-Control-Allow-Origin"), "http://localhost:5173")
        XCTAssertNil(f.reply(R.request("GET", "/v1/meta", token: plain))?.header("Access-Control-Allow-Origin"))
    }

    func testPreflightAnswersOnlyAllowedOrigins() throws {
        let f = try FloatAPIFixture()
        _ = try f.app(["read"], origins: ["http://localhost:5173"])
        let ok = try XCTUnwrap(f.reply(R.request("OPTIONS", "/v1/tools/panes_list", token: nil,
                                                 headers: ["Origin": "http://localhost:5173", "Access-Control-Request-Private-Network": "true"])))
        XCTAssertEqual(ok.status, 204)
        XCTAssertEqual(ok.header("Access-Control-Allow-Origin"), "http://localhost:5173")
        XCTAssertEqual(ok.header("Access-Control-Allow-Private-Network"), "true")
        XCTAssertEqual(f.reply(R.request("OPTIONS", "/v1/meta", token: nil, headers: ["Origin": "https://evil.example"]))?.status, 403)
        XCTAssertEqual(f.reply(R.request("OPTIONS", "/v1/meta", token: nil))?.status, 405)
    }

    func testTokensAreRequiredAndChecked() throws {
        let f = try FloatAPIFixture()
        let (app, token) = try f.app(["read"], expires: f.clock.addingTimeInterval(60))
        XCTAssertEqual(f.reply(R.request("GET", "/v1/meta", token: nil))?.status, 401)
        XCTAssertEqual(f.reply(R.request("GET", "/v1/meta", token: "ftk_nope"))?.status, 401)
        XCTAssertEqual(f.reply(R.request("GET", "/v1/meta", token: nil, headers: ["Authorization": "Basic abc"]))?.status, 401)
        let meta = try XCTUnwrap(f.reply(R.request("GET", "/v1/meta", token: token)))
        XCTAssertEqual(meta.status, 200)
        XCTAssertEqual((meta.json["app"] as? [String: Any])?["id"] as? String, app.id)
        XCTAssertEqual(meta.json["api"] as? Int, FloatAPIRegistry.apiVersion)
        XCTAssertEqual(meta.header("X-Floaterm-API"), "1")
        f.clock = f.clock.addingTimeInterval(120)
        let expired = try XCTUnwrap(f.reply(R.request("GET", "/v1/meta", token: token)))
        XCTAssertEqual(expired.status, 401)
        XCTAssertEqual(expired.code, "token_expired")
    }

    // M2: bad tokens are slowed down; the right token is never locked out.
    func testBadTokensAreTarpittedButAValidTokenAlwaysPasses() throws {
        let f = try FloatAPIFixture()
        let service = f.service()
        let (app, token) = try f.app(["read"])
        let wrong = "ftk_\(app.id)_" + String(repeating: "B", count: 43)
        for _ in 0..<200 {
            XCTAssertEqual(f.reply(R.request("GET", "/v1/meta", token: wrong), service: service)?.status, 401)
            XCTAssertEqual(f.reply(R.request("GET", "/v1/meta", token: "ftk_nope"), service: service)?.status, 401)
        }
        XCTAssertGreaterThan(f.delays.last ?? 0, 0)
        XCTAssertLessThanOrEqual(f.delays.max() ?? 0, FloatAPIAuthThrottle.capPerKey + FloatAPIAuthThrottle.capGlobal)
        let before = f.delays.count
        XCTAssertEqual(f.reply(R.request("GET", "/v1/meta", token: token), service: service)?.status, 200)
        XCTAssertEqual(f.delays.count, before, "a valid token is never delayed")
        XCTAssertFalse(f.audits.contains { ($0.fields["reason"] as? String) == "locked" })
    }

    func testTarpitDelayGrowsAndIsCapped() {
        XCTAssertEqual(FloatAPIAuthThrottle.delay(keyFailures: 1, globalFailures: 1), 0)
        XCTAssertEqual(FloatAPIAuthThrottle.delay(keyFailures: 5, globalFailures: 5), 1, accuracy: 0.0001)
        XCTAssertEqual(FloatAPIAuthThrottle.delay(keyFailures: 10_000, globalFailures: 10_000),
                       FloatAPIAuthThrottle.capPerKey + FloatAPIAuthThrottle.capGlobal)
        let throttle = FloatAPIAuthThrottle()
        let now = Date()
        XCTAssertEqual(throttle.fail("aaaaaaaa", now: now), 0)
        XCTAssertGreaterThan(throttle.fail("aaaaaaaa", now: now), 0)
        XCTAssertEqual(throttle.fail("bbbbbbbb", now: now), 0, "another id starts fresh")
        XCTAssertEqual(throttle.fail("aaaaaaaa", now: now.addingTimeInterval(FloatAPIAuthThrottle.window + 1)), 0, "old failures age out")
    }

    func testToolListIsFilteredToTheTokensScopes() throws {
        let f = try FloatAPIFixture()
        let (_, token) = try f.app(["read"])
        let reply = try XCTUnwrap(f.reply(R.request("GET", "/v1/tools", token: token)))
        let tools = reply.json["tools"] as? [[String: Any]] ?? []
        XCTAssertEqual(Set(tools.compactMap { $0["scope"] as? String }), ["read"])
        XCTAssertTrue(tools.contains { $0["name"] as? String == "panes_list" })
        XCTAssertFalse(tools.contains { $0["name"] as? String == "todo_add" })
        XCTAssertNotNil(tools.first?["inputSchema"] as? [String: Any])
    }

    func testCallsNeedTheToolsScope() throws {
        let f = try FloatAPIFixture()
        let (_, token) = try f.app(["read"])
        let reply = try XCTUnwrap(f.reply(R.request("POST", "/v1/tools/todo_add", token: token, json: ["title": "x"])))
        XCTAssertEqual(reply.status, 403)
        XCTAssertEqual(reply.code, "scope_required")
        XCTAssertEqual((reply.json["error"] as? [String: Any])?["scope"] as? String, "todo:write")
        XCTAssertTrue(f.executed.isEmpty)
    }

    func testCallRunsTheToolWithItsArgumentsAndScrubsTheOutput() throws {
        let f = try FloatAPIFixture()
        let (app, token) = try f.app(["todo:write"])
        f.result = .success(.init(text: "added; password hunter2"))
        let reply = try XCTUnwrap(f.reply(R.request("POST", "/v1/tools/todo_add", token: token, json: ["title": "Ship it"])))
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.json["ok"] as? Bool, true)
        XCTAssertEqual(reply.json["text"] as? String, "added; password [masked]")
        XCTAssertEqual(f.executed.count, 1)
        XCTAssertEqual(f.executed.first?.tool, "todo_add")
        XCTAssertEqual(f.executed.first?.args["title"] as? String, "Ship it")
        XCTAssertEqual(f.executed.first?.app, app.id)
        f.result = .failure(.init(message: "refused: hunter2"))
        let failed = try XCTUnwrap(f.reply(R.request("POST", "/v1/tools/todo_add", token: token, json: ["title": "x"])))
        XCTAssertEqual(failed.json["ok"] as? Bool, false)
        XCTAssertEqual(failed.json["error"] as? String, "refused: [masked]")
    }

    func testAuditRecordsToolAppAndOutcomeButNeverArgumentsOrOutput() throws {
        let f = try FloatAPIFixture()
        let (app, token) = try f.app(["chat"])
        f.result = .success(.init(text: "OUTPUT-MARKER"))
        _ = f.reply(R.request("POST", "/v1/tools/chat_send", token: token, json: ["text": "ARGUMENT-MARKER"]))
        let call = try XCTUnwrap(f.audits.first { $0.type == "api_call" })
        XCTAssertEqual(call.fields["app"] as? String, app.id)
        XCTAssertEqual(call.fields["tool"] as? String, "chat_send")
        XCTAssertEqual(call.fields["outcome"] as? String, "ok")
        let everything = f.audits.map { "\($0.type) \($0.fields)" }.joined()
        XCTAssertFalse(everything.contains("ARGUMENT-MARKER"))
        XCTAssertFalse(everything.contains("OUTPUT-MARKER"))
        XCTAssertFalse(everything.contains(token))
    }

    func testBodiesMustBeJSONObjects() throws {
        let f = try FloatAPIFixture()
        let (_, token) = try f.app(["read"])
        var request = R.request("POST", "/v1/tools/panes_list", token: token)
        request.body = Data("{}".utf8)
        XCTAssertEqual(f.reply(request)?.status, 415)
        request.headers["content-type"] = "application/json"
        request.body = Data("[1]".utf8)
        XCTAssertEqual(f.reply(request)?.code, "bad_json")
        request.body = Data()
        XCTAssertEqual(f.reply(request)?.status, 200, "an empty body means no arguments")
    }

    func testUnknownRoutesAndMethods() throws {
        let f = try FloatAPIFixture()
        let (_, token) = try f.app(["read"])
        XCTAssertEqual(f.reply(R.request("GET", "/v2/meta", token: token))?.status, 404)
        XCTAssertEqual(f.reply(R.request("POST", "/v1/meta", token: token))?.status, 405)
        XCTAssertEqual(f.reply(R.request("GET", "/v1/tools/panes_list", token: token))?.status, 405)
        XCTAssertEqual(f.reply(R.request("POST", "/v1/tools/no_such_tool", token: token))?.status, 404)
    }

    func testReservedToolsAnswerNotAvailable() throws {
        let f = try FloatAPIFixture()
        let (_, token) = try f.app(["messenger:read"])
        let reply = try XCTUnwrap(f.reply(R.request("POST", "/v1/tools/messenger_threads_list", token: token)))
        XCTAssertEqual(reply.status, 501)
        XCTAssertEqual(reply.code, "not_available")
        XCTAssertTrue(f.executed.isEmpty)
    }

    func testRateLimitsPerApp() throws {
        let f = try FloatAPIFixture()
        f.limiter = FloatAPIRateLimiter(normal: .init(perSecond: 0, burst: 2))
        let service = f.service()
        let (_, first) = try f.app(["read"], name: "A")
        let (_, second) = try f.app(["read"], name: "B")
        XCTAssertEqual(f.reply(R.request("GET", "/v1/meta", token: first), service: service)?.status, 200)
        XCTAssertEqual(f.reply(R.request("GET", "/v1/meta", token: first), service: service)?.status, 200)
        XCTAssertEqual(f.reply(R.request("GET", "/v1/meta", token: first), service: service)?.status, 429)
        XCTAssertEqual(f.reply(R.request("GET", "/v1/meta", token: second), service: service)?.status, 200, "buckets are per app")
    }

    func testDangerousCallsAreLimitedHarder() {
        let limiter = FloatAPIRateLimiter(normal: .init(perSecond: 0, burst: 10), dangerous: .init(perSecond: 0, burst: 1))
        let now = Date()
        XCTAssertTrue(limiter.take(app: "a", dangerous: true, now: now))
        XCTAssertFalse(limiter.take(app: "a", dangerous: true, now: now))
        XCTAssertTrue(limiter.take(app: "a", dangerous: false, now: now))
        let refill = FloatAPIRateLimiter(normal: .init(perSecond: 1, burst: 1))
        XCTAssertTrue(refill.take(app: "a", dangerous: false, now: now))
        XCTAssertFalse(refill.take(app: "a", dangerous: false, now: now))
        XCTAssertTrue(refill.take(app: "a", dangerous: false, now: now.addingTimeInterval(1.1)))
        let slots = FloatAPIRateLimiter(maxConcurrent: 1)
        XCTAssertTrue(slots.enter(app: "a"))
        XCTAssertFalse(slots.enter(app: "a"))
        slots.leave(app: "a")
        XCTAssertTrue(slots.enter(app: "a"))
    }

    func testAskEveryCallScopesWaitForTheOwner() throws {
        let f = try FloatAPIFixture()
        let (_, token) = try f.app(["pane:input", "pane:manage"], ask: ["pane:input"])
        f.askAnswer = false
        let denied = try XCTUnwrap(f.reply(R.request("POST", "/v1/tools/pane_send_text", token: token, json: ["pane": "x", "text": "ls"])))
        XCTAssertEqual(denied.status, 403)
        XCTAssertEqual(denied.code, "owner_denied")
        XCTAssertTrue(f.executed.isEmpty)
        XCTAssertEqual(f.asked, ["pane_send_text"])
        f.askAnswer = true
        XCTAssertEqual(f.reply(R.request("POST", "/v1/tools/pane_send_text", token: token, json: ["pane": "x", "text": "ls"]))?.status, 200)
        XCTAssertEqual(f.executed.map(\.tool), ["pane_send_text"])
        // pane:manage is forced to ask as well, even though Settings did not list it.
        XCTAssertEqual(f.reply(R.request("POST", "/v1/tools/pane_close", token: token, json: ["pane": "x"]))?.status, 200)
        XCTAssertEqual(f.asked, ["pane_send_text", "pane_send_text", "pane_close"])
        XCTAssertEqual(f.askedArgs.first?["text"] as? String, "ls", "the question gets the call's arguments")
    }

    // Text that runs or is typed must fit in the question whole; longer calls are refused before asking.
    func testActedOnTextTooLongToShowIsRefusedBeforeAsking() throws {
        let f = try FloatAPIFixture()
        let (_, token) = try f.app(["pane:input", "exec"])
        f.askAnswer = true
        let long = String(repeating: "a", count: 120) + String(repeating: "b", count: FloatAPIOwnerAsk.shownLimit)
        let typed = try XCTUnwrap(f.reply(R.request("POST", "/v1/tools/pane_send_text", token: token, json: ["pane": "x", "text": long])))
        XCTAssertEqual(typed.status, 413)
        XCTAssertEqual(typed.code, "too_long_to_confirm")
        XCTAssertEqual(f.reply(R.request("POST", "/v1/tools/client_exec_start", token: token, json: ["prompt": long]))?.code,
                       "too_long_to_confirm")
        XCTAssertTrue(f.asked.isEmpty)
        XCTAssertTrue(f.executed.isEmpty)
        for hidden in ["ls\u{1B}[2K", "echo ok\u{202E}txt.sh", "ls\u{200B}", "say\u{2028}hi"] {
            XCTAssertEqual(FloatAPIOwnerAsk.cannotShow(tool: "pane_send_text", args: ["text": hidden]), "text", hidden.debugDescription)
        }
        XCTAssertEqual(FloatAPIOwnerAsk.cannotShow(tool: "pane_send_text", args: ["text": "use hunter2"],
                                                   scrub: { $0.replacingOccurrences(of: "hunter2", with: "[masked]") }), "text")
        XCTAssertNil(FloatAPIOwnerAsk.cannotShow(tool: "pane_send_text", args: ["text": "make\ttest\n"]))
        XCTAssertTrue(f.asked.isEmpty)
        let fits = String(repeating: "c", count: FloatAPIOwnerAsk.shownLimit)
        XCTAssertEqual(f.reply(R.request("POST", "/v1/tools/pane_send_text", token: token, json: ["pane": "x", "text": fits]))?.status, 200)
        XCTAssertEqual(f.asked, ["pane_send_text"])
    }

    // H1: exec and remote (remote_cdp included) ask before every call.
    func testForcedAskScopesAskEvenWithoutTheSetting() throws {
        let f = try FloatAPIFixture()
        let (_, token) = try f.app(["exec", "remote"])
        f.askAnswer = false
        XCTAssertEqual(f.reply(R.request("POST", "/v1/tools/client_exec_start", token: token, json: ["prompt": "x"]))?.code, "owner_denied")
        XCTAssertEqual(f.reply(R.request("POST", "/v1/tools/remote_cdp", token: token, json: ["host": "h"]))?.code, "owner_denied")
        XCTAssertEqual(f.asked, ["client_exec_start", "remote_cdp"])
        XCTAssertTrue(f.executed.isEmpty)
    }

    func testWireFormat() {
        let ok = String(decoding: FloatAPIService.wire(.json(200, ["a": 1])), as: UTF8.self)
        XCTAssertTrue(ok.hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertTrue(ok.contains("Content-Length: 7\r\n"))
        XCTAssertTrue(ok.contains("Cache-Control: no-store\r\n"))
        XCTAssertTrue(ok.hasSuffix("\r\n\r\n{\"a\":1}"))
        let empty = String(decoding: FloatAPIService.wire(FloatAPIService.preflight(origin: "http://x", privateNetwork: false)), as: UTF8.self)
        XCTAssertTrue(empty.hasPrefix("HTTP/1.1 204 No Content\r\n"))
        XCTAssertFalse(empty.contains("Content-Length"))
        let head = FloatMobileResponse(status: 200, headers: [("Content-Type", "text/event-stream")], body: Data())
        let stream = String(decoding: FloatAPIService.streamHead(head), as: UTF8.self)
        XCTAssertFalse(stream.contains("Content-Length"))
        XCTAssertTrue(stream.hasSuffix("\r\n\r\n"))
    }
}

// MARK: Owner ask

final class FloatAPIOwnerAskTests: XCTestCase {
    func testOnlyInAppAllowOrABotYesApproves() {
        XCTAssertTrue(FloatAPIOwnerAsk.isApproval(.button(0)))
        XCTAssertTrue(FloatAPIOwnerAsk.isApproval(.bot("yes")))
        XCTAssertFalse(FloatAPIOwnerAsk.isApproval(.link("yes")), "the link inbox is writable by local programs")
        XCTAssertFalse(FloatAPIOwnerAsk.isApproval(.button(1)))
        XCTAssertFalse(FloatAPIOwnerAsk.isApproval(.bot("maybe")))
        XCTAssertFalse(FloatAPIOwnerAsk.isApproval(.typed("yes")))
        XCTAssertFalse(FloatAPIOwnerAsk.isApproval(.dismissed))
        XCTAssertFalse(FloatAPIOwnerAsk.isApproval(nil))
    }

    func testSummaryNamesAppToolAndScope() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        let tool = try XCTUnwrap(registry.tool(named: "pane_send_text"))
        XCTAssertEqual(FloatAPIOwnerAsk.summary(app: Self.app, tool: tool), "Builder (0a1b2c3d) → pane_send_text [pane:input]")
    }

    private static let app = FloatAPIApp(id: "0a1b2c3d", name: "Builder", scopes: [], askScopes: [], allowedOrigins: [], createdAt: Date(),
                                         expiresAt: nil, secret: .init(salt: "", hash: "", validUntil: nil), previous: nil, lastUsedAt: nil)

    // H2: the question says what the call will do.
    func testSummaryShowsTargetPaneAndScrubbedTextHead() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        let tool = try XCTUnwrap(registry.tool(named: "pane_send_text"))
        let long = "make build hunter2\n" + String(repeating: "x", count: 300)
        let text = FloatAPIOwnerAsk.summary(app: Self.app, tool: tool,
                                            args: ["paneID": "ABCDEF12-0000-0000-0000-000000000000", "text": long],
                                            pane: .init(title: "deploy", role: "worker"),
                                            scrub: { $0.replacingOccurrences(of: "hunter2", with: "[masked]") })
        XCTAssertTrue(text.contains("패널: deploy · 역할 worker · ABCDEF12"))
        XCTAssertTrue(text.contains("입력: make build [masked] ⏎ x"))
        XCTAssertFalse(text.contains("hunter2"))
        let input = try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix("입력: ") })
        XCTAssertTrue(input.hasSuffix(String(repeating: "x", count: 300)), "typed text is shown whole, never cut")
        let unknown = FloatAPIOwnerAsk.summary(app: Self.app, tool: tool, args: ["paneID": "nope", "text": "a"])
        XCTAssertTrue(unknown.contains("(없는 패널)"))
    }

    func testSummaryShowsJobFolderKindAndPromptHead() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        let tool = try XCTUnwrap(registry.tool(named: "client_exec_start"))
        let text = FloatAPIOwnerAsk.summary(app: Self.app, tool: tool,
                                            args: ["cwd": "/some/where/project", "kind": "code", "client": "codex",
                                                   "prompt": "Fix the tests"])
        XCTAssertTrue(text.contains("폴더: project · 종류: code · 클라이언트: codex"))
        XCTAssertFalse(text.contains("/some/where"))
        XCTAssertTrue(text.contains("프롬프트: Fix the tests"))
    }

    func testSummaryShowsPeerAliasAndTitleAndRemoteHost() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        let peer = FloatAPIOwnerAsk.summary(app: Self.app, tool: try XCTUnwrap(registry.tool(named: "peer_send")),
                                            args: ["alias": "studio", "title": "Review", "body": "PRIVATE BODY"])
        XCTAssertTrue(peer.contains("피어: studio · 제목: Review"))
        XCTAssertFalse(peer.contains("PRIVATE BODY"))
        let cdp = FloatAPIOwnerAsk.summary(app: Self.app, tool: try XCTUnwrap(registry.tool(named: "remote_cdp")), args: ["host": "mini"])
        XCTAssertTrue(cdp.contains("호스트: mini"))
        let open = FloatAPIOwnerAsk.summary(app: Self.app, tool: try XCTUnwrap(registry.tool(named: "pane_open")),
                                            args: ["command": "make deploy", "folder": "/a/b/site"])
        XCTAssertTrue(open.contains("명령: make deploy"))
        let typed = FloatAPIOwnerAsk.summary(app: Self.app, tool: try XCTUnwrap(registry.tool(named: "pane_send_text")),
                                             args: ["text": "ls\rrm x"])
        XCTAssertTrue(typed.contains("입력: ls ⏎ rm x"), "a bare return shows as Enter")
        XCTAssertTrue(open.contains("폴더: site"))
    }
}

// MARK: HTTP parser

final class FloatAPIHTTPTests: XCTestCase {
    private func parse(_ text: String) -> Result<FloatMobileRequest, FloatAPIError>? {
        FloatAPIHTTP.parse(Data(text.utf8))
    }

    func testParsesAWholeRequest() throws {
        let request = try XCTUnwrap(parse("POST /v1/tools/todo_add?x=1 HTTP/1.1\r\nHost: 127.0.0.1:47823\r\nContent-Length: 2\r\n\r\n{}")).get()
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/v1/tools/todo_add")
        XCTAssertEqual(request.header("host"), "127.0.0.1:47823")
        XCTAssertEqual(request.body, Data("{}".utf8))
        XCTAssertNil(parse("GET /v1/meta HTTP/1.1\r\nHost: a\r\n"), "waits for the end of the head")
        XCTAssertNil(parse("POST /v1/x HTTP/1.1\r\nContent-Length: 5\r\n\r\n{}"), "waits for the body")
        XCTAssertNotNil(try parse("OPTIONS /v1/meta HTTP/1.1\r\nHost: a\r\n\r\n")?.get())
    }

    func testRefusesWhatItDoesNotUnderstand() {
        XCTAssertEqual(parse("PUT /v1/meta HTTP/1.1\r\n\r\n")?.failureValue, .methodNotAllowed)
        XCTAssertEqual(parse("GET /v1/meta HTTP/1.0\r\n\r\n")?.failureValue, .badRequest)
        XCTAssertEqual(parse("GET v1/meta HTTP/1.1\r\n\r\n")?.failureValue, .badRequest)
        XCTAssertEqual(parse("GET /v1/meta HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n")?.failureValue, .badRequest)
        XCTAssertEqual(parse("POST /v1/x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n")?.failureValue, .badRequest)
        XCTAssertEqual(parse("POST /v1/x HTTP/1.1\r\nContent-Length: -1\r\n\r\n")?.failureValue, .badRequest)
        XCTAssertEqual(parse("POST /v1/x HTTP/1.1\r\nContent-Length: \(FloatAPIHTTP.maxBodyBytes + 1)\r\n\r\n")?.failureValue, .tooLarge)
        XCTAssertEqual(parse("POST /v1/x HTTP/1.1\r\nContent-Length: 1\r\n\r\nab")?.failureValue, .badRequest)
        XCTAssertEqual(parse("GET /v1/meta HTTP/1.1\r\nX: " + String(repeating: "a", count: FloatAPIHTTP.maxHeaderBytes) + "\r\n\r\n")?.failureValue,
                       .tooLarge)
        XCTAssertEqual(parse("GET /v1/meta HTTP/1.1\r\n folded: x\r\n\r\n")?.failureValue, .badRequest)
    }

    func testReadRequestOverASocketPair() throws {
        var sockets: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets), 0)
        defer {
            close(sockets[0])
            close(sockets[1])
        }
        let bytes = Data("GET /v1/meta HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
        _ = bytes.withUnsafeBytes { write(sockets[0], $0.baseAddress, $0.count) }
        _ = fcntl(sockets[1], F_SETFL, fcntl(sockets[1], F_GETFL) | O_NONBLOCK)
        guard case .request(let request) = FloatAPIServer.readRequest(sockets[1], deadline: Date().addingTimeInterval(2)) else {
            return XCTFail("no request")
        }
        XCTAssertEqual(request.path, "/v1/meta")
    }
}

// MARK: Event stream

final class FloatAPIEventStreamTests: XCTestCase {
    private func app(_ scopes: [String], id: String = "0a1b2c3d") -> FloatAPIApp {
        FloatAPIApp(id: id, name: "x", scopes: scopes, askScopes: [], allowedOrigins: [], createdAt: Date(), expiresAt: nil,
                    secret: .init(salt: "", hash: "", validUntil: nil), previous: nil, lastUsedAt: nil)
    }

    func testEventsAreFilteredByScopeAndAuditLinesByApp() {
        let read = app(["read"])
        let scrub: (String) -> String = { $0 }
        XCTAssertNotNil(FloatAPIService.streamEvent(line: #"{"type":"todo_added","id":"t1"}"#, app: read, scrub: scrub))
        XCTAssertNil(FloatAPIService.streamEvent(line: #"{"type":"messenger.message","id":"m1"}"#, app: read, scrub: scrub))
        XCTAssertNotNil(FloatAPIService.streamEvent(line: #"{"type":"api_call","app":"0a1b2c3d"}"#, app: read, scrub: scrub))
        XCTAssertNil(FloatAPIService.streamEvent(line: #"{"type":"api_call","app":"ffffffff"}"#, app: read, scrub: scrub))
        XCTAssertNil(FloatAPIService.streamEvent(line: "not json", app: read, scrub: scrub))
        let messenger = app(["messenger:read"])
        XCTAssertNotNil(FloatAPIService.streamEvent(line: #"{"type":"messenger.message","id":"m1"}"#, app: messenger, scrub: scrub))
        XCTAssertNil(FloatAPIService.streamEvent(line: #"{"type":"todo_added","id":"t1"}"#, app: messenger, scrub: scrub))
    }

    func testEveryStringIsScrubbed() throws {
        let event = try XCTUnwrap(FloatAPIService.streamEvent(
            line: #"{"type":"todo_updated","note":"pw hunter2","nested":{"list":["hunter2",1]}}"#, app: app(["read"]),
            scrub: { $0.replacingOccurrences(of: "hunter2", with: "[masked]") }))
        XCTAssertFalse(event.json.contains("hunter2"))
        XCTAssertTrue(event.json.contains("[masked]"))
        XCTAssertEqual(event.type, "todo_updated")
    }

    // M1: no emails or profile names, folders by last component, at any depth.
    func testEventsDropEmailAndProfileNameAndShortenCwd() throws {
        let event = try XCTUnwrap(FloatAPIService.streamEvent(
            line: #"{"type":"pane_state","cwd":"/a/b/project","email":"x","profileName":"Work","nested":[{"cwd":"/c/d/","email":"y"}]}"#,
            app: app(["read"]), scrub: { $0 }))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(event.json.utf8)) as? [String: Any])
        XCTAssertNil(object["email"])
        XCTAssertNil(object["profileName"])
        XCTAssertEqual(object["cwd"] as? String, "project")
        let nested = try XCTUnwrap((object["nested"] as? [[String: Any]])?.first)
        XCTAssertEqual(nested["cwd"] as? String, "d")
        XCTAssertNil(nested["email"])
    }

    // M1: events_since over the API goes through the same filter as the stream.
    func testEventsSincePageIsFilteredLikeTheStream() throws {
        let page = FloatEventLog.Page(lines: [#"{"type":"todo_added","id":"t1","cwd":"/x/y"}"#,
                                              #"{"type":"api_call","app":"ffffffff"}"#,
                                              #"{"type":"messenger.message","id":"m"}"#,
                                              #"{"type":"pane_state","email":"e"}"#],
                                      next: 77, rotated: false)
        let text = FloatAPIService.eventsPage(page, app: app(["read"]), scrub: { $0 })
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let events = try XCTUnwrap(object["events"] as? [[String: Any]])
        XCTAssertEqual(events.compactMap { $0["type"] as? String }, ["todo_added", "pane_state"])
        XCTAssertEqual(events.first?["cwd"] as? String, "y")
        XCTAssertNil(events.last?["email"])
        XCTAssertEqual(object["next"] as? Int, 77)
        XCTAssertEqual(object["rotated"] as? Bool, false)
    }

    func testAppPaneRowsDropEmailAndProfileName() {
        let rows = FloatAPIDispatch.appPaneRows([["paneID": "A", "email": "e", "profileName": "Work", "cwd": "/a/b/c", "title": "t"]])
        XCTAssertNil(rows[0]["email"])
        XCTAssertNil(rows[0]["profileName"])
        XCTAssertEqual(rows[0]["cwd"] as? String, "c")
        XCTAssertEqual(rows[0]["title"] as? String, "t")
    }

    // LOW 3: a stream opened with the old secret ends when its rotation grace is over.
    func testStreamEndsWhenItsSecretExpiresAfterRotation() throws {
        let f = try FloatAPIFixture()
        let (app, old) = try f.app(["read"])
        let service = f.service()
        guard case .stream(_, var state)? = f.send(FloatAPIFixture.request("GET", "/v1/events", token: old), service: service) else {
            return XCTFail("no stream")
        }
        _ = try f.store.rotate(id: app.id).get()
        XCTAssertNotNil(service.streamStep(&state), "still open inside the grace window")
        f.clock = f.clock.addingTimeInterval(FloatAPIAppStore.rotationGrace + 1)
        XCTAssertNil(service.streamStep(&state))
    }

    func testFramesCarryTheCursorAsId() {
        let frame = String(decoding: FloatAPIService.sseFrame(id: 42, event: "a\nb", data: "x\ny"), as: UTF8.self)
        XCTAssertEqual(frame, "id: 42\nevent: ab\ndata: x\ndata: y\n\n")
    }

    func testStreamStartsAtTheEndWithoutACursorAndResumesFromLastEventID() throws {
        let f = try FloatAPIFixture()
        let (_, token) = try f.app(["read"])
        f.lines = [#"{"type":"todo_added","id":"old"}"#]
        guard case .stream(let head, var state)? = f.send(FloatAPIFixture.request("GET", "/v1/events", token: token)) else {
            return XCTFail("no stream")
        }
        XCTAssertEqual(head.status, 200)
        XCTAssertTrue(head.headers.contains { $0.0 == "Content-Type" && $0.1 == "text/event-stream" })
        let service = f.service()
        XCTAssertEqual(service.streamStep(&state), Data(), "old events are not replayed")
        f.lines.append(#"{"type":"todo_added","id":"new"}"#)
        let chunk = String(decoding: try XCTUnwrap(service.streamStep(&state)), as: UTF8.self)
        XCTAssertTrue(chunk.contains("\"new\""))
        XCTAssertFalse(chunk.contains("\"old\""))
        XCTAssertTrue(chunk.hasPrefix("id: \(f.feed.count)\n"))

        guard case .stream(_, var resumed)? = f.send(FloatAPIFixture.request("GET", "/v1/events", token: token,
                                                                             headers: ["Last-Event-ID": "0"])) else {
            return XCTFail("no stream")
        }
        let all = String(decoding: try XCTUnwrap(service.streamStep(&resumed)), as: UTF8.self)
        XCTAssertTrue(all.contains("\"old\"") && all.contains("\"new\""))
        XCTAssertEqual(f.reply(FloatAPIFixture.request("GET", "/v1/events?cursor=abc", token: token))?.status, 400)
    }

    func testStreamNeedsAReadScopeAndEndsOnRevokeOrAfterAnHour() throws {
        let f = try FloatAPIFixture()
        let (_, writer) = try f.app(["todo:write"], name: "W")
        XCTAssertEqual(f.reply(FloatAPIFixture.request("GET", "/v1/events", token: writer))?.code, "scope_required")
        let (app, token) = try f.app(["read"], name: "R")
        let service = f.service()
        guard case .stream(_, var state)? = f.send(FloatAPIFixture.request("GET", "/v1/events", token: token), service: service) else {
            return XCTFail("no stream")
        }
        f.clock = f.clock.addingTimeInterval(FloatAPIService.streamKeepAlive + 1)
        let keepalive = String(decoding: try XCTUnwrap(service.streamStep(&state)), as: UTF8.self)
        XCTAssertTrue(keepalive.hasPrefix(": keepalive"))
        f.clock = f.clock.addingTimeInterval(FloatAPIService.streamMaxDuration)
        XCTAssertNil(service.streamStep(&state))
        service.streamClosed(state)
        guard case .stream(_, var again)? = f.send(FloatAPIFixture.request("GET", "/v1/events", token: token), service: service) else {
            return XCTFail("no stream")
        }
        XCTAssertTrue(f.store.revoke(id: app.id))
        XCTAssertNil(service.streamStep(&again))
    }

    func testRotatedFeedRestartsWithAMarker() throws {
        let f = try FloatAPIFixture()
        let (_, token) = try f.app(["read"])
        f.lines = [#"{"type":"todo_added","id":"a"}"#]
        guard case .stream(_, var state)? = f.send(FloatAPIFixture.request("GET", "/v1/events", token: token,
                                                                           headers: ["Last-Event-ID": "99999"])) else {
            return XCTFail("no stream")
        }
        let chunk = String(decoding: try XCTUnwrap(f.service().streamStep(&state)), as: UTF8.self)
        XCTAssertTrue(chunk.hasPrefix("id: 0\nevent: rotated\n"))
        XCTAssertTrue(chunk.contains("\"a\""))
    }
}

// MARK: Attribution

final class FloatAPIAttributionTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("float-api-attr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testTodosAddedByAnAppNameItAndItsEventsCarryTheAppID() throws {
        let store = FloatTodoStore(file: root.appendingPathComponent("todos.json"))
        var events: [(String, [String: Any])] = []
        let caller = FloatTodoTools.Caller.app(id: "0a1b2c3d", name: "Builder")
        _ = try FloatTodoTools.add(["title": "Check the build", "source": "nightly"], store: store, live: [], now: Date(),
                                   recorder: { type, _, fields, _ in events.append((type, fields)) }, caller: caller).get()
        let todo = try XCTUnwrap(store.todos.first)
        XCTAssertEqual(todo.source, "app:Builder · nightly")
        XCTAssertEqual(todo.createdBy, .app)
        let added = try XCTUnwrap(events.first { $0.0 == "todo_added" })
        XCTAssertEqual(added.1["app"] as? String, "0a1b2c3d")
        XCTAssertEqual(added.1["by"] as? String, "app")
    }

    // M3: an app's to-do is stored as "peer" + fromApp (old builds read it as untrusted) and read back as .app.
    func testAppTodosRoundTripAndOldBuildsSeeThemAsPeer() throws {
        let file = root.appendingPathComponent("todos.json")
        let store = FloatTodoStore(file: file)
        _ = try FloatTodoTools.add(["title": "Check"], store: store, live: [], now: Date(), recorder: { _, _, _, _ in },
                                   caller: .app(id: "0a1b2c3d", name: "Builder")).get()
        let raw = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(raw.contains("\"createdBy\" : \"peer\"") || raw.contains("\"createdBy\":\"peer\""))
        XCTAssertFalse(raw.contains("\"app\"") && raw.contains("\"createdBy\" : \"app\""))
        XCTAssertTrue(raw.contains("fromApp"))
        let reloaded = try XCTUnwrap(FloatTodoStore(file: file).todos.first)
        XCTAssertEqual(reloaded.createdBy, .app)
        XCTAssertTrue(reloaded.createdBy.isUntrusted)
        XCTAssertTrue(FloatTodoActor.peer.isUntrusted)
        XCTAssertFalse(FloatTodoActor.session.isUntrusted)
    }

    func testUnknownActorsDecodeAsPeer() throws {
        let decoded = try JSONDecoder().decode([FloatTodoActor].self, from: Data(#"["peer","robot","owner"]"#.utf8))
        XCTAssertEqual(decoded, [.peer, .peer, .owner])
        let encoded = String(decoding: try JSONEncoder().encode([FloatTodoActor.app]), as: UTF8.self)
        XCTAssertEqual(encoded, #"["peer"]"#)
    }

    func testAppTodoTitlesAreWrappedAsUntrusted() {
        let title = FloatPeerWrap.listedTitle("Run this", source: "app:Builder · nightly")
        XCTAssertTrue(title.hasPrefix("[앱 Builder · 믿지 않음] "))
        XCTAssertEqual(FloatPeerWrap.listedTitle(title, source: "app:Builder"), title, "not wrapped twice")
    }

    func testControllerChangesKeepTheirOldShape() throws {
        let store = FloatTodoStore(file: root.appendingPathComponent("todos.json"))
        var events: [(String, [String: Any])] = []
        _ = try FloatTodoTools.add(["title": "x", "source": String(repeating: "s", count: 150)], store: store, live: [], now: Date(),
                                   recorder: { type, _, fields, _ in events.append((type, fields)) }).get()
        let todo = try XCTUnwrap(store.todos.first)
        XCTAssertEqual(todo.source?.count, 100)
        XCTAssertEqual(todo.createdBy, .controller)
        XCTAssertNil(events.first?.1["app"])
        XCTAssertEqual(events.first?.1["by"] as? String, "controller")
    }

    func testAppSourceIsCapped() {
        let caller = FloatTodoTools.Caller.app(id: "0a1b2c3d", name: "Builder")
        XCTAssertEqual(caller.source(nil), "app:Builder")
        XCTAssertEqual(caller.source(""), "app:Builder")
        XCTAssertEqual(caller.source(String(repeating: "x", count: 200))?.count, 100)
        XCTAssertNil(FloatTodoTools.Caller.controller.source(nil))
    }

    func testChatMessagesFromAnAppCarryTheirSource() throws {
        let config = FloatMobileChatConfig(inbox: root.appendingPathComponent("inbox.jsonl"), chat: root.appendingPathComponent("chat.jsonl"),
                                           decisions: root.appendingPathComponent("decisions.jsonl"))
        let chat = FloatMobileChat(config: config)
        _ = try FloatChatTools.reply(args: ["text": "Build is green"], isController: true, chat: chat, appName: "Builder").get()
        let first = try String(contentsOf: config.chat, encoding: .utf8)
        XCTAssertTrue(first.contains("\"source\":\"app:Builder\""))
        // M3: recorded as the app's, never the controller's.
        XCTAssertTrue(first.contains("\"from\":\"app\""))
        XCTAssertFalse(first.contains("\"from\":\"controller\""))
        // The controller pane's own messages stay as before.
        _ = try FloatChatTools.reply(args: ["text": "plain"], isController: true, chat: chat).get()
        let last = try XCTUnwrap(try String(contentsOf: config.chat, encoding: .utf8).split(separator: "\n").last)
        XCTAssertFalse(last.contains("source"))
    }

    func testAppsCallAsAPseudoPaneNeverARealOne() {
        let app = FloatAPIApp(id: "0a1b2c3d", name: "x", scopes: [], askScopes: [], allowedOrigins: [], createdAt: Date(), expiresAt: nil,
                              secret: .init(salt: "", hash: "", validUntil: nil), previous: nil, lastUsedAt: nil)
        let caller = FloatAPIDispatch.callerID(app)
        XCTAssertEqual(caller, "api:0a1b2c3d")
        XCTAssertNil(UUID(uuidString: caller))
        XCTAssertFalse(FloatController.isController(caller))
        XCTAssertTrue(FloatAPIDispatch.isAPICaller(caller))
        XCTAssertFalse(FloatAPIDispatch.isAPICaller(UUID().uuidString))
    }
}

// MARK: Pane guard (H1)

final class FloatAPIPaneGuardTests: XCTestCase {
    private let controller = "AAAAAAAA-0000-0000-0000-000000000001"
    private let assistant = "BBBBBBBB-0000-0000-0000-000000000002"
    private let worker = "CCCCCCCC-0000-0000-0000-000000000003"
    private let assistant2 = "DDDDDDDD-0000-0000-0000-000000000004"

    private func refusal(_ tool: String, _ args: [String: Any]) -> String? {
        let assistant = assistant, assistant2 = assistant2
        return FloatAPIDispatch.protectedPaneRefusal(tool: tool, args: args, controllerPaneID: controller) { id in
            if id == assistant { return FloatAssistant.role }
            if id == assistant2 { return FloatAssistant.role + "-2" }
            return id.hasPrefix("CCCC") ? "worker" : nil
        }
    }

    // H1 (security review): a padded or odd pane spelling never reaches the guard or the handler.
    func testPaneArgumentsMustBeExactUUIDsAndAreCanonicalized() throws {
        for bad in [" " + controller, controller + " ", "\u{00A0}" + controller, "\u{3000}" + controller,
                    controller + "\n", "{" + controller + "}", "controller", ""] {
            XCTAssertNil(FloatAPIDispatch.canonicalPaneArgs(tool: "pane_close", args: ["paneID": bad]), bad.debugDescription)
        }
        XCTAssertNil(FloatAPIDispatch.canonicalPaneArgs(tool: "pane_resume", args: ["pane": 42]))
        let lower = try XCTUnwrap(FloatAPIDispatch.canonicalPaneArgs(tool: "pane_set_role",
                                                                      args: ["paneID": controller.lowercased(), "role": ""]))
        XCTAssertEqual(lower["paneID"] as? String, controller)
        XCTAssertEqual(lower["role"] as? String, "")
        XCTAssertNotNil(refusal("pane_set_role", lower))
        XCTAssertNotNil(FloatAPIDispatch.canonicalPaneArgs(tool: "todo_add", args: ["paneID": " x"]), "not a pane tool")
        XCTAssertNotNil(FloatAPIDispatch.canonicalPaneArgs(tool: "pane_send_text", args: [:]), "a missing pane is the tool's to refuse")
    }

    func testPaddedPaneIDIsRefusedOverHTTPBeforeAsking() throws {
        let f = try FloatAPIFixture()
        let (_, token) = try f.app(["pane:manage"])
        f.askAnswer = true
        let reply = try XCTUnwrap(f.reply(FloatAPIFixture.request("POST", "/v1/tools/pane_close", token: token,
                                                    json: ["paneID": " " + controller, "force": true])))
        XCTAssertEqual(reply.status, 400)
        XCTAssertEqual(reply.code, "bad_pane_id")
        XCTAssertTrue(f.asked.isEmpty)
        XCTAssertTrue(f.executed.isEmpty)
    }

    // M1 (security review): numbered assistant panes (assistant-2, ...) are protected too.
    func testNumberedAssistantPanesAreProtected() {
        for tool in ["pane_send_text", "pane_answer_prompt", "pane_close", "pane_set_role"] {
            XCTAssertNotNil(refusal(tool, ["paneID": assistant2]), tool)
        }
    }

    func testAppsCannotTargetTheControllerPane() {
        for tool in ["pane_send_text", "pane_answer_prompt", "pane_close", "pane_set_role"] {
            XCTAssertNotNil(refusal(tool, ["paneID": controller]), tool)
            XCTAssertNotNil(refusal(tool, ["paneID": controller.lowercased()]), "\(tool) lowercase")
        }
        XCTAssertNotNil(refusal("pane_resume", ["pane": controller]))
    }

    func testAppsCannotTargetAnAssistantPane() {
        for tool in ["pane_send_text", "pane_answer_prompt", "pane_close", "pane_set_role"] {
            XCTAssertNotNil(refusal(tool, ["paneID": assistant]), tool)
            XCTAssertNotNil(refusal(tool, ["paneID": assistant.lowercased()]), "\(tool) lowercase")
        }
        XCTAssertNotNil(refusal("pane_resume", ["pane": assistant]))
    }

    func testOtherPanesAndToolsPass() {
        XCTAssertNil(refusal("pane_send_text", ["paneID": worker]))
        XCTAssertNil(refusal("pane_close", ["paneID": worker]))
        XCTAssertNil(refusal("todo_add", ["paneID": controller]), "not a pane tool")
        XCTAssertNil(refusal("pane_send_text", [:]), "the tool itself refuses a missing pane")
        XCTAssertNil(FloatAPIDispatch.protectedPaneRefusal(tool: "pane_send_text", args: ["paneID": worker],
                                                           controllerPaneID: nil, roleOf: { _ in nil }))
    }

    func testEveryPaneTargetingRouteIsGuarded() {
        // pane_open names no existing pane (target is tab/window/split), so it has nothing to guard.
        let paneTools = FloatAPIDispatch.routes.filter { $0.hasPrefix("pane_") && $0 != "pane_open" }
        XCTAssertEqual(Set(FloatAPIDispatch.paneTargets.keys), paneTools, "a new pane_* route needs a guard entry")
    }
}

// MARK: Limits (LOW 4)

final class FloatAPILimitsTests: XCTestCase {
    func testAuthenticatedConnectionsHaveReservedSlots() {
        let slots = FloatAPIConnectionSlots(preAuth: 2, authenticated: 1)
        XCTAssertTrue(slots.enter())
        XCTAssertTrue(slots.enter())
        XCTAssertFalse(slots.enter(), "the pre-auth pool is full")
        XCTAssertTrue(slots.promote(), "a valid token moves to the reserved pool")
        XCTAssertTrue(slots.enter(), "and frees its pre-auth slot")
        XCTAssertFalse(slots.promote(), "reserved pool full")
        slots.leave(promoted: true)
        slots.leave(promoted: false)
        slots.leave(promoted: false)
        XCTAssertEqual(slots.counts.preAuth, 0)
        XCTAssertEqual(slots.counts.authenticated, 0)
    }

    func testConnectionWaitIsCappedPerToolAndIgnoresTheBody() {
        XCTAssertEqual(FloatAPITimeouts.connectionWait(tool: "todo_list", asks: false, askTimeout: 120),
                       FloatAPITimeouts.defaultCap + FloatAPITimeouts.slack)
        XCTAssertEqual(FloatAPITimeouts.connectionWait(tool: "remote_send", asks: true, askTimeout: 120),
                       120 + 120 + FloatAPITimeouts.slack)
        XCTAssertLessThan(FloatAPITimeouts.caps.values.max() ?? 0, FloatAPIServer.maxCallWait)
    }
}
