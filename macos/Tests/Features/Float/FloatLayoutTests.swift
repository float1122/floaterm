import Foundation
import Testing
@testable import Ghostty

private func layoutTemporaryURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("floatterm-layout-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent(name)
}

private func leafNode(_ id: String, cwd: String? = nil, launch: FloatLaunch? = nil) -> FloatLayoutSnapshot.Node {
    .leaf(FloatLayoutSnapshot.Leaf(paneID: id, cwd: cwd, launch: launch, sessionID: nil, title: nil))
}

private func splitNode(horizontal: Bool = true, ratio: Double = 0.5,
                       _ left: FloatLayoutSnapshot.Node, _ right: FloatLayoutSnapshot.Node) -> FloatLayoutSnapshot.Node {
    .split(FloatLayoutSnapshot.Split(horizontal: horizontal, ratio: ratio, left: left, right: right))
}

private func sampleSnapshot() -> FloatLayoutSnapshot {
    let claude = FloatLaunch(presetName: "앱B", command: "claude --resume 0f4514dd-be2d-4987-a3bf-551dd04bd5f4", profileID: "default")
    let tab = FloatLayoutSnapshot.Tab(
        root: splitNode(horizontal: false,
                        leafNode("A1", cwd: "/Users/you/control-room", launch: claude),
                        splitNode(leafNode("B2", cwd: "/tmp"), leafNode("C3"))),
        zoomedPath: [true])
    let window = FloatLayoutSnapshot.Window(
        frame: FloatLayoutRect(x: 120, y: 80, width: 900, height: 600),
        displayID: 3,
        tabs: [tab],
        selectedTab: 0)
    return FloatLayoutSnapshot(windows: [window])
}

struct FloatLayoutSnapshotTests {
    @Test func roundTripKeepsEveryField() throws {
        let snapshot = sampleSnapshot()

        let data = try snapshot.encoded()
        let decoded = FloatLayoutSnapshot.decode(data)

        #expect(decoded == snapshot)
        #expect(decoded?.version == FloatLayoutSnapshot.currentVersion)
    }

    @Test func rejectsNewerVersion() throws {
        var snapshot = sampleSnapshot()
        snapshot.version = FloatLayoutSnapshot.currentVersion + 1

        let data = try snapshot.encoded()

        #expect(FloatLayoutSnapshot.decode(data) == nil)
    }

    @Test func rejectsVersionZero() throws {
        var snapshot = sampleSnapshot()
        snapshot.version = 0

        let data = try snapshot.encoded()

        #expect(FloatLayoutSnapshot.decode(data) == nil)
    }

    @Test func rejectsGarbage() {
        #expect(FloatLayoutSnapshot.decode(Data("not json".utf8)) == nil)
        #expect(FloatLayoutSnapshot.decode(Data("{\"windows\":[]}".utf8)) == nil)
    }

    @Test func emptyWindowListIsValid() throws {
        let snapshot = FloatLayoutSnapshot(windows: [])

        let decoded = FloatLayoutSnapshot.decode(try snapshot.encoded())

        #expect(decoded == snapshot)
    }
}

struct FloatLayoutTreeTests {
    @Test func leavesAreInOrder() {
        let node = splitNode(leafNode("A"), splitNode(leafNode("B"), leafNode("C")))

        #expect(FloatLayoutTree.leaves(node).map(\.paneID) == ["A", "B", "C"])
    }

    @Test func zoomPathFindsLeafAndSubtree() {
        let node = splitNode(leafNode("A"), splitNode(leafNode("B"), leafNode("C")))

        #expect(FloatLayoutTree.path(to: ["A"], in: node) == [false])
        #expect(FloatLayoutTree.path(to: ["B", "C"], in: node) == [true])
        #expect(FloatLayoutTree.path(to: ["C"], in: node) == [true, true])
        #expect(FloatLayoutTree.path(to: ["X"], in: node) == nil)
    }

