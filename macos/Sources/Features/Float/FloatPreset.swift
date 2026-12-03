import Foundation
import OSLog

/// A user-defined launch preset: a name, a command typed into the shell, and a folder.
struct FloatPreset: Codable, Identifiable, Equatable, Hashable {
    var id: UUID = UUID()
    var name: String
    var command: String
    var folder: String
    /// Claude login to use (nil = default ~/.claude login).
    var profileID: String?

    /// Absent on legacy presets; never inferred from command text.
    var client: FloatClient? = nil

    /// The folder with `~` expanded. Empty means the home directory.
    var resolvedFolder: String {
        let trimmed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return NSHomeDirectory() }
        return (trimmed as NSString).expandingTildeInPath
    }
}

/// What a surface was launched with. Persisted with the surface so a preset
/// command (e.g. `claude --resume xxx`) is re-run when the layout is restored.
struct FloatLaunch: Codable, Equatable {
    var presetName: String
    var command: String
    var profileID: String?
    /// The login the pane started with. Auto-switching never overwrites it.
    /// nil on older saves: fall back to `profileID` (see FloatAccountHome.home).
    var homeProfileID: String? = nil
    /// The launch typed the stored long-lived token into claude (CLAUDE_CODE_OAUTH_TOKEN).
    /// nil on older saves. Cloud login relaunches only panes with this set (see FloatCloudLoginRelaunch).
    var tokenInjected: Bool? = nil
    /// The claude line carried the stored token for any reason, a token fallback or a pane_resume line included.
    /// nil on older saves (and launches that did not record it). Read through `carriesToken`.
    var tokenCarried: Bool? = nil

    var client: FloatClient? = nil

    /// Whether this pane's Claude runs on the stored token, so a 401 there is the token's, not /login's.
    /// The explicit record wins; older launches fall back to the injected flag.
    var carriesToken: Bool {
        tokenCarried ?? (tokenInjected == true)
    }
}

/// Where FloatTerm keeps its own files.
enum FloatPaths {
    static var supportDirectory: URL {
#if DEBUG
        // Preview builds (FloatTodoPreview) use a scratch folder so they never touch the real state.
        if let override = ProcessInfo.processInfo.environment["FLOATTERM_PREVIEW_SUPPORT_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
#endif
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("FloatTerm", isDirectory: true)
    }

    static var presetsFile: URL { supportDirectory.appendingPathComponent("presets.json") }
    static var configFile: URL { supportDirectory.appendingPathComponent("float.conf") }
    static var usageDirectory: URL { supportDirectory.appendingPathComponent("usage", isDirectory: true) }
    static var todosFile: URL { supportDirectory.appendingPathComponent("todos.json") }

    static func ensureSupportDirectory() throws {
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
    }
}

/// Loads and saves presets as JSON. A corrupt file is backed up and replaced
/// with an empty list instead of crashing the app.
final class FloatPresetStore: ObservableObject {
    static let shared = FloatPresetStore(fileURL: FloatPaths.presetsFile)

    private static let logger = Logger(subsystem: "do.float.term", category: "presets")

    @Published private(set) var presets: [FloatPreset] = []

    let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        self.presets = Self.load(from: fileURL)
    }

    static func load(from url: URL) -> [FloatPreset] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode([FloatPreset].self, from: data)
        } catch {
            logger.error("presets file unreadable, backing up: \(error.localizedDescription, privacy: .public)")
            let backup = url.appendingPathExtension("bak")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: url, to: backup)
            return []
        }
    }

    /// Re-reads the file (e.g. edited by hand while the app runs) and returns the preset count.
    /// Unlike `load`, a missing or unreadable file throws and leaves the in-memory list and the file as they were.
    @discardableResult
    func reload() throws -> Int {
        let data = try Data(contentsOf: fileURL)
        let next = try JSONDecoder().decode([FloatPreset].self, from: data)
        presets = next
        return next.count
    }

    /// False when the file could not be saved (the in-memory list still has the preset).
    @discardableResult
    func add(_ preset: FloatPreset) -> Bool {
        commit(presets + [preset])
    }

    func update(_ preset: FloatPreset) {
        commit(presets.map { $0.id == preset.id ? preset : $0 })
    }

    func remove(id: UUID) {
        commit(presets.filter { $0.id != id })
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var next = presets
        next.move(fromOffsets: source, toOffset: destination)
        commit(next)
    }

    @discardableResult
    private func commit(_ next: [FloatPreset]) -> Bool {
        presets = next
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(next).write(to: fileURL, options: .atomic)
            return true
        } catch {
            Self.logger.error("failed to save presets: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
