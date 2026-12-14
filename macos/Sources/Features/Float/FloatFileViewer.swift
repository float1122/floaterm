import AppKit
import Foundation
import WebKit

enum FloatFileKind: Equatable {
    case markdown
    case image
    case text
}

/// Which files the viewer opens. Decided by extension, or by content for other files:
/// a file whose first bytes have no NUL is text; anything else (archives, binaries) is not viewable.
enum FloatFileRules {
    static let largeFileBytes = 5_000_000
    static let headBytes = 8_192
    static let markdownExtensions: Set<String> = ["md", "markdown"]
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]

    static func kind(of url: URL, head: Data) -> FloatFileKind? {
        let ext = url.pathExtension.lowercased()
        if markdownExtensions.contains(ext) { return .markdown }
        if imageExtensions.contains(ext) { return .image }
        return head.contains(0) ? nil : .text
    }
}

/// A path as a terminal prints it, resolved against the pane's folder.
enum FloatFilePath {
    /// Drops a trailing ":line" or ":line:column" (up to two numbers).
    static func stripLineSuffix(_ text: String) -> String {
        var result = text
        for _ in 0..<2 {
            guard let colon = result.lastIndex(of: ":") else { break }
            let tail = result[result.index(after: colon)...]
            guard !tail.isEmpty, tail.allSatisfy(\.isASCII), tail.allSatisfy(\.isNumber) else { break }
            result = String(result[..<colon])
        }
        return result
    }

    /// The existing regular file a link names, or nil. Web links, folders, missing files and bad paths give nil.
    /// `~` is the home folder, relative paths go against `cwd`, and symbolic links are followed.
    static func resolve(_ raw: String, cwd: String?, home: String, fileManager: FileManager = .default) -> URL? {
        guard let url = locate(raw, cwd: cwd, home: home, fileManager: fileManager) else { return nil }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
        return url
    }

    /// Any existing local path the text names (file, folder, app bundle or script), resolved as `resolve` does.
    /// nil for web links, missing paths and relative paths without a folder.
    static func locate(_ raw: String, cwd: String?, home: String, fileManager: FileManager = .default) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.range(of: "file://", options: [.anchored, .caseInsensitive]) != nil, let url = URL(string: text) {
            text = url.path
        } else if let scheme = URL(string: text)?.scheme, scheme.lowercased() != "file" {
            return nil
        }
        text = stripLineSuffix(text)
        guard !text.isEmpty else { return nil }
        if text == "~" {
            text = home
        } else if text.hasPrefix("~/") {
            text = home + String(text.dropFirst())
        }
        let absolute: String
        if text.hasPrefix("/") {
            absolute = text
        } else if let cwd, !cwd.isEmpty {
            absolute = cwd + "/" + text
        } else {
            return nil
        }
        let url = URL(fileURLWithPath: absolute).resolvingSymlinksInPath().standardizedFileURL
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return url
    }
}

/// What Cmd+click on a local path does. It is never to launch anything: a file the viewer shows opens in
/// the viewer; everything else (apps, scripts, binaries, folders) is selected in Finder.
enum FloatFileOpening: Equatable {
    case viewer
    case revealInFinder

    static func choose(viewable: Bool) -> FloatFileOpening {
        viewable ? .viewer : .revealInFinder
    }

    /// Where an open-URL action from the terminal goes (OSC 8 links are handled before this, by
    /// UntrustedURL). Cmd+click links arrive as `.unknown` and get the same local-path guard as `.text`:
    /// an existing local path goes to `choose`, and a local-looking path that cannot be found is opened
    /// nowhere, so NSWorkspace.open never launches an app or script the terminal printed.
    static func route(kind: Ghostty.Action.OpenURL.Kind, raw: String, cwd: String?, home: String) -> FloatLinkRoute {
        switch kind {
        case .text, .unknown: break
        case .html, .osc8: return .passThrough
        }
        if let found = FloatFilePath.locate(raw, cwd: cwd, home: home) { return .local(found) }
        guard kind == .unknown else { return .passThrough }
        let text = raw.trimmingCharacters(in: .whitespaces)
        if let scheme = URL(string: text)?.scheme, scheme.lowercased() != "file" { return .passThrough }
        return .refuse
    }
}

/// The outcome of `FloatFileOpening.route`.
enum FloatLinkRoute: Equatable {
    /// An existing local path: shown in the viewer or selected in Finder, never launched.
    case local(URL)
    /// Not a local path (a web or app link): the usual opener.
    case passThrough
    /// Looks like a local path but cannot be found: not opened at all.
    case refuse
}

