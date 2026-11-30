import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

/// A pane browser model whose page sits in an off-screen window, so tool clicks are
/// real clicks (a script popup needs one) and popups open like they do in the app.
@MainActor
private final class PopupPage {
    let slot: FloatBrowserSlot
    let model: FloatBrowserModel
    let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 800, height: 600),
                          styleMask: [.borderless], backing: .buffered, defer: false)

    /// A fake OAuth sign-in: the popup posts a token to its opener and closes itself.
    static let html = """
    <!doctype html><html><body style="margin:0">
    <button id="google" style="position:absolute;left:100px;top:100px;width:200px;height:40px">Google로 로그인</button>
    <script>
    window.addEventListener('message', e => { window.token = e.data; });
    document.getElementById('google').addEventListener('click', () => {
      const w = window.open('', 'oauth', 'width=400,height=300');
      w.document.write('<button id="allow" onclick="opener.postMessage(\\'token-123\\', \\'*\\'); window.close()">Allow</button>');
      w.document.close();
    });
    </script>
    </body></html>
    """

    init(_ name: String) {
        slot = FloatBrowserSlot(paneID: name)
        model = FloatBrowserModel(paneID: name, slot: slot, owner: .claude)
        model.showsDialogs = false
        window.isReleasedWhenClosed = false
        model.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        window.contentView = model.webView
        window.orderFrontRegardless()
    }

    func load() async throws {
        model.webView.loadHTMLString(Self.html, baseURL: URL(string: "https://example.test/"))
        try await until { !self.model.webView.isLoading && self.model.url?.host == "example.test" }
        try await until { try await self.page("document.readyState === 'complete'") as? Bool == true }
    }

    struct Timeout: Error {}

    /// Page JS with a deadline: a modal nobody answers would otherwise stall the run.
    func page(_ expression: String, in view: WKWebView? = nil) async throws -> Any? {
        let webView = view ?? model.webView
        let result: Result<Any?, Error> = await withCheckedContinuation { continuation in
            var finished = false
            webView.callAsyncJavaScript("return " + expression + ";", arguments: [:], in: nil, in: .page) { result in
                guard !finished else { return }
                finished = true
                continuation.resume(returning: result.map { $0 as Any? }.mapError { $0 as Error })
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard !finished else { return }
                finished = true
                continuation.resume(returning: .failure(Timeout()))
            }
        }
        return try result.get()
    }

    /// Starts page JS without waiting: a dialog it opens holds back the reply.
    func fire(_ script: String) {
        model.webView.evaluateJavaScript(script, completionHandler: nil)
    }

    func until(_ condition: @escaping () async throws -> Bool) async throws {
        for _ in 0..<100 {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        Issue.record("condition not met in time")
    }

    func close() {
        model.tearDown()
        window.orderOut(nil)
        window.close()
        withExtendedLifetime(slot) {}
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct FloatBrowserPopupTests {
    private func run(_ view: WKWebView, _ body: String, _ args: [String: Any]) async -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        await withCheckedContinuation { continuation in
            FloatBrowserControl.evaluate(view, body, args) {
                continuation.resume(returning: $0.map { .init(text: FloatTextCuts.finish($0.text), imagePath: $0.imagePath) })
            }
        }
    }

    @Test func signInPopupIsDrivenInPlaceAndHandsBack() async throws {
        let page = PopupPage("popup-oauth")
        defer { page.close() }
        try await page.load()
        page.model.noteToolCall()
        let view = try #require(page.model.webView as? FloatWebView)
        let clicked = await withCheckedContinuation { continuation in
            FloatBrowserControl.nativeClick(view, ["ref": "", "selector": "#google", "text": ""]) { continuation.resume(returning: $0) }
        }
        #expect((try? clicked?.get().text).map { FloatTextCuts.finish($0) } == "clicked button \"Google로 로그인\" (native)")
        // Tools now act in the popup, and browser_state says so.
        try await page.until { page.model.toolWebView !== page.model.webView }
        let popup = page.model.toolWebView
        #expect(popup is FloatWebView)
        #expect(FloatBrowserControl.state(page.model).contains("Popup: "))
        try await page.until { try await page.page("!!document.getElementById('allow')", in: popup) as? Bool == true }
        let allowed = await run(popup, FloatBrowserControl.Scripts.locate + FloatBrowserControl.Scripts.quiet + FloatBrowserControl.Scripts.click,
                                ["ref": "", "selector": "", "text": "Allow"])
        #expect((try? allowed.get().text)?.hasPrefix("clicked button") == true)
        // The popup closed itself: the page got the token and tools are back on it.
        try await page.until { page.model.toolWebView === page.model.webView }
        try await page.until { try await page.page("window.token === 'token-123'") as? Bool == true }
        #expect(!FloatBrowserControl.state(page.model).contains("Popup: "))
        // The next tool result learns what happened in between.
        let events = page.model.drainEvents()
        #expect(events.contains("페이지 이동: https://example.test/"))
        #expect(events.contains { $0.hasPrefix("팝업 열림: ") })
        #expect(events.contains("팝업 닫힘"))
        #expect(page.model.drainEvents().isEmpty)
    }

    @Test func confirmAfterAToolIsHeldForBrowserDialog() async throws {
        let page = PopupPage("popup-dialog")
        defer { page.close() }
        try await page.load()
        page.model.noteToolCall()
        page.fire("setTimeout(() => { window.answer = confirm('계속할까?'); }, 0); 1")
        try await page.until { page.model.pendingDialog != nil }
        #expect(page.model.pendingDialog != nil, "confirm not held; state: \(FloatBrowserControl.state(page.model))")
        #expect(page.model.pendingDialog?.kind == "confirm")
        #expect(page.model.pendingDialog?.message == "계속할까?")
        #expect(FloatBrowserControl.state(page.model).contains("Dialog: confirm 페이지 글 \"계속할까?\""))
        #expect(page.model.answerDialog(accept: true))
        #expect(page.model.pendingDialog == nil)
        try await page.until { try await page.page("window.answer === true") as? Bool == true }
        #expect(!page.model.answerDialog(accept: true))
    }

    @Test func aScriptClickThatOpensAConfirmReturnsInsteadOfWaiting() async throws {
        let page = PopupPage("popup-click-confirm")
        defer { page.close() }
        try await page.load()
        page.fire("document.body.insertAdjacentHTML('beforeend', '<button id=\"del\" onclick=\"window.deleted = confirm(\\'지울까?\\')\">지우기</button>'); 1")
        try await page.until { try await page.page("!!document.getElementById('del')") as? Bool == true }
        page.model.noteToolCall()
        let result = await withCheckedContinuation { continuation in
            FloatBrowserControl.evaluateUnlessDialog(page.model, page.model.webView,
                                                     FloatBrowserControl.Scripts.locate + FloatBrowserControl.Scripts.quiet + FloatBrowserControl.Scripts.click,
                                                     ["ref": "", "selector": "#del", "text": ""]) { continuation.resume(returning: $0) }
        }
        #expect((try? result.get().text) == "페이지 대화상자가 떴어 (confirm 페이지 글 \"지울까?\"). browser_dialog 로 답해.")
        #expect(page.model.answerDialog(accept: false))
        try await page.until { try await page.page("window.deleted === false") as? Bool == true }
    }

    @Test func promptGetsTheTextOrNilOnCancel() async throws {
        let page = PopupPage("popup-prompt")
        defer { page.close() }
        try await page.load()
        page.model.noteToolCall()
        page.fire("setTimeout(() => { window.name1 = prompt('이름?', '기본'); }, 0); 1")
        try await page.until { page.model.pendingDialog != nil }
        page.model.answerDialog(accept: true, text: "예시")
        try await page.until { try await page.page("window.name1 === '예시'") as? Bool == true }
        page.model.noteToolCall()
        page.fire("setTimeout(() => { window.name2 = prompt('또?'); }, 0); 1")
        try await page.until { page.model.pendingDialog != nil }
        page.model.answerDialog(accept: false)
        try await page.until { try await page.page("window.name2 === null") as? Bool == true }
    }
}
