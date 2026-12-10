import AppKit
import OSLog
import WebKit

/// Browser actions for the pane's own Claude (via the MCP helper).
/// Everything runs on the main thread.
enum FloatBrowserControl {
    private static let logger = Logger(subsystem: "do.float.term", category: "control")

    struct Output {
        var text: String
        var imagePath: String?
    }

    struct ControlError: Error {
        let message: String
        /// A screenshot that helps with the failure (e.g. an element not found).
        var imagePath: String?
    }

    typealias Completion = (Result<Output, ControlError>) -> Void

    private static let defaultTimeout: TimeInterval = 15
    private static let snapshotChars = 8_000
    private static let maxElements = 300

    static func run(tool: String, paneID: String, args: [String: Any], peer: FloatPeerAuth.Verdict, completion rawCompletion: @escaping Completion) {
        // Consult app-owned launch metadata, never the caller's environment or argv.
        if let reason = FloatClientAdapters.mcpRefusal(for: FloatControllerTools.surface(paneID)?.floatLaunch?.client) {
            return rawCompletion(.failure(.init(message: reason)))
        }
        // Every pane-scoped call needs that pane's kernel-verified identity (also for browser_*).
        guard peer == .allowed else {
            return denied(tool: tool, paneID: paneID, peer: peer, completion: rawCompletion)
        }
        guard let uuid = UUID(uuidString: paneID),
              (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: uuid) != nil else {
            return rawCompletion(.failure(.init(message: "이 패널을 Floaterm에서 찾을 수 없어 (FLOATTERM_PANE_ID 확인)")))
        }
        if FloatAvatarTools.handles(tool) {
            return FloatAvatarTools.run(tool: tool, callerPaneID: paneID, args: args, completion: rawCompletion)
        }
        if FloatPracticeTools.handles(tool) {
            return FloatPracticeTools.run(tool: tool, callerPaneID: paneID, args: args, completion: rawCompletion)
        }
        if FloatListTools.handles(tool) {
            return FloatListTools.run(tool: tool, callerPaneID: paneID, args: args, completion: rawCompletion)
        }
        if FloatRPGTools.handles(tool) {
            return FloatRPGTools.run(tool: tool, args: args, completion: rawCompletion)
        }
        if FloatChatTools.handles(tool) {
            return FloatChatTools.run(callerPaneID: paneID, args: args, completion: rawCompletion)
        }
        if FloatNoteTools.handles(tool) {
            return FloatNoteTools.run(tool: tool, callerPaneID: paneID, args: args, completion: rawCompletion)
        }
        if FloatScheduleTools.handles(tool) {
            return FloatScheduleTools.run(tool: tool, callerPaneID: paneID, args: args, completion: rawCompletion)
        }
        if FloatTodoMineTools.handles(tool) {
            return FloatTodoMineTools.run(tool: tool, callerPaneID: paneID, args: args, completion: rawCompletion)
        }
        if FloatChoiceTools.handles(tool) {
            return FloatChoiceTools.run(tool: tool, callerPaneID: paneID, args: args, completion: rawCompletion)
        }
        if tool == "alt_engine_info" {
            let wantsStatus = args["status"] as? Bool == true
            DispatchQueue.global(qos: .utility).async {
                let result: Result<Output, ControlError>
                do {
                    let text = try FloatAltEngine.configuredInfo(status: wantsStatus) { command in
                        FloatAltEngine.statusOutput(command: command) {
                            FloatMobileText.redact($0, scrub: { FloatSecretRegistry.shared.scrub($0) }).text
                        }
                    }
                    result = .success(.init(text: text))
                } catch {
                    result = .failure(.init(message: (error as? FloatAltEngine.ConfigError)?.localizedDescription
                                            ?? "alt_engine_invalid_config"))
                }
                DispatchQueue.main.async { rawCompletion(result) }
            }
            return
        }
        if FloatAssistantTools.handles(tool) {
            return FloatAssistantTools.run(tool: tool, callerPaneID: paneID, args: args, completion: rawCompletion)
        }
        if FloatProxyDecisionTools.handles(tool) {
            return FloatProxyDecisionTools.run(tool: tool, callerPaneID: paneID, args: args, completion: rawCompletion)
        }
        if FloatControllerTools.handles(tool) {
            return FloatControllerTools.run(tool: tool, callerPaneID: paneID, args: args, completion: rawCompletion)
        }
        let store = FloatBrowserStore.shared
        // Every browser tool output (text, errors, URL, title) is scrubbed of the
        // values browser_fill_secret filled from this pane, for the app session.
        // Events since the last call (popups, page moves, downloads) ride along.
        let completion: Completion = { result in
            let events = store.model(for: paneID)?.drainEvents() ?? []
            rawCompletion(scrubbed(withEvents(result, events)))
        }
        store.model(for: paneID)?.noteToolCall()

        switch tool {
        case "browser_open", "browser_navigate":
            // A local file outside page/document/media types, or in a hidden, Library or system
            // folder, never opens for an agent: its text would reach the snapshot or a download.
            if let target = (args["url"] as? String).flatMap(FloatBrowserModel.resolve),
               let refusal = FloatBrowserModel.agentFileRefusal(target) {
                return completion(.failure(.init(message: refusal)))
            }
            // Opened by Claude: closes by itself after the turn ends and an idle window
            // with no browser calls, unless keep=true or the user takes it over.
            let model = store.ensure(for: paneID, owner: .claude)
            model.noteToolCall()
            if args["keep"] as? Bool == true { model.keepOpen = true }
            let url = args["url"] as? String
            // Never take keyboard focus: the user may be typing in the terminal.
            FloatFocusKeeper.keep(paneID: paneID) { model.show(loadingHomeIfEmpty: url == nil, focusAddress: false) }
            if let url { model.load(url) }
            let reminder = tool == "browser_open" ? "\nDone with the browser → call browser_close." : ""
            waitForLoad(model, timeout: timeout(args)) { completion(.success(.init(text: state(model) + reminder))) }

        case "browser_state":
            guard let model = store.model(for: paneID) else { return completion(.success(.init(text: "브라우저가 닫혀 있어."))) }
            completion(.success(.init(text: state(model))))

        case "browser_hide":
            FloatFocusKeeper.keep(paneID: paneID) { store.model(for: paneID)?.isVisible = false }
            completion(.success(.init(text: "숨김")))

        case "browser_close":
            FloatFocusKeeper.keep(paneID: paneID) { store.close(for: paneID) }
            completion(.success(.init(text: "닫음 (메모리 해제)")))

        case "browser_open_external":
            guard let model = store.model(for: paneID) else { return completion(.failure(.init(message: "브라우저가 열려 있지 않아"))) }
            model.openExternally(withChrome: args["chrome"] as? Bool ?? false)
            completion(.success(.init(text: "외부 브라우저로 열었어: \(model.url?.absoluteString ?? "")")))

        case "browser_downloads":
            let lines = FloatDownloads.shared.items(for: paneID).map { item -> String in
                let status: String
                switch item.state {
                case .running: status = "진행 중 \(Int(item.fraction * 100))%"
                case .finished: status = "완료"
                case .failed(let reason): status = "실패: \(reason)"
                }
                let flag = item.agent && FloatDownloads.isExecutable(item.displayName) ? " (실행 파일, 열지 않음)" : ""
                return "- \(item.fileURL?.path ?? item.displayName) [\(status)]\(flag)"
            }
            completion(.success(.init(text: lines.isEmpty ? "다운로드 없음" : lines.joined(separator: "\n"))))

        case "preset_save_session":
            completion(FloatSessionPresetAction.fromTool(paneID: paneID, args: args))

        default:
            guard let model = store.model(for: paneID) else {
                return completion(.failure(.init(message: "브라우저가 열려 있지 않아. browser_open 먼저 호출해.")))
            }
            runPageTool(tool, model: model, args: args, completion: completion)
        }
    }

