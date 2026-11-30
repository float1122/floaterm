import AppKit
import OSLog
import WebKit

/// assistant_confirm: asks the user before an assistant pane does something that is `ask` in
/// ~/.config/floaterm/assistant, and on yes leaves a one-time approval (5 minutes) that the next guarded
/// click of that kind uses up. The question goes to an in-app sheet on the pane's window and, when the
/// messenger relay is set up, to the messenger as well; the first answer wins. Main thread only.
enum FloatAssistantTools {
    static let names: Set<String> = ["assistant_confirm"]
    static let defaultTimeout: TimeInterval = 120
    static let maxSummary = 500

    private static let logger = Logger(subsystem: "do.float.term", category: "assistant")

    /// Approvals granted so far (app session only).
    static var approvals = FloatAssistant.Approvals()

    static func handles(_ tool: String) -> Bool { names.contains(tool) }

    static func run(tool: String, callerPaneID: String, args: [String: Any],
                    completion: @escaping FloatBrowserControl.Completion) {
        let summary = (args["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !summary.isEmpty else {
            return completion(.failure(.init(message: "summary 필요 (무엇을·누구에게·얼마)")))
        }
        switch FloatAssistant.confirmPlan(kind: args["kind"] as? String ?? "", config: FloatAssistant.configured()) {
        case .refuse(let reason):
            completion(.failure(.init(message: reason)))
        case .grant(let kind):
            completion(.success(.init(text: "granted: \(kind.rawValue) 는 auto 라서 묻지 않고 진행해도 돼.")))
        case .ask(let kind):
            let timeout = (args["timeout_ms"] as? Double).map { $0 / 1000 } ?? defaultTimeout
            ask(paneID: callerPaneID, kind: kind, summary: String(summary.prefix(maxSummary)), timeout: timeout) { yes in
                FloatEvents.record("assistant_confirm", paneID: callerPaneID, fields: ["kind": kind.rawValue, "granted": yes])
                guard yes else {
                    return completion(.failure(.init(message: "사용자가 허락하지 않았어 (또는 답이 없었어). 하지 말고 사용자에게 넘겨.")))
                }
                approvals.grant(pane: callerPaneID, kind: kind, now: Date())
                completion(.success(.init(text: "granted: \(kind.rawValue) 1회 승인 (5분 안에 다음 \(kind.rawValue) 클릭 한 번에 써져).")))
            }
        }
    }

    // MARK: Asking

    private static func ask(paneID: String, kind: FloatAssistant.Kind, summary: String, timeout: TimeInterval,
                            done: @escaping (Bool) -> Void) {
        var finished = false
        var sheet: (window: NSWindow, alert: NSAlert)?
        let finish: (Bool) -> Void = { yes in
            guard !finished else { return }
            finished = true
            if let sheet, sheet.alert.window.sheetParent != nil { sheet.window.endSheet(sheet.alert.window) }
            done(yes)
        }
        let question = "[Floaterm 비서] \(kind.korean)(\(kind.rawValue)) 해도 돼?\n\(summary)"
        if let window = FloatControllerTools.surface(paneID)?.window {
            let alert = NSAlert()
            alert.messageText = "비서 확인 / Assistant confirm: \(kind.korean)"
            alert.informativeText = summary
            alert.addButton(withTitle: "허락 / Allow")
            alert.addButton(withTitle: "거절 / Deny")
            sheet = (window, alert)
            alert.beginSheetModal(for: window) { finish($0 == .alertFirstButtonReturn) }
        }
        let relayed = askOnMessenger(question + "\n(예/아니 로 답장)", timeout: timeout) { finish($0) }
        guard sheet != nil || relayed else { return finish(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + min(max(timeout, 5), FloatOwnerAsk.maxReplyTimeout)) { finish(false) }
    }

    /// Sends the question through the messenger relay when it is set up and polls for a signed reply.
    /// False when there is no relay (the in-app sheet is then the only way to answer).
    private static func askOnMessenger(_ message: String, timeout: TimeInterval, answer: @escaping (Bool) -> Void) -> Bool {
        let binary = FloatTelegramAlert.shared.binary
        guard FileManager.default.isExecutableFile(atPath: binary.path),
              FloatOwnerReplyAuth.loadOrCreateKey() != nil else { return false }
        DispatchQueue.global(qos: .userInitiated).async {
            let ids = FloatOwnerAsk.messageIDs(fromSendOutput: FloatOwnerAsk.send(binary: binary, message: message, file: nil) ?? "")
            guard !ids.isEmpty else {
                logger.error("assistant confirm: messenger send failed")
                return
            }
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                let text = FloatOwnerReplyAuth.readInbox()
                if let reply = FloatOwnerAsk.reply(inInbox: text, to: ids, key: FloatOwnerReplyAuth.loadOrCreateKey()) {
                    let yes = FloatAssistant.isYes(reply)
                    DispatchQueue.main.async { answer(yes) }
                    return
                }
                Thread.sleep(forTimeInterval: 1.5)
            }
        }
        return true
    }
}

/// The action guard for assistant panes (FloatAssistant.guardPlan / decide): browser_eval is refused; clicks,
/// drags, selects, accepted dialogs and submitting types are refused when the target reads like a guarded kind
/// without an approval, or when the target cannot be read or is inside an iframe (fail closed).
/// Other panes pass straight through. Main thread only.
enum FloatAssistantGuard {
    /// Calls `then(nil)` to go ahead or `then(message)` to refuse.
    static func check(tool: String, model: FloatBrowserModel, args: [String: Any], then: @escaping (String?) -> Void) {
        let paneID = model.paneID
        let role = FloatPaneRoleStore.shared.role(of: paneID)
        switch FloatAssistant.guardPlan(tool: tool, role: role, args: args) {
        case .pass:
            then(nil)
        case .refuse(let message):
            FloatEvents.record("assistant_guard_refused", paneID: paneID, fields: ["tool": tool, "kind": "eval", "mode": "refused"])
            then(message)
        case .check:
            read(tool: tool, model: model, args: args) { read in
                let decision = FloatAssistant.decide(role: role, read: read, config: FloatAssistant.configured(),
                                                     approvals: &FloatAssistantTools.approvals, pane: paneID, now: Date())
                switch decision {
                case .allow:
                    then(nil)
                case .refuse(let kind, let mode):
                    FloatEvents.record("assistant_guard_refused", paneID: paneID, fields: ["tool": tool, "kind": kind.rawValue, "mode": mode.rawValue])
                    then(FloatAssistant.refusalMessage(kind: kind, mode: mode))
                case .unclassified(let message):
                    FloatEvents.record("assistant_guard_refused", paneID: paneID, fields: ["tool": tool, "kind": "unclassified", "mode": "refused"])
                    then(message)
                }
            }
        }
    }

