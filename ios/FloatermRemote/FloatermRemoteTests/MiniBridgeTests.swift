import CryptoKit
import WebKit
import XCTest
@testable import FloatermRemote

/// Mini apps. Bundled pages at `floaterm-mini://<app>/...`, a bridge that answers exactly one signed GET
/// (`/v1/mini/accounts`) and nothing else.

/// (a) The bridge allowlist and the phone-side argument check.
final class MiniBridgeParseTests: XCTestCase {
    func testAllowlistIsExactlyAccounts() {
        XCTAssertEqual(MiniBridge.allowedNames, ["accounts"])
        XCTAssertEqual(Set(MiniApp.allCases.map(\.rawValue)), ["accounts"])
    }

    func testValidMessagesParse() {
        XCTAssertEqual(try? MiniBridge.parseMessage(["op": "get", "name": "accounts"]).get(), .accounts)
        XCTAssertEqual(try? MiniBridge.parseMessage(["op": "get", "name": "accounts", "args": [String: Any]()]).get(), .accounts)
    }

    func testEverythingElseIsInvalid() {
        let bodies: [(String, Any)] = [
            ("not an object", "accounts"),
            ("no op", ["name": "accounts"]),
            ("other op", ["op": "act", "name": "accounts"]),
            ("getOffice op", ["op": "getOffice"]),
            ("post op", ["op": "post", "name": "accounts"]),
            ("name missing", ["op": "get"]),
            ("name not a string", ["op": "get", "name": 1]),
            ("name upper", ["op": "get", "name": "Accounts"]),
            ("name padded", ["op": "get", "name": " accounts"]),
            ("extra top key", ["op": "get", "name": "accounts", "path": "/v1/chat"]),
            ("accounts with args", ["op": "get", "name": "accounts", "args": ["service": "x"]]),
            ("accounts args not an object", ["op": "get", "name": "accounts", "args": "x"]),
            ("stats is not a mini app", ["op": "get", "name": "stats"]),
            ("stats with a service", ["op": "get", "name": "stats", "args": ["service": "x"]]),
        ]
        for (name, body) in bodies {
            XCTAssertEqual(MiniBridge.parseMessage(body).failure, .invalid, name)
        }
    }

    func testChatPaneCommandAndWriteRoutesAreNeverReachable() {
        let names = ["chat", "chat_messages", "chat/messages", "panes", "pane_send", "panes/P1/send", "send", "prompt-answer",
                     "resume", "switch-account", "todos", "todo_add", "asks", "decisions", "office", "office_act", "act",
                     "settings", "devices", "push", "dashboard", "events", "ws", "avatar", "practice", "/v1/chat",
                     "/v1/mini/accounts", "mini/accounts", "accounts/../chat", "stats", "accounts?x=1", ""]
        for name in names {
            for args in [nil, [String: Any](), ["service": "x"]] as [[String: Any]?] {
                var body: [String: Any] = ["op": "get", "name": name]
                if let args { body["args"] = args }
                XCTAssertEqual(MiniBridge.parseMessage(body).failure, .invalid, "\(name) \(String(describing: args))")
            }
        }
    }

    func testEveryAllowedRequestIsAPlainSignedMiniGet() {
        let http = MiniBridge.httpRequest(.accounts)
        XCTAssertEqual(http.method, "GET")
        XCTAssertFalse(http.write, "everyday key, never Face ID")
        XCTAssertNil(http.body)
        XCTAssertEqual(http.path, "/v1/mini/accounts")
    }

