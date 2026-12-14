import AppKit
import CryptoKit
import Foundation
import OSLog
import Security

/// What the owner confirmed for one trust list: the content in use and contents they declined.
struct FloatListPinState: Codable, Equatable {
    var confirmedHash: String?
    var confirmedText: String?
    var declinedHashes: [String] = []
}

/// Where a list's confirmed state lives. The app keeps it in the Keychain; tests use memory.
protocol FloatListPinStore: AnyObject {
    /// nil when nothing is stored or the stored state cannot be trusted.
    func load() -> FloatListPinState?
    func save(_ state: FloatListPinState)
}

/// Pins a trust list file (`~/.config/floaterm/work-roots`) to content the
/// owner confirmed in the app. Any process of the user can write the file, so a change only takes
/// effect after one in-app confirmation listing the added entries. Until then (and after a "no")
/// the last confirmed content stays in use, or nothing when none was ever confirmed. The same
/// content is never asked about twice: an allowed one is remembered as confirmed, a declined one
/// by its hash. Removing entries needs no question unless the list requires an exact pin. Thread-safe.
final class FloatListGuard {
    enum Decision: Equatable {
        /// Use this content; when `newState` is set, store it (accepted without a question).
        case use(String, newState: FloatListPinState?)
        /// The content added entries the owner has not confirmed: use `fallback` and ask.
        case ask(fallback: String, added: [String], hash: String)
    }

    enum Confirmation: String {
        case approved, declined, unverified
    }

    typealias Confirm = (_ name: String, _ added: [String], _ answer: @escaping (Confirmation) -> Void) -> Void

    enum FileRead {
        case missing
        case refused
        case text(String)
    }

    let name: String
    private let store: FloatListPinStore
    private let readFile: () -> FileRead
    private let entries: (String) -> [String]
    private let confirm: Confirm
    private let exact: Bool
    private let now: () -> Date
    private let lock = NSLock()
    private var state: FloatListPinState?
    private var loaded = false
    /// One question per list at a time: while it is open, later changes wait (no alert flood).
    private var asking = false
    private var pinRevision = 0
    private var lastDeclineAt: Date?
    private var lastUnverifiedAt: Date?
    /// After a "no", new content is not asked about for this long (it stays unused meanwhile), so a
    /// program rewriting the file cannot keep raising alerts.
    static let cooldownAfterDecline: TimeInterval = 10 * 60
    static let cooldownAfterUnverified: TimeInterval = 120

    convenience init(name: String, store: FloatListPinStore, readFile: @escaping () -> String?,
                     entries: @escaping (String) -> [String], confirm: @escaping Confirm,
                     exact: Bool = false,
                     now: @escaping () -> Date = Date.init) {
        self.init(name: name, store: store, read: { readFile().map(FileRead.text) ?? .missing },
                  entries: entries, confirm: confirm, exact: exact, now: now)
    }

    init(name: String, store: FloatListPinStore, read: @escaping () -> FileRead,
         entries: @escaping (String) -> [String], confirm: @escaping Confirm,
         exact: Bool = false,
         now: @escaping () -> Date = Date.init) {
        self.name = name
        self.store = store
        self.readFile = read
        self.entries = entries
        self.confirm = confirm
        self.exact = exact
        self.now = now
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Pure: what to use for the file's `text` (nil when missing) given the confirmed `state`.
    static func decide(text: String?, state: FloatListPinState, exact: Bool = false,
                       entries: (String) -> [String]) -> Decision {
        let confirmed = state.confirmedText ?? ""
        let listed = text.map(entries) ?? []
        guard let text, !listed.isEmpty else {
            // Nothing listed is always safe; forget a confirmed list that is gone.
            let cleared = FloatListPinState(confirmedHash: nil, confirmedText: nil, declinedHashes: state.declinedHashes)
            return .use(text ?? "", newState: state.confirmedHash == nil ? nil : cleared)
        }
        let digest = hash(text)
        if digest == state.confirmedHash { return .use(text, newState: nil) }
        if state.declinedHashes.contains(digest) { return .use(confirmed, newState: nil) }
        if exact { return .ask(fallback: confirmed, added: entries(text), hash: digest) }
        let known = Set(entries(confirmed))
        let added = listed.filter { !known.contains($0) }
        guard !added.isEmpty else {
            // Only removals (or comments): less trust, accepted as is.
            var next = state
            next.confirmedHash = digest
            next.confirmedText = text
            return .use(text, newState: next)
        }
        return .ask(fallback: confirmed, added: added, hash: digest)
    }

    /// The list content to use now. May raise one confirmation for new content (not waited for).
    func current() -> String {
        switch readFile() {
        case .missing:
            return current(text: nil)
        case .refused:
            // A refusal leaves the pin untouched and does not ask for approval.
            return ""
        case .text(let raw):
            return current(text: raw)
        }
    }

    /// Evaluates the same snapshot the caller will use, without re-reading its file.
    func current(text: String?) -> String {
        lock.lock()
        loadIfNeeded()
        let decision = Self.decide(text: text, state: state ?? FloatListPinState(), exact: exact, entries: entries)
        switch decision {
        case .use(let content, let newState):
            if let newState {
                state = newState
                store.save(newState)
            }
            lock.unlock()
            return content
        case .ask(let fallback, let added, let hash):
            let time = now()
            let declineCooling = lastDeclineAt.map { time.timeIntervalSince($0) < Self.cooldownAfterDecline } ?? false
            let unverifiedCooling = lastUnverifiedAt.map { time.timeIntervalSince($0) < Self.cooldownAfterUnverified } ?? false
            let first = !asking && !declineCooling && !unverifiedCooling
            if first { asking = true }
            let revision = pinRevision
            lock.unlock()
            if first, let text {
                confirm(name, added) { [weak self] answer in
                    guard let self else { return }
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    self.asking = false
                    guard self.pinRevision == revision else { return }
                    self.record(answer, text: text, hash: hash)
                }
            }
            return fallback
        }
    }

    /// Marks `text` as confirmed: the owner wrote it in the app (e.g. Settings ▸ 오너 봇 저장).
    func pin(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        pinRevision += 1
        record(.approved, text: text, hash: Self.hash(text))
    }

    /// Whether `text` is the confirmed content (no question is raised).
    func isPinned(_ text: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        return state?.confirmedHash == Self.hash(text)
    }

    /// Call with `lock` held.
    private func loadIfNeeded() {
        guard !loaded else { return }
        state = store.load()
        loaded = true
    }

    /// Call with `lock` held.
    private func record(_ answer: Confirmation, text: String, hash: String) {
        if answer == .unverified {
            lastUnverifiedAt = now()
            return
        }
        if answer == .declined { lastDeclineAt = now() }
        var next = state ?? FloatListPinState()
        if answer == .approved {
            next.confirmedHash = hash
            next.confirmedText = text
            next.declinedHashes.removeAll { $0 == hash }
        } else if !next.declinedHashes.contains(hash) {
            // Bounded: only recent declines are kept.
            next.declinedHashes = Array((next.declinedHashes + [hash]).suffix(32))
        }
        state = next
        store.save(next)
    }
}

// MARK: The app's guards

extension FloatListGuard {
    private static let logger = Logger(subsystem: "do.float.term", category: "trust-list")