    /// Rejects a caller whose kernel-verified identity does not match the pane it claims.
    /// Logs only the reason and tool name; controller attempts also go to the event feed.
    private static func denied(tool: String, paneID: String, peer: FloatPeerAuth.Verdict, completion: @escaping Completion) {
        let reason = "\(peer)"
        logger.notice("control denied tool=\(tool, privacy: .public) reason=\(reason, privacy: .public)")
        if FloatControllerTools.handles(tool) {
            FloatEvents.record("controller_denied", paneID: paneID, fields: ["tool": tool, "reason": reason])
        }
        completion(.failure(.init(message: "호출한 쪽이 이 패널의 Claude가 아니라서 거부했어")))
    }

    static func runPageTool(_ tool: String, model: FloatBrowserModel, args: [String: Any], completion: @escaping Completion) {
        // While a held alert/confirm waits, the page's scripts are paused: answer it first.
        if let dialog = model.pendingDialog, tool != "browser_dialog" {
            return completion(.failure(.init(message: "페이지 대화상자가 답을 기다리고 있어 (\(dialog.shown)). browser_dialog 로 먼저 답해.")))
        }
        // Assistant panes: eval is refused; clicks, drags, selects, accepted dialogs and submits that read like a
        // purchase, send, post, sign-up, call or delete need the user's approval first, and targets that cannot
        // be read are refused (FloatAssistant.guardPlan). Other panes pass straight through.
        FloatAssistantGuard.check(tool: tool, model: model, args: args) { refusal, judged in
            if let refusal { return completion(.failure(.init(message: refusal))) }
            guard tool == "browser_dialog", let dialog = model.pendingDialog else {
                return performPageTool(tool, model: model, args: args, judged: judged, completion: completion)
            }
            let accept = args["accept"] as? Bool ?? true
            model.answerDialog(accept: accept, text: args["text"] as? String)
            afterAction(model, .success(.init(text: "\(dialog.kind) 에 \(accept ? "확인" : "취소")로 답했어")), args, completion)
        }
    }

    private static func performPageTool(_ tool: String, model: FloatBrowserModel, args: [String: Any],
                                        judged: FloatAssistantGuard.Judged?, completion: @escaping Completion) {
        let webView = model.toolWebView
        switch tool {
        case "browser_dialog":
            completion(.failure(.init(message: "기다리는 대화상자가 없어")))
        case "browser_back":
            webView.goBack()
            waitForLoad(model, timeout: timeout(args)) { completion(.success(.init(text: state(model)))) }
        case "browser_forward":
            webView.goForward()
            waitForLoad(model, timeout: timeout(args)) { completion(.success(.init(text: state(model)))) }
        case "browser_reload":
            webView.reload()
            waitForLoad(model, timeout: timeout(args)) { completion(.success(.init(text: state(model)))) }

        case "browser_snapshot":
            let maxChars = args["max_chars"] as? Int ?? snapshotChars
            guard case .success(let frame) = frameTarget(webView, args) else { return completion(frameTarget(webView, args).map { _ in .init(text: "") }) }
            // Page text and title are untrusted: scrubbed in the page before truncation
            // (a cut could leave part of a secret), and again on the way out.
            // Stored secrets (FloatStoredSecrets) never go into the page: they are masked on the way out (scrubbed).
            evaluate(webView, Scripts.snapshot, ["maxChars": maxChars, "maxElements": maxElements,
                                                 "secrets": FloatSecretRegistry.shared.maskForms], frame: frame) { result in
                completion(result.map { .init(text: $0.text + framesNote(webView, current: frame), imagePath: $0.imagePath) })
            }

        case "browser_click":
            clickTarget(model: model, args: args, judged: judged, completion: completion)

        case "browser_upload_file":
            upload(model: model, args: args, judged: judged, completion: completion)

        case "browser_type":
            let completion = notFoundHelp(model, completion)
            var params = target(args)
            params["typed"] = args["text"] as? String ?? ""
            params["submit"] = args["submit"] as? Bool ?? false
            params["clear"] = args["clear"] as? Bool ?? true
            guard case .success(let frame) = frameTarget(webView, args) else { return completion(frameTarget(webView, args).map { _ in .init(text: "") }) }
            evaluateUnlessDialog(model, webView, Scripts.locate + Scripts.quiet + Scripts.fill + Scripts.type, params, frame: frame) { result in
                afterAction(model, result, args, completion)
            }

        case "browser_inspect":
            inspect(model: model, args: args, completion: completion)

        case "browser_click_at", "browser_drag":
            pointerTool(tool, model: model, args: args, judged: judged, completion: completion)

        case "browser_ask_owner":
            askOwner(model: model, args: args, completion: completion)

        case "browser_owner_reply":
            let wait = (args["timeout_ms"] as? Double).map { $0 / 1000 } ?? FloatOwnerAsk.defaultReplyTimeout
            FloatOwnerAsk.waitForReply(paneID: model.paneID, timeout: wait) { result in
                completion(result.map { .init(text: "오너 답: " + $0) })
            }

        case "browser_fill_secret":
            fillSecret(model: model, args: args, completion: completion)

        case "browser_select":
            var params = target(args)
            params["value"] = args["value"] as? String ?? ""
            guard case .success(let frame) = frameTarget(webView, args) else { return completion(frameTarget(webView, args).map { _ in .init(text: "") }) }
            evaluateUnlessDialog(model, webView, Scripts.locate + Scripts.select, params, frame: frame, completion: completion)

        case "browser_scroll":
            let params: [String: Any] = ["dy": args["dy"] as? Double ?? 600, "dx": args["dx"] as? Double ?? 0]
            evaluate(webView, "window.scrollBy(dx, dy); return 'scrollY=' + Math.round(window.scrollY);", params, completion: completion)

        case "browser_eval":
            guard let script = args["script"] as? String else { return completion(.failure(.init(message: "script 필요"))) }
            runEval(script, model: model, completion: completion)

        case "browser_wait":
            wait(for: args["text"] as? String, model: model, timeout: timeout(args), completion: completion)

        case "browser_screenshot":
            // A secret in a visible (non-password) field would show up in the image.
            secretGuard(webView) { guarded in
                guard !guarded.visibleText else {
                    return completion(.failure(.init(message: "비밀 값을 채운 텍스트 필드가 페이지에 있어서 스크린샷은 막혀 있어. 제출하거나 페이지를 이동한 뒤에 찍어.")))
                }
                screenshot(webView, completion: completion)
            }

        default:
            completion(.failure(.init(message: "알 수 없는 도구: \(tool)")))
        }
    }

    /// browser_click: a real click when the target is on screen, else a script click.
    /// `judged`: what the assistant guard allowed; the click goes only to that element with that label.
    static func clickTarget(model: FloatBrowserModel, args: [String: Any], judged: FloatAssistantGuard.Judged? = nil,
                            completion: @escaping Completion) {
        let webView = model.toolWebView
        // A target that is not found comes back with on-screen candidates (and a screenshot).
        let completion = notFoundHelp(model, completion)
        guard case .success(let frame) = frameTarget(webView, args) else { return completion(frameTarget(webView, args).map { _ in .init(text: "") }) }
        let params = judgedParams(target(args), judged)
        let scripted = { evaluateUnlessDialog(model, webView, Scripts.locate + Scripts.judgedCheck + Scripts.quiet + Scripts.click, params, frame: frame) { result in
            afterAction(model, result, args, completion)
        } }
        // In another site's frame the element's page position is not known: script click.
        guard frame == nil, args["native"] as? Bool ?? true, let view = webView as? FloatWebView else { return scripted() }
        nativeClick(view, target(args), judged: judged) { result in
            // Not clickable natively (no window, covered element): the script click.
            guard let result else { return scripted() }
            afterAction(model, result, args, completion)
        }
    }

