import AppKit
import Testing
import WebKit
@testable import Ghostty

private final class FocusableView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

@MainActor
struct FloatFocusKeeperTests {
    @Test func onlyDroppedOrBrowserFocusIsTakenBack() {
        #expect(FloatFocusKeeper.shouldRestore(.dropped, previousStillInWindow: true))
        #expect(FloatFocusKeeper.shouldRestore(.browser, previousStillInWindow: true))
        #expect(!FloatFocusKeeper.shouldRestore(.same, previousStillInWindow: true))
        // The user put focus somewhere else meanwhile.
        #expect(!FloatFocusKeeper.shouldRestore(.other, previousStillInWindow: true))
        // The view that had focus is gone (the browser itself was closed).
        #expect(!FloatFocusKeeper.shouldRestore(.dropped, previousStillInWindow: false))
    }

    private func window(with terminal: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView?.addSubview(terminal)
        #expect(window.makeFirstResponder(terminal))
        return window
    }

    // Showing the browser re-laid out the pane and the terminal lost first responder.
    @Test func aRelayoutThatDropsFocusGivesItBack() async throws {
        let terminal = FocusableView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let window = window(with: terminal)
        defer { window.close() }
        FloatFocusKeeper.keep(in: window) {
            let parent = terminal.superview
            terminal.removeFromSuperview()
            parent?.addSubview(terminal)
        }
        #expect(window.firstResponder !== terminal)
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(window.firstResponder === terminal)
    }

    @Test func focusTheUserMovedIsLeftAlone() async throws {
        let terminal = FocusableView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let other = FocusableView(frame: NSRect(x: 100, y: 0, width: 100, height: 100))
        let window = window(with: terminal)
        defer { window.close() }
        window.contentView?.addSubview(other)
        FloatFocusKeeper.keep(in: window) { _ = window.makeFirstResponder(other) }
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(window.firstResponder === other)
    }

    @Test func focusTakenByTheWebViewGoesBack() async throws {
        let terminal = FocusableView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let web = WKWebView(frame: NSRect(x: 100, y: 0, width: 100, height: 100))
        let window = window(with: terminal)
        defer { window.close() }
        window.contentView?.addSubview(web)
        FloatFocusKeeper.keep(in: window) { _ = window.makeFirstResponder(web) }
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(window.firstResponder === terminal)
    }
}
