import AppKit
import SwiftUI

/// One window for everything FloatTerm adds on top of Ghostty.
final class FloatSettingsWindowController: NSWindowController, NSWindowDelegate {
    enum Tab: String, CaseIterable, Identifiable {
        case presets, accounts, altEngine, cloud, terminal, permissions, ownerBot, usage, memory, peers, mobile, apps
        var id: String { rawValue }

        var title: String {
            switch self {
            case .presets: "프리셋"
            case .accounts: "Claude 계정"
            case .altEngine: "대체 엔진"
            case .cloud: "Claude 클라우드"
            case .terminal: "터미널"
            case .permissions: "권한"
            case .ownerBot: "오너 봇"
            case .usage: "Claude 사용량"
            case .memory: "기억"
            case .peers: "다른 플로텀"
            case .mobile: "모바일"
            case .apps: "연결된 앱"
            }
        }

        var symbol: String {
            switch self {
            case .presets: "list.bullet.rectangle"
            case .accounts: "person.2.circle"
            case .altEngine: "arrow.triangle.swap"
            case .cloud: "cloud"
            case .terminal: "terminal"
            case .permissions: "lock.shield"
            case .ownerBot: "paperplane"
            case .usage: "gauge.with.dots.needle.33percent"
            case .memory: "brain"
            case .peers: "point.3.connected.trianglepath.dotted"
            case .mobile: "iphone"
            case .apps: "puzzlepiece.extension"
            }
        }
    }

    private static var shared: FloatSettingsWindowController?

    private let selection = FloatSettingsSelection()

    static func show(_ tab: Tab = .presets) {
        let controller = shared ?? FloatSettingsWindowController()
        shared = controller
        controller.selection.tab = tab
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private init() {
        let window = FloatEditingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 660),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.title = "Floaterm 설정"
        window.isReleasedWhenClosed = false
        // Renamed from "FloatTermSettings" so the new default size applies once.
        window.setFrameAutosaveName("FloatTermSettings2")
        window.contentMinSize = NSSize(width: 860, height: 560)
        window.center()
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: FloatSettingsRoot(selection: selection))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

final class FloatSettingsSelection: ObservableObject {
    @Published var tab: FloatSettingsWindowController.Tab = .presets
}

private struct FloatSettingsRoot: View {
    @ObservedObject var selection: FloatSettingsSelection

    var body: some View {
        // A sidebar instead of TabView: seven tabs overflow or collapse to icons.
        HStack(spacing: 0) {
            List(FloatSettingsWindowController.Tab.allCases, selection: $selection.tab) { tab in
                Label(tab.title, systemImage: tab.symbol)
                    .tag(tab)
            }
            .listStyle(.sidebar)
            .frame(width: 180)

            Divider()

            content(for: selection.tab)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(8)
        }
        .frame(minWidth: 860, minHeight: 560)
    }

    @ViewBuilder
    private func content(for tab: FloatSettingsWindowController.Tab) -> some View {
        switch tab {
        case .presets: FloatPresetManagerView()
        case .accounts: FloatAccountsView()
        case .altEngine: FloatAltEngineSettingsView()
        case .cloud: FloatCloudView()
        case .terminal: FloatTerminalSettingsView()
        case .permissions: FloatPermissionsView()
        case .ownerBot: FloatOwnerBotSettingsView()
        case .usage: FloatUsageSettingsView()
        case .memory: FloatMemorySettingsView()
        case .peers: FloatPeerSettingsView()
        case .mobile: FloatMobileSettingsView()
        case .apps: FloatAPIAppsSettingsView()
        }
    }
}

struct FloatTerminalSettingsView: View {
    @ObservedObject private var store: FloatSettingsStore = .shared
    @State private var draft: FloatSettings = FloatSettingsStore.shared.settings
    @State private var errorMessage: String?
    @State private var fontApplyWork: DispatchWorkItem?
    /// Raw text of the exclude field; parsed into `draft` on each edit so commas survive typing.
    @State private var excludeText: String = FloatSettingsStore.shared.settings.autoCompactExclude.joined(separator: ", ")

