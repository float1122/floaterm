import Foundation

// Pure parts of the owner bot's external connection (FloatOwnerLink): the config file, the send
// command's output, inbox lines, the answer filter and the inbox tail. Nothing here runs a process.
//
// The external connection lets the owner reuse a messenger bridge they already run: Floaterm runs
// their send command (absolute path, argument array, question text on stdin, no shell) and reads
// the replies their program appends to an inbox JSONL file. An answer counts only when it replies
// to the message id the send command returned for that question.

enum FloatOwnerLinkMode: String, Equatable, CaseIterable {
    case builtin, external
}

/// Inbox JSONL field names.
struct FloatOwnerLinkFields: Equatable {
    var messageID = "message_id"
    var chatID = "chat_id"
    var text = "text"
    var replyTo = "reply_to"
    var webAppData = "web_app_data"
    var webAppDataData = "data"
    var webAppButtonText = "button_text"
}

/// `~/.config/floaterm/owner-link`: one `key = value` per line, `#` lines are comments. Arrays are
/// JSON arrays of strings. Unknown keys and bad values reject the whole file (fail closed).
struct FloatOwnerLinkConfig: Equatable {
    static let file = ".config/floaterm/owner-link"
    static let defaultJSONArgs = ["--json"]
    static let defaultButtonArgs = ["--webapp-button", "{label}", "{url}"]
    static let defaultRemoveKeyboardArgs = ["--remove-keyboard"]
    static let maxArgs = 32
    static let maxArgLength = 1024

    var mode: FloatOwnerLinkMode = .builtin
    var send = ""
    var sendArgs: [String] = []
    var jsonArgs = defaultJSONArgs
    var buttonArgs = defaultButtonArgs
    var removeKeyboardArgs = defaultRemoveKeyboardArgs
    var inbox = ""
    var ownerChatID: String?
    var fields = FloatOwnerLinkFields()

    enum ParseError: Error, Equatable {
        case unknownKey(String)
        case badValue(String)
        case invalidCharacter(String)
        case relativePath(String)
        case invalidPath(String)
        case pathMismatch(String, resolved: String)
        case pathUnavailable(String)
        case sendNotRegular
        case sendNotExecutable
        case missing(String)
        case unreadable

        var diagnostic: (key: String, code: String) {
            switch self {
            case .unknownKey: ("unknown", "unknown_key")
            case .badValue(let key): (key, "bad_value")
            case .invalidCharacter(let key): (key, "invalid_character")
            case .relativePath(let key): (key, "relative_path")
            case .invalidPath(let key): (key, "invalid_path")
            case .pathMismatch(let key, _): (key, "realpath_mismatch")
            case .pathUnavailable(let key): (key, "path_unavailable")
            case .sendNotRegular: ("send", "not_regular")
            case .sendNotExecutable: ("send", "not_executable")
            case .missing(let key): (key, "missing")
            case .unreadable: ("file", "unreadable")
            }
        }
    }

    /// Values for the settings form, including values that cannot be used as a live configuration.
    struct Inspection {
        var config = FloatOwnerLinkConfig()
        var invalidMode: String?
        var invalidArrays: [String: String] = [:]
        var refusals: [ParseError] = []
    }

    private static let fieldKeys: [(String, WritableKeyPath<FloatOwnerLinkFields, String>)] = [
        ("field.message_id", \.messageID), ("field.chat_id", \.chatID), ("field.text", \.text),
        ("field.reply_to", \.replyTo), ("field.web_app_data", \.webAppData),
        ("field.web_app_data.data", \.webAppDataData), ("field.web_app_data.button_text", \.webAppButtonText),
    ]

    private static let arrayKeys: [(String, WritableKeyPath<FloatOwnerLinkConfig, [String]>)] = [
        ("send_args", \.sendArgs), ("json_args", \.jsonArgs), ("button_args", \.buttonArgs),
        ("remove_keyboard_args", \.removeKeyboardArgs),
    ]

    static func parse(_ text: String) -> Result<FloatOwnerLinkConfig, ParseError> {
        let file = inspect(text)
        if let error = file.refusals.first { return .failure(error) }
        return .success(file.config)
    }