    /// Reads the secret off the main thread (a keychain read may wait on a prompt),
    /// checks the page origin against the secret's allowed origin, then fills it
    /// into a password/text input. The value is passed as a JS argument and never
    /// appears in the result, a log line, or an event. The result is fixed text:
    /// no URL, title or page-controlled strings, and no wait for navigation.
    private static func fillSecret(model: FloatBrowserModel, args: [String: Any], completion: @escaping Completion) {
        let source: FloatSecretSource.Source
        switch FloatSecretSource.parse(args) {
        case .failure(let failure): return completion(.failure(.init(message: failure.message)))
        case .success(let parsed): source = parsed
        }
        // The popup (sign-in window) or the page: checked and filled in the same view.
        let webView = model.toolWebView
        if webView.isLoading { return completion(.failure(.init(message: loadingRefusal))) }
        DispatchQueue.global(qos: .userInitiated).async {
            let read = FloatSecretSource.read(source)
            DispatchQueue.main.async {
                if webView.isLoading { return completion(.failure(.init(message: loadingRefusal))) }
                let secret: FloatSecretSource.Secret
                switch read {
                case .failure(let failure):
                    logger.notice("fill_secret refused: \(failure.message, privacy: .public)")
                    return completion(.failure(.init(message: failure.message)))
                case .success(let found): secret = found
                }
                if let refusal = fillRefusal(origin: secret.origin, isLoading: false) {
                    return completion(.failure(.init(message: refusal)))
                }
                // A first check on the committed URL (or, for a sign-in form in another site's
                // iframe, on that frame's WebKit-reported origin); the fill script checks
                // location.origin again inside the same call, so a navigation in between fills nothing.
                let pageOrigin = FloatSecretSource.origin(of: webView.url)
                let frame = pageOrigin == secret.origin ? nil : FloatBrowserFrames.shared.frame(in: webView, origin: secret.origin)
                guard pageOrigin == secret.origin || frame != nil else {
                    logger.notice("fill_secret refused: origin mismatch")
                    let frames = FloatBrowserFrames.shared.origins(in: webView)
                    return completion(.failure(.init(message: "이 페이지 origin(\(pageOrigin ?? "없음"))도, 페이지 안 프레임(\(frames.isEmpty ? "없음" : frames.joined(separator: ", ")))도 이 비밀 값의 허용 origin(\(secret.origin))이 아니라서 아무것도 안 채웠어")))
                }
                // Remember first, so even an error text is scrubbed of the value (and of its date form).
                FloatSecretRegistry.shared.record(origin: secret.origin, value: secret.value)
                if let dateForm = FloatSecretSource.dateForm(secret.value) {
                    FloatSecretRegistry.shared.record(origin: secret.origin, value: dateForm)
                }
                var params = target(args)
                params["secret"] = secret.value
                params["origin"] = secret.origin
                params["inFrame"] = frame != nil
                params["allowEmail"] = FloatSecretSource.emailFieldAllowed(source)
                evaluate(webView, Scripts.locate + Scripts.quiet + Scripts.fill + Scripts.fillSecret, params, frame: frame) { result in
                    switch result {
                    case .failure(let error):
                        completion(.failure(.init(message: error.message)))
                    case .success(let output):
                        // Screenshots and the visible-secret guard look into this frame from now on.
                        if frame != nil { FloatBrowserFrames.shared.noteFilled(in: webView, origin: secret.origin) }
                        // The script returns a field kind; only allowlisted tags are reported.
                        let tag = FloatSecretSource.tag(forKind: output.text) ?? "input"
                        completion(.success(.init(text: FloatSecretSource.resultText(chars: secret.value.count, tag: tag))))
                    }
                }
            }
        }
    }

    static let loadingRefusal = "페이지가 로딩 중이라 거부했어 (어느 페이지에서 돌지 확정이 안 돼). browser_wait 로 로딩이 끝난 뒤 다시 불러."

    /// Why browser_eval must not run now, or nil. `filledHere`: this pane filled a
    /// secret into the page's origin (page storage outlives a document).
    static func evalRefusal(isLoading: Bool, onPage: Bool, filledHere: Bool) -> String? {
        if isLoading { return loadingRefusal }
        if onPage || filledHere {
            return "이 origin 에 browser_fill_secret 으로 비밀 값을 채워서 (어느 패널에서든), 이 origin 에서는 browser_eval 이 Floaterm 을 다시 켤 때까지 막혀 있어. browser_snapshot 같은 다른 도구를 써."
        }
        return nil
    }

    /// Why browser_fill_secret must not fill into `origin` now, or nil.
    static func fillRefusal(origin: String, isLoading: Bool, registry: FloatSecretRegistry = .shared) -> String? {
        if isLoading { return loadingRefusal }
        if registry.evalRan(origin: origin) {
            return "\(origin) 에서 browser_eval 이 돈 적이 있어서 browser_fill_secret 을 거부했어 (eval 이 남긴 코드가 값을 가로챌 수 있어. 웹사이트 데이터는 모든 패널이 같이 써). Floaterm 을 다시 시작한 뒤에 채워."
        }
        return nil
    }

    /// The page-world call may run only on the document the check saw: same
    /// navigation count and nothing loading.
    static func evalMayRun(tokenAtCheck: Int, tokenNow: Int, isLoading: Bool,
                           checkedOrigin: String?, currentOrigin: String?) -> Bool {
        tokenAtCheck == tokenNow && !isLoading && checkedOrigin == currentOrigin
    }

    /// browser_eval in two calls, the agent's script never spliced into guard code:
    /// 1. the tools' isolated world reads location and the filled-field state, and
    ///    the origin is checked against the registry (the page cannot fake these);
    /// 2. if the navigation count and the origin did not move, the page world runs
    ///    the script as its own function body via callAsyncJavaScript (WebKit
    ///    injection, so page CSP without 'unsafe-eval' does not block it).
    /// The origin is recorded first, so later fills into it are refused.
    private static func runEval(_ script: String, model: FloatBrowserModel, completion: @escaping Completion) {
        // Popups are sign-in windows of other sites: no agent code runs there.
        guard model.toolWebView === model.webView else {
            return completion(.failure(.init(message: "팝업 창이 열려 있는 동안엔 browser_eval 을 안 돌려. 팝업을 끝내거나 닫은 뒤에 불러.")))
        }
        let webView = model.webView
        let registry = FloatSecretRegistry.shared
        if let refusal = evalRefusal(isLoading: webView.isLoading, onPage: false, filledHere: false) {
            return completion(.failure(.init(message: refusal)))
        }
        let token = model.navigationCount
        webView.callAsyncJavaScript(Scripts.evalCheck, arguments: ["blocked": registry.filledOrigins], in: nil, in: .defaultClient) { result in
            guard case .success(let value) = result, let check = value as? [String: Any],
                  let pageOrigin = check["origin"] as? String else {
                return completion(.failure(.init(message: "browser_eval 을 확인하지 못해서 안 돌렸어. 다시 불러.")))
            }
            let onPage = check["onPage"] as? Bool ?? true
            let blocked = check["blocked"] as? Bool ?? true
            let checkedOrigin = FloatSecretSource.normalizedOrigin(pageOrigin)
            let filledHere = blocked || registry.hasFilled(origin: checkedOrigin)
            if let refusal = evalRefusal(isLoading: webView.isLoading, onPage: onPage, filledHere: filledHere) {
                return completion(.failure(.init(message: refusal)))
            }
            guard evalMayRun(tokenAtCheck: token, tokenNow: model.navigationCount, isLoading: webView.isLoading,
                             checkedOrigin: checkedOrigin, currentOrigin: FloatSecretSource.origin(of: webView.url)) else {
                return completion(.failure(.init(message: "확인하는 사이에 페이지가 바뀌어서 browser_eval 을 안 돌렸어. 다시 불러.")))
            }
            if let checkedOrigin { registry.recordEval(origin: checkedOrigin) }
            evaluate(webView, Scripts.evalBody(script, checkedOrigin: pageOrigin), [:], world: .page, completion: completion)
        }
    }

