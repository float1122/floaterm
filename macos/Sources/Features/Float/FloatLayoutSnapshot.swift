import Foundation

/// The saved layout of every FloatTerm window, tab, split and pane. FloatLayoutStore writes it
/// and FloatLayoutRestorer reads it on launch. Pure: no AppKit types here.
struct FloatLayoutSnapshot: Codable, Equatable {
    static let currentVersion = 1

    var version: Int
    var windows: [Window]

    init(windows: [Window]) {
        self.version = Self.currentVersion
        self.windows = windows
    }

    /// One native window. Its tabs are the windows of one macOS tab group.
    struct Window: Codable, Equatable {
        var frame: FloatLayoutRect
        /// CoreGraphics display ID of the screen the window was on; nil when unknown.
        var displayID: UInt32?
        var tabs: [Tab]
        var selectedTab: Int
    }

    struct Tab: Codable, Equatable {
        var root: Node
        /// Zoomed subtree as a path from the root (false = left, true = right); nil when not zoomed.
        var zoomedPath: [Bool]?
    }

    indirect enum Node: Codable, Equatable {
        case leaf(Leaf)
        case split(Split)
    }

    struct Split: Codable, Equatable {
        var horizontal: Bool
        var ratio: Double
        var left: Node
        var right: Node
    }

    struct Leaf: Codable, Equatable {
        /// Surface UUID, kept across restarts so pane-keyed state (usage, controller) lines up.
        var paneID: String
        var cwd: String?
        var launch: FloatLaunch?
        /// Canonical Claude session resumed by `launch`, when it is a `claude --resume` command.
        var sessionID: String?
        var title: String?
        /// Hex HMAC-SHA256 over the pane, folder and launch (FloatLayoutIntegrity). nil on older saves
        /// and when the key was unavailable; such a launch is never re-run as saved.
        var launchMAC: String?
    }

    /// Decodes a snapshot. Nil when the data is not a snapshot or comes from a newer build.
    static func decode(_ data: Data) -> FloatLayoutSnapshot? {
        guard let snapshot = try? JSONDecoder().decode(FloatLayoutSnapshot.self, from: data) else { return nil }
        guard (1...currentVersion).contains(snapshot.version) else { return nil }
        return snapshot
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

struct FloatLayoutRect: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    var maxX: Double { x + width }
    var maxY: Double { y + height }

    /// Overlap area with `other`; zero when they do not overlap.
    func intersectionArea(with other: FloatLayoutRect) -> Double {
        let overlapWidth = min(maxX, other.maxX) - max(x, other.x)
        let overlapHeight = min(maxY, other.maxY) - max(y, other.y)
        guard overlapWidth > 0, overlapHeight > 0 else { return 0 }
        return overlapWidth * overlapHeight
    }
}

/// A screen as the clamp rule sees it: its display ID and visible (non-menu-bar, non-Dock) area.
struct FloatLayoutScreen: Equatable {
    var displayID: UInt32?
    var visible: FloatLayoutRect
}

enum FloatLayoutGeometry {
    /// Keeps a saved frame on a connected screen. The saved display wins when it is still
    /// connected; otherwise the screen with the largest overlap. Oversized frames shrink to fit.
    static func clamp(_ frame: FloatLayoutRect, displayID: UInt32?, screens: [FloatLayoutScreen]) -> FloatLayoutRect {
        guard let target = targetScreen(frame, displayID: displayID, screens: screens) else { return frame }
        let visible = target.visible
        let width = min(frame.width, visible.width)
        let height = min(frame.height, visible.height)
        let x = min(max(frame.x, visible.x), visible.maxX - width)
        let y = min(max(frame.y, visible.y), visible.maxY - height)
        return FloatLayoutRect(x: x, y: y, width: width, height: height)
    }

