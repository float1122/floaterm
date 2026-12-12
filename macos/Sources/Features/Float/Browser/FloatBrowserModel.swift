import AppKit
import Combine
import OSLog
import WebKit

/// One embedded browser attached to a terminal pane. Created lazily the first
/// time the pane opens its browser. A browser the user opens keeps cookies and
/// site data in the default WebKit data store shared by every pane; one Claude
/// opens gets a per-pane non-persistent store (FloatBrowserStore.dataStore).
final class FloatBrowserModel: NSObject, ObservableObject {
    static let logger = Logger(subsystem: "do.float.term", category: "browser")

    static let defaultHome = URL(string: "https://www.google.com")!

    static let webSchemes: Set<String> = ["http", "https", "file", "about", "data", "blob", "javascript"]
    /// App links opened directly on a user click. Anything else asks first.
    static let trustedExternalSchemes: Set<String> = ["mailto", "tel", "facetime", "zoommtg", "zoomus", "slack", "msteams", "notion", "figma", "vscode", "cursor"]

    let paneID: String
    let webView: WKWebView
    /// Layout state lives in the slot so the pane layout stays stable.
    unowned let slot: FloatBrowserSlot
    /// Who opened this browser. A click or keystroke in the page makes it the user's.
    private(set) var owner: FloatBrowserOwner
    /// Last URL of the browser this pane had before it closed; shown on the next open.
    var pendingRestoreURL: URL?
    /// Set by browser_open(keep: true): a Claude-opened browser that stays open
    /// until browser_close, the user closes it, or critical memory pressure.
    var keepOpen = false
    /// Last browser tool call that touched this browser. Drives the idle close window.
    private(set) var lastToolCallAt: Date?

    func noteToolCall(at now: Date = Date()) {
        lastToolCallAt = now
        // A tool's real click is a user activation for the page: no element
        // fullscreen until the user's own input comes back.
        webView.configuration.preferences.isElementFullscreenEnabled = false
    }


    /// Bumps when the pane's web view starts or commits any navigation. browser_eval
    /// checks the page in one call and runs in another; the count must not change
    /// in between.
    private(set) var navigationCount = 0

    func noteNavigation() {
        navigationCount += 1
    }

    /// Last real mouse or key input in the page (not script-driven tool input).
    private(set) var lastUserInputAt: Date?

    /// A browser tool acted after the user's last real input, a moment ago.
    /// Windows the page opens then must not take keyboard focus from the terminal.
    static let toolDrivenWindow: TimeInterval = 30

    static func isToolDriven(lastToolCall: Date?, lastUserInput: Date?, now: Date = Date()) -> Bool {
        guard let lastToolCall, now.timeIntervalSince(lastToolCall) < toolDrivenWindow else { return false }
        guard let lastUserInput else { return true }
        return lastToolCall > lastUserInput
    }

    var isVisible: Bool {
        get { slot.isVisible }
        set { slot.isVisible = newValue }
    }
    @Published private(set) var title = ""
    @Published private(set) var url: URL?
    @Published private(set) var progress: Double = 0
    @Published private(set) var isLoading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    /// Last navigation error shown in the toolbar (nil when fine).
    @Published var lastError: String?
    /// Bumps when the URL field should take focus (Cmd-L, new browser).
    @Published var focusAddressBar = 0

    private var observations: [NSKeyValueObservation] = []
    private var popups: [FloatBrowserPopup] = []
    /// The last URL the user (address bar) or the MCP tool asked to load.
    /// Only this may be a file:// page, and only it downloads without asking.
    private var explicitlyLoadedURL: URL?
    /// Set per navigation in decidePolicyFor, read by the download decisions.
    private var navigationIsUserInitiated = false
    private var navigationIsRequested = false
    /// Schemes loaded like web pages besides `webSchemes` (tests serve pages on their own scheme).
    var extraWebSchemes: Set<String> = []
    /// Secrets no navigation URL may carry (tests inject their own).
    var secretRegistry: FloatSecretRegistry = .shared

    private var lastCrashReload: Date?

    /// `configuration` is for tests (e.g. a URL scheme handler); the app passes FloatBrowserStore's
    /// per-owner data store through `makeConfiguration(dataStore:)`.
    init(paneID: String, slot: FloatBrowserSlot, owner: FloatBrowserOwner = .user,
         configuration: WKWebViewConfiguration = FloatBrowserModel.makeConfiguration()) {
        self.paneID = paneID
        self.slot = slot
        self.owner = owner
        let view = FloatWebView(frame: .zero, configuration: configuration)
        self.webView = view
        super.init()
        view.onUserInput = { [weak self] in
            self?.lastUserInputAt = Date()
            self?.webView.configuration.preferences.isElementFullscreenEnabled = true
            self?.markUserOwned()
        }
        configure(webView)
        // Popups share this controller, so their frames report too.
        FloatBrowserFrames.install(on: view.configuration.userContentController)
    }

    /// The user is working in this browser: it stays open until they close it.
    func markUserOwned() {
        owner = .user
    }

