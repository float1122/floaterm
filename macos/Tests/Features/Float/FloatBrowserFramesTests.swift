import Foundation
import Testing
import WebKit
@testable import Ghostty

/// Serves floattest://top/ (a page with a cross-origin sign-in iframe) and
/// floattest://login/frame, so the two documents have different origins.
private final class FakeSites: NSObject, WKURLSchemeHandler {
    static let top = """
    <!doctype html><html><body>
    <input id="search" placeholder="top field">
    <iframe id="signin" src="floattest://login/frame" style="width:400px;height:200px"></iframe>
    </body></html>
    """
    static let frame = """
    <!doctype html><html><body>
    <input id="acct" type="text" placeholder="Apple ID">
    <input id="pw" type="password">
    <button id="go" onclick="window.pressed = (window.pressed || 0) + 1">Sign In</button>
    </body></html>
    """

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let url = task.request.url!
        let body = url.host == "login" ? Self.frame : Self.top
        task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: -1, textEncodingName: "utf-8"))
        task.didReceive(Data(body.utf8))
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct FloatBrowserFramesTests {
    typealias S = FloatBrowserControl.Scripts
    private let loginOrigin = "floattest://login"

    private func page(_ name: String) async throws -> (FloatBrowserModel, FloatBrowserSlot, FakeSites) {
        let sites = FakeSites()
        let config = FloatBrowserModel.makeConfiguration()
        config.setURLSchemeHandler(sites, forURLScheme: "floattest")
        let slot = FloatBrowserSlot(paneID: name)
        let model = FloatBrowserModel(paneID: name, slot: slot, owner: .claude, configuration: config)
        model.showsDialogs = false
        model.extraWebSchemes = ["floattest"]
        model.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        model.webView.load(URLRequest(url: URL(string: "floattest://top/")!))
        let before = FloatBrowserFrames.shared.reports
        for _ in 0..<100 where FloatBrowserFrames.shared.frame(in: model.webView, origin: loginOrigin) == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        if FloatBrowserFrames.shared.frame(in: model.webView, origin: loginOrigin) == nil {
            let channel = try? await model.webView.callAsyncJavaScript(
                "return typeof (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.floatFrame) + ' ' + document.querySelectorAll('iframe').length;",
                arguments: [:], in: nil, contentWorld: .defaultClient)
            Issue.record("""
            no frame report: url=\(model.webView.url?.absoluteString ?? "nil") reports=\(FloatBrowserFrames.shared.reports - before) \
            origins=\(FloatBrowserFrames.shared.origins(in: model.webView)) channel/iframes=\(String(describing: channel))
            """)
        }
        return (model, slot, sites)
    }

    private func run(_ model: FloatBrowserModel, _ body: String, _ args: [String: Any], frame: WKFrameInfo?) async -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        await withCheckedContinuation { continuation in
            FloatBrowserControl.evaluate(model.webView, body, args, frame: frame) {
                continuation.resume(returning: $0.map { .init(text: FloatTextCuts.finish($0.text), imagePath: $0.imagePath) })
            }
        }
    }

    private func close(_ model: FloatBrowserModel, _ slot: FloatBrowserSlot) {
        model.tearDown()
        withExtendedLifetime(slot) {}
    }

    @Test func framesReportTheirOriginAndToolsActInside() async throws {
        let (model, slot, sites) = try await page("frames-act")
        defer { close(model, slot); withExtendedLifetime(sites) {} }
        let frame = try #require(FloatBrowserFrames.shared.frame(in: model.webView, origin: loginOrigin))
        #expect(FloatBrowserFrames.shared.origins(in: model.webView) == [loginOrigin])
        #expect(FloatBrowserControl.state(model).contains("Frames: floattest://login"))
        // The top page cannot reach the other site's field; the frame can.
        guard case .failure = await run(model, S.locate + S.quiet + S.click, ["ref": "", "selector": "#go", "text": ""], frame: nil) else {
            Issue.record("top page reached a cross-origin field"); return
        }
        let snapshot = try await run(model, S.snapshot, ["maxChars": 2000, "maxElements": 300], frame: frame).get().text
        #expect(snapshot.contains("button \"Sign In\""))
        let clicked = try await run(model, S.locate + S.quiet + S.click, ["ref": "", "selector": "", "text": "Sign In"], frame: frame).get().text
        #expect(clicked.hasPrefix("clicked button"))
        let typed = try await run(model, S.locate + S.quiet + S.fill + S.type,
                                  ["ref": "", "selector": "#acct", "text": "", "typed": "me@example.com", "submit": false, "clear": true], frame: frame).get().text
        #expect(typed == "typed into input[text]")
    }

    @Test func aSecretGoesIntoTheFrameOfItsOriginOnly() async throws {
        let (model, slot, sites) = try await page("frames-secret")
        defer { close(model, slot); withExtendedLifetime(sites) {} }
        let frame = try #require(FloatBrowserFrames.shared.frame(in: model.webView, origin: loginOrigin))
        let body = S.locate + S.quiet + S.fill + S.fillSecret
        func args(_ selector: String, origin: String, inFrame: Bool) -> [String: Any] {
            ["ref": "", "selector": selector, "text": "", "secret": "dummy-pw-123", "origin": origin, "inFrame": inFrame]
        }
        // Wrong origin for this frame: nothing filled.
        if case .success = await run(model, body, args("#pw", origin: "floattest://top", inFrame: true), frame: frame) {
            Issue.record("filled a frame of another origin")
        }
        // Without the frame flag the script refuses a subframe even on the right origin.
        if case .success = await run(model, body, args("#pw", origin: loginOrigin, inFrame: false), frame: frame) {
            Issue.record("filled a subframe without inFrame")
        }
        let filled = try await run(model, body, args("#pw", origin: loginOrigin, inFrame: true), frame: frame).get().text
        #expect(filled == "password")
        // A filled text field in the frame now blocks screenshots like one on the page.
        _ = try await run(model, body, args("#acct", origin: loginOrigin, inFrame: true), frame: frame).get()
        FloatBrowserFrames.shared.noteFilled(in: model.webView, origin: loginOrigin)
        let guarded = await withCheckedContinuation { continuation in
            FloatBrowserControl.secretGuard(model.webView) { continuation.resume(returning: $0) }
        }
        #expect(guarded.onPage && guarded.visibleText)
    }

    @Test func aNamedFrameMustExist() async throws {
        let (model, slot, sites) = try await page("frames-missing")
        defer { close(model, slot); withExtendedLifetime(sites) {} }
        let ok = { (result: Result<WKFrameInfo?, FloatBrowserControl.ControlError>) -> Bool in
            if case .success = result { return true } else { return false }
        }
        #expect(!ok(FloatBrowserControl.frameTarget(model.webView, ["frame": "https://idmsa.apple.com"])))
        #expect((try? FloatBrowserControl.frameTarget(model.webView, [:]).get()) == .some(nil))
        #expect((try? FloatBrowserControl.frameTarget(model.webView, ["frame": loginOrigin]).get())??.securityOrigin.host == "login")
        // A new page forgets the old one's frames.
        model.webView.loadHTMLString("<p>moved</p>", baseURL: URL(string: "https://example.test/"))
        for _ in 0..<100 where !FloatBrowserFrames.shared.origins(in: model.webView).isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(FloatBrowserFrames.shared.origins(in: model.webView).isEmpty)
    }

    @Test func originsDropDefaultPorts() {
        #expect(FloatBrowserFrames.origin(scheme: "HTTPS", host: "IDMSA.apple.com", port: 443) == "https://idmsa.apple.com")
        #expect(FloatBrowserFrames.origin(scheme: "https", host: "a.test", port: 8443) == "https://a.test:8443")
        #expect(FloatBrowserFrames.key("https://idmsa.apple.com/") == "https://idmsa.apple.com")
        #expect(FloatBrowserFrames.key("floattest://login/") == "floattest://login")
    }
}
