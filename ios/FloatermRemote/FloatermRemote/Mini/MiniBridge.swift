import Foundation
import WebKit

/// Dashboard 「미니앱」: bundled pages shown full screen, served at `floaterm-mini://<app>/...` (never file:// or the
/// web). Each page asks the app for data through `window.__floatHost.get(name, args)`; the app checks the name and
/// arguments, then makes the signed read itself. The page never sees the client, keys or the Mac's address.
/// Only one read exists: `GET /v1/mini/accounts`. No writes.
enum MiniApp: String, CaseIterable, Identifiable {
    case accounts

    var id: String { rawValue }

    /// Shown in the 대시보드 「미니앱」 section and as the screen title.
    var title: String {
        switch self {
        case .accounts: "계정 한도"
        }
    }

    var systemImage: String {
        switch self {
        case .accounts: "gauge.with.dots.needle.33percent"
        }
    }

    /// `floaterm-mini://<app>/index.html`.
    var indexURL: URL { URL(string: "\(MiniScheme.scheme)://\(rawValue)/index.html")! }

    /// The one bridge name this app's page may ask for.
    var bridgeName: String { rawValue }
}

/// One checked `get(name, args)` from a page.
enum MiniRequest: Equatable {
    case accounts

    var name: String {
        switch self {
        case .accounts: "accounts"
        }
    }
}

enum MiniBridge {
    /// `window.webkit.messageHandlers.<handlerName>` (reply handler, page content world).
    static let handlerName = "floatHost"
    /// The whole bridge: these names, nothing else (no chat, pane, command or write route).
    static let allowedNames: Set<String> = ["accounts"]

    /// Injected at document start in the page world: `window.__floatHost = { version: 1, get(name, args) }`.
    /// The handler is captured once, so later changes to `window.webkit` by the page do not redirect it.
    static let userScriptSource = """
    (() => {
      'use strict';
      const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(handlerName);
      if (!handler) { return; }
      const host = Object.freeze({
        version: 1,
        get: (name, args) => handler.postMessage(args === undefined ? { op: 'get', name: name } : { op: 'get', name: name, args: args }),
      });
      Object.defineProperty(window, '__floatHost', { value: host, writable: false, configurable: false, enumerable: false });
    })();
    """

    /// Body of a script message: `{ op: "get", name, args? }`, exactly. accounts takes no args (or `{}`). Anything
    /// else is `.invalid` and never reaches the Mac.
    static func parseMessage(_ body: Any) -> Result<MiniRequest, OfficeBridgeError> {
        guard let object = body as? [String: Any], object["op"] as? String == "get",
              Set(object.keys).isSubset(of: ["op", "name", "args"]),
              let name = object["name"] as? String, allowedNames.contains(name) else { return .failure(.invalid) }
        let args: [String: Any]
        if let raw = object["args"] {
            guard let dictionary = raw as? [String: Any] else { return .failure(.invalid) }
            args = dictionary
        } else {
            args = [:]
        }
        switch name {
        case "accounts":
            return args.isEmpty ? .success(.accounts) : .failure(.invalid)
        default:
            return .failure(.invalid)
        }
    }

    /// The signed read for a checked request: always GET, everyday key, no body.
    static func httpRequest(_ request: MiniRequest) -> OfficeHTTPRequest {
        switch request {
        case .accounts: OfficeHTTPRequest(method: "GET", path: "/v1/mini/accounts", body: nil, write: false)
        }
    }

    /// Messages are taken only from the main frame showing this app's own pages.
    static func acceptsSender(app: MiniApp, isMainFrame: Bool, url: URL?) -> Bool {
        isMainFrame && MiniScheme.isPageURL(url, app: app)
    }
}

/// `floaterm-mini://<app>/...`, with `<app>` one of `MiniApp`.
enum MiniScheme {
    static let scheme = "floaterm-mini"

    /// true only for `floaterm-mini://<app>/...` of this app (no port, no user info).
    static func isPageURL(_ url: URL?, app: MiniApp) -> Bool {
        guard let url, url.scheme?.lowercased() == scheme, url.host == app.rawValue else { return false }
        return url.port == nil && url.user == nil && url.password == nil
    }
}

/// Only the app's own `floaterm-mini://<app>/...` loads, and only in the main frame; everything else (file://, web,
/// other schemes, other mini apps, subframes, new windows) is cancelled.
enum MiniNavigationPolicy {
    static func decide(url: URL?, isMainFrame: Bool, app: MiniApp) -> OfficeNavigationDecision {
        isMainFrame && MiniScheme.isPageURL(url, app: app) ? .allow : .cancel
    }
}

