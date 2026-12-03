import Foundation
import Testing
@testable import Ghostty

struct FloatSessionTuningTests {
    @Test func readsPercentFromStringOrInt() {
        #expect(FloatCompactThreshold.percent(in: ["env": ["CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": "30"]]) == 30)
        #expect(FloatCompactThreshold.percent(in: ["env": ["CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": 40]]) == 40)
        #expect(FloatCompactThreshold.percent(in: ["env": ["CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": "abc"]]) == nil)
        #expect(FloatCompactThreshold.percent(in: ["env": ["CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": "0"]]) == nil)
        #expect(FloatCompactThreshold.percent(in: nil) == nil)
    }

    @Test func settingKeepsOtherKeys() {
        let before: [String: Any] = ["hooks": ["a": 1], "env": ["OTHER": "x"]]
        let after = FloatCompactThreshold.applying(30, to: before)
        let env = after["env"] as? [String: Any]
        #expect(env?["OTHER"] as? String == "x")
        #expect(env?["CLAUDE_AUTOCOMPACT_PCT_OVERRIDE"] as? String == "30")
        #expect(after["hooks"] != nil)
        #expect((before["env"] as? [String: Any])?["CLAUDE_AUTOCOMPACT_PCT_OVERRIDE"] == nil)
    }

    @Test func clearingRemovesOnlyTheKeyAndEmptyEnv() {
        let only = FloatCompactThreshold.applying(nil, to: ["env": ["CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": "30"], "model": "m"])
        #expect(only["env"] == nil)
        #expect(only["model"] as? String == "m")
        let mixed = FloatCompactThreshold.applying(nil, to: ["env": ["CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": "30", "OTHER": "x"]])
        #expect((mixed["env"] as? [String: Any])?.count == 1)
    }

    @Test func clampsOutOfRangeValues() {
        let high = FloatCompactThreshold.applying(200, to: [:])
        #expect((high["env"] as? [String: Any])?["CLAUDE_AUTOCOMPACT_PCT_OVERRIDE"] as? String == "95")
    }

    @Test func contextTotalOffWritesZero() {
        #expect(FloatContextTotal.range == 5...95 && FloatContextTotal.step == 5)
        #expect(FloatContextTotal.stored(on: false, percent: 50) == 0)
        #expect(FloatContextTotal.stored(on: true, percent: 50) == 50)
        #expect(FloatContextTotal.stored(on: true, percent: 200) == 95)
        #expect(FloatContextTotal.stored(on: true, percent: 3) == 3)   // a CLI-set 1-4 is not rewritten to 5
        #expect(FloatContextTotal.stored(on: true, percent: 0) == 1)
    }

    @Test func contextTotalWarnsOnlyAboveTheCompactThreshold() {
        #expect(FloatContextTotal.warning(percent: 60, compactPercent: 50) == "압축 기준(50%)보다 높아서 다 채우기 전에 압축돼")
        #expect(FloatContextTotal.warning(percent: 50, compactPercent: 50) == nil)
        #expect(FloatContextTotal.warning(percent: 40, compactPercent: 50) == nil)
        #expect(FloatContextTotal.warning(percent: 60, compactPercent: nil) == nil)   // threshold not set
    }
}

/// context_total_pct writes follow the last requested value, so quick changes always end with disk == UI.
@MainActor
struct FloatContextTotalWriterTests {
    @Test func quickChangesBeforeAWriteLandsStillSendTheLastValue() {
        let saved = FloatMemoryCLI.runner
        defer { FloatMemoryCLI.runner = saved }
        var sent: [String] = []
        var tokens: [Bool] = []
        var pending: [(Int32, Data) -> Void] = []
        FloatMemoryCLI.runner = { args, _, ownerToken, done in
            if let i = args.firstIndex(of: "--context-total-pct") { sent.append(args[i + 1]) }
            tokens.append(ownerToken)
            if let done { pending.append(done) }   // the write has not landed yet
        }
        let writer = FloatContextTotalWriter(current: 0)
        #expect(writer.request(30) { _ in })      // toggle ON
        #expect(writer.request(0) { _ in })       // OFF before the ON write lands
        #expect(writer.request(35) { _ in })
        #expect(writer.request(30) { _ in })      // 30 -> 35 -> 30
        #expect(!writer.request(30) { _ in })     // same as the last request: nothing sent
        #expect(sent == ["30", "0", "35", "30"])
        #expect(tokens.allSatisfy { $0 })
        pending.forEach { $0(0, Data()) }
        #expect(writer.requested == 30)
    }

    @Test func aFailedWriteLetsTheSameValueBeSentAgain() {
        let saved = FloatMemoryCLI.runner
        defer { FloatMemoryCLI.runner = saved }
        var calls = 0
        var codes: [Int32] = []
        FloatMemoryCLI.runner = { _, _, _, done in
            calls += 1
            done?(1, Data())
        }
        let disk = FloatMemoryConfig.load().contextTotalPct
        let wanted = disk == 40 ? 45 : 40         // never the value already on disk
        let writer = FloatContextTotalWriter(current: wanted + 1)
        writer.request(wanted) { codes.append($0) }
        #expect(codes == [1])
        #expect(writer.requested == disk)         // back to the disk value
        #expect(writer.request(wanted) { _ in })  // so the same value is sent again
        #expect(calls == 2)
    }
}
