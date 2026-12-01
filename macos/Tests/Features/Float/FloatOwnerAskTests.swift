import AppKit
import Foundation
import Testing
@testable import Ghostty

struct FloatOwnerAskTests {
    @Test func answersBecomeToolText() {
        #expect(FloatOwnerAsk.answerText(.bot("x 350 y 420 클릭")) == "x 350 y 420 클릭")
        #expect(FloatOwnerAsk.answerText(.typed("1, 4, 7번")) == "1, 4, 7번")
        #expect(FloatOwnerAsk.answerText(.typed("")).hasPrefix("("))
        #expect(FloatOwnerAsk.answerText(.button(1)).contains("모르겠"))
    }

    @Test func assistantApprovalIsTheFirstButtonOrAYesReply() {
        #expect(FloatAssistantTools.isApproval(.button(0)))
        #expect(!FloatAssistantTools.isApproval(.button(1)))
        #expect(FloatAssistantTools.isApproval(.bot("예")))
        #expect(!FloatAssistantTools.isApproval(.bot("아니")))
        #expect(!FloatAssistantTools.isApproval(.bot("예 근데 잠깐")))
        #expect(!FloatAssistantTools.isApproval(nil))
    }

    @Test func assistantConfirmDefaultsToDeny() {
        let sheet = FloatAssistantTools.confirmSheet(kind: .purchase, summary: "생수 결제")
        let buttons = FloatOwnerQuestion.buttons(for: sheet)
        // Return is Deny; Allow has no key.
        #expect(buttons.map(\.title) == ["거절 / Deny", "허락 / Allow"])
        #expect(buttons[0].keyEquivalent == "\r")
        #expect(buttons[1].keyEquivalent.isEmpty)
        // Deny (the default) and closing are refusals; only Allow approves.
        #expect(!FloatAssistantTools.isApproval(FloatOwnerQuestion.answer(button: 0, inApp: sheet, typed: nil)))
        #expect(FloatAssistantTools.isApproval(FloatOwnerQuestion.answer(button: 1, inApp: sheet, typed: nil)))
        #expect(!FloatAssistantTools.isApproval(.dismissed))
    }

    @Test func textTypedIntoAnAbortedSheetIsKept() {
        #expect(FloatOwnerQuestion.keptText("  x 350 y 420  ") == "x 350 y 420")
        #expect(FloatOwnerQuestion.keptText("   ") == nil)
        #expect(FloatOwnerQuestion.keptText(nil) == nil)
        #expect(FloatOwnerQuestion.keptText(String(repeating: "a", count: 5000))?.count == FloatOwnerBotFilter.maxReplyLength)
        for reason in [FloatOwnerQuestion.CloseReason.answeredElsewhere, .timedOut, .replaced] {
            let notice = FloatOwnerQuestion.keptNotice(reason)
            #expect(notice.title == "적던 답을 저장해 뒀어요")
            #expect(notice.body.hasSuffix("요."))
        }
    }

    @MainActor @Test func lateNotesAndUnreadAnswersReachTheNextReply() async {
        FloatOwnerAsk.resetForTesting()
        defer { FloatOwnerAsk.resetForTesting() }
        let pane = "pane-late-notes"
        // An answer nobody read is kept when a newer question replaces it.
        let first = FloatOwnerAsk.open(paneID: pane)
        first.answer = "3번 타일"
        let second = FloatOwnerAsk.open(paneID: pane)
        #expect(FloatOwnerAsk.questions[pane] === second)
        #expect(FloatOwnerAsk.lateNotes[pane] == ["이전 질문의 답: 3번 타일"])
        // Text from a sheet that closed unsent waits too.
        FloatOwnerAsk.addLateNote(paneID: pane, "적던 답")
        second.answer = "x 1 y 2"
        var result: Result<String, FloatBrowserControl.ControlError>?
        FloatOwnerAsk.waitForReply(paneID: pane, timeout: 1) { result = $0 }
        func text() -> String? { if case .success(let text)? = result { return text }; return nil }
        #expect(text() == "x 1 y 2\n\n늦게 온 오너 메모:\n- 이전 질문의 답: 3번 타일\n- 적던 답")
        #expect(FloatOwnerAsk.lateNotes[pane] == nil)
        // With no open question the notes alone are handed over, once.
        FloatOwnerAsk.addLateNote(paneID: pane, "나중 메모")
        FloatOwnerAsk.waitForReply(paneID: pane, timeout: 1) { result = $0 }
        #expect(text() == "늦게 온 오너 메모:\n- 나중 메모")
        FloatOwnerAsk.waitForReply(paneID: pane, timeout: 1) { result = $0 }
        if case .failure = result {} else { Issue.record("expected no open question") }
    }

    @Test func sheetImagesFitWithoutGrowing() {
        #expect(FloatOwnerQuestion.fitted(NSSize(width: 1040, height: 400), maxWidth: 520, maxHeight: 360) == NSSize(width: 520, height: 200))
        #expect(FloatOwnerQuestion.fitted(NSSize(width: 100, height: 50), maxWidth: 520, maxHeight: 360) == NSSize(width: 100, height: 50))
    }

    @Test func captionNamesThePageAndTheQuestion() {
        let text = FloatOwnerAsk.caption(question: "캡챠: 신호등 칸을 골라 줘", host: "example.test")
        #expect(text.hasPrefix("[Floaterm 브라우저] example.test\n캡챠: 신호등 칸을 골라 줘\n"))
        #expect(text.contains("답장"))
    }

    @Test func gridKeepsThePixelSize() throws {
        let source = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 450, pixelsHigh: 230,
                                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let grid = try #require(FloatOwnerAsk.gridded(source))
        #expect(grid.pixelsWide == 450)
        #expect(grid.pixelsHigh == 230)
        // A grid line at x=100 is drawn (red), away from the labels at the top.
        let color = try #require(grid.colorAt(x: 100, y: 150))
        #expect(color.redComponent > 0.5)
        #expect(FloatOwnerAsk.gridded(source, step: 0) == nil)
    }
}
