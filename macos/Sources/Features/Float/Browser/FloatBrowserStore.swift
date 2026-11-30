import AppKit
import WebKit

/// Owns one browser per pane (keyed by the pane's UUID string).
final class FloatBrowserStore {
    static let shared = FloatBrowserStore()


    /// Plain WKWebView user agents get rejected by some sign-in pages
    /// ("browser not supported"), so present as the installed Safari.
    static let safariUserAgent: String = {
        let safari = Bundle(path: "/Applications/Safari.app")
        let version = safari?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "18.0"
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(version) Safari/605.1.15"
    }()

    /// The store the user's own in-app browsers share, whatever account a pane uses. Per-account
    /// stores exist only for the Claude login window (FloatLoginStores).
    static var generalDataStore: WKWebsiteDataStore { .default() }

    /// Browsers Claude opens (browser_open / browser_navigate) get a non-persistent store per pane,
    /// so a page Claude drives (and browser_eval) cannot read the cookies and site data of sites the
    /// user is signed in to in the shared store, and nothing Claude signs in to is kept on disk.
    /// The store lives as long as the pane: sign-ins (e.g. via browser_fill_secret) survive the
    /// browser closing and reopening in that pane, and are gone when the pane closes or the app quits.
    /// A browser the user opens (🌐) keeps the shared store, and so does a browser the user opened
    /// before Claude used it. Opt back into the shared store for Claude's browsers with
    /// `defaults write do.float.term FloatAgentBrowserSharedStore -bool true` (read when a browser opens;
    /// the controller may not approve that command for a pane, see FloatPromptAnswer).
    static let agentSharedStoreKey = "FloatAgentBrowserSharedStore"

    static var agentUsesSharedStore: Bool { UserDefaults.standard.bool(forKey: agentSharedStoreKey) }

    /// Claude's per-pane non-persistent stores; dropped with the pane.
    private var agentStores: [String: WKWebsiteDataStore] = [:]

    /// The data store a new browser in `paneID` opened by `owner` uses.
    func dataStore(for paneID: String, owner: FloatBrowserOwner,
                   sharedOptIn: Bool = FloatBrowserStore.agentUsesSharedStore) -> WKWebsiteDataStore {
        guard owner == .claude, !sharedOptIn else { return Self.generalDataStore }
        if let store = agentStores[paneID] { return store }
        let store = WKWebsiteDataStore.nonPersistent()
        agentStores[paneID] = store
        return store
    }

    private static let cleanupInterval: TimeInterval = 30

    /// One cheap slot per pane that ever rendered; the web view lives in
    /// `slot.model` only while the browser is open or hidden.
    private var slots: [String: FloatBrowserSlot] = [:]
    /// Last URL per pane, kept after its browser closes so the next open restores it.
    private var lastURLs: [String: URL] = [:]
    private var cleanupTimer: Timer?

    func slot(for paneID: String) -> FloatBrowserSlot {
        if let slot = slots[paneID] { return slot }
        let slot = FloatBrowserSlot(paneID: paneID)
        slots[paneID] = slot
        return slot
    }

    func model(for paneID: String) -> FloatBrowserModel? {
        slots[paneID]?.model
    }

    /// Existing browser for the pane, or a new one owned by `owner`.
    /// An existing browser keeps its owner (a user browser never becomes Claude's).
    func ensure(for paneID: String, owner: FloatBrowserOwner = .user) -> FloatBrowserModel {
        let slot = slot(for: paneID)
        if let model = slot.model { return model }
        let configuration = FloatBrowserModel.makeConfiguration(dataStore: dataStore(for: paneID, owner: owner))
        let model = FloatBrowserModel(paneID: paneID, slot: slot, owner: owner, configuration: configuration)
        model.pendingRestoreURL = lastURLs[paneID]
        slot.model = model
        FloatDownloads.shared.preflightAccess()
        startCleanup()
        return model
    }

    func toggle(for pane: Ghostty.SurfaceView) {
        let model = ensure(for: pane.id.uuidString)
        // Using the 🌐 button counts as the user taking over the browser.
        model.markUserOwned()
        if model.isVisible {
            model.isVisible = false
            // Give keyboard focus back to the terminal.
            Ghostty.moveFocus(to: pane)
        } else {
            model.show()
        }
    }

    /// Hides the browser and frees its memory.
    func close(for paneID: String) {
        guard let slot = slots[paneID], let model = slot.model else { return }
        if let url = model.url { lastURLs[paneID] = url }
        slot.isVisible = false
        slot.model = nil
        model.tearDown()
    }

