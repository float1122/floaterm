import AppKit
import GhosttyKit
import OSLog

/// Rebuilds the saved FloatTerm layout on launch. It runs once per launch. Panes that macOS window
/// restoration already brought back are skipped by UUID, so the rest are rebuilt rather than lost.
/// Restored panes keep their UUIDs and launch metadata. When the saved cwd is reachable or absent,
/// a Claude pane runs `claude --resume <id>` on its saved login through the normal preset path.
final class FloatLayoutRestorer {
    static let shared = FloatLayoutRestorer()

    /// Time given to macOS restoration before the decision. AppKit restores during launch, so this is a margin.
    static let launchGrace: TimeInterval = 1.0
    /// A restored Claude pane counts as resumed only if it reports the saved session within this time.
    static let resumeCheckDelay: TimeInterval = 45

    /// A restored Claude pane whose saved session, login and folder the rebuild needs.
    private struct ClaudePane {
        let paneID: String
        let sessionID: String
        let profileID: String?
    }

    private var decided = false

    /// Makes the one launch decision. Returns true when this call restored windows.
    @discardableResult
    func decideAfterLaunch(ghostty: Ghostty.App) -> Bool {
        let snapshot = FloatLayoutStore.loadForRestore()
        let decision = FloatLayoutRules.restoreDecision(
            alreadyDecided: decided,
            openTerminalWindows: TerminalController.all.count,
            snapshot: snapshot)
        decided = true
        FloatLayoutStore.shared.markReady()
        guard decision == .restore || decision == .appKitWindowsOpen,
              let snapshot, let app = ghostty.app else { return false }
        let open = Set(TerminalController.all.flatMap { $0.surfaceTree.map { $0.id.uuidString } })
        // Only launches this app signed are re-run as saved; the rest restore in the safe shape (audit 12/11 D-M1).
        let checked = FloatLayoutIntegrity.checked(
            FloatLayoutRules.withoutOpenPanes(snapshot, open: open), key: FloatLayoutIntegrity.currentKey())
        FloatLayoutIntegrity.record(checked.rejections, source: "layout_restore")
        unverifiedPanes = Set(checked.rejections.map(\.paneID))
        let missing = checked.snapshot
        guard FloatLayoutRules.hasRestorableTabs(missing) else { return false }
        return restore(missing, ghostty: ghostty, app: app)
    }

    /// Panes whose saved launch did not verify: their folder is not auto-trusted on restore.
    private var unverifiedPanes: Set<String> = []

    private func restore(_ snapshot: FloatLayoutSnapshot, ghostty: Ghostty.App, app: ghostty_app_t) -> Bool {
        let screens = NSScreen.screens.map {
            FloatLayoutScreen(displayID: $0.displayID, visible: FloatLayoutRect($0.visibleFrame))
        }
        var windowCount = 0
        var paneCount = 0
        var resumes: [ClaudePane] = []
        for window in snapshot.windows {
            let tabs = window.tabs.filter(FloatLayoutRules.isRestorableTab)
            for tab in window.tabs where !FloatLayoutRules.isRestorableTab(tab) {
                Self.recordFailures(FloatLayoutTree.leaves(tab.root), reason: "tab_not_restorable")
            }
            guard let built = buildTabs(tabs, ghostty: ghostty, app: app) else { continue }
            let controllers = built.controllers
            let selected = min(max(window.selectedTab, 0), controllers.count - 1)
            let frame = FloatLayoutGeometry.clamp(window.frame, displayID: window.displayID, screens: screens)
            let leader = controllers[0]
            leader.showWindow(nil)
            leader.window?.setFrame(frame.nsRect, display: true)
            for controller in controllers.dropFirst() {
                guard let parent = leader.window, let child = controller.window else { continue }
                _ = parent.addTabbedWindowSafely(child, ordered: .above)
                controller.showWindow(nil)
            }
            let selectedWindow = controllers[selected].window
            selectedWindow?.tabGroup?.selectedWindow = selectedWindow
            selectedWindow?.makeKeyAndOrderFront(nil)
            windowCount += 1
            paneCount += built.paneCount
            resumes += built.resumes
        }
        guard windowCount > 0 else { return false }
        for resume in resumes {
            scheduleResumeCheck(resume)
        }
        FloatEvents.record("layout_restored", paneID: "", fields: ["windows": windowCount, "panes": paneCount])
        return true
    }

    private struct BuiltWindow {
        var controllers: [TerminalController]
        var paneCount: Int
        var resumes: [ClaudePane]
    }

    /// Builds one controller per tab (not yet shown). Nil when no tab could be built.
    private func buildTabs(_ tabs: [FloatLayoutSnapshot.Tab], ghostty: Ghostty.App, app: ghostty_app_t) -> BuiltWindow? {
        var controllers: [TerminalController] = []
        var paneCount = 0
        var resumes: [ClaudePane] = []
        for tab in tabs {
            let leaves = FloatLayoutTree.leaves(tab.root)
            var views: [String: Ghostty.SurfaceView] = [:]
            for leaf in leaves {
                views[leaf.paneID] = makeSurface(leaf, app: app)
                if let sessionID = leaf.sessionID {
                    resumes.append(ClaudePane(paneID: leaf.paneID, sessionID: sessionID, profileID: leaf.launch?.profileID))
                }
            }
            guard let root = buildNode(tab.root, views: views) else {
                Self.recordFailures(leaves, reason: "tree_not_built")
                continue
            }
            let zoomed = tab.zoomedPath
                .flatMap { FloatLayoutTree.subtree(tab.root, at: $0) }
                .flatMap { buildNode($0, views: views) }
            let tree = SplitTree<Ghostty.SurfaceView>(root: root, zoomed: zoomed)
            controllers.append(TerminalController(ghostty, withSurfaceTree: tree))
            paneCount += leaves.count
        }
        guard !controllers.isEmpty else { return nil }
        return BuiltWindow(controllers: controllers, paneCount: paneCount, resumes: resumes)
    }

