import AppKit
import OSLog

/// One question to the owner: an in-app sheet always (when a window exists), plus the owner bot
/// when it is connected. The first answer wins and closes the other. Main thread only.
enum FloatOwnerQuestion {
    private static let logger = Logger(subsystem: "do.float.term", category: "owner-ask")

    enum Answer: Equatable {
        /// A button of the in-app sheet (index into `InApp.buttons`).
        case button(Int)
        /// The text field of the in-app sheet, sent with the first button.
        case typed(String)
        /// The owner's bot reply text (data, never run).
        case bot(String)
    }

    struct InApp {
        var title: String
        var message: String
        var buttons: [String]
        var image: NSImage? = nil
        var textField = false
    }

    /// Closes the question without an answer (`done` is not called).
    final class Handle {
        fileprivate var close: () -> Void = {}
        func cancel() { close() }
    }

    /// `asked` runs once the question is out (after the bot send, when used); `done` once with the
    /// answer, or nil after `timeout` or when nothing could ask. Both run on the main thread.
    @discardableResult
    static func ask(paneID: String?, inApp: InApp, botText: String, botPhoto: Data? = nil, timeout: TimeInterval,
                    bot: FloatOwnerBot = .shared,
                    asked: @escaping (FloatOwnerChannels, FloatOwnerBotError?) -> Void,
                    done: @escaping (Answer?) -> Void) -> Handle {
        let handle = Handle()
        let window = FloatTerm.isUnitTestHost ? nil : hostWindow(paneID: paneID)
        // The unit-test host never reads the real Keychain items.
        let botConfigured = FloatTerm.isUnitTestHost && bot === FloatOwnerBot.shared ? false : bot.isConfigured
        let channels = FloatOwnerChannels.plan(botConfigured: botConfigured, inAppAvailable: window != nil)
        guard channels != .none else {
            DispatchQueue.main.async {
                asked(.none, nil)
                done(nil)
            }
            return handle
        }
        var finished = false
        var sheet: (window: NSWindow, alert: NSAlert)?
        var botAsk: UUID?
        let finish: (Answer?, Bool) -> Void = { answer, notify in
            guard !finished else { return }
            finished = true
            if let sheet, sheet.alert.window.sheetParent != nil { sheet.window.endSheet(sheet.alert.window, returnCode: .abort) }
            if let botAsk { bot.cancel(botAsk) }
            if notify { done(answer) }
        }
        handle.close = { finish(nil, false) }

        if channels.usesInApp, let window {
            let alert = makeAlert(inApp)
            sheet = (window, alert)
            let field = alert.accessoryView.flatMap { Self.textField(in: $0) }
            alert.beginSheetModal(for: window) { code in
                guard code != .abort else { return }
                let index = code.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                if inApp.textField, index == 0, let field {
                    finish(.typed(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)), true)
                } else {
                    finish(.button(index), true)
                }
            }
        }
        if channels.usesBot {
            botAsk = bot.ask(text: botText, photo: botPhoto, timeout: timeout, sent: { result in
                switch result {
                case .success:
                    asked(channels, nil)
                case .failure(let error):
                    asked(channels, error)
                    if !channels.usesInApp { finish(nil, true) }
                }
            }, reply: { text in finish(.bot(text), true) })
            if botAsk == nil {
                // Disconnected in between: the sheet alone asks.
                DispatchQueue.main.async { asked(channels.usesInApp ? .inAppOnly : .none, nil) }
                if !channels.usesInApp { DispatchQueue.main.async { finish(nil, true) } }
            }
        } else {
            DispatchQueue.main.async { asked(channels, nil) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            if !finished { logger.notice("owner question timed out") }
            finish(nil, true)
        }
        return handle
    }

    /// The pane's window, else the app's main or key window.
    private static func hostWindow(paneID: String?) -> NSWindow? {
        if let paneID, let window = FloatControllerTools.surface(paneID)?.window { return window }
        return NSApp.mainWindow ?? NSApp.keyWindow
    }

    private static func makeAlert(_ inApp: InApp) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = inApp.title
        alert.informativeText = inApp.message
        for title in inApp.buttons { alert.addButton(withTitle: title) }
        var views: [NSView] = []
        if let image = inApp.image {
            let size = fitted(image.size, maxWidth: 520, maxHeight: 360)
            let view = NSImageView(frame: NSRect(origin: .zero, size: size))
            view.image = image
            view.imageScaling = .scaleProportionallyUpOrDown
            views.append(view)
        }
        if inApp.textField {
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
            field.placeholderString = "답 / Answer"
            views.append(field)
        }
        guard !views.isEmpty else { return alert }
        let width = views.map(\.frame.width).max() ?? 0
        let height = views.map(\.frame.height).reduce(0, +) + CGFloat(views.count - 1) * 8
        let stack = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        var y = height
        for view in views {
            y -= view.frame.height
            view.setFrameOrigin(NSPoint(x: 0, y: y))
            stack.addSubview(view)
            y -= 8
        }
        alert.accessoryView = stack
        return alert
    }

    private static func textField(in view: NSView) -> NSTextField? {
        view.subviews.compactMap { $0 as? NSTextField }.first
    }

    static func fitted(_ size: NSSize, maxWidth: CGFloat, maxHeight: CGFloat) -> NSSize {
        guard size.width > 0, size.height > 0 else { return NSSize(width: maxWidth, height: maxHeight) }
        let scale = min(1, maxWidth / size.width, maxHeight / size.height)
        return NSSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }
}
