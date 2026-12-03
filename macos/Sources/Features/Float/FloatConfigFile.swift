import AppKit
import GhosttyKit
import OSLog

/// FloatTerm-owned settings, stored as a Ghostty config file and loaded after
/// the user's own Ghostty config so these values win.
struct FloatSettings: Equatable {
    /// Scrollback cap in lines per pane. 0 = no line cap.
    var scrollbackLines: Int
    /// Scrollback cap in megabytes per pane. 0 = no byte cap.
    var scrollbackMegabytes: Int
    /// Show the slim header (preset name, folder, Claude context) on each pane.
    var showPaneHeader: Bool
    /// Font size in points. nil = Ghostty's own default (not written to the file).
    var fontSize: Int? = nil
    /// Latin/monospace font family. nil = Ghostty's own default.
    var fontFamily: String? = nil
    /// Font for Hangul, via font-codepoint-map. Empty = don't write the map.
    var hangulFontFamily: String = FloatSettings.defaultHangulFamily
    /// Auto-compact idle Claude panes with a high context (see FloatAutoCompact).
    var autoCompact: Bool = true
    /// Context used percentage that triggers auto-compact.
    var autoCompactThreshold: Int = FloatAutoCompactRules.defaultThreshold
    /// Panes never auto-compacted: session names, UUID prefixes, or "controller". The controller pane
    /// is excluded whatever this says (see FloatAutoCompactRules.isExcluded).
    var autoCompactExclude: [String] = [FloatAutoCompactRules.controllerEntry]

    static let defaults = FloatSettings(scrollbackLines: 10_000, scrollbackMegabytes: 20, showPaneHeader: true)

    static let lineRange = 0...1_000_000
    static let megabyteRange = 0...1_000
    static let fontSizeRange = 8...36
    static let defaultHangulFamily = "Apple SD Gothic Neo"
    /// Hangul Jamo, Compatibility Jamo, Jamo Extended-A, Hangul Syllables and Extended-B.
    static let hangulCodepointRanges = "U+1100-U+11FF,U+3130-U+318F,U+A960-U+A97F,U+AC00-U+D7FF"

    private static let logger = Logger(subsystem: "do.float.term", category: "settings")

    /// A font name that is safe to write as one config line. Anything with a
    /// control character (newline, CR...) or leading/trailing whitespace is
    /// rejected, so a value can never inject extra Ghostty config lines. The
    /// codepoint-map family also rejects "=" and "," (its own separators).
    /// nil = unsafe: the caller treats the value as unset.
    static func safeFontName(_ name: String, field: String, codepointMap: Bool = false) -> String? {
        let separators: Set<Character> = codepointMap ? ["=", ","] : []
        let hasControl = name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
        let isPadded = name != name.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSeparator = name.contains { separators.contains($0) }
        guard !name.isEmpty, !hasControl, !isPadded, !hasSeparator else {
            logger.warning("ignoring unsafe \(field, privacy: .public) value")
            return nil
        }
        return name
    }

    private static let bytesPerMegabyte = 1_000_000