    static func targetScreen(_ frame: FloatLayoutRect, displayID: UInt32?, screens: [FloatLayoutScreen]) -> FloatLayoutScreen? {
        if let displayID, let same = screens.first(where: { $0.displayID == displayID }) {
            return same
        }
        return screens.max { a, b in
            a.visible.intersectionArea(with: frame) < b.visible.intersectionArea(with: frame)
        }
    }
}

enum FloatLayoutRestoreDecision: Equatable {
    case restore
    /// Restore already ran (or was decided) in this launch. Never restore twice.
    case alreadyDecided
    /// macOS restoration already produced terminal windows; the saved layout is not applied on top.
    case appKitWindowsOpen
    case noSnapshot
}

enum FloatLayoutRules {
    /// Split ratios outside this range would make a pane unusable after restore.
    static let ratioRange: ClosedRange<Double> = 0.05...0.95

    static func restoreDecision(alreadyDecided: Bool, openTerminalWindows: Int, snapshot: FloatLayoutSnapshot?) -> FloatLayoutRestoreDecision {
        if alreadyDecided { return .alreadyDecided }
        if openTerminalWindows > 0 { return .appKitWindowsOpen }
        guard let snapshot, snapshot.windows.contains(where: { !$0.tabs.isEmpty }) else { return .noSnapshot }
        return .restore
    }

    /// A tab can be rebuilt only when its pane IDs are unique and its zoom path points at a real subtree.
    static func isRestorableTab(_ tab: FloatLayoutSnapshot.Tab) -> Bool {
        let ids = FloatLayoutTree.leaves(tab.root).map(\.paneID)
        guard !ids.isEmpty, Set(ids).count == ids.count else { return false }
        guard let zoomedPath = tab.zoomedPath else { return true }
        return FloatLayoutTree.subtree(tab.root, at: zoomedPath) != nil
    }

    /// True when at least one tab in the snapshot can be rebuilt.
    static func hasRestorableTabs(_ snapshot: FloatLayoutSnapshot) -> Bool {
        snapshot.windows.contains { window in window.tabs.contains(where: isRestorableTab) }
    }

    /// Whether `next` may replace the layout file already on disk. An empty layout never replaces a
    /// restorable one: quit can run after macOS has closed the windows, and that must keep the saved panes.
    static func shouldReplace(existing: FloatLayoutSnapshot?, with next: FloatLayoutSnapshot) -> Bool {
        guard let existing, hasRestorableTabs(existing) else { return true }
        return hasRestorableTabs(next)
    }

    /// The snapshot to rebuild from: the current file, else the previous one, when the current has no restorable tab.
    static func pickSnapshot(current: FloatLayoutSnapshot?, previous: FloatLayoutSnapshot?) -> FloatLayoutSnapshot? {
        if let current, hasRestorableTabs(current) { return current }
        if let previous, hasRestorableTabs(previous) { return previous }
        return current ?? previous
    }

    /// The snapshot without the panes in `open` (macOS may already have restored some windows).
    /// A split loses the removed side; a tab or window left with no pane is dropped.
    static func withoutOpenPanes(_ snapshot: FloatLayoutSnapshot, open: Set<String>) -> FloatLayoutSnapshot {
        let windows = snapshot.windows.compactMap { window -> FloatLayoutSnapshot.Window? in
            let tabs = window.tabs.compactMap { tab -> FloatLayoutSnapshot.Tab? in
                let leaves = FloatLayoutTree.leaves(tab.root)
                guard leaves.contains(where: { !open.contains($0.paneID) }) else { return nil }
                guard leaves.contains(where: { open.contains($0.paneID) }) else { return tab }
                // A zoom path points into the old tree, so a partly restored tab is not zoomed.
                guard let root = FloatLayoutTree.removingLeaves(tab.root, paneIDs: open) else { return nil }
                return FloatLayoutSnapshot.Tab(root: root, zoomedPath: nil)
            }
            guard !tabs.isEmpty else { return nil }
            return FloatLayoutSnapshot.Window(frame: window.frame, displayID: window.displayID,
                                              tabs: tabs, selectedTab: min(window.selectedTab, tabs.count - 1))
        }
        return FloatLayoutSnapshot(windows: windows)
    }

