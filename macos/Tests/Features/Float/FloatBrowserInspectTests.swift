import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

/// A pane browser model on a vendor-console style page (no window).
@MainActor
private final class InspectPage {
    let slot: FloatBrowserSlot
    let model: FloatBrowserModel

    static let html = """
    <!doctype html><html><body style="margin:0">
    <div id="login" class="btn primary extra" style="position:absolute;left:100px;top:50px;width:160px;height:40px;cursor:pointer"><span>로그인 하기</span></div>
    <input id="email" placeholder="이메일" value="kept-out@example.test" style="position:absolute;left:100px;top:120px">
    <input id="pw" type="password" value="page-pw-999" style="position:absolute;left:100px;top:160px">
    <button id="under" style="position:absolute;left:400px;top:50px;width:120px;height:40px">under</button>
    <div id="cover" style="position:absolute;left:390px;top:40px;width:200px;height:80px;background:#fff"></div>
    <script>document.getElementById('login').addEventListener('click', () => { window.loggedIn = 1; });</script>
    </body></html>
    """

    init(_ name: String) {
        slot = FloatBrowserSlot(paneID: name)
        model = FloatBrowserModel(paneID: name, slot: slot, owner: .claude)
        model.showsDialogs = false
        // Without a size the viewport is empty and nothing counts as on screen.
        model.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
    }

    func load() async throws {
        model.webView.loadHTMLString(Self.html, baseURL: URL(string: "https://example.test/"))
        for _ in 0..<100 {
            if !model.webView.isLoading,
               try await model.webView.callAsyncJavaScript("return document.readyState === 'complete' && !!document.getElementById('cover');",
                                                           arguments: [:], in: nil, contentWorld: .page) as? Bool == true { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func close() {
        model.tearDown()
        withExtendedLifetime(slot) {}
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct FloatBrowserInspectTests {
    @Test func notFoundComesBackWithCandidates() async throws {
        let page = InspectPage("inspect-notfound")
        defer { page.close() }
        try await page.load()
        let result: Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> = await withCheckedContinuation { continuation in
            let wrapped = FloatBrowserControl.notFoundHelp(page.model) { continuation.resume(returning: $0) }
            FloatBrowserControl.evaluate(page.model.webView, FloatBrowserControl.Scripts.locate + FloatBrowserControl.Scripts.click,
                                         ["ref": "", "selector": "button.login", "text": ""], completion: wrapped)
        }
        guard case .failure(let error) = result else { Issue.record("expected not found"); return }
        #expect(error.message.contains(FloatBrowserControl.Scripts.notFoundMarker))
        #expect(error.message.contains("## 화면 후보"))
        #expect(error.message.contains("div#login.btn.primary \"로그인 하기\""))
        #expect(error.message.contains("cursor:pointer"))
        // Field values never show up, a password's least of all.
        #expect(!error.message.contains("kept-out@example.test"))
        #expect(!error.message.contains("page-pw-999"))
        #expect(error.message.contains("input#email \"이메일\""))
    }

    @Test func otherFailuresPassThrough() async {
        let page = InspectPage("inspect-pass")
        defer { page.close() }
        let result: Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> = await withCheckedContinuation { continuation in
            FloatBrowserControl.notFoundHelp(page.model) { continuation.resume(returning: $0) }(.failure(.init(message: "JS 오류: other")))
        }
        guard case .failure(let error) = result else { Issue.record("expected the failure back"); return }
        #expect(error.message == "JS 오류: other")
        #expect(error.imagePath == nil)
    }

    @Test func inspectShowsWhatCoversATarget() async throws {
        let page = InspectPage("inspect-cover")
        defer { page.close() }
        try await page.load()
        let webView = page.model.webView
        let info = try await webView.callAsyncJavaScript(FloatBrowserControl.Scripts.locate + FloatBrowserControl.Scripts.inspect,
                                                         arguments: ["ref": "", "selector": "#under", "text": "", "secrets": [String]()],
                                                         in: nil, contentWorld: .defaultClient) as? [String: Any] ?? [:]
        let hints = try await webView.callAsyncJavaScript(FloatBrowserControl.Scripts.listenerProbe, arguments: [:], in: nil, contentWorld: .page) as? [Any] ?? []
        let text = FloatBrowserControl.describeInspection(info, hints: hints, pixelsPerCSS: 2)
        #expect(text.contains("가려짐: 예 — 그 지점 맨 위는 div#cover"))
        #expect(text.contains("지점: click_at(920,140)"))
        #expect(text.contains("  0 div#cover"))
        // The marks are gone after the probe.
        #expect(try await webView.callAsyncJavaScript("return document.querySelectorAll('[data-floatinspect]').length;",
                                                      arguments: [:], in: nil, contentWorld: .page) as? Int == 0)
    }

    @Test func candidateLinesGiveClickPixels() {
        let items: [[String: Any]] = [
            ["kind": "clickable", "tag": "div", "id": "login", "cls": ["btn", "primary"], "text": "로그인 하기",
             "x": 100, "y": 50, "w": 160, "h": 40, "cursor": "pointer", "pe": "auto"],
        ]
        let text = FloatBrowserControl.describeCandidates(items, pixelsPerCSS: 2)
        #expect(text == "[c1] div#login.btn.primary \"로그인 하기\" click_at(360,140) box 200,100 320x80 cursor:pointer pointer-events:auto (clickable)")
        #expect(FloatBrowserControl.describeCandidates([], pixelsPerCSS: 2) == "(화면에 보이는 후보가 없어)")
    }
}
