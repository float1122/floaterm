import AppKit
import Foundation
import Testing
@testable import Ghostty

/// Bug: an unsigned-presets alert opened at launch kept Allow and Deny gray for good. The alert ran
/// its modal loop inside a main-queue block, and the re-enable was a main-queue block too, so it never ran.
@MainActor
struct FloatSafeAlertTests {
    /// Spins the main run loop in the modal-panel mode (what runModal uses) until `deadline` or `done`.
    private func spinModal(until deadline: Date, done: () -> Bool = { false }) {
        while Date() < deadline && !done() {
            _ = RunLoop.main.run(mode: .modalPanel, before: min(deadline, Date().addingTimeInterval(0.05)))
        }
    }

    private func alertWithButtons() -> NSAlert {
        let alert = NSAlert()
        FloatSafeAlert.add(FloatControllerOwnerAsk.buttons, to: alert)
        return alert
    }

    @Test func armedButtonsComeBackWhileAModalLoopRunsInsideAMainQueueBlock() async {
        let alert = alertWithButtons()
        let enabled: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                FloatSafeAlert.arm(alert)
                let disabledAtFirst = alert.buttons.allSatisfy { !$0.isEnabled }
                self.spinModal(until: Date().addingTimeInterval(FloatSafeAlert.armDelay + 1.5)) {
                    alert.buttons.allSatisfy(\.isEnabled)
                }
                continuation.resume(returning: disabledAtFirst && alert.buttons.allSatisfy(\.isEnabled))
            }
        }
        #expect(enabled, "buttons stay gray when the modal loop runs inside a main-queue block")
    }

    @Test func modalAlertRunsLaterAndLeavesTheMainQueueFreeMeanwhile() async {
        let alert = alertWithButtons()
        var scheduled: [() -> Void] = []
        var response: NSApplication.ModalResponse?
        var queueRanDuringModal = false
        FloatSafeAlert.runModalLater(alert, schedule: { scheduled.append($0) }, run: { shown in
            // Stand-in for runModal. Checked before any spin: the arm timer itself fires after armDelay.
            #expect(shown.buttons.allSatisfy { !$0.isEnabled }, "armed when it opens")
            DispatchQueue.main.async { queueRanDuringModal = true }
            self.spinModal(until: Date().addingTimeInterval(0.3)) { queueRanDuringModal }
            return .alertSecondButtonReturn
        }, done: { response = $0 })
        #expect(response == nil, "not run on the caller's stack")
        #expect(scheduled.count == 1)
        scheduled.first?()
        #expect(response == .alertSecondButtonReturn)

        // The real scheduler runs the alert from a run-loop callout, so a main-queue job queued meanwhile runs.
        var realResponse: NSApplication.ModalResponse?
        var realQueueRan = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                FloatSafeAlert.runModalLater(alert, run: { _ in
                    DispatchQueue.main.async { realQueueRan = true }
                    self.spinModal(until: Date().addingTimeInterval(1.5)) { realQueueRan }
                    return .alertFirstButtonReturn
                }, done: { realResponse = $0; continuation.resume() })
            }
        }
        #expect(realResponse == .alertFirstButtonReturn)
        #expect(realQueueRan, "the main queue stayed blocked while the alert was up")
    }

    @Test func externalAssistantConfirmationSchedulesItsModal() {
        expectDeferredDenial(keys: ["\r", ""]) { modal, done in
            FloatAssistantTools.confirmLinkAnswerInApp(paneID: "pane", kind: .send, summary: "Send a draft",
                                                        modal: modal, done: done)
        }
    }

    @Test func externalPromptConfirmationSchedulesItsModal() {
        expectDeferredDenial(keys: ["\u{1b}", ""]) { modal, done in
            FloatPromptAnswer.confirmLinkAnswerInApp(paneID: "pane", choice: 1, label: "Run",
                                                      modal: modal, done: done)
        }
    }

    @Test func telegramRegistrationConfirmationSchedulesItsModal() {
        let user = FloatTelegram.User(id: 1, isBot: false, firstName: "Test", lastName: nil, username: nil)
        expectDeferredDenial(keys: ["\r", ""]) { modal, done in
            FloatOwnerBot.confirmInApp(user, modal: modal, done)
        }
    }

    private func expectDeferredDenial(
        keys: [String], present: (FloatSafeAlert.Modal, @escaping (Bool) -> Void) -> Void
    ) {
        var scheduled: [() -> Void] = []
        var modalRuns = 0
        var result: Bool?
        let modal = FloatSafeAlert.Modal(schedule: { scheduled.append($0) }, run: { alert in
            modalRuns += 1
            #expect(alert.buttons.map(\.keyEquivalent) == keys)
            return .cancel
        })
        present(modal) { result = $0 }
        #expect(modalRuns == 0)
        #expect(result == nil)
        #expect(scheduled.count == 1)
        scheduled.first?()
        #expect(modalRuns == 1)
        #expect(result == false)
    }

    @Test func controllerAsksWithoutAWindowFinishInRequestOrder() {
        var scheduled: [() -> Void] = []
        var events: [String] = []
        let second = FloatSafeAlert.Modal(schedule: { scheduled.append($0) }, run: { _ in
            events.append("show second")
            return .alertFirstButtonReturn
        })
        let first = FloatSafeAlert.Modal(schedule: { scheduled.append($0) }, run: { _ in
            events.append("show first")
            FloatControllerOwnerAsk.liveAsk(.adopt(pane: nil, session: nil), modal: second) { granted in
                #expect(!granted)
                events.append("finish second")
            }
            #expect(scheduled.isEmpty, "keep the second ask queued while the first modal runs")
            return .cancel
        })
        FloatControllerOwnerAsk.liveAsk(.adopt(pane: nil, session: nil), modal: first) { granted in
            #expect(!granted)
            events.append("finish first")
        }
        #expect(scheduled.count == 1)
        #expect(events.isEmpty)
        if !scheduled.isEmpty { scheduled.removeFirst()() }
        #expect(events == ["show first", "finish first"])
        #expect(scheduled.count == 1)
        if !scheduled.isEmpty { scheduled.removeFirst()() }
        #expect(events == ["show first", "finish first", "show second", "finish second"])
    }

    @Test func denyIsTheDefaultAndAllowStillNeedsOwnerPresence() {
        let request = FloatControllerOwnerAsk.Request.adoptPresets(lines: ["a"], refused: 0)
        // Deny (first, Escape) and a closed alert are a no without asking for Touch ID.
        for response in [NSApplication.ModalResponse.alertFirstButtonReturn, .abort, .cancel, .stop] {
            let presence = FakeOwnerPresence(.approved)
            var result: Bool?
            FloatControllerOwnerAsk.answer(request, response: response, presence: presence) { result = $0 }
            #expect(result == false)
            #expect(presence.calls == 0)
        }
        #expect(FloatControllerOwnerAsk.buttons.first?.title.hasPrefix("거절") == true)
        #expect(FloatControllerOwnerAsk.buttons.allSatisfy { $0.keyEquivalent != "\r" }, "Return approves nothing")
        // Allow counts only after the owner check.
        for (presenceResult, expected) in [(FloatOwnerPresenceResult.approved, true), (.failed, false), (.cancelled, false)] {
            let presence = FakeOwnerPresence(presenceResult)
            var result: Bool?
            FloatControllerOwnerAsk.answer(request, response: .alertSecondButtonReturn, presence: presence) { result = $0 }
            #expect(result == expected)
            #expect(presence.calls == 1)
        }
        // A page with only refused presets offers OK alone: its button never signs anything.
        let presence = FakeOwnerPresence(.approved)
        var result: Bool?
        FloatControllerOwnerAsk.answer(.adoptPresets(lines: [], refused: 2), response: .alertSecondButtonReturn,
                                       presence: presence) { result = $0 }
        #expect(result == false)
        #expect(presence.calls == 0)
    }

    @Test func armedButtonsStayOffUntilTheDelayPasses() async {
        let alert = alertWithButtons()
        FloatSafeAlert.arm(alert)
        #expect(alert.buttons.allSatisfy { !$0.isEnabled })
        spinModal(until: Date().addingTimeInterval(FloatSafeAlert.armDelay * 0.5))
        #expect(alert.buttons.allSatisfy { !$0.isEnabled }, "a stray click right away must not approve")
    }
}