    static func makeConfiguration(dataStore: WKWebsiteDataStore = FloatBrowserStore.generalDataStore) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        // Script popups need a user gesture (OAuth sign-in is clicked). Automatic
        // window.open() from page load or timers is blocked.
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.isElementFullscreenEnabled = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.mediaTypesRequiringUserActionForPlayback = []
        return config
    }

    /// Delegates and observers shared by pane browsers and popups.
    func configure(_ view: WKWebView) {
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true
        view.customUserAgent = FloatBrowserStore.safariUserAgent
        if #available(macOS 13.3, *) { view.isInspectable = true }
        guard view === webView else { return }

        observations = [
            view.observe(\.title, options: [.initial, .new]) { [weak self] v, _ in self?.title = v.title ?? "" },
            view.observe(\.url, options: [.initial, .new]) { [weak self] v, _ in self?.url = v.url },
            view.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] v, _ in self?.progress = v.estimatedProgress },
            view.observe(\.isLoading, options: [.initial, .new]) { [weak self] v, _ in self?.isLoading = v.isLoading },
            view.observe(\.canGoBack, options: [.initial, .new]) { [weak self] v, _ in self?.canGoBack = v.canGoBack },
            view.observe(\.canGoForward, options: [.initial, .new]) { [weak self] v, _ in self?.canGoForward = v.canGoForward },
        ]
    }

    // MARK: Navigation

    /// Accepts a URL, a host ("example.com") or search words.
    func load(_ input: String) {
        guard let target = Self.resolve(input) else { return }
        lastError = nil
        explicitlyLoadedURL = target
        if target.isFileURL {
            webView.loadFileURL(target, allowingReadAccessTo: Self.fileReadRoot(for: target))
        } else {
            webView.load(URLRequest(url: target))
        }
    }

    /// Read access for a local page. Never the home folder or the root: a page
    /// in ~/ would otherwise read every file in the home folder.
    static func fileReadRoot(for file: URL, home: String = NSHomeDirectory()) -> URL {
        let parent = file.deletingLastPathComponent().standardizedFileURL
        if parent.path == "/" || parent.path == URL(fileURLWithPath: home).standardizedFileURL.path {
            return file
        }
        return parent
    }

    /// File types an agent may open as a local page: pages, documents and media to look at.
    /// Anything else (.env, .token, .json, extensionless, ...) would either print in a snapshot or
    /// download silently into the agent's upload folder.
    static let agentFileExtensions: Set<String> = [
        "html", "htm", "xhtml", "svg", "pdf", "png", "jpg", "jpeg", "gif", "webp",
        "mp4", "mov", "webm", "txt", "md", "log", "csv",
    ]

    /// nil when an agent (MCP tool) may load `url`; otherwise the reason. Web URLs always pass.
    /// A local file is refused when, after symlinks, it sits in a hidden folder (~/.config, ~/.ssh,
    /// ~/.claude*, ...), in ~/Library (Floaterm's own tokens and data live there), under system
    /// folders, or is not a page/document/media type.
    static func agentFileRefusal(_ url: URL, home: String = NSHomeDirectory()) -> String? {
        guard url.isFileURL else { return nil }
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let homePath = URL(fileURLWithPath: home).standardizedFileURL.resolvingSymlinksInPath().path
        let refusal = "이 로컬 파일은 브라우저로 못 열어 (숨김·설정·Library 폴더나 문서가 아닌 파일). 웹 주소나 프로젝트 안 html·pdf·이미지만 열 수 있어"
        if path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { return refusal }
        if path == homePath + "/Library" || path.hasPrefix(homePath + "/Library/") { return refusal }
        for root in ["/etc", "/private", "/var", "/System", "/Library", "/usr", "/bin", "/sbin", "/dev"]
        where path == root || path.hasPrefix(root + "/") {
            // The scratch folders under /private/tmp and /private/var/folders hold build and
            // test output an agent may want to view (symlink resolution may drop "/private").
            if ["/private/tmp/", "/private/var/folders/", "/var/folders/"].contains(where: path.hasPrefix) { break }
            return refusal
        }
        guard agentFileExtensions.contains(url.pathExtension.lowercased()) else { return refusal }
        return nil
    }

    /// file:// navigations are allowed only for the file the user or MCP tool
    /// loaded. A page cannot navigate its pane to other local files.
    static func isAllowedFileNavigation(_ url: URL, explicit: URL?) -> Bool {
        guard url.isFileURL else { return true }
        guard let explicit else { return false }
        return explicit.standardizedFileURL == url.standardizedFileURL
    }

    /// Downloads start silently only when the user clicked/submitted or the
    /// MCP tool/address bar asked for that exact URL. Otherwise the user is asked.
    static func allowsDownloadWithoutAsking(userInitiated: Bool, requested: Bool) -> Bool {
        userInitiated || requested
    }

    /// Pure: whether a page navigation may go ahead in a pane with `role`. In assistant panes a form
    /// resubmission (reload, back or forward onto a POST result) is refused: it would send that form again,
    /// e.g. repeat a purchase or send approved once, without a new approval. Everything else is unchanged.
    static func allowsNavigation(_ type: WKNavigationType, role: String?) -> Bool {
        !(type == .formResubmitted && FloatAssistant.isAssistantRole(role))
    }

    static func resolve(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("/") || text.hasPrefix("~") {
            return URL(fileURLWithPath: (text as NSString).expandingTildeInPath)
        }
        if let url = URL(string: text), let scheme = url.scheme?.lowercased(),
           ["http", "https", "file", "about", "data"].contains(scheme) {
            return url
        }
        let looksLikeHost = !text.contains(" ") && (text.contains(".") || text.hasPrefix("localhost") || text.contains(":"))
        if looksLikeHost, let url = URL(string: (text.hasPrefix("localhost") || text.hasPrefix("127.") ? "http://" : "https://") + text) {
            return url
        }
        var search = URLComponents(string: "https://www.google.com/search")!
        search.queryItems = [URLQueryItem(name: "q", value: text)]
        return search.url
    }

    /// `focusAddress: false` (browser tools) shows the browser without taking
    /// keyboard focus: the user may be typing in the terminal.
    func show(loadingHomeIfEmpty: Bool = true, focusAddress: Bool = true) {
        isVisible = true
        guard loadingHomeIfEmpty, webView.url == nil, !webView.isLoading else { return }
        if let restore = pendingRestoreURL {
            pendingRestoreURL = nil
            load(restore.absoluteString)
        } else {
            load(Self.defaultHome.absoluteString)
            if focusAddress { focusAddressBar += 1 }
        }
    }

    func openExternally(withChrome: Bool = false) {
        guard let url = webView.url ?? url else { return }
        if withChrome, let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
            NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    func zoom(by delta: Double) {
        webView.pageZoom = delta == 0 ? 1 : min(max(webView.pageZoom + delta, 0.3), 3)
    }

    func printPage() {
        guard let window = webView.window else { return }
        let operation = webView.printOperation(with: NSPrintInfo.shared)
        operation.view?.frame = webView.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    @available(macOS 13.0, *)
    func find(_ text: String, backwards: Bool = false) {
        guard !text.isEmpty else { return }
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.wraps = true
        webView.find(text, configuration: config) { _ in }
    }

    /// Releases the web content process memory for this pane.
    func tearDown() {
        observations = []
        FloatBrowserFrames.shared.forget(webView)
        FloatBrowserFrames.uninstall(from: webView.configuration.userContentController)
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        popups.forEach { $0.close() }
        popups = []
        answerDialog(accept: false)
        // Drop the view from the hierarchy; the caller releases the model, which
        // releases the web view and lets WebKit end its content process.
        webView.removeFromSuperview()
    }

    fileprivate func removePopup(_ popup: FloatBrowserPopup) {
        guard popups.contains(where: { $0 === popup }) else { return }
        popups.removeAll { $0 === popup }
        noteEvent("팝업 닫힘")
    }

    /// Where page tools act: the newest open popup (an OAuth sign-in window), else
    /// the pane's page. A popup that closes itself hands tools back to the page.
    var toolWebView: WKWebView { popups.last?.webView ?? webView }

    var hasPopup: Bool { !popups.isEmpty }

    /// Popups, page moves, downloads and held dialogs since the last tool result.
    private var events = FloatBrowserEvents()

    func noteEvent(_ event: String) { events.note(event) }

    func drainEvents() -> [String] {
        events.drain(downloadItems: FloatDownloads.shared.items(for: paneID).map { ($0.id, $0.displayName, $0.eventState) })
    }

    var popupURL: URL? { popups.last?.webView.url }

    /// A JavaScript alert/confirm/prompt raised right after a tool acted: held for
    /// browser_dialog instead of a modal only a person could answer.
    struct PendingDialog {
        let kind: String
        let message: String
        let defaultText: String?
        fileprivate let answer: (Bool, String?) -> Void

        /// How tool output shows it: the page's message, quoted as page text.
        var shown: String { "\(kind) \(FloatBrowserEvents.pageText(message))" }
    }

    private(set) var pendingDialog: PendingDialog?

    /// The file browser_upload_file armed for the tool's own click: the page origin it is bound to,
    /// a deadline, and whether a chooser in another site's frame may take it (an x/y click).
    struct ArmedUpload {
        let token: UUID
        let file: FloatUploadPolicy.Checked
        let origin: String
        let until: Date
        let otherFrames: Bool
    }

    private var armedUpload: ArmedUpload?
    /// The last arming a chooser used, and that chooser's frame origin.
    private(set) var usedUpload: (token: UUID, chooser: String)?

    @discardableResult
    func armUpload(_ file: FloatUploadPolicy.Checked, origin: String, for seconds: TimeInterval, otherFrames: Bool = false) -> UUID {
        let token = UUID()
        armedUpload = ArmedUpload(token: token, file: file, origin: origin, until: Date().addingTimeInterval(seconds), otherFrames: otherFrames)
        return token
    }

    func disarmUpload() { armedUpload = nil }

    /// The armed file for a chooser in `chooserOrigin` while the page is at `pageOrigin`, once:
    /// nil when none, past its deadline, the page moved to another origin, the chooser is in another
    /// site's frame (unless allowed), or the file changed since the check.
    func takeArmedUpload(pageOrigin: String?, chooserOrigin: String?, now: Date = Date()) -> URL? {
        defer { armedUpload = nil }
        guard let armed = armedUpload, armed.until > now, pageOrigin == armed.origin,
              chooserOrigin == armed.origin || armed.otherFrames,
              FloatUploadPolicy.unchanged(armed.file) else { return nil }
        usedUpload = (armed.token, chooserOrigin ?? "?")
        return armed.file.url
    }

    /// Off in tests: a dialog that is not held is cancelled instead of shown as a
    /// modal that only a person could dismiss.
    var showsDialogs = true

    /// Answers the held dialog; false when there is none.
    @discardableResult
    func answerDialog(accept: Bool, text: String? = nil) -> Bool {
        guard let dialog = pendingDialog else { return false }
        pendingDialog = nil
        dialog.answer(accept, text)
        return true
    }

    /// Holds the dialog for the tools when they drove the page; false to show it.
    fileprivate func holdDialogForTools(kind: String, message: String, defaultText: String? = nil,
                                        answer: @escaping (Bool, String?) -> Void) -> Bool {
        guard Self.isToolDriven(lastToolCall: lastToolCallAt, lastUserInput: lastUserInputAt) else { return false }
        answerDialog(accept: false)
        pendingDialog = PendingDialog(kind: kind, message: message, defaultText: defaultText, answer: answer)
        noteEvent("대화상자 \(pendingDialog?.shown ?? kind) (browser_dialog 로 답해)")
        return true
    }

    /// Parent for a native sheet (download, HTTP login, open-in-app). None while
    /// the tools drive the page: a sheet on the key window takes keyboard focus
    /// from the terminal (and Return would answer it). With no parent the dialog
    /// declines, like a hidden browser.
    static func sheetParent(_ window: NSWindow?, toolDriven: Bool) -> NSWindow? {
        toolDriven ? nil : window
    }

    /// `sheetParent` for this browser; a declined sheet is reported to the tools.
    fileprivate func sheetWindow(for webView: WKWebView, declined event: @autoclosure () -> String) -> NSWindow? {
        let toolDriven = Self.isToolDriven(lastToolCall: lastToolCallAt, lastUserInput: lastUserInputAt)
        if toolDriven { noteEvent(event()) }
        return Self.sheetParent(webView.window, toolDriven: toolDriven)
    }
}

// MARK: - WKNavigationDelegate

extension FloatBrowserModel: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        navigationIsUserInitiated = [.linkActivated, .formSubmitted].contains(action.navigationType)
        navigationIsRequested = url != nil && url == explicitlyLoadedURL

        // A filled secret never leaves in a URL (history, logs, Referer): this also
        // covers a GET form submit from a filled origin. Main and sub frames alike.
        if let url, secretRegistry.urlCarriesSecret(url) {
            let kind = action.navigationType == .formSubmitted ? "form submit" : "navigation"
            Self.logger.notice("blocked a \(kind, privacy: .public) carrying a filled secret in its URL")
            decisionHandler(.cancel)
            return
        }
        if !Self.allowsNavigation(action.navigationType, role: FloatPaneRoleStore.shared.role(of: paneID)) {
            Self.logger.notice("blocked a form resubmission in an assistant pane")
            noteEvent("폼 재전송(새로고침·뒤로·앞으로로 같은 POST 다시 보내기)을 막았어: 비서 칸에서는 승인된 결제·보내기가 반복될 수 있어. 다시 하려면 assistant_confirm 후 버튼을 새로 눌러.")
            decisionHandler(.cancel)
            return
        }
        if action.shouldPerformDownload {
            if Self.allowsDownloadWithoutAsking(userInitiated: navigationIsUserInitiated, requested: navigationIsRequested) {
                decisionHandler(.download)
            } else {
                decisionHandler(.cancel)
                askToDownload(action.request, suggestedName: url?.lastPathComponent)
            }
            return
        }
        if let url, !Self.isAllowedFileNavigation(url, explicit: explicitlyLoadedURL) {
            Self.logger.info("blocked page navigation to a local file")
            decisionHandler(.cancel)
            return
        }
        // Hand app links (mailto:, zoommtg:, slack:...) to macOS — but only
        // when the user clicked one in the main frame, and never schemes that
        // mount shares or open remote sessions.
        if let url = action.request.url, let scheme = url.scheme?.lowercased(),
           !Self.webSchemes.contains(scheme), !extraWebSchemes.contains(scheme) {
            let userClicked = action.navigationType == .linkActivated && action.targetFrame?.isMainFrame != false
            decisionHandler(.cancel)
            guard userClicked else {
                Self.logger.info("blocked non-click external scheme \(scheme, privacy: .public)")
                return
            }
            if Self.trustedExternalSchemes.contains(scheme) {
                NSWorkspace.shared.open(url)
            } else {
                let window = sheetWindow(for: webView, declined: "다른 앱 링크(\(scheme):)를 열지 않았어 (오너가 페이지에서 직접 눌러야 확인 창이 떠)")
                FloatBrowserDialogs.confirm("다른 앱으로 이 링크를 열까?\n\(url.absoluteString.prefix(200))", host: webView.url?.host, window: window) { ok in
                    if ok { NSWorkspace.shared.open(url) }
                }
            }
            return
        }
        // Cmd-click: open in the external browser like a "new tab".
        if action.modifierFlags.contains(.command), action.navigationType == .linkActivated, let url = action.request.url,
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        guard !response.canShowMIMEType || disposition.hasPrefix("attachment") else {
            decisionHandler(.allow)
            return
        }
        if Self.allowsDownloadWithoutAsking(userInitiated: navigationIsUserInitiated, requested: navigationIsRequested) {
            decisionHandler(.download)
        } else {
            decisionHandler(.cancel)
            if let url = response.response.url {
                askToDownload(URLRequest(url: url), suggestedName: response.response.suggestedFilename)
            }
        }
    }

    enum DownloadPlan: Equatable {
        case saveForAgent
        case askOwner
    }

    /// While tools drive the page a download is saved for the agent without a sheet (a sheet would
    /// take the owner's keyboard, and document downloads must work alone); otherwise the owner is asked.
    static func downloadPlan(toolDriven: Bool) -> DownloadPlan {
        toolDriven ? .saveForAgent : .askOwner
    }

    private var toolDrivingNow: Bool {
        Self.isToolDriven(lastToolCall: lastToolCallAt, lastUserInput: lastUserInputAt)
    }

    /// A tool-driven download: saved under FloatTerm-agent/<date>/ and reported, never opened.
    private func saveForAgent(_ request: URLRequest, name: String) {
        let flag = FloatDownloads.isExecutable(name) ? " — 실행 파일이라 저장만 했어(열지 않음)" : ""
        noteEvent("다운로드 \(FloatBrowserEvents.pageText(name)) 를 확인 창 없이 ~/Downloads/FloatTerm-agent/ 날짜 폴더에 받는 중\(flag) (browser_downloads 로 경로 확인)")
        webView.startDownload(using: request) { [weak self] download in
            guard let self else { return }
            FloatDownloads.shared.track(download, from: self.paneID, agent: true)
        }
    }

    /// "이 파일을 받을까?" for a download the user did not ask for. While tools drive the page it is
    /// saved for the agent instead (downloadPlan). Declined, or with no window to ask in, nothing is downloaded.
    private func askToDownload(_ request: URLRequest, suggestedName: String?) {
        guard let url = request.url else { return }
        let name = suggestedName.flatMap { $0.isEmpty ? nil : $0 } ?? url.lastPathComponent
        if Self.downloadPlan(toolDriven: toolDrivingNow) == .saveForAgent {
            return saveForAgent(request, name: name)
        }
        FloatBrowserDialogs.confirmDownload(name: name, host: url.host, window: webView.window) { [weak self] accepted in
            guard accepted, let self else { return }
            self.webView.startDownload(using: request) { download in
                FloatDownloads.shared.track(download, from: self.paneID)
            }
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        FloatDownloads.shared.track(download, from: paneID, agent: toolDrivingNow)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        FloatDownloads.shared.track(download, from: paneID, agent: toolDrivingNow)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if webView === self.webView { noteNavigation() }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // A new main-frame document: the old one's frames are gone (they report again).
        FloatBrowserFrames.shared.forget(webView)
        guard webView === self.webView else { return }
        noteNavigation()
        noteEvent("페이지 이동: \(FloatBrowserEvents.bare(webView.url))")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        lastError = nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Retry once; a page that keeps crashing shows an error instead of looping.
        if let last = lastCrashReload, Date().timeIntervalSince(last) < 30 {
            lastError = "페이지가 계속 멈춰서 다시 불러오지 않았어. 새로고침으로 다시 시도해줘."
            return
        }
        lastCrashReload = Date()
        Self.logger.warning("web content process terminated; reloading once")
        webView.reload()
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        guard method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest,
              challenge.previousFailureCount < 3 else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let host = challenge.protectionSpace.host
        let window = sheetWindow(for: webView, declined: "\(host) 의 HTTP 로그인 창을 띄우지 않고 취소했어 (도구를 30초 쉰 뒤 오너가 새로고침하면 떠)")
        FloatBrowserDialogs.credentials(for: host, window: window) { credential in
            completionHandler(credential == nil ? .cancelAuthenticationChallenge : .useCredential, credential)
        }
    }

    private func report(_ error: Error) {
        let nsError = error as NSError
        // Cancelled loads and download hand-offs are not errors to show.
        if nsError.code == NSURLErrorCancelled || (nsError.domain == "WebKitErrorDomain" && nsError.code == 102) { return }
        lastError = error.localizedDescription
    }
}

