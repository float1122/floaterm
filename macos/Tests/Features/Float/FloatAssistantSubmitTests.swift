import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

/// Assistant guard for a submitting browser_type: what the Enter does is read from the box and its form.
/// The real guard script runs in a WKWebView; its label is then classified by `FloatAssistant.kinds(inLabel:)`.
@MainActor
struct FloatAssistantSubmitTests {
    typealias A = FloatAssistant

    static let html = """
    <!doctype html><html><body>
    <form id="chat1" onsubmit="event.preventDefault()">
      <textarea id="msg1"></textarea>
      <button type="button" aria-label="Send"><svg width="10" height="10"></svg></button>
    </form>
    <form id="chat2" onsubmit="event.preventDefault()">
      <input id="msg2">
      <button type="button" aria-label="Send"><svg width="10" height="10"></svg></button>
    </form>
    <form id="chat3" onsubmit="event.preventDefault()"><input id="msg3"></form>
    <form id="chat4" onsubmit="event.preventDefault()">
      <input id="msg4"><button type="button"><svg width="10" height="10"></svg></button>
    </form>
    <form id="chat5" onsubmit="event.preventDefault()">
      <div id="msg5" contenteditable="true"></div><button>검색</button>
    </form>
    <form id="chat6" onsubmit="event.preventDefault()">
      <input id="msg6"><span role="button" title="Send"></span>
    </form>
    <form id="chat7" onsubmit="event.preventDefault()">
      <input id="msg7"><input type="button" value="보내기">
    </form>
    <form id="chat8" onsubmit="event.preventDefault()"><input id="msg8"><button>검색</button></form>
    <button type="button" form="chat8">Send</button>
    <form id="pad" onsubmit="event.preventDefault()">
      <input id="msgpad">
      <div id="padding"></div>
      <button type="button">Send</button>
    </form>
    <form id="s1" onsubmit="event.preventDefault()"><input id="q1"><button>검색</button></form>
    <form id="s2" onsubmit="event.preventDefault()"><input id="q2"><input type="submit" value="Search"></form>
    <form id="s3" onsubmit="event.preventDefault()">
      <input id="q3"><button type="reset">Send</button><button>Search</button>
    </form>
    <form id="s4" onsubmit="event.preventDefault()">
      <input id="q4"><button aria-label="Filter" title="filter"></button><button>GO</button>
    </form>
    <form id="s5" onsubmit="event.preventDefault()"><input id="q5" type="search"><button>조회</button></form>
    <form id="b1" onsubmit="event.preventDefault()">
      <input id="m1"><button type="button" aria-label="Attach"></button>
      <button type="button"><svg width="10" height="10"></svg></button>
    </form>
    <form id="b2" onsubmit="event.preventDefault()"><input id="m2"><button type="button">Attach</button></form>
    <form id="b3" onsubmit="event.preventDefault()">
      <input id="m3"><button hidden aria-label="Search"></button>
      <button type="button"><svg width="10" height="10"></svg></button>
    </form>
    <form id="b4" onsubmit="event.preventDefault()">
      <input id="m4"><button hidden aria-label="Search"></button><button type="button">Attach</button>
    </form>
    <form id="b5" onsubmit="event.preventDefault()"><textarea id="m5"></textarea><button>Search</button></form>
    <form id="b6" onsubmit="event.preventDefault()"><input id="m6"><button>Search now</button></form>
    <form id="b7" onsubmit="event.preventDefault()"><input id="m7"><input type="button"></form>
    <input id="loose" aria-label="메시지 입력">
    <script>
    // Many buttons with long labels, so a cut at the label limit would drop the Send at the end.
    const pad = document.getElementById('padding');
    for (let i = 0; i < 30; i++) {
      const b = document.createElement('button');
      b.type = 'button';
      b.setAttribute('aria-label', 'filler '.repeat(20) + i);
      pad.appendChild(b);
    }
    </script>
    </body></html>
    """

    // MARK: Script text

    @Test func submitReadsEveryButtonLikeControlOfTheForm() {
        let script = FloatAssistantGuard.Scripts.ofTarget
        // Not only submit buttons: a chat's Send is often type=button and sends from a key handler.
        #expect(!script.contains("button:not([type=button])"))
        #expect(script.contains("button,input[type=submit],input[type=button],[role=button]"))
        #expect(script.contains("form.elements"))
        #expect(script.contains("'reset'"))
        // Only a single-line box whose form has nothing but search buttons is not a send;
        // the no-form rule stays.
        #expect(script.contains("/^(search|find|filter|go|검색|찾기|필터|조회)$/i"))
        #expect(script.contains("el.tagName === 'INPUT'"))
        #expect(script.contains("el.isContentEditable"))
        #expect(script.contains("else agLabel += ' 보내기 send';"))
    }

    // MARK: Search-only forms (reviewer bypass: one named control made the whole form read as named)

