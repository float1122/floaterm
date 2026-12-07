import AppKit
import Combine
import SwiftUI

/// "Claude 클라우드": cloud sessions per Claude account. The connect flow itself lives in
/// FloatCloudConnect. This enum keeps the login-file helpers and the connect script (not used by the menus now).
enum FloatCloud {
    static var githubDirectory: URL { FloatPaths.supportDirectory.appendingPathComponent("github", isDirectory: true) }

    static func githubLoginFile(for profile: FloatProfile) -> URL {
        githubDirectory.appendingPathComponent("\(profile.id).txt")
    }

    /// GitHub login recorded the last time this account was connected.
    static func githubLogin(for profile: FloatProfile) -> String? {
        guard let text = try? String(contentsOf: githubLoginFile(for: profile), encoding: .utf8) else { return nil }
        let login = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return login.isEmpty ? nil : login
    }

    /// The page `/install-github-app` opens; going there directly needs no Claude session.
    static let appInstallURL = "https://github.com/apps/claude/installations/new"

    /// Opens the Claude GitHub App install page in the system browser, then a small
    /// window asks whether the install finished.
    static func connectGitHub(_ profile: FloatProfile) {
        try? FileManager.default.createDirectory(at: githubDirectory, withIntermediateDirectories: true)
        let script = connectScript(profileName: profile.name, loginFile: githubLoginFile(for: profile))
        FloatAccountSwitcher.runInOwnWindow(script, profile: profile)
    }

    /// zsh script for the connect flow. The login file is only written after the
    /// user confirms the app install finished. It is removed at the start, so an
    /// aborted run never leaves a stale "connected".
    static func connectScript(profileName: String, loginFile: URL) -> String {
        let out = FloatClaudeBridge.shellQuoted(loginFile.path)
        let url = FloatClaudeBridge.shellQuoted(appInstallURL)
        // Profile names are user text; quote them so an apostrophe can't break or extend the script.
        let name = FloatClaudeBridge.shellQuoted(profileName)
        return """
        floatmain() {
        rm -f \(out)
        echo '── Claude 클라우드 · GitHub 연결: '\(name)' ──'; echo
        echo '① 브라우저에서 Claude GitHub 앱 설치 페이지를 열게. 계정(개인/회사)과 저장소를 골라서 설치해줘.'
        /usr/bin/open \(url)
        echo
        echo '② 설치 끝났어? [y/N]'; read -k1 setupDone; echo
        if [ "$setupDone" = y ] || [ "$setupDone" = Y ]; then
          LOGIN=$(gh api user -q .login 2>/dev/null); [ -n "$LOGIN" ] || LOGIN='앱 설치됨'
          printf '%s' "$LOGIN" > \(out) && echo '연결됨으로 기록했어.'
        else
          rm -f \(out); echo 'GitHub 연결 안 됨으로 둘게. 다시 연결하려면 "GitHub 연결"을 눌러줘.'
        fi
        }
        floatmain
        """
    }

    static func openCloudSessions() {
        NSWorkspace.shared.open(URL(string: "https://claude.ai/code")!)
    }

    static func openConnectors() {
        NSWorkspace.shared.open(URL(string: "https://claude.ai/customize/connectors")!)
    }
}

/// Settings tab listing every account with its GitHub connection.
struct FloatCloudView: View {
    @ObservedObject private var store: FloatProfileStore = .shared
    @State private var refreshTick = 0

    private let refreshTimer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                ForEach(store.all) { profile in
                    HStack(spacing: 10) {
                        Image(systemName: "cloud").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name).font(.body.weight(.medium))
                            Text(store.accounts[profile.id]?.email ?? "Claude 로그인 안 됨")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            githubLabel(profile)
                        }
                        Spacer()
                        Button("Claude 클라우드 연결") {
                            FloatCloudConnect.shared.start(profile, pane: nil)
                        }
                        .disabled(store.accounts[profile.id] == nil)
                    }
                    .padding(.vertical, 2)
                    .id("\(profile.id)-\(refreshTick)")
                }
            } header: {
                Text("계정별 Claude 클라우드 연결 (클라우드 세션용)")
            } footer: {
                Text("로그인이 없으면 패널에서 /login을 보내고, 로그인이 끝나면 그 계정의 claude.ai/code 창을 열어. GitHub 허용만 직접 눌러주면 돼. 패널 ⋯ 메뉴의 Claude 클라우드 연결도 같은 흐름이야.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("바로가기") {
                HStack {
                    Button("클라우드 세션 열기 (claude.ai/code)") { FloatCloud.openCloudSessions() }
                    Button("연결 관리 (claude.ai)") { FloatCloud.openConnectors() }
                }
                Text("기본 브라우저에서 열려. 브라우저에 로그인된 claude.ai 계정 기준이야.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onReceive(refreshTimer) { _ in
            refreshTick += 1
            store.refreshAccounts()
        }
    }

    @ViewBuilder
    private func githubLabel(_ profile: FloatProfile) -> some View {
        if let login = FloatCloud.githubLogin(for: profile) {
            Label("GitHub: \(login) (내가 확인함)", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        } else {
            Text("GitHub 연결 안 됨 (확인 필요)").font(.caption).foregroundStyle(.orange)
        }
    }
}

/// Top-level "Claude 클라우드" menu bar menu.
final class FloatCloudMenu: NSObject, NSMenuDelegate {
    static let shared = FloatCloudMenu()

    private let rootMenu = NSMenu(title: "Claude 클라우드")

    func install() {
        guard let mainMenu = NSApp.mainMenu else { return }
        rootMenu.delegate = self
        let item = NSMenuItem(title: "Claude 클라우드", action: nil, keyEquivalent: "")
        item.submenu = rootMenu
        let windowIndex = mainMenu.items.firstIndex { $0.submenu == NSApp.windowsMenu } ?? mainMenu.items.count
        mainMenu.insertItem(item, at: windowIndex)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let store = FloatProfileStore.shared
        for profile in store.all {
            let email = store.accounts[profile.id]?.email ?? "로그인 안 됨"
            let github = FloatCloud.githubLogin(for: profile).map { " · GitHub \($0)" } ?? ""
            let item = NSMenuItem(title: "\(profile.name) — \(email)\(github)", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            let connect = NSMenuItem(title: "Claude 클라우드 연결…", action: #selector(connect(_:)), keyEquivalent: "")
            connect.target = self
            connect.representedObject = profile
            connect.isEnabled = store.accounts[profile.id] != nil
            submenu.addItem(connect)
            item.submenu = submenu
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(action("클라우드 세션 열기 (claude.ai/code)", #selector(openSessions)))
        menu.addItem(action("연결 관리 (claude.ai)", #selector(openConnectors)))
        menu.addItem(action("Claude 클라우드 설정…", #selector(openSettings)))
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func connect(_ sender: NSMenuItem) {
        guard let profile = sender.representedObject as? FloatProfile else { return }
        FloatCloudConnect.shared.start(profile, pane: nil)
    }

    @objc private func openSessions() { FloatCloud.openCloudSessions() }
    @objc private func openConnectors() { FloatCloud.openConnectors() }
    @objc private func openSettings() { FloatSettingsWindowController.show(.cloud) }
}
