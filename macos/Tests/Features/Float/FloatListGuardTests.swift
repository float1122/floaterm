import Foundation
import Security
import Testing
@testable import Ghostty

/// Trust lists (work roots) count only in content the owner confirmed in the app.
struct FloatListGuardTests {
    private final class MemoryStore: FloatListPinStore {
        var state: FloatListPinState?
        var saves = 0
        func load() -> FloatListPinState? { state }
        func save(_ state: FloatListPinState) {
            self.state = state
            saves += 1
        }
    }

    /// A list file, a store and a recorder of the questions asked; answers are given by hand.
    private final class Harness {
        var file: String?
        let store = MemoryStore()
        var asked: [[String]] = []
        var pending: [(FloatListGuard.Confirmation) -> Void] = []
        var now = Date(timeIntervalSince1970: 1_000_000)

        func makeGuard() -> FloatListGuard {
            FloatListGuard(name: "work-roots", store: store, readFile: { [unowned self] in file },
                           entries: FloatWorkRoots.roots(fromList:),
                           confirm: { [unowned self] _, added, answer in
                               asked.append(added)
                               pending.append(answer)
                           },
                           now: { [unowned self] in now })
        }

        func answer(_ yes: Bool) {
            let next = pending.removeFirst()
            next(yes ? .approved : .declined)
        }
    }

    /// The in-app trust question is a plain alert a pane's child can press through Accessibility:
    /// its 「허용」 counts only after the owner-presence check (Touch ID or Mac password) approves.
    @Test func anAllowCountsOnlyAfterOwnerPresence() {
        var answers: [FloatListGuard.Confirmation] = []
        let failed = FakeOwnerPresence(.failed)
        FloatListGuard.ownerAnswer(true, name: "owner-link", presence: failed) { answers.append($0) }
        let cancelled = FakeOwnerPresence(.cancelled)
        FloatListGuard.ownerAnswer(true, name: "owner-link", presence: cancelled) { answers.append($0) }
        let approved = FakeOwnerPresence(.approved)
        FloatListGuard.ownerAnswer(true, name: "owner-link", presence: approved) { answers.append($0) }
        let unused = FakeOwnerPresence(.approved)
        FloatListGuard.ownerAnswer(false, name: "owner-link", presence: unused) { answers.append($0) }
        #expect(answers == [.unverified, .unverified, .approved, .declined])
        #expect(failed.calls == 1)
        #expect(cancelled.calls == 1)
        #expect(approved.calls == 1)
        #expect(unused.calls == 0)
        #expect(approved.reasons.first?.contains("owner-link") == true)
    }

    @Test func noFileMeansNothingAndNoQuestion() {
        let h = Harness()
        let guardian = h.makeGuard()
        #expect(guardian.current() == "")
        #expect(h.asked.isEmpty)
        #expect(h.store.saves == 0)
    }

    @Test func aNewFileIsAskedOnceAndUnusedUntilAllowed() {
        let h = Harness()
        h.file = "/Volumes/X/Dev\n"
        let guardian = h.makeGuard()
        #expect(guardian.current() == "")
        #expect(guardian.current() == "")
        #expect(h.asked == [["/Volumes/X/Dev"]])
        h.answer(true)
        #expect(guardian.current() == "/Volumes/X/Dev\n")
        #expect(h.asked.count == 1)
        // Remembered across launches (a new guard on the same store).
        let again = h.makeGuard()
        #expect(again.current() == "/Volumes/X/Dev\n")
        #expect(h.asked.count == 1)
    }

    @Test func declinedContentIsNeverAskedAgainButNewContentIs() {
        let h = Harness()
        h.file = "/Volumes/X/Dev\n"
        let guardian = h.makeGuard()
        _ = guardian.current()
        h.answer(false)
        #expect(guardian.current() == "")
        #expect(h.makeGuard().current() == "")
        #expect(h.asked.count == 1)
        // Right after a "no", other new content waits quietly (no alert flood), still unused.
        h.file = "/Volumes/X/Dev\n/Volumes/Y/Work\n"
        #expect(guardian.current() == "")
        #expect(h.asked.count == 1)
        h.now = h.now.addingTimeInterval(FloatListGuard.cooldownAfterDecline + 1)
        #expect(guardian.current() == "")
        #expect(h.asked.count == 2)
        #expect(h.asked.last == ["/Volumes/X/Dev", "/Volumes/Y/Work"])
    }