    private static let fontDebounce: TimeInterval = 0.3
    private static let ghosttyDefaultFontSize = 13

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("글자 크기")
                    Spacer()
                    Text(draft.fontSize.map { "\($0)pt" } ?? "기본 (\(Self.ghosttyDefaultFontSize)pt)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Stepper("", value: fontSizeBinding, in: FloatSettings.fontSizeRange)
                        .labelsHidden()
                    Button("기본") { draft.fontSize = nil }
                        .controlSize(.small)
                        .disabled(draft.fontSize == nil)
                }
                Picker("영문 글꼴", selection: $draft.fontFamily) {
                    Text("기본").tag(String?.none)
                    ForEach(FloatFontCatalog.monospaced, id: \.self) { Text($0).tag(Optional($0)) }
                }
                Picker("한글 글꼴", selection: $draft.hangulFontFamily) {
                    Text("사용 안 함 (Ghostty 설정 따름)").tag("")
                    ForEach(hangulOptions, id: \.self) { Text($0).tag($0) }
                }
            } header: {
                Text("글꼴")
            } footer: {
                Text("바로 적용돼 (스크롤백 한도만 새 패널부터).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .onChange(of: draft.fontSize) { _ in scheduleFontApply() }
            .onChange(of: draft.fontFamily) { _ in scheduleFontApply() }
            .onChange(of: draft.hangulFontFamily) { _ in scheduleFontApply() }

            Section {
                Stepper(value: $draft.scrollbackLines, in: FloatSettings.lineRange, step: 1_000) {
                    HStack {
                        Text("스크롤백 최대 줄 수")
                        Spacer()
                        TextField("", value: $draft.scrollbackLines, format: .number)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 100)
                    }
                }
                Stepper(value: $draft.scrollbackMegabytes, in: FloatSettings.megabyteRange, step: 5) {
                    HStack {
                        Text("스크롤백 최대 용량 (MB, 패널당)")
                        Spacer()
                        TextField("", value: $draft.scrollbackMegabytes, format: .number)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 100)
                    }
                }
            } header: {
                Text("출력 보관량")
            } footer: {
                Text("둘 중 먼저 닿는 쪽에서 오래된 출력부터 버려. 0 = 제한 없음(렉·메모리 주의). 새로 여는 패널부터 적용돼.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("표시") {
                Toggle("패널 상단에 이름·폴더·Claude 컨텍스트 표시", isOn: $draft.showPaneHeader)
            }

            Section {
                Toggle("컨텍스트가 높은 유휴 Claude 자동 컴팩트", isOn: $draft.autoCompact)
                Stepper(value: $draft.autoCompactThreshold, in: FloatAutoCompactRules.thresholdRange) {
                    HStack {
                        Text("기준 컨텍스트 사용률")
                        Spacer()
                        Text("\(draft.autoCompactThreshold)%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!draft.autoCompact)
                TextField("제외할 패널 (쉼표로 구분: 세션 이름, UUID 앞 4자 이상, controller)", text: $excludeText)
                    .disabled(!draft.autoCompact)
                    .onChange(of: excludeText) { text in
                        draft.autoCompactExclude = FloatSettings.safeExcludeEntries(text.split(separator: ",").map(String.init))
                    }
            } header: {
                Text("자동 컴팩트")
            } footer: {
                Text("2분 넘게 유휴인 패널에서 인계 메모를 먼저 남기게 하고 /compact 를 보내. 하루에 패널당 최대 2번. 작업 중·서브에이전트가 있으면 건너뛰어.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("그 외 설정") {
                Text("테마·단축키 등은 Ghostty 설정 파일 그대로 써 (메뉴: Floaterm ▸ 설정…).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red).font(.caption)
            }

            HStack {
                Button("기본값") {
                    draft = .defaults
                    excludeText = FloatSettings.defaults.autoCompactExclude.joined(separator: ", ")
                }
                Spacer()
                Button("적용") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft == store.settings)
            }
        }
        .formStyle(.grouped)
    }

    private var fontSizeBinding: Binding<Int> {
        Binding(get: { draft.fontSize ?? Self.ghosttyDefaultFontSize }, set: { draft.fontSize = $0 })
    }

    /// Installed Hangul fonts, plus the saved one even if it is not listed.
    private var hangulOptions: [String] {
        var options = FloatFontCatalog.hangul
        let saved = draft.hangulFontFamily
        if !saved.isEmpty, !options.contains(saved) { options.insert(saved, at: 0) }
        return options
    }

    /// Font changes apply live: debounced, saved and reloaded without the 적용 button.
    private func scheduleFontApply() {
        fontApplyWork?.cancel()
        let work = DispatchWorkItem { applyFonts() }
        fontApplyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.fontDebounce, execute: work)
    }

    private func applyFonts() {
        var next = store.settings
        next.fontSize = draft.fontSize
        next.fontFamily = draft.fontFamily
        next.hangulFontFamily = draft.hangulFontFamily
        guard next != store.settings else { return }
        do {
            try store.save(next.clamped())
            errorMessage = nil
        } catch {
            errorMessage = "저장 실패: \(error.localizedDescription)"
        }
    }

    private func apply() {
        draft = draft.clamped()
        do {
            try store.save(draft)
            errorMessage = nil
        } catch {
            errorMessage = "저장 실패: \(error.localizedDescription)"
        }
    }
}

struct FloatUsageSettingsView: View {
    @ObservedObject private var monitor: FloatUsageMonitor = .shared
    @ObservedObject private var limits: FloatLimitStore = .shared
    @State private var installed = FloatClaudeBridge.isInstalled
    @State private var errorMessage: String?
    @State private var mcpStatus: String?

    var body: some View {
        Form {
            ForEach(Array(monitor.allAccountRows().enumerated()), id: \.offset) { _, row in
                Section(row.title) {
                    if row.authFailing {
                        Text("재로그인 필요 — 로그인이 만료됐어. 계정 탭에서 다시 로그인해.")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.red)
                    }
                    if let quota = row.quota {
                        FloatUsageRow(title: "5시간 한도", window: quota.fiveHour)
                        FloatUsageRow(title: "주간 한도", window: quota.sevenDay)
                        Text(quota.isSaved
                             ? "마지막 저장: \(quota.updatedAt.formatted(date: .abbreviated, time: .standard)) (지금은 연결 안 됨)"
                             : "마지막 갱신: \(quota.updatedAt.formatted(date: .abbreviated, time: .standard))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(installed
                             ? "아직 데이터 없음 — 이 계정으로 Claude에게 메시지를 한 번 보내면 나와."
                             : "연동이 꺼져 있어 (아래 토글).")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Toggle("Claude Code 연동 (사용량·상태등·알림·패널 브라우저 도구)", isOn: Binding(get: { installed }, set: setInstalled))
            } footer: {
                Text("켜면 ~/.claude/settings.json 에 Floaterm 브릿지(statusLine + 상태 hooks)를 등록해. 사용량·컨텍스트 표시, 패널 상태등(🟢 작업 중 · 🟡 질문 · 꺼짐 = 완료), 완료/질문 알림이 여기서 나와. 기존 statusLine·hooks 는 그대로 두고 이어서 실행해 (처음 원본은 settings.json.floatterm.bak). 토큰·키체인은 건드리지 않아. 이미 실행 중인 Claude 는 재시작해야 반영돼. 프로젝트 .claude/settings.json 에 statusLine 이 따로 있으면 그 프로젝트에선 사용량이 안 잡혀.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let mcpStatus {
                Text(mcpStatus).font(.caption).foregroundStyle(.secondary)
            }
            if installed {
                Button("브라우저 도구 다시 등록 (앱 위치를 옮겼을 때)") {
                    mcpStatus = "등록 중…"
                    FloatMCPRegistration.register { mcpStatus = $0 }
                }
                .controlSize(.small)
                Button(FloatOnboarding.disconnectTitle, action: disconnect)
                    .controlSize(.small)
                Text("연결 해제: 상태 hooks·기억 hooks·브라우저 도구(MCP)를 빼. 프리셋·폴더·기억 DB는 지우지 않아 (남는 경로를 아래에 보여 줘).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red).font(.caption)
            }
        }
        .formStyle(.grouped)
        .onAppear { installed = FloatClaudeBridge.isInstalled }
    }

    /// Undoes 「Claude Code 연결」: bridge + memory hooks + MCP. Lists what is kept; deletes nothing.
    private func disconnect() {
        mcpStatus = "연결 해제 중…"
        FloatOnboardingConnector(.live).disconnect { report in
            installed = FloatClaudeBridge.isInstalled
            FloatStatusItem.shared.refresh()
            if let failure = report.failure {
                errorMessage = [failure.message, report.detail].compactMap { $0 }.joined(separator: "\n")
                mcpStatus = nil
                return
            }
            errorMessage = nil
            var lines = ["연결 해제했어."]
            if case .failed(let text) = report.outcomes[.mcp] { lines.append(text) }
            if !report.kept.isEmpty { lines.append("남겨 둔 것 (필요 없으면 직접 지워): " + report.kept.joined(separator: ", ")) }
            mcpStatus = lines.joined(separator: "\n")
        }
    }

    private func setInstalled(_ on: Bool) {
        do {
            if on { try FloatClaudeBridge.install() } else { try FloatClaudeBridge.uninstall() }
            installed = FloatClaudeBridge.isInstalled
            errorMessage = nil
            FloatStatusItem.shared.refresh()
            mcpStatus = "브라우저 도구(MCP) \(on ? "등록" : "해제") 중…"
            let report: (String) -> Void = { mcpStatus = $0 }
            if on { FloatMCPRegistration.register(completion: report) } else { FloatMCPRegistration.unregister(completion: report) }
        } catch {
            errorMessage = error.localizedDescription
            installed = FloatClaudeBridge.isInstalled
        }
    }
}

private struct FloatUsageRow: View {
    let title: String
    let window: FloatRateWindow?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                if let window {
                    // Settings show usage like Claude does; pane headers keep the battery (remaining).
                    Text("\(FloatUsageStyle.used(window))% 사용")
                        .monospacedDigit()
                        .foregroundStyle(FloatUsageStyle.color(remaining: FloatUsageStyle.remaining(window)))
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            if let window {
                ProgressView(value: Double(FloatUsageStyle.used(window)), total: 100)
                    .tint(FloatUsageStyle.color(remaining: FloatUsageStyle.remaining(window)))
                if let reset = window.resetsAt {
                    Text("리셋: \(reset.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

enum FloatUsageStyle {
    static let warnThreshold = 70.0
    static let dangerThreshold = 90.0
    static let lowRemaining = 30
    static let criticalRemaining = 10

    /// Remaining share of a rate window, 0...100.
    static func remaining(_ window: FloatRateWindow) -> Int {
        max(0, min(100, Int((100 - window.usedPercentage).rounded())))
    }

    /// Used share of a rate window, 0...100 (complement of `remaining`).
    static func used(_ window: FloatRateWindow) -> Int {
        100 - remaining(window)
    }

    static func color(remaining: Int) -> Color {
        if remaining <= criticalRemaining { return .red }
        if remaining <= lowRemaining { return .orange }
        return .green
    }

    static func nsColor(remaining: Int) -> NSColor {
        if remaining <= criticalRemaining { return .systemRed }
        if remaining <= lowRemaining { return .systemOrange }
        return .labelColor
    }

    /// Context usage (used share) for the pane header.
    static func color(for used: Double) -> Color {
        if used >= dangerThreshold { return .red }
        if used >= warnThreshold { return .orange }
        return .green
    }
}

extension FloatUsageStyle {
    /// Battery level for the pane header: the lower of the 5h and 7d remaining,
    /// honoring reset times. nil when no window is known.
    static func batteryLevel(fiveHour: FloatRateWindow?, sevenDay: FloatRateWindow?, now: Date = Date()) -> Int? {
        [fiveHour, sevenDay]
            .compactMap { $0?.effective(at: now) }
            .map { remaining($0) }
            .min()
    }

    /// At or below this the battery turns red, like a low phone battery.
    static let lowBatteryLevel = 20

    /// Tooltip, e.g. "5시간 62% · 주간 81% · 리셋 15:00". The reset time is the
    /// one of the window that limits us (lowest remaining).
    static func limitSummary(fiveHour: FloatRateWindow?, sevenDay: FloatRateWindow?, now: Date = Date()) -> String {
        let five = fiveHour?.effective(at: now)
        let week = sevenDay?.effective(at: now)
        let fiveText = five.map { "5시간 \(remaining($0))%" } ?? "5시간 –"
        let weekText = week.map { "주간 \(remaining($0))%" } ?? "주간 –"
        var parts = [fiveText, weekText]
        let binding = [five, week].compactMap { $0 }.min { remaining($0) < remaining($1) }
        if let reset = binding?.resetsAt, reset > now {
            parts.append("리셋 " + reset.formatted(.dateTime.hour().minute()))
        }
        return parts.joined(separator: " · ")
    }
}

enum FloatUsageLabels {
    static func accountTitle(configDirectory: String) -> String {
        let store = FloatProfileStore.shared
        let profile = store.profile(configDirectory: configDirectory)
        let email = store.accounts[profile.id]?.email
        return [profile.name, email].compactMap { $0 }.joined(separator: " — ")
    }
}

/// Claude logins: one per profile. Each profile keeps its own login; settings,
/// hooks, plugins and session history are shared with ~/.claude.
struct FloatAccountsView: View {
    @ObservedObject private var store: FloatProfileStore = .shared
    @ObservedObject private var authHealth: FloatAuthHealthStore = .shared
    @ObservedObject private var tokenPreference: FloatClaudeTokenPreference = .shared
    @State private var newName = ""

    var body: some View {
        Form {
            Section {
                ForEach(store.all) { profile in
                    let expired = authHealth.isFailing(profileID: profile.id)
                    HStack(spacing: 10) {
                        Image(systemName: profile.isDefault ? "person.crop.circle.fill" : "person.crop.circle")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(profile.name).font(.body.weight(.medium))
                                if profile.id == store.designated.id {
                                    Text("기본")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                                }
                                if store.sameAccountIDs(as: profile).count > 1 {
                                    Text("같은 계정")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.secondary.opacity(0.2)))
                                }
                            }
                            if expired {
                                Text("재로그인 필요 — 로그인이 만료됐어")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.red)
                            } else {
                                Text(store.accounts[profile.id]?.email ?? "로그인 안 됨")
                                    .font(.caption)
                                    .foregroundStyle(store.accounts[profile.id] == nil ? .orange : .secondary)
                            }
                            if let changedEmail = store.loginChanges[profile.id] {
                                Text("이 프로필에 다른 계정이 로그인돼 있어 (\(changedEmail))")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                        Spacer()
                        if let changedEmail = store.loginChanges[profile.id] {
                            if profile.isDefault {
                                Button("확인") { store.acknowledgeLogin(profile) }
                            } else {
                                Button("이름을 \(FloatLoginChange.suggestedName(for: changedEmail))로 바꾸기") { store.renameToLogin(profile) }
                            }
                        }
                        if profile.id != store.designated.id {
                            Button("기본으로") { store.setDesignated(profile) }
                        }
                        if expired {
                            Button("재로그인") { FloatAccountSwitcher.login(profile) }
                        }
                        Menu {
                            Button("토큰 붙여넣기") { FloatTokenPasteSheet.present(for: profile) }
                            Toggle("일반 로그인 우선 (클라우드 기능용)", isOn: Binding(
                                get: { tokenPreference.loginFirst.contains(profile.id) },
                                set: { tokenPreference.setLoginFirst(profile, $0) }))
                            Button("클라우드 로그인 (/login)") { FloatAccountSwitcher.login(profile) }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("이미 가진 setup-token을 이 프로필에 저장")
                        if store.accounts[profile.id] == nil {
                            if !expired { Button("로그인") { FloatAccountSwitcher.login(profile) } }
                        } else {
                            Button("로그아웃") { FloatAccountSwitcher.logout(profile) }
                        }
                        if !profile.isDefault {
                            Button(role: .destructive) { store.remove(profile) } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .help("Floaterm 목록에서 제거 (로그인은 키체인에 남아 — 먼저 로그아웃 권장)")
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("계정")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("패널마다 다른 계정을 쓸 수 있어. 프리셋에서 계정을 고르거나, 패널 ⋯ 메뉴 ▸ Claude 계정 전환으로 같은 대화를 다른 계정으로 이어서 열어 (한도 걸렸을 때 유용). 로그인은 새 탭에서 `claude auth login` 으로 진행돼.")
                    Text(FloatClaudeToken.tradeoffNote)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Section("계정 추가") {
                HStack {
                    TextField("이름 (예: 회사, 개인2)", text: $newName)
                    Button("추가 후 로그인") {
                        let profile = store.add(name: newName)
                        newName = ""
                        FloatAccountSwitcher.login(profile)
                    }
                    .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { store.refreshAccounts() }
    }
}