    func testInjectedScriptOffersOnlyGet() {
        let source = MiniBridge.userScriptSource
        XCTAssertTrue(source.contains("__floatHost"))
        XCTAssertTrue(source.contains("get:"))
        XCTAssertTrue(source.contains("messageHandlers.\(MiniBridge.handlerName)"))
        for word in ["act", "getOffice", "post", "x-ft-", "token"] {
            XCTAssertFalse(source.contains(word + ":") || source.contains(word + "("), word)
        }
        XCTAssertFalse(source.lowercased().contains("token"))
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

/// (b) Navigation: only this app's own `floaterm-mini://<app>/...` in the main frame.
final class MiniNavigationPolicyTests: XCTestCase {
    func testOnlyTheAppsOwnPagesLoadInTheMainFrame() {
        let cases: [(String, URL?, Bool, OfficeNavigationDecision)] = [
            ("index", MiniApp.accounts.indexURL, true, .allow),
            ("script", URL(string: "floaterm-mini://accounts/app.js"), true, .allow),
            ("index with query", URL(string: "floaterm-mini://accounts/index.html?t=1"), true, .allow),
            ("index with fragment", URL(string: "floaterm-mini://accounts/index.html#x"), true, .allow),
            ("index in a subframe", MiniApp.accounts.indexURL, false, .cancel),
            ("other mini app", URL(string: "floaterm-mini://stats/index.html"), true, .cancel),
            ("unknown app", URL(string: "floaterm-mini://chat/index.html"), true, .cancel),
            ("no host", URL(string: "floaterm-mini:///index.html"), true, .cancel),
            ("port", URL(string: "floaterm-mini://accounts:8080/index.html"), true, .cancel),
            ("user info", URL(string: "floaterm-mini://user@accounts/index.html"), true, .cancel),
            ("office scheme", URL(string: "floaterm-office://walk/index.html"), true, .cancel),
            ("app scheme", URL(string: "floaterm://owner-request/1"), true, .cancel),
            ("file", URL(fileURLWithPath: "/etc/hosts"), true, .cancel),
            ("https", URL(string: "https://example.com/"), true, .cancel),
            ("https same host", URL(string: "https://accounts/index.html"), true, .cancel),
            ("http tailnet", URL(string: "http://100.64.0.1:47822/v1/mini/accounts"), true, .cancel),
            ("javascript", URL(string: "javascript:alert(1)"), true, .cancel),
            ("data", URL(string: "data:text/html,hi"), true, .cancel),
            ("blob", URL(string: "blob:floaterm-mini://accounts/1234"), true, .cancel),
            ("about blank", URL(string: "about:blank"), true, .cancel),
            ("tel", URL(string: "tel:123"), true, .cancel),
            ("nil", nil, true, .cancel),
        ]
        for (name, url, isMainFrame, expected) in cases {
            XCTAssertEqual(MiniNavigationPolicy.decide(url: url, isMainFrame: isMainFrame, app: .accounts), expected, name)
        }
        XCTAssertEqual(MiniApp.accounts.indexURL.absoluteString, "floaterm-mini://accounts/index.html")
    }
}

/// (c) The scheme handler's path resolution: the app only reaches its own folder.
final class MiniSchemeResolverTests: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("mini-scheme-\(UUID().uuidString)", isDirectory: true)
        for app in ["accounts", "other"] {
            try fm.createDirectory(at: root.appendingPathComponent(app), withIntermediateDirectories: true)
            for name in ["index.html", "app.js", "style.css"] {
                try Data("x".utf8).write(to: root.appendingPathComponent(app).appendingPathComponent(name))
            }
        }
        try Data("secret".utf8).write(to: root.appendingPathComponent("secret.js"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("accounts/link.js"), withDestinationURL: root.appendingPathComponent("secret.js"))
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testFilesInsideTheAppFolderAreServed() throws {
        let cases: [(String, String, String)] = [
            ("floaterm-mini://accounts/index.html", "accounts/index.html", "text/html"),
            ("floaterm-mini://accounts/app.js", "accounts/app.js", "text/javascript"),
            ("floaterm-mini://accounts/style.css", "accounts/style.css", "text/css"),
            ("floaterm-mini://accounts/index.html?t=1", "accounts/index.html", "text/html"),
        ]
        for (address, file, mime) in cases {
            let url = try XCTUnwrap(URL(string: address))
            guard case .file(let served, let type) = MiniSchemeResolver.resolve(url, root: root) else {
                XCTFail("\(address): not served")
                continue
            }
            XCTAssertEqual(type, mime, address)
            XCTAssertEqual(served.resolvingSymlinksInPath().path, root.appendingPathComponent(file).resolvingSymlinksInPath().path)
        }
    }

    func testEverythingElseIsNotFound() {
        let addresses = [
            "floaterm-mini://accounts/../other/index.html",
            "floaterm-mini://accounts/%2E%2E/other/index.html",
            "floaterm-mini://accounts/../secret.js",
            "floaterm-mini://accounts/link.js",
            "floaterm-mini://accounts/",
            "floaterm-mini://accounts",
            "floaterm-mini://accounts/missing.html",
            "floaterm-mini://other/index.html",
            "floaterm-mini://chat/index.html",
            "floaterm-mini:///accounts/index.html",
            "floaterm-mini://accounts:1/index.html",
            "floaterm-office://accounts/index.html",
            "https://accounts/index.html",
        ]
        for address in addresses {
            guard let url = URL(string: address) else { continue }
            XCTAssertEqual(MiniSchemeResolver.resolve(url, root: root), .notFound, address)
        }
    }
}

/// (d) Web view setup and the bundled pages.
@MainActor
final class MiniWebViewTests: XCTestCase {
    func testConfigurationIsLockedDown() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mini", isDirectory: true)
        let config = MiniWebViewFactory.configuration(replyHandler: nil, root: root)
        let handler = try XCTUnwrap(config.urlSchemeHandler(forURLScheme: MiniScheme.scheme) as? MiniSchemeHandler)
        XCTAssertEqual(handler.root, root)
        XCTAssertEqual(MiniScheme.scheme, "floaterm-mini")
        XCTAssertFalse(config.websiteDataStore.isPersistent)
        XCTAssertFalse(config.preferences.javaScriptCanOpenWindowsAutomatically)
        let script = try XCTUnwrap(config.userContentController.userScripts.first)
        XCTAssertEqual(config.userContentController.userScripts.count, 1)
        XCTAssertTrue(script.isForMainFrameOnly)
        XCTAssertEqual(script.injectionTime, .atDocumentStart)
        XCTAssertEqual(script.source, MiniBridge.userScriptSource)
        XCTAssertNil(config.urlSchemeHandler(forURLScheme: OfficeScheme.scheme), "the office scheme is not served here")
        let webView = MiniWebViewFactory.webView(configuration: config)
        XCTAssertFalse(webView.allowsLinkPreview)
        XCTAssertFalse(webView.allowsBackForwardNavigationGestures)
    }

    /// Every bundled page carries the CSP; no file names a remote resource.
    func testEveryBundledPageCarriesTheCSPAndLoadsNothingRemote() throws {
        let bundle = Bundle(for: MiniBridgeHandler.self)
        let root = try XCTUnwrap(MiniPages.folderURL(in: bundle))
        XCTAssertEqual(root.lastPathComponent, "mini")
        let csp = #"<meta http-equiv="Content-Security-Policy" content="default-src 'self' floaterm-mini:">"#
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL])
        let pages = files.filter { $0.pathExtension == "html" }
        XCTAssertGreaterThanOrEqual(pages.count, MiniApp.allCases.count)
        for page in pages {
            let text = try String(contentsOf: page, encoding: .utf8)
            XCTAssertTrue(text.contains(csp), page.lastPathComponent)
        }
        for file in files where ["html", "js", "css"].contains(file.pathExtension) {
            let text = try String(contentsOf: file, encoding: .utf8)
            for remote in ["http://", "https://", "@import", "fetch(", "XMLHttpRequest", "WebSocket", "<iframe", "window.open"] {
                XCTAssertFalse(text.contains(remote), "\(file.lastPathComponent): \(remote)")
            }
        }
        for app in MiniApp.allCases {
            guard case .file(_, let type) = MiniSchemeResolver.resolve(app.indexURL, root: root) else {
                XCTFail("\(app.rawValue): index.html not bundled")
                continue
            }
            XCTAssertEqual(type, "text/html")
        }
    }
}

