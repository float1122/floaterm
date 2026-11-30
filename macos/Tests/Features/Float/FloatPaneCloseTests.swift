import Foundation
import Testing
@testable import Ghostty

struct FloatPaneCloseTests {
    private let controller = "AAAAAAAA-0000-0000-0000-000000000001"
    private let target = "BBBBBBBB-0000-0000-0000-000000000002"

    private func facts(exists: Bool = true, running: Bool? = true, phase: FloatPaneState.Phase? = .done,
                       subagents: Int = 0, background: Bool = false) -> FloatPaneCloseRules.PaneFacts {
        .init(exists: exists, claudeRunning: running, phase: phase, subagents: subagents, backgroundBusy: background)
    }

    private func refusal(_ facts: FloatPaneCloseRules.PaneFacts, paneID: String? = nil, force: Bool = false) -> FloatPaneCloseRules.Refusal? {
        FloatPaneCloseRules.refusal(paneID: paneID ?? target, callerPaneID: controller, facts: facts, force: force)
    }

    @Test func idlePaneCloses() {
        #expect(refusal(facts(phase: .done)) == nil)
        #expect(refusal(facts(phase: .idle)) == nil)
        #expect(refusal(facts(running: false, phase: nil)) == nil)
    }

    @Test func controllersOwnPaneNeverCloses() {
        let own = refusal(facts(), paneID: controller.lowercased(), force: true)
        #expect(own?.forceable == false)
        #expect(own?.message.contains("컨트롤러") == true)
    }

    @Test func unknownPaneNeverCloses() {
        let missing = refusal(facts(exists: false), force: true)
        #expect(missing?.forceable == false)
        #expect(missing?.message.contains("찾을 수 없어") == true)
    }

    @Test func runningTurnOrQuestionNeedsForce() {
        for phase in [FloatPaneState.Phase.running, .question] {
            let busy = refusal(facts(phase: phase))
            #expect(busy?.forceable == true)
            #expect(busy?.message.contains(phase.rawValue) == true)
            #expect(refusal(facts(phase: phase), force: true) == nil)
        }
    }

    @Test func unjudgedClaudeStillCountsItsTurn() {
        #expect(refusal(facts(running: nil, phase: .running))?.forceable == true)
    }

    @Test func staleRunningStateOfExitedClaudeDoesNotBlock() {
        #expect(refusal(facts(running: false, phase: .running)) == nil)
    }

    @Test func subagentsOrBackgroundNeedForce() {
        let agents = refusal(facts(subagents: 2))
        #expect(agents?.forceable == true)
        #expect(agents?.message.contains("서브에이전트가 2개") == true)
        #expect(refusal(facts(subagents: 2), force: true) == nil)
        #expect(refusal(facts(running: false, phase: nil, subagents: 1))?.forceable == true)
        #expect(refusal(facts(background: true))?.message.contains("백그라운드") == true)
        #expect(refusal(facts(background: true), force: true) == nil)
    }

    @Test func crashedOrStoppedPaneCloses() {
        #expect(refusal(facts(running: false, phase: .crashed)) == nil)
        #expect(refusal(facts(phase: .stopFailed)) == nil)
        #expect(refusal(facts(phase: .off)) == nil)
    }

    @Test func toolIsControllerOnly() {
        #expect(FloatControllerTools.handles("pane_close"))
        #expect(FloatPaneCloseTools.names == ["pane_close"])
    }
}