    struct SecretGuard {
        /// A field browser_fill_secret filled is still in the page.
        var onPage = false
        /// ...and at least one of them shows its value (not a password field).
        var visibleText = false
    }

    /// Asks the tools' own JS world (the page cannot touch it) whether a filled
    /// secret is still on the page. Fails closed when the check itself fails.
    /// The page, then every frame a secret was filled into. The page failing to answer
    /// counts as guarded; a frame that is gone holds nothing to show.
    static func secretGuard(_ webView: WKWebView, done: @escaping (SecretGuard) -> Void) {
        let frames = FloatBrowserFrames.shared.filledFrames(in: webView)
        func check(_ index: Int, _ sum: SecretGuard) {
            guard index <= frames.count else { return done(sum) }
            let frame = index == 0 ? nil : frames[index - 1]
            webView.callAsyncJavaScript(Scripts.secretGuard, arguments: [:], in: frame, in: .defaultClient) { result in
                guard case .success(let value) = result, let flags = value as? [String: Any] else {
                    return check(index + 1, frame == nil ? .init(onPage: true, visibleText: true) : sum)
                }
                check(index + 1, .init(onPage: sum.onPage || flags["onPage"] as? Bool ?? true,
                                       visibleText: sum.visibleText || flags["visibleText"] as? Bool ?? true))
            }
        }
        check(0, .init(onPage: false, visibleText: false))
    }

    /// The frame a tool's `frame` argument names (nil = the page), or why there is none.
    static func frameTarget(_ webView: WKWebView, _ args: [String: Any]) -> Result<WKFrameInfo?, ControlError> {
        guard let raw = args["frame"] as? String, !raw.isEmpty else { return .success(nil) }
        if let frame = FloatBrowserFrames.shared.frame(in: webView, origin: raw) { return .success(frame) }
        let known = FloatBrowserFrames.shared.origins(in: webView)
        return .failure(.init(message: "그 origin(\(raw))의 프레임이 지금 페이지에 없어. 있는 프레임: \(known.isEmpty ? "없음" : known.joined(separator: ", "))"))
    }

    /// Snapshot footer: where the agent is, and which other-site frames it can enter.
    static func framesNote(_ webView: WKWebView, current: WKFrameInfo?) -> String {
        let known = FloatBrowserFrames.shared.origins(in: webView)
        if let current { return "\n\n(이 내용은 프레임 \(FloatBrowserFrames.origin(of: current)) 안이야. click·type 에도 같은 frame 을 줘.)" }
        guard !known.isEmpty else { return "" }
        return "\n\n## Other-site frames (snapshot/click/type with frame=<origin>; browser_fill_secret finds them by itself)\n"
            + known.map { "- " + $0 }.joined(separator: "\n")
    }

    static func withEvents(_ result: Result<Output, ControlError>, _ events: [String]) -> Result<Output, ControlError> {
        switch result {
        case .success(let output):
            return .success(.init(text: FloatBrowserEvents.appended(to: output.text, events), imagePath: output.imagePath))
        case .failure(let error):
            return .failure(.init(message: FloatBrowserEvents.appended(to: error.message, events), imagePath: error.imagePath))
        }
    }

    static func scrubbed(_ result: Result<Output, ControlError>, registry: FloatSecretRegistry = .shared,
                         stored: [String] = FloatStoredSecrets.shared.values()) -> Result<Output, ControlError> {
        // Filled secrets, then values saved in ~/.config that a page may already show (FloatStoredSecrets).
        // Parts the page left long are masked first and cut after (FloatTextCuts), then the whole text again.
        let mask = { (text: String) in FloatSecretSource.scrub(registry.scrub(text), secrets: stored) }
        let tail = stored.map(\.count).max() ?? 0
        let clean = { (text: String) in mask(FloatTextCuts.finish(text, tail: tail, clean: mask)) }
        switch result {
        case .success(let output):
            return .success(.init(text: clean(output.text), imagePath: output.imagePath))
        case .failure(let error):
            return .failure(.init(message: clean(error.message), imagePath: error.imagePath))
        }
    }

    // MARK: Helpers

    private static func timeout(_ args: [String: Any]) -> TimeInterval {
        (args["timeout_ms"] as? Double).map { $0 / 1000 } ?? defaultTimeout
    }

    static func target(_ args: [String: Any]) -> [String: Any] {
        [
            "ref": (args["ref"] as? Int).map(String.init) ?? (args["ref"] as? String) ?? "",
            "selector": args["selector"] as? String ?? "",
            "text": args["text_match"] as? String ?? "",
        ]
    }

    static func state(_ model: FloatBrowserModel) -> String {
        var lines = [
            "URL: \(model.url?.absoluteString ?? "(없음)")",
            "Title: \(model.title)",
            "Loading: \(model.isLoading)",
            "Visible: \(model.isVisible)",
        ]
        if let error = model.lastError { lines.append("Error: \(error)") }
        let frames = FloatBrowserFrames.shared.origins(in: model.toolWebView)
        if !frames.isEmpty { lines.append("Frames: \(frames.joined(separator: ", ")) (tools take frame=<origin>)") }
        if model.hasPopup {
            let popup = model.popupURL?.absoluteString ?? "about:blank"
            lines.append("Popup: \(popup) (page tools act in this popup until it closes)")
        }
        if let dialog = model.pendingDialog { lines.append("Dialog: \(dialog.shown) (answer with browser_dialog)") }
        return lines.joined(separator: "\n")
    }

    /// Give navigations triggered by a click/submit a moment to start, then wait.
    private static func afterAction(_ model: FloatBrowserModel, _ result: Result<Output, ControlError>, _ args: [String: Any], _ completion: @escaping Completion) {
        guard case .success(let output) = result else { return completion(result) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            waitForLoad(model, timeout: timeout(args)) {
                completion(.success(.init(text: output.text + "\n\n" + state(model))))
            }
        }
    }

    private static func waitForLoad(_ model: FloatBrowserModel, timeout: TimeInterval, done: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(timeout)
        func poll() {
            if !model.toolWebView.isLoading || Date() > deadline { return done() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: poll)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: poll)
    }

