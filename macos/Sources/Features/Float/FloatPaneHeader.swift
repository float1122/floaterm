import AppKit
import SwiftUI

/// Slim header on top of each pane: preset name, folder, and the Claude
/// session's context usage. The whole header is a drag handle for docking.
struct FloatPaneHeader: View {
    @ObservedObject var surfaceView: Ghostty.SurfaceView
    @ObservedObject private var usage: FloatUsageMonitor = .shared
    @ObservedObject private var profiles: FloatProfileStore = .shared
    @ObservedObject private var authHealth: FloatAuthHealthStore = .shared
    @ObservedObject private var limits: FloatLimitStore = .shared
    @ObservedObject private var cloudLogin: FloatCloudLoginState = .shared
    @ObservedObject private var tokenPreference: FloatClaudeTokenPreference = .shared
    @ObservedObject private var browserSlot: FloatBrowserSlot

    init(surfaceView: Ghostty.SurfaceView) {
        self._surfaceView = ObservedObject(wrappedValue: surfaceView)
        self._browserSlot = ObservedObject(wrappedValue: FloatBrowserStore.shared.slot(for: surfaceView.id.uuidString))
    }

    @State private var isDragging = false
    @State private var isHovering = false

    static let height: CGFloat = 22
    private static let buttonsWidth: CGFloat = 54
    /// Room for the "재로그인 필요" button in the info row's trailing padding.
    private static let expiredWidth: CGFloat = 84

