import AppKit
import OSLog
import WebKit

/// Pure rules for the per-account Claude login window that a pane's `/login` opens.
/// No I/O here, so each safety rule is unit-tested in FloatTests.
enum FloatPaneLoginRules {
    /// Pages of these hosts may load in the login window; only these are ever auto-approved.
    static func isAllowedHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        return host == "claude.ai" || host.hasSuffix(".claude.ai")
            || host == "claude.com" || host.hasSuffix(".claude.com")
            || host == "anthropic.com" || host.hasSuffix(".anthropic.com")
    }

    /// The CLI's own OAuth callback: plain http on loopback, path /callback. Seen as the navigation
    /// request only: the CLI answers it with a redirect to a success page (also on error), so the page
    /// that finally loads never says whether the login worked.
    static func isCliCallback(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http", let host = url.host?.lowercased(),
              host == "localhost" || host == "127.0.0.1" else { return false }
        return url.path == "/callback"
    }

    /// Claude Code's OAuth client. Read from the installed Claude Code binary (2.1.301, its CLIENT_ID
    /// config value). DESIGN_CLIENT_ID in the same file is another app and is not approved here.
    static let claudeCodeClientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"

    /// The authorize paths: claude.ai's and claude.com's `/cai/` one. Exact matches only.
    static func isAuthorizePath(_ path: String) -> Bool {
        path == "/oauth/authorize" || path == "/cai/oauth/authorize"
    }

    /// Only Claude Code's own authorize request is opened in the login window and auto-approved:
    /// https on an allowed host, the authorize path, Claude Code's client_id, and a loopback redirect.
    static func isClaudeCodeLoginRequest(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", isAllowedHost(url.host), isAuthorizePath(url.path),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        let clientIDs = items.filter { $0.name == "client_id" }
        guard clientIDs.count == 1, clientIDs[0].value == claudeCodeClientID else { return false }
        let redirects = items.filter { $0.name == "redirect_uri" }
        guard redirects.count == 1, let redirect = redirects[0].value else { return false }
        return isLoopbackCallback(redirect)
    }

    /// Claude Code's CLI callback: http://localhost or http://127.0.0.1, any port, path /callback.
    static func isLoopbackCallback(_ text: String) -> Bool {
        guard let url = URL(string: text), url.scheme?.lowercased() == "http",
              let host = url.host?.lowercased(), host == "localhost" || host == "127.0.0.1" else { return false }
        return url.path == "/callback"
    }

    /// The loopback port of the request's redirect_uri (where Claude Code's CLI listens).
    static func callbackPort(of url: URL) -> Int? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let redirect = items.first(where: { $0.name == "redirect_uri" })?.value,
              let callback = URL(string: redirect) else { return nil }
        return callback.port
    }

    /// PIDs from `lsof -Fp` output (one "p<pid>" line per process).
    static func listenerPIDs(lsofOutput: String) -> [Int32] {
        lsofOutput.split(separator: "\n").compactMap { line in
            line.hasPrefix("p") ? Int32(line.dropFirst()) : nil
        }
    }

    /// True when a listener is a process of this pane (its environment names the pane, so it is the
    /// pane's claude or one of its children).
    static func isListenerOwned(by paneID: String, listeners: [Int32], candidates: [FloatProcessCandidate]) -> Bool {
        let byPID = Dictionary(candidates.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        return listeners.contains { pid in
            guard let candidate = byPID[pid] else { return false }
            return FloatPeerAuth.pane(of: candidate, is: paneID)
        }
    }

    /// Live check: whoever listens on the request's callback port must be this pane's process.
    /// No port, no lsof answer, or a foreign listener: false.
    static func callbackOwnedByPane(_ paneID: String, requestURL: URL) -> Bool {
        guard let port = callbackPort(of: requestURL) else { return false }
        let listeners = listenerPIDs(lsofOutput: runLsof(port: port))
        guard !listeners.isEmpty else { return false }
        return isListenerOwned(by: paneID, listeners: listeners, candidates: FloatProcessTable.candidates())
    }

    private static func runLsof(port: Int) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fp"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return ""
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Same origin and path (the consent page may have moved within its own host).
    static func samePage(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return false }
        return a.scheme?.lowercased() == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased()
            && a.path == b.path
    }

    /// What the coordinator does with one forwarded request.
    enum Route: Equatable {
        /// Open the login window for the pane's profile (auto-approve may still apply).
        case loginWindow
        /// Not Claude Code's request: open it in the system browser as before.
        case systemOpen
        /// Stale: drop it.
        case ignore
    }

    static func route(_ url: URL, issuedAt: Date, now: Date) -> Route {
        guard isFreshRequest(issuedAt: issuedAt, now: now), url.scheme?.lowercased() == "https" else { return .ignore }
        return isClaudeCodeLoginRequest(url) ? .loginWindow : .systemOpen
    }

    /// Host only. Query and fragment carry codes and state, so they never reach a log.
    static func logHost(_ url: URL) -> String {
        url.host?.lowercased() ?? "unknown"
    }

    /// How long after a pane's login request its window may still auto-approve.
    static let freshnessWindow: TimeInterval = 120
    /// Request stamps may run a little ahead of this Mac's clock.
    static let clockSkew: TimeInterval = 5

    static func isFreshRequest(issuedAt: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(issuedAt)
        return age >= -clockSkew && age <= freshnessWindow
    }

    /// Every address on the page. Matches are leftmost and greedy, so each one takes its whole local part
    /// and whole domain: "xa3@example.com" and "a3@example.com.evil.com" are never read as "a3@example.com".
    static let emailPattern = /[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/

    static func emailAddresses(in pageText: String) -> [String] {
        pageText.matches(of: emailPattern).map { String($0.output).lowercased() }
    }

    /// True only when the page has at least one address and every one of them is the profile's.
    static func pageShowsEmail(_ pageText: String, email: String) -> Bool {
        let address = email.trimmingCharacters(in: .whitespaces).lowercased()
        guard address.contains("@") else { return false }
        let found = emailAddresses(in: pageText)
        return !found.isEmpty && found.allSatisfy { $0 == address }
    }

    /// Which account the consent page shows, against the pane profile's email.
    enum AccountCheck: Equatable {
        case matches
        /// The page shows a different account; its address.
        case otherAccount(String)
        /// No profile email, or no readable account on the page: cannot be confirmed.
        case unknown
    }

    static func accountCheck(profileEmail: String?, pageText: String) -> AccountCheck {
        guard let profile = profileEmail?.trimmingCharacters(in: .whitespaces).lowercased(), profile.contains("@") else {
            return .unknown
        }
        if pageShowsEmail(pageText, email: profile) { return .matches }
        let found = emailAddresses(in: pageText)
        guard let other = found.first(where: { $0 != profile }) else { return .unknown }
        return .otherAccount(other)
    }

    /// The banner text shown in the login window when the account is not the profile's (or cannot be read).
    static func accountMessage(profileEmail: String?, screenEmail: String?) -> String {
        let profile = profileEmail?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !profile.isEmpty else {
            return "이 프로필의 이메일을 몰라서 로그인 계정을 확인할 수 없어요. 계정 전환을 해 주세요."
        }
        if let screenEmail, !screenEmail.isEmpty {
            return "이 창은 \(profile) 계정용이에요. 지금 \(screenEmail)로 로그인돼 있어요. 로그아웃하고 \(profile)로 다시 로그인해 주세요(또는 계정 전환)."
        }
        return "이 창의 로그인 계정을 확인할 수 없어요. 로그아웃하고 \(profile)로 다시 로그인해 주세요(또는 계정 전환)."
    }

    /// Fields of the controller event: the pane's profile email and the account on the page ("unknown" when not read).
    static func accountEventFields(profileEmail: String?, screenEmail: String?) -> [String: String] {
        ["profile_email": profileEmail ?? "unknown", "screen_email": screenEmail ?? "unknown"]
    }

    struct ApproveInput: Equatable {
        var enabled: Bool
        /// Condition 1: this pane started /login just now.
        var startedLoginRecently: Bool
        /// Condition 2: the page is on an allowed host.
        var hostAllowed: Bool
        var pageIsAuthorize: Bool
        /// The request is Claude Code's own (client_id and loopback redirect).
        var requestIsClaudeCode: Bool
        /// The loopback callback of the request is listening from this pane's own process.
        var callbackOwnedByPane: Bool
        /// The consent page on screen is the same request (client, redirect, state, code_challenge).
        var pageIsSameRequest: Bool
        /// Condition 3: the page shows this profile's email, so the profile's cookies are the account asked for.
        var pageShowsEmail: Bool
        var alreadyApproved: Bool
    }

    /// Why a page is not auto-approved. nil means every condition holds.
    enum Skip: String, Equatable {
        case disabled
        case notFreshLogin
        case hostNotAllowed
        case pageNotAuthorize
        case foreignClient
        case callbackNotOwned
        case requestMismatch
        case emailNotShown
        case alreadyApproved
    }

    static func autoApproveSkip(_ input: ApproveInput) -> Skip? {
        if !input.enabled { return .disabled }
        if !input.startedLoginRecently { return .notFreshLogin }
        if !input.hostAllowed { return .hostNotAllowed }
        if !input.pageIsAuthorize { return .pageNotAuthorize }
        if !input.requestIsClaudeCode { return .foreignClient }
        if !input.callbackOwnedByPane { return .callbackNotOwned }
        if !input.pageIsSameRequest { return .requestMismatch }
        if !input.pageShowsEmail { return .emailNotShown }
        if input.alreadyApproved { return .alreadyApproved }
        return nil
    }
}

