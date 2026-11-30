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
}
