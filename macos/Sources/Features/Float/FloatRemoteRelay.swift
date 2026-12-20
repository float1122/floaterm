import Foundation

/// The jsonl mailbox shared with remote hosts. The controller appends `{"ts","to","from","msg"}` lines to the
/// remote `<relayDir>/inbox.jsonl` (over ssh stdin, never as command arguments); the remote side
/// (`float/remote/floaterm-relay`) appends replies to `<relayDir>/outbox.jsonl`, which the controller reads past a
/// cursor as untrusted data. Everything here is pure, so it is unit tested without ssh.
enum FloatRemoteRelay {
    /// Longest message `remote_send` carries, in characters.
    static let maxMessage = 4_000
    /// Longest reply text handed back per line, in characters.
    static let maxReplyChars = 4_000
    static let defaultReplyLimit = 50
    static let maxReplyLimit = 200
    /// Bytes per outbox line the remote side sends at most (cut before transfer).
    static let maxLineBytes = 16_000
    /// Largest cursor accepted; keeps the arithmetic on it far from overflow.
    static let maxCursor = 1 << 40

    // MARK: Sending

    /// One inbox line, newline included. JSON escaping keeps a multi-line message on one line.
    /// `asciiOnly` writes every non-ASCII character as a JSON `\uXXXX` escape, so the line survives a reader that
    /// decodes stdin with a legacy code page (Windows PowerShell's `$input`).
    static func inboxLine(to role: String, from sender: String, msg: String, todoID: String?, now: Date,
                          asciiOnly: Bool = false) -> Data {
        var object: [String: Any] = ["ts": now.formatted(.iso8601), "to": role, "from": sender, "msg": msg]
        if let todoID { object["todo"] = todoID }
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        if asciiOnly { data = asciiEscaped(data) }
        data.append(0x0A)
        return data
    }

    /// Serialized JSON with each non-ASCII scalar replaced by `\uXXXX` (a surrogate pair above U+FFFF).
    /// Non-ASCII can only occur inside JSON strings, where the escape decodes back to the same text.
    static func asciiEscaped(_ json: Data) -> Data {
        var out = ""
        for scalar in String(decoding: json, as: UTF8.self).unicodeScalars {
            if scalar.isASCII {
                out.unicodeScalars.append(scalar)
            } else {
                for unit in String(scalar).utf16 { out += String(format: "\\u%04x", unit) }
            }
        }
        return Data(out.utf8)
    }

    /// ssh argv that appends stdin to the remote inbox. The remote command is fixed text built from the
    /// validated relayDir only; the message never appears in it.
    static func sendArguments(_ host: FloatRemoteHost) -> [String] {
        let remote: String
        switch host.os {
        case .windows:
            let dir = powerShellDir(host.relayDir)
            // Windows PowerShell 5.1 reads redirected stdin for `$input` on its own; a script that also reads
            // [Console]::In races that reader, sometimes never sees EOF and hangs until the ssh timeout. So the
            // line is taken from `$input` only. It is ASCII (inboxLine asciiOnly), so the code page does not matter.
            remote = encodedPowerShell("""
            $ErrorActionPreference='Stop'; $u=New-Object System.Text.UTF8Encoding($false); \
            $d=\(dir); New-Item -ItemType Directory -Force -Path $d | Out-Null; \
            $t=(@($input) -join "`n").TrimEnd(); \
            if ($t) { [IO.File]::AppendAllText((Join-Path $d 'inbox.jsonl'), $t + "`n", $u) } else { exit 3 }
            """, readsStdin: true)
        case .macos, .linux:
            let dir = posixDir(host.relayDir)
            remote = "sh -c 'umask 077 && mkdir -p \(dir) && cat >> \(dir)/inbox.jsonl'"
        }
        return FloatRemoteHosts.sshOptions + [host.ssh, remote]
    }

    // MARK: Reading

    /// ssh argv that prints the outbox's complete line count, then at most `limit` lines after the first `skip`.
    static func repliesArguments(_ host: FloatRemoteHost, skip: Int, limit: Int) -> [String] {
        let skip = min(max(skip, 0), maxCursor)
        let limit = min(max(limit, 1), maxReplyLimit)
        let remote: String
        switch host.os {
        case .windows:
            let dir = powerShellDir(host.relayDir)
            remote = encodedPowerShell("""
            $u=New-Object System.Text.UTF8Encoding($false); [Console]::OutputEncoding=$u; \
            $f=Join-Path \(dir) 'outbox.jsonl'; \
            if (Test-Path -LiteralPath $f) { $t=[IO.File]::ReadAllText($f, $u); \
            $t=$t.Substring(0, $t.LastIndexOf("`n") + 1); $l=$t.Split("`n"); $n=$l.Count - 1; $n; \
            $l | Select-Object -First $n | Select-Object -Skip \(skip) -First \(limit) | ForEach-Object { \
            $x=$_.TrimEnd("`r"); if ($x.Length -gt \(maxLineBytes / 2)) { $x.Substring(0, \(maxLineBytes / 2)) } else { $x } } \
            } else { 0 }
            """)
        case .macos, .linux:
            let file = "\(posixDir(host.relayDir))/outbox.jsonl"
            remote = "sh -c 'f=\(file); if [ -f \"$f\" ]; then wc -l < \"$f\"; tail -n +\(skip + 1) \"$f\" | head -n \(limit) | cut -b 1-\(maxLineBytes); else echo 0; fi'"
        }
        return FloatRemoteHosts.sshOptions + [host.ssh, remote]
    }

    struct ReplyBatch {
        var items: [[String: Any]]
        /// The cursor for the next read (complete lines consumed so far).
        var next: Int
        /// The outbox is shorter than the cursor (truncated or replaced): read again from 0.
        var rotated: Bool
    }

