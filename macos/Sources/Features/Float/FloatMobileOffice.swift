import Darwin
import Foundation

/// The phone's 3D office page (`GET /v1/office`, `POST /v1/office/act`, MOBILE-PROTOCOL.md §10.15). Pure checks:
/// file safety, act parsing, agent-map resolution, the decision log, choice matching and the per-device act
/// limit. The server extension at the bottom wires them to the existing pane send and to-do paths and to the
/// optional decision command (a setting; without it decide, withdraw and note answer `not_found`).
enum FloatMobileOffice {
    static let maxOfficeBytes = 192 * 1024
    static let maxActBytes = 4 * 1024
    static let maxText = 500
    /// Matches the to-do store (`FloatTodoRules.maxTitle`).
    static let maxTitle = 200
    static let maxChoice = 30
    /// The option label the phone's confirm sheet showed (decide). Same cap as the phone's shown labels.
    static let maxLabel = 200
    /// The `generatedAt` of the office the phone's sheet was built from (ISO 8601).
    static let maxGeneratedAt = 40
    /// An act built from an office older than this is `stale` (the collector rewrites office.json every 30 s).
    static let maxActAge: TimeInterval = 10 * 60
    /// An act whose office claims to be from further ahead than this is `stale`.
    static let maxActSkew: TimeInterval = 60
    static let actsPerMinute = 20
    /// Overrides the office folder in debug builds only (tests, development).
    static let directoryEnvironmentKey = "FLOATTERM_OFFICE_DIR"

    /// Whether `directoryEnvironmentKey` is read at all: debug (and test) builds only, never in release.
    #if DEBUG
    static let allowsDirectoryOverride = true
    #else
    static let allowsDirectoryOverride = false
    #endif

    /// `~/Library/Application Support/FloatTerm/office`, written by an external collector (launchd).
    static var defaultDirectory: URL {
        directory(environment: ProcessInfo.processInfo.environment, home: FileManager.default.homeDirectoryForCurrentUser,
                  allowOverride: allowsDirectoryOverride)
    }

    /// The office folder for `environment` and `home`. `allowOverride` false: `FLOATTERM_OFFICE_DIR` is ignored.
    static func directory(environment: [String: String], home: URL, allowOverride: Bool) -> URL {
        if allowOverride, let raw = environment[directoryEnvironmentKey], !raw.isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        return home.appendingPathComponent("Library/Application Support/FloatTerm/office", isDirectory: true)
    }

    static func officeFile(in directory: URL) -> URL { directory.appendingPathComponent("office.json") }
    /// Private: never sent to the phone.
    static func agentMapFile(in directory: URL) -> URL { directory.appendingPathComponent("agent-map.json") }

    enum ReadError: String, Error, Equatable {
        case failed
        case tooLarge = "too_large"
        /// No office.json yet: no collector writes the office folder (`GET /v1/office` answers 404).
        case notConnected = "not_connected"
    }

    enum ActError: String, Error, Equatable {
        case invalid
        case notFound = "not_found"
        case rateLimited = "rate_limited"
        case denied
        case secretLike = "secret_like"
        case remoteHostUnknown = "remote_host_unknown"
        case remoteUnreachable = "remote_unreachable"
        /// The phone acted on an office or option label that no longer matches (too old, from the future, or the
        /// log's label differs from the one the sheet showed).
        case stale
        case failed

        var status: Int {
            switch self {
            case .invalid, .secretLike: 400
            case .notFound, .remoteHostUnknown: 404
            case .rateLimited: 429
            case .denied: 409
            case .stale: 409
            case .failed: 500
            case .remoteUnreachable: 503
            }
        }
    }

    enum Act: Equatable {
        case order(agentID: String, session: String, text: String)
        case todo(agentID: String, session: String, title: String)
        /// `label` = the option label the phone's confirm sheet showed; must equal the log's label for `choice`.
        case decide(id: String, choice: String, label: String)
        /// The owner cancels an open decision (closed with `withdrawAnswer`).
        case withdraw(id: String)
        /// The owner's own words to the session that filed the decision.
        case note(id: String, text: String)
        /// The owner's own words to whoever holds a blocked to-do (`id` = the to-do's id).
        case blockedNote(id: String, text: String)

        static let kinds: Set<String> = ["order", "todo", "decide", "withdraw", "note", "blocked_note"]

        var kind: String {
            switch self {
            case .order: "order"
            case .todo: "todo"
            case .decide: "decide"
            case .withdraw: "withdraw"
            case .note: "note"
            case .blockedNote: "blocked_note"
            }
        }
    }

    /// The fixed answer a withdrawn decision is closed with (`<command> resolve -- <id> 오너 취소(폰)`).
    static let withdrawAnswer = "오너 취소(폰)"
    /// The answer prefix of a decision closed by the owner's note; also the event's `choice` (never the text).
    static let noteAnswerPrefix = "오너 의견으로 답함"