    private func makeSurface(_ leaf: FloatLayoutSnapshot.Leaf, app: ghostty_app_t) -> Ghostty.SurfaceView {
        let (config, launch, fallbackDirectory) = Self.surfaceConfiguration(
            for: leaf, trustFolder: !unverifiedPanes.contains(leaf.paneID))
        let view = Ghostty.SurfaceView(app, baseConfig: config, uuid: UUID(uuidString: leaf.paneID))
        view.floatLaunch = launch
        view.floatRestoreFallbackDirectory = fallbackDirectory
        // The update-restart nudge goes only to a pane still on the session restored here.
        FloatRestoredSessions.note(paneID: view.id.uuidString, launch: launch)
        return view
    }

    /// `leaf` must already be checked (FloatLayoutIntegrity.checked); `trustFolder` false for an unverified one.
    static func surfaceConfiguration(
        for leaf: FloatLayoutSnapshot.Leaf,
        trustFolder: Bool = true,
        reachable: (String) -> Bool = { FloatRestoreDirectoryProbe.reachable($0) }
    ) -> (config: Ghostty.SurfaceConfiguration, launch: FloatLaunch?, fallbackDirectory: String?) {
        let fallbackDirectory = FloatRestoreDirectoryProbe.unreachableDirectory(leaf.cwd, reachable: reachable)
        let workingDirectory = fallbackDirectory == nil ? leaf.cwd : nil
        if let fallbackDirectory {
            let name = (fallbackDirectory as NSString).lastPathComponent
            AppDelegate.logger.warning("Using the default working directory for restored surface: \(name, privacy: .private)")
        }

        var config: Ghostty.SurfaceConfiguration
        let launch: FloatLaunch?
        if let saved = leaf.launch {
            let restored = FloatPresetLauncher.restoration(of: saved, workingDirectory: workingDirectory,
                                                           trustFolder: trustFolder)
            config = restored.config
            launch = restored.launch
        } else {
            config = Ghostty.SurfaceConfiguration()
            config.workingDirectory = workingDirectory
            launch = nil
        }
        config = FloatRestoreDirectoryProbe.restoredConfiguration(
            config, probeFellBack: fallbackDirectory != nil, hasLaunch: leaf.launch != nil)
        // Only a pane with a launch needs its original folder pinned; a plain shell saves its pwd as before.
        return (config, launch, leaf.launch == nil ? nil : fallbackDirectory)
    }

    private func buildNode(_ node: FloatLayoutSnapshot.Node, views: [String: Ghostty.SurfaceView]) -> SplitTree<Ghostty.SurfaceView>.Node? {
        switch node {
        case .leaf(let leaf):
            guard let view = views[leaf.paneID] else { return nil }
            return .leaf(view: view)
        case .split(let split):
            guard let left = buildNode(split.left, views: views),
                  let right = buildNode(split.right, views: views) else { return nil }
            return .split(.init(
                direction: split.horizontal ? .horizontal : .vertical,
                ratio: FloatLayoutRules.clampRatio(split.ratio),
                left: left,
                right: right))
        }
    }

    /// Records `pane_restore_failed` for panes that could not be rebuilt with their Claude session.
    /// Shared with the controller's sessions_restore_all reporting, so the controller reads one event type.
    static func recordFailures(_ leaves: [FloatLayoutSnapshot.Leaf], reason: String) {
        for leaf in leaves {
            guard let sessionID = leaf.sessionID else { continue }
            FloatEvents.record("pane_restore_failed", paneID: leaf.paneID, fields: [
                "sessionID": sessionID, "profileID": leaf.launch?.profileID ?? NSNull(), "reason": reason,
            ])
        }
    }

    /// Records `pane_restore_failed` when the restored pane never reports the saved session.
    /// The pane keeps its shell either way, so the owner can resume by hand.
    private func scheduleResumeCheck(_ pane: ClaudePane) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.resumeCheckDelay) {
            guard let uuid = UUID(uuidString: pane.paneID),
                  let delegate = NSApp.delegate as? AppDelegate,
                  delegate.findSurface(forUUID: uuid) != nil else { return }
            let observed = FloatUsageMonitor.shared.byPane[pane.paneID.uppercased()]?.sessionID.flatMap { FloatPaneResume.sessionID($0) }
            guard observed != pane.sessionID else { return }
            FloatEvents.record("pane_restore_failed", paneID: pane.paneID, fields: [
                "sessionID": pane.sessionID, "profileID": pane.profileID ?? NSNull(), "reason": "session_not_observed",
            ])
        }
    }
}
