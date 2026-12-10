import AppKit
import OSLog

/// Keeps `layout.json` current. Changes are written after a debounce; quit and update restarts
/// write synchronously. Nothing is written until the launch decision (FloatLayoutRestorer) has
/// run, so an early launch can never replace the saved layout with an empty one.
final class FloatLayoutStore {
    static let shared = FloatLayoutStore()

    static let debounceDelay: TimeInterval = 1.5

    static var fileURL: URL { FloatPaths.supportDirectory.appendingPathComponent("layout.json") }
    static var previousFileURL: URL { FloatPaths.supportDirectory.appendingPathComponent("layout.prev.json") }

    private static let logger = Logger(subsystem: "do.float.term", category: "layout")

    private(set) var isReady = false
    private var lastWritten: Data?
    private var observers: [NSObjectProtocol] = []
    private lazy var debouncer = FloatDebouncer(delay: FloatLayoutStore.debounceDelay) { [weak self] in
        _ = self?.saveNow()
    }

    /// Window moves, resizes, focus changes (tab switches) and closes all count as layout changes.
    /// Surface tree and launch changes call `scheduleSave` directly.
    func start() {
        guard observers.isEmpty else { return }
        let names: [Notification.Name] = [
            NSWindow.didMoveNotification,
            NSWindow.didResizeNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.willCloseNotification,
        ]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleSave()
            }
        }
    }

    /// Called once the launch restore decision has been made. Saves are allowed from here on.
    func markReady() {
        isReady = true
    }

    /// Debounced save. Main thread only.
    func scheduleSave() {
        guard isReady else { return }
        debouncer.request()
    }

    /// Writes the current layout now. Used before quit and before an update restart.
    /// Returns false when nothing could be written.
    @discardableResult
    func saveNow() -> Bool {
        debouncer.cancel()
        guard isReady else { return false }
        // Every leaf's launch is signed, so a restore re-runs only launches this app saved (audit 12/11 D-M1).
        let snapshot = FloatLayoutIntegrity.signed(FloatLayoutCapture.snapshot(), key: FloatLayoutIntegrity.currentKey())
        guard let data = try? snapshot.encoded() else {
            Self.logger.error("layout encode failed")
            return false
        }
        guard data != lastWritten else { return true }
        // Quit can run after macOS closed the windows; that empty layout must not replace the saved panes.
        guard FloatLayoutRules.shouldReplace(existing: Self.read(from: Self.fileURL), with: snapshot) else {
            Self.logger.notice("layout save skipped: no restorable panes now")
            return false
        }
        do {
            try Self.write(data, to: Self.fileURL, keepingPrevious: Self.previousFileURL)
            lastWritten = data
            return true
        } catch {
            Self.logger.error("layout write failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Atomic write. The file being replaced is first kept as `previous`, so one earlier layout survives a bad save.
    static func write(_ data: Data, to url: URL, keepingPrevious previous: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: previous)
            try? fm.copyItem(at: url, to: previous)
        }
        try data.write(to: url, options: .atomic)
    }

    /// The current layout, or the previous one when the current file is unreadable or has no restorable pane.
    static func loadForRestore() -> FloatLayoutSnapshot? {
        FloatLayoutRules.pickSnapshot(current: read(from: fileURL), previous: read(from: previousFileURL))
    }

    static func read(from url: URL) -> FloatLayoutSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return FloatLayoutSnapshot.decode(data)
    }
}

/// Builds a snapshot from the live windows. Temporary windows (login and other command windows,
/// which are not restorable) are left out.
enum FloatLayoutCapture {
    static func snapshot() -> FloatLayoutSnapshot {
        var handled = Set<ObjectIdentifier>()
        var windows: [FloatLayoutSnapshot.Window] = []
        for controller in TerminalController.all where controller.restorable {
            guard let window = controller.window, !handled.contains(ObjectIdentifier(window)) else { continue }
            let group = window.tabGroup?.windows ?? [window]
            group.forEach { handled.insert(ObjectIdentifier($0)) }
            let tabs = group
                .compactMap { $0.windowController as? TerminalController }
                .filter { $0.restorable && !$0.surfaceTree.isEmpty }
            guard let first = tabs.first?.window else { continue }
            let selectedWindow = window.tabGroup?.selectedWindow
            windows.append(FloatLayoutSnapshot.Window(
                frame: FloatLayoutRect(first.frame),
                displayID: first.screen?.displayID,
                tabs: tabs.compactMap(tab),
                selectedTab: tabs.firstIndex { $0.window === selectedWindow } ?? 0))
        }
        return FloatLayoutSnapshot(windows: windows)
    }

    private static func tab(_ controller: TerminalController) -> FloatLayoutSnapshot.Tab? {
        guard let root = controller.surfaceTree.root else { return nil }
        let zoomedPath = controller.surfaceTree.zoomed.flatMap { zoomed -> [Bool]? in
            FloatLayoutTree.path(to: zoomed.leaves().map { $0.id.uuidString }, in: snapshotNode(root))
        }
        return FloatLayoutSnapshot.Tab(root: snapshotNode(root), zoomedPath: zoomedPath)
    }

    private static func snapshotNode(_ node: SplitTree<Ghostty.SurfaceView>.Node) -> FloatLayoutSnapshot.Node {
        switch node {
        case .leaf(let view):
            return .leaf(leaf(view))
        case .split(let split):
            var horizontal = false
            if case .horizontal = split.direction { horizontal = true }
            return .split(FloatLayoutSnapshot.Split(
                horizontal: horizontal,
                ratio: split.ratio,
                left: snapshotNode(split.left),
                right: snapshotNode(split.right)))
        }
    }

    private static func leaf(_ view: Ghostty.SurfaceView) -> FloatLayoutSnapshot.Leaf {
        let launch = view.floatLaunch
        let title = view.title.isEmpty ? nil : view.title
        return FloatLayoutSnapshot.Leaf(
            paneID: view.id.uuidString,
            cwd: view.floatSavedDirectory,
            launch: launch,
            sessionID: launch.flatMap { FloatLayoutRules.resumeSessionID(in: $0.command) },
            title: title)
    }
}

extension FloatLayoutRect {
    init(_ rect: NSRect) {
        self.init(x: Double(rect.origin.x), y: Double(rect.origin.y), width: Double(rect.size.width), height: Double(rect.size.height))
    }

    var nsRect: NSRect {
        NSRect(x: x, y: y, width: width, height: height)
    }
}