    /// Splits on LF and CRLF. Swift reads "\r\n" as one Character, so splitting on "\n" alone never splits
    /// Windows output (PowerShell over OpenSSH writes CRLF).
    static func lines(_ text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" })
    }

    /// Parses `repliesArguments` output. Only lines the count says are complete are taken, so a line still being
    /// written is read next time. Every string goes through `scrub`. nil when the output is not that shape.
    static func parseReplies(_ output: String, host: String, skip: Int, limit: Int,
                             scrub: (String) -> String) -> ReplyBatch? {
        guard let batch = replyLines(output, skip: skip, limit: limit) else { return nil }
        let items = batch.lines.enumerated().map { offset, line in
            item(line, host: host, number: batch.next - batch.lines.count + offset + 1, scrub: scrub)
        }
        return ReplyBatch(items: items, next: batch.next, rotated: batch.rotated)
    }

    /// The complete raw lines of `repliesArguments` output (no parsing, no scrub), the next cursor and whether the
    /// outbox rotated. The phone's host chat reads the same window as remote_replies.
    static func replyLines(_ output: String, skip: Int, limit: Int) -> (lines: [String], next: Int, rotated: Bool)? {
        let lines = Self.lines(output)
        guard let first = lines.first, let total = Int(first.trimmingCharacters(in: .whitespacesAndNewlines)),
              (0...maxCursor).contains(total) else { return nil }
        let skip = min(max(skip, 0), maxCursor)
        if total < skip { return ([], 0, true) }
        var body = lines.dropFirst()
        if body.last == "" { body = body.dropLast() }
        let take = min(total - skip, min(max(limit, 1), maxReplyLimit), body.count)
        let complete = body.prefix(take).map { $0.hasSuffix("\r") ? String($0.dropLast()) : String($0) }
        return (complete, skip + take, false)
    }

    private static func item(_ line: String, host: String, number: Int, scrub: (String) -> String) -> [String: Any] {
        func clean(_ text: String) -> String { scrub(String(text.prefix(maxReplyChars))) }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
            return ["host": host, "line": number, "raw": clean(line), "invalid": true]
        }
        var row: [String: Any] = ["host": host, "line": number]
        for key in ["ts", "from", "to", "msg"] {
            row[key] = clean(object[key].map { "\($0)" } ?? "")
        }
        if let todo = object["todo"] { row["todo"] = clean("\(todo)") }
        return row
    }

    /// `{"host": lines}` as an object or a JSON string; anything else reads as no cursor.
    static func parseCursor(_ value: Any?) -> [String: Int] {
        var raw = value
        if let text = value as? String {
            raw = try? JSONSerialization.jsonObject(with: Data(text.utf8))
        }
        guard let object = raw as? [String: Any] else { return [:] }
        return object.reduce(into: [:]) { cursor, entry in
            if let number = (entry.value as? NSNumber)?.intValue { cursor[entry.key] = min(max(number, 0), maxCursor) }
        }
    }

    // MARK: Done lines

    struct DoneMark: Equatable {
        let role: String
        /// First 8 characters of the to-do id, lowercased.
        let id8: String
    }

    private static let donePattern = try! NSRegularExpression(
        pattern: #"^\s*(?:완료|done)\s*:\s*([A-Za-z0-9][A-Za-z0-9._-]{0,39}).*?\btodo\s+([0-9a-f]{8})\b"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])

    /// "완료: <role>·…·todo <id8>" or "done: <role> … todo <id8>", only at the very start of the message, so a
    /// reply that quotes an instruction or mentions done-ness in passing never closes a to-do.
    static func doneMark(in text: String) -> DoneMark? {
        guard let match = donePattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let role = Range(match.range(at: 1), in: text), let id = Range(match.range(at: 2), in: text) else { return nil }
        return DoneMark(role: String(text[role]), id8: text[id].lowercased())
    }

    /// The one open to-do whose id starts with `id8`; nil when none or more than one match.
    static func matchTodo(id8: String, in todos: [FloatTodo]) -> FloatTodo? {
        let hits = todos.filter { $0.status != .done && $0.id.lowercased().hasPrefix(id8.lowercased()) }
        return hits.count == 1 ? hits[0] : nil
    }

    // MARK: Remote command pieces

    /// `~/x` → `"$HOME"/x` for sh. The relayDir charset (FloatRemoteHosts.isValidRelayDir) needs no other quoting.
    static func posixDir(_ relayDir: String) -> String {
        if relayDir == "~" { return "\"$HOME\"" }
        if relayDir.hasPrefix("~/") { return "\"$HOME\"/" + relayDir.dropFirst(2) }
        return relayDir
    }

    /// `~/x` → `($HOME+'/x')` for PowerShell.
    static func powerShellDir(_ relayDir: String) -> String {
        if relayDir == "~" { return "$HOME" }
        if relayDir.hasPrefix("~/") { return "($HOME+'/\(relayDir.dropFirst(2))')" }
        return "'\(relayDir)'"
    }

    /// `-EncodedCommand` survives both cmd.exe and PowerShell as the OpenSSH default shell.
    /// `readsStdin` adds `-InputFormat Text` so the script receives stdin lines through `$input`.
    static func encodedPowerShell(_ script: String, readsStdin: Bool = false) -> String {
        let encoded = (script.data(using: .utf16LittleEndian) ?? Data()).base64EncodedString()
        let input = readsStdin ? "-InputFormat Text " : ""
        return "powershell -NoProfile -NonInteractive \(input)-EncodedCommand \(encoded)"
    }
}
