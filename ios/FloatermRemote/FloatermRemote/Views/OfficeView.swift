import SwiftUI
import WebKit

/// An action from the 3D office page waiting for the owner's confirmation, described from the app's own office data.
struct OfficeConfirmRequest: Identifiable {
    let id = UUID()
    let model: OfficeConfirmModel
}

/// Owns the bridge for one opening of the office view and turns its confirm step into a sheet.
@MainActor
final class OfficeCoordinator: ObservableObject {
    @Published private(set) var pending: OfficeConfirmRequest?
    @Published private(set) var state: OfficePageState = .loading
    @Published private(set) var bridge: OfficeBridgeHandler?
    @Published var notice: String?
    private(set) var pageID = UUID()
    /// Project progress from the last office the page fetched; drawn natively above the page.
    @Published var progress = OfficeProgress.empty
    /// The last office fetch answered `not_connected`: no collector has written office.json on the Mac yet.
    @Published private(set) var notConnected = false
    private var answer: CheckedContinuation<Bool, Never>?
    private var watchdog: Task<Void, Never>?

    func setVisible(_ visible: Bool, model: AppModel) {
        if visible {
            if bridge == nil { load(model: model) }
        } else {
            close()
        }
    }

    func load(model: AppModel) {
        close()
        let id = pageID
        let bridge = OfficeBridgeHandler(
            fetchOffice: { [weak self, weak model] in
                guard let model else { throw RemoteClientError.notPaired }
                let data: [String: Any]
                do {
                    data = try await model.officeFetch()
                } catch {
                    if let self, self.pageID == id { self.officeFetched(error: error) }
                    throw error
                }
                if let self, self.pageID == id { self.notConnected = false }
                try OfficePageFailure.snapshot(data)
                if let self, self.pageID == id { self.progress = OfficeProgress(office: data) }
                return data
            },
            confirm: { [weak self] request in
                guard let self, self.pageID == id, self.state == .ready else { return false }
                return await self.ask(request)
            },
            sendActHeld: { [weak self, weak model] act in
                guard let model else { throw RemoteClientError.notPaired }
                return try await model.officeSend(act, isCancelled: { [weak self] in self?.pageID != id })
            },
            notice: { [weak self] text in
                guard self?.pageID == id else { return }
                self?.notice = text
            },
            pageState: { [weak self] state in self?.pageChanged(state, id: id) })
        self.bridge = bridge
        watchdog = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            self?.pageChanged(.failed(.timedOut), id: id)
        }
    }

    /// A failed office fetch: `not_connected` shows the collector notice instead of an error.
    func officeFetched(error: Error) {
        notConnected = OfficeBridge.isNotConnected(error)
        if notConnected { watchdog?.cancel() }
    }

    func pageChanged(_ state: OfficePageState, id: UUID) {
        guard pageID == id, self.state != .failed(.pageFailed) else { return }
        watchdog?.cancel()
        self.state = state
        if case .failed = state { resolve(false) }
    }

    func close() {
        pageID = UUID()
        watchdog?.cancel()
        watchdog = nil
        bridge?.cancel()
        bridge = nil
        resolve(false)
        notice = nil
        progress = .empty
        notConnected = false
        state = .loading
    }

    private func ask(_ model: OfficeConfirmModel) async -> Bool {
        guard answer == nil else { return false }
        return await withCheckedContinuation { continuation in
            answer = continuation
            pending = OfficeConfirmRequest(model: model)
        }
    }

    func resolve(_ yes: Bool, id: UUID? = nil) {
        guard let continuation = answer, id == nil || pending?.id == id else { return }
        answer = nil
        pending = nil
        continuation.resume(returning: yes)
    }
}

/// 「3D 사무실」: the bundled page full screen, with a close button. Actions come back to the confirm sheet.
struct OfficeView: View {
    /// Where the office is shown: full screen from 대시보드, or as the 「메타버스」 tab.
    enum Placement {
        case fullScreen, tab
        /// A tab has nothing to close back to.
        var showsClose: Bool { self == .fullScreen }
        /// In a tab the page stops above the tab bar.
        var extendsUnderBottomEdge: Bool { self == .fullScreen }
    }

    var placement: Placement = .fullScreen
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var coordinator = OfficeCoordinator()

