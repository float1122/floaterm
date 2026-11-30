import Foundation
import OSLog

/// Runs `claude setup-token` under `script`, so its terminal output lands in a 0600
/// file inside FloatTerm's support dir. The token is read from that file and the
/// file is wiped; it never appears in argv, shell history or logs.
///
/// Main thread only. Keep a strong reference until `conclude()` or `finish(_:)` runs.
final class FloatTokenCapture {
    static let pollInterval: TimeInterval = 2
    /// Longest a capture stays open waiting for the token.
    static let lifetime: TimeInterval = 900

    private static let logger = Logger(subsystem: "do.float.term", category: "claudetoken")
    /// Captures still waiting, so a manual login window keeps its watcher alive.
    private static var active: [FloatTokenCapture] = []

    let file: URL
    let profileID: String
    private let store: FloatClaudeTokenStore
    private var timer: Timer?
    private var startedAt = Date()
    private var completion: ((Bool) -> Void)?

    init(file: URL, profileID: String, store: FloatClaudeTokenStore = .shared) {
        self.file = file
        self.profileID = profileID
        self.store = store
    }

    // MARK: Files and command

    /// A new empty capture file (0600) in a 0700 directory.
    static func makeCaptureFile() throws -> URL {
        let directory = FloatPaths.supportDirectory.appendingPathComponent("token-capture", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // createDirectory keeps an existing directory's mode, so set it every time.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let file = directory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return file
    }

    /// Shell command for the setup step. The only argument is the capture path.
    /// The token env is unset so an existing login does not turn setup-token into a
    /// "already configured" warning. `umask 077` keeps any file the shell creates at 0600.
    static func command(captureFile: URL) -> String {
        "umask 077; script -q \(FloatClaudeBridge.shellQuoted(captureFile.path)) env -u \(FloatClaudeToken.envKey) claude setup-token"
    }

    /// Capture text, decoded leniently: a stray invalid byte must not hide a complete token.
    static func readText(_ file: URL) -> String {
        guard let data = try? Data(contentsOf: file) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Watching

    /// Polls the capture until a complete token is saved, the lifetime ends, or `conclude()` runs.
    /// `completion` is called exactly once with whether a token was saved.
    func start(completion: @escaping (Bool) -> Void) {
        self.completion = completion
        startedAt = Date()
        Self.active.append(self)
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.poll() {
                self.finish(true)
            } else if Date().timeIntervalSince(self.startedAt) > Self.lifetime {
                self.finish(false)
            }
        }
    }

    /// Reads the capture once and saves a complete token. Returns true when saved.
    @discardableResult
    func poll() -> Bool {
        guard let captured = FloatClaudeToken.parseCapture(Self.readText(file)) else { return false }
        do {
            try store.save(captured, profileID: profileID)
            return true
        } catch {
            Self.logger.error("token save failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// The setup process ended (or is being abandoned): take one last look, then finish.
    @discardableResult
    func conclude() -> Bool {
        let saved = poll()
        finish(saved)
        return saved
    }

    /// Stops watching, wipes the capture file and reports the outcome once.
    func finish(_ saved: Bool) {
        timer?.invalidate()
        timer = nil
        FloatSecureDelete.remove(file)
        Self.active.removeAll { $0 === self }
        let done = completion
        completion = nil
        done?(saved)
    }
}
