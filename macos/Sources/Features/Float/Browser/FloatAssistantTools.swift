import AppKit
import OSLog
import WebKit

/// assistant_confirm: asks the user before an assistant pane does something that is `ask` in
/// ~/.config/floaterm/assistant, and on yes leaves a one-time approval (5 minutes) that the next guarded
/// click of that kind uses up. The question goes to an in-app sheet and, when the owner bot is
/// connected, to the owner on Telegram as well; the first answer wins (FloatOwnerQuestion). Main thread only.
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
            ask(paneID: callerPaneID, kind: kind, summary: String(summary.prefix(maxSummary)), timeout: timeout) { yes, via in
                FloatEvents.record("assistant_confirm", paneID: callerPaneID, fields: ["kind": kind.rawValue, "granted": yes])
                guard yes else {
                    return completion(.failure(.init(message: "사용자가 허락하지 않았어 (또는 답이 없었어; \(via)). 하지 말고 사용자에게 넘겨.")))
                }
                approvals.grant(pane: callerPaneID, kind: kind, now: Date())
                completion(.success(.init(text: "granted: \(kind.rawValue) 1회 승인 (5분 안에 다음 \(kind.rawValue) 클릭 한 번에 써져).")))
            }
        }
    }

    // MARK: Asking

    /// `done(yes, via)`: `via` says where the question went (for the refusal text).
    private static func ask(paneID: String, kind: FloatAssistant.Kind, summary: String, timeout: TimeInterval,
                            done: @escaping (Bool, String) -> Void) {
        var via = FloatOwnerBotText.askedConfirm(channels: .inAppOnly, botError: nil)
        let inApp = confirmSheet(kind: kind, summary: summary)
        let question = "[Floaterm 비서] \(kind.korean)(\(kind.rawValue)) 해도 돼?\n\(summary)\n(이 메시지에 예/아니 로 답장)"
        FloatOwnerQuestion.ask(paneID: paneID, inApp: inApp, botText: question,
                               timeout: min(max(timeout, 5), FloatOwnerAsk.maxReplyTimeout),
                               check: replyCheck,
                               mobile: .init(kind: .confirm, title: inApp.title, detail: inApp.message, choices: inApp.buttons, takesCode: false),
                               asked: { channels, error in via = FloatOwnerBotText.askedConfirm(channels: channels, botError: error) },
                               done: { answer in
                                   switch plan(answer, kind: kind) {
                                   case .grant: done(true, via)
                                   case .deny: done(false, via)
                                   case .confirmInApp:
                                       confirmLinkAnswerInApp(paneID: paneID, kind: kind, summary: summary) { done($0, via) }
                                   }
                               })
    }

    enum Plan: Equatable {
        case grant, deny, confirmInApp
    }

    /// Pure: what an answer means for `kind`. A yes over the external link (FloatOwnerLink) always
    /// needs one more in-app confirmation, whatever the kind: any program of the user can append to
    /// that inbox, so a send, post or sign-up must not ride on it either.
    static func plan(_ answer: FloatOwnerQuestion.Answer?, kind: FloatAssistant.Kind) -> Plan {
        guard isApproval(answer) else { return .deny }
        if case .link = answer { return .confirmInApp }
        return .grant
    }

    /// The safe in-app confirmation for an external yes: Deny is the default (Return), Allow has no
    /// key and waits a moment. The unit-test host denies by default.
    static func confirmLinkAnswerInApp(paneID: String, kind: FloatAssistant.Kind, summary: String,
                                      modal: FloatSafeAlert.Modal? = nil, done: @escaping (Bool) -> Void) {
        guard modal != nil || !FloatTerm.isUnitTestHost else { return done(false) }
        let alert = NSAlert()
        alert.messageText = "외부 연결로 허락이 왔어요. 여기서 한 번 더 확인해 주세요 / Confirm the external yes here"
        alert.informativeText = "\(kind.korean)(\(kind.rawValue))\n\(summary)\n\n"
            + "오너 봇 외부 연결의 답은 다른 프로그램이 쓸 수도 있어서, 이 앱에서 직접 허락해야 해요. / "
            + "External answers can be written by other programs, so they need your yes in Floaterm."
        alert.alertStyle = .warning
        let buttons = FloatSafeAlert.buttons(safe: "거절 / Deny", others: ["허락 / Allow"])
        FloatSafeAlert.add(buttons, to: alert)
        let yes: (NSApplication.ModalResponse) -> Bool = { $0 == .alertSecondButtonReturn }
        // A synthetic click can press 「허락」: it counts only after Touch ID or the Mac password.
        let gated: (Bool) -> Void = { allowed in
            FloatOwnerPresenceGate.confirm(allowed, reason: "외부 연결로 온 허락을 쓰려면 본인 확인이 필요해", done: done)
        }
        if modal == nil, let window = FloatControllerTools.surface(paneID)?.window ?? NSApp.mainWindow ?? NSApp.keyWindow {
            alert.beginSheetModal(for: window) { gated(yes($0)) }
            FloatSafeAlert.arm(alert)
        } else {
            (modal ?? .init()).runLater(alert) { gated(yes($0)) }
        }
    }

    /// The in-app sheet (pure): Deny is the neutral default (Return); Allow has no key.
    static func confirmSheet(kind: FloatAssistant.Kind, summary: String) -> FloatOwnerQuestion.InApp {
        FloatOwnerQuestion.InApp(title: "비서 확인 / Assistant confirm: \(kind.korean)", message: summary,
                                 buttons: ["허락 / Allow"], neutralButton: "거절 / Deny")
    }

    static let unclearHint = "허락/거절로 다시 답해 주세요."

    /// Pure: a Telegram reply is taken only when it is a clear yes or a clear no. Anything else
    /// keeps the question open (it never approves) and the owner is asked again until the timeout.
    static func replyCheck(_ text: String) -> FloatOwnerReplyCheck {
        FloatAssistant.isYes(text) || FloatAssistant.isNo(text) ? .accept : .retry(unclearHint)
    }

    /// Pure: the Allow button, or a yes word in the bot reply. Deny, closing and silence refuse.
    static func isApproval(_ answer: FloatOwnerQuestion.Answer?) -> Bool {
        switch answer {
        case .button(let index): index == 0
        case .bot(let text), .link(let text): FloatAssistant.isYes(text)
        case .typed, .dismissed, .none: false
        }
    }
}

