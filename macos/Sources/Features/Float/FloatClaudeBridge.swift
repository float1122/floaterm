import Darwin
import Foundation
import OSLog

/// Installs/removes the opt-in Claude Code bridge in ~/.claude/settings.json:
/// - statusLine: saves the status-line JSON per pane (usage, context), then
///   runs the user's previous status-line command so their line is kept.
/// - hooks: record each pane's state (running / question / done) for the
///   status light and notifications. Existing hooks are left untouched.
/// Profiles share settings.json via symlink, so one install covers all logins.
enum FloatClaudeBridge {
    private static let logger = Logger(subsystem: "do.float.term", category: "bridge")

    /// Where the bridge reads and writes. `.live` is the real ~/.claude and Application Support;
    /// tests and onboarding pass a scratch one.
    struct Location {
        var settingsURL: URL
        var supportDirectory: URL

        static var live: Location {
            Location(settingsURL: FloatProfileStore.sharedClaudeDirectory.appendingPathComponent("settings.json"),
                     supportDirectory: FloatPaths.supportDirectory)
        }

        var scriptURL: URL { supportDirectory.appendingPathComponent("claude-statusline.sh") }
        var hookScriptURL: URL { supportDirectory.appendingPathComponent("claude-hook.sh") }
        var previousCommandURL: URL { supportDirectory.appendingPathComponent("statusline-previous") }
        var usageDirectory: URL { supportDirectory.appendingPathComponent("usage", isDirectory: true) }
        var backupURL: URL { settingsURL.deletingLastPathComponent().appendingPathComponent("settings.json.floatterm.bak") }
    }

    static var settingsURL: URL { Location.live.settingsURL }
    static var scriptURL: URL { Location.live.scriptURL }
    static var hookScriptURL: URL { Location.live.hookScriptURL }
    static var previousCommandURL: URL { Location.live.previousCommandURL }
    static var backupURL: URL { Location.live.backupURL }

    /// Hook events we register, with the tool matcher where one applies.
    static let hookEvents: [(event: String, matcher: String?)] = [
        ("UserPromptSubmit", nil),
        // Every call marks a tool in flight (FloatQuietRunning). The script itself picks out AskUserQuestion
        // (a question).
        ("PreToolUse", "*"),
        ("PostToolUse", "*"),
        ("PostToolUseFailure", "*"),
        ("Notification", nil),
        ("Stop", nil),
        ("StopFailure", nil),
        ("SessionStart", nil),
        ("SessionEnd", nil),
        ("SubagentStart", nil),
        ("SubagentStop", nil),
    ]

    enum BridgeError: LocalizedError {
        case unreadableSettings(String)

        var errorDescription: String? {
            switch self {
            case .unreadableSettings(let reason): "~/.claude/settings.json을 읽을 수 없어: \(reason)"
            }
        }
    }

    static var isInstalled: Bool { isInstalled(at: .live) }

    static func isInstalled(at location: Location) -> Bool {
        guard let settings = try? readSettings(at: location) else { return false }
        return statusLineIsOurs(settings)
    }

    /// Installed with the current script and every current hook event (nothing for install() to change).
    static func isCurrent(at location: Location) -> Bool {
        guard let settings = try? readSettings(at: location), statusLineIsOurs(settings) else { return false }
        let scriptCurrent = (try? String(contentsOf: location.hookScriptURL, encoding: .utf8)) == hookScript
            && (try? String(contentsOf: location.scriptURL, encoding: .utf8)) == script
        return scriptCurrent && !hooksNeedUpgrade(settings["hooks"] as? [String: Any] ?? [:], at: location)
    }