    @Test func unverifiedApprovalKeepsThePinnedContentAndCanBeAskedAgain() throws {
        let h = Harness()
        let guardian = h.makeGuard()
        let pinned = "/Volumes/X/Dev\n"
        guardian.pin(pinned)
        h.file = pinned + "/Volumes/Y/Work\n"

        for result in [FloatOwnerPresenceResult.failed, .cancelled] {
            #expect(guardian.current() == pinned)
            try #require(h.pending.count == 1)
            h.now = h.now.addingTimeInterval(15)
            FloatListGuard.ownerAnswer(true, name: guardian.name, presence: FakeOwnerPresence(result),
                                       h.pending.removeFirst())
            #expect(h.store.saves == 1)
            #expect(h.store.state?.declinedHashes.isEmpty == true)
            #expect(guardian.current() == pinned)
            #expect(h.pending.isEmpty)

            h.now = h.now.addingTimeInterval(119)
            #expect(guardian.current() == pinned)
            #expect(h.pending.isEmpty)
            h.now = h.now.addingTimeInterval(1)
        }

        #expect(guardian.current() == pinned)
        #expect(h.asked == Array(repeating: ["/Volumes/Y/Work"], count: 3))
        try #require(h.pending.count == 1)
        h.answer(true)
        #expect(guardian.current() == h.file)
    }

    @Test func onlyOneQuestionPerListIsOpenAtATime() {
        let h = Harness()
        let guardian = h.makeGuard()
        for index in 0..<5 {
            h.file = "/Volumes/X/Dev\(index)\n"
            #expect(guardian.current() == "")
        }
        #expect(h.asked.count == 1)
        h.answer(true)
        // The allowed content is the one shown, not the file's latest content.
        #expect(guardian.current() == "/Volumes/X/Dev0\n")
        #expect(h.asked.count == 2)
        #expect(h.asked.last == ["/Volumes/X/Dev4"])
    }

    @Test func confirmedContentStaysInUseWhileAnAdditionWaits() {
        let h = Harness()
        h.file = "/Volumes/X/Dev\n"
        let guardian = h.makeGuard()
        _ = guardian.current()
        h.answer(true)
        h.file = "/Volumes/X/Dev\n/Volumes/Evil/x\n"
        #expect(guardian.current() == "/Volumes/X/Dev\n")
        #expect(h.asked.last == ["/Volumes/Evil/x"])
        h.answer(false)
        #expect(guardian.current() == "/Volumes/X/Dev\n")
        #expect(h.asked.count == 2)
    }

    @Test func removingEntriesOrCommentsNeedsNoQuestion() {
        let h = Harness()
        h.file = "/Volumes/X/Dev\n/Volumes/Y/Work\n"
        let guardian = h.makeGuard()
        _ = guardian.current()
        h.answer(true)
        h.file = "# kept only one\n/Volumes/Y/Work\n"
        #expect(guardian.current() == "# kept only one\n/Volumes/Y/Work\n")
        h.file = nil
        #expect(guardian.current() == "")
        #expect(h.asked.count == 1)
        // Adding the removed root back is a new trust: asked again.
        h.file = "/Volumes/X/Dev\n"
        #expect(guardian.current() == "")
        #expect(h.asked.count == 2)
    }

    @Test func thePureDecisionNamesOnlyTheAddedEntries() {
        let confirmed = FloatListPinState(confirmedHash: FloatListGuard.hash("/a/b\n"), confirmedText: "/a/b\n")
        let decision = FloatListGuard.decide(text: "/a/b\n/c/d\n", state: confirmed, entries: FloatWorkRoots.roots(fromList:))
        #expect(decision == .ask(fallback: "/a/b\n", added: ["/c/d"], hash: FloatListGuard.hash("/a/b\n/c/d\n")))
        #expect(FloatListGuard.decide(text: "/a/b\n", state: confirmed, entries: FloatWorkRoots.roots(fromList:)) == .use("/a/b\n", newState: nil))
        #expect(FloatListGuard.hash("x").count == 64)
    }

    @Test(.enabled(if: FloatKeychainGate.realKeychainAllowed && ProcessInfo.processInfo.environment["FLOATTERM_SKIP_KEYCHAIN_TESTS"] == nil))
    func theKeychainPinStoreRoundTripsInASelfOnlyItem() {
        let store = FloatKeychainListPinStore(name: "test", service: "do.float.term.list-pin.test-\(UUID().uuidString)")
        defer { SecItemDelete(store.item.baseQuery as CFDictionary) }
        #expect(store.load() == nil)
        let state = FloatListPinState(confirmedHash: "aa", confirmedText: "/a/b\n", declinedHashes: ["bb"])
        store.save(state)
        #expect(store.load() == state)
        var next = state
        next.declinedHashes.append("cc")
        store.save(next)
        #expect(store.load() == next)
    }
}
