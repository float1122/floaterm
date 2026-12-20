import Foundation

// Rooms: the phone's room list and the shared internal-address mask.

extension FloatMobileText {
    /// `/<prefix>/<name>`, the name only (the rest of the path stays). Right after a quote the name runs to the
    /// closing quote or the next `/`, spaces included. Unquoted it runs to whitespace or a delimiter, shell-escaped
    /// characters (`\ `) included, and a trailing `.`, `!` or `?` is left as text. Not decidable: an unquoted,
    /// unescaped space ends the name (`/Users/Avery Lee/x` keeps `Lee`), because `/` also appears in ordinary words
    /// after a path. macOS and Linux account names cannot contain spaces; only hand-made folders and volumes can.
    /// Case-sensitive, so URL paths such as `/api/users/42` stay.
    private static func unixNamePattern(_ prefix: String) -> String {
        let stop = #"\s/\\"'\x60<>|;:,()\[\]{}"#
        return #"(?<=")/"# + prefix + #"/[^"/\r\n]+(?=["/])|(?<=')/"# + prefix + #"/[^'/\r\n]+(?=['/])|/"# + prefix
            + #"/(?:\\.|[^"# + stop + #"])*(?:\\.|[^"# + stop + #".!?])"#
    }
    private static let internalHomePath = try! NSRegularExpression(pattern: unixNamePattern("(?:Users|home)"))
    private static let internalVolumePath = try! NSRegularExpression(pattern: unixNamePattern("Volumes"))
    /// `X:\Users\<name>`, the name only. Windows profile names can hold spaces and `'`, never `\ / : * ? " < > |`.
    /// Quoted: to the closing quote or `\`. Unquoted and followed by `\`: everything up to it (spaces included, at
    /// most 64 characters, no `,;()[]{}`). Unquoted at the end of a path: up to whitespace, so in
    /// `C:\Users\Avery Lee now` the `Lee` stays (not decidable from the following words).
    private static let internalWindowsHomePath: NSRegularExpression = {
        let forbidden = #"\\/:*?"<>|\r\n"#
        let prose = #",;()\[\]{}\x60"#
        let prefix = #"[A-Z]:\\Users\\"#
        return try! NSRegularExpression(pattern: #"(?i)(?<=")"# + prefix + #"[^"# + forbidden + #"]+(?=["\\])"#
            + #"|(?<=')"# + prefix + #"[^'"# + forbidden + #"]+(?=['\\])"#
            + #"|\b"# + prefix + #"[^"# + forbidden + prose + #"]{1,64}(?=\\)"#
            + #"|\b"# + prefix + #"[^\s"# + forbidden + prose + #"]*[^\s"# + forbidden + prose + #".!']"#)
    }()
    /// `localhost:<port>` and `127.0.0.1:<port>`, with an optional http(s) scheme.
    private static let internalLocalURL = try! NSRegularExpression(
        pattern: #"(?i)(?:https?://)?(?:localhost|127\.0\.0\.1):[0-9]{1,5}(?![0-9])"#)
    /// Bounded parts (local ≤ 64, domain ≤ 253, top level ≤ 63) and a start only where a local part can begin: an
    /// unbounded pattern went back to every start of a long line with no `@` (O(n²), seconds on 16 KiB).
    private static let internalEmail = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,253}\.[A-Za-z]{2,63}"#)
    /// Host names under private suffixes (tailnet, mDNS, home and corporate networks).
    private static let internalHost = try! NSRegularExpression(
        pattern: #"(?i)(?<![A-Za-z0-9.-])(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+(?:ts\.net|localdomain|local|lan|internal|corp|home\.arpa)(?![A-Za-z0-9-])"#)
    /// Candidates only: four parts of 1-3 digits, then an optional dotted port (`10.0.0.5.22`, as BSD netstat and
    /// tcpdump print `host.port`). `isIPv4` checks the first four values are 0-255, leading zeros allowed
    /// (so `010.000.000.001` and `1.2.3.4.5` are masked while `1.2.3.400` and `v2.0.1` stay).
    private static let internalIPv4 = try! NSRegularExpression(
        pattern: #"(?<![0-9.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?:\.[0-9]{1,5})?(?![0-9])"#)
    /// Candidates only: hex groups joined by 2 or more colons. `isIPv6` decides (so `12:30:45` stays).
    private static let internalIPv6 = try! NSRegularExpression(
        pattern: #"(?<![0-9A-Za-z:.])[0-9A-Fa-f]{0,4}(?::[0-9A-Fa-f]{0,4}){2,7}(?![0-9A-Za-z:])"#)

    /// Internal addresses on top of `redact`: IPv4, IPv6, emails, private host names, local URLs with a port, and
    /// volume paths and user-home prefixes. Shared by the alerts store and the rooms.
    static func redactInternal(_ text: String, mask: String = FloatMobileText.mask) -> String {
        var out = replacing(internalVolumePath, in: text, with: mask)
        out = replacing(internalHomePath, in: out, with: "~")
        out = replacing(internalWindowsHomePath, in: out, with: "~")
        for regex in [internalLocalURL, internalEmail, internalHost] {
            out = replacing(regex, in: out, with: mask)
        }
        out = replacing(internalIPv4, in: out, with: mask, when: isIPv4)
        return replacing(internalIPv6, in: out, with: mask, when: isIPv6)
    }

    /// The first four parts' values are 0-255 (a fifth part is a port).
    private static func isIPv4(_ candidate: String) -> Bool {
        let parts = candidate.split(separator: ".", omittingEmptySubsequences: false)
        return (4...5).contains(parts.count)
            && parts.prefix(4).allSatisfy { part in Int(part).map { (0...255).contains($0) } ?? false }
    }

    /// Bytes that may hold invalid UTF-8: replaced with U+FFFD first, then masked.
    static func redactInternal(_ bytes: Data, mask: String = FloatMobileText.mask) -> String {
        redactInternal(String(decoding: bytes, as: UTF8.self), mask: mask)
    }

    /// A `::` shortening, a hex letter or the full eight groups, and at least one hex digit: times such as
    /// `12:30:45` are not addresses.
    private static func isIPv6(_ candidate: String) -> Bool {
        let digits = candidate.filter(\.isHexDigit)
        guard !digits.isEmpty else { return false }
        let colons = candidate.filter { $0 == ":" }.count
        return candidate.contains("::") || digits.contains(where: \.isLetter) || colons == 7
    }

    private static func replacing(_ regex: NSRegularExpression, in text: String, with replacement: String,
                                  when keep: ((String) -> Bool)? = nil) -> String {
        var out = text
        // Back to front: earlier ranges stay valid while later ones are replaced.
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: out) else { continue }
            if let keep, !keep(String(out[range])) { continue }
            out.replaceSubrange(range, with: replacement)
        }
        return out
    }
}
