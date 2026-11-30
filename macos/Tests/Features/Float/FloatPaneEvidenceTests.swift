import Foundation
import Testing
@testable import Ghostty

struct FloatPaneEvidenceTests {
    private let t0 = Date(timeIntervalSince1970: 1_000)

    @Test func aLiveClaudeStuckOffIsReportedOnceAfterTheGrace() {
        var seen: FloatStaleState.Seen?
        var reports = 0
        for second in stride(from: 0.0, through: 600, by: 30) {
            let step = FloatStaleState.step(seen, pid: 42, phase: .off, now: t0.addingTimeInterval(second))
            seen = step.seen
            if step.report {
                reports += 1
                #expect(second >= FloatStaleState.grace)
            }
        }
        #expect(reports == 1)
    }

    @Test func noStateCountsAsOffButAStartedSessionDoesNot() {
        let first = FloatStaleState.step(nil, pid: 42, phase: nil, now: t0)
        #expect(first.seen != nil)
        let later = FloatStaleState.step(first.seen, pid: 42, phase: nil, now: t0.addingTimeInterval(FloatStaleState.grace))
        #expect(later.report)
        // Start-up finished (SessionStart wrote idle): tracking stops, nothing reported.
        let started = FloatStaleState.step(first.seen, pid: 42, phase: .idle, now: t0.addingTimeInterval(FloatStaleState.grace))
        #expect(started.seen == nil && !started.report)
    }

    @Test func aNewProcessOrNoProcessRestartsTheClock() {
        let first = FloatStaleState.step(nil, pid: 42, phase: .off, now: t0)
        let other = FloatStaleState.step(first.seen, pid: 43, phase: .off, now: t0.addingTimeInterval(FloatStaleState.grace))
        #expect(!other.report)
        #expect(other.seen?.pid == 43)
        #expect(other.seen?.since == t0.addingTimeInterval(FloatStaleState.grace))
        let gone = FloatStaleState.step(first.seen, pid: nil, phase: .off, now: t0.addingTimeInterval(FloatStaleState.grace))
        #expect(gone.seen == nil && !gone.report)
    }


    @Test func anOffStateWithALiveClaudeSaysSoInsteadOfBusy() {
        let start = Date(timeIntervalSince1970: 1_000)
        let off = FloatPaneState(phase: .off, at: Date(timeIntervalSince1970: 2_000), event: "SessionEnd", message: "")
        let reason = FloatNudgeGate.refusal(state: off, claudeStartedAt: start, subagents: 0, backgroundBusy: false)
        #expect(reason?.contains("off") == true)
        #expect(reason?.contains("작업 중") == false)
    }

    /// The hook writes whole seconds (`date +%s`); a SessionStart in the same second the process
    /// started must not read as older than the process.
    @Test func aStateWrittenInTheSameSecondAsTheStartCounts() throws {
        let start = Date(timeIntervalSince1970: 1_796_000_000.4)
        let fresh = try #require(FloatPaneState.parse("idle 1796000000 SessionStart\n"))
        #expect(FloatNudgeGate.refusal(state: fresh, claudeStartedAt: start, subagents: 0, backgroundBusy: false) == nil)
        let older = try #require(FloatPaneState.parse("idle 1795999999 SessionStart\n"))
        #expect(FloatNudgeGate.refusal(state: older, claudeStartedAt: start, subagents: 0, backgroundBusy: false)?.contains("오래돼서") == true)
        let off = try #require(FloatPaneState.parse("off 1796000000 SessionEnd\n"))
        #expect(FloatNudgeGate.refusal(state: off, claudeStartedAt: start, subagents: 0, backgroundBusy: false) != nil)
    }
}

struct FloatCloudLoginStateConcurrencyTests {
    /// Swift Testing runs suites in parallel and several of them mark and clear the shared state;
    /// unguarded Set writes from two threads aborted the test runner (exit 6).
    @Test func markingFromManyThreadsAtOnceIsSafe() async {
        let state = FloatCloudLoginState.shared
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<64 {
                group.addTask {
                    let profile = FloatProfile(id: "concurrent-\(index)", name: "C\(index)")
                    for _ in 0..<50 {
                        state.markNeeded(profile)
                        _ = state.needed.contains(profile.id)
                        state.markReady(profile)
                    }
                }
            }
        }
        #expect(!state.needed.contains { $0.hasPrefix("concurrent-") })
    }
}