    /// What the filing session's pane sees before the owner's note.
    static func noteHeader(id: String) -> String { "[오너 의견 · 결정 \(id)]" }

    /// The answer the decision is closed with after the note went into a live pane.
    static func noteAnswer(_ text: String) -> String { noteAnswerPrefix + ": " + text }

    /// What the holder's pane sees before the owner's note on a blocked to-do.
    static func blockedNoteHeader(id: String) -> String { "[오너 의견 · 막힘 \(id)]" }

    /// The live pane of the session that filed a decision (the log's `session` value): exactly one pane whose
    /// role is `session`, else exactly one whose sessionName is `session`. Exact match only; two matches or none
    /// → nil (never guess: the note would land in the wrong session). Rows without a valid paneID are skipped.
    static func paneForSession(_ session: String, panes: [[String: Any]]) -> String? {
        guard !session.isEmpty else { return nil }
        let valid = panes.compactMap { row -> (id: String, row: [String: Any])? in
            guard let id = row["paneID"] as? String, FloatMobileText.isValidPaneID(id) else { return nil }
            return (id, row)
        }
        let byRole = valid.filter { $0.row["role"] as? String == session }
        if !byRole.isEmpty { return byRole.count == 1 ? byRole[0].id : nil }
        let byName = valid.filter { $0.row["sessionName"] as? String == session }
        return byName.count == 1 ? byName[0].id : nil
    }