    private static func wait(for text: String?, model: FloatBrowserModel, timeout: TimeInterval, completion: @escaping Completion) {
        let deadline = Date().addingTimeInterval(timeout)
        func poll() {
            guard !model.toolWebView.isLoading else { return retry() }
            guard let text, !text.isEmpty else { return completion(.success(.init(text: state(model)))) }
            model.toolWebView.callAsyncJavaScript(
                Scripts.waitText, arguments: ["needle": text, "secrets": FloatSecretRegistry.shared.maskForms],
                in: nil, in: .defaultClient) { result in
                if case .success(let value) = result, value as? Bool == true {
                    completion(.success(.init(text: "찾음: \(text)\n" + state(model))))
                } else {
                    retry()
                }
            }
        }
        func retry() {
            if Date() > deadline { return completion(.failure(.init(message: "시간 초과 (\(Int(timeout))초)\n" + state(model)))) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: poll)
        }
        poll()
    }

    /// Clicks or drags at screenshot pixels with real mouse events: reaches what
    /// selectors cannot, such as a check box inside another site's frame.
    /// `judged`: what the assistant guard allowed at the point; browser_click_at clicks only that label.
    static func pointerTool(_ tool: String, model: FloatBrowserModel, args: [String: Any], judged: FloatAssistantGuard.Judged? = nil,
                            completion: @escaping Completion) {
        guard let view = model.toolWebView as? FloatWebView, view.window != nil else {
            return completion(.failure(.init(message: "브라우저가 화면에 없어서 마우스 입력을 보낼 수 없어. browser_open 으로 다시 띄워.")))
        }
        let number = { (key: String) in (args[key] as? NSNumber)?.doubleValue }
        let outside = "좌표가 페이지 밖이야. browser_screenshot 결과의 픽셀 좌표를 써."
        if tool == "browser_click_at" {
            guard let x = number("x"), let y = number("y"), let point = view.viewPoint(screenshotX: x, y: y) else {
                return completion(.failure(.init(message: outside)))
            }
            return view.sendToolClick(at: point, expectedLabel: judged?.label, expectedElementKey: judged?.elementKey) { result in
                switch result {
                case .sent: afterAction(model, .success(.init(text: "clicked at \(Int(x)),\(Int(y)) (native)")), args, completion)
                case .noWindow: completion(.failure(.init(message: outside)))
                case .aborted(let reason): completion(.failure(.init(message: abortedClick(reason))))
                }
            }
        }
        guard let fx = number("from_x"), let fy = number("from_y"), let tx = number("to_x"), let ty = number("to_y"),
              let from = view.viewPoint(screenshotX: fx, y: fy), let to = view.viewPoint(screenshotX: tx, y: ty) else {
            return completion(.failure(.init(message: outside)))
        }
        let duration = min(max(number("duration_ms") ?? 600, 50), 5_000) / 1000
        let steps = max(Int(hypot(to.x - from.x, to.y - from.y) / 8), 5)
        view.sendToolDrag(from: from, to: to, steps: steps, duration: duration) { sent in
            guard sent else { return completion(.failure(.init(message: outside))) }
            afterAction(model, .success(.init(text: "dragged \(Int(fx)),\(Int(fy)) → \(Int(tx)),\(Int(ty)) (native)")), args, completion)
        }
    }