// MARK: - WKUIDelegate

extension FloatBrowserModel: WKUIDelegate {
    /// window.open / target=_blank. OAuth popups need a real child web view
    /// that shares the opener, so give them their own small window.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // A clicked target=_blank link: keep it in this pane's browser. Script
        // window.open() gets a real popup so window.opener/postMessage (OAuth)
        // keep working.
        if action.navigationType == .linkActivated, let url = action.request.url, Self.webSchemes.contains(url.scheme?.lowercased() ?? "") {
            webView.load(action.request)
            return nil
        }
        let popup = FloatBrowserPopup(configuration: configuration, features: windowFeatures, owner: self)
        popups.append(popup)
        noteEvent("팝업 열림: \(FloatBrowserEvents.bare(action.request.url)) (이제 페이지 도구는 이 팝업에서 동작)")
        // A popup opened by a tool's script click is shown without taking keyboard focus.
        popup.show(relativeTo: webView.window,
                   makeKey: !Self.isToolDriven(lastToolCall: lastToolCallAt, lastUserInput: lastUserInputAt))
        return popup.webView
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let popup = popups.first(where: { $0.webView === webView }) { popup.close() }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        if holdDialogForTools(kind: "alert", message: message, answer: { _, _ in completionHandler() }) { return }
        guard showsDialogs else { return completionHandler() }
        FloatBrowserDialogs.alert(message, host: frame.request.url?.host, window: webView.window, completion: completionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        if holdDialogForTools(kind: "confirm", message: message, answer: { accept, _ in completionHandler(accept) }) { return }
        guard showsDialogs else { return completionHandler(false) }
        FloatBrowserDialogs.confirm(message, host: frame.request.url?.host, window: webView.window, completion: completionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        if holdDialogForTools(kind: "prompt", message: prompt, defaultText: defaultText,
                              answer: { accept, text in completionHandler(accept ? (text ?? defaultText ?? "") : nil) }) { return }
        guard showsDialogs else { return completionHandler(nil) }
        FloatBrowserDialogs.prompt(prompt, defaultText: defaultText, host: frame.request.url?.host, window: webView.window, completion: completionHandler)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        // browser_upload_file armed this chooser: the checked file, no dialog.
        let chooser = frame.securityOrigin
        let chooserOrigin = FloatSecretSource.normalizedOrigin("\(chooser.protocol)://\(chooser.host)\(chooser.port > 0 ? ":\(chooser.port)" : "")")
        if let upload = takeArmedUpload(pageOrigin: FloatSecretSource.origin(of: webView.url), chooserOrigin: chooserOrigin) {
            noteEvent("파일 선택 창(\(chooserOrigin ?? "?"))에 \(upload.lastPathComponent) 넣음")
            return completionHandler([upload])
        }
        // No native sheet while the tools drive (it would take focus and wait for a person).
        if Self.isToolDriven(lastToolCall: lastToolCallAt, lastUserInput: lastUserInputAt) {
            noteEvent("파일 선택 창 취소 (도구가 움직이는 중) — 올리려면 browser_upload_file")
            return completionHandler(nil)
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        if let window = webView.window {
            panel.beginSheetModal(for: window) { completionHandler($0 == .OK ? panel.urls : nil) }
        } else {
            completionHandler(panel.runModal() == .OK ? panel.urls : nil)
        }
    }

    @available(macOS 12.0, *)
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.prompt)
    }
}