/// (e) The bridge handler: sender check → parse → per-app name → signed GET → reply.
@MainActor
final class MiniBridgeHandlerTests: XCTestCase {
    final class Calls {
        var requests: [MiniRequest] = []
    }

    func handler(_ app: MiniApp, calls: Calls, answer: Result<[String: Any], Error> = .success(["ok": 1])) -> MiniBridgeHandler {
        MiniBridgeHandler(app: app) { request in
            calls.requests.append(request)
            return try answer.get()
        }
    }

    func testAccountsPageGetsItsData() async {
        let calls = Calls()
        let reply = await handler(.accounts, calls: calls).handle(["op": "get", "name": "accounts"], isMainFrame: true,
                                                                   frameURL: MiniApp.accounts.indexURL)
        XCTAssertEqual(reply as NSDictionary, ["ok": true, "data": ["ok": 1]] as NSDictionary)
        XCTAssertEqual(calls.requests, [.accounts])
    }

    func testOnlyTheAppsMainFrameIsHeard() async {
        let calls = Calls()
        let bridge = handler(.accounts, calls: calls)
        let senders: [(Bool, URL?)] = [
            (false, MiniApp.accounts.indexURL),
            (true, URL(string: "floaterm-mini://stats/index.html")),
            (true, URL(string: "https://example.com/")),
            (true, URL(string: "floaterm-office://walk/index.html")),
            (true, nil),
        ]
        for (isMainFrame, url) in senders {
            let reply = await bridge.handle(["op": "get", "name": "accounts"], isMainFrame: isMainFrame, frameURL: url)
            XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": "denied"] as NSDictionary, "\(isMainFrame) \(String(describing: url))")
        }
        XCTAssertTrue(calls.requests.isEmpty)
    }

