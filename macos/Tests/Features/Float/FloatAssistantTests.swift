import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

/// Assistant mode: config file, guard words, one-time approvals and the MCP tool.
struct FloatAssistantTests {
    typealias A = FloatAssistant

    // MARK: Config

    @Test func defaultsFollowTheDesignTable() {
        let config = A.config(fromText: nil)
        #expect(config.mode(.login) == .auto)
        #expect(config.mode(.organize) == .auto)
        for kind in [A.Kind.signup, .purchase, .send, .post, .call, .delete] {
            #expect(config.mode(kind) == .ask)
        }
    }

    @Test func parsesLinesCommentsAndCase() {
        let text = """
        # my assistant
          Purchase = AUTO
        send=off   # never send mail
        post = maybe
        unknown = auto
        call
        """
        let config = A.config(fromText: text)
        #expect(config.mode(.purchase) == .auto)
        #expect(config.mode(.send) == .off)
        #expect(config.mode(.post) == .ask) // unknown value: default
        #expect(config.mode(.call) == .ask) // no "=": ignored
        #expect(config.mode(.login) == .auto)
    }

    @Test func configuredReadsOnlyAPrivateOwnFile() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("floatterm-assistant-\(UUID().uuidString)")
        let dir = home.appendingPathComponent(".config/floaterm")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(A.configured(home: home.path) == A.Config.defaults)

        let file = dir.appendingPathComponent("assistant")
        try "purchase = auto\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(A.configured(home: home.path).mode(.purchase) == .auto)