    @Test func subtreeFollowsPath() {
        let node = splitNode(leafNode("A"), splitNode(leafNode("B"), leafNode("C")))

        #expect(FloatLayoutTree.subtree(node, at: [true, false]) == leafNode("B"))
        #expect(FloatLayoutTree.subtree(node, at: []) == node)
        #expect(FloatLayoutTree.subtree(node, at: [false, false]) == nil)
    }
}

struct FloatLayoutRulesTests {
    @Test func restoresOnlyWhenNothingOpenAndSnapshotHasTabs() {
        let snapshot = sampleSnapshot()

        #expect(FloatLayoutRules.restoreDecision(alreadyDecided: false, openTerminalWindows: 0, snapshot: snapshot) == .restore)
        #expect(FloatLayoutRules.restoreDecision(alreadyDecided: false, openTerminalWindows: 0, snapshot: nil) == .noSnapshot)
        #expect(FloatLayoutRules.restoreDecision(alreadyDecided: false, openTerminalWindows: 0, snapshot: FloatLayoutSnapshot(windows: [])) == .noSnapshot)
    }

    @Test func macOSRestorationWinsOverSnapshot() {
        let decision = FloatLayoutRules.restoreDecision(alreadyDecided: false, openTerminalWindows: 2, snapshot: sampleSnapshot())

        #expect(decision == .appKitWindowsOpen)
    }

    @Test func neverRestoresTwice() {
        let decision = FloatLayoutRules.restoreDecision(alreadyDecided: true, openTerminalWindows: 0, snapshot: sampleSnapshot())

        #expect(decision == .alreadyDecided)
    }

    @Test func tabNeedsUniquePanesAndValidZoomPath() {
        let unique = FloatLayoutSnapshot.Tab(root: splitNode(leafNode("A"), leafNode("B")), zoomedPath: nil)
        let duplicate = FloatLayoutSnapshot.Tab(root: splitNode(leafNode("A"), leafNode("A")), zoomedPath: nil)
        let badZoom = FloatLayoutSnapshot.Tab(root: splitNode(leafNode("A"), leafNode("B")), zoomedPath: [true, true])

        #expect(FloatLayoutRules.isRestorableTab(unique))
        #expect(!FloatLayoutRules.isRestorableTab(duplicate))
        #expect(!FloatLayoutRules.isRestorableTab(badZoom))
    }

    @Test func ratioIsClampedAndNonFiniteFallsBackToHalf() {
        #expect(FloatLayoutRules.clampRatio(0.0) == 0.05)
        #expect(FloatLayoutRules.clampRatio(1.0) == 0.95)
        #expect(FloatLayoutRules.clampRatio(0.3) == 0.3)
        #expect(FloatLayoutRules.clampRatio(.nan) == 0.5)
    }

    @Test func resumeSessionIsReadFromClaudeCommandOnly() {
        let id = "0F4514DD-BE2D-4987-A3BF-551DD04BD5F4"

        #expect(FloatLayoutRules.resumeSessionID(in: "claude --resume \(id)") == id.lowercased())
        #expect(FloatLayoutRules.resumeSessionID(in: "claude -r '\(id)' --model opus") == id.lowercased())
        #expect(FloatLayoutRules.resumeSessionID(in: "claude --continue") == nil)
        #expect(FloatLayoutRules.resumeSessionID(in: "claude --resume not-a-uuid") == nil)
        #expect(FloatLayoutRules.resumeSessionID(in: "vim --resume \(id)") == nil)
    }
}

struct FloatLayoutGeometryTests {
    private let main = FloatLayoutScreen(displayID: 1, visible: FloatLayoutRect(x: 0, y: 0, width: 1512, height: 949))
    private let external = FloatLayoutScreen(displayID: 7, visible: FloatLayoutRect(x: 1512, y: -200, width: 2560, height: 1400))

    @Test func frameOnScreenIsUnchanged() {
        let frame = FloatLayoutRect(x: 100, y: 100, width: 800, height: 600)

        #expect(FloatLayoutGeometry.clamp(frame, displayID: 1, screens: [main, external]) == frame)
    }