extension FloatFilePath {
    /// True only for a regular file. FIFOs and devices are refused before any read: opening a FIFO for reading blocks.
    static func isRegularFile(_ url: URL) -> Bool {
        guard let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeRegular
    }
}

/// What the viewer remembers about a file it loaded, to notice when the disk copy changed.
struct FloatFileSnapshot: Equatable {
    let modified: Date
    let size: Int64

    static func of(_ url: URL) -> FloatFileSnapshot? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date,
              let size = attributes[.size] as? NSNumber else { return nil }
        return FloatFileSnapshot(modified: modified, size: size.int64Value)
    }
}

enum FloatFileConflict {
    /// True when the file on disk no longer matches what the viewer loaded.
    static func changed(loaded: FloatFileSnapshot, current: FloatFileSnapshot) -> Bool {
        loaded != current
    }
}

/// Writes edits back atomically, keeping the file's access permissions, ACL and extended attributes
/// (a plain `.atomic` write gave a 0600 .env the default 0644 and took +x off scripts).
enum FloatFileSave {
    static func write(_ data: Data, to url: URL) throws {
        let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw posixError() }
        defer { close(parent) }
        let name = url.lastPathComponent
        let source = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard source >= 0 || errno == ENOENT else { throw posixError() }
        defer { if source >= 0 { close(source) } }
        var info = stat()
        if source >= 0 {
            guard fstat(source, &info) == 0 else { throw posixError() }
            guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        }

        // Keep the staged name private even when other users can write to the parent.
        let staging = ".float-save-\(UUID().uuidString)"
        guard mkdirat(parent, staging, 0o700) == 0 else { throw posixError() }
        defer { unlinkat(parent, staging, AT_REMOVEDIR) }
        let directory = openat(parent, staging, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw posixError() }
        defer { close(directory) }
        var stagingInfo = stat()
        guard fstat(directory, &stagingInfo) == 0 else { throw posixError() }
        guard stagingInfo.st_uid == geteuid(), stagingInfo.st_mode & 0o077 == 0 else { throw POSIXError(.EACCES) }
        // The parent may give newly created directories an inherited ACL.
        guard let privateACL = acl_init(0) else { throw posixError() }
        defer { acl_free(UnsafeMutableRawPointer(privateACL)) }
        guard acl_set_fd_np(directory, privateACL, ACL_TYPE_EXTENDED) == 0 || errno == ENOTSUP,
              fchmod(directory, 0o700) == 0 else { throw posixError() }

        let temp = "edit"
        let fd = openat(directory, temp, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        defer { unlinkat(directory, temp, 0) }
        var needsClose = true
        defer { if needsClose { close(fd) } }
        try writeAll(data, to: fd)
        if source >= 0 {
            // ACL and xattrs only: COPYFILE_STAT would also copy the old modification time.
            guard fcopyfile(source, fd, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR)) == 0,
                  fchown(fd, uid_t.max, info.st_gid) == 0 || errno == EPERM,
                  fchmod(fd, info.st_mode & 0o777) == 0 else { throw posixError() }
        }
        guard fsync(fd) == 0 else { throw posixError() }
        needsClose = false
        guard close(fd) == 0 else { throw posixError() }
        let flags = source < 0 ? UInt32(RENAME_EXCL) : 0
        guard renameatx_np(directory, temp, parent, name, flags) == 0 else { throw posixError() }
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, base + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw count == 0 ? POSIXError(.EIO) : posixError() }
                offset += count
            }
        }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// Reads a file for the viewer. Text over the large-file limit gives only its first bytes, flagged as truncated.
enum FloatFilePreview {
    struct Result: Equatable {
        let text: String
        let truncated: Bool
    }

    static func head(_ url: URL, bytes: Int = FloatFileRules.headBytes) -> Data? {
        guard FloatFilePath.isRegularFile(url), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: bytes) ?? Data()
    }

    static func text(_ url: URL, limit: Int = FloatFileRules.largeFileBytes) -> Result? {
        guard FloatFilePath.isRegularFile(url), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1) else { return nil }
        let truncated = data.count > limit
        return Result(text: String(decoding: truncated ? data.prefix(limit) : data, as: UTF8.self), truncated: truncated)
    }
}

/// The viewer a terminal link opens. Opening a link does not add a window per file: one window is
/// reused, and its web view or text view is released when the window closes.
final class FloatFileViewer: NSObject, NSWindowDelegate, NSTextViewDelegate, WKNavigationDelegate {
    static let shared = FloatFileViewer()