    var body: some View {
        ZStack {
            // Drag area stops short of the buttons so they get their own cursor.
            Ghostty.SurfaceDragSource(
                surfaceView: surfaceView,
                isDragging: $isDragging,
                isHovering: $isHovering)
                .padding(.trailing, Self.buttonsWidth)

            HStack(spacing: 6) {
                FloatStatusLight(phase: lightPhase, loginExpired: expiredProfile != nil)
                Text(primaryTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                if let folder {
                    Text(folder)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer(minLength: 8)
                if let account {
                    Text(account)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help("이 패널의 Claude 계정")
                }
                if longLivedTokenShown {
                    Text("1년 토큰")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help("이 계정은 1년 토큰이 저장돼 있어서 /login이 실패해도 토큰으로 이어서 돌아. 재로그인은 필요 없어.")
                }
                if cloudLoginNeeded {
                    let badge = FloatCloudConnectRules.badge(tokenPreferred: tokenPreferred)
                    Text(badge.label)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .help(badge.help)
                }
                if let quota {
                    FloatBatteryMeter(
                        level: FloatUsageStyle.batteryLevel(fiveHour: quota.fiveHour, sevenDay: quota.sevenDay),
                        tooltip: quotaTooltip(quota))
                }
                if let claude {
                    claudeBadge(claude)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, Self.buttonsWidth + (expiredProfile == nil ? 0 : Self.expiredWidth))
            .allowsHitTesting(false)

            HStack(spacing: 2) {
                Spacer()
                if let expired = expiredProfile {
                    // Outside the non-hit-testable info row, so it stays clickable.
                    Button { FloatAccountSwitcher.login(expired) } label: {
                        Text("재로그인 필요")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.red)
                            .padding(.horizontal, 4)
                            .frame(height: Self.height)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .floatPointingHandCursor()
                    .help("\(expired.name) 로그인이 만료됐어 — 클릭하면 로그인 창이 열려")
                }
                Button { FloatBrowserStore.shared.toggle(for: surfaceView) } label: {
                    Image(systemName: browserVisible ? "globe.americas.fill" : "globe")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 22, height: Self.height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .floatPointingHandCursor()
                .foregroundStyle(browserVisible ? Color.accentColor : .secondary)
                .help(browserVisible ? "브라우저 숨기기" : "이 패널의 브라우저 열기")
                Button(action: showMenu) {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 22, height: Self.height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .floatPointingHandCursor()
                .foregroundStyle(.secondary)
                .help("분할·프리셋·창 합치기·설정")
            }
            .padding(.trailing, 4)
        }
        .frame(height: Self.height)
        .background(isHovering ? Color.primary.opacity(0.08) : Color.primary.opacity(0.04))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
        }
        .help("드래그해서 다른 패널 옆·아래로 옮기기")
    }

    private var browserVisible: Bool {
        browserSlot.isVisible && browserSlot.model != nil
    }

    private func showMenu() {
        let menu = FloatMenu.shared.paneMenu(for: surfaceView)
        if let event = NSApp.currentEvent {
            NSMenu.popUpContextMenu(menu, with: event, for: surfaceView)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    private var primaryTitle: String {
        if let name = surfaceView.floatLaunch?.presetName, !name.isEmpty {
            return name
        }
        return surfaceView.title.isEmpty ? "터미널" : surfaceView.title
    }

    private var folder: String? {
        guard let pwd = surfaceView.pwd, !pwd.isEmpty else { return nil }
        let home = NSHomeDirectory()
        let short = pwd.hasPrefix(home) ? "~" + pwd.dropFirst(home.count) : pwd
        // Shells often set the title to the folder; don't show it twice.
        return short == primaryTitle ? nil : short
    }

    /// Hook state first; without the bridge fall back to the terminal's
    /// progress report (OSC 9;4), which Claude Code emits while working.
    private var lightPhase: FloatPaneState.Phase? {
        if let state = usage.states[surfaceView.id.uuidString] { return state.phase }
        if let report = surfaceView.progressReport, report.state != .remove { return .running }
        return nil
    }

    /// The login this pane's Claude uses, when it is known.
    private var paneProfile: FloatProfile? {
        if let claude {
            return profiles.profile(configDirectory: claude.configDirectory)
        }
        if let launch = surfaceView.floatLaunch, launch.profileID != nil || launch.command.contains("claude") {
            return profiles.profile(id: launch.profileID)
        }
        return nil
    }

    /// The pane's login when it needs /login again.
    private var expiredProfile: FloatProfile? {
        guard let profile = paneProfile, authHealth.isFailing(profileID: profile.id) else { return nil }
        return profile
    }

    /// "1년 토큰" in place of "재로그인 필요". Left out when the cloud badge already says it (token preferred).
    private var longLivedTokenShown: Bool {
        guard let profile = paneProfile, !(cloudLoginNeeded && tokenPreferred) else { return false }
        return authHealth.showsLongLivedToken(profileID: profile.id,
                                              paneCarriesToken: surfaceView.floatLaunch?.carriesToken == true)
    }

    /// "profile · email" for the login this pane's Claude uses.
    private var account: String? {
        guard let profile = paneProfile else { return nil }
        let email = profiles.accounts[profile.id]?.email ?? "로그인 안 됨"
        return profile.isDefault ? email : "\(profile.name) · \(email)"
    }

    private var claude: FloatClaudeStatus? {
        usage.byPane[surfaceView.id.uuidString]
    }

    /// The account of this pane has no /login credentials, so cloud features are off.
    private var cloudLoginNeeded: Bool {
        cloudLogin.needsLogin(paneID: surfaceView.id.uuidString, launchProfileID: surfaceView.floatLaunch?.profileID)
    }

    /// The account's /login failed (401), so it runs on the stored token until a fresh login.
    private var tokenPreferred: Bool {
        guard let profile = paneProfile else { return false }
        return tokenPreference.isPreferred(profile.id)
    }

    /// Battery source: this pane's live limits, else the login's live limits, else the saved ones.
    private var quota: FloatQuota? {
        guard let profile = paneProfile else { return nil }
        let paneLive = claude.flatMap { $0.fiveHour != nil || $0.sevenDay != nil ? $0 : nil }
        return profiles.quota(for: profile, paneLive: paneLive)
    }

    private func quotaTooltip(_ quota: FloatQuota) -> String {
        let summary = FloatUsageStyle.limitSummary(fiveHour: quota.fiveHour, sevenDay: quota.sevenDay)
        guard quota.isSaved else { return summary }
        return "\(summary) · 마지막 저장 \(quota.updatedAt.formatted(date: .abbreviated, time: .shortened))"
    }

    @ViewBuilder
    private func claudeBadge(_ status: FloatClaudeStatus) -> some View {
        HStack(spacing: 4) {
            if let model = status.modelName {
                Text(model).foregroundStyle(.secondary)
            }
            if let context = status.contextUsedPercentage {
                Text("ctx \(Int(context.rounded()))%")
                    .foregroundStyle(FloatUsageStyle.color(for: context))
            }
        }
        .font(.system(size: 10, weight: .medium).monospacedDigit())
        .lineLimit(1)
    }
}

/// Remaining limit as a small battery: fill = remaining %, red when low.
/// nil level (unknown) is an empty gray battery with "–".
struct FloatBatteryMeter: View {
    let level: Int?
    let tooltip: String

    private static let innerWidth: CGFloat = 12

    var body: some View {
        let low = level.map { $0 <= FloatUsageStyle.lowBatteryLevel } ?? false
        let tint: Color = low ? .red : .secondary
        HStack(spacing: 3) {
            HStack(spacing: 1) {
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .strokeBorder(tint.opacity(0.8), lineWidth: 1)
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(tint)
                        .frame(width: Self.innerWidth * fraction, height: 4)
                        .padding(.leading, 2)
                }
                .frame(width: 16, height: 8)
                RoundedRectangle(cornerRadius: 0.5)
                    .fill(tint.opacity(0.8))
                    .frame(width: 1.5, height: 3.5)
            }
            Text(level.map { "\($0)%" } ?? "–")
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(tint)
        }
        .help(tooltip)
    }

    private var fraction: CGFloat {
        CGFloat(level ?? 0) / 100
    }
}

/// Green = working, yellow = waiting on you, red = login expired, off = done/idle.
struct FloatStatusLight: View {
    let phase: FloatPaneState.Phase?
    var loginExpired = false

    var body: some View {
        Circle()
            .fill(tint ?? .clear)
            .overlay(Circle().strokeBorder(Color.primary.opacity(tint == nil ? 0.35 : 0), lineWidth: 1))
            .shadow(color: (tint ?? .clear).opacity(0.8), radius: tint == nil ? 0 : 3)
            .frame(width: 8, height: 8)
            .help(help)
    }

    /// nil = off.
    private var tint: Color? {
        if loginExpired { return .red }
        switch phase {
        case .running: return .green
        case .question: return .yellow
        default: return nil
        }
    }

    private var help: String {
        if loginExpired { return "로그인 만료 — 재로그인 필요" }
        switch phase {
        case .running: return "Claude 작업 중"
        case .question: return "Claude가 답을 기다리는 중"
        case .done: return "완료"
        case .stopFailed: return "응답 중 오류로 멈춤"
        case .crashed: return "Claude가 비정상 종료됨"
        case .idle, .off, nil: return "대기"
        }
    }
}

extension View {
    /// Pointing-hand cursor while hovering a clickable control.
    func floatPointingHandCursor() -> some View {
        onHover { inside in
            if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }
}