    /// A to-do id as the store writes it (`UUID().uuidString`): exactly 36 ASCII characters, uppercase hex in
    /// 8-4-4-4-12 groups. Matched exactly, never as a prefix.
    static func isValidTodoID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if [8, 13, 18, 23].contains(index) {
                guard byte == 0x2D else { return false }
            } else {
                guard (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) else { return false }
            }
        }
        return true
    }

    /// What `deliver` did with a note: sent into a live pane, or held as a to-do because none was found.
    enum NoteDelivery: Equatable {
        case sent
        case held
        case refused(ActError)
    }

    /// A parsed act with the `generatedAt` of the office the phone's confirm sheet was built from.
    struct SignedAct: Equatable {
        let act: Act
        let generatedAt: String
        var clientId: String? = nil
    }

    // MARK: Files

    /// Reads a regular file without following a symlink at its path (O_NOFOLLOW, then fstat on the open descriptor,
    /// so the checked file is the one read). `ownerOnly`: mode exactly 0600 and owned by this user.
    static func readFile(_ url: URL, cap: Int, ownerOnly: Bool) -> Result<Data, ReadError> {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return .failure(.failed) }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return .failure(.failed) }
        if ownerOnly {
            guard (info.st_mode & mode_t(0o7777)) == mode_t(0o600), info.st_uid == getuid() else { return .failure(.failed) }
        }
        guard info.st_size <= off_t(cap) else { return .failure(.tooLarge) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count <= cap {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return .failure(.failed)
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        guard data.count <= cap else { return .failure(.tooLarge) }
        return .success(data)
    }

    /// A regular file (not a symlink), mode 0600, owned by this user, at most `cap` bytes, holding a JSON object.
    /// Returns the bytes unchanged.
    static func readJSONObjectFile(_ url: URL, cap: Int = maxOfficeBytes) -> Result<Data, ReadError> {
        switch readFile(url, cap: cap, ownerOnly: true) {
        case .failure(let error): return .failure(error)
        case .success(let data):
            guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return .failure(.failed) }
            return .success(data)
        }
    }

    /// office.json bytes, unchanged, after `readJSONObjectFile`. Nothing at the path (no collector yet) →
    /// `notConnected`; anything else unusable stays `failed`.
    static func officeBytes(directory: URL) -> Result<Data, ReadError> {
        let file = officeFile(in: directory)
        var info = stat()
        if lstat(file.path, &info) != 0, errno == ENOENT { return .failure(.notConnected) }
        return readJSONObjectFile(file)
    }

    // MARK: Text and ids

    /// Trimmed, visible one-line text. Unsafe scalars are refused before any delivery.
    static func cleanText(_ raw: String, limit: Int = maxText) -> String? {
        guard !raw.unicodeScalars.contains(where: FloatNudgeGate.isUnsafe) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard (1...limit).contains(trimmed.count) else { return nil }
        return trimmed
    }

    /// `^mac-[0-9a-f]{8}$`, ASCII only.
    static func isValidAgentID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard bytes.count == 12, id.hasPrefix("mac-") else { return false }
        return bytes[4...].allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// A decision id: 1–8 characters of `[0-9A-Za-z-]` (6 today), never starting with `-` (it would read as
    /// a CLI option). Matched exactly, never as a prefix.
    static func isValidDecisionID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard (1...8).contains(bytes.count), bytes.first != 0x2D else { return false }
        return bytes.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D }
    }

    // MARK: Act body

    /// The act's kind for the audit line when the body may be invalid: one of the known kinds, else "unknown".
    static func peekKind(_ body: Data) -> String {
        guard body.count <= maxActBytes, let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let kind = object["kind"] as? String, Act.kinds.contains(kind) else { return "unknown" }
        return kind
    }

    /// Opened office act. Order and todo accept a clientId; old apps may omit it. Decide's payload includes label.
    static func parseAct(_ body: Data) -> Result<SignedAct, ActError> {
        guard !body.isEmpty, body.count <= maxActBytes,
              let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let kind = object["kind"] as? String,
              Set(object.keys).subtracting(["clientId"]) == ["kind", "payload", "generatedAt"],
              let payload = object["payload"] as? [String: Any],
              let generatedAt = object["generatedAt"] as? String, isGeneratedAt(generatedAt) else { return .failure(.invalid) }
        let clientId = object["clientId"] as? String
        if object["clientId"] != nil {
            guard kind == "order" || kind == "todo", let clientId, FloatMobileChat.isValidClientID(clientId) else {
                return .failure(.invalid)
            }
        }
        switch kind {
        case "order", "todo":
            let textKey = kind == "order" ? "text" : "title"
            guard Set(payload.keys) == ["agentId", "session", textKey],
                  let agentID = payload["agentId"] as? String, isValidAgentID(agentID),
                  let session = payload["session"] as? String,
                  let raw = payload[textKey] as? String,
                  let text = cleanText(raw, limit: kind == "order" ? maxText : maxTitle) else { return .failure(.invalid) }
            return .success(SignedAct(act: kind == "order" ? .order(agentID: agentID, session: session, text: text)
                                                           : .todo(agentID: agentID, session: session, title: text),
                                      generatedAt: generatedAt, clientId: clientId))
        case "decide":
            guard Set(payload.keys) == ["id", "choice", "label"],
                  let id = payload["id"] as? String, isValidDecisionID(id),
                  let choice = payload["choice"] as? String, (1...maxChoice).contains(choice.count),
                  !choice.unicodeScalars.contains(where: FloatNudgeGate.isUnsafe),
                  let rawLabel = payload["label"] as? String,
                  let label = cleanText(rawLabel, limit: maxLabel) else { return .failure(.invalid) }
            return .success(SignedAct(act: .decide(id: id, choice: choice, label: label), generatedAt: generatedAt))
        case "withdraw":
            guard Set(payload.keys) == ["id"],
                  let id = payload["id"] as? String, isValidDecisionID(id) else { return .failure(.invalid) }
            return .success(SignedAct(act: .withdraw(id: id), generatedAt: generatedAt))
        case "note", "blocked_note":
            let note = kind == "note"
            guard Set(payload.keys) == ["id", "text"],
                  let id = payload["id"] as? String, note ? isValidDecisionID(id) : isValidTodoID(id),
                  let raw = payload["text"] as? String,
                  let text = cleanText(raw) else { return .failure(.invalid) }
            return .success(SignedAct(act: note ? .note(id: id, text: text) : .blockedNote(id: id, text: text),
                                      generatedAt: generatedAt))
        default:
            return .failure(.invalid)
        }
    }

    /// 1...`maxGeneratedAt` scalars, no control characters, no outer spaces, and an ISO 8601 date-time.
    static func isGeneratedAt(_ text: String) -> Bool {
        guard (1...maxGeneratedAt).contains(text.unicodeScalars.count), !text.unicodeScalars.contains(where: FloatNudgeGate.isUnsafe),
              text.trimmingCharacters(in: .whitespaces) == text else { return false }
        return isoDate(text) != nil
    }

    /// ISO 8601 internet date-time, with or without fractional seconds.
    static func isoDate(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }

    /// `generatedAt` parses as ISO 8601 (with or without fractional seconds) and lies within
    /// `now - maxActAge ... now + maxActSkew`. Equality with the current office.json is not required.
    static func isFresh(_ generatedAt: String, now: Date) -> Bool {
        guard isGeneratedAt(generatedAt), let date = isoDate(generatedAt) else { return false }
        let age = now.timeIntervalSince(date)
        return age <= maxActAge && -age <= maxActSkew
    }

    // MARK: Agent map

    /// agentId → paneID through agent-map.json (same file checks; its generatedAt must equal office.json's),
    /// then the pane must be live now.
    static func resolvePane(agentID: String, directory: URL, livePaneIDs: [String]) -> Result<String, ActError> {
        guard case .success(let officeData) = readJSONObjectFile(officeFile(in: directory)),
              let office = (try? JSONSerialization.jsonObject(with: officeData)) as? [String: Any] else { return .failure(.failed) }
        return resolvePane(agentID: agentID, office: office, directory: directory, livePaneIDs: livePaneIDs)
    }

    static func resolvePane(agentID: String, office: [String: Any], directory: URL,
                            livePaneIDs: [String]) -> Result<String, ActError> {
        guard case .success(let mapData) = readJSONObjectFile(agentMapFile(in: directory)),
              let map = (try? JSONSerialization.jsonObject(with: mapData)) as? [String: Any] else { return .failure(.failed) }
        guard let generated = office["generatedAt"] as? String, !generated.isEmpty,
              map["generatedAt"] as? String == generated,
              let agents = map["agents"] as? [String: Any],
              let paneID = agents[agentID] as? String, FloatMobileText.isValidPaneID(paneID),
              livePaneIDs.contains(paneID) else { return .failure(.notFound) }
        return .success(paneID)
    }

    // MARK: decide (the optional decision command and its log)

    static let maxDecisionLogBytes = 8 * 1024 * 1024
    /// UserDefaults: absolute path of the decision command (a `~/` prefix is expanded). Unset = no decisions.
    static let decisionCLIKey = "officeDecisionCommand"
    /// UserDefaults: the decision log the command appends to (a `~/` prefix is expanded). Unset = `defaultDecisionLog`.
    static let decisionLogKey = "officeDecisionLog"

    /// Appended by the decision command, compacted by the office resolver.
    static var defaultDecisionLog: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FloatTerm/office-decisions.jsonl")
    }

    /// The configured decision command: an absolute path after `~/` expansion, run with a fixed argv, no shell.
    /// There is no built-in default; unset, empty or relative → nil.
    static func decisionCLI(_ defaults: UserDefaults = .standard) -> String? {
        guard let raw = defaults.string(forKey: decisionCLIKey)?.trimmingCharacters(in: .whitespaces),
              !raw.isEmpty else { return nil }
        let path = (raw as NSString).expandingTildeInPath
        return path.hasPrefix("/") ? path : nil
    }

    /// The configured decision log, else `defaultDecisionLog`.
    static func decisionLog(_ defaults: UserDefaults = .standard) -> URL {
        guard let raw = defaults.string(forKey: decisionLogKey)?.trimmingCharacters(in: .whitespaces),
              !raw.isEmpty else { return defaultDecisionLog }
        let path = (raw as NSString).expandingTildeInPath
        return path.hasPrefix("/") ? URL(fileURLWithPath: path) : defaultDecisionLog
    }

    struct LoggedDecision: Equatable {
        let id: String
        /// Original positions; nil = an unusable entry (its letter stays taken).
        let options: [String?]
        var resolved: Bool
    }

    private struct DecisionEntry {
        var decision: LoggedDecision
        let session: String?
        var lines: Data
        let order: Int
    }

    static func readDecisionLog(_ url: URL, cap: Int = maxDecisionLogBytes) -> Result<[String: LoggedDecision], ReadError> {
        replayDecisionLog(url, cap: cap).map { $0.mapValues(\.decision) }
    }

    static func replayDecisionLog(_ url: URL, cap: Int = maxDecisionLogBytes)
        -> Result<[String: (decision: LoggedDecision, session: String?)], ReadError> {
        readFile(url, cap: cap, ownerOnly: true).map { data in
            var items: [String: DecisionEntry] = [:]
            for (index, line) in data.split(separator: 0x0A).enumerated() {
                replayLine(line, index: index, keepLines: false, items: &items)
            }
            return items.mapValues { ($0.decision, $0.session) }
        }
    }

    private static func replayLine(_ line: Data, index: Int, keepLines: Bool, items: inout [String: DecisionEntry]) {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let op = object["op"] as? String, let id = object["id"] as? String else { return }
        switch op {
        case "add":
            let options = (object["options"] as? [Any] ?? []).map { item -> String? in
                guard let label = item as? String, !label.trimmingCharacters(in: .whitespaces).isEmpty,
                      !label.unicodeScalars.contains(where: FloatNudgeGate.isUnsafe) else { return nil }
                return label
            }
            let session = (object["session"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            items[id] = DecisionEntry(decision: LoggedDecision(id: id, options: options, resolved: false),
                                      session: session, lines: keepLines ? line + Data([0x0A]) : Data(), order: index)
        case "resolve":
            items[id]?.decision.resolved = true
            items[id]?.lines = Data()
        case "msg":
            if keepLines, items[id]?.decision.resolved == false {
                items[id]?.lines.append(line)
                items[id]?.lines.append(0x0A)
            }
        default: break
        }
    }

    /// Replay an oversized log in chunks and keep the current adds and message lines for open decisions.
    /// The decision command is not assumed to share a lock. Keep the old inode in the archive, and check for outside writes
    /// before replacement, so a racing append still has a copy even if it misses the compacted log.
    private static func rotateDecisionLog(_ url: URL) -> Result<[String: DecisionEntry], ReadError> {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return .failure(.failed) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var original = stat()
        guard fstat(fd, &original) == 0, original.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              original.st_mode & 0o7777 == 0o600, original.st_uid == getuid() else { return .failure(.failed) }
        var items: [String: DecisionEntry] = [:]
        var line = Data()
        var index = 0
        var oversized = false
        var bytesLeft = Int(original.st_size)
        do {
            while bytesLeft > 0, let chunk = try file.read(upToCount: min(bytesLeft, 64 * 1024)), !chunk.isEmpty {
                bytesLeft -= chunk.count
                var start = chunk.startIndex
                while start < chunk.endIndex {
                    let newline = chunk[start...].firstIndex(of: 0x0A)
                    let end = newline ?? chunk.endIndex
                    oversized = oversized || line.count + end - start > maxDecisionLogBytes
                    if !oversized { line.append(contentsOf: chunk[start..<end]) }
                    guard let newline else { break }
                    if !oversized { replayLine(line, index: index, keepLines: true, items: &items) }
                    line.removeAll(keepingCapacity: true)
                    oversized = false
                    index += 1
                    start = newline + 1
                }
            }
            guard bytesLeft == 0 else { return .failure(.failed) }
            if !oversized, !line.isEmpty { replayLine(line, index: index, keepLines: true, items: &items) }
            var compacted = Data()
            for item in items.values.sorted(by: { $0.order < $1.order }) where !item.decision.resolved {
                compacted.append(item.lines)
            }
            guard compacted.count < original.st_size else { return .success(items) }
            let archive = url.appendingPathExtension("1")
            let staged = url.appendingPathExtension(UUID().uuidString)
            try FloatClaudeBridge.writeAtomically(compacted, to: staged, permissions: 0o600)
            var current = stat()
            guard lstat(url.path, &current) == 0, current.st_ino == original.st_ino, current.st_dev == original.st_dev,
                  current.st_uid == getuid(), current.st_mode == original.st_mode,
                  current.st_size == original.st_size, current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
                  current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
                  Darwin.renamex_np(staged.path, url.path, UInt32(RENAME_SWAP)) == 0 else {
                Darwin.unlink(staged.path)
                return .failure(.failed)
            }
            // The old log now lives at staged. Leave it there for recovery if archiving fails.
            guard Darwin.rename(staged.path, archive.path) == 0 else { return .failure(.failed) }
            return .success(items)
        } catch {
            return .failure(.failed)
        }
    }

    /// Unicode scalars of an option label the office collector shows: at most the first 30.
    static let shownLabelScalars = 30

    /// Whether `phone` (the label the phone's sheet showed) names `log` (the decision log's label). The collector
    /// shows an option as the trimmed label cut to its first 30 Unicode scalars, trimmed again. A safe full or
    /// 30-scalar trimmed label can match. The command gets the exact, untrimmed log label.
    static func labelMatches(log: String, phone: String) -> Bool {
        guard !phone.isEmpty, !log.unicodeScalars.contains(where: FloatNudgeGate.isUnsafe) else { return false }
        let full = log.trimmingCharacters(in: .whitespaces)
        var cut = String.UnicodeScalarView()
        cut.append(contentsOf: full.unicodeScalars.prefix(shownLabelScalars))
        let shown = String(cut).trimmingCharacters(in: .whitespaces)
        return phone == full || phone == shown
    }

    /// The label `choice` names. A single lowercase letter a–z is a position letter (a = index 0 of the original
    /// array) and must land on a kept option; anything else must be the exact label of exactly one kept option.
    /// nil = no match, an empty slot, a shared label, or a decision without options (free text).
    static func matchChoice(_ decision: LoggedDecision, _ choice: String) -> String? {
        let kept = decision.options.compactMap { $0 }
        guard !kept.isEmpty else { return nil }
        let scalars = Array(choice.unicodeScalars)
        if scalars.count == 1, (0x61...0x7A).contains(scalars[0].value) {
            let index = Int(scalars[0].value - 0x61)
            guard index < decision.options.count else { return nil }
            return decision.options[index]
        }
        let matches = kept.filter { $0 == choice }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Serializes the log replay, possible compaction, and CLI invocation within the app.
    final class DecisionResolver {
        typealias Runner = ([String]) -> Int32

        private static let lock = NSLock()

        let log: URL
        let cli: String
        let runner: Runner
        let cap: Int
        /// Test seam for external changes before the one replay in the lock.
        var beforeRead: (() -> Void)?

        init(log: URL, cli: String, cap: Int = maxDecisionLogBytes, runner: @escaping Runner) {
            self.log = log
            self.cli = cli
            self.cap = cap
            self.runner = runner
        }

        private func withOpen<T>(id: String, _ body: (LoggedDecision, String?) -> Result<T, ActError>) -> Result<T, ActError> {
            guard FloatMobileOffice.isValidDecisionID(id) else { return .failure(.invalid) }
            Self.lock.lock()
            defer { Self.lock.unlock() }
            beforeRead?()
            var items = FloatMobileOffice.replayDecisionLog(log, cap: cap)
            if case .failure(.tooLarge) = items {
                items = FloatMobileOffice.rotateDecisionLog(log).map { $0.mapValues { ($0.decision, $0.session) } }
            }
            guard case .success(let decisions) = items else { return .failure(.failed) }
            guard let item = decisions[id], !item.decision.resolved else { return .failure(.notFound) }
            return body(item.decision, item.session)
        }

        private func close(id: String, answer: String) -> Result<String, ActError> {
            // End options so values like "-h" stay positional.
            runner([cli, "resolve", "--", id, answer]) == 0 ? .success(answer) : .failure(.failed)
        }

        func resolve(id: String, choice: String, label: String) -> Result<String, ActError> {
            withOpen(id: id) { decision, _ in
                // Older argparse drops a second "--" even after the option terminator.
                guard let answer = FloatMobileOffice.matchChoice(decision, choice), answer != "--" else {
                    return .failure(.invalid)
                }
                guard FloatMobileOffice.labelMatches(log: answer, phone: label) else { return .failure(.stale) }
                return close(id: id, answer: answer)
            }
        }

        func withdraw(id: String) -> Result<String, ActError> {
            withOpen(id: id) { _, _ in close(id: id, answer: FloatMobileOffice.withdrawAnswer) }
        }

        /// A held or refused note leaves the decision open.
        func note(id: String, text: String,
                  deliver: (_ session: String?) -> NoteDelivery) -> Result<NoteDelivery, ActError> {
            guard FloatMobileOffice.cleanText(text) == text else { return .failure(.invalid) }
            return withOpen(id: id) { _, session in
                switch deliver(session) {
                case .refused(let error): return .failure(error)
                case .held: return .success(.held)
                case .sent: return close(id: id, answer: FloatMobileOffice.noteAnswer(text)).map { _ in .sent }
                }
            }
        }
    }

    /// Runs the decision command: absolute executable path, fixed arguments, no shell, inherited environment, output
    /// discarded (never logged). Returns the exit status, or -1 when it cannot start or runs past `timeout`.
    static func runCLI(_ argv: [String], timeout: TimeInterval = 10) -> Int32 {
        guard let path = argv.first, path.hasPrefix("/") else { return -1 }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = Array(argv.dropFirst())
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return -1 }
        guard done.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 1)
            }
            return -1
        }
        return process.terminationStatus
    }

    // MARK: Rate limit

    /// At most `limit` acts per device in a sliding `window`.
    final class RateLimiter {
        let limit: Int
        let window: TimeInterval
        private let lock = NSLock()
        private var acts: [String: [Date]] = [:]

        init(limit: Int = FloatMobileOffice.actsPerMinute, window: TimeInterval = 60) {
            self.limit = limit
            self.window = window
        }

        func allow(device: String, now: Date) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            // Drop every device's old acts so the table never grows.
            acts = acts.compactMapValues { times in
                let recent = times.filter { now.timeIntervalSince($0) < window }
                return recent.isEmpty ? nil : recent
            }
            let recent = acts[device] ?? []
            guard recent.count < limit else { return false }
            acts[device] = recent + [now]
            return true
        }
    }
}