    private var url: URL?
    private var kind: FloatFileKind = .text
    private var loaded: FloatFileSnapshot?
    private var sourceText = ""
    private var truncated = false
    private var editing = false
    private var dirty = false

    private var window: NSWindow?
    private var editButton: NSButton?
    private var saveButton: NSButton?
    private var nameLabel: NSTextField?
    private var banner: NSTextField?
    private var host: NSView?
    private var web: WKWebView?
    private var textView: NSTextView?
    private var tempPage: URL?

    /// Opens a file from a terminal link (the path already resolved). Unreadable files are ignored.
    func open(_ fileURL: URL) {
        guard let head = FloatFilePreview.head(fileURL), let fileKind = FloatFileRules.kind(of: fileURL, head: head) else { return }
        if fileKind == .image {
            guard NSImage(contentsOf: fileURL) != nil else { return }
            sourceText = ""
            truncated = false
        } else {
            guard let preview = FloatFilePreview.text(fileURL) else { return }
            sourceText = preview.text
            truncated = preview.truncated
        }
        if dirty, let url, url != fileURL, !confirmDiscard() { return }
        url = fileURL
        kind = fileKind
        loaded = FloatFileSnapshot.of(fileURL)
        editing = false
        dirty = false
        if window == nil { makeWindow() }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        render()
    }

    // MARK: Window