/// A small window hosting a popup (e.g. "Sign in with Google").
final class FloatBrowserPopup: NSObject, NSWindowDelegate {
    let webView: WKWebView
    private let window: NSWindow
    private weak var owner: FloatBrowserModel?
    private var titleObservation: NSKeyValueObservation?

    init(configuration: WKWebViewConfiguration, features: WKWindowFeatures, owner: FloatBrowserModel) {
        self.owner = owner
        // FloatWebView, so tool clicks in a sign-in popup are real clicks too.
        webView = FloatWebView(frame: .zero, configuration: configuration)
        let size = NSSize(width: features.width?.doubleValue ?? 520, height: features.height?.doubleValue ?? 680)
        window = FloatEditingWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false)
        super.init()
        owner.configure(webView)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.delegate = self
        titleObservation = webView.observe(\.title, options: [.initial, .new]) { [weak self] view, _ in
            self?.window.title = view.title ?? ""
        }
    }

    func show(relativeTo parent: NSWindow?, makeKey: Bool = true) {
        if let parent {
            let frame = parent.frame
            window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2, y: frame.midY - window.frame.height / 2))
        } else {
            window.center()
        }
        if makeKey {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
    }

    func close() {
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        titleObservation = nil
        FloatBrowserFrames.shared.forget(webView)
        webView.stopLoading()
        owner?.removePopup(self)
    }
}

