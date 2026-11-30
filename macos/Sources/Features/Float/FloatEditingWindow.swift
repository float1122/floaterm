import AppKit
import WebKit

/// Window that sends editing shortcuts (⌘X ⌘C ⌘V ⌘A ⌘Z ⇧⌘Z) straight to the
/// responder chain. Without this a ⌘V that no one handles falls through to
/// NSBeep ("unhandled key") even though typing works.
final class FloatEditingWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if Self.handleEditingShortcut(event, in: self) { return true }
        return super.performKeyEquivalent(with: event)
    }

    /// True when the responder is a text input: an NSText field editor, or a
    /// view inside a WKWebView (inputs on web pages). Terminal surfaces are
    /// neither, so they never match.
    static func isTextInput(_ responder: NSResponder?) -> Bool {
        if responder is NSText { return true }
        guard let view = responder as? NSView else { return false }
        return isInsideWebView(view)
    }

    /// Walks up the superviews looking for a WKWebView.
    static func isInsideWebView(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if candidate is WKWebView { return true }
            current = candidate.superview
        }
        return false
    }

    enum EditingKey: Equatable {
        case cut, copy, paste, selectAll, undo, redo
    }

    /// The editing action for a plain ⌘-key event, nil for everything else.
    static func editingKey(for event: NSEvent) -> EditingKey? {
        guard event.type == .keyDown else { return nil }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command), !flags.contains(.control), !flags.contains(.option) else { return nil }
        guard let key = editingLetter(for: event) else { return nil }
        if key == "z" { return flags.contains(.shift) ? .redo : .undo }
        guard !flags.contains(.shift) else { return nil }
        switch key {
        case "x": return .cut
        case "c": return .copy
        case "v": return .paste
        case "a": return .selectAll
        default: return nil
        }
    }

    /// ANSI key codes of the editing keys, used when the input source types
    /// non-Latin characters (Korean 2-Set gives "ㅊ" for ⌘C, "ㅍ" for ⌘V).
    private static let editingKeyCodes: [UInt16: Character] = [
        0: "a", // kVK_ANSI_A
        6: "z", // kVK_ANSI_Z
        7: "x", // kVK_ANSI_X
        8: "c", // kVK_ANSI_C
        9: "v", // kVK_ANSI_V
    ]

    /// The editing letter for an event. A typed Latin letter wins (QWERTY and
    /// Dvorak both work); otherwise the physical key decides, so non-Latin
    /// input sources still get ⌘C/⌘V.
    static func editingLetter(for event: NSEvent) -> Character? {
        if let typed = event.charactersIgnoringModifiers?.lowercased().first, typed.isASCII, typed.isLetter {
            return typed
        }
        return editingKeyCodes[event.keyCode]
    }

    /// Returns true only when a responder actually handled the action.
    @discardableResult
    static func handleEditingShortcut(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard let key = editingKey(for: event) else { return false }
        switch key {
        case .cut:
            return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: window)
        case .copy:
            return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: window)
        case .paste:
            return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: window)
        case .selectAll:
            return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: window)
        case .undo:
            if NSApp.sendAction(Selector(("undo:")), to: nil, from: window) { return true }
            guard let manager = window.undoManager, manager.canUndo else { return false }
            manager.undo()
            return true
        case .redo:
            if NSApp.sendAction(Selector(("redo:")), to: nil, from: window) { return true }
            guard let manager = window.undoManager, manager.canRedo else { return false }
            manager.redo()
            return true
        }
    }
}