    @Test func frameFromDisconnectedDisplayMovesOntoAvailableScreen() {
        let frame = FloatLayoutRect(x: 5000, y: 5000, width: 800, height: 600)

        let clamped = FloatLayoutGeometry.clamp(frame, displayID: 99, screens: [main])

        #expect(clamped.x == 1512 - 800)
        #expect(clamped.y == 949 - 600)
    }

    @Test func savedDisplayWinsWhenConnected() {
        let frame = FloatLayoutRect(x: 2000, y: 100, width: 800, height: 600)

        let clamped = FloatLayoutGeometry.clamp(frame, displayID: 7, screens: [main, external])

        #expect(clamped == frame)
    }

    @Test func oversizedFrameShrinksToScreen() {
        let frame = FloatLayoutRect(x: 0, y: 0, width: 4000, height: 3000)

        let clamped = FloatLayoutGeometry.clamp(frame, displayID: 1, screens: [main])

        #expect(clamped.width == 1512)
        #expect(clamped.height == 949)
    }

    @Test func noScreensLeavesFrameAlone() {
        let frame = FloatLayoutRect(x: 10, y: 20, width: 300, height: 200)

        #expect(FloatLayoutGeometry.clamp(frame, displayID: nil, screens: []) == frame)
    }
}

struct FloatDebouncerTests {
    /// Holds scheduled work so a test decides when (and whether) it runs.
    private final class FakeScheduler {
        var pending: [() -> Void] = []
        var delays: [TimeInterval] = []

        func schedule(_ delay: TimeInterval, _ work: @escaping () -> Void) {
            delays.append(delay)
            pending.append(work)
        }

        func runAll() {
            let work = pending
            pending = []
            work.forEach { $0() }
        }
    }

    @Test func burstFiresOnceAfterLastRequest() {
        let scheduler = FakeScheduler()
        var fired = 0
        let debouncer = FloatDebouncer(delay: 1.5, scheduler: scheduler.schedule) { fired += 1 }

        debouncer.request()
        debouncer.request()
        debouncer.request()
        scheduler.runAll()

        #expect(fired == 1)
        #expect(scheduler.delays == [1.5, 1.5, 1.5])
    }

    @Test func cancelDropsPendingRequest() {
        let scheduler = FakeScheduler()
        var fired = 0
        let debouncer = FloatDebouncer(delay: 1.5, scheduler: scheduler.schedule) { fired += 1 }

        debouncer.request()
        debouncer.cancel()
        scheduler.runAll()

        #expect(fired == 0)
    }

    @Test func requestAfterFireFiresAgain() {
        let scheduler = FakeScheduler()
        var fired = 0
        let debouncer = FloatDebouncer(delay: 1.5, scheduler: scheduler.schedule) { fired += 1 }

        debouncer.request()
        scheduler.runAll()
        debouncer.request()
        scheduler.runAll()

        #expect(fired == 2)
    }
}

struct FloatLayoutStoreTests {
    @Test func writeKeepsPreviousFileAndReadsBack() throws {
        let url = layoutTemporaryURL("layout.json")
        let previous = url.deletingLastPathComponent().appendingPathComponent("layout.prev.json")
        let first = try FloatLayoutSnapshot(windows: []).encoded()
        let second = try sampleSnapshot().encoded()

        try FloatLayoutStore.write(first, to: url, keepingPrevious: previous)
        try FloatLayoutStore.write(second, to: url, keepingPrevious: previous)

        #expect(FloatLayoutStore.read(from: url) == sampleSnapshot())
        #expect(FloatLayoutStore.read(from: previous) == FloatLayoutSnapshot(windows: []))
    }

    @Test func unreadableFileReadsAsNil() throws {
        let url = layoutTemporaryURL("layout.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: url)

        #expect(FloatLayoutStore.read(from: url) == nil)
    }
}
