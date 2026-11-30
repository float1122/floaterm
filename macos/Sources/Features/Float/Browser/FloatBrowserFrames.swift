import WebKit

/// Subframes of pane browsers by origin, so tools can act inside a cross-origin frame
/// (a sign-in form such as idmsa.apple.com in an iframe). Every frame runs a tiny
/// tools-world script that pings FloatTerm; WebKit attaches the frame info and its
/// security origin to the message, so a page can neither see the channel nor fake
/// an origin. Main thread only.
final class FloatBrowserFrames: NSObject, WKScriptMessageHandler {
    static let shared = FloatBrowserFrames()
    static let handlerName = "floatFrame"

    private var frames: [ObjectIdentifier: [String: WKFrameInfo]] = [:]
    /// Origins, per web view, of frames that hold a filled secret.
    private var filled: [ObjectIdentifier: Set<String>] = [:]

    /// Once per configuration (popups share their opener's controller).
    static func install(on controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: "window.webkit.messageHandlers.\(handlerName).postMessage(1);",
                                              injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .defaultClient))
        controller.add(shared, contentWorld: .defaultClient, name: handlerName)
    }

    static func uninstall(from controller: WKUserContentController) {
        controller.removeScriptMessageHandler(forName: handlerName, contentWorld: .defaultClient)
    }

    /// scheme://host[:port] of a frame, from WebKit's security origin (default ports dropped).
    static func origin(scheme: String, host: String, port: Int) -> String {
        let scheme = scheme.lowercased()
        let defaultPort = scheme == "https" ? 443 : (scheme == "http" ? 80 : 0)
        return "\(scheme)://\(host.lowercased())" + (port != 0 && port != defaultPort ? ":\(port)" : "")
    }

    static func origin(of frame: WKFrameInfo) -> String {
        origin(scheme: frame.securityOrigin.protocol, host: frame.securityOrigin.host, port: frame.securityOrigin.port)
    }

    /// The key a tool's `frame` argument names: a normalized web origin, else the text as given.
    static func key(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return FloatSecretSource.normalizedOrigin(trimmed) ?? trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// Reports received, main frames included (diagnostics).
    private(set) var reports = 0

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        reports += 1
        guard !message.frameInfo.isMainFrame, let view = message.webView else { return }
        frames[ObjectIdentifier(view), default: [:]][Self.origin(of: message.frameInfo)] = message.frameInfo
    }

    func frame(in view: WKWebView, origin: String) -> WKFrameInfo? {
        frames[ObjectIdentifier(view)]?[Self.key(origin)]
    }

    func origins(in view: WKWebView) -> [String] {
        (frames[ObjectIdentifier(view)] ?? [:]).keys.sorted()
    }

    func noteFilled(in view: WKWebView, origin: String) {
        filled[ObjectIdentifier(view), default: []].insert(Self.key(origin))
    }

    /// Frames that still exist and hold a filled secret.
    func filledFrames(in view: WKWebView) -> [WKFrameInfo] {
        (filled[ObjectIdentifier(view)] ?? []).compactMap { frame(in: view, origin: $0) }
    }

    /// The page moved or the view goes away: its frames are gone.
    func forget(_ view: WKWebView) {
        frames[ObjectIdentifier(view)] = nil
        filled[ObjectIdentifier(view)] = nil
    }
}