    /// `~/.config/floaterm/work-roots` for the user's real home.
    static let workRoots = FloatListGuard.forFile(FloatWorkRoots.listFile, name: "work-roots",
                                                  entries: FloatWorkRoots.roots(fromList:))

    /// `~/.config/floaterm/owner-link`: the owner bot's external connection (FloatOwnerLink).
    static let ownerLink = FloatListGuard(
        name: "owner-link", store: FloatKeychainListPinStore(name: "owner-link"),
        read: { FloatOwnerLinkStore.readForApproval(FloatOwnerLinkStore.url) }, entries: FloatOwnerLinkConfig.entries,
        confirm: { name, added, answer in
            askOwnerInApp(name, added,
                          title: "오너 봇 외부 연결 설정이 바뀌었어요. 허용할까요? / The owner bot connection changed. Allow it?",
                          answer)
        })

    static let workRootsTitle = "새 신뢰 경로가 추가됐어요. 허용할까요?"

    private static func forFile(_ relativePath: String, name: String, entries: @escaping (String) -> [String],
                                title: String = workRootsTitle) -> FloatListGuard {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(relativePath)
        return FloatListGuard(name: name, store: FloatKeychainListPinStore(name: name),
                              readFile: { FloatWorkRoots.privateListText(url) },
                              entries: entries, confirm: { askOwnerInApp($0, $1, title: title, $2) })
    }

    /// One alert on the main thread listing the added entries. Never shown in the unit-test host,
    /// where the question just stays open (the new content stays unused).
    static func askOwnerInApp(_ name: String, _ added: [String], title: String = workRootsTitle,
                              details: String = "추가된 항목",
                              _ answer: @escaping (Confirmation) -> Void) {
        guard !FloatTerm.isUnitTestHost else { return }
        logger.notice("trust list \(name, privacy: .public) changed: asking the owner")
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = "~/.config/floaterm/\(name)의 \(details):\n\n"
                + added.map { "• \($0)" }.joined(separator: "\n")
                + "\n\n직접 추가한 게 아니면 거부하세요. 거부하면 이 내용은 다시 묻지 않아요."
            alert.alertStyle = .warning
            NSApp.activate(ignoringOtherApps: true)
            alert.addButton(withTitle: "거부")
            alert.addButton(withTitle: "허용")
            let complete: (Confirmation) -> Void = { result in
                logger.notice("trust list \(name, privacy: .public) change \(result.rawValue, privacy: .public)")
                answer(result)
            }
            switch alert.runModal() {
            case .alertFirstButtonReturn: ownerAnswer(false, name: name, complete)
            case .alertSecondButtonReturn: ownerAnswer(true, name: name, complete)
            default: complete(.unverified)
            }
        }
    }