    func testInvalidMessagesNeverReachTheMac() async {
        let calls = Calls()
        let bridge = handler(.accounts, calls: calls)
        for body in [["op": "get", "name": "stats", "args": ["service": "x"]], ["op": "get", "name": "chat"],
                     ["op": "get", "name": "accounts", "args": ["service": "x"]], ["op": "act", "kind": "order"]] as [[String: Any]] {
            let reply = await bridge.handle(body, isMainFrame: true, frameURL: MiniApp.accounts.indexURL)
            XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": "invalid"] as NSDictionary)
        }
        XCTAssertTrue(calls.requests.isEmpty)
    }

    func testFailuresReachThePageAsCodesOnly() async {
        let cases: [(Error, String)] = [
            (RemoteClientError.notPaired, "offline"),
            (RemoteClientError.server(status: 403, code: "denied"), "denied"),
            (RemoteClientError.server(status: 413, code: "too_large"), "too_large"),
            (RemoteClientError.server(status: 400, code: "bad_request"), "failed"),
            (URLError(.badServerResponse), "failed"),
        ]
        for (error, code) in cases {
            let reply = await handler(.accounts, calls: Calls(), answer: .failure(error))
                .handle(["op": "get", "name": "accounts"], isMainFrame: true, frameURL: MiniApp.accounts.indexURL)
            XCTAssertEqual(reply as NSDictionary, ["ok": false, "error": code] as NSDictionary, code)
        }
    }
}

/// (f) Over the paired, signed channel; nothing goes out while the app is locked.
final class MiniClientTests: XCTestCase {
    let sign = P256.Signing.PrivateKey()
    let session = RemoteClient.Session(id: "00112233445566778899aabbccddeeff",
                                       keys: RemoteProtocol.SessionKeys(c2m: SymmetricKey(size: .bits256), m2c: SymmetricKey(size: .bits256),
                                                                        confirm: Data()))

    func client(answer: String, sent: @escaping (RemoteCommandTests.SentRequest) -> Void) -> RemoteClient {
        let keys = RemoteKeyStore.Keys(sign: SoftwareSigner(key: sign), bio: SoftwareSigner(key: P256.Signing.PrivateKey()),
                                       kx: Curve25519.KeyAgreement.PrivateKey())
        let mac = PairedMac(host: "mac.example-tailnet.ts.net", port: 47822, name: "Work Mac", device: keys.device, macKx: "",
                            expiresAt: "2027-03-01T00:00:00Z")
        let client = RemoteClient(mac: mac, keys: keys)
        client.session = session
        let m2c = session.keys.m2c, id = session.id
        client.transport = { _, _, bytes in
            let request = try XCTUnwrap(RemoteCommandTests.parse(bytes))
            sent(request)
            let seq = try XCTUnwrap(UInt64(request.headers["x-ft-seq"] ?? ""))
            let sealed = try XCTUnwrap(RemoteProtocol.seal(Data(answer.utf8), key: m2c, direction: .m2c, channel: .http, session: id, seq: seq))
            return RemoteHTTPResponse(status: 200, headers: ["content-type": "application/octet-stream", "x-ft-seq": String(seq)], body: sealed)
        }
        return client
    }

    func testReadsAreSignedWithTheEverydayKey() async throws {
        var captured: [RemoteCommandTests.SentRequest] = []
        let client = client(answer: #"{"accounts":[]}"#) { captured.append($0) }
        let accounts = try await client.mini(.accounts)
        XCTAssertEqual(accounts as NSDictionary, ["accounts": []] as NSDictionary)
        XCTAssertEqual(captured.map(\.line), ["GET /v1/mini/accounts HTTP/1.1"])
        XCTAssertEqual(captured.map { $0.headers["x-ft-key"] }, ["n"])
        XCTAssertTrue(captured.allSatisfy { $0.body.isEmpty })
    }

    @MainActor
    func testLockedAppNeverReachesTheClient() async {
        var sent = 0
        let client = client(answer: #"{"accounts":[]}"#) { _ in sent += 1 }
        let model = AppModel(arguments: UserDefaults(suiteName: "mini-model-\(UUID().uuidString)")!, client: client)
        model.link = .connected
        model.locked = true
        do {
            _ = try await model.miniFetch(.accounts)
            XCTFail("locked: nothing read")
        } catch {
            XCTAssertEqual(OfficeBridge.officeError(error), .offline)
        }
        XCTAssertEqual(sent, 0)
    }
}