/// Settings for the pane login window. Defaults keep today's behavior.
enum FloatPaneLoginSettings {
    static let autoApproveKey = "float.paneLogin.autoApprove"
    /// Reserved for the owner's token decision (env token kept vs. replaced after a /login). Not read yet.
    static let replaceStoredTokenKey = "float.paneLogin.replaceStoredToken"

    /// On by default: the approve click is automatic, and each condition still has to hold.
    static var autoApprove: Bool {
        UserDefaults.standard.object(forKey: autoApproveKey) as? Bool ?? true
    }

    /// Not read yet. Default false is the current behavior (stored token stays in pane launches).
    static var replaceStoredToken: Bool {
        UserDefaults.standard.object(forKey: replaceStoredTokenKey) as? Bool ?? false
    }
}

/// The `open` shim on a pane's PATH. A Claude login URL from a pane is written as a request file
/// for FloatTerm; every other URL goes to the real `/usr/bin/open` unchanged.
enum FloatPaneLoginShim {
    /// Login URL prefixes the shim catches (shell case patterns; keep in step with FloatPaneLoginRules).
    static let loginPatterns = [
        "https://claude.ai/*oauth/*",
        "https://*.claude.ai/*oauth/*",
        "https://claude.com/*oauth/*",
        "https://*.claude.com/*oauth/*",
    ]

