import AppKit
import WebKit

/// Pure rules, unit-tested: which local file browser_upload_file may hand to a page.
/// Only a regular file under the pane's working folder (strictly inside the home folder, not in a
/// hidden folder or ~/Library) or ~/Downloads/FloatTerm-agent; never a hidden path, a key or
/// credential file, or a hard-linked file. This guards against the page and a prompt-injected
/// agent picking an odd path; it does not stop an agent with a shell from copying a file in.
enum FloatUploadPolicy {
    struct Failure: Error, Equatable {
        let message: String
    }

    /// The file the chooser gets, and its identity at check time (re-checked when it is handed over).
    struct Checked: Equatable {
        let url: URL
        let device: UInt64
        let inode: UInt64
    }

    static let maxBytes = 100 * 1024 * 1024
    static let keyExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "p8", "keystore", "jks", "env", "der", "cer", "crt",
        "kdbx", "gpg", "asc", "ovpn", "keychain", "keychain-db", "tfstate", "ppk",
    ]
    static let keyNamePrefixes = ["id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "credentials", "secrets"]

    /// Real folders a file may come from: the agent downloads folder, and the working folder
    /// when it is strictly inside the home folder and not hidden or under ~/Library.
    static func roots(cwd: String?, home: String, downloads: URL) -> [String] {
        let resolvedHome = real(home)
        var roots = [real(downloads.appendingPathComponent("FloatTerm-agent").path)]
        if let cwd, !cwd.isEmpty {
            let resolved = real(cwd)
            let inside = resolved.lowercased().hasPrefix(resolvedHome.lowercased() + "/")
            let parts = resolved.dropFirst(resolvedHome.count + 1).split(separator: "/")
            if inside, !parts.contains(where: { $0.hasPrefix(".") }), parts.first?.lowercased() != "library" {
                roots.append(resolved)
            }
        }
        return roots
    }

    static func check(_ path: String, cwd: String?, home: String = NSHomeDirectory(),
                      downloads: URL = FloatDownloads.directory) -> Result<Checked, Failure> {
        let expanded = path.hasPrefix("~/") ? home + String(path.dropFirst(1)) : path
        guard expanded.hasPrefix("/") else { return .failure(.init(message: "path 는 절대 경로여야 해")) }
        let resolved = real(expanded)
        let allowed = roots(cwd: cwd, home: home, downloads: downloads)
        guard let root = allowed.first(where: { resolved.hasPrefix($0 + "/") }) else {
            return .failure(.init(message: "작업 폴더(\(allowed.dropFirst().first ?? "없음 — 홈 안의 숨김·Library 아닌 폴더여야 해"))나 ~/Downloads/FloatTerm-agent 아래 파일만 올릴 수 있어"))
        }
        let relative = resolved.dropFirst(root.count + 1).split(separator: "/")
        if relative.contains(where: { $0.hasPrefix(".") }) {
            return .failure(.init(message: "숨김 경로(. 으로 시작) 아래 파일은 올리지 않아"))
        }
        let name = (resolved as NSString).lastPathComponent.lowercased()
        if keyExtensions.contains((name as NSString).pathExtension) || keyNamePrefixes.contains(where: { name.hasPrefix($0) }) {
            return .failure(.init(message: "키·인증서·비밀 파일은 올리지 않아"))
        }
        var info = stat()
        guard lstat(resolved, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            return .failure(.init(message: "일반 파일이 아니거나 없어"))
        }
        if info.st_nlink > 1 { return .failure(.init(message: "하드 링크된 파일은 올리지 않아 (복사본을 만들어)")) }
        if info.st_size > maxBytes { return .failure(.init(message: "100MB 넘는 파일은 올리지 않아")) }
        guard access(resolved, R_OK) == 0 else { return .failure(.init(message: "읽을 수 없는 파일이야")) }
        return .success(Checked(url: URL(fileURLWithPath: resolved), device: UInt64(info.st_dev), inode: UInt64(info.st_ino)))
    }

    /// Still the same regular file the check saw (not swapped or linked since).
    static func unchanged(_ checked: Checked) -> Bool {
        var info = stat()
        return lstat(checked.url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1
            && UInt64(info.st_dev) == checked.device && UInt64(info.st_ino) == checked.inode
    }

    /// realpath(3): symlinks resolved and, on APFS, the on-disk letter case.
    private static func real(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else {
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

extension FloatBrowserControl {
    /// How long the click has to open the page's file chooser; the file is disarmed right after.
    static let uploadWindow: TimeInterval = 30
    private static let uploadWait: TimeInterval = 3

    /// browser_upload_file: arms this pane's file chooser with one checked file for the tool's own
    /// click only (target or x/y), bound to the page origin at arm time; WebKit's open panel gets the
    /// file instead of showing a dialog. Disarmed when the click is over.
    /// `judged`: what the assistant guard allowed (assistant panes); the click goes only to that element.
    static func upload(model: FloatBrowserModel, args: [String: Any], judged: FloatAssistantGuard.Judged? = nil,
                       completion: @escaping Completion) {
        guard let path = args["path"] as? String else { return completion(.failure(.init(message: "path 필요"))) }
        let hasPoint = args["x"] != nil && args["y"] != nil
        let hasTarget = ["ref", "selector", "text_match"].contains { args[$0] != nil }
        guard hasPoint || hasTarget else {
            return completion(.failure(.init(message: "누를 파일 선택 버튼이 필요해: ref / selector / text_match 또는 x, y")))
        }
        let checked: FloatUploadPolicy.Checked
        switch FloatUploadPolicy.check(path, cwd: paneCwd(model.paneID)) {
        case .failure(let failure): return completion(.failure(.init(message: failure.message)))
        case .success(let ok): checked = ok
        }
        guard let origin = FloatSecretSource.origin(of: model.toolWebView.url) else {
            return completion(.failure(.init(message: "페이지 origin 을 알 수 없어서 안 올렸어")))
        }
        // An x/y click may hit a button inside another site's frame (an upload widget).
        let token = model.armUpload(checked, origin: origin, for: uploadWindow, otherFrames: hasPoint)
        let name = checked.url.lastPathComponent
        let clicked: Completion = { result in
            guard case .success(let output) = result else {
                model.disarmUpload()
                return completion(result)
            }
            waitForUpload(model, token: token, deadline: Date().addingTimeInterval(uploadWait)) { chooser in
                model.disarmUpload()
                if let chooser { return completion(.success(.init(text: "올림: \(name) → \(chooser)\n\n" + output.text))) }
                completion(.failure(.init(message: "클릭은 했는데 이 페이지(\(origin))의 파일 선택 창이 안 떴어 (\(name) 안 올림). 대상이 input[type=file]이나 「파일 추가」 버튼인지 보고, 다른 사이트 프레임 안이면 x/y 로 눌러.\n\n" + output.text)))
            }
        }
        if hasPoint {
            pointerTool("browser_click_at", model: model, args: args, judged: judged, completion: clicked)
        } else {
            clickTarget(model: model, args: args, judged: judged, completion: clicked)
        }
    }

    /// The chooser's frame origin once this arming was used, nil when the deadline passed.
    private static func waitForUpload(_ model: FloatBrowserModel, token: UUID, deadline: Date, done: @escaping (String?) -> Void) {
        if let used = model.usedUpload, used.token == token { return done(used.chooser) }
        if Date() > deadline { return done(nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { waitForUpload(model, token: token, deadline: deadline, done: done) }
    }

    /// The pane's working folder: Claude's reported cwd, else the shell's.
    private static func paneCwd(_ paneID: String) -> String? {
        if let cwd = FloatUsageMonitor.shared.byPane[paneID]?.cwd { return cwd }
        guard let uuid = UUID(uuidString: paneID) else { return nil }
        return (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: uuid)?.pwd
    }
}
