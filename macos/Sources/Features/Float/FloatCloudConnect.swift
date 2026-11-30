import AppKit

/// One account's "Claude 클라우드 연결", started from the pane ⋯ menu.
///
/// 1. No /login credentials: `/login` is typed into the pane's idle claude. Its login window and
///    auto-approve (FloatPaneLoginCoordinator) run as they do today, with the same checks.
/// 2. Credentials present: this account's claude.ai/code window opens, so the owner can allow the
///    GitHub connection there. Nothing is clicked for the owner, and github.com is never automated.
enum FloatCloudConnectStep: Equatable {
    /// Type `/login` into the pane's idle claude.
    case sendLogin
    /// `/login` was sent and the credentials are not there yet: keep watching.
    case waitForLogin
    /// The account has /login credentials: open its claude.ai/code window.
    case openConnectPage
    /// The pane cannot take input right now (or there is no pane): nothing is typed.
    case paneBusy
}

enum FloatCloudConnectRules {
    /// The page where a claude.ai account connects GitHub for cloud sessions (Claude Code docs, web quickstart).
    static let connectURL = URL(string: "https://claude.ai/code")!

    /// How often the /login credentials are checked while waiting, and how long to wait.
    static let pollInterval: TimeInterval = 2
    static let waitLimit: TimeInterval = 300

    static func nextStep(hasLoginCredentials: Bool, paneIdle: Bool, loginSent: Bool) -> FloatCloudConnectStep {
        if hasLoginCredentials { return .openConnectPage }
        if loginSent { return .waitForLogin }
        return paneIdle ? .sendLogin : .paneBusy
    }

    /// Menu line for the account's login state. GitHub state is not readable from the Mac, so it is not shown here.
    static func statusLabel(hasLoginCredentials: Bool, tokenPreferred: Bool = false) -> String {
        if tokenPreferred { return "/login 실패 · 1년 토큰 사용 중" }
        return hasLoginCredentials ? "Claude 로그인 있음" : "클라우드 로그인 필요"
    }

    /// Pane header badge for an account without a usable /login.
    static func badge(tokenPreferred: Bool) -> (label: String, help: String) {
        if tokenPreferred {
            return ("1년 토큰 · 클라우드 안 됨",
                    "이 계정은 /login이 인증 오류(401)로 실패해서 1년 토큰으로 돌고 있어. 클라우드 기능은 안 돼. 패널 ⋯ 메뉴의 Claude 클라우드 연결로 다시 로그인하면 /login으로 돌아가.")
        }
        return ("클라우드 로그인 필요",
                "이 계정은 /login이 없어서 저장된 토큰으로 돌고 있어. 패널 ⋯ 메뉴의 Claude 클라우드 연결을 눌러줘.")
    }

    /// A token-preferred account's credentials are known to fail, so they do not count as a login.
    static func usableLogin(hasLoginCredentials: Bool, tokenPreferred: Bool) -> Bool {
        hasLoginCredentials && !tokenPreferred
    }

    /// Whether the `/login` typed for this flow has finished. For a token-preferred account the old,
    /// failing credentials are already there, and another pane's refresh also rewrites them, so it takes
    /// both: the pane that ran `/login` reached its CLI callback after it was sent, and credentials were
    /// written after that callback. Keychain modification dates are whole seconds, so the second the
    /// callback fell in still counts.
    static func loginFinished(hasLoginCredentials: Bool, tokenPreferred: Bool,
                              paneCallbackAt: Date?, credentialsUpdatedAt: Date?, sentAt: Date) -> Bool {
        guard hasLoginCredentials else { return false }
        guard tokenPreferred else { return true }
        guard let paneCallbackAt, paneCallbackAt > sentAt, let credentialsUpdatedAt else { return false }
        let callbackSecond = Date(timeIntervalSince1970: paneCallbackAt.timeIntervalSince1970.rounded(.down))
        return credentialsUpdatedAt >= callbackSecond
    }
}

/// Runs the connect flow for one account. Main thread only.
final class FloatCloudConnect: FloatLoginBrowserDelegate {
    static let shared = FloatCloudConnect()

    private struct Wait {
        let timer: Timer
        let deadline: Date
    }

    /// Accounts whose `/login` was typed and whose credentials are still awaited, by profile ID.
    private var waits: [String: Wait] = [:]
    /// The claude.ai/code window opened for each account. Kept alive until the owner closes it.
    private var browsers: [String: FloatLoginBrowser] = [:]