    /// Request file names are `<pane UUID>_<unix seconds>_<shell pid>.url`.
    static let requestSuffix = ".url"

    /// Set by `install()`. Panes launched after that get the shim first on PATH.
    private(set) static var installedDirectory: String?

    static var requestDirectory: URL {
        FloatPaths.supportDirectory.appendingPathComponent("login-requests", isDirectory: true)
    }

    static func script(requestDirectory: URL) -> String {
        let requests = FloatClaudeBridge.shellQuoted(requestDirectory.path)
        let patterns = loginPatterns.joined(separator: "|")
        return """
        #!/bin/sh
        # FloatTerm: a Claude login URL from a pane opens in FloatTerm's login window. Anything else opens as before.
        requests=\(requests)
        if [ -n "${FLOATTERM_PANE_ID:-}" ] && [ -d "$requests" ]; then
          for arg in "$@"; do
            case "$arg" in
              \(patterns))
                umask 077
                printf '%s\\n' "$arg" > "$requests/${FLOATTERM_PANE_ID}_$(date +%s)_$$\(requestSuffix)"
                exit 0 ;;
            esac
          done
        fi
        exec /usr/bin/open "$@"

        """
    }

    /// Writes the shim and the request folder, then remembers the shim folder. Throws when not written.
    @discardableResult
    static func install(in folder: URL? = nil, requests: URL? = nil) throws -> URL {
        let bin = folder ?? FloatPaths.supportDirectory.appendingPathComponent("pane-login-bin", isDirectory: true)
        let requestFolder = requests ?? requestDirectory
        let shim = bin.appendingPathComponent("open")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bin.path)
        try FileManager.default.createDirectory(at: requestFolder, withIntermediateDirectories: true)
        // Only the owner may write or read requests: a folder or file that is looser is ignored.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: requestFolder.path)
        let text = script(requestDirectory: requestFolder)
        if (try? String(contentsOf: shim, encoding: .utf8)) != text {
            try text.write(to: shim, atomically: true, encoding: .utf8)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.path)
        guard FileManager.default.isExecutableFile(atPath: shim.path) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        // Only the app's own install (default folder) becomes the PATH for new panes; a test folder never does.
        if folder == nil { installedDirectory = bin.path }
        return bin
    }

    /// Owner-only folder (0700, owned by this user).
    static func isTrustedDirectory(_ path: String) -> Bool {
        isOwnedByMe(path: path, mode: 0o700)
    }

    /// Owner-only request file (0600, owned by this user).
    static func isTrustedFile(_ path: String) -> Bool {
        isOwnedByMe(path: path, mode: 0o600)
    }

    static func isOwnedByMe(path: String, mode: Int) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let permissions = attributes[.posixPermissions] as? Int,
              let owner = attributes[.ownerAccountID] as? Int else { return false }
        return permissions == mode && owner == Int(getuid())
    }

    /// A typed launch line with the shim first on PATH. Unchanged when the shim is not installed.
    static func prefixed(_ line: String, directory: String? = installedDirectory) -> String {
        guard let directory else { return line }
        return "export PATH=\(FloatClaudeBridge.shellQuoted(directory)):\"$PATH\"; " + line
    }

    /// Reads `<pane>_<epoch>_<pid>.url`. Nil when the name does not have that shape.
    static func parseRequestName(_ name: String) -> (paneID: String, issuedAt: Date)? {
        guard name.hasSuffix(requestSuffix) else { return nil }
        let parts = name.dropLast(requestSuffix.count).split(separator: "_")
        guard parts.count == 3, UUID(uuidString: String(parts[0])) != nil,
              let seconds = TimeInterval(parts[1]) else { return nil }
        return (String(parts[0]), Date(timeIntervalSince1970: seconds))
    }
}