/// Maps `floaterm-mini://<app>/<path>` to a file in `<root>/<app>/`, with the office handler's path rules
/// (no `..`, no symlinks out, known types only). Other schemes and hosts are `.notFound`.
enum MiniSchemeResolver {
    static func resolve(_ url: URL, root: URL) -> OfficeSchemeResponse {
        guard let host = url.host, let app = MiniApp(rawValue: host), MiniScheme.isPageURL(url, app: app) else { return .notFound }
        return OfficeSchemeResolver.resolvePath(of: url, in: root.appendingPathComponent(app.rawValue, isDirectory: true))
    }
}

/// Serves the bundled `mini/` folder for `floaterm-mini://` (200 with Content-Type, or 404). Local files only.
final class MiniSchemeHandler: NSObject, WKURLSchemeHandler {
    let root: URL

    init(root: URL) {
        self.root = root
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let request = urlSchemeTask.request
        guard let url = request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let method = request.httpMethod ?? "GET"
        OfficeSchemeHandler.answer(urlSchemeTask, url: url, resolved: method == "GET" ? MiniSchemeResolver.resolve(url, root: root) : .notFound)
    }

    /// Answers are sent synchronously in `start`, so there is nothing to stop.
    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
}

/// The bundled pages (folder reference `mini/` at the bundle root, one subfolder per app).
enum MiniPages {
    static let folderName = "mini"
    static func folderURL(in bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: folderName, withExtension: nil)
    }
}

/// WKWebView setup: `floaterm-mini` scheme handler, non-persistent store, no automatic windows, no link previews,
/// bridge script at document start in the main frame only.
@MainActor
enum MiniWebViewFactory {
    static func configuration(replyHandler: (any WKScriptMessageHandlerWithReply)?, root: URL) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.setURLSchemeHandler(MiniSchemeHandler(root: root), forURLScheme: MiniScheme.scheme)
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: MiniBridge.userScriptSource, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: .page))
        if let replyHandler {
            controller.addScriptMessageHandler(replyHandler, contentWorld: .page, name: MiniBridge.handlerName)
        }
        config.userContentController = controller
        return config
    }

    static func webView(configuration: WKWebViewConfiguration) -> WKWebView {
        let webView = OfficeZoomLockedWebView(frame: .zero, configuration: configuration)
        webView.allowsLinkPreview = false
        webView.allowsBackForwardNavigationGestures = false
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.scrollView.delegate = OfficeZoomLock.shared
        OfficeZoomLock.lock(webView.scrollView)
        return webView
    }
}

/// Bridge logic without WebKit: sender check → parse → the app's own name → signed GET → reply
/// (`{ ok: true, data }` or `{ ok: false, error }`, codes only).
@MainActor
final class MiniBridgeHandler {
    let app: MiniApp
    let fetch: (MiniRequest) async throws -> [String: Any]

    init(app: MiniApp, fetch: @escaping (MiniRequest) async throws -> [String: Any]) {
        self.app = app
        self.fetch = fetch
    }

    func handle(_ body: Any, isMainFrame: Bool, frameURL: URL?) async -> [String: Any] {
        guard MiniBridge.acceptsSender(app: app, isMainFrame: isMainFrame, url: frameURL) else {
            return OfficeBridge.officeReply(.failure(.denied))
        }
        switch MiniBridge.parseMessage(body) {
        case .failure(let error):
            return OfficeBridge.officeReply(.failure(error))
        case .success(let request):
            guard request.name == app.bridgeName else { return OfficeBridge.officeReply(.failure(.invalid)) }
            do {
                return OfficeBridge.officeReply(.success(try await fetch(request)))
            } catch {
                return OfficeBridge.officeReply(.failure(OfficeBridge.officeError(error)))
            }
        }
    }
}

/// The WebKit end of the bridge: hands each message with its frame to `MiniBridgeHandler` and replies.
final class MiniScriptHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var bridge: MiniBridgeHandler?

    init(bridge: MiniBridgeHandler) {
        self.bridge = bridge
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let body = message.body
        let isMainFrame = message.frameInfo.isMainFrame
        let frameURL = message.frameInfo.request.url
        Task { @MainActor [weak self] in
            guard let bridge = self?.bridge else {
                replyHandler(OfficeBridge.officeReply(.failure(.denied)), nil)
                return
            }
            replyHandler(await bridge.handle(body, isMainFrame: isMainFrame, frameURL: frameURL), nil)
        }
    }
}

/// Applies `MiniNavigationPolicy` for one app and refuses every new window.
final class MiniNavigator: NSObject, WKNavigationDelegate, WKUIDelegate {
    let app: MiniApp

    init(app: MiniApp) {
        self.app = app
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? false
        let decision = MiniNavigationPolicy.decide(url: navigationAction.request.url, isMainFrame: isMainFrame, app: app)
        decisionHandler(decision == .allow ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil
    }
}

extension RemoteClient {
    /// One signed mini read (everyday key), as the Mac sent it.
    func mini(_ request: MiniRequest) async throws -> [String: Any] {
        let http = MiniBridge.httpRequest(request)
        return try await self.request(http.method, http.path, json: http.body, write: http.write)
    }
}