    /// Entry point for the pane menu (`pane` set) and the global menu / settings (`pane` nil).
    func start(_ profile: FloatProfile, pane: Ghostty.SurfaceView?) {
        let preferred = FloatClaudeTokenPreference.shared.isPreferred(profile.id)
        let hasLogin = FloatCloudConnectRules.usableLogin(hasLoginCredentials: FloatClaudeLoginCache.shared.refresh(profile),
                                                          tokenPreferred: preferred)
        let refusal = pane.flatMap { FloatControllerTools.liveNudgeRefusal(paneID: $0.id.uuidString) }
        let step = FloatCloudConnectRules.nextStep(hasLoginCredentials: hasLogin,
                                                   paneIdle: refusal == nil && pane != nil,
                                                   loginSent: waits[profile.id] != nil)
        switch step {
        case .openConnectPage:
            cancelWait(profile.id)
            FloatCloudLoginState.shared.markReady(profile)
            FloatCloudLoginRelaunch.shared.start(for: profile)
            openConnectPage(profile)
        case .waitForLogin:
            alert("\(profile.name) 계정의 로그인 창에서 로그인이 끝나면 자동으로 클라우드 페이지가 열려. 아직이면 기다려 줘.")
        case .sendLogin:
            guard let pane else { return }
            let sentAt = Date()
            FloatControllerTools.typeAndSubmit("/login", to: pane)
            FloatEvents.record("pane_cloud_login_sent", paneID: pane.id.uuidString, profile: profile)
            watch(profile, paneID: pane.id.uuidString, sentAt: sentAt)
        case .paneBusy:
            if pane == nil, preferred {
                alert("\(profile.name) 계정은 /login이 실패해서 1년 토큰으로 돌고 있어. 패널의 ⋯ 메뉴에서 'Claude 클라우드 연결'로 다시 로그인해 줘.")
            } else if pane == nil {
                alert("\(profile.name) 계정에 로그인이 없어. 패널의 ⋯ 메뉴에서 'Claude 클라우드 연결'을 눌러 줘.")
            } else {
                alert("\(refusal ?? "패널 상태를 확인 못 했어") — 프롬프트가 비면 다시 눌러 줘.")
            }
        }
    }

    /// Checks the credentials every few seconds. When they appear, the account's claude.ai/code window opens.
    private func watch(_ profile: FloatProfile, paneID: String, sentAt: Date) {
        cancelWait(profile.id)
        let deadline = sentAt.addingTimeInterval(FloatCloudConnectRules.waitLimit)
        let timer = Timer.scheduledTimer(withTimeInterval: FloatCloudConnectRules.pollInterval, repeats: true) { [weak self] _ in
            self?.checkWait(profile, paneID: paneID, sentAt: sentAt, deadline: deadline)
        }
        waits[profile.id] = Wait(timer: timer, deadline: deadline)
    }

    private func checkWait(_ profile: FloatProfile, paneID: String, sentAt: Date, deadline: Date) {
        let preferred = FloatClaudeTokenPreference.shared.isPreferred(profile.id)
        let finished = FloatCloudConnectRules.loginFinished(
            hasLoginCredentials: FloatClaudeLoginCache.shared.refresh(profile),
            tokenPreferred: preferred,
            paneCallbackAt: preferred ? FloatPaneLoginCompletions.shared.callbackAt(paneID: paneID) : nil,
            credentialsUpdatedAt: preferred ? FloatClaudeLoginPolicy.credentialsUpdatedAt(profile) : nil,
            sentAt: sentAt)
        if finished {
            cancelWait(profile.id)
            if preferred {
                // This pane's own /login finished (its callback, then new credentials): back to /login.
                FloatAuthHealthStore.shared.touchLoginMark(profile.id)
                FloatClaudeTokenPreference.shared.clear(profile)
            }
            FloatCloudLoginState.shared.markReady(profile)
            // Panes launched with the stored token would keep 401-ing; restart them onto the /login.
            FloatCloudLoginRelaunch.shared.start(for: profile)
            openConnectPage(profile)
        } else if Date() >= deadline {
            cancelWait(profile.id)
            alert("\(profile.name) 계정 로그인이 아직 안 끝났어. 패널에서 로그인을 마친 뒤 다시 눌러 줘.")
        }
    }

    private func cancelWait(_ profileID: String) {
        waits[profileID]?.timer.invalidate()
        waits[profileID] = nil
    }

    /// The account's own login store, so the claude.ai session is that account's. Only the owner clicks here.
    private func openConnectPage(_ profile: FloatProfile) {
        browsers[profile.id]?.close()
        let browser = FloatLoginBrowser(role: .claude,
                                        title: "Claude 클라우드 · \(profile.name)",
                                        store: FloatLoginStores.store(for: profile))
        browser.delegate = self
        browsers[profile.id] = browser
        FloatEvents.record("cloud_connect_page_opened", paneID: "", profile: profile, fields: ["host": "claude.ai"])
        browser.load(FloatCloudConnectRules.connectURL)
        browser.show()
    }

    private func alert(_ text: String) {
        let box = NSAlert()
        box.messageText = "Claude 클라우드 연결"
        box.informativeText = text
        box.runModal()
    }

    // MARK: FloatLoginBrowserDelegate

    func loginBrowser(_ browser: FloatLoginBrowser, didFinish url: URL?) {}

    func loginBrowserWindowClosed(_ browser: FloatLoginBrowser) {
        browsers = browsers.filter { $0.value !== browser }
    }
}