    /// Shows the visible page (with a pixel grid) and a question to the owner (in-app sheet, plus
    /// the owner bot when connected). Refused like browser_screenshot while a filled secret is visible.
    private static func askOwner(model: FloatBrowserModel, args: [String: Any], completion: @escaping Completion) {
        guard let question = (args["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty else {
            return completion(.failure(.init(message: "question 필요")))
        }
        let webView = model.toolWebView
        secretGuard(webView) { guarded in
            guard !guarded.visibleText else {
                return completion(.failure(.init(message: "비밀 값을 채운 텍스트 필드가 페이지에 있어서 오너에게 화면을 보낼 수 없어.")))
            }
            webView.takeSnapshot(with: nil) { image, _ in
                guard let tiff = image?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else {
                    return completion(.failure(.init(message: "스크린샷 실패")))
                }
                if let view = webView as? FloatWebView, view.bounds.width > 0 {
                    view.screenshotScale = CGFloat(rep.pixelsWide) / view.bounds.width
                }
                let host = model.url?.host
                let kind = FloatOwnerAsk.MobileKind(rawValue: args["kind"] as? String ?? "") ?? .captcha
                FloatOwnerAsk.ask(paneID: model.paneID, question: question, host: host, screenshot: rep, kind: kind) { result in
                    completion(result.map { .init(text: $0.text, imagePath: $0.path) })
                }
            }
        }
    }

    /// Finds the target (Scripts.point) and clicks its center with real mouse events.
    /// Completes with nil when that is not possible (no window, element covered or
    /// off screen), so the caller can fall back to the script click.
    /// With `judged`, a target that is no longer the element the guard judged (or reads differently) is a
    /// failure, never the script click.
    static func nativeClick(_ view: FloatWebView, _ target: [String: Any], judged: FloatAssistantGuard.Judged? = nil,
                            completion: @escaping (Result<Output, ControlError>?) -> Void) {
        guard view.window != nil else { return completion(nil) }
        view.callAsyncJavaScript(Scripts.locate + Scripts.judgedCheck + Scripts.point, arguments: judgedParams(target, judged),
                                 in: nil, in: .defaultClient) { result in
            switch result {
            case .failure(let error):
                completion(.failure(.init(message: jsErrorText(error))))
            case .success(let value):
                guard let info = value as? [String: Any], info["hit"] as? Bool == true,
                      let point = viewPoint(info, in: view) else { return completion(nil) }
                view.sendToolClick(at: point, expectedLabel: judged?.label) { result in
                    switch result {
                    case .sent: completion(.success(.init(text: "clicked \(info["label"] as? String ?? "") (native)")))
                    case .noWindow: completion(nil)
                    // Not the script click: it would look the target up again, maybe on another page.
                    case .aborted(let reason): completion(.failure(.init(message: abortedClick(reason))))
                    }
                }
            }
        }
    }

    /// A native click stopped between its arming move and the click (FloatWebView.ToolClickResult.aborted).
    static func abortedClick(_ reason: String) -> String {
        "클릭 직전에 화면이 바뀌어서 누르지 않았어 (\(reason)). browser_snapshot 으로 다시 확인하고 눌러."
    }

    /// Script arguments for Scripts.judgedCheck: `target` plus the guard's element key and label (null when unguarded).
    static func judgedParams(_ target: [String: Any], _ judged: FloatAssistantGuard.Judged?) -> [String: Any] {
        var params = target
        params["judgedKey"] = judged?.elementKey ?? NSNull()
        params["judgedLabel"] = judged?.label ?? NSNull()
        return params
    }

    /// Page point (CSS px in the visual viewport) to view coordinates, top-left origin.
    static func viewPoint(_ info: [String: Any], in view: NSView) -> CGPoint? {
        guard let x = (info["x"] as? NSNumber)?.doubleValue, let y = (info["y"] as? NSNumber)?.doubleValue,
              let width = (info["width"] as? NSNumber)?.doubleValue, width > 0 else { return nil }
        let scale = view.bounds.width / width
        let point = CGPoint(x: x * scale, y: y * scale)
        return view.bounds.contains(point) ? point : nil
    }

    /// `evaluate` for scripts that act on the page: a handler that opens an alert or
    /// confirm keeps the call from returning until it is answered, so a dialog held
    /// meanwhile ends the call early (a late result is dropped).
    static func evaluateUnlessDialog(_ model: FloatBrowserModel, _ webView: WKWebView, _ body: String, _ args: [String: Any],
                                     frame: WKFrameInfo? = nil, completion: @escaping Completion) {
        var finished = false
        let finish: Completion = { result in
            guard !finished else { return }
            finished = true
            completion(result)
        }
        evaluate(webView, body, args, frame: frame, completion: finish)
        func watch() {
            guard !finished else { return }
            if let dialog = model.pendingDialog {
                return finish(.success(.init(text: "페이지 대화상자가 떴어 (\(dialog.shown)). browser_dialog 로 답해.")))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: watch)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: watch)
    }

    static func evaluate(_ webView: WKWebView, _ body: String, _ args: [String: Any], world: WKContentWorld = .defaultClient,
                         frame: WKFrameInfo? = nil, completion: @escaping Completion) {
        webView.callAsyncJavaScript(body, arguments: args, in: frame, in: world) { result in
            switch result {
            case .success(let value):
                completion(.success(.init(text: describe(value))))
            case .failure(let error):
                completion(.failure(.init(message: jsErrorText(error))))
            }
        }
    }

    /// The message the page script threw (WebKit's description only says an
    /// exception occurred), else WebKit's description.
    static func jsErrorText(_ error: Error) -> String {
        let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
        return "JS 오류: " + ((message?.isEmpty == false ? message : nil) ?? error.localizedDescription)
    }

    private static func describe(_ value: Any?) -> String {
        switch value {
        case nil, is NSNull: return "undefined"
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default:
            if let value, JSONSerialization.isValidJSONObject(value),
               let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted]) {
                return String(decoding: data, as: UTF8.self)
            }
            return String(describing: value!)
        }
    }

    static func screenshot(_ webView: WKWebView, completion: @escaping Completion) {
        webView.takeSnapshot(with: nil) { image, error in
            guard let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else {
                return completion(.failure(.init(message: "스크린샷 실패: \(error?.localizedDescription ?? "알 수 없음")")))
            }
            // browser_click_at / browser_drag take this image's pixels.
            if let view = webView as? FloatWebView, view.bounds.width > 0 {
                view.screenshotScale = CGFloat(rep.pixelsWide) / view.bounds.width
            }
            let dir = FloatPaths.supportDirectory.appendingPathComponent("screenshots", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("shot-\(Int(Date().timeIntervalSince1970 * 1000)).png")
            do {
                try png.write(to: url)
                completion(.success(.init(text: url.path + "\n\(rep.pixelsWide)x\(rep.pixelsHigh) px (browser_click_at / browser_drag use these pixels)", imagePath: url.path)))
            } catch {
                completion(.failure(.init(message: "스크린샷 저장 실패: \(error.localizedDescription)")))
            }
        }
    }

    /// Page scripts. Arguments arrive as JS variables (no string splicing).
    enum Scripts {
        /// Elements tools can target. Pages that attach click handlers in code (React)
        /// often mark a plain div only with cursor:pointer or tabindex; those count too:
        /// the outermost element of a pointer area, unless it wraps a regular control.
        static let clickable = """
        const interactiveSelector = 'a[href],button,input,select,textarea,[role=button],[role=link],[role=checkbox],[role=radio],[role=tab],[role=menuitem],[role=option],[contenteditable=true],summary,[onclick]';
        const looksClickable = node => {
          const tabindex = node.getAttribute('tabindex');
          if (tabindex !== null && Number(tabindex) >= 0) return true;
          if (getComputedStyle(node).cursor !== 'pointer') return false;
          const parent = node.parentElement;
          return !parent || getComputedStyle(parent).cursor !== 'pointer';
        };
        // The page plus every open shadow root and same-origin frame document in it.
        const allRoots = () => {
          const roots = [document];
          for (let i = 0; i < roots.length && roots.length < 200; i++) {
            for (const node of roots[i].querySelectorAll('*')) {
              if (node.shadowRoot) roots.push(node.shadowRoot);
              if (node.tagName === 'IFRAME' || node.tagName === 'FRAME') {
                try { const doc = node.contentDocument; if (doc && doc.documentElement) roots.push(doc); } catch (e) {}
              }
            }
          }
          return roots;
        };
        // Shortening is left to Swift (FloatTextCuts), which masks stored secrets first: a cut made here could
        // keep the start of one. Marker characters a page shows are dropped so it cannot fake a part.
        const cut = (s, limit, note) => {
          const t = String(s).replace(/[\\uE000-\\uE002]/g, ''), keep = t.slice(0, limit + \(FloatTextCuts.pad));
          return '\\uE000' + limit + ',' + (t.length > keep.length ? 1 : 0) + ',' + (note ? 1 : 0) + '\\uE001' + keep + '\\uE002';
        };
        const queryAll = sel => allRoots().flatMap(root => [...root.querySelectorAll(sel)]);
        const extraClickables = () => {
          const found = [];
          let seen = 0;
          for (const root of allRoots()) {
            const all = root.querySelectorAll('*');
            for (let i = 0; i < all.length && seen < 8000; i++, seen++) {
              const node = all[i];
              if (node.closest(interactiveSelector) || node.querySelector(interactiveSelector)) continue;
              if (node === node.ownerDocument.body || node === node.ownerDocument.documentElement) continue;
              if (looksClickable(node)) found.push(node);
            }
          }
          return found;
        };

        """

        static let snapshot = clickable + """
        const visible = el => { const r = el.getBoundingClientRect(); if (r.width <= 0 || r.height <= 0) return false;
          const s = getComputedStyle(el); return s.visibility !== 'hidden' && s.display !== 'none'; };
        // Never print the value of a password field or of a field browser_fill_secret filled.
        const masks = typeof secrets === 'undefined' ? [] : (secrets || []);
        const scrub = s => masks.reduce((t, x) => x ? t.split(x).join('•••') : t, String(s));
        // While a secret is remembered, URLs lose their query and fragment.
        const bareURL = u => masks.length ? String(u).split(/[?#]/)[0] : String(u);
        const secretSet = window.__floatSecretSet;
        // A field whose name, id or label reads like a credential keeps its value hidden even when it is a plain
        // text input (a console page could otherwise print an auth value this way).
        const secretWords = /(auth|token|secret|api[-_ ]?key|apikey|private[-_ ]?key|passw|passcode|credential|인증|비밀번호|비번|토큰|시크릿)/i;
        // The text of the closest ancestor (up to 3 levels) that has any: the field's own caption, not the form's.
        const nearText = el => {
          let n = el.parentElement;
          for (let i = 0; n && i < 3; i += 1, n = n.parentElement) {
            const own = (n.innerText || '').trim();
            if (own) return own.slice(0, 120);
          }
          return '';
        };
        const fieldHint = el => [el.name, el.id, el.getAttribute('autocomplete'), el.getAttribute('aria-label'), el.placeholder,
          ...[...(el.labels || [])].map(l => l.innerText),
          ...(el.getAttribute('aria-labelledby') || '').split(/\\s+/).map(id => (id && el.ownerDocument.getElementById(id) || {}).innerText),
          nearText(el)].filter(Boolean).join(' ');
        const credentialField = el => (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') && secretWords.test(fieldHint(el));
        const isSecret = el => (el.tagName === 'INPUT' && (el.type || '').toLowerCase() === 'password') || (!!secretSet && secretSet.has(el));
        const label = el => scrub(el.getAttribute('aria-label') || el.innerText ||
          (isSecret(el) ? '' : (credentialField(el) && el.value ? '[가림]' : el.value)) || el.placeholder || el.title || el.alt || el.name || '')
          .trim().replace(/\\s+/g, ' ');
        const shortLabel = el => cut(label(el), 80);
        queryAll('[data-floatref]').forEach(e => e.removeAttribute('data-floatref'));
        const lines = []; let n = 0;
        const extras = new Set(extraClickables());
        const where = el => el.ownerDocument !== document ? 'frame › ' : (el.getRootNode() !== document ? 'shadow › ' : '');
        for (const el of [...queryAll(interactiveSelector), ...extras]) {
          if (!visible(el)) continue;
          n += 1; el.setAttribute('data-floatref', String(n));
          if (n > maxElements) continue;
          let tag = el.tagName.toLowerCase() + (extras.has(el) ? '(clickable)' : '');
          if (tag === 'input') tag += '[' + (el.type || 'text') + ']';
          const role = el.getAttribute('role');
          if (role) tag += '[role=' + role + ']';
          tag = where(el) + tag;
          let extra = '';
          if (el.tagName === 'A') extra = ' -> ' + cut(scrub(bareURL(el.getAttribute('href') || '')), 100);
          if (el.tagName === 'INPUT' && (el.type === 'checkbox' || el.type === 'radio') && el.checked) extra += ' (checked)';
          if (el.disabled || el.getAttribute('aria-disabled') === 'true') extra += ' (disabled)';
          const expanded = el.getAttribute('aria-expanded');
          if (expanded !== null) extra += expanded === 'true' ? ' (expanded)' : ' (collapsed)';
          if (el.getAttribute('aria-selected') === 'true') extra += ' (selected)';
          if (el.getAttribute('aria-checked') === 'true' || el.getAttribute('aria-pressed') === 'true') extra += ' (checked)';
          if (el.ownerDocument.activeElement === el) extra += ' (focused)';
          if (secretSet && secretSet.has(el)) extra += ' (secret filled)';
          lines.push('[' + n + '] ' + tag + ' "' + shortLabel(el) + '"' + extra);
        }
        if (n > maxElements) lines.push('… +' + (n - maxElements) + ' more');
        const text = scrub(document.body ? document.body.innerText : '').replace(/\\n{3,}/g, '\\n\\n');
        return 'URL: ' + scrub(bareURL(location.href)) + '\\nTitle: ' + scrub(document.title) +
          '\\n\\n## Interactive elements (use ref)\\n' + lines.join('\\n') +
          '\\n\\n## Page text\\n' + cut(text, maxChars, true);
        """

        static let locate = clickable + """
        const hidesValue = n => (n.tagName === 'INPUT' && (n.type || '').toLowerCase() === 'password') || (!!window.__floatSecretSet && window.__floatSecretSet.has(n));
        const shownValue = n => hidesValue(n) ? '' : (n.value || '');
        const find = () => {
          if (ref) return queryAll('[data-floatref="' + ref + '"]')[0] || null;
          if (selector) return document.querySelector(selector) || queryAll(selector)[0] || null;
          if (text) {
            const needle = text.toLowerCase();
            const all = queryAll('a,button,input,[role=button],[role=link],label,summary,[onclick]');
            for (const el of all) { const t = (el.innerText || shownValue(el) || el.getAttribute('aria-label') || '').toLowerCase(); if (t.includes(needle)) return el; }
            // Script-bound targets: the one whose own text is the closest match.
            const hits = extraClickables().filter(n => (n.innerText || n.getAttribute('aria-label') || '').toLowerCase().includes(needle));
            hits.sort((a, b) => (a.innerText || '').length - (b.innerText || '').length);
            if (hits.length) return hits[0];
          }
          return null;
        };
        const el = find();
        if (!el) throw new Error('not found: no element matches (snapshot again to refresh refs, or browser_click_at with screenshot pixels)');
        el.scrollIntoView({ block: 'center', inline: 'center' });

        """

        /// Keeps keyboard focus out of the page. Tools never call focus(); this
        /// releases focus a click or a page handler moved into a field anyway,
        /// so the user's keystrokes never land in the page by surprise.
        static let quiet = """
        const prevActive = document.activeElement;
        const isField = n => !!n && (n.isContentEditable || n.tagName === 'INPUT' || n.tagName === 'TEXTAREA' || n.tagName === 'SELECT');
        const releaseFocus = () => {
          const a = document.activeElement;
          if (!a || a === document.body || a === document.documentElement || !a.blur) return;
          if (a === el || el.contains(a) || (a !== prevActive && isField(a))) a.blur();
        };
        const settle = () => { releaseFocus(); setTimeout(releaseFocus, 150); };
        const tagOf = () => {
          let t = el.tagName.toLowerCase();
          if (t === 'input') t += '[' + (el.type || 'text') + ']';
          else if (el.isContentEditable) t += '[contenteditable]';
          return t;
        };

        """

        /// After `locate`: with a guard verdict (`judgedKey`, `judgedLabel`), the found element must be the one
        /// the assistant guard judged (FloatAssistantGuard.Scripts.keepJudged) and still read the same.
        static let judgedCheck = """
        if (judgedKey !== null) {
        \(FloatAssistantGuard.Scripts.helpers)
          const kept = window.__floatJudged;
          const judged = kept ? kept.get(judgedKey) : undefined;
          if (judged !== el || agText(agControl(el)).slice(0, 1000) !== judgedLabel) {
            throw new Error('the element changed after the assistant guard checked it; not clicked (browser_snapshot again)');
          }
        }

        """

        /// Where a native click on the target lands: its center in visual-viewport CSS px,
        /// the viewport width (to scale to view points), and whether the element (or a
        /// child) is what is actually on top there.
        static let point = """
        const r = el.getBoundingClientRect();
        let cx = r.left + r.width / 2, cy = r.top + r.height / 2;
        // Hit-test where the element lives (its shadow root or frame document)...
        const local = el.getRootNode();
        const top = (local.elementFromPoint ? local : document).elementFromPoint(cx, cy);
        // ...then move the point into the top page through each same-origin frame.
        for (let w = el.ownerDocument.defaultView; w && w !== window && w.frameElement; w = w.parent) {
          const frame = w.frameElement, fr = frame.getBoundingClientRect();
          cx += fr.left + frame.clientLeft; cy += fr.top + frame.clientTop;
        }
        const vv = window.visualViewport;
        const scale = vv ? vv.scale : 1;
        return {
          x: (cx - (vv ? vv.offsetLeft : 0)) * scale,
          y: (cy - (vv ? vv.offsetTop : 0)) * scale,
          width: window.innerWidth,
          hit: !!top && (top === el || el.contains(top)),
          label: el.tagName.toLowerCase() + ' "' + cut((el.innerText || shownValue(el)).toString().trim(), 60) + '"',
        };
        """

        // A secret sent in a URL is stopped at navigation (FloatBrowserModel), not here:
        // method-less forms that submit by fetch POST must stay clickable.
        static let click = """
        const r = el.getBoundingClientRect();
        const opts = { bubbles: true, cancelable: true, view: window, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2 };
        el.dispatchEvent(new PointerEvent('pointerdown', opts));
        el.dispatchEvent(new MouseEvent('mousedown', opts));
        el.dispatchEvent(new PointerEvent('pointerup', opts));
        el.dispatchEvent(new MouseEvent('mouseup', opts));
        el.click();
        settle();
        return 'clicked ' + el.tagName.toLowerCase() + ' "' + cut((el.innerText || shownValue(el)).toString().trim(), 60) + '"';
        """

        /// `fillText(value, clear)` sets a field's value without focusing it:
        /// native value setter + beforeinput/input (insertText) + change, which
        /// React-style controlled inputs pick up. contentEditable gets a direct DOM
        /// edit; only an editor that cancels script input gets execCommand, and the
        /// previous focus is restored right after. Returns how it filled.
        static let fill = """
        // A secret never rides in InputEvent.data (page listeners would see it): null.
        let hideData = false;
        const inputInit = data => ({ bubbles: true, composed: true, inputType: 'insertText', data: hideData ? null : data });
        const fillEditable = (value, clear) => {
          const before = el.textContent;
          const allowed = el.dispatchEvent(new InputEvent('beforeinput', { ...inputInit(value), cancelable: true }));
          if (!allowed && el.textContent !== before) return 'editor';
          if (allowed) {
            if (clear) el.textContent = value; else el.append(document.createTextNode(value));
            el.dispatchEvent(new InputEvent('input', inputInit(value)));
            return 'dom';
          }
          const sel = window.getSelection();
          const saved = sel && sel.rangeCount ? sel.getRangeAt(0).cloneRange() : null;
          el.focus({ preventScroll: true });
          const range = document.createRange();
          range.selectNodeContents(el);
          if (!clear) range.collapse(false);
          sel.removeAllRanges(); sel.addRange(range);
          document.execCommand('insertText', false, value);
          sel.removeAllRanges();
          if (saved) sel.addRange(saved);
          if (prevActive && prevActive !== el && prevActive !== document.body && prevActive.focus) prevActive.focus({ preventScroll: true });
          else el.blur();
          return 'execCommand';
        };
        const fillText = (value, clear) => {
          if (el.isContentEditable) return fillEditable(value, clear);
          // Tag names, not instanceof: a field in a frame belongs to that frame's window.
          const isArea = el.tagName === 'TEXTAREA';
          if (!isArea && el.tagName !== 'INPUT') throw new Error('not a text field: ' + el.tagName.toLowerCase());
          const view = el.ownerDocument.defaultView || window;
          const setter = Object.getOwnPropertyDescriptor(isArea ? view.HTMLTextAreaElement.prototype : view.HTMLInputElement.prototype, 'value').set;
          const before = el.value;
          const allowed = el.dispatchEvent(new InputEvent('beforeinput', { ...inputInit(value), cancelable: true }));
          if (!allowed && el.value !== before) return 'page';
          setter.call(el, clear ? value : before + value);
          el.dispatchEvent(new InputEvent('input', inputInit(value)));
          el.dispatchEvent(new Event('change', { bubbles: true }));
          return 'value';
        };

        """

        static let type = """
        const mode = fillText(typed, clear);
        if (submit) {
          const key = { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true };
          const notCancelled = el.dispatchEvent(new KeyboardEvent('keydown', key));
          el.dispatchEvent(new KeyboardEvent('keypress', key));
          el.dispatchEvent(new KeyboardEvent('keyup', key));
          if (notCancelled && el.form) { el.form.requestSubmit ? el.form.requestSubmit() : el.form.submit(); }
        }
        settle();
        return 'typed into ' + tagOf() + (mode === 'execCommand' ? ' (execCommand; focus restored)' : '');
        """

        /// Fills only a password/text/date/tel/number (or login-ID email) input or a textarea in the top frame of
        /// the allowed origin, remembers it in this (tools-only) JS world, and returns only its kind.
        /// A date field gets YYYY-MM-DD (from YYYYMMDD too); a field that rejects the format stays
        /// empty and the call fails without saying the value.
        static let fillSecret = """
        // The top page, or (inFrame) the frame FloatTerm picked by its WebKit-reported origin;
        // either way only a field of this document, and only on the secret's origin.
        const framed = typeof inFrame !== 'undefined' && inFrame === true;
        if ((!framed && window.top !== window) || el.ownerDocument !== document) throw new Error('not the top frame');
        if (location.origin !== origin) throw new Error('page origin changed; nothing filled');
        // A <textarea> is a plain text field too (never contenteditable: its text is page DOM).
        const kind = el.tagName === 'INPUT' ? (el.type || 'text').toLowerCase() : (el.tagName === 'TEXTAREA' ? 'textarea' : '');
        const emailOK = typeof allowEmail !== 'undefined' && allowEmail === true;
        if (kind === 'email' && !emailOK) throw new Error('only a login ID (key ACCOUNT or EMAIL) goes into input[type=email]');
        if (!['password', 'text', 'email', 'date', 'tel', 'number', 'textarea'].includes(kind)) throw new Error('secrets go only into input[type=password|text|date|tel|number], textarea or (login ID) input[type=email]');
        // A form submit turns a textarea's LF into CRLF, a form the URL leak check does not look for.
        if (kind === 'textarea' && /[\\r\\n]/.test(secret)) throw new Error('a secret with a line break does not go into a textarea; nothing filled');
        let value = secret;
        if (kind === 'date') {
          const m = /^(\\d{4})[-./]?(\\d{2})[-./]?(\\d{2})$/.exec(secret.trim());
          if (!m) throw new Error('input[type=date] takes YYYY-MM-DD or YYYYMMDD; nothing filled');
          value = m[1] + '-' + m[2] + '-' + m[3];
        }
        window.__floatSecretSet = window.__floatSecretSet || new WeakSet();
        window.__floatSecretRefs = (window.__floatSecretRefs || []).concat([new WeakRef(el)]);
        window.__floatSecretSet.add(el);
        hideData = true;
        fillText(value, true);
        if (el.value === '' && value !== '') throw new Error((kind === 'textarea' ? 'textarea' : 'input[type=' + kind + ']') + ' did not take the value (format); nothing filled');
        settle();
        return kind;
        """

        /// Runs in the tools' JS world: is a secret-filled field still on the page?
        static let secretGuard = """
        const live = (window.__floatSecretRefs || []).map(r => r.deref()).filter(e => e && e.isConnected);
        return { onPage: live.length > 0,
          visibleText: live.some(e => (e.type || '').toLowerCase() !== 'password') };
        """

        /// browser_eval step 1, in the tools' isolated world: the page's origin, whether
        /// it is one a secret was filled into, and whether a filled field is on the page.
        static let evalCheck = """
        const origin = location.origin;
        const live = (window.__floatSecretRefs || []).map(r => r.deref()).filter(e => e && e.isConnected);
        return { origin, blocked: blocked.includes(origin), onPage: live.length > 0 };
        """

        /// browser_eval step 2 body: the agent's script itself as the function body
        /// (callAsyncJavaScript in the page world; WebKit injection, not page eval,
        /// so page CSP does not apply). One guard line goes first: the origin step 1
        /// saw, as a JSON string literal, closes the gap between the two calls. It
        /// fails closed: a body that hoists `var/let/function location` makes the
        /// check throw. The trailing newline keeps a final `// comment` from eating
        /// the closing brace WebKit wraps the body in.
        static func evalBody(_ script: String, checkedOrigin: String) -> String {
            "if (location.origin !== \(jsonStringLiteral(checkedOrigin))) throw new Error('origin changed');\n" + script + "\n"
        }

        /// A JS string literal for `value` (JSON encoding, so no quote can break out).
        static func jsonStringLiteral(_ value: String) -> String {
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
                  let literal = String(data: data, encoding: .utf8) else { return "\"\"" }
            return literal
        }

        /// browser_wait: matches against page text with known secrets masked, so the
        /// match result can never be used to guess a secret the page displays.
        static let waitText = """
        const body = (document.body && document.body.innerText) || '';
        const masked = (typeof secrets === 'undefined' ? [] : secrets || []).reduce((t, x) => x ? t.split(x).join('•••') : t, body);
        return masked.includes(needle);
        """

        static let select = """
        if (el.tagName !== 'SELECT') throw new Error('not a <select>');
        const option = [...el.options].find(o => o.value === value || o.text.trim() === value);
        if (!option) throw new Error('option not found: ' + value);
        el.value = option.value;
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        return 'selected ' + option.text.trim();
        """
    }
}