    static func inspect(_ text: String) -> Inspection {
        var file = Inspection()
        var seen: Set<String> = []
        for raw in lines(text) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let parts = raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let spelling = parts.first.map(String.init) ?? ""
            // A leading UTF-8 BOM is refused, but the draft can still recover the first setting.
            let keySpelling = spelling.unicodeScalars.first == "\u{FEFF}"
                ? String(spelling.unicodeScalars.dropFirst()) : spelling
            let key = keySpelling.trimmingCharacters(in: .whitespaces).lowercased()
            let known = isKnownKey(key)
            let invalid = hasRefusedCharacter(raw)
            if invalid { file.refusals.append(.invalidCharacter(known && !line.hasPrefix("#") ? key : "file")) }
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            guard known else {
                if !invalid { file.refusals.append(.unknownKey(key)) }
                continue
            }
            guard parts.count == 2, seen.insert(key).inserted else {
                if !invalid { file.refusals.append(.badValue(key)) }
                continue
            }
            // Keep controls in refused values so Settings can show and edit them.
            let padding: CharacterSet = key == "send" || key == "inbox" ? CharacterSet(charactersIn: " ")
                : invalid ? CharacterSet(charactersIn: " \t") : .whitespaces
            let value = parts[1].trimmingCharacters(in: padding)
            if let error = apply(key: key, value: value, to: &file), !invalid { file.refusals.append(error) }
        }
        if file.config.mode == .external {
            for key in ["send", "inbox"] where !seen.contains(key) { file.refusals.append(.missing(key)) }
        }
        return file
    }

    private static func isKnownKey(_ key: String) -> Bool {
        ["mode", "send", "inbox", "owner_chat_id"].contains(key)
            || arrayKeys.contains { $0.0 == key } || fieldKeys.contains { $0.0 == key }
    }

    private static func apply(key: String, value: String, to file: inout Inspection) -> ParseError? {
        switch key {
        case "mode":
            guard let mode = FloatOwnerLinkMode(rawValue: value.lowercased()) else {
                file.invalidMode = value
                return .badValue(key)
            }
            file.config.mode = mode
        case "send", "inbox":
            if key == "send" { file.config.send = value } else { file.config.inbox = value }
            return pathError(value, key: key)
        case "owner_chat_id":
            file.config.ownerChatID = value
            if !isChatID(value) { return .badValue(key) }
        default:
            if let (_, path) = arrayKeys.first(where: { $0.0 == key }) {
                guard let array = stringArray(value) else {
                    file.invalidArrays[key] = value
                    return .badValue(key)
                }
                file.config[keyPath: path] = array
                if array.contains(where: hasRefusedCharacter) { return .invalidCharacter(key) }
            } else if let (_, path) = fieldKeys.first(where: { $0.0 == key }) {
                file.config.fields[keyPath: path] = value
                if !isFieldName(value) { return .badValue(key) }
            }
        }
        return nil
    }

    /// Validate values before serializing can escape or split them.
    func inputError() -> ParseError? {
        let paths = [("send", send), ("inbox", inbox)]
        let scalars = paths + [("owner_chat_id", ownerChatID ?? "")]
            + Self.fieldKeys.map { key, path in (key, fields[keyPath: path]) }
        for (key, value) in scalars {
            if Self.hasRefusedCharacter(value) { return .invalidCharacter(key) }
            // Scalar settings must fit on one line; only arrays can escape a line break.
            if value.unicodeScalars.contains("\n") {
                return key == "send" || key == "inbox" ? .invalidPath(key) : .badValue(key)
            }
        }
        for (key, path) in Self.arrayKeys where self[keyPath: path].contains(where: Self.hasRefusedCharacter) {
            return .invalidCharacter(key)
        }
        for (key, path) in paths where !path.isEmpty {
            if let error = Self.pathError(path, key: key) { return error }
        }
        return nil
    }

    func resolvingPaths() -> Self? {
        var resolved = self
        for (key, path) in [("send", \Self.send), ("inbox", \Self.inbox)] where !self[keyPath: path].isEmpty {
            switch Self.pathError(self[keyPath: path], key: key) {
            case nil: break
            case .pathMismatch(_, let target): resolved[keyPath: path] = target
            default: return nil
            }
        }
        guard resolved != self, resolved.inputError() == nil,
              case .success = Self.parse(resolved.text()) else { return nil }
        return resolved
    }

    /// The file text for this config (Settings ▸ 오너 봇 저장).
    func text() -> String {
        var lines = ["# Floaterm owner bot connection (Settings ▸ 오너 봇)", "mode = \(mode.rawValue)"]
        if !send.isEmpty { lines.append("send = \(send)") }
        for (key, path) in Self.arrayKeys { lines.append("\(key) = \(Self.json(self[keyPath: path]))") }
        if !inbox.isEmpty { lines.append("inbox = \(inbox)") }
        if let ownerChatID { lines.append("owner_chat_id = \(ownerChatID)") }
        for (key, path) in Self.fieldKeys { lines.append("\(key) = \(fields[keyPath: path])") }
        return lines.joined(separator: "\n") + "\n"
    }

    func changedKeys(comparedTo saved: Self) -> [String] {
        var keys: [String] = []
        if mode != saved.mode { keys.append("mode") }
        if send != saved.send { keys.append("send") }
        if inbox != saved.inbox { keys.append("inbox") }
        if ownerChatID != saved.ownerChatID { keys.append("owner_chat_id") }
        keys += Self.arrayKeys.compactMap { key, path in
            self[keyPath: path] == saved[keyPath: path] ? nil : key
        }
        keys += Self.fieldKeys.compactMap { key, path in
            fields[keyPath: path] == saved.fields[keyPath: path] ? nil : key
        }
        return keys.sorted()
    }

    /// Arguments for a question: the send args, the button args (when a button is given) with
    /// `{label}` and `{url}` filled in, then the JSON args. Each stays one argument (no shell).
    func sendArguments(button: (label: String, url: String)?) -> [String] {
        var args = sendArgs
        if let button {
            args += buttonArgs.map {
                $0.replacingOccurrences(of: "{label}", with: button.label).replacingOccurrences(of: "{url}", with: button.url)
            }
        }
        return args + jsonArgs
    }

    /// Arguments that remove a question's button keyboard once it is answered.
    var removeKeyboardArguments: [String] { sendArgs + removeKeyboardArgs + jsonArgs }

    /// FloatListGuard entries: the displayed settings and a fingerprint of the original file bytes.
    static func entries(_ text: String) -> [String] {
        let fingerprint = FloatListGuard.hash(text).prefix(12)
        guard case .success = parse(text) else { return ["(owner-link refused · \(fingerprint))"] }
        let settings = lines(text)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard !settings.isEmpty else { return [] }
        return settings + ["(설정 지문 / fingerprint \(fingerprint))"]
    }

    /// Split only on LF, consuming a preceding CR only when it is part of CRLF.
    static func lines(_ text: String) -> [String] {
        let parts = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
        return parts.dropLast().map { String($0.last == "\r" ? $0.dropLast() : $0) }
            + parts.suffix(1).map(String.init)
    }

    private static func hasRefusedCharacter(_ value: String) -> Bool {
        var scalars = value.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            switch scalar.properties.generalCategory {
            case .control:
                if scalar == "\n" || scalar == "\t" { continue }
                if scalar == "\r", scalars.next() == "\n" { continue }
                return true
            case .format, .lineSeparator, .paragraphSeparator: return true
            default: break
            }
        }
        return false
    }

    // MARK: Values

    static func isAbsolutePath(_ value: String) -> Bool {
        value.hasPrefix("/") && !value.contains("\0") && value.count <= maxArgLength
    }

    static func pathError(_ path: String, key: String) -> ParseError? {
        guard !path.isEmpty else { return .badValue(key) }
        guard path.utf8.allSatisfy({ (0x20...0x7E).contains($0) }) else { return .invalidPath(key) }
        guard path.hasPrefix("/") else { return .relativePath(key) }
        guard isAbsolutePath(path),
              path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return .invalidPath(key) }
        var info = stat()
        if let resolved = resolvedPath(path) {
            if key == "send" {
                guard stat(resolved, &info) == 0 else { return .pathUnavailable(key) }
                guard (info.st_mode & S_IFMT) == S_IFREG else { return .sendNotRegular }
                guard access(resolved, X_OK) == 0 else { return .sendNotExecutable }
            }
            return resolved.utf8.elementsEqual(path.utf8) ? nil : .pathMismatch(key, resolved: resolved)
        }

        // A missing inbox is allowed under an existing canonical parent. A dangling link
        // still has a directory entry and is refused.
        guard key == "inbox", errno == ENOENT,
              lstat(path, &info) == -1, errno == ENOENT else { return .pathUnavailable(key) }
        let parent = (path as NSString).deletingLastPathComponent
        guard let resolved = resolvedPath(parent) else { return .pathUnavailable(key) }
        let target = (resolved as NSString).appendingPathComponent((path as NSString).lastPathComponent)
        return resolved.utf8.elementsEqual(parent.utf8) ? nil : .pathMismatch(key, resolved: target)
    }

    private static func resolvedPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingUTF8: resolved)
    }

    static func isChatID(_ value: String) -> Bool {
        let digits = value.hasPrefix("-") ? value.dropFirst() : Substring(value)
        return !digits.isEmpty && digits.count <= 20 && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func isFieldName(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 64
            && value.allSatisfy { $0.isLetter || $0.isNumber || "_-.".contains($0) }
    }

    private static func stringArray(_ value: String) -> [String]? {
        guard let data = value.data(using: .utf8),
              let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any], array.count <= maxArgs else { return nil }
        let strings = array.compactMap { $0 as? String }
        guard strings.count == array.count,
              strings.allSatisfy({ $0.count <= maxArgLength }) else { return nil }
        return strings
    }

    private static func json(_ array: [String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: array, options: [.withoutEscapingSlashes]) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Ids in send output and inbox lines: integers, or strings of digits. Booleans and fractions are not ids.
enum FloatOwnerLinkID {
    static func string(_ value: Any?) -> String? {
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let int = number.int64Value
            guard NSNumber(value: int) == number else { return nil }
            return String(int)
        }
        if let text = value as? String, FloatOwnerLinkConfig.isChatID(text) { return text }
        return nil
    }

    static func int(_ value: Any?) -> Int? { string(value).flatMap { Int($0) } }
}

