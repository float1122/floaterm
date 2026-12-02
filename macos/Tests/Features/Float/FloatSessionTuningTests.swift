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
    }

    @Test func contextTotalWarnsOnlyAboveTheCompactThreshold() {
        #expect(FloatContextTotal.warning(percent: 60, compactPercent: 50) == "압축 기준(50%)보다 높아서 다 채우기 전에 압축돼")
        #expect(FloatContextTotal.warning(percent: 50, compactPercent: 50) == nil)
        #expect(FloatContextTotal.warning(percent: 40, compactPercent: 50) == nil)
        #expect(FloatContextTotal.warning(percent: 60, compactPercent: nil) == nil)   // threshold not set
    }
}