/// When each pane's own /login reached the CLI's localhost callback (the end of its OAuth redirect).
/// The completion signal for a login that must replace credentials that already exist. Main thread only.
final class FloatPaneLoginCompletions {
    static let shared = FloatPaneLoginCompletions()

    private var callbacks: [String: Date] = [:]

    func record(paneID: String, at date: Date = Date()) {
        callbacks[paneID] = date
    }

    func callbackAt(paneID: String) -> Date? {
        callbacks[paneID]
    }
}

/// Main thread only. Picks up the shim's request files, opens the pane profile's login window,
/// and approves the consent page only when every condition holds. Logs host and profile, never URLs.
final class FloatPaneLoginCoordinator: FloatLoginBrowserDelegate {
    static let shared = FloatPaneLoginCoordinator()

    static let pollInterval: TimeInterval = 1
    static let closeDelay: TimeInterval = 1.5
    private static let logger = Logger(subsystem: "do.float.term", category: "panelogin")

    private final class Window {
        let paneID: String
        let profile: FloatProfile
        let email: String?
        let browser: FloatLoginBrowser
        var issuedAt: Date
        /// The request this window was opened for; the consent page must match it.
        var requestURL: URL
        var approved = false
        var accountProblemReported = false

        init(paneID: String, profile: FloatProfile, email: String?, browser: FloatLoginBrowser, issuedAt: Date, requestURL: URL) {
            self.paneID = paneID
            self.profile = profile
            self.email = email
            self.browser = browser
            self.issuedAt = issuedAt
            self.requestURL = requestURL
        }
    }

    private var timer: Timer?
    private var windows: [String: Window] = [:]

    func start() {
        guard timer == nil else { return }
        do {
            try FloatPaneLoginShim.install()
        } catch {
            Self.logger.error("pane login shim not installed: \(error.localizedDescription, privacy: .public)")
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            self?.drainRequests()
        }
    }