/// What the send command printed with the JSON args: `{"message_id": …, "chat_id": …}` as its last
/// non-empty line.
struct FloatOwnerLinkSent: Equatable {
    static let maxOutputBytes = 64 * 1024

    let messageID: Int
    let chatID: String?

    static func parse(_ data: Data) -> FloatOwnerLinkSent? {
        guard data.count <= maxOutputBytes,
              let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
                .map({ $0.trimmingCharacters(in: .whitespaces) }).last(where: { !$0.isEmpty }),
              let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let id = FloatOwnerLinkID.int(object["message_id"]) else { return nil }
        return FloatOwnerLinkSent(messageID: id, chatID: FloatOwnerLinkID.string(object["chat_id"]))
    }
}

/// One inbox line, through the configured field names.
struct FloatOwnerLinkMessage: Equatable {
    static let maxLineBytes = 64 * 1024

    var messageID: Int?
    var chatID: String?
    var text: String?
    var replyTo: Int?
    var webAppData: String?
    var webAppButton: String?

    static func parse(_ line: String, fields: FloatOwnerLinkFields) -> FloatOwnerLinkMessage? {
        guard line.utf8.count <= maxLineBytes,
              let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return nil }
        let webApp = object[fields.webAppData] as? [String: Any]
        return FloatOwnerLinkMessage(
            messageID: FloatOwnerLinkID.int(object[fields.messageID]),
            chatID: FloatOwnerLinkID.string(object[fields.chatID]),
            text: object[fields.text] as? String,
            replyTo: FloatOwnerLinkID.int(object[fields.replyTo]),
            webAppData: webApp?[fields.webAppDataData] as? String,
            webAppButton: webApp?[fields.webAppButtonText] as? String)
    }

    /// The text, else the web app data, trimmed and capped. nil when empty. Data, never run.
    var answerText: String? {
        guard let raw = text ?? webAppData else { return nil }
        let trimmed = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(FloatOwnerBotFilter.maxReplyLength))
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum FloatOwnerLinkFilter {
    /// An answer only when the line replies to one of our question messages (`questions`: message id
    /// to the chat the send command reported, if any), from that chat, and from `ownerChatID` when
    /// the owner set that filter, with text.
    static func answer(_ message: FloatOwnerLinkMessage, ownerChatID: String?, questions: [Int: String?]) -> FloatOwnerBotAnswer? {
        guard let replyTo = message.replyTo, let questionChat = questions[replyTo] else { return nil }
        if let ownerChatID, message.chatID != ownerChatID { return nil }
        if let questionChat, message.chatID != questionChat { return nil }
        guard let text = message.answerText else { return nil }
        return FloatOwnerBotAnswer(questionMessageID: replyTo, text: text)
    }
}