// MARK: Server

extension FloatMobileServer {
    /// `POST /v1/office/act`. Runs only after every signature check passed with the bio key. Every act, accepted or
    /// refused, leaves one `mobile_office_act` line (kind, a checked agentId or decision id, result code), never text.
    func officeActAnswer(_ body: Data, device: String, now: Date) -> (status: Int, body: [String: Any]) {
        let by = "mobile:" + String(device.prefix(8))
        var kind = FloatMobileOffice.peekKind(body)
        var target: String?
        var reservedKey: String?
        /// `held`: a note kept as a to-do because no live pane took it (200 {ok, held}, result "held").
        func finish(_ error: FloatMobileOffice.ActError?, held: Bool = false, duplicate: Bool = false) -> (status: Int, body: [String: Any]) {
            if let reservedKey {
                if error == nil { sentBook.confirm(reservedKey, now: env.now()) } else { sentBook.release(reservedKey) }
            }
            var fields: [String: Any] = ["by": by, "kind": kind,
                                         "result": error?.rawValue ?? (duplicate ? "duplicate" : held ? "held" : "ok")]
            if let target { fields["target"] = target }
            env.record("mobile_office_act", fields)
            guard let error else {
                var answer = ["ok": true]
                if held { answer["held"] = true }
                if duplicate { answer["duplicate"] = true }
                return (200, answer)
            }
            return (error.status, ["ok": false, "error": error.rawValue])
        }
        guard officeLimiter.allow(device: device, now: now) else { return finish(.rateLimited) }
        let act: FloatMobileOffice.Act
        let generatedAt: String
        let clientId: String?
        switch FloatMobileOffice.parseAct(body) {
        case .failure(let error): return finish(error)
        case .success(let parsed):
            act = parsed.act
            generatedAt = parsed.generatedAt
            clientId = parsed.clientId
        }
        kind = act.kind
        switch act {
        case .order(let agentID, _, _), .todo(let agentID, _, _): target = agentID
        case .decide(let id, _, _), .withdraw(let id), .note(let id, _), .blockedNote(let id, _): target = id
        }
        if let clientId {
            let key = "office|\(device)|\(kind)|\(clientId)"
            switch sentBook.reserve(key, now: now) {
            case .sent: return finish(nil, duplicate: true)
            case .inFlight: return finish(.denied)
            case .reserved: reservedKey = key
            }
        }
        // The phone's sheet was built from an office too old (or from the future): nothing runs.
        guard FloatMobileOffice.isFresh(generatedAt, now: now) else { return finish(.stale) }
        switch act {
        case .order(let agentID, _, let text), .todo(let agentID, _, let text):
            switch officeTarget(agentID) {
            case .failure(let error): return finish(error)
            case .success(.remote(let role)):
                return finish(officeRelay(role: role, kind: kind, text: text, now: now))
            case .success(.pane(let paneID)):
                if kind == "order" {
                    let answer = commandAnswer("pane_send", paneID: paneID, payload: ["text": text], device: device)
                    switch answer.status {
                    case 200: return finish(nil)
                    case 400: return finish(.invalid)
                    case 404: return finish(.notFound)
                    case 403, 409: return finish(.denied)
                    default: return finish(.failed)
                    }
                }
                guard let todos = env.todos else { return finish(.failed) }
                switch todos.add(title: text, forPane: paneID, device: device, now: now) {
                case .created:
                    env.record("mobile_todo_added", ["by": by, "titleLength": text.count])
                    return finish(nil)
                case .notFound: return finish(.notFound)
                case .invalid: return finish(.invalid)
                case .failed: return finish(.failed)
                }
            }
        case .decide(let id, let choice, let label):
            // No decision command configured: a fixed refusal, nothing is read or run.
            guard let cli = env.officeDecisionCLI else { return finish(.notFound) }
            let resolver = FloatMobileOffice.DecisionResolver(log: env.officeDecisionLog, cli: cli,
                                                              runner: env.officeDecisionRunner)
            switch resolver.resolve(id: id, choice: choice, label: label) {
            case .failure(let error): return finish(error)
            case .success(let label):
                // The CLI got the exact label; the event text goes through the same secret mask as other phone text.
                let shown = String(FloatMobileText.redact(label, scrub: env.scrub).text.unicodeScalars.prefix(FloatMobileOffice.maxLabel))
                env.record("decision_answered", ["id": id, "source": "phone-3d", "choice": shown])
                return finish(nil)
            }
        case .withdraw(let id):
            guard let cli = env.officeDecisionCLI else { return finish(.notFound) }
            let resolver = FloatMobileOffice.DecisionResolver(log: env.officeDecisionLog, cli: cli,
                                                              runner: env.officeDecisionRunner)
            switch resolver.withdraw(id: id) {
            case .failure(let error): return finish(error)
            case .success(let answer):
                env.record("decision_answered", ["id": id, "source": "phone-3d", "choice": answer])
                return finish(nil)
            }
        case .note(let id, let text):
            guard let cli = env.officeDecisionCLI else { return finish(.notFound) }
            let resolver = FloatMobileOffice.DecisionResolver(log: env.officeDecisionLog, cli: cli,
                                                              runner: env.officeDecisionRunner)
            let header = FloatMobileOffice.noteHeader(id: id)
            let result = resolver.note(id: id, text: text) { session in
                // Where it goes comes from the decision log, never the request.
                if let session, let paneID = FloatMobileOffice.paneForSession(session, panes: env.panes()) {
                    let sent = officeNoteSend(paneID: paneID, header: header, text: text, device: device)
                    // The pane closed between lookup and send: hold the words instead of losing them.
                    if sent != .refused(.notFound) { return sent }
                }
                // No live pane: keep the words as a to-do for the controller (a session name is not a to-do assignee).
                return officeNoteHold(title: header, detail: text, for: .controller, device: device, now: now)
            }
            switch result {
            case .failure(let error): return finish(error)
            case .success(.held): return finish(nil, held: true)
            case .success:
                // The event names the fixed prefix only, never the owner's text.
                env.record("decision_answered", ["id": id, "source": "phone-3d", "choice": FloatMobileOffice.noteAnswerPrefix])
                return finish(nil)
            }
        case .blockedNote(let id, let text):
            guard let todos = env.todos else { return finish(.failed) }
            // Where it goes comes from the to-do, never the request. The blocked to-do itself is never changed.
            guard case .found(let assignee) = todos.blocked(id: id) else { return finish(.notFound) }
            let header = FloatMobileOffice.blockedNoteHeader(id: id)
            var delivery: FloatMobileOffice.NoteDelivery = .refused(.notFound)
            if let paneID = todos.livePane(for: assignee) {
                delivery = officeNoteSend(paneID: paneID, header: header, text: text, device: device)
            }
            // No live pane, or it closed between lookup and send: hold the words instead of losing them.
            if delivery == .refused(.notFound) {
                // A session ends with its Claude: its note goes to the controller. Anyone else keeps it.
                let holder: FloatTodoAssignee
                switch assignee {
                case .session?, nil: holder = .controller
                case let other?: holder = other
                }
                delivery = officeNoteHold(title: header, detail: text, for: holder, device: device, now: now)
            }
            switch delivery {
            case .sent: return finish(nil)
            case .held: return finish(nil, held: true)
            case .refused(let error): return finish(error)
            }
        }
    }

