import AppKit
import WebKit

/// Browser tools show, hide and close the pane's browser beside the terminal. The pane is laid out again and the
/// terminal view loses first responder: a plain browser_open moved Floaterm's keyboard focus from the
/// terminal to the window, and browser_close did not give it back. Tool-driven changes keep
/// whatever had keyboard focus in that window, unless the user moved it meanwhile. Main thread only.
enum FloatFocusKeeper {
    /// The layout settles over a few run loop turns, so focus is checked more than once.
    static let checkDelays: [TimeInterval] = [0, 0.15, 0.5]

    /// What has keyboard focus right after the change.
    enum Current: Equatable {
        /// Still the view that had it.
        case same
        /// Nobody, or the window itself: focus was dropped by the layout.
        case dropped
        /// A view inside the browser (it was never the user's choice; tools do not focus the page).
        case browser
        /// Another view (another terminal, a text field): the user's choice, left alone.
        case other
    }

    static func shouldRestore(_ current: Current, previousStillInWindow: Bool) -> Bool {
        guard previousStillInWindow else { return false }
        return current == .dropped || current == .browser
    }

    /// Runs `change` and puts keyboard focus back where it was in the pane's window.
    static func keep(paneID: String, _ change: () -> Void) {
        keep(in: window(forPane: paneID), change)
    }

    static func keep(in window: NSWindow?, _ change: () -> Void) {
        guard let window, let previous = window.firstResponder as? NSView else { return change() }
        change()
        for delay in checkDelays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { restore(previous, in: window) }
        }
    }

    private static func restore(_ previous: NSView, in window: NSWindow) {
        guard shouldRestore(classify(window.firstResponder, previous: previous, window: window),
                            previousStillInWindow: previous.window === window) else { return }
        window.makeFirstResponder(previous)
    }

    private static func classify(_ responder: NSResponder?, previous: NSView, window: NSWindow) -> Current {
        guard let responder, responder !== window else { return .dropped }
        if responder === previous { return .same }
        guard let view = responder as? NSView else { return .other }
        var node: NSView? = view
        while let current = node {
            if current is WKWebView { return .browser }
            node = current.superview
        }
        return .other
    }

    private static func window(forPane paneID: String) -> NSWindow? {
        guard let uuid = UUID(uuidString: paneID) else { return nil }
        return (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: uuid)?.window
    }
}
