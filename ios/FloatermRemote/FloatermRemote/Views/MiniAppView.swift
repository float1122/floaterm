import SwiftUI
import WebKit

/// One mini app full screen (from 대시보드 「미니앱」), with a close button, like the 3D office.
struct MiniAppView: View {
    let app: MiniApp
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var holder = MiniBridgeHolder()

    var body: some View {
        NavigationStack {
            Group {
                if let root = MiniPages.folderURL() {
                    MiniWebView(app: app, root: root, bridge: holder.bridge(for: app, model: model))
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    ContentUnavailableView("미니앱을 못 찾았어", systemImage: "square.grid.2x2")
                }
            }
            .navigationTitle(app.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }
                }
            }
        }
    }
}

/// Keeps one bridge per opening of a mini app (the script handler holds it weakly).
@MainActor
final class MiniBridgeHolder: ObservableObject {
    private var current: MiniBridgeHandler?

    func bridge(for app: MiniApp, model: AppModel) -> MiniBridgeHandler {
        if let current, current.app == app { return current }
        let bridge = MiniBridgeHandler(app: app) { [weak model] request in
            guard let model else { throw RemoteClientError.notPaired }
            return try await model.miniFetch(request)
        }
        current = bridge
        return bridge
    }
}

/// The WKWebView showing `floaterm-mini://<app>/index.html`. Navigation outside the app's pages and new windows are
/// refused; the bridge handler is removed when the view goes away.
struct MiniWebView: UIViewRepresentable {
    let app: MiniApp
    let root: URL
    let bridge: MiniBridgeHandler

    func makeCoordinator() -> MiniNavigator { MiniNavigator(app: app) }

    func makeUIView(context: Context) -> WKWebView {
        let config = MiniWebViewFactory.configuration(replyHandler: MiniScriptHandler(bridge: bridge), root: root)
        let webView = MiniWebViewFactory.webView(configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.load(URLRequest(url: app.indexURL))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: MiniNavigator) {
        webView.stopLoading()
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
    }
}