    /// Reads the target in the tools-only JS world (.defaultClient), never the page's own world.
    private static func read(tool: String, model: FloatBrowserModel, args: [String: Any],
                             done: @escaping (FloatAssistant.TargetRead) -> Void) {
        let webView = model.toolWebView
        switch tool {
        case "browser_dialog":
            // No pending dialog: the tool only reports that there is none.
            return done(.label(model.pendingDialog?.shown ?? ""))
        case "browser_click_at":
            return readPoint(webView, args["x"], args["y"], done: done)
        case "browser_drag":
            return readPoint(webView, args["from_x"], args["from_y"]) { from in
                readPoint(webView, args["to_x"], args["to_y"]) { to in done(combine(from, to)) }
            }
        default:
            break
        }
        let frame: WKFrameInfo?
        switch FloatBrowserControl.frameTarget(webView, args) {
        case .success(let found): frame = found
        case .failure(let error): return done(.unreadable(error.message))
        }
        var params = FloatBrowserControl.target(args)
        params["submitting"] = tool == "browser_type"
        params["agChoice"] = tool == "browser_select" ? (args["value"] as? String ?? "") : NSNull()
        run(webView, FloatBrowserControl.Scripts.locate + Scripts.helpers + Scripts.ofTarget, params, frame: frame, done: done)
    }

    private static func readPoint(_ webView: WKWebView, _ rawX: Any?, _ rawY: Any?, done: @escaping (FloatAssistant.TargetRead) -> Void) {
        guard let view = webView as? FloatWebView, view.bounds.width > 0,
              let x = (rawX as? NSNumber)?.doubleValue, let y = (rawY as? NSNumber)?.doubleValue,
              let point = view.viewPoint(screenshotX: x, y: y) else { return done(.unreadable("point is off the page")) }
        let params: [String: Any] = ["px": point.x, "py": point.y, "viewWidth": view.bounds.width]
        run(webView, Scripts.helpers + Scripts.atPoint, params, frame: nil, done: done)
    }