    /// Reads and deletes every request file. The URL is used once and never logged.
    func drainRequests() {
        let folder = FloatPaneLoginShim.requestDirectory
        guard FloatPaneLoginShim.isTrustedDirectory(folder.path),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names.sorted() where name.hasSuffix(FloatPaneLoginShim.requestSuffix) {
            let file = folder.appendingPathComponent(name)
            guard FloatPaneLoginShim.isTrustedFile(file.path) else {
                // Looser than 0600 (or not ours): never read, and removed so it cannot pile up.
                try? FileManager.default.removeItem(at: file)
                continue
            }
            let raw = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            try? FileManager.default.removeItem(at: file)
            guard let request = FloatPaneLoginShim.parseRequestName(name),
                  let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
            handle(paneID: request.paneID, issuedAt: request.issuedAt, url: url)
        }
    }

    /// Opens (or reuses) the login window for a pane's profile. Only allowed Claude login URLs get one.
    func handle(paneID: String, issuedAt: Date, url: URL, now: Date = Date()) {
        let host = FloatPaneLoginRules.logHost(url)
        switch FloatPaneLoginRules.route(url, issuedAt: issuedAt, now: now) {
        case .ignore:
            Self.logger.notice("pane login request ignored (stale) pane=\(paneID, privacy: .public) host=\(host, privacy: .public)")
            return
        case .systemOpen:
            Self.logger.notice("pane request opened in system browser pane=\(paneID, privacy: .public) host=\(host, privacy: .public)")
            return Self.openInSystemBrowser(url)
        case .loginWindow:
            break
        }
        guard let profile = profile(forPane: paneID) else {
            Self.logger.notice("pane login request without a known profile pane=\(paneID, privacy: .public)")
            return Self.openInSystemBrowser(url)
        }
        if let existing = windows[paneID], existing.profile.id == profile.id {
            existing.issuedAt = issuedAt
            existing.requestURL = url
            existing.approved = false
            existing.accountProblemReported = false
            existing.browser.load(url)
            existing.browser.show()
            return
        }
        let email = FloatProfileStore.shared.accounts[profile.id]?.email
        let browser = FloatLoginBrowser(role: .claude,
                                        title: FloatManualLoginScript.windowTitle(profileName: profile.name, email: email),
                                        store: FloatLoginStores.store(for: profile))
        browser.delegate = self
        windows[paneID] = Window(paneID: paneID, profile: profile, email: email, browser: browser, issuedAt: issuedAt, requestURL: url)
        FloatEvents.record("pane_login_window_opened", paneID: paneID, profile: profile, fields: ["host": host])
        browser.load(url)
        browser.show()
    }

