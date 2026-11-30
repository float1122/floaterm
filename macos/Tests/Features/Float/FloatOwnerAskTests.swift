import AppKit
import CryptoKit
import Foundation
import Testing
@testable import Ghostty

struct FloatOwnerAskTests {
    @Test func messageIDsComeFromSendOutput() {
        #expect(FloatOwnerAsk.messageIDs(fromSendOutput: "sent 2 message(s) ids=3610,3611\n") == [3610, 3611])
        #expect(FloatOwnerAsk.messageIDs(fromSendOutput: "sent 1 message(s) ids=42") == [42])
        #expect(FloatOwnerAsk.messageIDs(fromSendOutput: "sent 1 message(s)") == [])
        #expect(FloatOwnerAsk.messageIDs(fromSendOutput: "") == [])
    }

    @Test func onlyAReplyToTheQuestionCounts() {
        let key = SymmetricKey(size: .bits256)
        func signed(_ id: Int, _ text: String, replyTo: Int) -> String {
            let mac = FloatOwnerReplyAuth.mac(replyTo: replyTo, messageID: id, text: text, key: key)
            return #"{"ts":"2026-10-27T00:00:00Z","message_id":\#(id),"text":"\#(text)","reply_to":\#(replyTo),"mac":"\#(mac)"}"#
        }
        let inbox = [
            #"{"ts":"2026-10-27T00:00:00Z","message_id":10,"text":"unrelated"}"#,
            signed(11, "other reply", replyTo: 5),
            "not json",
            signed(12, "x 350 y 420 클릭", replyTo: 8),
            signed(13, "아니 1, 4, 7번", replyTo: 9),
        ].joined(separator: "\n")
        #expect(FloatOwnerAsk.reply(inInbox: inbox, to: [8, 9], key: key) == "아니 1, 4, 7번")
        #expect(FloatOwnerAsk.reply(inInbox: inbox, to: [8], key: key) == "x 350 y 420 클릭")
        #expect(FloatOwnerAsk.reply(inInbox: inbox, to: [99], key: key) == nil)
        #expect(FloatOwnerAsk.reply(inInbox: inbox, to: [], key: key) == nil)
        // No key: nothing counts.
        #expect(FloatOwnerAsk.reply(inInbox: inbox, to: [8], key: nil) == nil)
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