/// Reads lines appended to the inbox after it was created. A shorter or replaced file is read
/// again from the start; a line without its newline waits; overlong lines are skipped.
///
/// The inbox counts only as a private file, like FloatWorkRoots.privateListText: opened with
/// O_NOFOLLOW (no symlink), a regular file owned by this user that group and others cannot write,
/// in a folder owned by this user that group and others cannot write. Otherwise nothing is read and
/// `refusal` says why.
struct FloatOwnerLinkTail {
    static let maxReadBytes = 1 << 20

    enum Refusal: String, Equatable {
        case symlink = "the inbox is a symbolic link"
        case notRegular = "the inbox is not a regular file"
        case notPrivate = "the inbox is not owned by this user or others can write it"
        case folderNotPrivate = "the inbox folder is not owned by this user or others can write it"
    }

    let url: URL
    private(set) var offset: UInt64
    private(set) var refusal: Refusal?
    private var fileID: UInt64?
    private var partial = Data()
    private var skipping = false

    init(url: URL) {
        self.url = url
        offset = 0
        switch Self.open(url) {
        case .open(let handle, let size, let id):
            try? handle.close()
            offset = size
            fileID = id
        case .refused(let why):
            // Lines already there stay old even if the file is made private later.
            refusal = why
            var info = stat()
            if lstat(url.path, &info) == 0 {
                offset = UInt64(info.st_size)
                fileID = UInt64(info.st_ino)
            }
        case .missing:
            break
        }
    }