    /// Both ends of a drag: refused if either is a frame or unreadable, else both labels.
    private static func combine(_ a: FloatAssistant.TargetRead, _ b: FloatAssistant.TargetRead) -> FloatAssistant.TargetRead {
        switch (a, b) {
        case (.label(let x), .label(let y)): return .label(x + " " + y)
        case (.frame, _), (_, .frame): return .frame
        case (.unreadable(let reason), _), (_, .unreadable(let reason)): return .unreadable(reason)
        }
    }

    private static func run(_ webView: WKWebView, _ body: String, _ params: [String: Any], frame: WKFrameInfo?,
                            done: @escaping (FloatAssistant.TargetRead) -> Void) {
        webView.callAsyncJavaScript(body, arguments: params, in: frame, in: .defaultClient) { result in
            switch result {
            case .success(let value): done(FloatAssistant.TargetRead(scriptValue: value))
            case .failure(let error): done(.unreadable(FloatBrowserControl.jsErrorText(error)))
            }
        }
    }

    enum Scripts {
        /// What an element says: text, value (never a password), aria-label, title, alt, placeholder, tel: links.
        static let helpers = """
        const agText = n => {
          if (!n || !n.getAttribute) return '';
          const secret = n.tagName === 'INPUT' && (n.type || '').toLowerCase() === 'password';
          const href = (n.getAttribute('href') || '').toLowerCase();
          return [String(n.innerText || '').slice(0, 200), secret ? '' : String(n.value || '').slice(0, 100),
                  n.getAttribute('aria-label'), n.getAttribute('title'), n.getAttribute('alt'),
                  n.getAttribute('placeholder'), href.startsWith('tel:') ? href : ''].filter(Boolean).join(' ');
        };
        const agControl = n => (n && n.closest && n.closest('a,button,[role=button],[role=link],input,summary,[onclick]')) || n;

        """

        /// The target found by `locate` (`el`); with `submitting`, also its form's submit buttons; for a select
        /// (`agChoice`), its name and the chosen option instead of every option's text.
        static let ofTarget = """
        let agLabel;
        if (agChoice !== null && el.tagName === 'SELECT') {
          const option = [...el.options].find(o => o.value === agChoice || o.text.trim() === agChoice);
          agLabel = [el.getAttribute('aria-label'), el.getAttribute('title'), el.getAttribute('name'),
                     option ? option.text : agChoice].filter(Boolean).join(' ');
        } else {
          agLabel = agText(agControl(el));
        }
        if (submitting) {
          const form = el.form || (el.closest && el.closest('form'));
          if (form) for (const b of form.querySelectorAll('button:not([type=button]):not([type=reset]),input[type=submit]')) agLabel += ' ' + agText(b);
        }
        return { kind: 'label', label: agLabel.slice(0, 1000) };
        """

        /// The control under a view point (px, py) of a view `viewWidth` points wide, looking into open shadow
        /// roots. A frame there is another document (maybe another site): reported as `frame`, not read.
        static let atPoint = """
        const s = window.innerWidth / viewWidth;
        const x = px * s, y = py * s;
        let n = document.elementFromPoint(x, y);
        while (n && n.shadowRoot) {
          const inner = n.shadowRoot.elementFromPoint(x, y);
          if (!inner || inner === n) break;
          n = inner;
        }
        if (!n) return { kind: 'none' };
        if (['IFRAME', 'FRAME', 'OBJECT', 'EMBED'].includes(n.tagName)) return { kind: 'frame' };
        return { kind: 'label', label: agText(agControl(n)).slice(0, 1000) };
        """
    }
}

/// 「비서 칸 열기 / Open assistant pane」: a new tab running claude with the next free assistant role.
enum FloatAssistantLauncher {
    static let menuTitle = "비서 칸 열기 / Open assistant pane"
    static let paneName = "비서 / Assistant"

    @discardableResult
    static func open() -> Ghostty.SurfaceView? {
        let store = FloatPaneRoleStore.shared
        let taken = FloatControllerTools.allPanes().compactMap { store.role(of: $0.pane.id.uuidString) }
        let role = FloatAssistant.nextRole(taken: taken)
        let preset = FloatPreset(name: paneName, command: FloatPaneOpenRules.defaultCommand, folder: "~", profileID: nil)
        guard let surface = FloatPresetLauncher.launch(preset, target: .tab) else { return nil }
        store.set(surface.id.uuidString, role: role)
        FloatEvents.record("assistant_pane_opened", paneID: surface.id.uuidString, fields: ["role": role])
        return surface
    }
}