    /// The pre-existing path for URLs that are not Claude Code's login. Logs only the host.
    private static func openInSystemBrowser(_ url: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url.absoluteString]
        try? process.run()
    }

    /// Only a profile FloatTerm knows gets a login window. An unknown config dir would fall back to
    /// the default store, which the pane's account must never share.
    private func profile(forPane paneID: String) -> FloatProfile? {
        guard let status = FloatUsageMonitor.shared.byPane[paneID] else { return nil }
        let profile = FloatProfileStore.shared.profile(configDirectory: status.configDirectory)
        let hasDirectory = !(status.configDirectory ?? "").isEmpty
        if !profile.isDefault { return profile }
        return hasDirectory ? nil : profile
    }

    private func window(for browser: FloatLoginBrowser) -> Window? {
        windows.values.first { $0.browser === browser }
    }

    // MARK: FloatLoginBrowserDelegate

    func loginBrowser(_ browser: FloatLoginBrowser, didFinish url: URL?) {
        guard let window = window(for: browser), let url else { return }
        // The CLI's localhost callback is the end of the OAuth redirect.
        if let host = url.host?.lowercased(), host == "localhost" || host == "127.0.0.1" {
            return close(window, after: Self.closeDelay)
        }
        guard FloatPaneLoginRules.isAuthorizePath(url.path) else { return }
        browser.evaluate(FloatLoginScripts.probe) { [weak self] state in
            DispatchQueue.main.async {
                guard let self, self.windows[window.paneID] === window, state == "authorize" else { return }
                self.checkAndApprove(window, url: url)
            }
        }
    }

    func loginBrowserWindowClosed(_ browser: FloatLoginBrowser) {
        windows = windows.filter { $0.value.browser !== browser }
    }

    /// The pane's /login handed its code to the CLI's loopback callback: the completion signal for a
    /// login that replaces existing credentials (FloatCloudConnectRules.loginFinished). The URL is never logged.
    func loginBrowser(_ browser: FloatLoginBrowser, willNavigateTo url: URL) {
        guard let window = window(for: browser), FloatPaneLoginRules.isCliCallback(url) else { return }
        FloatPaneLoginCompletions.shared.record(paneID: window.paneID)
        FloatEvents.record("pane_login_callback", paneID: window.paneID, profile: window.profile)
    }

    private func checkAndApprove(_ window: Window, url: URL) {
        window.browser.evaluate("(() => (document.body ? document.body.innerText : '').slice(0, 20000))()") { [weak self] text in
            DispatchQueue.main.async {
                guard let self, self.windows[window.paneID] === window else { return }
                let page = text ?? ""
                let account = FloatPaneLoginRules.accountCheck(profileEmail: window.email, pageText: page)
                let input = FloatPaneLoginRules.ApproveInput(
                    enabled: FloatPaneLoginSettings.autoApprove,
                    startedLoginRecently: FloatPaneLoginRules.isFreshRequest(issuedAt: window.issuedAt, now: Date()),
                    hostAllowed: FloatPaneLoginRules.isAllowedHost(url.host),
                    pageIsAuthorize: true,
                    requestIsClaudeCode: FloatPaneLoginRules.isClaudeCodeLoginRequest(window.requestURL),
                    callbackOwnedByPane: FloatPaneLoginRules.callbackOwnedByPane(window.paneID, requestURL: window.requestURL),
                    pageIsSameRequest: FloatMagicLink.isSameAuthorizeRequest(url, expected: window.requestURL),
                    pageShowsEmail: account == .matches,
                    alreadyApproved: window.approved)
                if let skip = FloatPaneLoginRules.autoApproveSkip(input) {
                    Self.logger.notice("pane login not auto-approved pane=\(window.paneID, privacy: .public) reason=\(skip.rawValue, privacy: .public)")
                    if skip == .emailNotShown { self.reportAccountProblem(window, account: account, host: FloatPaneLoginRules.logHost(url)) }
                    return
                }
                self.approve(window, host: FloatPaneLoginRules.logHost(url), page: url)
            }
        }
    }

    /// Wrong or unreadable account: a banner in the login window, and one controller event. No click.
    private func reportAccountProblem(_ window: Window, account: FloatPaneLoginRules.AccountCheck, host: String) {
        guard !window.accountProblemReported else { return }
        window.accountProblemReported = true
        var screen: String?
        if case .otherAccount(let address) = account { screen = address }
        let message = FloatPaneLoginRules.accountMessage(profileEmail: window.email, screenEmail: screen)
        window.browser.evaluate(FloatLoginScripts.accountBanner(message: message)) { _ in }
        Self.logger.notice("pane login account mismatch pane=\(window.paneID, privacy: .public) profile=\(window.profile.id, privacy: .public) screen=\(screen == nil ? "unknown" : "other", privacy: .public)")
        var fields = FloatPaneLoginRules.accountEventFields(profileEmail: window.email, screenEmail: screen)
        fields["host"] = host
        FloatEvents.record("pane_login_account_mismatch", paneID: window.paneID, profile: window.profile, fields: fields)
    }

    private func approve(_ window: Window, host: String, page: URL) {
        // Last check before the click: the page is still the one we checked, and the script re-checks it.
        guard FloatPaneLoginRules.samePage(window.browser.webView.url, page) else { return }
        window.approved = true
        window.browser.evaluate(FloatLoginScripts.clickAuthorizeScript(guardPath: page.scheme.map { "\($0)://\(page.host ?? "")\(page.path)" })) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.windows[window.paneID] === window, result == "clicked" else { return }
                Self.logger.notice("pane login auto-approved pane=\(window.paneID, privacy: .public) profile=\(window.profile.id, privacy: .public) host=\(host, privacy: .public)")
                FloatEvents.record("pane_login_auto_approved", paneID: window.paneID, profile: window.profile, fields: ["host": host])
            }
        }
    }

    private func close(_ window: Window, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.windows[window.paneID] === window else { return }
            self.windows.removeValue(forKey: window.paneID)
            window.browser.close()
        }
    }
}
