import Foundation
import Testing
@testable import Ghostty

/// A pane whose turn is stuck on its usage limit can be switched to another login and resumes there, instead of
/// being refused as "working".
struct FloatLimitStallTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func hours(_ h: Double) -> Date { now.addingTimeInterval(h * 3600) }
    private func ago(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(-seconds) }
    private func window(used: Double, resetIn: TimeInterval? = 3600) -> FloatRateWindow {
        FloatRateWindow(usedPercentage: used, resetsAt: resetIn.map { now.addingTimeInterval($0) })
    }
    private func iso(_ date: Date) -> String {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.string(from: date)
    }

    // MARK: Transcript lines (shapes as Claude Code writes them)

    private func limitError(at date: Date, text: String = "You've hit your 5-hour limit · resets 7:10pm (Asia/Bangkok)",
                            error: String = "rate_limit") -> String {
        let body: [String: Any] = [
            "type": "assistant", "timestamp": iso(date), "isApiErrorMessage": true, "error": error,
            "message": ["role": "assistant", "content": [["type": "text", "text": text]]],
        ]
        return json(body)
    }
    private func assistant(at date: Date, text: String = "done") -> String {
        json(["type": "assistant", "timestamp": iso(date),
              "message": ["role": "assistant", "content": [["type": "text", "text": text]]]])
    }
    private func user(at date: Date, text: String) -> String {
        json(["type": "user", "timestamp": iso(date), "message": ["role": "user", "content": text]])
    }
    private func system(at date: Date) -> String {
        json(["type": "system", "subtype": "turn_duration", "timestamp": iso(date)])
    }
    private func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    private func tail(_ lines: [String]) -> Data { Data(lines.joined(separator: "\n").utf8) }

    @Test func theLimitErrorAsTheLatestAssistantEntryIsFoundEvenWithQueuedNoticesAfterIt() {
        let errorAt = ago(120)
        let data = tail([
            assistant(at: ago(300)),
            limitError(at: errorAt),
            system(at: ago(119)),
            user(at: ago(90), text: "<task-notification> <task-id>b4b3</task-id> …"),
        ])
        let found = FloatLimitStall.limitErrorAt(transcriptTail: data)
        #expect(found.map { abs($0.timeIntervalSince(errorAt)) < 0.01 } == true)
    }

    @Test func aLaterAnswerOrAnInterruptMeansNoStall() {
        // The new login answered after the old error (resumed and working).
        #expect(FloatLimitStall.limitErrorAt(transcriptTail: tail([limitError(at: ago(300)), assistant(at: ago(10))])) == nil)
        // Esc after the error: the user stopped it, never auto-continue.
        #expect(FloatLimitStall.limitErrorAt(transcriptTail: tail([
            limitError(at: ago(300)), user(at: ago(200), text: "[Request interrupted by user]"),
        ])) == nil)
        // A plain 429 throttle and other API errors are not a usage limit.
        #expect(FloatLimitStall.limitErrorAt(transcriptTail: tail([
            limitError(at: ago(60), text: "API Error: 429 {\"type\":\"rate_limit_error\"}"),
        ])) == nil)
        #expect(FloatLimitStall.limitErrorAt(transcriptTail: tail([
            limitError(at: ago(60), text: "API Error: 500", error: "server_error"),
        ])) == nil)
        // Prose about limits written by the model is not an API error.
        #expect(FloatLimitStall.limitErrorAt(transcriptTail: tail([
            assistant(at: ago(60), text: "You've hit your 5-hour limit · resets 7pm"),
        ])) == nil)
        #expect(FloatLimitStall.limitErrorAt(transcriptTail: Data()) == nil)
    }

    @Test func anErrorFromBeforeTheLastSwitchNeverCounts() {
        // Stale evidence after a resume: the error belongs to the login the pane already left.
        #expect(!FloatLimitStall.errorCounts(ago(300), lastSwitch: ago(100)))
        #expect(FloatLimitStall.errorCounts(ago(50), lastSwitch: ago(100)))
        #expect(FloatLimitStall.errorCounts(ago(50), lastSwitch: nil))
        #expect(!FloatLimitStall.errorCounts(nil, lastSwitch: nil))
    }

    private func entry(at date: Date, content: Any, origin: String? = nil, meta: Bool = false) -> String {
        var body: [String: Any] = ["type": "user", "timestamp": iso(date), "message": ["role": "user", "content": content]]
        if let origin { body["origin"] = ["kind": origin] }
        if meta { body["isMeta"] = true }
        return json(body)
    }

    @Test func errorThenHumanPromptWithNoAssistantYetIsNotStalled() {
        // A new prompt after an old limit error starts a new turn (still thinking): the old error says nothing about it.
        let typed = tail([limitError(at: ago(600)), entry(at: ago(60), content: "next one please", origin: "human")])
        #expect(FloatLimitStall.limitErrorAt(transcriptTail: typed) == nil)
        let quiet = ago(FloatLimitStall.settle + 1)
        #expect(!FloatLimitStall.isStalled(phase: .running, phaseAt: quiet,
                                           errorAt: FloatLimitStall.limitErrorAt(transcriptTail: typed), transcriptFound: true,
                                           screenShowsLimit: true, lastSwitch: nil, now: now))
        // Older entries without `origin`: plain prompt text counts as human too.
        #expect(FloatLimitStall.limitErrorAt(transcriptTail: tail([limitError(at: ago(600)), user(at: ago(60), text: "go on")])) == nil)
    }

    @Test func noticesMetaLinesAndToolResultsAfterTheErrorStillCount() {
        let data = tail([
            limitError(at: ago(300)),
            entry(at: ago(250), content: "<task-notification> done </task-notification>", origin: "task-notification"),
            entry(at: ago(240), content: "[Earlier usage-limit notes no longer apply]", meta: true),
            entry(at: ago(230), content: [["type": "tool_result", "tool_use_id": "t1", "content": "ok"]]),
            user(at: ago(220), text: "<system-reminder>queued</system-reminder>"),
        ])
        #expect(FloatLimitStall.limitErrorAt(transcriptTail: data) != nil)
        #expect(FloatLimitStall.limitError(transcriptTail: data)?.fiveHour == true)
        #expect(FloatLimitStall.limitError(transcriptTail: tail([
            limitError(at: ago(300), text: "You've hit your weekly limit · resets Dec 6, 9am"),
        ]))?.fiveHour == false)
    }

    @Test func afterARestartAnErrorOlderThanAResetIsStale() {
        // No switch on record (Floaterm restarted): the account reset after the error and has quota now.
        let quiet = ago(FloatLimitStall.settle + 1)
        let errorAt = ago(3 * 3600)
        // The 5-hour reset passed an hour ago (raw window keeps the passed reset time).
        let passed = window(used: 100, resetIn: -3600)
        #expect(FloatLimitStall.isStaleByReset(errorAt, fiveHour: passed, sevenDay: window(used: 40, resetIn: 86400), now: now))
        #expect(!FloatLimitStall.isStalled(phase: .running, phaseAt: quiet, errorAt: errorAt, transcriptFound: true,
                                           screenShowsLimit: false, lastSwitch: nil, now: now,
                                           fiveHour: passed, sevenDay: window(used: 40, resetIn: 86400)))
        // The next window already started after the error (its reset is 5 hours after that start).
        #expect(FloatLimitStall.isStaleByReset(errorAt, fiveHour: window(used: 10, resetIn: 4 * 3600), sevenDay: nil, now: now))
        // Same window still running (started before the error) or quota still at 0: the limit holds.
        #expect(!FloatLimitStall.isStaleByReset(errorAt, fiveHour: window(used: 10, resetIn: 3600), sevenDay: nil, now: now))
        #expect(!FloatLimitStall.isStaleByReset(errorAt, fiveHour: passed, sevenDay: window(used: 100, resetIn: 86400), now: now))
        #expect(FloatLimitStall.isStalled(phase: .running, phaseAt: quiet, errorAt: errorAt, transcriptFound: true,
                                          screenShowsLimit: false, lastSwitch: nil, now: now,
                                          fiveHour: window(used: 100, resetIn: 3600), sevenDay: nil))
        // A weekly limit is not over when only the 5-hour window reset.
        #expect(!FloatLimitStall.isStaleByReset(errorAt, fiveHourLimit: false, fiveHour: passed, sevenDay: nil, now: now))
        // Unknown quota never makes it stale.
        #expect(!FloatLimitStall.isStaleByReset(errorAt, fiveHour: nil, sevenDay: nil, now: now))
        #expect(!FloatLimitStall.isStaleByReset(errorAt, fiveHour: window(used: 10, resetIn: nil), sevenDay: nil, now: now))
    }

    @Test func anUnchangedTranscriptIsNotReadAgain() {
        let file = URL(fileURLWithPath: "/tmp/s.jsonl")
        let reading = FloatLimitStall.Reading(sessionID: "s", configDirectory: "/p/a", file: file, size: 10, modified: now,
                                              error: nil)
        #expect(FloatLimitStall.readingHolds(reading, sessionID: "s", configDirectory: "/p/a", size: 10, modified: now))
        #expect(!FloatLimitStall.readingHolds(reading, sessionID: "s", configDirectory: "/p/a", size: 11, modified: now))
        #expect(!FloatLimitStall.readingHolds(reading, sessionID: "s", configDirectory: "/p/a", size: 10, modified: ago(1)))
        #expect(!FloatLimitStall.readingHolds(reading, sessionID: "t", configDirectory: "/p/a", size: 10, modified: now))
        #expect(!FloatLimitStall.readingHolds(nil, sessionID: "s", configDirectory: "/p/a", size: 10, modified: now))
    }

    @Test func aResumeOnAnotherLoginLooksForTheTranscriptAgain() {
        // `--resume` keeps the session id; a login with its own projects/ folder writes a different file, so the old
        // login's file must not stand in for it (a new limit there would be missed).
        let reading = FloatLimitStall.Reading(sessionID: "s", configDirectory: "/p/a", file: URL(fileURLWithPath: "/p/a/s.jsonl"),
                                              size: 10, modified: now, error: nil)
        #expect(FloatLimitStall.readingFileHolds(reading, sessionID: "s", configDirectory: "/p/a"))
        #expect(!FloatLimitStall.readingFileHolds(reading, sessionID: "s", configDirectory: "/p/b"))
        #expect(!FloatLimitStall.readingFileHolds(reading, sessionID: "s", configDirectory: ""))
        #expect(!FloatLimitStall.readingHolds(reading, sessionID: "s", configDirectory: "/p/b", size: 10, modified: now))
    }

    @Test func aMissingTranscriptIsLookedForAgainOnlyAfterAWhile() {
        let miss = FloatLimitStall.Miss(sessionID: "s", configDirectory: "/p/a", at: ago(10))
        #expect(FloatLimitStall.missHolds(miss, sessionID: "s", configDirectory: "/p/a", now: now))
        #expect(!FloatLimitStall.missHolds(miss, sessionID: "s", configDirectory: "/p/a",
                                           now: ago(10).addingTimeInterval(FloatLimitStall.notFoundRecheck)))
        // New session or another login: look right away.
        #expect(!FloatLimitStall.missHolds(miss, sessionID: "t", configDirectory: "/p/a", now: now))
        #expect(!FloatLimitStall.missHolds(miss, sessionID: "s", configDirectory: "/p/b", now: now))
        #expect(!FloatLimitStall.missHolds(nil, sessionID: "s", configDirectory: "/p/a", now: now))
    }

    @Test func cachesOfClosedPanesAreDropped() {
        let cache = ["A": 1, "B": 2, "C": 3]
        #expect(FloatLimitStall.pruned(cache, keeping: ["A", "C", "D"]) == ["A": 1, "C": 3])
        #expect(FloatLimitStall.pruned(cache, keeping: []).isEmpty)
    }

    // MARK: Verdict

    @Test func aQuietRunningTurnEndingOnTheLimitErrorIsStalled() {
        let quiet = ago(FloatLimitStall.settle + 1)
        #expect(FloatLimitStall.isStalled(phase: .running, phaseAt: quiet, errorAt: ago(90), transcriptFound: true,
                                          screenShowsLimit: false, lastSwitch: nil, now: now))
    }

    @Test func noTranscriptEvidenceMeansNoStallWhateverTheScreenOrQuota() {
        let quiet = ago(FloatLimitStall.settle + 1)
        // Long thinking or a big Write being generated: running, quiet, no limit error. The screen is not consulted.
        #expect(!FloatLimitStall.isStalled(phase: .running, phaseAt: quiet, errorAt: nil, transcriptFound: true,
                                           screenShowsLimit: true, lastSwitch: nil, now: now))
        // Still receiving hooks.
        #expect(!FloatLimitStall.isStalled(phase: .running, phaseAt: ago(5), errorAt: ago(90), transcriptFound: true,
                                           screenShowsLimit: false, lastSwitch: nil, now: now))
        // A tool call waiting (PreToolUse writes question) or a finished turn is never a stalled running turn.
        #expect(!FloatLimitStall.isStalled(phase: .question, phaseAt: quiet, errorAt: ago(90), transcriptFound: true,
                                           screenShowsLimit: true, lastSwitch: nil, now: now))
        #expect(!FloatLimitStall.isStalled(phase: .done, phaseAt: quiet, errorAt: ago(90), transcriptFound: true,
                                           screenShowsLimit: true, lastSwitch: nil, now: now))
        #expect(!FloatLimitStall.isStalled(phase: nil, phaseAt: nil, errorAt: ago(90), transcriptFound: true,
                                           screenShowsLimit: true, lastSwitch: nil, now: now))
    }

    @Test func theScreenCountsOnlyWithoutATranscriptAndNotRightAfterASwitch() {
        let quiet = ago(FloatLimitStall.settle + 1)
        #expect(FloatLimitStall.isStalled(phase: .running, phaseAt: quiet, errorAt: nil, transcriptFound: false,
                                          screenShowsLimit: true, lastSwitch: nil, now: now))
        // The old limit line redrawn on the new login's screen must not move the pane again.
        #expect(!FloatLimitStall.isStalled(phase: .running, phaseAt: quiet, errorAt: nil, transcriptFound: false,
                                           screenShowsLimit: true, lastSwitch: ago(60), now: now))
        #expect(FloatLimitStall.isStalled(phase: .running, phaseAt: quiet, errorAt: nil, transcriptFound: false,
                                          screenShowsLimit: true, lastSwitch: ago(FloatLimitStall.screenAfterSwitch + 1),
                                          now: now))
    }

    @Test func theScreenLineMustBeTheExactLimitLineNearTheBottom() {
        #expect(FloatLimitStall.screenShowsLimitLine(
            "⏺ Bash(tail -n 3 log)\n  ⎿  ok\n\n  ⎿  You've hit your 5-hour limit · resets 7:10pm (Asia/Bangkok)\n\n> "))
        #expect(FloatLimitStall.screenShowsLimitLine("  ⎿  You’ve hit your weekly limit · resets Dec 6, 9am\n> "))
        // Warnings Claude Code shows before the limit.
        #expect(!FloatLimitStall.screenShowsLimitLine("Approaching usage limit · resets 7pm\n> "))
        #expect(!FloatLimitStall.screenShowsLimitLine("You've used 90% of your weekly limit · resets Dec 6\n> "))
        // The wording inside pane content: a diff, a log line, a quoted message.
        #expect(!FloatLimitStall.screenShowsLimitLine("+  You've hit your 5-hour limit · resets 7:10pm\n> "))
        #expect(!FloatLimitStall.screenShowsLimitLine("12:01 controller said You've hit your 5-hour limit · resets 7pm\n> "))
        // Far above the bottom.
        let old = "You've hit your 5-hour limit · resets 7:10pm\n" + String(repeating: "line\n", count: 40)
        #expect(!FloatLimitStall.screenShowsLimitLine(old))
    }

    @Test func aThrottledCheckKeepsTheLastVerdictForTheSameTurn() {
        // A deferred switch must not be dropped as "no longer limited" just because the check was throttled.
        let stateAt = ago(100)
        let cached = FloatLimitStall.Cached(checkedAt: ago(2), stateAt: stateAt, value: true)
        #expect(FloatLimitStall.cachedVerdict(cached, stateAt: stateAt, now: now) == true)
        // Stale, or a new turn (new hook): check again.
        #expect(FloatLimitStall.cachedVerdict(cached, stateAt: stateAt, now: now.addingTimeInterval(FloatLimitStall.recheck)) == nil)
        #expect(FloatLimitStall.cachedVerdict(cached, stateAt: ago(1), now: now) == nil)
        #expect(FloatLimitStall.cachedVerdict(nil, stateAt: stateAt, now: now) == nil)
    }

    // MARK: The switch goes through for a stalled turn (menu, controller, phone)

    @Test func aRunningPaneIsRefusedUnlessItsTurnIsStalledOnALimit() {
        #expect(FloatAccountSwitcher.refusesForWork(phase: .running, stalledOnLimit: false))
        #expect(!FloatAccountSwitcher.refusesForWork(phase: .running, stalledOnLimit: true))
        #expect(!FloatAccountSwitcher.refusesForWork(phase: .done, stalledOnLimit: false))
    }

    @Test(.needsSourceTree) func everySwitchCallerGetsTheStallCheck() throws {
        // The stall check lives in switchPane itself, so the menu, controller and phone paths share it.
        let source = try String(contentsOf: FloatTestSource.url("macos/Sources/Features/Float/FloatAccountSwitcher.swift"),
                                encoding: .utf8)
        #expect(source.contains("let stalledOnLimit = state == .running && FloatLimitStall.shared.isStalled(paneID: paneID, pane: pane)"))
        #expect(source.contains("if refusesForWork(phase: state, stalledOnLimit: stalledOnLimit) {"))
    }
}
