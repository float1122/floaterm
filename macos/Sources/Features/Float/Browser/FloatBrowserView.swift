import AppKit
import SwiftUI
import WebKit

/// The browser shown next to a terminal pane.
struct FloatBrowserView: View {
    @ObservedObject var model: FloatBrowserModel
    @ObservedObject private var downloads: FloatDownloads = .shared

    @State private var address = ""
    @State private var isEditingAddress = false
    @State private var showFind = false
    @State private var findText = ""
    @State private var showDownloads = false
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if model.isLoading {
                ProgressView(value: max(model.progress, 0.05))
                    .progressViewStyle(.linear)
                    .frame(height: 2)
                    .tint(.accentColor)
            } else {
                Divider()
            }
            if let error = model.lastError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).font(.caption).lineLimit(2)
                    Spacer()
                    Button("다시 시도") { model.webView.reload() }.controlSize(.small)
                    Button { model.lastError = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.12))
            }
            if showFind, #available(macOS 13.0, *) {
                findBar
            }
            FloatWebViewHost(webView: model.webView)
        }
        .onChange(of: model.url) { url in
            if !isEditingAddress { address = url?.absoluteString ?? "" }
        }
        .onChange(of: model.focusAddressBar) { _ in addressFocused = true }
        .onAppear { address = model.url?.absoluteString ?? "" }
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            iconButton("chevron.left", "뒤로", enabled: model.canGoBack) { model.webView.goBack() }
            iconButton("chevron.right", "앞으로", enabled: model.canGoForward) { model.webView.goForward() }
            if model.isLoading {
                iconButton("xmark", "중지") { model.webView.stopLoading() }
            } else {
                iconButton("arrow.clockwise", "새로고침") { model.webView.reload() }
            }

            TextField("주소 또는 검색어", text: $address, onEditingChanged: { isEditingAddress = $0 })
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .focused($addressFocused)
                .onSubmit {
                    model.markUserOwned()
                    model.load(address)
                    addressFocused = false
                }

            downloadsButton
            iconButton("arrow.up.forward.app", "외부 브라우저로 열기") { model.openExternally() }
            Menu {
                Button("기본 브라우저로 열기") { model.openExternally() }
                if NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") != nil {
                    Button("Chrome으로 열기") { model.openExternally(withChrome: true) }
                }
                Button("주소 복사") {
                    guard let url = model.url else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
                Divider()
                if #available(macOS 13.0, *) {
                    Button("페이지에서 찾기") { showFind.toggle() }
                }
                Button("확대") { model.zoom(by: 0.1) }
                Button("축소") { model.zoom(by: -0.1) }
                Button("원래 크기") { model.zoom(by: 0) }
                Button("인쇄…") { model.printPage() }
                Divider()
                Button("브라우저 숨기기") { model.isVisible = false }
                Button("브라우저 닫기 (메모리 해제)") { FloatBrowserStore.shared.close(for: model.paneID) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }

    private var downloadsButton: some View {
        let mine = downloads.items(for: model.paneID)
        return Button { showDownloads.toggle() } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: downloads.activeCount > 0 ? "arrow.down.circle.fill" : "arrow.down.circle")
                    .frame(width: 22, height: 22)
                if !mine.isEmpty {
                    Text("\(mine.count)")
                        .font(.system(size: 8, weight: .bold))
                        .padding(2)
                        .background(Circle().fill(Color.accentColor))
                        .foregroundStyle(.white)
                        .offset(x: 4, y: -2)
                }
            }
        }
        .buttonStyle(.borderless)
        .help("다운로드")
        .popover(isPresented: $showDownloads, arrowEdge: .bottom) {
            FloatDownloadsList(items: downloads.items)
        }
    }

    @available(macOS 13.0, *)
    private var findBar: some View {
        HStack(spacing: 6) {
            TextField("페이지에서 찾기", text: $findText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .onSubmit { model.find(findText) }
            iconButton("chevron.up", "이전") { model.find(findText, backwards: true) }
            iconButton("chevron.down", "다음") { model.find(findText) }
            iconButton("xmark", "닫기") { showFind = false }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
    }

    private func iconButton(_ symbol: String, _ help: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(!enabled)
        .help(help)
    }
}

private struct FloatDownloadsList: View {
    let items: [FloatDownloads.Item]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("다운로드").font(.headline)
                Spacer()
                Button("완료 항목 지우기") { FloatDownloads.shared.clearFinished() }
                    .controlSize(.small)
                    .disabled(items.allSatisfy { $0.state == .running })
            }
            if items.isEmpty {
                Text("아직 없어. 파일은 ~/Downloads 에 저장돼.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(items) { FloatDownloadRow(item: $0) }
                }
            }
            .frame(maxHeight: 280)
        }
        .padding(12)
        .frame(width: 320)
    }
}

private struct FloatDownloadRow: View {
    @ObservedObject var item: FloatDownloads.Item

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayName).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                switch item.state {
                case .running:
                    ProgressView(value: item.fraction).controlSize(.small)
                case .finished:
                    Text("완료").font(.caption2).foregroundStyle(.secondary)
                case .failed(let reason):
                    Text(reason).font(.caption2).foregroundStyle(.red).lineLimit(1)
                }
            }
            Spacer()
            switch item.state {
            case .running:
                Button { item.cancel() } label: { Image(systemName: "xmark.circle") }.buttonStyle(.borderless).help("취소")
            case .finished:
                Button { FloatDownloads.shared.open(item) } label: { Image(systemName: "arrow.up.right.square") }.buttonStyle(.borderless).help("열기")
                Button { FloatDownloads.shared.reveal(item) } label: { Image(systemName: "magnifyingglass") }.buttonStyle(.borderless).help("Finder에서 보기")
            case .failed:
                EmptyView()
            }
        }
    }
}

/// Hosts the long-lived WKWebView. The web view is re-parented rather than
/// recreated so page state survives layout changes and window moves.
struct FloatWebViewHost: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if webView.superview !== container { attach(to: container) }
    }

    private func attach(to container: NSView) {
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}