/// The action guard for assistant panes (FloatAssistant.guardPlan / decide): browser_eval is refused; clicks,
/// drags, selects, accepted dialogs and submitting types are refused when the target reads like a guarded kind
/// without an approval, or when the target cannot be read or is inside an iframe (fail closed).
/// Other panes pass straight through. Main thread only.
enum FloatAssistantGuard {
    #if DEBUG
    /// Test hook: assistant modes per pane ID (uppercased), used instead of the user's config file.
    static var automationConfigs: [String: FloatAssistant.Config] = [:]
    #endif

    /// The assistant modes the guard applies in `paneID`.
    private static func config(paneID: String) -> FloatAssistant.Config {
        #if DEBUG
        if let injected = automationConfigs[paneID.uppercased()] { return injected }
        #endif
        return FloatAssistant.configured()
    }

    /// What the guard allowed: the label it judged and, for browser_click, a key under which the judged
    /// element is kept in the tools world (`Scripts.keepJudged`), so the native click can check that it
    /// clicks that same element with that same label.
    struct Judged: Equatable {
        let label: String
        let elementKey: String?
    }

    /// Calls `then(nil, judged)` to go ahead (`judged` nil when the pane is not guarded) or `then(message, nil)` to refuse.
    static func check(tool: String, model: FloatBrowserModel, args: [String: Any], then: @escaping (String?, Judged?) -> Void) {
        let paneID = model.paneID
        let role = FloatPaneRoleStore.shared.role(of: paneID)
        switch FloatAssistant.guardPlan(tool: tool, role: role, args: args) {
        case .pass:
            then(nil, nil)
        case .refuse(let message):
            FloatEvents.record("assistant_guard_refused", paneID: paneID, fields: ["tool": tool, "kind": "eval", "mode": "refused"])
            then(message, nil)
        case .check:
            let clicks: Set<String> = ["browser_click", "browser_click_at", "browser_upload_file"]
            let elementKey = clicks.contains(tool) ? UUID().uuidString : nil
            read(tool: tool, model: model, args: args, elementKey: elementKey) { read in
                let decision = FloatAssistant.decide(role: role, read: read, config: FloatAssistantGuard.config(paneID: paneID),
                                                     approvals: &FloatAssistantTools.approvals, pane: paneID, now: Date())
                switch decision {
                case .allow:
                    if case .label(let label) = read { return then(nil, Judged(label: label, elementKey: elementKey)) }
                    then(nil, nil)
                case .refuse(let kind, let mode):
                    FloatEvents.record("assistant_guard_refused", paneID: paneID, fields: ["tool": tool, "kind": kind.rawValue, "mode": mode.rawValue])
                    then(FloatAssistant.refusalMessage(kind: kind, mode: mode), nil)
                case .unclassified(let message):
                    FloatEvents.record("assistant_guard_refused", paneID: paneID, fields: ["tool": tool, "kind": "unclassified", "mode": "refused"])
                    then(message, nil)
                }
            }
        }
    }

