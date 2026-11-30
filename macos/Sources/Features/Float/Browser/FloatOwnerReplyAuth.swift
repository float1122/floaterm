import CryptoKit
import Darwin
import Foundation
import OSLog
import Security

/// Checks that an owner reply in the floaterm-alert inbox really came from the relay.
///
/// The inbox (`~/.claude/channels/floaterm/inbox.jsonl`) is a plain file any process of the
/// user can append to, including a Claude in another pane. A reply there can approve a
/// permission dialog (`pane_prompt_ask_owner`) or steer a browser (`browser_owner_reply`),
/// so a line counts only when the relay signed it.
///
/// Protocol (`floaterm-reply-v1`):
/// - FloatTerm creates a per-install key the first time it asks the owner: 32 random bytes,
///   written as 64 lowercase hex characters to `~/Library/Application Support/FloatTerm/owner-reply.key`
///   (mode 0600, outside `~/.claude`). A key file readable by group or others is refused.
/// - The relay reads that key and, for every reply it appends to the inbox, adds
///   `"mac": hex(HMAC-SHA256(key, "floaterm-reply-v1\n<reply_to>\n<message_id>\n<text>"))`
///   where `reply_to` and `message_id` are the decimal integers in the same line and `text`
///   is the reply's UTF-8 text exactly as stored in `"text"`.
/// - The inbox file itself must be the user's own regular file with mode 0600 (no group or
///   other bits); otherwise nothing in it is read.
/// - Lines without a valid `mac`, or whose `reply_to`/`message_id`/`text` differ from what was
///   signed, are ignored (fail closed). A key that cannot be read or created means no reply counts.
enum FloatOwnerReplyAuth {
    private static let logger = Logger(subsystem: "do.float.term", category: "owner-ask")

    static let version = "floaterm-reply-v1"
    static let keyByteCount = 32

    static var keyURL: URL {
        FloatPaths.supportDirectory.appendingPathComponent("owner-reply.key")
    }

    // MARK: Key

    /// The install's reply key, created (0600) when missing. nil when it cannot be read or
    /// created, or when the existing file is readable by group/others or is not a valid key.
    static func loadOrCreateKey(at url: URL = keyURL) -> SymmetricKey? {
        if let key = readKey(at: url) { return key }
        guard !FileManager.default.fileExists(atPath: url.path) else {
            logger.error("owner reply key refused (not private or not a 64-hex key)")
            return nil
        }
        return createKey(at: url) ? readKey(at: url) : nil
    }

    /// The existing key, only from a private regular file owned by the user.
    static func readKey(at url: URL) -> SymmetricKey? {
        guard isPrivateFile(url), let text = try? String(contentsOf: url, encoding: .utf8),
              let bytes = hexBytes(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              bytes.count == keyByteCount else { return nil }
        return SymmetricKey(data: bytes)
    }

    /// Writes a new random key with O_EXCL and mode 0600, so it is never briefly readable
    /// and an existing file is never replaced.
    private static func createKey(at url: URL) -> Bool {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var bytes = [UInt8](repeating: 0, count: keyByteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return false }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            logger.error("owner reply key could not be created (errno \(errno, privacy: .public))")
            return false
        }
        defer { close(fd) }
        let line = Array((hex(Data(bytes)) + "\n").utf8)
        return line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } == line.count
    }

    // MARK: Signing (pure, tested)

    static func signedText(replyTo: Int, messageID: Int, text: String) -> Data {
        Data("\(version)\n\(replyTo)\n\(messageID)\n\(text)".utf8)
    }

    /// The `mac` value the relay writes for this reply.
    static func mac(replyTo: Int, messageID: Int, text: String, key: SymmetricKey) -> String {
        hex(Data(HMAC<SHA256>.authenticationCode(for: signedText(replyTo: replyTo, messageID: messageID, text: text), using: key)))
    }

    /// True when the inbox entry carries a valid `mac` over its reply_to, message_id and text.
    static func isAuthentic(_ entry: [String: Any], key: SymmetricKey) -> Bool {
        guard let replyTo = (entry["reply_to"] as? NSNumber)?.intValue,
              let messageID = (entry["message_id"] as? NSNumber)?.intValue,
              let text = entry["text"] as? String,
              let macHex = entry["mac"] as? String,
              let mac = hexBytes(macHex) else { return false }
        // Constant-time comparison inside CryptoKit.
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: signedText(replyTo: replyTo, messageID: messageID, text: text), using: key)
    }

    // MARK: Inbox

    /// The inbox text, or "" when the file is missing or not private to the user.
    static func readInbox(at url: URL = FloatOwnerAsk.inboxURL) -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "" }
        guard isPrivateFile(url) else {
            logger.error("owner reply inbox ignored: not a private (0600) file of this user")
            return ""
        }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    /// A regular file (not a symlink) owned by this user with no group/other permission bits.
    static func isPrivateFile(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG && info.st_uid == getuid() && (info.st_mode & 0o077) == 0
    }

    // MARK: Hex

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func hexBytes(_ text: String) -> Data? {
        let chars = Array(text.utf8)
        guard !chars.isEmpty, chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var index = 0
        while index < chars.count {
            guard let high = nibble(chars[index]), let low = nibble(chars[index + 1]) else { return nil }
            out.append(high << 4 | low)
            index += 2
        }
        return out
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}