    enum Opened {
        case missing
        case refused(Refusal)
        case open(FileHandle, size: UInt64, id: UInt64)
    }

    /// Opens `url` for reading when it is a private inbox (see the type's comment).
    static func open(_ url: URL) -> Opened {
        var folder = stat()
        let parent = url.deletingLastPathComponent().path
        guard stat(parent, &folder) == 0 else { return .missing }
        guard folder.st_uid == getuid(), (folder.st_mode & 0o022) == 0 else { return .refused(.folderNotPrivate) }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ELOOP ? .refused(.symlink) : .missing }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            return .missing
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            return .refused(.notRegular)
        }
        guard info.st_uid == getuid(), (info.st_mode & 0o022) == 0 else {
            close(fd)
            return .refused(.notPrivate)
        }
        return .open(FileHandle(fileDescriptor: fd, closeOnDealloc: true), size: UInt64(info.st_size), id: UInt64(info.st_ino))
    }

    mutating func next() -> [String] {
        let handle: FileHandle, size: UInt64, id: UInt64
        switch Self.open(url) {
        case .missing:
            // Gone: whatever appears later is new.
            reset()
            fileID = nil
            refusal = nil
            return []
        case .refused(let why):
            // Nothing is read; the position is kept so fixing the file does not replay old lines.
            refusal = why
            return []
        case .open(let h, let s, let i):
            (handle, size, id) = (h, s, i)
        }
        defer { try? handle.close() }
        refusal = nil
        if size < offset || (fileID != nil && fileID != id) { reset() }
        fileID = id
        guard size > offset else { return [] }
        let count = Int(min(size - offset, UInt64(Self.maxReadBytes)))
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.read(upToCount: count), !data.isEmpty else { return [] }
        offset += UInt64(data.count)
        return split(data)
    }

    private mutating func reset() {
        offset = 0
        partial = Data()
        skipping = false
    }

    private mutating func split(_ data: Data) -> [String] {
        partial.append(data)
        var lines: [String] = []
        while let newline = partial.firstIndex(of: 0x0A) {
            let line = partial.subdata(in: partial.startIndex..<newline)
            partial = partial.subdata(in: (newline + 1)..<partial.endIndex)
            if skipping {
                skipping = false
                continue
            }
            if line.count <= FloatOwnerLinkMessage.maxLineBytes, let text = String(data: line, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { lines.append(trimmed) }
            }
        }
        if partial.count > FloatOwnerLinkMessage.maxLineBytes {
            partial = Data()
            skipping = true
        }
        return lines
    }
}

enum FloatOwnerLinkError: Error, Equatable {
    case notAbsolute
    case notExecutable
    case launchFailed
    case timedOut
    case exit(Int32)
    case outputTooLarge
    case badOutput

    var describe: String {
        switch self {
        case .notAbsolute: "보내기 명령은 절대 경로여야 해"
        case .notExecutable: "보내기 명령이 없거나 실행 파일이 아니야"
        case .launchFailed: "보내기 명령을 시작하지 못했어"
        case .timedOut: "보내기 명령이 15초 안에 안 끝났어"
        case .exit(let status): "보내기 명령이 \(status) 로 끝났어"
        case .outputTooLarge: "보내기 명령 출력이 너무 커"
        case .badOutput: "보내기 명령 출력에 message_id JSON이 없어"
        }
    }
}