    static let script = """
    #!/bin/sh
    # FloatTerm Claude Code status-line bridge. Remove via FloatTerm settings.
    dir="$HOME/Library/Application Support/FloatTerm/usage"
    mkdir -m 700 -p "$dir"
    id="${FLOATTERM_PANE_ID:-external}"
    case "$id" in *[!A-Za-z0-9-]*|"") id=external ;; esac
    input=$(cat)
    printf '%s' "$input" > "$dir/$id.json.tmp" && mv -f "$dir/$id.json.tmp" "$dir/$id.json"
    printf '%s' "${CLAUDE_CONFIG_DIR:-}" > "$dir/$id.cfg.tmp" && mv -f "$dir/$id.cfg.tmp" "$dir/$id.cfg"
    prev="$HOME/Library/Application Support/FloatTerm/statusline-previous"
    if [ -s "$prev" ]; then printf '%s' "$input" | /bin/sh -c "$(cat "$prev")"; fi

    """

    /// Silent on stdout (UserPromptSubmit output is added to the prompt) except a pending tidy-up notice
    /// (FloatPreNotice: plain on UserPromptSubmit, as additionalContext JSON on PostToolUse). Exits 0, except
    /// exit 2 when the dream-haiku agent reaches outside its packet folder.
    static let hookScript = """
    #!/bin/sh
    # FloatTerm Claude Code hook bridge: records each pane's state and running subagents.
    ev="$1"
    input=$(cat)
    if [ "$ev" = PreToolUse ]; then
      case "$input" in
        *dream-haiku*)
          # 꿈 (FloatDreamAgent): the dream-haiku agent (hook field agent_type, verified in Claude Code 2.1.327;
          # FloatDreamVersion keeps dreams off older builds) may only Read packet-<n>-<nonce>.txt and Write a new
          # reply-<n>-<nonce>.json (128-bit nonce: only the agent that read the packet knows the name) directly inside the mem dream-packets folder, symlinks and .. resolved. Any other tool,
          # path or an existing reply file, or no verdict at all: denied.
          packets="$HOME/Library/Application Support/FloatTerm/mem/dream-packets"
          verdict=$(printf '%s' "$input" | /usr/bin/python3 -I -c '
    import json, os, re, sys
    d = json.load(sys.stdin)
    if d.get("agent_type") != "dream-haiku":
        print("allow")
        sys.exit(0)
    base = os.path.realpath(sys.argv[1])
    tool = d.get("tool_name")
    p = (d.get("tool_input") or {}).get("file_path")
    ok = False
    if isinstance(p, str) and os.path.isabs(p):
        name = os.path.basename(p)
        if tool == "Read" and re.fullmatch(r"packet-[0-9]+-[0-9a-f]{32}[.]txt", name):
            real = os.path.realpath(p)
            ok = os.path.dirname(real) == base and os.path.basename(real) == name
        elif tool == "Write" and re.fullmatch(r"reply-[0-9]+-[0-9a-f]{32}[.]json", name):
            ok = os.path.realpath(os.path.dirname(p)) == base and not os.path.lexists(p)
    print("allow" if ok else "deny")' "$packets" 2>/dev/null)
          if [ "$verdict" != allow ]; then
            echo "[Floaterm] dream-haiku: only reading 꾸러미 in mem/dream-packets/ and writing a new reply allowed." >&2
            exit 2
          fi ;;
      esac
    fi
    id="${FLOATTERM_PANE_ID:-}"
    case "$id" in ""|*[!A-Za-z0-9-]*) exit 0 ;; esac
    dir="$HOME/Library/Application Support/FloatTerm/usage"
    mkdir -m 700 -p "$dir"
    # Tools in flight "<open calls> <epoch of the last PreToolUse> <epoch>" (FloatQuietRunning). Parallel calls
    # each add one and their PostToolUse takes one off; a turn or session boundary clears the count.
    flight() {
      fl="$dir/$id.toolflight"; flock="$dir/$id.flightlock"; tries=0
      if [ -n "$(find "$flock" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then rmdir "$flock" 2>/dev/null; fi
      until mkdir "$flock" 2>/dev/null; do
        tries=$((tries + 1)); [ "$tries" -gt 20 ] && break
        sleep 0.1
      done
      open=0; last=0; now=$(date +%s)
      if [ -s "$fl" ]; then read -r open last _ < "$fl" || true; fi
      case "$open" in ""|*[!0-9]*) open=0 ;; esac
      case "$last" in ""|*[!0-9]*) last=0 ;; esac
      case "$1" in
        start) open=$((open + 1)); last=$now ;;
        end) if [ "$open" -gt 0 ]; then open=$((open - 1)); fi ;;
        clear) open=0 ;;
      esac
      printf '%s %s %s\n' "$open" "$last" "$now" > "$fl.tmp" && mv -f "$fl.tmp" "$fl"
      rmdir "$flock" 2>/dev/null
    }
    # Subagents still counted although Claude Code marked them done (stopped ones used to stay in the count).
    # SubagentStart keeps "<agent id> <meta path>" in .subids; an agent whose meta.json says finished or
    # stoppedByUser without a SubagentStop is dropped from the count here.
    prune_subids() {
      ids="$dir/$id.subids"
      [ -s "$ids" ] || return 0
      gone=0; : > "$ids.tmp"
      while read -r a m; do
        case "$a" in ""|*[!A-Za-z0-9_-]*) continue ;; esac
        if [ -n "$m" ] && [ -f "$m" ] && grep -qE '"(finished|stoppedByUser)" *: *true' "$m" 2>/dev/null; then
          gone=$((gone + 1))
        else
          printf '%s %s\\n' "$a" "$m" >> "$ids.tmp"
        fi
      done < "$ids"
      mv -f "$ids.tmp" "$ids"
      [ "$gone" -gt 0 ] || return 0
      c=0; t=0
      if [ -s "$dir/$id.subagents" ]; then read -r c t < "$dir/$id.subagents" || true; fi
      case "$c" in ""|*[!0-9]*) c=0 ;; esac
      c=$((c - gone)); if [ "$c" -lt 0 ]; then c=0; fi
      printf '%s %s\\n' "$c" "$(date +%s)" > "$dir/$id.subagents.tmp" && mv -f "$dir/$id.subagents.tmp" "$dir/$id.subagents"
    }
    case "$ev" in
      PostToolUse|PostToolUseFailure) flight end ;;
      UserPromptSubmit|Stop|StopFailure|SessionStart|SessionEnd) flight clear ;;
    esac
    if [ "$ev" = PreToolUse ]; then
      tool=$(printf '%s' "$input" | grep -o '"tool_name" *: *"[A-Za-z_]*"' | head -n 1 | tr -d '" ' | cut -d: -f2)
      flight start
      # Every call's name and input, one file per tool_use_id (FloatPromptAnswer.toolRecords): a permission
      # dialog is approved by the controller or an app only when it shows one of these calls exactly. A
      # subagent's call adds its own file and never replaces another. Newest 64 kept (a subagent burst does not
      # evict the main call); no usable id, no record.
      tuid=$(printf '%s' "$input" | grep -o '"tool_use_id" *: *"[A-Za-z0-9_-]*"' | head -n 1 | sed 's/.*"\\([A-Za-z0-9_-]*\\)"$/\\1/')
      case "$tuid" in
        ""|*[!A-Za-z0-9_-]*) ;;
        *)
          tdir="$dir/$id.tools"
          ( umask 077; mkdir -p "$tdir" && printf '%s' "$input" | head -c 65536 > "$tdir/$tuid.tmp" && mv -f "$tdir/$tuid.tmp" "$tdir/$tuid.json" )
          ls -t "$tdir" 2>/dev/null | grep '^[A-Za-z0-9_-]*\\.json$' | grep -vx -- "$tuid\\.json" | tail -n +64 | while read -r old; do
            rm -f "$tdir/$old"
          done ;;
      esac
      case "$tool" in
        AskUserQuestion) ;;
        # Any other tool only marks the flight and keeps its record above: no state change.
        *) exit 0 ;;
      esac
    fi
    notice_file="$dir/$id.notice"
    if [ -s "$notice_file" ] && { [ "$ev" = UserPromptSubmit ] || [ "$ev" = PostToolUse ]; }; then
      # A tidy-up notice before an update restart (FloatPreNotice), once, within the hour.
      read -r nseq nkind < "$notice_file" || true
      case "$nseq" in
        ""|*[!0-9]*) ;;
        *)
          if [ "$nseq" != "$(cat "$notice_file.seen" 2>/dev/null)" ] && [ "$(($(date +%s) - nseq))" -lt 3600 ]; then
            printf '%s' "$nseq" > "$notice_file.seen"
            text=$(sed -n 2p "$notice_file")
            if [ "$ev" = PostToolUse ]; then
              printf '{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"%s"}}' "$text"
            else
              echo "$text"
            fi
          fi ;;
      esac
    fi
    case "$ev" in
      SubagentStart|SubagentStop|SessionStart|SessionEnd|Stop|StopFailure)
        # Running-subagent count: "<count> <epoch of last change>". Missed
        # SubagentStop events are cleared at session boundaries and when a
        # stale count sees the main turn stop (30 min).
        now=$(date +%s); count=0; at=$now
        if [ -s "$dir/$id.subagents" ]; then read -r count at < "$dir/$id.subagents" || true; fi
        case "$count" in ""|*[!0-9]*) count=0 ;; esac
        case "$at" in ""|*[!0-9]*) at=$now ;; esac
        aid=$(printf '%s' "$input" | grep -o '"agent_id" *: *"[A-Za-z0-9_-]*"' | head -n 1 | sed 's/.*"\\([A-Za-z0-9_-]*\\)"$/\\1/')
        case "$ev" in
          SubagentStart)
            count=$((count + 1)); at=$now
            tp=$(printf '%s' "$input" | grep -o '"transcript_path" *: *"[^"]*"' | head -n 1 | sed 's/^"transcript_path" *: *"//; s/"$//')
            case "$tp" in
              *.jsonl) if [ -n "$aid" ]; then printf '%s %s\\n' "$aid" "${tp%.jsonl}/subagents/agent-$aid.meta.json" >> "$dir/$id.subids"; fi ;;
            esac ;;
          SubagentStop)
            if [ "$count" -gt 0 ]; then count=$((count - 1)); fi; at=$now
            if [ -n "$aid" ] && [ -s "$dir/$id.subids" ]; then
              grep -v "^$aid " "$dir/$id.subids" > "$dir/$id.subids.tmp"; mv -f "$dir/$id.subids.tmp" "$dir/$id.subids"
            fi ;;
          SessionStart|SessionEnd) count=0; at=$now; rm -f "$dir/$id.subids" ;;
          Stop|StopFailure) if [ "$((now - at))" -gt 1800 ]; then count=0; fi ;;
        esac
        printf '%s %s\n' "$count" "$at" > "$dir/$id.subagents.tmp" && mv -f "$dir/$id.subagents.tmp" "$dir/$id.subagents"
        prune_subids
        ;;
    esac
    case "$ev" in
      UserPromptSubmit|PostToolUse|PostToolUseFailure) state=running ;;
      PreToolUse) state=question ;;
      Notification)
        if printf '%s' "$input" | grep -Eq '"notification_type" *: *"idle_prompt"|waiting for your input'; then
          state=idle
        else
          state=question
        fi ;;
      Stop) state=done ;;
      StopFailure) state=stopfail ;;
      SessionStart) state=idle ;;
      SessionEnd) state=off ;;
      *) exit 0 ;;
    esac
    msg=$(printf '%s' "$input" | tr '\\n' ' ' | sed -n 's/.*"message" *: *"\\([^"]*\\)".*/\\1/p' | cut -c1-200)
    if [ "$ev" = StopFailure ]; then
      # For StopFailure the message is the error code (e.g. authentication_failed).
      msg=$(printf '%s' "$input" | tr '\\n' ' ' | sed -n 's/.*"error" *: *"\\([a-z_]*\\)".*/\\1/p' | cut -c1-80)
    fi
    ( umask 077; printf '%s %s %s\\n%s\\n' "$state" "$(date +%s)" "$ev" "$msg" > "$dir/$id.state.tmp" ) && mv -f "$dir/$id.state.tmp" "$dir/$id.state"
    exit 0

    """

