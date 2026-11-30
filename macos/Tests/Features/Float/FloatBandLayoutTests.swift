import AppKit
import Foundation
import Testing
@testable import Ghostty

/// The menu-bar band shows cats plus CPU/RAM/disk, and falls back to cats only when macOS hides it
/// (e.g. not enough room right of the notch).
struct FloatBandLayoutTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func after(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    @Test func startsFullAndStaysFullWhileVisible() {
        var layout = FloatBandLayout()
        #expect(layout.mode == .full)
        for second in stride(from: 0.0, to: 60, by: 2) {
            #expect(layout.observe(visible: true, now: after(second)) == .full)
        }
    }

    @Test func oneHiddenCheckIsNotEnoughToGoCompact() {
        var layout = FloatBandLayout()
        #expect(layout.observe(visible: false, now: after(0)) == .full)
        #expect(layout.observe(visible: true, now: after(2)) == .full)
        #expect(layout.observe(visible: false, now: after(4)) == .full)
    }

    @Test func consecutiveHiddenChecksSwitchToCompact() {
        var layout = FloatBandLayout()
        _ = layout.observe(visible: false, now: after(0))
        #expect(layout.observe(visible: false, now: after(2)) == .compact)
    }

    @Test func compactStaysUntilTheRetryIntervalThenTriesFullAgain() {
        var layout = FloatBandLayout()
        _ = layout.observe(visible: false, now: after(0))
        _ = layout.observe(visible: false, now: after(2))
        // Visible as cats only: stay compact before the retry interval.
        #expect(layout.observe(visible: true, now: after(4)) == .compact)
        #expect(layout.observe(visible: true, now: after(2 + FloatBandLayout.baseRetry - 1)) == .compact)
        #expect(layout.observe(visible: true, now: after(2 + FloatBandLayout.baseRetry)) == .full)
    }

    @Test func aFailedRetryDoublesTheWaitUpToTheCap() {
        var layout = FloatBandLayout()
        var now: TimeInterval = 0
        func hideUntilCompact() {
            _ = layout.observe(visible: false, now: after(now)); now += 2
            #expect(layout.observe(visible: false, now: after(now)) == .compact)
            now += 2
            _ = layout.observe(visible: true, now: after(now)) // cats-only band is on screen
        }
        hideUntilCompact()
        #expect(layout.retryDelay == FloatBandLayout.baseRetry)
        now += FloatBandLayout.baseRetry
        #expect(layout.observe(visible: true, now: after(now)) == .full)
        now += 2
        hideUntilCompact()
        #expect(layout.retryDelay == FloatBandLayout.baseRetry * 2)
        for _ in 0..<10 {
            now += layout.retryDelay
            #expect(layout.observe(visible: true, now: after(now)) == .full)
            now += 2
            hideUntilCompact()
        }
        #expect(layout.retryDelay == FloatBandLayout.maxRetry)
    }

    @Test func compactThatIsAlsoHiddenDoesNotGrowTheBackoff() {
        // The whole menu bar is hidden (full-screen app, auto-hide): not a width problem.
        var layout = FloatBandLayout()
        _ = layout.observe(visible: false, now: after(0))
        _ = layout.observe(visible: false, now: after(2))
        _ = layout.observe(visible: false, now: after(4))
        #expect(layout.observe(visible: false, now: after(2 + FloatBandLayout.baseRetry)) == .full)
        _ = layout.observe(visible: false, now: after(4 + FloatBandLayout.baseRetry))
        #expect(layout.observe(visible: false, now: after(6 + FloatBandLayout.baseRetry)) == .compact)
        #expect(layout.retryDelay == FloatBandLayout.baseRetry)
    }

    @Test func aFullBandThatStaysVisibleResetsTheBackoff() {
        var layout = FloatBandLayout()
        _ = layout.observe(visible: false, now: after(0))
        _ = layout.observe(visible: false, now: after(2))
        _ = layout.observe(visible: true, now: after(4))
        _ = layout.observe(visible: true, now: after(2 + FloatBandLayout.baseRetry))
        _ = layout.observe(visible: false, now: after(4 + FloatBandLayout.baseRetry))
        _ = layout.observe(visible: false, now: after(6 + FloatBandLayout.baseRetry))
        _ = layout.observe(visible: true, now: after(8 + FloatBandLayout.baseRetry))
        #expect(layout.retryDelay == FloatBandLayout.baseRetry * 2)
        let retry = 6 + FloatBandLayout.baseRetry * 3
        #expect(layout.observe(visible: true, now: after(retry)) == .full)
        _ = layout.observe(visible: true, now: after(retry + FloatBandLayout.settle))
        #expect(layout.retryDelay == FloatBandLayout.baseRetry)
    }

    @Test func screenChangeRetriesFullAtOnceWithTheBaseWait() {
        var layout = FloatBandLayout()
        _ = layout.observe(visible: false, now: after(0))
        _ = layout.observe(visible: false, now: after(2))
        _ = layout.observe(visible: true, now: after(4))
        layout.screenChanged()
        #expect(layout.mode == .full)
        #expect(layout.retryDelay == FloatBandLayout.baseRetry)
        #expect(layout.observe(visible: true, now: after(6)) == .full)
    }

    // MARK: Band title

    private func reading() -> FloatSystemReading {
        let memory = FloatMemoryMath.breakdown(total: 16_000_000_000, pageSize: 16_384, active: 400_000, wired: 100_000,
                                               compressed: 50_000, external: 0, purgeable: 0, free: 0)
        return FloatSystemReading(cpuPercent: 37, memory: memory, swap: FloatSwapUsage(used: 0, total: 0),
                                  swapGrowing: false, pressure: .normal)
    }

    private func attachments(_ title: NSAttributedString) -> Int {
        var count = 0
        title.enumerateAttribute(.attachment, in: NSRange(location: 0, length: title.length)) { value, _, _ in
            if value != nil { count += 1 }
        }
        return count
    }

    @Test func fullBandHasCatsAndNumbersButNoQuota() {
        let pingko = FloatStatusItem.catSegment(NSTextAttachment(), image: nil)
        let aka = FloatStatusItem.catSegment(NSTextAttachment(), image: nil)
        let title = FloatStatusItem.bandTitle(reading(), disk: (available: 42_000_000_000, total: 500_000_000_000),
                                              pingko: pingko, aka: aka, mode: .full)
        #expect(attachments(title) == 2)
        #expect(title.string.contains("CPU 37%"))
        #expect(title.string.contains("RAM"))
        #expect(title.string.contains("디스크"))
        #expect(!title.string.contains("한도"))
    }

    @Test func compactBandIsCatsOnly() {
        let pingko = FloatStatusItem.catSegment(NSTextAttachment(), image: nil)
        let aka = FloatStatusItem.catSegment(NSTextAttachment(), image: nil)
        let title = FloatStatusItem.bandTitle(reading(), disk: (available: 42_000_000_000, total: 500_000_000_000),
                                              pingko: pingko, aka: aka, mode: .compact)
        #expect(attachments(title) == 2)
        #expect(title.string.rangeOfCharacter(from: .decimalDigits) == nil)
        #expect(!title.string.contains("CPU"))
    }

    @Test func withCatsOffTheBandKeepsTheNumbersEvenInCompact() {
        let title = FloatStatusItem.bandTitle(reading(), disk: nil, pingko: nil, aka: nil, mode: .compact)
        #expect(attachments(title) == 0)
        #expect(title.string.hasPrefix("CPU 37%"))
    }
}