    /// A note into a live pane: header, one space, the owner's text, through the same gate, event and outcome as
    /// `POST /v1/panes/{id}/send` (as `order`).
    private func officeNoteSend(paneID: String, header: String, text: String,
                                device: String) -> FloatMobileOffice.NoteDelivery {
        let answer = commandAnswer("pane_send", paneID: paneID, payload: ["text": header + " " + text], device: device)
        switch answer.status {
        case 200: return .sent
        case 400: return .refused(.invalid)
        case 404: return .refused(.notFound)
        case 403, 409: return .refused(.denied)
        default: return .refused(.failed)
        }
    }

    /// A note no live pane took, kept as a to-do for `holder`. No to-do store → failed (nothing is lost silently).
    private func officeNoteHold(title: String, detail: String, for holder: FloatTodoAssignee,
                                device: String, now: Date) -> FloatMobileOffice.NoteDelivery {
        guard let todos = env.todos else { return .refused(.failed) }
        switch todos.hold(title: title, detail: detail, for: holder, device: device, now: now) {
        case .created: return .held
        case .invalid: return .refused(.invalid)
        case .notFound, .failed: return .refused(.failed)
        }
    }

    private enum OfficeTarget {
        case pane(String)
        case remote(String)
    }

    /// Remote identity comes from the collector's office and the registered host, never from the phone's session.
    private func officeTarget(_ agentID: String) -> Result<OfficeTarget, FloatMobileOffice.ActError> {
        guard case .success(let data) = FloatMobileOffice.officeBytes(directory: env.officeDirectory),
              let office = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .failure(.failed) }
        let offices = office["offices"] as? [[String: Any]] ?? []
        let matches = offices.flatMap { room in
            (room["agents"] as? [[String: Any]] ?? []).filter { $0["id"] as? String == agentID }.map { (room, $0) }
        }
        guard matches.count <= 1 else { return .failure(.notFound) }
        if let (room, agent) = matches.first, room["id"] as? String == "mini" {
            guard room["online"] as? Bool != false else { return .failure(.remoteUnreachable) }
            guard let role = agent["role"] as? String ?? agent["session"] as? String ?? agent["name"] as? String,
                  FloatRemoteHosts.isValidRole(role) else { return .failure(.remoteHostUnknown) }
            return .success(.remote(role))
        }
        let live = env.panes().compactMap { $0["paneID"] as? String }
        return FloatMobileOffice.resolvePane(agentID: agentID, office: office, directory: env.officeDirectory, livePaneIDs: live).map(OfficeTarget.pane)
    }

    private func officeRelay(role: String, kind: String, text: String, now: Date) -> FloatMobileOffice.ActError? {
        let config = env.remoteHosts()
        guard let host = config.host(forRole: role), host.os == .macos, host.hasRelay else { return .remoteHostUnknown }
        guard FloatSecretDetector.rule(text) == nil, env.scrub(text) == text else { return .secretLike }
        let header = kind == "todo" ? "[오너 할 일 → \(role)]" : "[오너 → \(role)]"
        return deliverHubRemote(role: role, header: header, text: text, config: config, now: now) ? nil : .remoteUnreachable
    }
}