    /// Values typed into text fields bypass the steppers' ranges.
    func clamped() -> FloatSettings {
        var value = self
        value.scrollbackLines = min(max(scrollbackLines, Self.lineRange.lowerBound), Self.lineRange.upperBound)
        value.scrollbackMegabytes = min(max(scrollbackMegabytes, Self.megabyteRange.lowerBound), Self.megabyteRange.upperBound)
        value.fontSize = fontSize.map { min(max($0, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound) }
        value.autoCompactThreshold = min(max(autoCompactThreshold, FloatAutoCompactRules.thresholdRange.lowerBound),
                                         FloatAutoCompactRules.thresholdRange.upperBound)
        value.autoCompactExclude = Self.safeExcludeEntries(autoCompactExclude)
        return value
    }

    /// Rendered config file. Only keys Ghostty understands go in un-prefixed;
    /// FloatTerm-only keys are stored as comments so Ghostty ignores them.
    func render() -> String {
        let value = clamped()
        let scrollbackLines = value.scrollbackLines
        let scrollbackMegabytes = value.scrollbackMegabytes
        var lines = [
            "# Managed by Floaterm settings. Edits here are overwritten.",
            "window-save-state = always",
            "scrollback-limit-lines = \(scrollbackLines == 0 ? "unlimited" : String(scrollbackLines))",
            "scrollback-limit-bytes = \(scrollbackMegabytes == 0 ? "unlimited" : String(scrollbackMegabytes * Self.bytesPerMegabyte))",
        ]
        if let fontSize = value.fontSize {
            lines.append("font-size = \(fontSize)")
        }
        if let fontFamily = value.fontFamily, let safe = Self.safeFontName(fontFamily, field: "font-family") {
            lines.append("font-family = \(safe)")
        }
        // Spaces are fine unquoted: Ghostty splits the codepoint map at the first "=".
        if let hangul = Self.safeFontName(value.hangulFontFamily, field: "hangul-font", codepointMap: true) {
            lines.append("font-codepoint-map = \(Self.hangulCodepointRanges)=\(hangul)")
        } else {
            // Explicit "unset" so it survives a reload (a missing line means default).
            lines.append("#float: hangul-font = none")
        }
        lines.append("#float: show-pane-header = \(showPaneHeader)")
        lines.append("#float: float-auto-compact = \(value.autoCompact)")
        lines.append("#float: float-auto-compact-threshold = \(value.autoCompactThreshold)")
        lines.append("#float: float-auto-compact-exclude = \(value.autoCompactExclude.joined(separator: ", "))")
        return lines.joined(separator: "\n") + "\n"
    }

    static func parse(_ text: String) -> FloatSettings {
        var result = FloatSettings.defaults
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#float:") {
                line = String(line.dropFirst("#float:".count)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("#") {
                continue
            }
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            let (key, value) = (parts[0], parts[1])
            switch key {
            case "scrollback-limit-lines":
                result.scrollbackLines = value == "unlimited" ? 0 : clamp(Int(value), lineRange, fallback: result.scrollbackLines)
            case "scrollback-limit-bytes":
                if value == "unlimited" {
                    result.scrollbackMegabytes = 0
                } else if let bytes = Int(value) {
                    result.scrollbackMegabytes = clamp(bytes / bytesPerMegabyte, megabyteRange, fallback: result.scrollbackMegabytes)
                }
            case "show-pane-header":
                result.showPaneHeader = value != "false"
            case "float-auto-compact":
                result.autoCompact = value != "false"
            case "float-auto-compact-threshold":
                result.autoCompactThreshold = clamp(Int(value), FloatAutoCompactRules.thresholdRange, fallback: result.autoCompactThreshold)
            case "float-auto-compact-exclude":
                result.autoCompactExclude = safeExcludeEntries(value.split(separator: ",").map(String.init))
            case "font-size":
                if let size = Int(value) ?? Float(value).map({ Int($0.rounded()) }) {
                    result.fontSize = min(max(size, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
                }
            case "hangul-font":
                result.hangulFontFamily = value == "none" ? "" : (Self.safeFontName(value, field: "hangul-font", codepointMap: true) ?? "")
            case "font-family":
                result.fontFamily = Self.safeFontName(value, field: "font-family")
            case "font-codepoint-map":
                let prefix = Self.hangulCodepointRanges + "="
                if value.hasPrefix(prefix) {
                    let family = String(value.dropFirst(prefix.count))
                    result.hangulFontFamily = Self.safeFontName(family, field: "font-codepoint-map", codepointMap: true) ?? ""
                }
            default:
                continue
            }
        }
        return result
    }

    /// Trimmed, non-empty entries without control characters. Commas already split the config value.
    static func safeExcludeEntries(_ entries: [String]) -> [String] {
        entries.map { $0.trimmingCharacters(in: .whitespaces) }.filter { entry in
            !entry.isEmpty && !entry.unicodeScalars.contains { CharacterSet.controlCharacters.union(.newlines).contains($0) }
        }
    }

    private static func clamp(_ value: Int?, _ range: ClosedRange<Int>, fallback: Int) -> Int {
        guard let value else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}

/// Reads/writes `float.conf` and publishes the current settings.
final class FloatSettingsStore: ObservableObject {
    static let didSave = Notification.Name("FloatSettingsStore.didSave")
    static let shared = FloatSettingsStore(fileURL: FloatPaths.configFile)

    private static let logger = Logger(subsystem: "do.float.term", category: "settings")

    @Published private(set) var settings: FloatSettings

    let fileURL: URL
    private let reload: () -> Void

    init(fileURL: URL, reload: @escaping () -> Void = { (NSApp.delegate as? AppDelegate)?.ghostty.reloadConfig() }) {
        self.fileURL = fileURL
        self.reload = reload
        if let text = try? String(contentsOf: fileURL, encoding: .utf8) {
            self.settings = FloatSettings.parse(text)
        } else {
            self.settings = .defaults
        }
    }

    /// Make sure the file exists so Ghostty can load it on first launch.
    func ensureFile() {
        guard !FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try? write(settings)
    }

    /// Save new settings and ask Ghostty to reload its config. New limits
    /// apply to panes opened afterwards (a Ghostty limitation).
    func save(_ next: FloatSettings) throws {
        try write(next)
        settings = next
        reload()
        NotificationCenter.default.post(name: Self.didSave, object: self)
    }

    private func write(_ value: FloatSettings) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try value.render().write(to: fileURL, atomically: true, encoding: .utf8)
    }

    /// Called from Ghostty's config loader, after the user's default files.
    static func load(into config: ghostty_config_t) {
        let store = FloatSettingsStore.shared
        store.ensureFile()
        guard FileManager.default.fileExists(atPath: store.fileURL.path) else {
            logger.warning("float.conf missing, using Ghostty defaults")
            return
        }
        ghostty_config_load_file(config, store.fileURL.path)
    }
}
