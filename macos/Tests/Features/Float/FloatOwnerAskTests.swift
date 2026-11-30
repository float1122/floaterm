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