    /// The alert's answer as the owner's: a pane's child can press 「허용」 through Accessibility, so a yes counts
    /// only after Touch ID or the Mac password (FloatOwnerPresenceGate). An unverified yes can be asked again
    /// after the cooldown.
    static func ownerAnswer(_ yes: Bool, name: String, presence: FloatOwnerPresence = FloatOwnerPresenceGate.shared,
                            _ answer: @escaping (Confirmation) -> Void) {
        guard yes else { return answer(.declined) }
        presence.verify(reason: "신뢰 목록(\(name)) 변경을 허용하려면 본인 확인이 필요해") { result in
            answer(result == .approved ? .approved : .unverified)
        }
    }
}

/// A list's confirmed state as a generic password in the login Keychain whose access list trusts
/// only FloatTerm (checked on every load, FloatKeychainAccessCheck). Another program cannot quietly mark
/// content confirmed; an item whose access list is wider is ignored (everything is asked again).
final class FloatKeychainListPinStore: FloatListPinStore {
    static let defaultService = "do.float.term.list-pin"
    private static let logger = Logger(subsystem: "do.float.term", category: "trust-list")

    let item: FloatKeychainSecretStore

    init(name: String, service: String = defaultService) {
        item = FloatKeychainSecretStore(service: service, account: name, label: "Floaterm trust list pin")
    }

    private var isOwnItem: Bool {
        FloatKeychainAccessCheck.accessIsTrusted(item.access(), selfApp: FloatKeychainAccessCheck.selfApp)
    }

    func load() -> FloatListPinState? {
        guard case .found(let data) = item.read() else { return nil }
        guard isOwnItem else {
            Self.logger.error("trust list pin ignored: its Keychain item (service \(self.item.service, privacy: .public), account \(self.item.account, privacy: .public)) can be read or changed by other programs; delete it in Keychain Access")
            return nil
        }
        return try? JSONDecoder().decode(FloatListPinState.self, from: data)
    }

    func save(_ state: FloatListPinState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        switch item.read() {
        case .missing:
            if case .failed(let status) = item.add(data) {
                Self.logger.error("trust list pin could not be stored (status \(status, privacy: .public))")
            }
        case .found where !isOwnItem:
            // Someone else's item (wider access list): replace it with a self-only one.
            item.delete()
            if case .failed(let status) = item.add(data) {
                Self.logger.error("trust list pin could not replace a foreign Keychain item (status \(status, privacy: .public))")
            }
        case .found:
            guard FloatKeychainGate.allow() else { return }
            let status = SecItemUpdate(item.baseQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status != errSecSuccess {
                Self.logger.error("trust list pin could not be updated (status \(status, privacy: .public))")
            }
        case .failed(let status):
            Self.logger.error("trust list pin unreadable (status \(status, privacy: .public))")
        }
    }
}

// MARK: Alternate engine command pins

extension FloatAltEngine {
    private struct Commands: Codable {
        let name: String
        let enabled: Bool
        let attachArgv: [String]?
        let jobArgv: [String]?
        let verifyArgv: [String]?
        let statusCommand: String?
    }

    static let commandPin = makeCommandPin(store: FloatKeychainListPinStore(name: "alt-engines.json")) { name, commands, answer in
        FloatListGuard.askOwnerInApp(name, commands, title: "대체 엔진 설정이 바뀌었어요. 이 명령을 허용할까요?",
                                     details: "엔진 이름과 명령", answer)
    }

    static func makeCommandPin(store: FloatListPinStore, confirm: @escaping FloatListGuard.Confirm) -> FloatListGuard {
        // Treat the whole command snapshot as one entry so any change requires explicit approval.
        FloatListGuard(name: "alt-engines.json", store: store, readFile: { nil }, entries: { [$0] },
                       confirm: { name, entries, answer in
            let commands = entries.first.flatMap { try? JSONDecoder().decode([Commands].self, from: Data($0.utf8)) } ?? []
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let lines = commands.compactMap { try? encoder.encode($0) }.map { data in
                String(decoding: data, as: UTF8.self).unicodeScalars.map { scalar in
                    let text = String(scalar)
                    return FloatPaneResume.hasControlCharacters(text) ? String(format: "<U+%04X>", scalar.value) : text
                }.joined()
            }
            confirm(name, lines, answer)
        }, exact: true)
    }

    static func commandContent(_ engines: [Engine]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(engines.map {
            Commands(name: $0.name, enabled: $0.enabled, attachArgv: $0.attachArgv, jobArgv: $0.jobArgv,
                     verifyArgv: $0.verifyArgv, statusCommand: $0.statusCommand)
        }), as: UTF8.self)
    }

    static func requireConfirmation(_ engines: [Engine], pin: FloatListGuard = commandPin) throws {
        let content = try commandContent(engines)
        guard !pin.isPinned(content) else { return }
        _ = pin.current(text: content)
        throw ConfigError.unconfirmed
    }

    /// Tool entry point. All status commands use the same snapshot that passed the pin check.
    static func configuredInfo(from url: URL = file, status: Bool, pin: FloatListGuard = commandPin,
                               run: (String) -> String) throws -> String {
        let engines = try loadChecked(from: url)
        if status, engines.contains(where: { $0.enabled && $0.statusCommand?.isEmpty == false }) {
            try requireConfirmation(engines, pin: pin)
        }
        return info(engines: engines, status: status, run: run)
    }
}