    static func prepareUsageDirectory(at directory: URL) throws {
        let path = directory.path
        var info = stat()
        if lstat(path, &info) == -1 && errno == ENOENT {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        if (info.st_mode & 0o7777) != 0o700,
           fchmodat(AT_FDCWD, path, 0o700, AT_SYMLINK_NOFOLLOW) == -1 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// - Parameter extraHooks: applied to the hooks after ours, in the same single write (onboarding adds the
    ///   memory hooks here, so settings.json is either fully updated or left as it was).
    static func install(at location: Location = .live,
                        extraHooks: ([String: Any]) -> [String: Any] = { $0 }) throws {
        try FileManager.default.createDirectory(at: location.supportDirectory, withIntermediateDirectories: true)
        try prepareUsageDirectory(at: location.usageDirectory)
        try writeExecutable(script, to: location.scriptURL)
        try writeExecutable(hookScript, to: location.hookScriptURL)

        var settings = try readSettings(at: location) ?? [:]
        try backupSettingsOnce(at: location)

        var statusLine = settings["statusLine"] as? [String: Any] ?? [:]
        if !statusLineIsOurs(settings) {
            // Keep the user's existing status line by chaining it.
            let previous = statusLine["command"] as? String ?? ""
            try previous.write(to: location.previousCommandURL, atomically: true, encoding: .utf8)
        }
        // Only replace type/command; keep other keys such as padding.
        statusLine["type"] = "command"
        statusLine["command"] = shellQuoted(location.scriptURL.path)
        settings["statusLine"] = statusLine

        let hooks = addingOurHooks(to: removingOurHooks(from: settings["hooks"] as? [String: Any] ?? [:], at: location), at: location)
        settings["hooks"] = extraHooks(hooks)
        try writeSettings(settings, at: location)
    }

    /// - Parameter extraHooks: applied after ours are removed, in the same single write.
    static func uninstall(at location: Location = .live,
                          extraHooks: ([String: Any]) -> [String: Any] = { $0 }) throws {
        guard var settings = try readSettings(at: location) else { return }

        // Only touch statusLine if it is still ours; never clobber a newer one.
        let restoresStatusLine = statusLineIsOurs(settings)
        if restoresStatusLine {
            let previous = (try? String(contentsOf: location.previousCommandURL, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if previous.isEmpty {
                settings.removeValue(forKey: "statusLine")
            } else {
                var statusLine = settings["statusLine"] as? [String: Any] ?? [:]
                statusLine["command"] = previous
                settings["statusLine"] = statusLine
            }
        }

        let hooks = extraHooks(removingOurHooks(from: settings["hooks"] as? [String: Any] ?? [:], at: location))
        if hooks.isEmpty { settings.removeValue(forKey: "hooks") } else { settings["hooks"] = hooks }
        try writeSettings(settings, at: location)
        // Only after the write: a failed write keeps the saved previous status line for the next try.
        if restoresStatusLine { try? FileManager.default.removeItem(at: location.previousCommandURL) }
    }

    /// Re-writes the scripts and hooks when an older bridge is installed, so
    /// hooks added later (e.g. StopFailure) reach existing users without a toggle.
    static func upgradeIfInstalled() {
        guard let settings = try? readSettings(), statusLineIsOurs(settings) else { return }
        let scriptCurrent = (try? String(contentsOf: hookScriptURL, encoding: .utf8)) == hookScript
        if scriptCurrent, !hooksNeedUpgrade(settings["hooks"] as? [String: Any] ?? [:]) { return }
        do {
            try install()
            logger.notice("bridge upgraded to the current hook set")
        } catch {
            logger.error("bridge upgrade failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// True when one of our hook events is missing from settings.json.
    static func hooksNeedUpgrade(_ hooks: [String: Any], at location: Location = .live) -> Bool {
        hookEvents.contains { event, _ in
            let command = "\(shellQuoted(location.hookScriptURL.path)) \(event)"
            let groups = hooks[event] as? [[String: Any]] ?? []
            return !groups.contains { group in
                let commands = (group["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
                return commands.contains(command)
            }
        }
    }

    // MARK: Hooks merge

    static func addingOurHooks(to hooks: [String: Any], at location: Location = .live) -> [String: Any] {
        var result = hooks
        for (event, matcher) in hookEvents {
            var groups = result[event] as? [[String: Any]] ?? []
            var group: [String: Any] = [
                "hooks": [["type": "command", "command": "\(shellQuoted(location.hookScriptURL.path)) \(event)", "timeout": 5]],
            ]
            if let matcher { group["matcher"] = matcher }
            groups.append(group)
            result[event] = groups
        }
        return result
    }

    /// Removes only groups that run our script by its full path (quoted, or unquoted as older installs may
    /// have it). A user script that merely shares the file name stays.
    static func removingOurHooks(from hooks: [String: Any], at location: Location = .live) -> [String: Any] {
        removingGroups(from: hooks, runningScript: location.hookScriptURL.path)
    }

    /// True when `command` runs `scriptPath` (quoted or not), with or without arguments.
    static func runsScript(_ command: String, _ scriptPath: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        for head in [shellQuoted(scriptPath), scriptPath] where trimmed.hasPrefix(head) {
            let rest = trimmed.dropFirst(head.count)
            if rest.isEmpty || rest.first == " " { return true }
        }
        return false
    }

    static func removingGroups(from hooks: [String: Any], runningScript scriptPath: String) -> [String: Any] {
        var result: [String: Any] = [:]
        for (event, value) in hooks {
            guard let groups = value as? [[String: Any]] else {
                result[event] = value
                continue
            }
            let kept = groups.filter { group in
                let commands = (group["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
                return !commands.contains { runsScript($0, scriptPath) }
            }
            if !kept.isEmpty { result[event] = kept }
        }
        return result
    }

    // MARK: Helpers

    private static func statusLineIsOurs(_ settings: [String: Any]) -> Bool {
        let command = (settings["statusLine"] as? [String: Any])?["command"] as? String
        return command?.contains(scriptURL.lastPathComponent) == true
    }

    private static func writeExecutable(_ text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    static func readSettings(at location: Location = .live) throws -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: location.settingsURL.path) else { return nil }
        let data = try Data(contentsOf: location.settingsURL)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BridgeError.unreadableSettings("JSON 객체가 아님")
        }
        return object
    }

    static func writeSettings(_ settings: [String: Any], at location: Location = .live) throws {
        try FileManager.default.createDirectory(at: location.settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        // Resolve a symlinked settings.json so the link itself is preserved.
        let target = location.settingsURL.resolvingSymlinksInPath()
        let existing = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.posixPermissions] as? NSNumber
        try writeAtomically(data, to: target, permissions: mode_t(existing?.uint16Value ?? 0o600))
    }

    /// Writes a temp file in the same folder, created with `permissions` from the start (never wider), then
    /// renames it over `target`. A new settings file is private (0600).
    static func writeAtomically(_ data: Data, to target: URL, permissions: mode_t) throws {
        let dir = target.deletingLastPathComponent()
        let temp = dir.appendingPathComponent(".\(target.lastPathComponent).floatterm-\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, permissions & 0o777)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: target.path]) }
        var ok = fchmod(fd, permissions & 0o777) == 0
        if ok {
            ok = data.withUnsafeBytes { buffer -> Bool in
                var offset = 0
                while offset < buffer.count {
                    let written = write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                    if written <= 0 { return false }
                    offset += written
                }
                return true
            }
        }
        ok = ok && fsync(fd) == 0
        close(fd)
        guard ok, rename(temp.path, target.path) == 0 else {
            unlink(temp.path)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path])
        }
    }

    /// Keep the very first original; never overwrite it on reinstall.
    static func backupSettingsOnce(at location: Location = .live) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: location.settingsURL.path), !fm.fileExists(atPath: location.backupURL.path) else { return }
        try fm.copyItem(at: location.settingsURL.resolvingSymlinksInPath(), to: location.backupURL)
    }

    static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
