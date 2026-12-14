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
        case relativePath(String)
        case invalidPath(String)
        case missing(String)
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
        var config = FloatOwnerLinkConfig()
        var seen: Set<String> = []
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            guard parts.count == 2 else { return .failure(.badValue(key)) }
            // Keep non-ASCII whitespace and controls in path values for validation.
            let padding: CharacterSet = key == "send" || key == "inbox" ? CharacterSet(charactersIn: " ") : .whitespaces
            let value = parts[1].trimmingCharacters(in: padding)
            guard seen.insert(key).inserted else { return .failure(.badValue(key)) }
            if let error = config.apply(key: key, value: value) { return .failure(error) }
        }
        guard config.mode == .external else { return .success(config) }
        if config.send.isEmpty { return .failure(.missing("send")) }
        if config.inbox.isEmpty { return .failure(.missing("inbox")) }
        return .success(config)
    }

    private mutating func apply(key: String, value: String) -> ParseError? {
        switch key {
        case "mode":
            guard let mode = FloatOwnerLinkMode(rawValue: value.lowercased()) else { return .badValue(key) }
            self.mode = mode
        case "send", "inbox":
            if let error = Self.pathError(value, key: key) { return error }
            if key == "send" { send = value } else { inbox = value }
        case "owner_chat_id":
            guard Self.isChatID(value) else { return .badValue(key) }
            ownerChatID = value
        default:
            if let (_, path) = Self.arrayKeys.first(where: { $0.0 == key }) {
                guard let array = Self.stringArray(value) else { return .badValue(key) }
                self[keyPath: path] = array
            } else if let (_, path) = Self.fieldKeys.first(where: { $0.0 == key }) {
                guard Self.isFieldName(value) else { return .badValue(key) }
                fields[keyPath: path] = value
            } else {
                return .unknownKey(key)
            }
        }
        return nil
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

    /// FloatListGuard entries: every setting line plus a fingerprint of all of them, so any change
    /// (a removed owner filter too) needs the owner's yes. An empty file means the built-in bot.
    static func entries(_ text: String) -> [String] {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard !lines.isEmpty else { return [] }
        let print = String(FloatListGuard.hash(lines.joined(separator: "\n")).prefix(12))
        return lines + ["(설정 지문 / fingerprint \(print))"]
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
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              isCanonicalPath(path, checkParentIfMissing: key == "inbox") else { return .invalidPath(key) }
        return nil
    }

    private static func isCanonicalPath(_ path: String, checkParentIfMissing: Bool) -> Bool {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return strcmp(resolved, path) == 0
        }
        guard errno == ENOENT else { return false }

        // A dangling symlink still exists as a directory entry.
        var info = stat()
        guard lstat(path, &info) == -1, errno == ENOENT else { return false }
        guard checkParentIfMissing else { return true }

        let parent = (path as NSString).deletingLastPathComponent
        guard let resolved = realpath(parent, nil) else { return false }
        defer { free(resolved) }
        return strcmp(resolved, parent) == 0
    }

    static func isChatID(_ value: String) -> Bool {
        let digits = value.hasPrefix("-") ? value.dropFirst() : Substring(value)
        return !digits.isEmpty && digits.count <= 20 && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func isFieldName(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 64
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }
    }

    private static func stringArray(_ value: String) -> [String]? {
        guard let data = value.data(using: .utf8),
              let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any], array.count <= maxArgs else { return nil }
        let strings = array.compactMap { $0 as? String }
        guard strings.count == array.count,
              strings.allSatisfy({ $0.count <= maxArgLength && !$0.contains("\0") }) else { return nil }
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