    /// Closes the Claude-opened browsers of the panes `shouldClose` accepts. Returns the closed pane IDs.
    @discardableResult
    func closeClaudeBrowsers(where shouldClose: (String) -> Bool) -> [String] {
        let paneIDs = slots.compactMap { paneID, slot -> String? in
            guard slot.model?.owner == .claude, shouldClose(paneID) else { return nil }
            return paneID
        }
        // Closed by the idle timer or memory guard: the terminal keeps keyboard focus.
        paneIDs.forEach { paneID in FloatFocusKeeper.keep(paneID: paneID) { close(for: paneID) } }
        return paneIDs
    }

    /// Panes can close without telling us; drop their browsers.
    private func startCleanup() {
        guard cleanupTimer == nil else { return }
        let timer = Timer(timeInterval: Self.cleanupInterval, repeats: true) { [weak self] _ in self?.pruneClosedPanes() }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        cleanupTimer = timer
    }

    private func pruneClosedPanes() {
        guard let delegate = NSApp.delegate as? AppDelegate else { return }
        for paneID in slots.keys {
            guard let uuid = UUID(uuidString: paneID), delegate.findSurface(forUUID: uuid) == nil else { continue }
            close(for: paneID)
            slots.removeValue(forKey: paneID)
            lastURLs.removeValue(forKey: paneID)
            agentStores.removeValue(forKey: paneID)
        }
    }
}

/// Per-pane browser layout state, observed by the pane view.
final class FloatBrowserSlot: ObservableObject {
    let paneID: String
    @Published var model: FloatBrowserModel?
    @Published var isVisible = false
    /// Width share of the browser next to the terminal (0...1).
    @Published var ratio: Double = 0.5

    init(paneID: String) {
        self.paneID = paneID
    }
}

/// Native sheets for the page's alert/confirm/prompt and HTTP auth.
enum FloatBrowserDialogs {
    static func alert(_ message: String, host: String?, window: NSWindow?, completion: @escaping () -> Void) {
        let alert = make(message, host: host)
        alert.addButton(withTitle: "확인")
        present(alert, window: window) { _ in completion() }
    }

    static func confirm(_ message: String, host: String?, window: NSWindow?, completion: @escaping (Bool) -> Void) {
        let alert = make(message, host: host)
        alert.addButton(withTitle: "확인")
        alert.addButton(withTitle: "취소")
        present(alert, window: window) { completion($0 == .alertFirstButtonReturn) }
    }

    static func prompt(_ message: String, defaultText: String?, host: String?, window: NSWindow?, completion: @escaping (String?) -> Void) {
        let alert = make(message, host: host)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "확인")
        alert.addButton(withTitle: "취소")
        present(alert, window: window) { completion($0 == .alertFirstButtonReturn ? field.stringValue : nil) }
    }

    /// A download the page started without a click. Same button order as the
    /// other dialogs (first = accept), so "no window" (second) declines.
    static func confirmDownload(name: String, host: String?, window: NSWindow?, completion: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = "이 파일을 받을까?"
        alert.informativeText = "\(name) from \(host ?? "알 수 없는 사이트")"
        alert.addButton(withTitle: "받기")
        alert.addButton(withTitle: "취소")
        present(alert, window: window) { completion($0 == .alertFirstButtonReturn) }
    }

    static func credentials(for host: String, window: NSWindow?, completion: @escaping (URLCredential?) -> Void) {
        let alert = NSAlert()
        alert.messageText = "\(host) 로그인"
        alert.informativeText = "이 사이트가 아이디와 비밀번호를 요구해."
        let user = NSTextField(frame: NSRect(x: 0, y: 30, width: 280, height: 24))
        user.placeholderString = "아이디"
        let pass = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        pass.placeholderString = "비밀번호"
        let stack = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 54))
        stack.addSubview(user)
        stack.addSubview(pass)
        alert.accessoryView = stack
        alert.addButton(withTitle: "로그인")
        alert.addButton(withTitle: "취소")
        present(alert, window: window) { response in
            guard response == .alertFirstButtonReturn else { return completion(nil) }
            completion(URLCredential(user: user.stringValue, password: pass.stringValue, persistence: .forSession))
        }
    }

    private static func make(_ message: String, host: String?) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = host.map { "\($0) 의 메시지" } ?? "웹페이지 메시지"
        alert.informativeText = message
        return alert
    }

    /// A hidden browser has no window: answer "cancel" instead of blocking the
    /// whole app with a modal nobody asked for.
    private static func present(_ alert: NSAlert, window: NSWindow?, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(.alertSecondButtonReturn)
        }
    }
}