    static func clampRatio(_ ratio: Double) -> Double {
        guard ratio.isFinite else { return 0.5 }
        return min(max(ratio, ratioRange.lowerBound), ratioRange.upperBound)
    }

    /// The session a `claude --resume <id>` (or `-r <id>`) command resumes. Nil for anything else.
    static func resumeSessionID(in command: String) -> String? {
        guard FloatClaudeCommand.isClaude(command) else { return nil }
        let words = FloatClaudeCommand.words(command)
        guard let index = words.firstIndex(where: { $0 == "--resume" || $0 == "-r" }),
              index + 1 < words.count else { return nil }
        let raw = words[index + 1].trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        return FloatPaneResume.sessionID(raw)
    }
}

enum FloatLayoutTree {
    /// Leaves in left-to-right, top-to-bottom order.
    static func leaves(_ node: FloatLayoutSnapshot.Node) -> [FloatLayoutSnapshot.Leaf] {
        switch node {
        case .leaf(let leaf):
            return [leaf]
        case .split(let split):
            return leaves(split.left) + leaves(split.right)
        }
    }

    /// Path to the subtree whose leaves are exactly `paneIDs`, in order. Nil when no subtree matches.
    static func path(to paneIDs: [String], in node: FloatLayoutSnapshot.Node) -> [Bool]? {
        if leaves(node).map(\.paneID) == paneIDs { return [] }
        guard case .split(let split) = node else { return nil }
        if let left = path(to: paneIDs, in: split.left) { return [false] + left }
        if let right = path(to: paneIDs, in: split.right) { return [true] + right }
        return nil
    }

    /// The tree without the leaves in `paneIDs`. A split keeps its other side; nil when nothing is left.
    static func removingLeaves(_ node: FloatLayoutSnapshot.Node, paneIDs: Set<String>) -> FloatLayoutSnapshot.Node? {
        switch node {
        case .leaf(let leaf):
            return paneIDs.contains(leaf.paneID) ? nil : node
        case .split(let split):
            let left = removingLeaves(split.left, paneIDs: paneIDs)
            let right = removingLeaves(split.right, paneIDs: paneIDs)
            switch (left, right) {
            case (nil, nil): return nil
            case (let only?, nil), (nil, let only?): return only
            case (let left?, let right?):
                return .split(FloatLayoutSnapshot.Split(horizontal: split.horizontal, ratio: split.ratio, left: left, right: right))
            }
        }
    }

    static func subtree(_ node: FloatLayoutSnapshot.Node, at path: [Bool]) -> FloatLayoutSnapshot.Node? {
        guard let step = path.first else { return node }
        guard case .split(let split) = node else { return nil }
        return subtree(step ? split.right : split.left, at: Array(path.dropFirst()))
    }
}

/// Coalesces bursts of change requests into one action after `delay`. Main thread only.
/// The scheduler is injected so tests can run the delayed work by hand.
final class FloatDebouncer {
    typealias Scheduler = (_ delay: TimeInterval, _ work: @escaping () -> Void) -> Void

    static let mainQueueScheduler: Scheduler = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private let delay: TimeInterval
    private let scheduler: Scheduler
    private let action: () -> Void
    private var generation = 0

    init(delay: TimeInterval, scheduler: @escaping Scheduler = FloatDebouncer.mainQueueScheduler, action: @escaping () -> Void) {
        self.delay = delay
        self.scheduler = scheduler
        self.action = action
    }

    /// Restarts the countdown. Only the latest request fires.
    func request() {
        generation += 1
        let current = generation
        scheduler(delay) { [weak self] in
            guard let self, self.generation == current else { return }
            self.action()
        }
    }

    /// Drops any pending request.
    func cancel() {
        generation += 1
    }
}
