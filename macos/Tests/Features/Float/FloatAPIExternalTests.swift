import Foundation
import XCTest
@testable import Ghostty

/// The external port (127.0.0.1:47824) and outside assistants ("agent:<id>" to-dos, own-to-dos filter, replyTo).
final class FloatAPIExternalTests: XCTestCase {
    private func rpc(_ method: String, params: [String: Any]? = nil) -> [String: Any] {
        var message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method]
        if let params { message["params"] = params }
        return message
    }

    private func assistant(_ f: FloatAPIFixture, name: String = "Helper", expires: Date? = nil) throws -> (app: FloatAPIApp, token: String) {
        switch f.store.create(name: name, scopes: FloatAPIExternal.defaultScopes, expiresAt: expires,
                              tools: FloatAPIExternal.defaultTools, ownTodosOnly: true, registry: f.registry,
                              confirmedDangerous: false) {
        case .success(let made): return made
        case .failure(let problem): throw problem
        }
    }

    /// A request as the tunnel forwards it: the public host, not 127.0.0.1:47823.
    private func external(_ method: String, _ target: String, token: String?, json: [String: Any]? = nil,
                          headers: [String: String] = [:]) -> FloatMobileRequest {
        var all = ["host": "assistant.example.com"]
        for (name, value) in headers { all[name] = value }
        return FloatAPIFixture.request(method, target, token: token, json: json, headers: all)
    }

    private func root() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("float-ext-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: The port

    func testExternalPortServesOnlyMCPAndOnlyInternetApps() throws {
        let f = try FloatAPIFixture()
        let helper = try assistant(f)
        let service = f.service()

        // MCP for the assistant, whatever the Host, marked as the external port.
        let listed = try XCTUnwrap(f.reply(external("POST", "/v1/mcp", token: helper.token, json: rpc("tools/list")),
                                           transport: .external, service: service))
        XCTAssertEqual(listed.status, 200)
        XCTAssertEqual(listed.header(FloatAPIExternal.portHeader), FloatAPIExternal.portHeaderValue)
        let tools = ((listed.json["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }), Set(FloatAPIExternal.defaultTools))

        // No other route, method or preflight: 404 with the marker, nothing run.
        for (method, target) in [("GET", "/v1/tools"), ("GET", "/v1/meta"), ("GET", "/v1/events"), ("POST", "/v1/tools/todo_list"),
                                 ("OPTIONS", "/v1/mcp"), ("GET", "/v1/mcp"), ("POST", "/v1/mcp/"), ("POST", "/")] {
            let reply = try XCTUnwrap(f.reply(external(method, target, token: helper.token), transport: .external, service: service))
            XCTAssertEqual(reply.status, 404, "\(method) \(target)")
            XCTAssertEqual(reply.code, "not_found", "\(method) \(target)")
            XCTAssertEqual(reply.header(FloatAPIExternal.portHeader), FloatAPIExternal.portHeaderValue)
        }
        XCTAssertTrue(f.executed.isEmpty)

        // Any Origin: refused before the token is even looked at.
        let browser = try XCTUnwrap(f.reply(external("POST", "/v1/mcp", token: helper.token, json: rpc("ping"),
                                                     headers: ["origin": "https://assistant.example.com"]),
                                            transport: .external, service: service))
        XCTAssertEqual(browser.status, 403)
        XCTAssertEqual(browser.code, "origin_refused")

        // A Settings app's token, even with every scope, answers like an unknown one (and is tarpitted).
        let local = try f.app(["read", "todo:write", "pane:input"], name: "Local").token
        let before = f.delays.count
        for _ in 0..<3 {
            let reply = try XCTUnwrap(f.reply(external("POST", "/v1/mcp", token: local, json: rpc("tools/list")),
                                              transport: .external, service: service))
            XCTAssertEqual(reply.status, 401)
            XCTAssertEqual(reply.code, "unauthorized")
        }
        XCTAssertGreaterThan(f.delays.count, before)
        let call = try XCTUnwrap(f.reply(external("POST", "/v1/mcp", token: local,
                                                  json: rpc("tools/call", params: ["name": "pane_send_text", "arguments": [:]])),
                                         transport: .external, service: service))
        XCTAssertEqual(call.status, 401)
        XCTAssertTrue(f.executed.isEmpty)

        // No token, a wrong one.
        XCTAssertEqual(f.reply(external("POST", "/v1/mcp", token: nil, json: rpc("ping")), transport: .external, service: service)?.status, 401)
        XCTAssertEqual(f.reply(external("POST", "/v1/mcp", token: "ftk_00000000_nope", json: rpc("ping")),
                               transport: .external, service: service)?.status, 401)
    }

    /// review L4: a Settings token sent to the external port leaves no trace on that app.
    func testSettingsTokenOnTheExternalPortIsNotTouched() throws {
        let f = try FloatAPIFixture()
        let local = try f.app(["read"], name: "Local")
        f.clock = f.clock.addingTimeInterval(3600)
        let reply = try XCTUnwrap(f.reply(external("POST", "/v1/mcp", token: local.token, json: rpc("ping")), transport: .external))
        XCTAssertEqual(reply.status, 401)
        XCTAssertNil(f.reopened().app(id: local.app.id)?.lastUsedAt)
        // The same token on the local port is touched as before.
        XCTAssertEqual(f.reply(FloatAPIFixture.request("GET", "/v1/meta", token: local.token))?.status, 200)
        XCTAssertNotNil(f.reopened().app(id: local.app.id)?.lastUsedAt)
    }

    /// review L2: an internet app's todo_list rows carry no pane or session IDs, and the assignee as a word only.
    func testInternetTodoRowsHaveNoPaneOrSessionIDs() throws {
        let store = FloatTodoStore(file: root().appendingPathComponent("todos.json"))
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let live = [FloatLiveSession(sessionID: "s-ad", name: "ad pane", paneID: "P1", busy: false, folder: "work")]
        XCTAssertTrue(store.add(FloatTodoRules.make(title: "live work", assignee: .session("s-ad"), source: nil, by: .controller, now: now)))
        XCTAssertTrue(store.add(FloatTodoRules.make(title: "session work", assignee: .session("s-x"), source: nil, by: .controller, now: now)))
        func rows(_ caller: FloatTodoTools.Caller) throws -> [[String: Any]] {
            let text = try FloatTodoTools.list([:], store: store, live: live, caller: caller).get()
            let object = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])
            return (object["todos"] as? [[String: Any]]) ?? []
        }
        let internet = try rows(.app(id: "0a1b2c3d", name: "helper", internet: true))
        XCTAssertEqual(internet.count, 2)
        for row in internet {
            XCTAssertNil(row["assigneePaneID"])
            XCTAssertNil(row["assigneeSessionID"])
            XCTAssertTrue(Set(row.keys).isSubset(of: FloatTodoTools.internetRowFields))
            XCTAssertFalse(String(describing: row).contains("s-x"), "a session ID leaked")
            XCTAssertFalse(String(describing: row).contains("s-ad"), "a live session ID leaked")
            XCTAssertFalse(String(describing: row).contains("ad pane"), "a session label leaked")
        }
        XCTAssertEqual(internet.compactMap { $0["assignee"] as? String }, ["session", "session"])
        XCTAssertEqual(internet.compactMap { $0["assigneeName"] as? String }, ["세션", "세션"])
        // review L2b: add, update and restore replies to an internet app are trimmed the same way.
        let app = FloatTodoTools.Caller.app(id: "0a1b2c3d", name: "helper", internet: true)
        func trimmed(_ text: String) throws {
            let object = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])
            let todo = try XCTUnwrap(object["todo"] as? [String: Any], text)
            XCTAssertTrue(Set(todo.keys).isSubset(of: FloatTodoTools.internetRowFields), "\(todo.keys)")
            XCTAssertNil(todo["assigneePaneID"])
            XCTAssertNil(todo["assigneeSessionID"])
        }
        let added = try FloatTodoTools.add(["title": "mine"], store: store, live: live, now: now, recorder: { _, _, _, _ in },
                                           caller: app, writeLimiter: FloatTodoAppWriteLimiter()).get()
        try trimmed(added)
        let mine = try XCTUnwrap(store.todos.first { $0.appID == "0a1b2c3d" })
        try trimmed(try FloatTodoTools.update(["id": mine.id, "status": "in_progress"], store: store, live: live, now: now, caller: app).get())
        try trimmed(try FloatTodoTools.update(["id": mine.id], store: store, live: live, now: now, caller: app).get())
        _ = try FloatTodoTools.delete(["id": mine.id], store: store, live: live, now: now, caller: app).get()
        try trimmed(try FloatTodoTools.restore(["id": mine.id], store: store, live: live, now: now, caller: app).get())
        // The controller's reply keeps the full row.
        let full = try FloatTodoTools.add(["title": "ctl", "assigneeSessionID": "s-ad"], store: store, live: live, now: now,
                                          recorder: { _, _, _, _ in }).get()
        XCTAssertTrue(full.contains("assigneePaneID"))

        // A local app and the controller keep the full rows.
        let local = try rows(.app(id: "0a1b2c3d", name: "helper"))
        XCTAssertEqual(local.first { $0["title"] as? String == "live work" }?["assigneePaneID"] as? String, "P1")
    }

    func testLocalPortIsUnchanged() throws {
        let f = try FloatAPIFixture()
        let helper = try assistant(f)
        let local = try f.app(["read"], name: "Local").token
        // 47823 keeps its Host rule and its routes, for both kinds of app; no external marker.
        let meta = try XCTUnwrap(f.reply(FloatAPIFixture.request("GET", "/v1/meta", token: local)))
        XCTAssertEqual(meta.status, 200)
        XCTAssertNil(meta.header(FloatAPIExternal.portHeader))
        let mcp = try XCTUnwrap(f.reply(FloatAPIFixture.request("POST", "/v1/mcp", token: helper.token, json: rpc("tools/list"))))
        XCTAssertEqual(mcp.status, 200)
        let foreign = try XCTUnwrap(f.reply(external("POST", "/v1/mcp", token: helper.token, json: rpc("ping"))))
        XCTAssertEqual(foreign.code, "bad_host")
    }

    func testExternalPortHasOneCapForEveryone() throws {
        let f = try FloatAPIFixture()
        let service = f.service()
        for i in 0..<20 {
            let reply = try XCTUnwrap(f.reply(external("POST", "/v1/mcp", token: nil, json: rpc("ping")), transport: .external, service: service))
            XCTAssertNotEqual(reply.status, 429, "\(i)")
        }
        let over = try XCTUnwrap(f.reply(external("POST", "/v1/mcp", token: nil, json: rpc("ping")), transport: .external, service: service))
        XCTAssertEqual(over.status, 429)
        // The local port has its own limits.
        let local = try f.app(["read"], name: "Local").token
        XCTAssertEqual(f.reply(FloatAPIFixture.request("GET", "/v1/meta", token: local), service: service)?.status, 200)
    }

    func testOnlyInternetTokensGetTheReservedSlotOnTheExternalPort() throws {
        let f = try FloatAPIFixture()
        let helper = try assistant(f).token
        let local = try f.app(["read"], name: "Local").token
        let service = f.service()
        XCTAssertTrue(service.isAuthentic(external("POST", "/v1/mcp", token: helper), transport: .external))
        XCTAssertFalse(service.isAuthentic(external("POST", "/v1/mcp", token: local), transport: .external))
        XCTAssertTrue(service.isAuthentic(FloatAPIFixture.request("POST", "/v1/mcp", token: local), transport: .tcp))
    }

    func testThePortOpensOnlyWhenOnAndAnInternetAppIsLive() throws {
        let f = try FloatAPIFixture()
        let now = f.clock
        let local = try f.app(["read"], name: "Local").app
        XCTAssertFalse(FloatAPIExternal.shouldListen(enabled: true, apps: [local], now: now))
        let old = try assistant(f, name: "Old", expires: now.addingTimeInterval(-1)).app
        XCTAssertFalse(FloatAPIExternal.shouldListen(enabled: true, apps: [local, old], now: now))
        let helper = try assistant(f).app
        XCTAssertFalse(FloatAPIExternal.shouldListen(enabled: false, apps: [local, helper], now: now))
        XCTAssertTrue(FloatAPIExternal.shouldListen(enabled: true, apps: [local, helper], now: now))
        XCTAssertEqual(FloatAPIExternal.port, 47824)
        XCTAssertNotEqual(FloatAPIExternal.port, FloatAPIRegistry.port)
    }

    // MARK: Address and check

    func testPublicAddressIsAnHTTPSOriginOnly() {
        XCTAssertEqual(FloatAPIExternal.normalized("assistant.example.com")?.absoluteString, "https://assistant.example.com")
        XCTAssertEqual(FloatAPIExternal.normalized(" https://Assistant.Example.com/v1/mcp/ ")?.absoluteString, "https://assistant.example.com")
        XCTAssertEqual(FloatAPIExternal.normalized("https://a.example.com:8443/")?.absoluteString, "https://a.example.com:8443")
        for bad in ["", "http://a.example.com", "https://u:p@localhost", "https://a.example.com/other",
                    "https://a.example.com/?q=1", "https://a.example.com/#x", "ftp://a.example.com", "https://a.exa mple.com",
                    "https://", String(repeating: "a", count: 300) + ".com"] {
            XCTAssertNil(FloatAPIExternal.normalized(bad), bad)
        }
        let url = URL(string: "https://a.example.com")!
        XCTAssertEqual(FloatAPIExternal.mcpURL(url), "https://a.example.com/v1/mcp")
        let paste = FloatAPIExternal.pasteText(address: url, token: "ftk_0a1b2c3d_secret")
        XCTAssertTrue(paste.contains("https://a.example.com/v1/mcp"))
        XCTAssertTrue(paste.contains("Bearer ftk_0a1b2c3d_secret"))
        XCTAssertFalse(FloatAPIExternal.pasteText(address: nil, token: nil).contains("ftk_"))
    }

    func testCheckTellsTheExternalPortFromTheLocalOneAndFromGates() {
        let ours = [FloatAPIExternal.portHeader: FloatAPIExternal.portHeaderValue]
        let error: (String) -> Data = { Data(#"{"error":{"code":"\#($0)","message":"x"}}"#.utf8) }
        XCTAssertEqual(FloatAPIExternal.classify(status: 401, headers: ours, body: error("unauthorized")), .connected)
        XCTAssertEqual(FloatAPIExternal.classify(status: 401, headers: ["x-floaterm-port": "external"], body: Data()), .connected)
        XCTAssertEqual(FloatAPIExternal.classify(status: 404, headers: ours, body: error("not_found")), .notFloaterm(404))
        XCTAssertEqual(FloatAPIExternal.classify(status: 403, headers: [:], body: error("bad_host")), .localPort)
        XCTAssertEqual(FloatAPIExternal.classify(status: 403, headers: [:], body: Data("<html>".utf8)), .gate(403))
        XCTAssertEqual(FloatAPIExternal.classify(status: 401, headers: [:], body: error("unauthorized")), .gate(401))
        XCTAssertEqual(FloatAPIExternal.classify(status: 502, headers: [:], body: Data()), .notFloaterm(502))
    }

    // MARK: Apps

    func testOnlyAnInternetAppCanBeAnAssistantAndTheFlagIsSigned() throws {
        let f = try FloatAPIFixture()
        guard case .failure(.badTool) = f.store.create(name: "x", scopes: ["read"], ownTodosOnly: true, registry: f.registry,
                                                        confirmedDangerous: false) else { return XCTFail("assistant without tools") }
        _ = try f.app(["read"], name: "Local")
        XCTAssertFalse(try String(contentsOf: f.store.file, encoding: .utf8).contains("ownTodosOnly"))
        let helper = try assistant(f)
        XCTAssertTrue(helper.app.isAssistant)
        let again = f.reopened()
        XCTAssertEqual(again.app(id: helper.app.id)?.isAssistant, true)
        XCTAssertEqual(again.apps.count, 2)

        let agents = FloatTodoAgent.list(again.apps, now: f.clock)
        XCTAssertEqual(agents, [FloatTodoAgent(id: helper.app.id, name: "Helper")])
    }

    func testAssistantCannotReadTodosThroughListGet() throws {
        let f = try FloatAPIFixture()
        let helper = try assistant(f).app
        var message: String?
        FloatAPIDispatch.run(tool: "list_get", args: ["name": "todos"], app: helper) { result in
            if case .failure(let error) = result { message = error.message }
        }
        XCTAssertEqual(message, "외부 비서는 할 일을 todo_list 로만 봐")
    }

    // MARK: Assignee

    func testAgentAssigneeForms() throws {
        let agent = try XCTUnwrap(FloatTodoAssignee(stored: "agent:0a1b2c3d"))
        XCTAssertEqual(agent, .agent("0a1b2c3d"))
        XCTAssertEqual(agent.stored, "session:agent:0a1b2c3d")
        XCTAssertEqual(FloatTodoAssignee(stored: "session:agent:0a1b2c3d"), agent)
        for bad in ["agent:", "agent:0A1B2C3D", "agent:0a1b2c3", "agent:0a1b2c3d9", "session:agent:zzzzzzzz", "agent:../x"] {
            XCTAssertNil(FloatTodoAssignee(stored: bad), bad)
        }
        XCTAssertTrue(agent.isAgent("0a1b2c3d"))
        XCTAssertFalse(agent.isAgent("11112222"))
        let data = try JSONEncoder().encode(agent)
        XCTAssertEqual(try JSONDecoder().decode(FloatTodoAssignee.self, from: data), agent)
        // Never typed into a pane.
        XCTAssertEqual(FloatTodoDelivery.targets(for: agent), [FloatTodoDelivery.controllerTarget])
        XCTAssertEqual(FloatTodoSessions.paneID(for: agent, live: [], controllerPaneID: "pane"), "")
        XCTAssertEqual(FloatTodoAssignee.agentName("0a1b2c3d", apps: []), "외부 비서 (0a1b2c3d)")
    }

    func testControllerHandsATodoToAnAssistantButAnAppCannot() throws {
        let store = FloatTodoStore(file: root().appendingPathComponent("todos.json"))
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let added = try FloatTodoTools.add(["title": "find a venue", "assigneeSessionID": "agent:0a1b2c3d"], store: store, live: [],
                                           now: now, recorder: { _, _, _, _ in }).get()
        XCTAssertTrue(added.contains("session:agent:0a1b2c3d"))
        XCTAssertEqual(store.todos.first?.assignee, .agent("0a1b2c3d"))
        XCTAssertEqual(store.todos.first?.status, .assigned)
        let app = FloatTodoTools.Caller.app(id: "0a1b2c3d", name: "helper", internet: true, ownTodosOnly: true)
        if case .success = FloatTodoTools.add(["title": "x", "assigneeSessionID": "agent:0a1b2c3d"], store: store, live: [], now: now,
                                              recorder: { _, _, _, _ in }, caller: app, writeLimiter: FloatTodoAppWriteLimiter()) {
            XCTFail("an app handed a to-do to an assistant")
        }
        if case .success = FloatTodoTools.add(["title": "x", "assigneeSessionID": "agent:nothex!"], store: store, live: [], now: now,
                                              recorder: { _, _, _, _ in }) {
            XCTFail("bad agent id")
        }
    }

    // MARK: Own to-dos and replyTo

    func testAssistantSeesOnlyItsOwnTodos() throws {
        let store = FloatTodoStore(file: root().appendingPathComponent("todos.json"))
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let mine = FloatTodoRules.make(title: "for me", assignee: .agent("0a1b2c3d"), source: nil, by: .controller, now: now)
        let theirs = FloatTodoRules.make(title: "for them", assignee: .agent("11112222"), source: nil, by: .controller, now: now)
        let pane = FloatTodoRules.make(title: "secret plan", assignee: .controller, source: nil, by: .controller, now: now)
        for todo in [mine, theirs, pane] { XCTAssertTrue(store.add(todo)) }
        let caller = FloatTodoTools.Caller.app(id: "0a1b2c3d", name: "helper", internet: true, ownTodosOnly: true)
        let made = try FloatTodoTools.add(["title": "my result"], store: store, live: [], now: now, recorder: { _, _, _, _ in },
                                          caller: caller, writeLimiter: FloatTodoAppWriteLimiter()).get()
        XCTAssertTrue(made.contains("my result"))

        func titles(_ args: [String: Any], _ who: FloatTodoTools.Caller) throws -> [String] {
            let text = try FloatTodoTools.list(args, store: store, live: [], caller: who).get()
            let object = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])
            return ((object["todos"] as? [[String: Any]]) ?? []).compactMap { $0["title"] as? String }
        }
        let seen = try titles([:], caller)
        XCTAssertEqual(seen.count, 2)
        XCTAssertTrue(seen.contains("for me"))
        XCTAssertTrue(seen.contains { $0.contains("my result") })
        XCTAssertFalse(seen.contains { $0.contains("secret plan") || $0.contains("for them") })
        XCTAssertEqual(try titles(["status": "done"], caller), [])
        // Its own result (handed to the controller) is assigned too; nobody else's is.
        XCTAssertEqual(try titles(["status": "assigned"], caller).count, 2)
        // The same app without the switch (apps issued before it) is unchanged: it sees everything.
        XCTAssertEqual(try titles([:], .app(id: "0a1b2c3d", name: "helper", internet: true)).count, 4)
        XCTAssertEqual(try titles([:], .controller).count, 4)
    }

    func testArchivedTodoRowsForAnInternetAppHaveNoPaneOrSessionIDs() throws {
        let store = FloatTodoStore(file: root().appendingPathComponent("todos.json"))
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let live = [FloatLiveSession(sessionID: "s-ad", name: "ad pane", paneID: "P1", busy: false, folder: "work")]
        for todo in [FloatTodoRules.make(title: "live work", assignee: .session("s-ad"), source: nil, by: .controller, now: now),
                     FloatTodoRules.make(title: "session work", assignee: .session("s-x"), source: nil, by: .controller, now: now)] {
            XCTAssertTrue(store.add(todo))
            XCTAssertTrue(store.replace(FloatTodoRules.setStatus(todo, to: .done, by: .controller, now: now)))
        }
        XCTAssertEqual(store.archived.count, 2)
        func rows(_ result: Result<String, FloatBrowserControl.ControlError>) throws -> [[String: Any]] {
            let object = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(result.get().utf8))) as? [String: Any])
            return (object["todos"] as? [[String: Any]]) ?? []
        }
        let app = FloatTodoTools.Caller.app(id: "0a1b2c3d", name: "helper", internet: true)
        // review L2c: todo_list status=done and todo_done_list both trim the archive rows.
        for result in [FloatTodoTools.list(["status": "done"], store: store, live: live, caller: app),
                       FloatTodoTools.run(tool: "todo_done_list", args: [:], store: store, live: live, caller: app)] {
            let archived = try rows(result)
            XCTAssertEqual(archived.count, 2)
            for row in archived {
                XCTAssertTrue(Set(row.keys).isSubset(of: FloatTodoTools.internetRowFields), "\(row.keys)")
                XCTAssertFalse(String(describing: row).contains("s-x"), "a session ID leaked")
                XCTAssertFalse(String(describing: row).contains("P1"), "a pane ID leaked")
                XCTAssertFalse(String(describing: row).contains("ad pane"), "a session label leaked")
            }
        }
        // The controller keeps the full archive row.
        let full = try rows(FloatTodoTools.list(["status": "done"], store: store, live: live, caller: .controller))
        XCTAssertTrue(full.contains { $0["assigneeSessionID"] as? String == "s-x" })
    }

    func testInternetAppsUnknownTodoStatusIsNoFilterButTheControllerStillGetsTheError() throws {
        let store = FloatTodoStore(file: root().appendingPathComponent("todos.json"))
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let open = FloatTodoRules.make(title: "for me", assignee: .agent("0a1b2c3d"), source: nil, by: .controller, now: now)
        XCTAssertTrue(store.add(open))
        let caller = FloatTodoTools.Caller.app(id: "0a1b2c3d", name: "helper", internet: true, ownTodosOnly: true)
        func count(_ args: [String: Any], _ who: FloatTodoTools.Caller) throws -> Int {
            let text = try FloatTodoTools.list(args, store: store, live: [], caller: who).get()
            let object = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])
            return (object["todos"] as? [[String: Any]])?.count ?? -1
        }
        for status: Any in ["open", "all", "pending", " ", 7, NSNull(), ["x"]] {
            XCTAssertEqual(try count(["status": status], caller), 1, "\(status)")
        }
        XCTAssertEqual(try count(["status": "ASSIGNED", "limit": "ten", "extra": true], caller), 1)
        XCTAssertEqual(try count(["status": "blocked"], caller), 0)
        // The controller and local apps keep the strict answer.
        guard case .failure = FloatTodoTools.list(["status": "open"], store: store, live: [], caller: .controller) else {
            return XCTFail("controller should get an error for an unknown status")
        }
        guard case .failure = FloatTodoTools.list(["status": "open"], store: store, live: [], caller: .app(id: "0a1b2c3d", name: "local")) else {
            return XCTFail("a local app should get an error for an unknown status")
        }
    }

    func testReplyToLinksOnlyToATodoHandedToThatAssistant() throws {
        let file = root().appendingPathComponent("todos.json")
        let store = FloatTodoStore(file: file)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let mine = FloatTodoRules.make(title: "for me", assignee: .agent("0a1b2c3d"), source: nil, by: .controller, now: now)
        let theirs = FloatTodoRules.make(title: "for them", assignee: .agent("11112222"), source: nil, by: .controller, now: now)
        let pane = FloatTodoRules.make(title: "pane", assignee: .controller, source: nil, by: .controller, now: now)
        for todo in [mine, theirs, pane] { XCTAssertTrue(store.add(todo)) }
        let caller = FloatTodoTools.Caller.app(id: "0a1b2c3d", name: "helper", internet: true, ownTodosOnly: true)
        let limiter = FloatTodoAppWriteLimiter()
        func add(_ replyTo: String, _ who: FloatTodoTools.Caller) -> Bool {
            if case .success = FloatTodoTools.add(["title": "answer", "replyTo": replyTo], store: store, live: [], now: now,
                                                  recorder: { _, _, _, _ in }, caller: who, writeLimiter: limiter) { return true }
            return false
        }
        for bad in [theirs.id, pane.id, "no-such-id"] { XCTAssertFalse(add(bad, caller), bad) }
        XCTAssertFalse(add(mine.id, .controller))
        XCTAssertEqual(store.todos.count, 3)
        XCTAssertTrue(add(mine.id, caller))
        let answer = try XCTUnwrap(store.todos.first { $0.replyTo != nil })
        XCTAssertEqual(answer.replyTo, mine.id)
        XCTAssertEqual(answer.appID, "0a1b2c3d")
        // Kept across a reload.
        let again = FloatTodoStore(file: file)
        XCTAssertEqual(again.todo(id: answer.id)?.replyTo, mine.id)
        XCTAssertEqual(FloatTodoTools.row(answer, live: [])["replyTo"] as? String, mine.id)
    }

    // MARK: Input tidying and fixing a to-do's text

    private func reply(_ result: Result<String, FloatBrowserControl.ControlError>) throws -> [String: Any] {
        try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(try result.get().utf8))) as? [String: Any])
    }

    func testInternetAppsEmptyTitleComesFromTheDetailAndALongOneIsCut() throws {
        let store = FloatTodoStore(file: root().appendingPathComponent("todos.json"))
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let app = FloatTodoTools.Caller.app(id: "0a1b2c3d", name: "helper", internet: true, ownTodosOnly: true)
        let add = { (args: [String: Any]) in
            FloatTodoTools.add(args, store: store, live: [], now: now, recorder: { _, _, _, _ in }, caller: app,
                               writeLimiter: FloatTodoAppWriteLimiter())
        }

        let filled = try reply(add(["title": "  ", "detail": "\n## 1. **Book** the [room](https://example.com/x) `today`\nsecond line"]))
        XCTAssertEqual(filled["warning"] as? String, "title 비어서 detail 첫 줄로 채움")
        XCTAssertEqual(store.todos.first?.title, "Book the room today")
        let long = String(repeating: "가", count: 120)
        _ = try add(["detail": long])
        XCTAssertEqual(store.todos.first?.title.count, FloatTodoInput.derivedTitleLimit)

        let cut = try reply(add(["title": String(repeating: "나", count: 250)]))
        XCTAssertEqual(cut["warning"] as? String, "title 이 길어서 200자 안으로 잘라 받음")
        XCTAssertEqual(store.todos.first?.title.count, FloatTodoRules.maxTitle)

        // Nothing to take a title from: still refused, and the controller's empty title is refused as before.
        if case .success = add(["title": "", "detail": "  \n---\n"]) { XCTFail("no title and no text in the detail") }
        if case .success = FloatTodoTools.add(["title": "", "detail": "x"], store: store, live: [], now: now,
                                              recorder: { _, _, _, _ in }) { XCTFail("controller's empty title") }
        if case .success = FloatTodoTools.add(["title": String(repeating: "x", count: 201)], store: store, live: [], now: now,
                                              recorder: { _, _, _, _ in }) { XCTFail("controller's long title") }
    }

    func testControllerFixesTitleAndDetailAndTheOldTextStaysNowhere() throws {
        let file = root().appendingPathComponent("todos.json")
        let store = FloatTodoStore(file: file)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let app = FloatTodoTools.Caller.app(id: "0a1b2c3d", name: "helper", internet: true, ownTodosOnly: true)
        let oldTitle = "call Fakename Person"
        let oldDetail = "number 000-0000-0000 (fake)"
        _ = try FloatTodoTools.add(["title": oldTitle, "detail": oldDetail], store: store, live: [], now: now,
                                   recorder: { _, _, _, _ in }, caller: app, writeLimiter: FloatTodoAppWriteLimiter()).get()
        let id = try XCTUnwrap(store.todos.first?.id)

        // An app may not fix text, not even its own to-do's.
        if case .success = FloatTodoTools.update(["id": id, "title": "x"], store: store, live: [], now: now, caller: app) {
            XCTFail("an app fixed a title")
        }
        if case .success = FloatTodoTools.update(["id": id, "detail": "x"], store: store, live: [],
                                                 now: now, caller: .app(id: "0a1b2c3d", name: "helper")) {
            XCTFail("a local app fixed a detail")
        }
        if case .success = FloatTodoTools.update(["id": id, "title": " "], store: store, live: [], now: now) {
            XCTFail("empty title")
        }

        let fixed = try reply(FloatTodoTools.update(["id": id, "title": "call a contact", "detail": "number removed"],
                                                    store: store, live: [], now: now.addingTimeInterval(5)))
        XCTAssertEqual((fixed["todo"] as? [String: Any])?["detail"] as? String, "number removed")
        let todo = try XCTUnwrap(store.todo(id: id))
        XCTAssertEqual(todo.title, "call a contact")
        XCTAssertEqual(todo.detail, "number removed")
        let changes = todo.history.filter { $0.field == "title" || $0.field == "detail" }
        XCTAssertEqual(changes.count, 2)
        XCTAssertTrue(changes.allSatisfy { $0.from == nil && $0.to == nil })

        // Neither the saved list nor a reloaded one holds the old text anywhere.
        let saved = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        for old in ["Fakename", "000-0000-0000"] {
            XCTAssertFalse(saved.contains(old), old)
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(FloatTodoStore(file: file).todos), as: UTF8.self).contains(old), old)
        }
        // The event for the change carries no text.
        var fields: [String: Any] = [:]
        let before = try XCTUnwrap(store.todo(id: id))
        var after = FloatTodoRules.setTitle(before, to: "another title", by: .controller, now: now)
        after = FloatTodoRules.setDetail(after, to: "another detail", by: .controller, now: now)
        FloatTodoTools.recordEvents(old: before, new: after, by: .controller, live: [], now: now) { _, _, f, _ in fields = f }
        XCTAssertFalse(fields.values.contains { ($0 as? String).map { $0.contains("call a contact") || $0.contains("number removed") } ?? false })
    }

    func testInternetAppsTimeZoneNamesAndOffsetsBecomeKST() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        // A time with its zone moves to KST.
        XCTAssertEqual(FloatTodoInput.kst("call 15:00 UTC+5:30", now: now), "call 18:30 KST")
        XCTAssertEqual(FloatTodoInput.kst("call 23:30 GMT+05:30", now: now), "call 03:00 KST (+1일)")
        XCTAssertEqual(FloatTodoInput.kst("call 08:00 (UTC+11)", now: now), "call 06:00 KST")
        XCTAssertEqual(FloatTodoInput.kst("call 03:15 UTC−5", now: now), "call 17:15 KST")
        XCTAssertEqual(FloatTodoInput.kst("call 07:00 UTC+14", now: now), "call 02:00 KST")
        XCTAssertEqual(FloatTodoInput.kst("call 01:00 UTC+12", now: now), "call 22:00 KST (-1일)")
        // An IANA name the system knows: its offset (Etc/GMT-5 is UTC+5).
        XCTAssertEqual(FloatTodoInput.kst("call 15:00 Etc/GMT-5", now: now), "call 19:00 KST")
        // An ISO time with an offset: the same instant in KST.
        XCTAssertEqual(FloatTodoInput.kst("due 2026-12-10T15:00+05:30", now: now), "due 2026-12-10T18:30 KST")
        XCTAssertEqual(FloatTodoInput.kst("due 2030-12-31T23:04:05-01:00", now: now), "due 2031-01-01T09:04:05 KST")
        // A range with a zone after it: both ends move.
        XCTAssertEqual(FloatTodoInput.kst("meet 10:00-11:30 UTC+11", now: now), "meet 08:00-09:30 KST")
        XCTAssertEqual(FloatTodoInput.kst("meet 22:00-23:30 UTC+5", now: now), "meet 02:00-03:30 KST (+1일)")
        XCTAssertEqual(FloatTodoInput.kst("meet 19:30-21:00 UTC+5", now: now), "meet 23:30-01:00 KST (+1일)")
        // A known zone with no time before it: the word only.
        XCTAssertEqual(FloatTodoInput.kst("in Etc/GMT+5 and UTC −9:30", now: now), "in KST and KST")
        XCTAssertEqual(FloatTodoInput.kst("based in GMT-3", now: now), "based in KST")
        // An unknown zone or an offset out of range: time and word stay as written.
        for text in ["15:00 UTC+15", "15:00 America/Nowhere", "UTC+99", "based in Asia/Faketown",
                     "meet 15:00 Pacific/Nowhere_Town"] {
            XCTAssertEqual(FloatTodoInput.kst(text, now: now), text)
        }
        // A date, a space and a time range is not an ISO offset.
        for text in ["2026-12-10 10:00-12:00 회의", "2026-12-10 10:00-11:30 회의"] {
            XCTAssertEqual(FloatTodoInput.kst(text, now: now), text)
        }
        // Digits glued to a letter, a dot or a colon are not a time.
        XCTAssertEqual(FloatTodoInput.kst("v2:10 UTC+11", now: now), "v2:10 KST")
        // Not time zones: ranges, plain words, paths.
        for text in ["10:00-11:30", "and/or", "Europe trip", "docs/Asia.md", "UTC", "2030-01-02 10:00"] {
            XCTAssertEqual(FloatTodoInput.kst(text), text)
        }

        let store = FloatTodoStore(file: root().appendingPathComponent("todos.json"))
        let app = FloatTodoTools.Caller.app(id: "0a1b2c3d", name: "helper", internet: true, ownTodosOnly: true)
        _ = try FloatTodoTools.add(["title": "call at 09:00 Asia/Faketown", "detail": "starts UTC-03:00"], store: store, live: [], now: now,
                                   recorder: { _, _, _, _ in }, caller: app, writeLimiter: FloatTodoAppWriteLimiter()).get()
        let todo = try XCTUnwrap(store.todos.first)
        XCTAssertEqual(todo.title, "call at 09:00 Asia/Faketown")
        XCTAssertTrue(todo.detail.hasSuffix("starts KST"))
        // The controller's own text is left as written.
        _ = try FloatTodoTools.add(["title": "log in UTC+11"], store: store, live: [], now: now, recorder: { _, _, _, _ in }).get()
        XCTAssertEqual(store.todos.first?.title, "log in UTC+11")
    }
}