/// WKWebView that reports real user input (mouse down, key down). Script-driven
/// clicks and typing from the MCP tools do not go through these events.
final class FloatWebView: WKWebView {
    var onUserInput: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onUserInput?()
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        onUserInput?()
        super.keyDown(with: event)
    }

    /// Pause between the pointer-arming drag and the click (sendToolClick).
    static let defaultToolClickSettle: TimeInterval = 0.08

    #if DEBUG
    /// Test hook: sees each tool mouse event right before it goes to WebKit.
    var onToolMouseEvent: ((NSEvent) -> Void)?
    /// Test hook: runs right after the arming drag, before the pause.
    var onToolClickArmed: (() -> Void)?
    /// Test override of `defaultToolClickSettle`.
    var toolClickSettle = FloatWebView.defaultToolClickSettle
    #else
    private var toolClickSettle: TimeInterval { Self.defaultToolClickSettle }
    #endif

    enum ToolClickResult: Equatable {
        case sent
        /// No window when the click was asked for: nothing was sent, a script click may stand in.
        case noWindow
        /// Stopped after the arming drag (window gone, page moved, target changed): no click was
        /// sent, and no script click may stand in (it could land on a different page or element).
        case aborted(String)
    }

    /// Tools-world (.defaultClient) scripts: the page cannot read or replace what they keep. Each click keeps
    /// its own entry (`armKey`: this view's ID plus a per-call nonce), so overlapping clicks never check
    /// against each other. Labels and names stay in the page; only a verdict word comes back.
    private enum ArmScripts {
        static let hit = FloatAssistantGuard.Scripts.helpers + """
        const s = window.innerWidth / viewWidth;
        const x = px * s, y = py * s;
        let n = document.elementFromPoint(x, y);
        while (n && n.shadowRoot) {
          const inner = n.shadowRoot.elementFromPoint(x, y);
          if (!inner || inner === n) break;
          n = inner;
        }
        // The accessible name parts the guard and assistive tech read, besides the visible text.
        const agName = c => {
          if (!c || !c.getAttribute) return '';
          const by = (c.getAttribute('aria-labelledby') || '').split(/\\s+/).filter(Boolean)
            .map(id => { const r = document.getElementById(id); return r ? String(r.textContent || '') : ''; });
          const secret = c.tagName === 'INPUT' && (c.type || '').toLowerCase() === 'password';
          return JSON.stringify([c.getAttribute('aria-label'), by, c.getAttribute('title'), c.getAttribute('alt'),
                                 secret ? '' : String(c.value === undefined ? '' : c.value), String(c.textContent || '')]);
        };
        // What the control shows outside its text: generated ::before/::after content (its own and its
        // first descendants'), images (alt, src), inline SVG markup and its background image. Kept as a
        // short hash, so a hover that swaps only an icon or CSS text is still seen.
        const agLook = c => {
          if (!c || !c.querySelectorAll) return '';
          const hash = s => { let h = 2166136261; for (let i = 0; i < s.length; i++) { h ^= s.charCodeAt(i); h = Math.imul(h, 16777619); } return (h >>> 0).toString(16) + ':' + s.length; };
          const nodes = [c, ...Array.from(c.querySelectorAll('*')).slice(0, 50)];
          const parts = [getComputedStyle(c).backgroundImage];
          for (const e of nodes) {
            parts.push(getComputedStyle(e, '::before').content, getComputedStyle(e, '::after').content);
          }
          const imgs = (c.tagName === 'IMG' ? [c] : []).concat(Array.from(c.querySelectorAll('img')).slice(0, 20));
          for (const i of imgs) parts.push(String(i.getAttribute('alt')), String(i.currentSrc || i.getAttribute('src')));
          const svgs = (c.tagName.toLowerCase() === 'svg' ? [c] : []).concat(Array.from(c.querySelectorAll('svg')).slice(0, 20));
          for (const s of svgs) parts.push(hash(String(s.outerHTML).slice(0, 50000)));
          return hash(JSON.stringify(parts));
        };
        const arms = window.__floatToolArms || (window.__floatToolArms = new Map());
        """
        /// Keeps the element at the point with its label, name and look. With a guard verdict, a frame there
        /// is refused (its document is not read), the element must be the one the guard kept under
        /// `expectedKey` (FloatAssistantGuard.Scripts.keepJudged / atPoint), and the label must match.
        /// Also engages the click-time gate: a capture listener on this window that drops a trusted
        /// pointerdown / mousedown / click at this point unless it still goes to the kept element reading
        /// the same. It lives only for this call: released after its click, on a failed check, or after 1 s,
        /// and it ignores events anywhere else, so a person's own clicks elsewhere pass untouched.
        static let mark = hit + """
        if (!n) return 'none';
        const guarded = expectedLabel !== null || expectedKey !== null;
        if (guarded && ['IFRAME', 'FRAME', 'OBJECT', 'EMBED'].includes(n.tagName)) return 'frame';
        if (expectedKey !== null) {
          const kept = window.__floatJudged;
          if (!kept || kept.get(expectedKey) !== n) return 'judged';
        }
        const c = agControl(n);
        const label = agText(c).slice(0, 1000);
        if (expectedLabel !== null && label !== expectedLabel) return 'judged';
        // Entries of clicks aborted before their check are dropped in bulk.
        if (arms.size > 50) arms.clear();
        const arm = { n, label, name: agName(c), look: agLook(c), gate: null, timer: 0 };
        const reads = () => {
          const cc = agControl(arm.n);
          return agText(cc).slice(0, 1000) === arm.label && agName(cc) === arm.name && agLook(cc) === arm.look;
        };
        const types = ['pointerdown', 'mousedown', 'click'];
        arm.release = () => {
          clearTimeout(arm.timer);
          if (!arm.gate) return;
          for (const t of types) window.removeEventListener(t, arm.gate, true);
          arm.gate = null;
        };
        const gate = e => {
          if (!e.isTrusted || Math.abs(e.clientX - x) > 3 || Math.abs(e.clientY - y) > 3) return;
          const target = e.composedPath ? e.composedPath()[0] : e.target;
          if (target === arm.n && arm.n.isConnected && reads()) {
            if (e.type === 'click') arm.release();
            return;
          }
          e.stopImmediatePropagation();
          e.preventDefault();
        };
        arm.engage = () => {
          clearTimeout(arm.timer);
          if (!arm.gate) {
            arm.gate = gate;
            for (const t of types) window.addEventListener(t, gate, true);
          }
          arm.timer = setTimeout(arm.release, 1000);
        };
        arm.engage();
        arms.set(armKey, arm);
        return 'ok';
        """
        /// Same element, label, name and look as at `mark`; the entry is used up. On success the gate's
        /// 1 s clock restarts for the press that follows at once; on failure the gate is released.
        static let check = hit + """
        const arm = arms.get(armKey);
        arms.delete(armKey);
        const fail = verdict => { if (arm && arm.release) arm.release(); return verdict; };
        if (!arm || !n || n !== arm.n) return fail('element');
        const c = agControl(n);
        if (agText(c).slice(0, 1000) !== arm.label || agName(c) !== arm.name) return fail('label');
        if (agLook(c) !== arm.look) return fail('look');
        arm.engage();
        return 'ok';
        """
    }

    /// Prefix of this view's arm keys (ArmScripts).
    private let toolArmID = UUID().uuidString

    /// Sends a left click at `point` (view coordinates, top-left origin) straight to
    /// WebKit, so the page sees a trusted click (isTrusted, user activation). Not
    /// counted as user input, and keyboard focus stays where it was (the terminal).
    ///
    /// Some sites keep sensitive buttons disabled until a trusted pointer move
    /// (clickjacking defense). WebKit does not pass a buttonless move to the page
    /// while the window is not key, so one button-pressed move (leftMouseDragged)
    /// goes first (it also puts the pointer there), then down/up right after the check
    /// that follows the settle pause; no extra move in between that could wake a hover.
    /// The click is dropped (`.aborted`) when, by then, the window is gone, the view was
    /// resized, the page navigated, or the element under the point changed or reads
    /// differently (visible text, accessible name, icon or generated text). A tools-world
    /// gate holds the same check when the press reaches the page (ArmScripts.mark).
    /// With a guard verdict (`expectedLabel`, `expectedElementKey`), a frame at the point,
    /// another element than the guard kept, or another label is refused before any event.
    /// The events go to this view only: the window is never made key, the app is never
    /// activated, and the system cursor does not move. Focus changes made by the events
    /// are undone; focus changes a person makes during the pause are kept.
    func sendToolClick(at point: CGPoint, expectedLabel: String? = nil, expectedElementKey: String? = nil,
                       done: @escaping (ToolClickResult) -> Void) {
        guard window != nil else { return done(.noWindow) }
        let startURL = url
        let startLoading = isLoading
        let startBounds = bounds
        let params: [String: Any] = ["px": point.x, "py": point.y, "viewWidth": bounds.width,
                                     "armKey": toolArmID + ":" + UUID().uuidString, "expectedLabel": expectedLabel ?? NSNull(),
                                     "expectedKey": expectedElementKey ?? NSNull()]
        func pageMoved() -> Bool { url != startURL || (isLoading && !startLoading) }
        callAsyncJavaScript(ArmScripts.mark, arguments: params, in: nil, in: .defaultClient) { [weak self] marked in
            guard let self else { return done(.aborted("browser closed")) }
            switch marked {
            case .success(let value as String) where value == "ok": break
            case .success(let value as String) where value == "judged":
                return done(.aborted("not what the assistant guard checked at that point"))
            case .success(let value as String) where value == "frame":
                return done(.aborted("a frame is at that point; its content was not checked"))
            default:
                return done(.aborted("nothing to click at that point"))
            }
            guard let window = self.window, !pageMoved(), self.bounds == startBounds,
                  let arm = self.toolMouseEvent(.leftMouseDragged, at: point) else {
                return done(.aborted("the page changed before the click"))
            }
            self.dispatchKeepingFocus([arm], in: window)
            #if DEBUG
            self.onToolClickArmed?()
            #endif
            DispatchQueue.main.asyncAfter(deadline: .now() + self.toolClickSettle) { [weak self] in
                guard let self, self.window != nil else { return done(.aborted("browser window closed before the click")) }
                guard !pageMoved() else { return done(.aborted("the page navigated before the click")) }
                guard self.bounds == startBounds else { return done(.aborted("the browser was resized before the click")) }
                self.callAsyncJavaScript(ArmScripts.check, arguments: params, in: nil, in: .defaultClient) { [weak self] checked in
                    guard let self, let window = self.window else { return done(.aborted("browser window closed before the click")) }
                    guard !pageMoved() else { return done(.aborted("the page navigated before the click")) }
                    guard self.bounds == startBounds else { return done(.aborted("the browser was resized before the click")) }
                    switch checked {
                    case .success(let value as String) where value == "ok": break
                    case .success(let value as String) where value == "label":
                        return done(.aborted("the label changed before the click"))
                    case .success(let value as String) where value == "look":
                        return done(.aborted("the icon or generated text changed before the click"))
                    default:
                        return done(.aborted("another element is at that point now"))
                    }
                    guard let down = self.toolMouseEvent(.leftMouseDown, at: point),
                          let up = self.toolMouseEvent(.leftMouseUp, at: point) else {
                        return done(.aborted("browser window closed before the click"))
                    }
                    self.dispatchKeepingFocus([down, up], in: window)
                    done(.sent)
                }
            }
        }
    }

    /// Sends `events` and undoes a first-responder change they caused (and only theirs).
    private func dispatchKeepingFocus(_ events: [NSEvent], in window: NSWindow) {
        let responder = window.firstResponder
        events.forEach(dispatchToolEvent)
        if window.firstResponder !== responder { window.makeFirstResponder(responder) }
    }

    /// Hands one tool event to WebKit directly (never NSWindow.sendEvent / NSApp.postEvent).
    private func dispatchToolEvent(_ event: NSEvent) {
        #if DEBUG
        onToolMouseEvent?(event)
        #endif
        switch event.type {
        case .mouseMoved: super.mouseMoved(with: event)
        case .leftMouseDown: super.mouseDown(with: event)
        case .leftMouseUp: super.mouseUp(with: event)
        case .leftMouseDragged: super.mouseDragged(with: event)
        default: break
        }
    }

    /// Presses at `from`, moves in `steps` even steps to `to` over `duration`, and
    /// releases there (sliders, drag handles). Same input rules as sendToolClick.
    /// Calls `done(false)` without a window.
    func sendToolDrag(from: CGPoint, to: CGPoint, steps: Int, duration: TimeInterval, done: @escaping (Bool) -> Void) {
        guard let window, let move = toolMouseEvent(.mouseMoved, at: from),
              let down = toolMouseEvent(.leftMouseDown, at: from) else { return done(false) }
        let responder = window.firstResponder
        let count = max(steps, 1)
        super.mouseMoved(with: move)
        super.mouseDown(with: down)
        func step(_ i: Int) {
            let t = CGFloat(i) / CGFloat(count)
            let point = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            if i < count, let drag = toolMouseEvent(.leftMouseDragged, at: point) {
                super.mouseDragged(with: drag)
                DispatchQueue.main.asyncAfter(deadline: .now() + duration / Double(count)) { step(i + 1) }
                return
            }
            if let drag = toolMouseEvent(.leftMouseDragged, at: to) { super.mouseDragged(with: drag) }
            if let up = toolMouseEvent(.leftMouseUp, at: to) { super.mouseUp(with: up) }
            if self.window?.firstResponder !== responder { self.window?.makeFirstResponder(responder) }
            done(true)
        }
        step(1)
    }

    /// Screenshot pixels per view point, from the last browser_screenshot.
    var screenshotScale: CGFloat?

    /// Screenshot pixels per view point: the last screenshot's, else the display's.
    var pixelsPerPoint: CGFloat { screenshotScale ?? window?.backingScaleFactor ?? 1 }

    /// A screenshot pixel to view coordinates (top-left origin), nil off the view.
    func viewPoint(screenshotX x: Double, y: Double) -> CGPoint? {
        let scale = pixelsPerPoint
        guard scale > 0 else { return nil }
        let point = CGPoint(x: x / scale, y: y / scale)
        return bounds.contains(point) ? point : nil
    }

    /// `point` is in view coordinates with a top-left origin.
    private func toolMouseEvent(_ type: NSEvent.EventType, at point: CGPoint) -> NSEvent? {
        guard let window else { return nil }
        let local = isFlipped ? point : CGPoint(x: point.x, y: bounds.height - point.y)
        let pressed = type == .leftMouseDown || type == .leftMouseDragged
        return NSEvent.mouseEvent(with: type, location: convert(local, to: nil), modifierFlags: [],
                                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                  context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1,
                                  pressure: pressed ? 1 : 0)
    }
}