    @Test func searchWordsAnyCaseAndRepeatedNamesAreNotASend() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#q4") == [])
        #expect(try await page.kinds("#q5") == [])
    }

    @Test func aNamedNonSearchButtonBesideAnUnnamedOneIsASend() async throws {
        let page = await Self.loadedPage()
        let label = try await page.label("#m1")
        #expect(label.contains("Attach"))
        #expect(A.kinds(inLabel: label).contains(.send))
    }

    @Test func aNamedNonSearchButtonAloneIsASend() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#m2").contains(.send))
    }

    @Test func aPlantedHiddenSearchButtonDoesNotHideTheSend() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#m3").contains(.send))
        #expect(try await page.kinds("#m4").contains(.send))
    }

    @Test func aTextareaBesideASearchButtonIsASend() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#m5").contains(.send))
    }

    @Test func aButtonWithMoreThanSearchWordsIsASend() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#m6").contains(.send))
    }

    @Test func anInputButtonWithNoValueIsASend() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#m7").contains(.send))
    }

    @Test func labelsTheScriptBuildsClassifyAsExpected() {
        #expect(A.kinds(inLabel: "Send") == [.send])
        #expect(A.kinds(inLabel: "보내기") == [.send])
        #expect(A.kinds(inLabel: "보내기 send") == [.send])
        #expect(A.kinds(inLabel: "메시지 입력 보내기 send") == [.send])
        #expect(A.kinds(inLabel: "검색") == [])
        #expect(A.kinds(inLabel: "hello Search") == [])
    }

    // MARK: Real script in a WKWebView

    @Test func textareaInFormWithTypeButtonSendIsASend() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#msg1").contains(.send))
    }

    @Test func inputInFormWithTypeButtonSendIsASend() async throws {
        let page = await Self.loadedPage()
        let label = try await page.label("#msg2")
        #expect(label.contains("Send"))
        #expect(A.kinds(inLabel: label).contains(.send))
    }

    @Test func formWithNoButtonIsASend() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#msg3").contains(.send))
    }

    @Test func formWhoseOnlyButtonHasNoReadableTextIsASend() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#msg4").contains(.send))
    }

    @Test func contentEditableBoxIsASendEvenBesideASearchButton() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#msg5").contains(.send))
    }

    @Test func roleButtonTitleIsRead() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#msg6").contains(.send))
    }

    @Test func inputTypeButtonValueIsRead() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#msg7").contains(.send))
    }

    @Test func buttonOutsideTheFormButTiedToItIsRead() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#msg8").contains(.send))
    }

    @Test func aLabelTooLongToReadWholeIsASend() async throws {
        let page = await Self.loadedPage()
        let label = try await page.label("#msgpad")
        #expect(label.count <= 1000)
        #expect(A.kinds(inLabel: label).contains(.send))
    }

    @Test func searchFormsAreNotASend() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#q1") == [])
        #expect(try await page.kinds("#q2") == [])
    }

    @Test func resetButtonsAreNotRead() async throws {
        let page = await Self.loadedPage()
        let label = try await page.label("#q3")
        #expect(!label.contains("Send"))
        #expect(A.kinds(inLabel: label) == [])
    }

    @Test func boxWithNoFormStaysASend() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.kinds("#loose") == [.send])
    }

    @Test func nonSubmittingTypeReadsOnlyTheBox() async throws {
        let page = await Self.loadedPage()
        #expect(try await page.label("#msg2", submitting: false) == "")
        #expect(try await page.kinds("#loose", submitting: false) == [])
    }

    private static func loadedPage() async -> SubmitPage {
        let page = SubmitPage()
        await page.load(html)
        return page
    }
}

/// Loads a page and runs the guard's own target script (locate + helpers + keepJudged + ofTarget) on it.
@MainActor
private final class SubmitPage: NSObject, WKNavigationDelegate {
    let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    private var loaded: CheckedContinuation<Void, Never>?

    func load(_ html: String) async {
        webView.navigationDelegate = self
        await withCheckedContinuation { continuation in
            loaded = continuation
            webView.loadHTMLString(html, baseURL: URL(string: "https://example.test/"))
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.loaded?.resume()
            self.loaded = nil
        }
    }

    /// The label the guard reads for a browser_type into `selector` (submitting = Enter / submit: true).
    func label(_ selector: String, submitting: Bool = true) async throws -> String {
        var params = FloatBrowserControl.target(["selector": selector])
        params["submitting"] = submitting
        params["agChoice"] = NSNull()
        params["agKeep"] = NSNull()
        let body = FloatBrowserControl.Scripts.locate + FloatAssistantGuard.Scripts.helpers
            + FloatAssistantGuard.Scripts.keepJudged + FloatAssistantGuard.Scripts.ofTarget
        let value = try await webView.callAsyncJavaScript(body, arguments: params, in: nil, contentWorld: .defaultClient)
        switch FloatAssistant.TargetRead(scriptValue: value) {
        case .label(let label): return label
        default:
            Issue.record("unreadable target \(selector)")
            return ""
        }
    }

    func kinds(_ selector: String, submitting: Bool = true) async throws -> [FloatAssistant.Kind] {
        FloatAssistant.kinds(inLabel: try await label(selector, submitting: submitting))
    }
}