        // Writable by others: ignored, back to the defaults.
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
        #expect(A.configured(home: home.path) == A.Config.defaults)
    }

    @Test func callHookMustBeAPrivateExecutable() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("floatterm-assistant-call-\(UUID().uuidString)")
        let dir = home.appendingPathComponent(".config/floaterm")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(A.callHook(home: home.path) == nil)

        let hook = dir.appendingPathComponent("assistant-call")
        try "#!/bin/sh\necho \"$1\"\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hook.path)
        #expect(A.callHook(home: home.path) == nil) // not executable
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        #expect(A.callHook(home: home.path) == hook.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: hook.path)
        #expect(A.callHook(home: home.path) == nil) // others can change it
    }

    // MARK: Words

    @Test func matchesKoreanAndEnglishButtons() {
        #expect(A.kinds(inLabel: "구매하기") == [.purchase])
        #expect(A.kinds(inLabel: "  Buy   now ") == [.purchase])
        #expect(A.kinds(inLabel: "PLACE ORDER") == [.purchase])
        #expect(A.kinds(inLabel: "결 제") == [.purchase])
        #expect(A.kinds(inLabel: "Checkout") == [.purchase])
        #expect(A.kinds(inLabel: "보내기") == [.send])
        #expect(A.kinds(inLabel: "Send") == [.send])
        #expect(A.kinds(inLabel: "게시") == [.post])
        #expect(A.kinds(inLabel: "Tweet") == [.post])
        #expect(A.kinds(inLabel: "회원가입") == [.signup])
        #expect(A.kinds(inLabel: "Create account") == [.signup])
        #expect(A.kinds(inLabel: "전화 걸기") == [.call])
        #expect(A.kinds(inLabel: "a tel:+10000000000") == [.call])
        #expect(A.kinds(inLabel: "Delete") == [.delete])
        #expect(A.kinds(inLabel: "Sign in") == [.login])
    }

    @Test func englishWordsMatchOnlyWholeWords() {
        #expect(A.kinds(inLabel: "Display settings").isEmpty)
        #expect(A.kinds(inLabel: "Postcode").isEmpty)
        #expect(A.kinds(inLabel: "Callback").isEmpty)
        #expect(A.kinds(inLabel: "Next").isEmpty)
        #expect(A.kinds(inLabel: "").isEmpty)
    }

    @Test func assistantRoleNames() {
        #expect(A.isAssistantRole("assistant"))
        #expect(A.isAssistantRole("Assistant-2"))
        #expect(!A.isAssistantRole("control-room"))
        #expect(!A.isAssistantRole("assistants"))
        #expect(!A.isAssistantRole(nil))
        #expect(A.nextRole(taken: []) == "assistant")
        #expect(A.nextRole(taken: ["assistant", "Assistant-2"]) == "assistant-3")
    }

    // MARK: Guard

    @Test func purchaseClickNeedsAOneTimeApproval() {
        var approvals = A.Approvals()
        let now = Date(timeIntervalSince1970: 1_000_000)
        let config = A.Config.defaults
        let refused = A.decide(role: "assistant", label: "구매하기", config: config, approvals: &approvals, pane: "P1", now: now)
        #expect(refused == .refuse(.purchase, .ask))
        #expect(A.refusalMessage(kind: .purchase, mode: .ask).contains("assistant_confirm"))

        approvals.grant(pane: "p1", kind: .purchase, now: now)
        #expect(A.decide(role: "assistant", label: "구매하기", config: config, approvals: &approvals, pane: "P1", now: now) == .allow)
        // Used up: the next purchase click is refused again.
        #expect(A.decide(role: "assistant", label: "Buy now", config: config, approvals: &approvals, pane: "P1", now: now) == .refuse(.purchase, .ask))
    }

    @Test func approvalExpiresAfterFiveMinutesAndStaysOnItsPaneAndKind() {
        var approvals = A.Approvals()
        let now = Date(timeIntervalSince1970: 1_000_000)
        approvals.grant(pane: "P1", kind: .send, now: now)
        let otherPane = approvals.consume(pane: "P2", kind: .send, now: now)
        let otherKind = approvals.consume(pane: "P1", kind: .purchase, now: now)
        let expired = approvals.consume(pane: "P1", kind: .send, now: now.addingTimeInterval(A.approvalLifetime + 1))
        #expect(!otherPane && !otherKind && !expired)
        approvals.grant(pane: "P1", kind: .send, now: now)
        let inTime = approvals.consume(pane: "P1", kind: .send, now: now.addingTimeInterval(A.approvalLifetime - 1))
        let again = approvals.consume(pane: "P1", kind: .send, now: now)
        #expect(inTime && !again)
    }

    @Test func otherRolesAreNeverGuarded() {
        var approvals = A.Approvals()
        let now = Date()
        #expect(A.decide(role: nil, label: "구매하기", config: .defaults, approvals: &approvals, pane: "P", now: now) == .allow)
        #expect(A.decide(role: "control-room", label: "Pay", config: .defaults, approvals: &approvals, pane: "P", now: now) == .allow)
    }

    @Test func autoPassesAndOffRefuses() {
        var approvals = A.Approvals()
        let now = Date()
        let config = A.config(fromText: "purchase = auto\npost = off\n")
        #expect(A.decide(role: "assistant", label: "Pay now", config: config, approvals: &approvals, pane: "P", now: now) == .allow)
        #expect(A.decide(role: "assistant", label: "게시하기", config: config, approvals: &approvals, pane: "P", now: now) == .refuse(.post, .off))
        approvals.grant(pane: "P", kind: .post, now: now)
        #expect(A.decide(role: "assistant", label: "Post", config: config, approvals: &approvals, pane: "P", now: now) == .refuse(.post, .off))
        // Default login is auto, plain labels pass.
        #expect(A.decide(role: "assistant", label: "로그인", config: .defaults, approvals: &approvals, pane: "P", now: now) == .allow)
        #expect(A.decide(role: "assistant", label: "다음", config: .defaults, approvals: &approvals, pane: "P", now: now) == .allow)
    }

    // MARK: Which tools the guard covers

    @Test func evalIsRefusedOutrightInAssistantPanes() {
        guard case .refuse(let message) = A.guardPlan(tool: "browser_eval", role: "assistant-2", args: ["script": "1"]) else {
            Issue.record("eval must be refused in assistant panes"); return
        }
        #expect(message.contains("browser_click"))
        #expect(message.contains("browser_type"))
    }

    @Test func formlessSubmitReadsAsSend() {
        // A submitting browser_type into a box with no <form> (chat, DM, comment) is judged as a send.
        let script = FloatAssistantGuard.Scripts.ofTarget
        #expect(script.contains("else agLabel += ' 보내기 send';"))
        #expect(A.kinds(inLabel: "메시지 입력 보내기 send") == [.send])
    }

    @Test func guardChecksClicksDragsSelectsDialogsAndSubmits() {
        // browser_upload_file clicks its target (or x/y) for real, so it is checked like a click.
        for tool in ["browser_click", "browser_click_at", "browser_drag", "browser_select", "browser_dialog", "browser_upload_file"] {
            #expect(A.guardPlan(tool: tool, role: "assistant", args: [:]) == .check, "\(tool)")
        }
        #expect(A.guardPlan(tool: "browser_dialog", role: "assistant", args: ["accept": false]) == .pass)
        #expect(A.guardPlan(tool: "browser_type", role: "assistant", args: ["text": "hello"]) == .pass)
        #expect(A.guardPlan(tool: "browser_type", role: "assistant", args: ["text": "hi", "submit": true]) == .check)
        #expect(A.guardPlan(tool: "browser_type", role: "assistant", args: ["text": "hi\n"]) == .check)
        #expect(A.guardPlan(tool: "browser_type", role: "assistant", args: ["text": "hi\rthere"]) == .check)
        #expect(A.guardPlan(tool: "browser_snapshot", role: "assistant", args: [:]) == .pass)
    }

    /// Reload, back or forward onto a POST result resubmits the form: in an assistant pane that would repeat
    /// a purchase or send approved once, so it is refused there. Other navigations and other panes are unchanged.
    @Test func formResubmissionIsRefusedInAssistantPanes() {
        #expect(!FloatBrowserModel.allowsNavigation(.formResubmitted, role: "assistant"))
        #expect(!FloatBrowserModel.allowsNavigation(.formResubmitted, role: "assistant-2"))
        for type in [WKNavigationType.reload, .backForward, .linkActivated, .formSubmitted, .other] {
            #expect(FloatBrowserModel.allowsNavigation(type, role: "assistant"), "\(type.rawValue)")
        }
        for role in [nil, "control-room", "assistants", "worker"] as [String?] {
            #expect(FloatBrowserModel.allowsNavigation(.formResubmitted, role: role), "\(role ?? "nil")")
        }
    }

    @Test func otherPanesPassEveryToolUnchanged() {
        let tools = ["browser_eval", "browser_click", "browser_click_at", "browser_drag", "browser_select",
                     "browser_dialog", "browser_type", "browser_snapshot"]
        for role in [nil, "control-room", "assistants", "worker"] as [String?] {
            for tool in tools {
                #expect(A.guardPlan(tool: tool, role: role, args: ["text": "x\n", "submit": true]) == .pass, "\(tool) \(role ?? "nil")")
            }
        }
        var approvals = A.Approvals()
        #expect(A.decide(role: "control-room", read: .frame, config: .defaults, approvals: &approvals, pane: "P", now: Date()) == .allow)
        #expect(A.decide(role: nil, read: .unreadable("not found"), config: .defaults, approvals: &approvals, pane: "P", now: Date()) == .allow)
    }

    // MARK: Targets that cannot be classified

    @Test func unreadableAndFrameTargetsFailClosed() {
        var approvals = A.Approvals()
        let now = Date()
        guard case .unclassified(let frame) = A.decide(role: "assistant", read: .frame, config: .defaults,
                                                       approvals: &approvals, pane: "P", now: now) else {
            Issue.record("a frame hit must be refused"); return
        }
        #expect(frame.contains("iframe"))
        guard case .unclassified(let missing) = A.decide(role: "assistant", read: .unreadable("not found: x"), config: .defaults,
                                                         approvals: &approvals, pane: "P", now: now) else {
            Issue.record("an unreadable target must be refused"); return
        }
        #expect(missing.contains("not found: x"))
        #expect(A.decide(role: "assistant", read: .label("다음"), config: .defaults, approvals: &approvals, pane: "P", now: now) == .allow)
        #expect(A.decide(role: "assistant", read: .label("Pay"), config: .defaults, approvals: &approvals, pane: "P", now: now) == .refuse(.purchase, .ask))
    }

    @Test func targetReadParsesTheGuardScriptResult() {
        #expect(A.TargetRead(scriptValue: ["kind": "label", "label": "Buy"]) == .label("Buy"))
        #expect(A.TargetRead(scriptValue: ["kind": "frame"]) == .frame)
        #expect(A.TargetRead(scriptValue: ["kind": "none"]) == .unreadable("no element there"))
        #expect(A.TargetRead(scriptValue: nil) == .unreadable("no result"))
        #expect(A.TargetRead(scriptValue: "Buy") == .unreadable("no result"))
        #expect(A.TargetRead(scriptValue: ["kind": "label"]) == .unreadable("no result"))
    }

    @Test func dialogTextIsCheckedLikeAButton() {
        var approvals = A.Approvals()
        let read = A.TargetRead.label("confirm: 결제하시겠습니까?")
        #expect(A.decide(role: "assistant", read: read, config: .defaults, approvals: &approvals, pane: "P", now: Date()) == .refuse(.purchase, .ask))
    }

    @Test func pointScriptRefusesFramesAndLooksIntoShadowRoots() {
        let script = FloatAssistantGuard.Scripts.atPoint
        #expect(script.contains("IFRAME"))
        #expect(script.contains("shadowRoot"))
    }

    // MARK: assistant_confirm

    @Test func confirmPlanFollowsTheMode() {
        let config = A.config(fromText: "send = auto\ncall = off\n")
        #expect(A.confirmPlan(kind: "send", config: config) == .grant(.send))
        #expect(A.confirmPlan(kind: "purchase", config: config) == .ask(.purchase))
        if case .refuse = A.confirmPlan(kind: "call", config: config) {} else { Issue.record("off must refuse") }
        if case .refuse = A.confirmPlan(kind: "teleport", config: config) {} else { Issue.record("unknown kind must refuse") }
    }

    @Test func yesAnswers() {
        for yes in ["예", "네", "응", "ㅇㅇ", "yes", "Y", "OK", " 좋아 "] { #expect(A.isYes(yes)) }
        for no in ["아니", "no", "", "nope", "싫어"] { #expect(!A.isYes(no)) }
    }

    @Test func unclearRepliesAskAgainAndClearOnesAreTaken() {
        // A clear yes or no is taken (no denies right away); anything else asks again, never approves.
        for clear in ["예", "OK", "아니", "아니요.", "no", "거절"] { #expect(FloatAssistantTools.replyCheck(clear) == .accept, "\(clear)") }
        for unclear in ["음 글쎄", "예 근데 잠깐", "1번", ""] {
            #expect(FloatAssistantTools.replyCheck(unclear) == .retry(FloatAssistantTools.unclearHint), "\(unclear)")
        }
        #expect(FloatAssistantTools.unclearHint == "허락/거절로 다시 답해 주세요.")
        for no in ["아니", "ㄴㄴ", "No", "싫어"] { #expect(A.isNo(no) && !A.isYes(no)) }
    }

    @Test func instructionsMentionTheToolAndTheCallHook() {
        let text = A.instructions(config: .defaults, callHook: nil)
        #expect(text.contains("assistant_confirm"))
        #expect(text.contains("tel:"))
        #expect(text.contains("purchase=ask"))
        let hooked = A.instructions(config: .defaults, callHook: "/x/assistant-call")
        #expect(hooked.contains("/x/assistant-call"))
    }

    @Test func menuItemOpensTheAssistantPane() {
        let item = FloatMenu.makeAssistantItem(target: FloatMenu.shared)
        #expect(item.title == "비서 칸 열기 / Open assistant pane")
        #expect(item.action != nil)
    }

    @Test(.needsSourceTree) func serverDeclaresTheToolAndAppendsTheInstructions() throws {
        let source = try String(contentsOf: FloatTestSource.url("float/mcp/main.swift"), encoding: .utf8)
        #expect(source.contains("\"name\": \"assistant_confirm\""))
        #expect(source.contains("FloatAssistant.instructions("))
        let build = try String(contentsOf: FloatTestSource.url("float/build.sh"), encoding: .utf8)
        #expect(build.contains("FloatAssistant.swift"))
        #expect(FloatAssistantTools.handles("assistant_confirm"))
        #expect(!FloatControllerTools.handles("assistant_confirm"))
    }
}
