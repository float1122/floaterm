import SwiftUI

/// 화면으로 보기: every pane's terminal text, the controller included. Read-only.
struct ScreensView: View {
    @EnvironmentObject private var model: AppModel
    /// Screenshots only (`-OpenPane <id>` with fake data): the pane pushed once at launch.
    @State private var launchPane: String?
    private static var launchPaneShown = false

    var body: some View {
        Group {
            if model.panes.isEmpty {
                ContentUnavailableView("보이는 패널이 없어", systemImage: "rectangle.on.rectangle",
                                       description: Text("맥에 연결되면 모든 세션의 화면이 여기에 나와."))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(sortedPanes) { pane in
                                NavigationLink(value: pane.id) { PaneCard(pane: pane) }
                                    .buttonStyle(.plain)
                                    .id(pane.id)
                            }
                        }
                        .padding([.horizontal, .bottom])
                    }
                    .listTopGap()
                    .tabBarClearance()
                    .onAppear {
                        // Screenshots only (`-ScrollToBottom YES` with fake data): show the last card.
                        if model.fakeData, UserDefaults.standard.bool(forKey: "ScrollToBottom"), let last = sortedPanes.last {
                            DispatchQueue.main.async { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }
            }
        }
        .navigationDestination(for: String.self) { id in PaneDetailView(paneID: id) }
        .navigationDestination(item: $launchPane) { id in PaneDetailView(paneID: id) }
        .onChange(of: model.notificationRoute) { _, route in
            if let route, route.destination == .screens {
                launchPane = route.id
                model.notificationRoute = nil
            }
        }
        .onAppear {
            if let route = model.notificationRoute, route.destination == .screens {
                launchPane = route.id
                model.notificationRoute = nil
                return
            }
            guard model.fakeData, !Self.launchPaneShown, let id = UserDefaults.standard.string(forKey: "OpenPane") else { return }
            Self.launchPaneShown = true
            launchPane = id
        }
    }

    /// The controller first, then by name.
    private var sortedPanes: [RemotePane] {
        model.panes.sorted { ($0.isController ? 0 : 1, $0.displayName) < ($1.isController ? 0 : 1, $1.displayName) }
    }
}

struct PaneCard: View {
    let pane: RemotePane

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(pane.displayName).font(.headline)
                if pane.isController {
                    Text("컨트롤러").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.tint.opacity(0.15), in: Capsule())
                }
                Spacer()
                StateBadge(state: pane.state)
            }
            HStack(spacing: 10) {
                if let profile = pane.profileName { Text(profile) }
                if let left = pane.remaining5h { Text("5시간 남은 \(left)%") }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            TerminalText(text: pane.tail ?? "", lineLimit: AppModel.cardLines)
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct StateBadge: View {
    let state: String

    var body: some View {
        Text(label)
            .font(.caption.bold())
            .padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
    }

    private var label: String {
        switch state {
        case "working": "작업 중"
        case "idle": "대기"
        case "done": "끝남"
        case "permission", "question": "권한 질문"
        case "crashed": "멈춤"
        default: "알 수 없음"
        }
    }

    private var color: Color {
        switch state {
        case "working": .blue
        case "permission", "question", "crashed": .red
        case "done": .green
        default: .secondary
        }
    }
}

extension View {
    /// Extra room after the last row of a scroll list so it clears the floating tab bar. The tab bar's own
    /// height comes from the safe area; this margin only adds breathing room on top of it.
    func tabBarClearance() -> some View {
        contentMargins(.bottom, 24, for: .scrollContent)
    }

    /// The gap under the 「대화하기 | 화면으로 보기」 switch is the switch's own bottom padding (12pt, fixed);
    /// the lists add no top margin of their own, so both start the same distance below it.
    func listTopGap() -> some View {
        contentMargins(.top, 0, for: .scrollContent)
    }
}

/// Monospaced, read-only, selectable terminal text.
struct TerminalText: View {
    let text: String
    var lineLimit: Int?

    var body: some View {
        Text(text.isEmpty ? " " : Self.displayable(text))
            .font(.system(.caption, design: .monospaced))
            .lineLimit(lineLimit)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Color(.systemGray6), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Glyphs Claude Code draws that the iOS monospaced font lacks, swapped for close ones it has.
    static func displayable(_ text: String) -> String {
        text.replacingOccurrences(of: "⏺", with: "●")
    }
}

/// One pane's whole screen, updated live (§7 `pane` topic), with the command bar under it (stage 4).
struct PaneDetailView: View {
    @EnvironmentObject private var model: AppModel
    let paneID: String
    @State private var wrap = true
    @State private var pending: PendingCommand?
    @State private var line = ""

    private var pane: RemotePane? { model.panes.first { $0.id == paneID } }

    var body: some View {
        ScrollView(wrap ? .vertical : [.vertical, .horizontal]) {
            if let text = model.openText, text.pane == paneID {
                VStack(alignment: .leading, spacing: 6) {
                    if text.truncated { Text("앞부분은 잘렸어").font(.caption).foregroundStyle(.secondary) }
                    Text(TerminalText.displayable(text.text))
                        .font(.system(.footnote, design: .monospaced))
                        .fixedSize(horizontal: !wrap, vertical: false)
                        .textSelection(.enabled)
                        .frame(maxWidth: wrap ? .infinity : nil, alignment: .leading)
                }
                .padding()
            } else {
                ProgressView().padding(.top, 40)
            }
        }
        .tabBarClearance()
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            if let pane { CommandBar(pane: pane, pending: $pending, text: $line) }
        }
        .sheet(item: $pending) { item in
            if let pane {
                CommandConfirmSheet(pane: pane, pending: item) {
                    if case .send = item.command { line = "" }
                }
            }
        }
        .navigationTitle(model.panes.first { $0.id == paneID }?.displayName ?? "화면")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button(wrap ? "줄바꿈 끄기" : "줄바꿈 켜기") { wrap.toggle() }
        }
        .onAppear {
            model.open(pane: paneID)
            // Screenshots only (`-ConfirmText …` with fake data): open the confirmation sheet for that line.
            if model.fakeData, let text = UserDefaults.standard.string(forKey: "ConfirmText"), pending == nil {
                pending = PendingCommand(command: .send(text: text, clientID: UUID().uuidString))
            }
        }
        .onDisappear { if model.openPane == paneID { model.open(pane: nil) } }
    }
}