    private func makeWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 600),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.isExcludedFromWindowsMenu = false
        window.minSize = NSSize(width: 420, height: 320)
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("FloatFileViewer")

        let edit = NSButton(title: "편집", target: self, action: #selector(toggleEdit))
        let save = NSButton(title: "저장", target: self, action: #selector(save))
        save.keyEquivalent = "s"
        save.keyEquivalentModifierMask = .command
        let name = NSTextField(labelWithString: "")
        name.lineBreakMode = .byTruncatingMiddle
        name.font = .systemFont(ofSize: 12, weight: .medium)
        let row = NSStackView(views: [edit, save, name])
        row.orientation = .horizontal
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        let banner = NSTextField(labelWithString: "")
        banner.textColor = .systemOrange
        banner.font = .systemFont(ofSize: 11)
        banner.isHidden = true
        let header = NSStackView(views: [row, banner])
        header.orientation = .vertical
        header.alignment = .leading
        header.translatesAutoresizingMaskIntoConstraints = false
        let host = NSView()
        host.translatesAutoresizingMaskIntoConstraints = false
        let root = window.contentView ?? NSView()
        root.addSubview(header)
        root.addSubview(host)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            host.topAnchor.constraint(equalTo: header.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            host.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        self.window = window
        self.editButton = edit
        self.saveButton = save
        self.nameLabel = name
        self.banner = banner
        self.host = host
    }

    /// Replaces the content with the view for the current kind and mode. Releases the old one first.
    private func render() {
        releaseContent()
        guard let url, let host else { return }
        window?.title = url.lastPathComponent
        nameLabel?.stringValue = url.path
        let editable = kind != .image && !truncated
        editButton?.title = editing ? "보기" : "편집"
        editButton?.isEnabled = editable
        saveButton?.isEnabled = editing && dirty && !truncated
        banner?.isHidden = !truncated
        banner?.stringValue = truncated ? "5MB를 넘는 파일이라 앞부분만 읽기 전용으로 보여 줘." : ""

        let view: NSView
        switch kind {
        case .image:
            let imageView = NSImageView()
            imageView.image = NSImage(contentsOf: url)
            imageView.imageScaling = .scaleProportionallyUpOrDown
            view = imageView
        case .markdown where !editing:
            view = makeWeb(url: url)
        case .markdown, .text:
            view = makeTextView(editable: editing && !truncated)
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: host.topAnchor),
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }

    /// A scrolling text view: monospaced, editable only in edit mode.
    private func makeTextView(editable: Bool) -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        let text = NSTextView()
        text.isRichText = false
        text.isEditable = editable
        text.allowsUndo = true
        text.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.string = sourceText
        text.delegate = self
        scroll.documentView = text
        textView = text
        return scroll
    }

    /// Markdown as HTML in a web view. The page is a temporary file, read access is granted to the document's folder
    /// (so relative images show), and JavaScript is off.
    private func makeWeb(url: URL) -> NSView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: config)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("floatterm-viewer", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let page = directory.appendingPathComponent("\(UUID().uuidString).html")
        try? Data(FloatMarkdown.page(sourceText, title: url.lastPathComponent).utf8).write(to: page, options: .atomic)
        tempPage = page
        view.navigationDelegate = self
        view.loadFileURL(page, allowingReadAccessTo: url.deletingLastPathComponent())
        web = view
        return view
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let decision = FloatWebNavigation.decide(
            url: navigationAction.request.url,
            page: tempPage,
            isLinkClick: navigationAction.navigationType == .linkActivated)
        switch decision {
        case .allow:
            decisionHandler(.allow)
        case .openExternally(let link):
            decisionHandler(.cancel)
            NSWorkspace.shared.open(link)
        case .cancel:
            decisionHandler(.cancel)
        }
    }

    /// Drops the current web or text view and its temporary page, so nothing stays in memory after a switch or close.
    private func releaseContent() {
        web?.stopLoading()
        web?.removeFromSuperview()
        web = nil
        textView?.delegate = nil
        textView = nil
        host?.subviews.forEach { $0.removeFromSuperview() }
        if let tempPage { try? FileManager.default.removeItem(at: tempPage) }
        tempPage = nil
    }

    // MARK: Edit and save

    @objc private func toggleEdit() {
        guard kind != .image, !truncated else { return }
        if editing, let textView { sourceText = textView.string }
        editing.toggle()
        render()
    }

    func textDidChange(_ notification: Notification) {
        dirty = true
        saveButton?.isEnabled = true
    }

    @objc private func save() {
        guard let url, let textView, editing, dirty else { return }
        let text = textView.string
        if let loaded, let current = FloatFileSnapshot.of(url),
           FloatFileConflict.changed(loaded: loaded, current: current) {
            switch conflictChoice() {
            case .overwrite: break
            case .reload:
                reloadFromDisk()
                return
            case .cancel: return
            }
        }
        do {
            try FloatFileSave.write(Data(text.utf8), to: url)
        } catch {
            showError("저장하지 못했어: \(error.localizedDescription)")
            return
        }
        sourceText = text
        dirty = false
        loaded = FloatFileSnapshot.of(url)
        saveButton?.isEnabled = false
    }

    private enum ConflictChoice {
        case overwrite
        case reload
        case cancel
    }

    private func conflictChoice() -> ConflictChoice {
        let alert = NSAlert()
        alert.messageText = "파일이 바뀌었어"
        alert.informativeText = "열어 둔 뒤에 디스크의 파일이 바뀌었어. 덮어쓰면 그 변경이 사라져."
        alert.addButton(withTitle: "덮어쓰기")
        alert.addButton(withTitle: "디스크 내용 다시 읽기")
        alert.addButton(withTitle: "취소")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .overwrite
        case .alertSecondButtonReturn: return .reload
        default: return .cancel
        }
    }

    private func reloadFromDisk() {
        guard let url, let preview = FloatFilePreview.text(url) else { return }
        sourceText = preview.text
        truncated = preview.truncated
        loaded = FloatFileSnapshot.of(url)
        dirty = false
        editing = false
        render()
    }

    private func confirmDiscard() -> Bool {
        let alert = NSAlert()
        alert.messageText = "저장하지 않은 변경이 있어"
        alert.informativeText = "버리고 닫을까?"
        alert.addButton(withTitle: "버리기")
        alert.addButton(withTitle: "취소")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
    }

    // MARK: NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        dirty ? confirmDiscard() : true
    }

    /// Closing releases everything: the web view, the text view, the page and the loaded text.
    func windowWillClose(_ notification: Notification) {
        releaseContent()
        sourceText = ""
        url = nil
        loaded = nil
        dirty = false
        editing = false
        window?.delegate = nil
        window = nil
        editButton = nil
        saveButton = nil
        nameLabel = nil
        banner = nil
        host = nil
    }
}

/// What the markdown web view may do with a navigation. The page itself loads; a clicked http(s) link leaves
/// for the default browser; everything else is cancelled, so the view never leaves the page.
enum FloatWebNavigation: Equatable {
    case allow
    case openExternally(URL)
    case cancel

    static func decide(url: URL?, page: URL?, isLinkClick: Bool) -> FloatWebNavigation {
        guard let url else { return .cancel }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" {
            return isLinkClick ? .openExternally(url) : .cancel
        }
        if scheme == "file", let page, url.standardizedFileURL == page.standardizedFileURL {
            return .allow
        }
        return .cancel
    }
}

/// The viewer's entry from a terminal link: the viewable file the link names, or nil so the link opens as before.
enum FloatFileRoute {
    static func viewableFile(_ raw: String, cwd: String?, home: String = NSHomeDirectory()) -> URL? {
        guard let url = FloatFilePath.resolve(raw, cwd: cwd, home: home),
              let head = FloatFilePreview.head(url),
              FloatFileRules.kind(of: url, head: head) != nil else { return nil }
        return url
    }
}
