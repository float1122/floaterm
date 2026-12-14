import AppKit
import CryptoKit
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
    typealias OwnerAsk = (FloatControllerOwnerAsk.Request, @escaping (Bool) -> Void) -> Void

    static let shared = FloatPresetStore(fileURL: FloatPaths.presetsFile)

    private static let logger = Logger(subsystem: "do.float.term", category: "presets")

    @Published private(set) var presets: [FloatPreset] = []

    let fileURL: URL

    /// The signing key (FloatPresetIntegrity); never creates one.
    private let key: () -> SymmetricKey?
    private let ownerAsk: OwnerAsk

    /// Exact preset values that may run as saved: verified from the file, or saved by the app in this run.
    /// Keyed by the whole value, so any field changed outside the app's save path drops the trust.
    private var trusted: Set<FloatPreset> = []

    /// Why an untrusted preset from the file did not verify (unsigned / bad_mac / no_key), by value.
    private var reasons: [FloatPreset: String] = [:]

    init(fileURL: URL, key: @escaping () -> SymmetricKey? = { FloatLayoutIntegrity.currentKey() },
         ownerAsk: @escaping OwnerAsk = { FloatControllerOwnerAsk.ask($0, $1) }) {
        self.fileURL = fileURL
        self.key = key
        self.ownerAsk = ownerAsk
        let loaded = Self.loadSigned(from: fileURL)
        self.presets = loaded.map { $0.preset }
        adopt(loaded)
    }

    /// One preset as stored in presets.json: the preset's own fields plus an optional `mac`
    /// (absent in files written before presets were signed).
    private struct Stored: Codable {
        var preset: FloatPreset
        var mac: String?

        private enum CodingKeys: String, CodingKey { case mac }

        init(preset: FloatPreset, mac: String?) {
            self.preset = preset
            self.mac = mac
        }

        init(from decoder: Decoder) throws {
            preset = try FloatPreset(from: decoder)
            mac = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .mac)
        }

        func encode(to encoder: Encoder) throws {
            try preset.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(mac, forKey: .mac)
        }
    }

    static func load(from url: URL) -> [FloatPreset] {
        loadSigned(from: url).map { $0.preset }
    }

    private static func loadSigned(from url: URL) -> [(preset: FloatPreset, mac: String?)] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode([Stored].self, from: data).map { ($0.preset, $0.mac) }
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
        let next: [(preset: FloatPreset, mac: String?)] =
            try JSONDecoder().decode([Stored].self, from: data).map { ($0.preset, $0.mac) }
        presets = next.map { $0.preset }
        trusted = []
        reasons = [:]
        adopt(next)
        return next.count
    }

    /// Trusts exactly the presets whose MAC verifies with the current key and that carry no hidden characters.
    private func adopt(_ loaded: [(preset: FloatPreset, mac: String?)]) {
        guard !loaded.isEmpty else { return }
        let key = key()
        for entry in loaded {
            let verdict = FloatPresetIntegrity.verdict(entry.preset, mac: entry.mac, key: key)
            if let reason = verdict.reason {
                reasons[entry.preset] = reason
            } else if Self.hasHiddenCharacters(entry.preset) {
                reasons[entry.preset] = "unsigned"
            } else {
                trusted.insert(entry.preset)
            }
        }
    }

    /// Whether `preset` may run exactly as saved.
    func isTrusted(_ preset: FloatPreset) -> Bool {
        trusted.contains(preset)
    }

    /// What launching `preset` may run. A preset that is not in the store was built by the app at the call
    /// site (pane_open, onboarding, assistant pane) and runs as built. A stored preset runs as saved only
    /// when trusted; otherwise in FloatPresetIntegrity.safePreset's shape, without folder auto-trust, with
    /// the reason for the `preset_unverified` event.
    func launchable(_ preset: FloatPreset) -> (preset: FloatPreset, trustFolder: Bool, reason: String?) {
        guard presets.contains(where: { $0.id == preset.id }), !isTrusted(preset) else { return (preset, true, nil) }
        let reason = reasons[preset] ?? (key() == nil ? "no_key" : "unsigned")
        return (FloatPresetIntegrity.safePreset(preset), false, reason)
    }

    // MARK: One-time adoption

    /// Set once the owner was asked in this run (the shared store lives for one launch).
    private(set) var adoptionAsked = false
    private var unsignedWaitingRecorded = false

    /// Pure: the presets to put to the owner, nil when there is nothing to ask. With no key nothing could
    /// be signed, so nothing is asked; the owner is asked at most once per launch.
    static func adoptionRequest(unverified: [FloatPreset], hasKey: Bool, alreadyAsked: Bool) -> [FloatPreset]? {
        guard hasKey, !alreadyAsked, !unverified.isEmpty else { return nil }
        return unverified
    }

    /// Presets from the file whose MAC is missing or wrong (not the no-key case).
    func unverifiedPresets() -> [FloatPreset] {
        presets.filter { !isTrusted($0) && ["unsigned", "bad_mac"].contains(reasons[$0] ?? "") }
    }

    /// Launch reports pending presets without interrupting the owner.
    func handleLaunch(record: FloatEvents.Recorder = FloatEvents.recordWithoutPaneContext) {
        let count = unverifiedPresets().count
        guard !unsignedWaitingRecorded, count > 0, key() != nil else { return }
        unsignedWaitingRecorded = true
        record("preset_unsigned_waiting", "", ["count": count])
    }

    /// Asks the owner (in-app sheet, default Deny, Allow needs Touch ID) whether the unverified presets may run
    /// as saved, one page at a time. Allow trusts and signs exactly the page shown (a value changed meanwhile
    /// stays unverified) and asks the next page right away. Deny or a closed sheet stops asking for this launch;
    /// the next launch asks again. Presets with hidden characters or a too-long value are never on a page. Main thread.
    func askAdoptionIfNeeded(ask: OwnerAsk? = nil) {
        guard let unverified = Self.adoptionRequest(unverified: unverifiedPresets(), hasKey: key() != nil,
                                                    alreadyAsked: adoptionAsked) else { return }
        adoptionAsked = true
        askPage(Self.adoptionSheet(unverified), ask: ask ?? ownerAsk)
    }

    private func askPage(_ sheet: AdoptionSheet, ask: @escaping OwnerAsk) {
        ask(.adoptPresets(lines: sheet.lines, refused: sheet.refused)) { [weak self] yes in
            if !FloatTerm.isUnitTestHost {
                FloatEvents.record("preset_adopt", paneID: "", fields: [
                    "granted": yes && sheet.canAllow, "count": sheet.shown.count, "more": sheet.more,
                    "refused": sheet.refused,
                ])
            }
            // A sheet with nothing on its page offers no Allow; a yes from it still signs nothing.
            guard yes, sheet.canAllow, let self else { return }
            guard self.adopt(exactly: sheet.shown) > 0 else { return }
            // The next page: what is still unverified (hidden-character ones stay off every page).
            let next = Self.adoptionSheet(self.unverifiedPresets())
            if next.canAllow { self.askPage(next, ask: ask) }
        }
    }

    /// Most presets one adoption page lists; the rest come on the next page after an Allow.
    static let adoptionMaxEntries = 10

    /// One adoption page. `shown` are exactly the presets Allow would sign, one line each. `more` counts
    /// presets left for a later page (entry cap or summaryLimit); `refused` counts presets never put on a page
    /// (hidden characters or a value over shownLimit in UTF-16 units). Allow is offered when the page lists any.
    struct AdoptionSheet: Equatable {
        var shown: [FloatPreset]
        var lines: [String]
        var more: Int
        var refused: Int
        var canAllow: Bool { !shown.isEmpty }
    }

    /// Pure: whether any field Allow would sign carries characters the owner cannot read as is.
    static func hasHiddenCharacters(_ preset: FloatPreset) -> Bool {
        signedFields(preset).contains(where: FloatAPIOwnerAsk.hides)
    }

    private static func signedFields(_ preset: FloatPreset) -> [String] {
        [preset.name, preset.command, preset.folder, preset.profileID ?? "", preset.client?.rawValue ?? ""]
    }

    /// The complete line both adoption paths review. Nil means it cannot be shown in full.
    static func adoptionLine(_ preset: FloatPreset) -> String? {
        guard !signedFields(preset).contains(where: {
            $0.utf16.count > FloatAPIOwnerAsk.shownLimit || FloatAPIOwnerAsk.hides($0)
        }) else { return nil }
        let line = "이름: \(FloatAPIOwnerAsk.oneLine(preset.name))"
            + " · 명령: \(preset.command.isEmpty ? "(셸만)" : FloatAPIOwnerAsk.oneLine(preset.command))"
            + " · 폴더: \(preset.folder.isEmpty ? "(홈)" : FloatAPIOwnerAsk.oneLine(preset.folder))"
            + " · 계정: \(preset.profileID.map(FloatAPIOwnerAsk.oneLine) ?? "(기본)")"
            + " · 클라이언트: \(preset.client?.rawValue ?? "(기본)")"
        return line.utf16.count <= FloatAPIOwnerAsk.summaryLimit ? line : nil
    }

    /// Pure: the first page for `presets`. Every field Allow signs is shown (name, command, folder, login,
    /// client), whole and on one line (newline ⏎, tab ⇥ via FloatAPIOwnerAsk.oneLine). A preset is never listed
    /// (counted in `refused`) when a field the owner cannot read as is (FloatAPIOwnerAsk.hides), is longer than
    /// shownLimit, or when its line alone is over summaryLimit.
    static func adoptionSheet(_ presets: [FloatPreset]) -> AdoptionSheet {
        var shown: [FloatPreset] = []
        var lines: [String] = []
        var total = 0
        var refused = 0
        var full = false
        for preset in presets {
            // A line that can never fit any page is refused, so it does not hold back the presets after it.
            guard let line = adoptionLine(preset) else {
                refused += 1
                continue
            }
            if full || shown.count >= adoptionMaxEntries { full = true; continue }
            guard total + line.utf16.count <= FloatAPIOwnerAsk.summaryLimit else { full = true; continue }
            total += line.utf16.count
            shown.append(preset)
            lines.append(line)
        }
        return AdoptionSheet(shown: shown, lines: lines, more: presets.count - shown.count - refused, refused: refused)
    }

    // MARK: No-key notice

    /// Set once the no-key notice was actually shown in this run.
    private(set) var keyMissingNotified = false
    /// Set once the `preset_key_missing` event was recorded in this run.
    private(set) var keyMissingRecorded = false
    /// One-shot wait for the first main window when the notice had no window to show on.
    private var keyMissingObserver: NSObjectProtocol?

    enum KeyMissingResult: Equatable {
        /// Nothing to tell (a key, no no-key preset, or already shown).
        case nothing
        case shown
        /// Needed but there was no window to show it on: try again later.
        case pending
    }

    /// Pure: show the no-key notice when some preset falls to the safe shape only for lack of a key,
    /// at most once per launch.
    static func keyMissingNotice(noKeyCount: Int, alreadyNotified: Bool) -> Bool {
        noKeyCount > 0 && !alreadyNotified
    }

    /// Once per launch: a non-blocking notice (no Allow) when presets open in the safe shape because the signing
    /// key could not be read, plus one `preset_key_missing` event. `show` returns false when there was no window
    /// to show on; the flag then stays down so a later call shows it. Main thread.
    @discardableResult
    func notifyKeyMissingIfNeeded(show: () -> Bool = FloatPresetStore.liveKeyMissingNotice) -> KeyMissingResult {
        let count = presets.filter { !isTrusted($0) && reasons[$0] == "no_key" }.count
        guard Self.keyMissingNotice(noKeyCount: count, alreadyNotified: keyMissingNotified) else { return .nothing }
        if !keyMissingRecorded {
            keyMissingRecorded = true
            if !FloatTerm.isUnitTestHost {
                FloatEvents.record("preset_key_missing", paneID: "", fields: ["count": count])
            }
        }
        guard show() else { return .pending }
        keyMissingNotified = true
        return .shown
    }

    /// App glue: the notice now, or once the first window becomes main (one observer, removed when it fires).
    func notifyKeyMissingWhenAWindowExists() {
        guard notifyKeyMissingIfNeeded() == .pending, keyMissingObserver == nil else { return }
        keyMissingObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if let observer = self.keyMissingObserver { NotificationCenter.default.removeObserver(observer) }
            self.keyMissingObserver = nil
            self.notifyKeyMissingWhenAWindowExists()
        }
    }

    static let keyMissingText = "서명 키를 못 읽어서 프리셋이 기본 모양으로 열려 / "
        + "The signing key could not be read, so presets open in the basic shape"

    /// An OK-only sheet on the main window; false (not shown) with no window — never a blocking modal.
    /// The unit-test host shows nothing and reports it shown, so it never waits for a window.
    static func liveKeyMissingNotice() -> Bool {
        guard !FloatTerm.isUnitTestHost else { return true }
        guard let window = NSApp.mainWindow ?? NSApp.keyWindow else { return false }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = keyMissingText
        alert.informativeText = "Keychain에서 컨트롤러 서명 키를 읽지 못했어. 프리셋은 `claude --resume <세션>` 모양으로만 열리고 폴더 자동 신뢰도 안 해. / "
            + "Floaterm could not read its signing key from the Keychain; presets open only as `claude --resume <session>`."
        alert.addButton(withTitle: "확인 / OK")
        alert.beginSheetModal(for: window) { _ in }
        return true
    }

    /// The controller has reviewed these exact values. Report success only after the MACs reach disk.
    func signUnverified(_ values: [FloatPreset]) -> Bool {
        guard let signingKey = key() else { return false }
        let pending = Set(unverifiedPresets())
        guard values.allSatisfy({ pending.contains($0) }) else { return false }
        return adopt(exactly: values, signingKey: signingKey) == values.count
    }

    /// Trusts the given values that are still in the list unchanged, and saves (signs) them. Returns how many.
    @discardableResult
    private func adopt(exactly values: [FloatPreset], signingKey: SymmetricKey? = nil) -> Int {
        let current = Set(presets)
        let still = values.filter { current.contains($0) && !Self.hasHiddenCharacters($0) }
        guard !still.isEmpty else { return 0 }
        let previousTrusted = trusted
        let previousReasons = reasons
        trusted.formUnion(still)
        for value in still { reasons[value] = nil }
        if !commit(presets, signingKey: signingKey), signingKey != nil {
            trusted = previousTrusted
            reasons = previousReasons
            return 0
        }
        return still.count
    }

    /// False when the file could not be saved (the in-memory list still has the preset).
    /// Every caller builds the preset in the app (UI, controller tools, onboarding, preset_save_session), so it is
    /// trusted and signed, unless a field has hidden characters (then it stays unsigned and opens in the safe shape).
    @discardableResult
    func add(_ preset: FloatPreset) -> Bool {
        // As in update(trusted: true): a value with characters the owner cannot read is never trusted or signed.
        if Self.hasHiddenCharacters(preset) {
            reasons[preset] = "unsigned"
        } else {
            trusted.insert(preset)
        }
        return commit(presets + [preset])
    }

    /// An owner edit establishes trust only when it changes a launch field the editor shows (command, folder,
    /// client); any other edit returns nil so `update` keeps the trust of the value it replaces.
    static func ownerEditTrust(previous: FloatPreset?, edited: FloatPreset) -> Bool? {
        guard let previous else { return nil }
        if previous.command != edited.command || previous.folder != edited.folder || previous.client != edited.client {
            return true
        }
        return nil
    }

    func ownerEdit(previous: FloatPreset, edited: FloatPreset) {
        guard previous.id == edited.id, let stored = presets.first(where: { $0.id == edited.id }) else { return }

        // Apply only the editor's changes so a stale snapshot cannot overwrite a session update.
        var merged = stored
        if previous.name != edited.name { merged.name = edited.name }
        if previous.profileID != edited.profileID { merged.profileID = edited.profileID }
        if previous.command != edited.command { merged.command = edited.command }
        if previous.folder != edited.folder { merged.folder = edited.folder }
        if previous.client != edited.client { merged.client = edited.client }

        // Newly trusted launch fields must match what the owner saw or edited.
        let launchFieldsMatch = Self.ownerEditTrust(previous: edited, edited: merged) == nil
        let trust = launchFieldsMatch ? Self.ownerEditTrust(previous: previous, edited: edited) : nil
        guard merged != stored || trust == true else { return }
        update(merged, trusted: trust)
    }

    /// `trusted`: true for an owner edit of a launch field in the preset editor (see ownerEdit) or a preset the
    /// app rebuilt from a live pane;
    /// nil (automatic updates such as session follow or login sync) keeps the trust of the value it replaces,
    /// so an unverified preset never becomes signed through them.
    func update(_ preset: FloatPreset, trusted explicit: Bool? = nil) {
        let previous = presets.first { $0.id == preset.id }
        // No update is trusted while any field has characters the editor does not reveal (bidi, zero-width,
        // controls): neither an owner edit nor an automatic one (session follow, login sync, preset_save_session
        // update_current). The preset stays in the safe shape and unsigned.
        let hidden = Self.hasHiddenCharacters(preset)
        if !hidden, explicit ?? previous.map(isTrusted) ?? false {
            trusted.insert(preset)
        } else if hidden {
            reasons[preset] = "unsigned"
        } else if let previous {
            reasons[preset] = reasons[previous]
        }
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
    private func commit(_ next: [FloatPreset], signingKey: SymmetricKey? = nil) -> Bool {
        presets = next
        trusted.formIntersection(next)
        reasons = reasons.filter { next.contains($0.key) }
        // Only trusted values get a MAC; an unverified preset is written back unsigned.
        let key = signingKey ?? key()
        let stored = next.map { preset in
            Stored(preset: preset, mac: isTrusted(preset) ? key.map { FloatPresetIntegrity.mac(preset, key: $0) } : nil)
        }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(stored).write(to: fileURL, options: .atomic)
            return true
        } catch {
            Self.logger.error("failed to save presets: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
