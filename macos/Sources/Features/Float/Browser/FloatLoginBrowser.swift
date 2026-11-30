import AppKit
import CryptoKit
import WebKit

/// Which login window. Only the claude.ai sign-in (the profile's store) is used.
enum FloatLoginBrowserRole {
    case claude
}

/// Web data stores for login windows. Each non-default profile gets
/// its own persistent store, so claude.ai sessions of different accounts never
/// share a cookie jar. The default profile keeps the default store (the same
/// one the pane browsers use).
enum FloatLoginStores {
    static func store(for profile: FloatProfile) -> WKWebsiteDataStore {
        if profile.isDefault { return .default() }
        if #available(macOS 14.0, *) {
            return WKWebsiteDataStore(forIdentifier: identifier(for: profile))
        }
        // Older macOS has no named stores: an isolated, non-persistent one still never mixes accounts.
        return .nonPersistent()
    }

    /// Stable UUID per profile (name-based, version 5 layout) so the store survives restarts.
    static func identifier(for profile: FloatProfile) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("do.float.term.login.\(profile.id)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

protocol FloatLoginBrowserDelegate: AnyObject {
    func loginBrowser(_ browser: FloatLoginBrowser, didFinish url: URL?)
    func loginBrowserWindowClosed(_ browser: FloatLoginBrowser)
    /// A navigation the window allowed, seen before it loads (redirect targets included).
    func loginBrowser(_ browser: FloatLoginBrowser, willNavigateTo url: URL)
}

extension FloatLoginBrowserDelegate {
    func loginBrowser(_ browser: FloatLoginBrowser, willNavigateTo url: URL) {}
}

/// A small window with its own web view for the automatic re-login.
/// Only https pages (and the CLI's localhost callback) load here.
final class FloatLoginBrowser: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    let role: FloatLoginBrowserRole
    let webView: WKWebView
    weak var delegate: FloatLoginBrowserDelegate?
    private let window: NSWindow

    init(role: FloatLoginBrowserRole, title: String, store: WKWebsiteDataStore) {
        self.role = role
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let frame = NSRect(x: 0, y: 0, width: 980, height: 720)
        webView = WKWebView(frame: frame, configuration: config)
        webView.customUserAgent = FloatBrowserStore.safariUserAgent
        // FloatEditingWindow routes ⌘C/⌘V/⌘X/⌘A/⌘Z into the page: the Edit menu has no key equivalents.
        window = FloatEditingWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                    backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.center()
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        window.delegate = self
    }

    /// Activates FloatTerm first, so the window becomes key and keystrokes (paste included) reach the page.
    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func load(_ url: URL) {
        webView.load(URLRequest(url: url))
    }

    func evaluate(_ script: String, completion: @escaping (String?) -> Void) {
        webView.evaluateJavaScript(script) { result, _ in
            completion(result as? String)
        }
    }

    /// Closes the window without reporting back to the delegate.
    func close() {
        delegate = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        window.delegate = nil
        window.close()
    }

    static func isAllowedNavigation(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https":
            return true
        case "http":
            // The CLI's OAuth callback is a plain http server on loopback.
            let host = url.host?.lowercased() ?? ""
            return host == "localhost" || host == "127.0.0.1"
        case "about":
            return url.absoluteString == "about:blank"
        default:
            return false
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let allowed = navigationAction.request.url.map(Self.isAllowedNavigation) ?? false
        if allowed, let url = navigationAction.request.url {
            delegate?.loginBrowser(self, willNavigateTo: url)
        }
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        delegate?.loginBrowser(self, didFinish: webView.url)
    }

    // MARK: WKUIDelegate

    /// Sign-in popups (e.g. "Continue with Google") load in this window instead.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, Self.isAllowedNavigation(url) {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        let delegate = self.delegate
        self.delegate = nil
        delegate?.loginBrowserWindowClosed(self)
    }
}

/// Page scripts for login windows. Each one only reads the page or clicks exactly
/// one expected control.
enum FloatLoginScripts {
    /// "challenge" while a bot/human check is shown, "authorize" on the OAuth consent page,
    /// "email" on a login page with an email box, else "other". Reads only.
    static let probe = """
    (() => {
      if (\(FloatChallenge.pageCheckScript)) return 'challenge';
      if (location.pathname.includes('/oauth/authorize')) return 'authorize';
      if (document.querySelector('input[type=email], input[name=email], input[autocomplete=email]')) return 'email';
      return 'other';
    })()
    """

    /// Clicks the consent button when exactly one matches. Returns "clicked", "none" or "ambiguous".
    static let clickAuthorize = clickAuthorizeScript(guardPath: nil)

    /// Same click. With `guardPath` (scheme://host/path of the page we checked), it first returns "moved"
    /// when location no longer is that page.
    static func clickAuthorizeScript(guardPath: String?) -> String {
        let guardLine = guardPath.map { "if (location.origin && location.origin + location.pathname !== \(jsString(originAndPath($0)))) return 'moved';" } ?? ""
        return """
    (() => {
      \(guardLine)
      const words = ['승인', '허용', 'Authorize', 'Allow', 'Approve'];
      const buttons = Array.from(document.querySelectorAll('button')).filter((b) => words.includes((b.textContent || '').trim()));
      if (buttons.length === 0) return 'none';
      if (buttons.length > 1) return 'ambiguous';
      buttons[0].click();
      return 'clicked';
    })()
    """
    }

    /// "scheme://host/path" as location.origin + location.pathname spells it.
    static func originAndPath(_ url: String) -> String {
        guard let parts = URLComponents(string: url) else { return url }
        return "\(parts.scheme ?? "https")://\(parts.host ?? "")\(parts.path)"
    }

    /// A red banner across the top of the login page. Text only: it never clicks or changes the page.
    static func accountBanner(message: String) -> String {
        """
        (() => {
          if (document.getElementById('float-account-banner')) return 'shown';
          const box = document.createElement('div');
          box.id = 'float-account-banner';
          box.setAttribute('role', 'alert');
          box.style.cssText = 'position:fixed;top:0;left:0;right:0;z-index:2147483647;padding:20px 16px;background:#b00020;color:#fff;font:700 18px/1.5 -apple-system,BlinkMacSystemFont,sans-serif;text-align:center;';
          box.textContent = \(jsString(message));
          document.documentElement.appendChild(box);
          return 'shown';
        })()
        """
    }

    /// A string as a JavaScript literal.
    static func jsString(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }
}
