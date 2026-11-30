import AppKit
import Combine
import OSLog
import WebKit

/// Downloads from every pane browser go to ~/Downloads (unique names), with
/// progress, a list, Finder reveal and a notification when done.
final class FloatDownloads: NSObject, ObservableObject {
    static let shared = FloatDownloads()

    private static let logger = Logger(subsystem: "do.float.term", category: "downloads")
    private static let maxItems = 50

    final class Item: ObservableObject, Identifiable {
        enum State: Equatable {
            case running
            case finished
            case failed(String)
        }

        let id = UUID()
        let paneID: String
        let sourceURL: URL?
        /// Started by a browser tool: saved without asking under FloatTerm-agent/<date>/, never opened.
        let agent: Bool
        @Published var fileURL: URL?
        @Published var fraction: Double = 0
        @Published var state: State = .running

        fileprivate weak var download: WKDownload?
        fileprivate var progressObservation: NSKeyValueObservation?

        init(paneID: String, sourceURL: URL?, agent: Bool = false) {
            self.paneID = paneID
            self.sourceURL = sourceURL
            self.agent = agent
        }

        var displayName: String { fileURL?.lastPathComponent ?? sourceURL?.lastPathComponent ?? "다운로드" }

        func cancel() {
            download?.cancel { _ in }
        }
    }

    @Published private(set) var items: [Item] = []
    /// Pane ID of every download that ended (finished or failed).
    let finished = PassthroughSubject<String, Never>()

    func hasActiveDownload(for paneID: String) -> Bool {
        items.contains { $0.paneID == paneID && $0.state == .running }
    }

    var activeCount: Int { items.filter { $0.state == .running }.count }

    static var directory: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
    }

    private var preflighted = false

    /// The first touch of ~/Downloads shows a macOS consent prompt and blocks
    /// the calling thread until answered. Trigger it off the main thread when a
    /// browser opens so the terminal UI never freezes on the first download.
    func preflightAccess() {
        guard !preflighted else { return }
        preflighted = true
        let path = Self.directory.path
        DispatchQueue.global(qos: .utility).async {
            _ = try? FileManager.default.contentsOfDirectory(atPath: path)
        }
    }

    /// Where a tool-started download goes: ~/Downloads/FloatTerm-agent/<yyyy-MM-dd>.
    static func agentDirectory(for date: Date, downloads: URL = directory) -> URL {
        let format = DateFormatter()
        format.calendar = Calendar(identifier: .gregorian)
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        return downloads.appendingPathComponent("FloatTerm-agent").appendingPathComponent(format.string(from: date))
    }

    static let executableExtensions: Set<String> = ["app", "pkg", "dmg", "exe", "command", "sh", "msi", "bat", "tool"]

    /// Saved only and flagged; FloatTerm never opens a download by itself.
    static func isExecutable(_ name: String) -> Bool {
        executableExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    func track(_ download: WKDownload, from paneID: String, agent: Bool = false) {
        let item = Item(paneID: paneID, sourceURL: download.originalRequest?.url, agent: agent)
        item.download = download
        item.progressObservation = download.progress.observe(\.fractionCompleted, options: [.new]) { [weak item] progress, _ in
            DispatchQueue.main.async { item?.fraction = progress.fractionCompleted }
        }
        download.delegate = self
        items.insert(item, at: 0)
        if items.count > Self.maxItems { items.removeLast(items.count - Self.maxItems) }
    }

    func items(for paneID: String) -> [Item] {
        items.filter { $0.paneID == paneID }
    }

    func reveal(_ item: Item) {
        guard let url = item.fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func open(_ item: Item) {
        guard let url = item.fileURL else { return }
        NSWorkspace.shared.open(url)
    }

    func clearFinished() {
        items.removeAll { $0.state != .running }
    }

    private func item(for download: WKDownload) -> Item? {
        items.first { $0.download === download }
    }

    /// Marks a finished download as a web download so Gatekeeper checks it on
    /// first open, the same as Safari downloads. WKDownload does not do this.
    static func markQuarantined(_ file: URL, origin: URL?) {
        var properties: [String: Any] = [
            "LSQuarantineType": "LSQuarantineTypeWebDownload",
            "LSQuarantineAgentName": "FloatTerm",
            "LSQuarantineAgentBundleIdentifier": Bundle.main.bundleIdentifier ?? "do.float.term",
        ]
        if let origin {
            properties["LSQuarantineOriginURL"] = origin.absoluteString
            properties["LSQuarantineDataURL"] = origin.absoluteString
        }
        var values = URLResourceValues()
        values.quarantineProperties = properties
        do {
            var target = file
            try target.setResourceValues(values)
        } catch {
            logger.error("quarantine mark failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func uniqueDestination(for suggested: String, in directory: URL) -> URL {
        let cleaned = suggested.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let name = cleaned.isEmpty ? "download" : cleaned
        var candidate = directory.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let numbered = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            candidate = directory.appendingPathComponent(numbered)
            n += 1
        }
        return candidate
    }
}

extension FloatDownloads: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let tracked = item(for: download)
        var folder = Self.directory
        if tracked?.agent == true {
            folder = Self.agentDirectory(for: Date())
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let destination = Self.uniqueDestination(for: suggestedFilename, in: folder)
        tracked?.fileURL = destination
        completionHandler(destination)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = item(for: download) else { return }
        if let fileURL = item.fileURL {
            Self.markQuarantined(fileURL, origin: item.sourceURL)
        }
        item.state = .finished
        item.fraction = 1
        item.progressObservation = nil
        notify(item)
        finished.send(item.paneID)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let item = item(for: download) else { return }
        let denied = (error as NSError).code == NSFileWriteNoPermissionError || (error as NSError).code == Int(EPERM)
        item.state = .failed(denied ? "다운로드 폴더 접근이 막혀 있어 — Floaterm 설정 ▸ 권한에서 허용해줘" : error.localizedDescription)
        item.progressObservation = nil
        Self.logger.warning("download failed: \(error.localizedDescription, privacy: .public)")
        finished.send(item.paneID)
    }

    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, decisionHandler: @escaping (WKDownload.RedirectPolicy) -> Void) {
        decisionHandler(.allow)
    }

    private func notify(_ item: Item) {
        guard let uuid = UUID(uuidString: item.paneID),
              let pane = (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: uuid) else { return }
        pane.showUserNotification(title: "⬇️ 다운로드 완료", body: item.displayName, requireFocus: false)
    }
}