    /// Reads the target in the tools-only JS world (.defaultClient), never the page's own world.
    private static func read(tool: String, model: FloatBrowserModel, args: [String: Any], elementKey: String?,
                             done: @escaping (FloatAssistant.TargetRead) -> Void) {
        let webView = model.toolWebView
        switch tool {
        case "browser_dialog":
            // No pending dialog: the tool only reports that there is none.
            return done(.label(model.pendingDialog?.shown ?? ""))
        case "browser_click_at":
            return readPoint(webView, args["x"], args["y"], keep: elementKey, done: done)
        case "browser_upload_file" where args["x"] != nil && args["y"] != nil:
            // The upload's own click goes to x/y (FloatBrowserUpload.upload): read that point.
            return readPoint(webView, args["x"], args["y"], keep: elementKey, done: done)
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
        params["agKeep"] = elementKey ?? NSNull()
        run(webView, FloatBrowserControl.Scripts.locate + Scripts.helpers + Scripts.keepJudged + Scripts.ofTarget, params, frame: frame, done: done)
    }

    /// `keep`: keeps the element read there under this key (Scripts.atPoint), for browser_click_at's own check.
    private static func readPoint(_ webView: WKWebView, _ rawX: Any?, _ rawY: Any?, keep: String? = nil,
                                  done: @escaping (FloatAssistant.TargetRead) -> Void) {
        guard let view = webView as? FloatWebView, view.bounds.width > 0,
              let x = (rawX as? NSNumber)?.doubleValue, let y = (rawY as? NSNumber)?.doubleValue,
              let point = view.viewPoint(screenshotX: x, y: y) else { return done(.unreadable("point is off the page")) }
        let params: [String: Any] = ["px": point.x, "py": point.y, "viewWidth": view.bounds.width, "agKeep": keep ?? NSNull()]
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

        /// Keeps the judged element (`el`) under `agKeep` in the tools world for the native click
        /// (FloatBrowserControl.Scripts.judgedCheck). Nothing is kept when `agKeep` is null.
        static let keepJudged = """
        if (agKeep !== null) {
          const kept = window.__floatJudged || (window.__floatJudged = new Map());
          // Kept for the native click and a possible script click after it; old keys are dropped in bulk.
          if (kept.size > 50) kept.clear();
          kept.set(agKeep, el);
        }

        """

        /// The target found by `locate` (`el`); with `submitting`, also its form's button-like controls (or a send
        /// mark when the Enter's effect can't be read, see below); for a select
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
          if (form) {
            // Every button-like control of the form (also ones tied to it by form=), whatever its type: a
            // chat's Send is often type=button and sends from a key handler. Reset buttons only clear the form.
            const controls = new Set([...form.querySelectorAll('button,input[type=submit],input[type=button],[role=button]'),
              ...[...form.elements].filter(n => n.tagName === 'BUTTON' || (n.tagName === 'INPUT' && ['submit', 'button'].includes((n.type || '').toLowerCase())))]);
            // A form counts as a send unless every control reads as a search word and none is unnamed: one named
            // button says nothing about an icon-only Send beside it, and a page can plant a hidden "Search".
            const agSearchWord = /^(search|find|filter|go|검색|찾기|필터|조회)$/i;
            let searchOnly = true, searches = 0;
            for (const b of controls) {
              if ((b.getAttribute('type') || '').toLowerCase() === 'reset') continue;
              const t = agText(b).trim();
              if (!t) { searchOnly = false; continue; }
              agLabel += ' ' + t;
              if (t.split(/\\s+/).every(w => agSearchWord.test(w))) searches++; else searchOnly = false;
            }
            // Only a single-line box can be a search box: a multi-line one (textarea, contenteditable) sends on Enter.
            const singleLine = el.tagName === 'INPUT' && !el.isContentEditable;
            if (!(singleLine && searchOnly && searches > 0)) agLabel += ' 보내기 send';
          }
          // No form: the Enter goes to the page's own key handler, which in chat, DM and comment
          // boxes sends. What it does can't be read, so it counts as a send (needs approval).
          else agLabel += ' 보내기 send';
          // Too long to read whole: the cut could drop the words that matter, so it counts as a send.
          if (agLabel.length > 1000) agLabel = agLabel.slice(0, 990) + ' 보내기 send';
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
        if (agKeep !== null) {
          // The exact element judged here, for the click's own check (FloatWebView ArmScripts.mark).
          const kept = window.__floatJudged || (window.__floatJudged = new Map());
          if (kept.size > 50) kept.clear();
          kept.set(agKeep, n);
        }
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
