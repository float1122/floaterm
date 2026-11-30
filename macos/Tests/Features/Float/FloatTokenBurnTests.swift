import Foundation
import Testing
@testable import Ghostty

struct FloatTokenBurnTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func hours(_ h: Double) -> Date { now.addingTimeInterval(h * 3600) }

    private func line(_ minutesAgo: Double, id: String?, input: Int, output: Int, cacheWrite: Int = 0, cacheRead: Int = 0,
                      type: String = "assistant") -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = iso.string(from: now.addingTimeInterval(-minutesAgo * 60))
        let idPart = id.map { #""id":"\#($0)","# } ?? ""
        return #"{"type":"\#(type)","timestamp":"\#(stamp)","message":{\#(idPart)"usage":{"input_tokens":\#(input),"output_tokens":\#(output),"cache_creation_input_tokens":\#(cacheWrite),"cache_read_input_tokens":\#(cacheRead)}}}"#
    }

    @Test func tokensCountTheLastHourOncePerMessage() {
        let jsonl = [
            line(90, id: "old", input: 1000, output: 1000),               // before the window
            line(30, id: "m1", input: 10, output: 100, cacheWrite: 50, cacheRead: 1000),
            line(30, id: "m1", input: 10, output: 100, cacheWrite: 50, cacheRead: 1000), // same message, split line
            line(5, id: "m2", input: 2, output: 8),
            line(5, id: nil, input: 0, output: 0, type: "user"),            // not an assistant turn
            "{not json",
        ].joined(separator: "\n")
        // m1: 10 + 100 + 50 + 1000 × 0.1 = 260; m2: 10.
        #expect(FloatTokenBurn.tokens(inJSONL: Data(jsonl.utf8), since: hours(-1)) == 270)
    }


    @Test func cacheWritesAfterTheWarmUpWindowCountInFull() {
        let moved = now.addingTimeInterval(-50 * 60)
        // 10 min after the move is outside the window; 9 min after is inside.
        let jsonl = [
            line(40, id: "late", input: 0, output: 0, cacheWrite: 50_000),
            line(41, id: "early", input: 0, output: 0, cacheWrite: 50_000),
        ].joined(separator: "\n")
        #expect(FloatTokenBurn.tokens(inJSONL: Data(jsonl.utf8), since: hours(-1), warmUps: [moved]) == 55_000)
        #expect(FloatTokenBurn.isWarmingUp(moved, warmUps: [moved]))
        #expect(!FloatTokenBurn.isWarmingUp(moved.addingTimeInterval(-1), warmUps: [moved]))
        #expect(!FloatTokenBurn.isWarmingUp(moved.addingTimeInterval(FloatTokenBurn.warmUpWindow), warmUps: [moved]))
    }

    @Test func weightsCompareEachPaneToTheAverageBurner() {
        let weights = FloatTokenBurn.weights(["heavy": 3000, "light": 1000, "idle": 0])
        #expect(weights["heavy"] == 1.5)
        #expect(weights["light"] == 0.5)
        #expect(weights["idle"] == 0.1)
        #expect(FloatTokenBurn.weights(["a": 0]).isEmpty)
        #expect(FloatTokenBurn.heaviest(["b", "a", "c"], burn: ["a": 5, "c": 9]) == "c")
        #expect(FloatTokenBurn.heaviest(["b", "a"], burn: [:]) == "a")
    }

    @Test func removedProfilesLeaveUsageAndSavedLimits() {
        let profiles: Set<String> = ["", "/p/a3", "/p/a2"]
        let saved: Set<String> = ["", "/p/a3", "/p/a2", "/p/alice2", "/p/example-account", "/p/hand"]
        // A hand-started login still running in a pane keeps its row and limits.
        let live: Set<String> = ["/p/a3", "/p/hand"]
        #expect(FloatLimitStore.staleKeys(saved: saved, profiles: profiles, live: live) == ["/p/alice2", "/p/example-account"])
        #expect(FloatUsageMonitor.otherKeys(live: live, covered: profiles) == ["/p/hand"])
        #expect(FloatUsageMonitor.otherKeys(live: [], covered: profiles).isEmpty)
    }
}


struct FloatQuotaMergeTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aStatusLineWithoutTheWeekWindowKeepsTheSavedOne() {
        // Case: a pane's status line showed only 5h (19% used); its saved 7-day window was used up.
        let live = FloatClaudeStatus(paneID: "p", sessionID: nil,
                                     fiveHour: FloatRateWindow(usedPercentage: 19, resetsAt: now.addingTimeInterval(3600)),
                                     sevenDay: nil, updatedAt: now)
        let saved = FloatStoredLimit(fiveHour: FloatRateWindow(usedPercentage: 0, resetsAt: nil),
                                     sevenDay: FloatRateWindow(usedPercentage: 100, resetsAt: now.addingTimeInterval(86_400)),
                                     updatedAt: now.addingTimeInterval(-60))
        let quota = FloatQuota.resolve(live: live, saved: saved, now: now)
        #expect(quota?.fiveHour?.usedPercentage == 19)
        #expect(quota?.sevenDay?.usedPercentage == 100)
        #expect(FloatAccountHome.remaining(quota?.sevenDay, now: now) == 0)
        // After the week resets the saved window reads fresh.
        let later = FloatQuota.resolve(live: live, saved: saved, now: now.addingTimeInterval(86_401))
        #expect(FloatAccountHome.remaining(later?.sevenDay, now: now.addingTimeInterval(86_401)) == 100)
    }
}

struct FloatQuotaFreshnessTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func hours(_ h: Double) -> Date { now.addingTimeInterval(h * 3600) }

    @Test func aStaleStatusLineNeverBeatsNewerSavedNumbers() {
        // Case: a pane's status line was from yesterday (its 5h reset long passed → "100% left"),
        // while the saved entry from 12:41 said 100% used until 15:00.
        let stale = FloatClaudeStatus(paneID: "p", sessionID: nil,
                                      fiveHour: FloatRateWindow(usedPercentage: 33, resetsAt: hours(-17)),
                                      sevenDay: FloatRateWindow(usedPercentage: 7, resetsAt: hours(4)),
                                      updatedAt: hours(-20))
        let saved = FloatStoredLimit(fiveHour: FloatRateWindow(usedPercentage: 100, resetsAt: hours(1.5)),
                                     sevenDay: FloatRateWindow(usedPercentage: 100, resetsAt: hours(4)),
                                     updatedAt: hours(-0.7))
        let quota = FloatQuota.resolve(live: stale, saved: saved, now: now)
        #expect(FloatAccountHome.remaining(quota?.fiveHour, now: now) == 0)
        #expect(FloatAccountHome.remaining(quota?.sevenDay, now: now) == 0)
        #expect(quota?.fiveHour?.resetsAt == hours(1.5))
    }

    @Test func aFreshStatusLineStillWins() {
        let live = FloatClaudeStatus(paneID: "p", sessionID: nil,
                                     fiveHour: FloatRateWindow(usedPercentage: 10, resetsAt: hours(2)),
                                     sevenDay: nil, updatedAt: now)
        let saved = FloatStoredLimit(fiveHour: FloatRateWindow(usedPercentage: 90, resetsAt: hours(2)),
                                     sevenDay: FloatRateWindow(usedPercentage: 40, resetsAt: hours(30)),
                                     updatedAt: hours(-1))
        let quota = FloatQuota.resolve(live: live, saved: saved, now: now)
        #expect(quota?.fiveHour?.usedPercentage == 10)
        #expect(quota?.sevenDay?.usedPercentage == 40)
    }
}

struct FloatLoginFirstTests {
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "floatterm-login-first-\(UUID().uuidString)")! }

    @Test func turningLoginFirstOnGivesLoginAnotherTry() {
        let store = defaults()
        let profile = FloatProfile(id: "a4", name: "a4")
        let preference = FloatClaudeTokenPreference(defaults: store, loginMark: { _ in nil })
        #expect(preference.mark(profile, at: Date(timeIntervalSince1970: 1_000)))
        preference.setLoginFirst(profile, true)
        #expect(!preference.isPreferred("a4"))
        // The launch decision then takes /login: no token, no cloud-login badge.
        #expect(FloatClaudeLoginPolicy.decide(hasLoginCredentials: true, hasStoredToken: true,
                                              tokenPreferred: preference.isPreferred("a4"))
                == FloatClaudeLoginPolicy.Decision(injectStoredToken: false, cloudLoginNeeded: false))
        // Persisted, and the old mark is gone for good.
        let reloaded = FloatClaudeTokenPreference(defaults: store, loginMark: { _ in nil })
        #expect(reloaded.loginFirst == ["a4"])
        #expect(!reloaded.isPreferred("a4"))
    }

    @Test func aLoginFirstAccountWhoseLoginFailsStaysOnTheToken() {
        // a3 (login first) kept relaunching
        // on a /login that answered 401, so its panes hit authentication_failed again and again.
        let store = defaults()
        let profile = FloatProfile(id: "a3", name: "a3")
        let preference = FloatClaudeTokenPreference(defaults: store, loginMark: { _ in nil })
        preference.setLoginFirst(profile, true)
        #expect(preference.mark(profile, at: Date(timeIntervalSince1970: 2_000)), "a /login 401 marks it")
        #expect(preference.isPreferred("a3"))
        // Every later launch, move or resume of the account takes the stored token.
        #expect(FloatClaudeLoginPolicy.decide(hasLoginCredentials: true, hasStoredToken: true,
                                              tokenPreferred: preference.isPreferred("a3"))
                == FloatClaudeLoginPolicy.Decision(injectStoredToken: true, cloudLoginNeeded: true))
        // Remembered across a restart.
        let reloaded = FloatClaudeTokenPreference(defaults: store, loginMark: { _ in nil })
        #expect(reloaded.isPreferred("a3"))
        // Only a fresh login after the failure ends it.
        let relogged = FloatClaudeTokenPreference(defaults: store, loginMark: { _ in Date(timeIntervalSince1970: 3_000) })
        #expect(!relogged.isPreferred("a3"))
    }


    @Test func everyPaneDropsAnInheritedApiKey() {
        var environment = ["ANTHROPIC_API_KEY": "inherited", FloatClaudeToken.envKey: "x"]
        FloatClaudeToken.applyEnvironment(for: FloatProfile(id: "a3", name: "a3"), to: &environment)
        #expect(environment["ANTHROPIC_API_KEY"] == "")
        #expect(environment[FloatClaudeToken.envKey] == "")
        var plain: [String: String] = [:]
        FloatClaudeToken.applyEnvironment(for: .default, to: &plain)
        #expect(plain["ANTHROPIC_API_KEY"] == "")
    }
}
