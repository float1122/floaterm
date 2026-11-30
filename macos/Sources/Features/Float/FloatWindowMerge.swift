import AppKit

/// Merging whole windows into another window's split layout.
/// (Merging as tabs is macOS' own Window ▸ Merge All Windows.)
extension BaseTerminalController {
    /// Moves every pane of `source` into this window, placed to the right of
    /// (or below) the current layout. The source window closes when emptied.
    func floatMerge(from source: BaseTerminalController, direction: SplitTree<Ghostty.SurfaceView>.Direction = .horizontal) {
        guard source !== self,
              let sourceRoot = source.surfaceTree.root,
              let targetRoot = surfaceTree.root else { return }

        let merged = SplitTree<Ghostty.SurfaceView>(
            root: .split(.init(direction: direction, ratio: 0.5, left: targetRoot, right: sourceRoot)),
            zoomed: nil)
        let focus = source.focusedSurface ?? sourceRoot.leftmostLeaf()

        // No undo: an undo snapshot of the closed source window would keep a
        // second reference to the very same surfaces we move here.
        let managers = [undoManager, source.undoManager].compactMap { $0 }
        managers.forEach { $0.disableUndoRegistration() }
        defer { managers.forEach { $0.enableUndoRegistration() } }

        // The merged tree already retains the surfaces while the source
        // window lets go of them (emptying it closes that window).
        source.replaceSurfaceTree(SplitTree())
        replaceSurfaceTree(merged, moveFocusTo: focus, moveFocusFrom: focusedSurface)
    }

    /// Detaches one pane into its own new window (same as dragging it out).
    func floatDetach(_ surfaceView: Ghostty.SurfaceView) {
        guard surfaceTree.isSplit, surfaceTree.contains(surfaceView) else { return }
        NotificationCenter.default.post(name: .ghosttySurfaceDragEndedNoTarget, object: surfaceView)
    }

    /// Other terminal windows that could be merged into this one. Standalone windows (the to-do window) never qualify.
    var floatMergeCandidates: [TerminalController] {
        TerminalController.all.filter { $0 !== self && FloatWindowRole.of($0).joinsTerminalLayout && $0.window?.isVisible == true && !$0.surfaceTree.isEmpty }
    }
}

enum FloatWindowTitles {
    static func title(for controller: BaseTerminalController) -> String {
        let title = controller.window?.title ?? ""
        let count = controller.surfaceTree.root?.leaves().count ?? 0
        let name = title.isEmpty ? "터미널" : title
        return count > 1 ? "\(name) (\(count)개)" : name
    }
}

/// What kind of window a controller owns. Only terminal windows merge into a split layout and
/// are saved in the terminal layout; the to-do window is a standalone window and is neither.
enum FloatWindowRole: Equatable {
    case terminal
    case todo
    case other

    var joinsTerminalLayout: Bool { self == .terminal }

    static func of(_ controller: NSWindowController?) -> FloatWindowRole {
        if controller is BaseTerminalController { return .terminal }
        if controller is FloatTodoWindowController { return .todo }
        return .other
    }
}