    var body: some View {
        NavigationStack {
            Group {
                if let folder = OfficePage.folderURL() {
                    ZStack {
                        if let bridge = coordinator.bridge {
                            let id = coordinator.pageID
                            OfficeWebView(folder: folder, bridge: bridge) {
                                coordinator.pageChanged(.failed(.pageFailed), id: id)
                            }
                            .id(id)
                            .ignoresSafeArea(edges: placement.extendsUnderBottomEdge ? .bottom : [])
                            .safeAreaInset(edge: .top, spacing: 0) {
                                OfficeProjectsBar(projects: coordinator.progress.projects)
                            }
                            .accessibilityHidden(coordinator.state != .ready)
                        }
                        if coordinator.notConnected {
                            notConnectedView
                        } else {
                        switch coordinator.state {
                        case .loading:
                            ProgressView("3D 사무실 불러오는 중")
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(Color(.systemBackground))
                        case .failed(let failure):
                            failureView(failure)
                        case .ready:
                            EmptyView()
                        }
                        }
                    }
                } else {
                    failureView(.missingPage)
                }
            }
            .navigationTitle("3D 사무실")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if placement.showsClose {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("닫기") {
                            coordinator.close()
                            dismiss()
                        }
                    }
                }
            }
        }
        .sheet(item: Binding(get: { coordinator.pending }, set: { if $0 == nil { coordinator.resolve(false) } })) { request in
            OfficeConfirmSheet(request: request) { coordinator.resolve($0, id: request.id) }
        }
        .alert(coordinator.notice ?? "", isPresented: Binding(
            get: { coordinator.notice != nil },
            set: { if !$0 { coordinator.notice = nil } })) {
            if coordinator.notice == OfficeBridge.staleNotice {
                Button("다시 불러오기") { coordinator.load(model: model) }
            }
            Button("확인", role: .cancel) { coordinator.notice = nil }
        }
        .onAppear { updateVisibility() }
        .onChange(of: model.selectedTab) { _, _ in
            if placement == .tab { updateVisibility() }
        }
        .onDisappear { coordinator.close() }
    }

    private func updateVisibility() {
        let visible = placement == .fullScreen || model.selectedTab == AppTab.metaverse.rawValue
        coordinator.setVisible(visible, model: model)
    }

    /// No office.json on the Mac yet: a friendly notice and the docs on connecting a collector, not an error.
    private var notConnectedView: some View {
        ContentUnavailableView {
            Label(OfficeBridge.notConnectedNotice, systemImage: "cube")
        } description: {
            Link("수집기 연결 방법 보기", destination: OfficeBridge.collectorDocsURL)
        } actions: {
            Button("다시 시도") { coordinator.load(model: model) }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }

    private func failureView(_ failure: OfficePageFailure) -> some View {
        ContentUnavailableView {
            Label("3D 사무실을 열지 못했어", systemImage: "cube")
        } description: {
            Text(failure.message)
        } actions: {
            Button("다시 시도") { coordinator.load(model: model) }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}

/// The confirmation before a page action reaches the Mac: who, what and exactly what is sent. 「보내기」 signs
/// with the bio key, so iOS asks for Face ID right after.
struct OfficeConfirmSheet: View {
    let request: OfficeConfirmRequest
    let answer: (Bool) -> Void

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                if let target = request.model.target {
                    Text(target).font(.title3.bold())
                }
                Text(request.model.headline).font(.headline)
                ScrollView {
                    Text(request.model.preview)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(maxHeight: 280)
                .fixedSize(horizontal: false, vertical: true)
                .background(Color(.systemGray6), in: RoundedRectangle(cornerRadius: 10))
                Spacer()
                Button {
                    answer(true)
                } label: {
                    HStack {
                        Image(systemName: "faceid")
                        Text("Face ID로 보내기")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding()
            .navigationTitle("확인")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { answer(false) } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// The WKWebView showing `floaterm-office://walk/index.html`. Navigation outside the page and new windows are
/// refused; the bridge handler is removed when the view goes away.
struct OfficeWebView: UIViewRepresentable {
    let folder: URL
    let bridge: OfficeBridgeHandler
    let failed: () -> Void

    func makeCoordinator() -> OfficeNavigator { OfficeNavigator(failed: failed) }

    func makeUIView(context: Context) -> WKWebView {
        let config = OfficeWebViewFactory.configuration(replyHandler: OfficeScriptHandler(bridge: bridge), folder: folder)
        let webView = OfficeWebViewFactory.webView(configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.load(URLRequest(url: OfficeScheme.indexURL))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: OfficeNavigator) {
        webView.navigationDelegate = nil
        webView.stopLoading()
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
    }
}

/// Applies `OfficeNavigationPolicy` and refuses every new window.
final class OfficeNavigator: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let failed: () -> Void

    init(failed: @escaping () -> Void) { self.failed = failed }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed() }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            failed()
            decisionHandler(.cancel)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? false
        let decision = OfficeNavigationPolicy.decide(url: navigationAction.request.url, isMainFrame: isMainFrame)
        decisionHandler(decision == .allow ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil
    }
}
