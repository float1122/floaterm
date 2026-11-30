import Testing
@testable import Ghostty

struct FloatSessionAdoptTests {
    private let a3 = FloatProfile(id: "a3", name: "a3")

    @Test func aLiveSessionUnderAnotherLoginIsAdoptedOnce() {
        let current = FloatLaunch(presetName: "", command: "claude --resume 's1'", profileID: "a1", homeProfileID: "a3")
        #expect(FloatSessionTracker.adopts(previousID: "a1", observedID: "a3", sessionID: "s1", ended: false))
        // Applying the adoption moves the launch to the observed login, so the next status adopts nothing.
        let next = FloatSessionTracker.launch(current: current, sessionID: "s1", ended: false, profile: a3)
        #expect(next?.profileID == "a3")
        #expect(!FloatSessionTracker.adopts(previousID: next?.profileID, observedID: "a3", sessionID: "s1", ended: false))
    }

    @Test func anEndedSessionIsNeverAdopted() {
        // Loop case: phase off, the last status still names a session under a3 while the launch says a1.
        let current = FloatLaunch(presetName: "", command: "claude --resume 's1'", profileID: "a1", homeProfileID: "a3")
        #expect(!FloatSessionTracker.adopts(previousID: "a1", observedID: "a3", sessionID: "s1", ended: true))
        // The launch keeps its login, which is why adopting here would repeat on every status update.
        let next = FloatSessionTracker.launch(current: current, sessionID: "s1", ended: true, profile: a3)
        #expect(next?.profileID == "a1")
    }

    @Test func noSessionOrNoPreviousLoginAdoptsNothing() {
        #expect(!FloatSessionTracker.adopts(previousID: "a1", observedID: "a3", sessionID: nil, ended: false))
        #expect(!FloatSessionTracker.adopts(previousID: "a1", observedID: "a3", sessionID: "", ended: false))
        #expect(!FloatSessionTracker.adopts(previousID: nil, observedID: "a3", sessionID: "s1", ended: false))
        #expect(!FloatSessionTracker.adopts(previousID: "a3", observedID: "a3", sessionID: "s1", ended: false))
    }
}
