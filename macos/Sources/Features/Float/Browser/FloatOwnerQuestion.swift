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
        /// A reply from the external connection (FloatOwnerLink): another program wrote it to the
        /// inbox, so risky approvals are confirmed in the app again.
        case link(String)
        /// The sheet's neutral default button (`InApp.neutralButton`): nothing is chosen.
        case dismissed
    }

    struct InApp {
        var title: String
        var message: String
        var buttons: [String]
        var image: NSImage? = nil
        var textField = false
        /// When set, this button comes first and alone takes Return. `buttons` never get a key.
        var neutralButton: String? = nil
    }

    /// The sheet's buttons in order, with their keys (pure).
    static func buttons(for inApp: InApp) -> [FloatSafeAlert.Button] {
        // Without a neutral button, no button takes Return (it could be an approval).
        guard let neutral = inApp.neutralButton else {
            return inApp.buttons.map { .init(title: $0, keyEquivalent: "") }
        }
        return FloatSafeAlert.buttons(safe: neutral, others: inApp.buttons)
    }

    /// The answer for the sheet button at `index` (0 = first button shown). Pure.
    static func answer(button index: Int, inApp: InApp, typed: String?) -> Answer {
        if inApp.neutralButton != nil { return index == 0 ? .dismissed : .button(index - 1) }
        if inApp.textField, index == 0, let typed { return .typed(typed) }
        return .button(index)
    }

    /// Why the in-app sheet closed without the owner pressing one of its buttons.
    enum CloseReason: String, Equatable {
        /// The Telegram (or external link) answer came first.
        case answeredElsewhere = "answered_elsewhere"
        case timedOut = "timeout"
        /// A newer question replaced it, or the asker closed it.
        case replaced
    }

    /// What is worth keeping from an aborted sheet's text field: the trimmed text, capped like a
    /// reply, or nil when nothing was typed. Pure.
    static func keptText(_ typed: String?) -> String? {
        guard let text = typed?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return String(text.prefix(FloatOwnerBotFilter.maxReplyLength))
    }

    /// The short notice shown when an aborted sheet's text was kept. Pure.
    static func keptNotice(_ reason: CloseReason) -> (title: String, body: String) {
        let why: String
        switch reason {
        case .answeredElsewhere: why = "텔레그램 답이 먼저 와서 질문 창을 닫았어요."
        case .timedOut: why = "시간이 지나 질문 창을 닫았어요."
        case .replaced: why = "새 질문이 와서 질문 창을 닫았어요."
        }
        return ("적던 답을 저장해 뒀어요", why + " 적던 내용은 세션이 읽을 수 있어요.")
    }

    /// Closes the question without an answer (`done` is not called).
    final class Handle {
        fileprivate var close: () -> Void = {}
        func cancel() { close() }
    }

    /// `asked` runs once the question is out (after the bot send, when used); `done` once with the
    /// answer, or nil after `timeout`, when nothing could ask, or when the bot dropped a bot-only
    /// question. Both run on the main thread. `check` reads Telegram replies first (an unclear one
    /// keeps the question open and the owner is told). `kept` gets the text typed into a sheet that
    /// closed without being sent, so it is never thrown away.
    @discardableResult
    static func ask(paneID: String?, inApp: InApp, botText: String, botPhoto: Data? = nil, timeout: TimeInterval,
                    bot: FloatOwnerBot = .shared,
                    check: ((String) -> FloatOwnerReplyCheck)? = nil,
                    mobile: FloatMobileAsks.Spec? = nil,
                    mobileAsks: FloatMobileAsks = .shared,
                    asked: @escaping (FloatOwnerChannels, FloatOwnerBotError?) -> Void,
                    done: @escaping (Answer?) -> Void,
                    kept: ((String, CloseReason) -> Void)? = nil) -> Handle {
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
        var field: NSTextField?
        var botAsk: UUID?
        var mobileID: String?
        // `reason` is set when the sheet (if any) closes without the owner pressing a button.
        let finish: (Answer?, Bool, CloseReason?) -> Void = { answer, notify, reason in
            guard !finished else { return }
            finished = true
            if let sheet, sheet.alert.window.sheetParent != nil {
                if let reason, let text = keptText(field?.stringValue) {
                    keep(text, reason: reason, paneID: paneID, kept: kept)
                }
                sheet.window.endSheet(sheet.alert.window, returnCode: .abort)
            }
            if let botAsk { bot.cancel(botAsk, reason: reason == .timedOut ? .expired : .closed) }
            if let mobileID { mobileAsks.remove(mobileID) }
            if notify { done(answer) }
        }
        handle.close = { finish(nil, false, .replaced) }

        // The same question as a card on a paired phone; its answer counts like any other channel's.
        if let mobile {
            let name = paneID.flatMap { FloatUsageMonitor.shared.byPane[$0]?.sessionName } ?? paneID ?? ""
            mobileID = mobileAsks.add(mobile, paneID: paneID ?? "", sessionName: name, timeout: timeout) { answer in
                finish(answer, true, .answeredElsewhere)
            }
        }

        if channels.usesInApp, let window {
            let alert = makeAlert(inApp)
            sheet = (window, alert)
            field = alert.accessoryView.flatMap { Self.textField(in: $0) }
            alert.beginSheetModal(for: window) { code in
                guard code != .abort else { return }
                let index = code.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                let typed = field?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                finish(answer(button: index, inApp: inApp, typed: typed), true, nil)
            }
            FloatSafeAlert.arm(alert)
        }
        if channels.usesBot {
            botAsk = bot.askReply(text: botText, photo: botPhoto, timeout: timeout, check: check, sent: { result in
                switch result {
                case .success:
                    asked(channels, nil)
                case .failure(let error):
                    asked(channels, error)
                    if !channels.usesInApp { finish(nil, true, nil) }
                }
            }, reply: { reply in
                finish(reply.viaLink ? .link(reply.text) : .bot(reply.text), true, .answeredElsewhere)
            }, lost: { why in
                // The bot dropped the open question (reconnect, disconnect): say so, and end a
                // bot-only question now so the asker can ask again instead of waiting.
                logger.notice("owner question dropped by the bot: \(why, privacy: .public)")
                FloatEvents.record("owner_question_dropped", paneID: paneID ?? "",
                                   fields: ["reason": why, "in_app": channels.usesInApp])
                if channels.usesInApp {
                    // The sheet still asks; the Telegram copy is gone, so say where to answer.
                    if !FloatTerm.isUnitTestHost {
                        FloatNotifier.postApp(id: "owner-question-dropped", title: "텔레그램 질문이 끊겼어요",
                                              body: "봇 연결이 바뀌어서 텔레그램 답은 전달 안 돼요. 앱 창에서 답해 주세요.")
                    }
                } else {
                    finish(nil, true, nil)
                }
            })
            if botAsk == nil {
                // Disconnected in between: the sheet alone asks.
                DispatchQueue.main.async { asked(channels.usesInApp ? .inAppOnly : .none, nil) }
                if !channels.usesInApp { DispatchQueue.main.async { finish(nil, true, nil) } }
            }
        } else {
            DispatchQueue.main.async { asked(channels, nil) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            if !finished { logger.notice("owner question timed out") }
            finish(nil, true, .timedOut)
        }
        return handle
    }

    /// Keeps the text of a sheet that closed unsent: handed to the asker, recorded (reason only,
    /// never the text) and the owner gets a short notice.
    private static func keep(_ text: String, reason: CloseReason, paneID: String?, kept: ((String, CloseReason) -> Void)?) {
        logger.notice("owner sheet closed with typed text kept (\(reason.rawValue, privacy: .public))")
        FloatEvents.record("owner_sheet_text_kept", paneID: paneID ?? "", fields: ["reason": reason.rawValue])
        kept?(text, reason)
        let notice = keptNotice(reason)
        FloatNotifier.postApp(id: "owner-sheet-kept", title: notice.title, body: notice.body)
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
        FloatSafeAlert.add(buttons(for: inApp), to: alert)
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

/// Alerts whose default (Return) button is the safe one: approving buttons get no key and every
/// button waits `armDelay` before it can be pressed, so a stray Return or click does not approve.
enum FloatSafeAlert {
    static let armDelay: TimeInterval = 1

    struct Modal {
        var schedule: (@escaping () -> Void) -> Void = { RunLoop.main.perform(inModes: [.common], block: $0) }
        var run: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }

        func runLater(_ alert: NSAlert, done: @escaping (NSApplication.ModalResponse) -> Void) {
            FloatSafeAlert.runModalLater(alert, schedule: schedule, run: run, done: done)
        }
    }

    struct Button: Equatable {
        let title: String
        let keyEquivalent: String
    }

    /// The safe button first (Return), then the others with no key. Pure.
    static func buttons(safe: String, others: [String]) -> [Button] {
        [Button(title: safe, keyEquivalent: "\r")] + others.map { Button(title: $0, keyEquivalent: "") }
    }

    static func add(_ buttons: [Button], to alert: NSAlert) {
        for spec in buttons {
            // NSAlert gives the first button Return and some titles Escape; set every key explicitly.
            alert.addButton(withTitle: spec.title).keyEquivalent = spec.keyEquivalent
        }
    }

    /// Disables the alert's buttons until `armDelay` has passed. A run-loop timer in the common modes, not a
    /// main-queue block: when runModal runs inside a main-queue block, that queue is busy until the alert
    /// closes, so a queued re-enable never ran and both buttons stayed gray for good.
    static func arm(_ alert: NSAlert) {
        let buttons = alert.buttons
        for button in buttons { button.isEnabled = false }
        let timer = Timer(timeInterval: armDelay, repeats: false) { _ in
            for button in buttons { button.isEnabled = true }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Runs `alert` modally from a run-loop callout instead of the caller's stack. Callers are often inside a
    /// main-queue block (launch, controller tools); a modal loop there keeps the main queue blocked until the
    /// owner answers, stalling every other main-queue job. `schedule` is injectable for tests.
    static func runModalLater(_ alert: NSAlert,
                              schedule: (@escaping () -> Void) -> Void = Modal().schedule,
                              run: @escaping (NSAlert) -> NSApplication.ModalResponse = Modal().run,
                              done: @escaping (NSApplication.ModalResponse) -> Void) {
        schedule {
            arm(alert)
            done(run(alert))
        }
    }
}
