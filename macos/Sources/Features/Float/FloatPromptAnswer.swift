import AppKit
import OSLog

/// Answers a Claude Code permission dialog in another pane (the controller
/// reviews and presses; what really needs the owner goes to the owner: in-app sheet, plus the owner bot).
/// Every answer names the dialog by its hash, so a dialog that changed in between is never
/// answered, and every answer is logged as `permission_answered`. Main thread only.
enum FloatPromptAnswer {
    private static let logger = Logger(subsystem: "do.float.term", category: "prompt")

    enum Answerer: String {
        case controller
        case owner
        /// An app of the local API (pane:input). Held to the controller's rules.
        case app
    }

    /// Commands the controller may not approve by itself, whatever its own rules say; only the
    /// owner's answer can (force pushes, database writes, keys and permissions, payments,
    /// deleting a root or home folder, editing secrets or CI, interpreter one-liners, pipes into a
    /// shell or interpreter, copies to another host, AppleScript). A floor, not the whole policy: the
    /// owner chose the controller to review and press the rest, so this is a denylist
    /// on top of the controller's own rules rather than an allowlist that would send nearly
    /// every dialog back to the owner.
    static let ownerOnly: [(reason: String, pattern: NSRegularExpression)] = [
        ("강제 푸시", #"(?i)\bgit\b[^\n;&|]*\bpush\b[^\n;&|]*(\s--force(-with-lease)?\b|\s-[a-z]*f[a-z]*\b|\s\+[^\s]+)"#),
        ("DB 쓰기·삭제", #"(?i)\b(drop|truncate)\s+(table|database|schema)\b|\bdelete\s+from\b|\bupdate\s+[\w."]+\s+set\b|\balter\s+table\b|\binsert\s+into\b"#),
        ("DB 마이그레이션", #"(?i)\bmigrate\s+(deploy|reset)\b|\bdb\s+push\b|--accept-data-loss"#),
        ("키·권한", #"(?i)\bsudo\b|\bchmod\b|\bchown\b|\bgh\s+(secret|auth)\b|\bsecurity\s+(add|delete)-\w+-password\b|\bssh-keygen\b|\bkeychain\b"#),
        ("결제", #"(?i)\b(payout|refund|billing|payment|charge)s?\b"#),
        ("루트·홈 삭제", #"\brm\b[^\n;&|]*\s(-[a-zA-Z]*[rR][a-zA-Z]*|--recursive)\b[^\n;&|]*\s(/|/\*|~|~/\*?|\$HOME|\$\{HOME\})(\s|$)"#),
        ("간접 실행", #"(?i)\b(bash|sh|zsh)\s+-[a-z]*c\b|\beval\b|\bxargs\b|\$\(|`"#),
        ("민감 파일", #"(?i)(^|[\s/])(\.env\b|\.ssh/|id_(rsa|ed25519)|\.pem\b|\.p12\b|\.aws/|\.github/workflows/|\.netrc\b|credentials|\.claude/|\.mcp\.json|\.git/hooks|\.(zshrc|bashrc|bash_profile|zprofile|profile)\b|CLAUDE\.md|owner-reply\.key\b|do\.float\.term\.plist\b)"#),
        // Code handed to an interpreter inline (`python3 -c`, `node -e`, `perl -pe`, `python3 - <<EOF`,
        // `php -r`, `deno eval`): whatever the command line shows, the code it runs is not reviewed.
        ("인터프리터 한 줄 실행", #"(?i)(^|[\s;&|(/])(python[0-9.]*|pypy[0-9.]*|node|nodejs|perl[0-9.]*|ruby|lua|tclsh|pwsh|powershell)((\s+-[^\s<]+)*\s+(-[a-z]*[ce]\b|--eval\b|--command\b|-(?=\s|$))|(\s+-[^\s<]+)*\s*<<)|(^|[\s;&|(/])php(\s+-\S+)*\s+-r\b|\b(deno|bun)\s+(eval|-e)\b"#),
        // Anything piped or substituted into a shell or interpreter runs unseen code (`curl … | sh`).
        ("파이프로 실행", #"\|\s*(sudo\s+)?(env\s+)?(\S*/)?((ba|z|da|k|c|tc|fi)?sh|python[0-9.]*|pypy[0-9.]*|node|nodejs|perl[0-9.]*|ruby|php|lua|deno|bun|osascript|pwsh)\b|(^|[\s;&|(/])((ba|z)?sh|source|\.)\s+<\("#),
        // Copying files or data to another host.
        ("네트워크 복사·전송", #"(^|[\s;&|(/])(scp|sftp|nc|ncat|netcat|socat)(\s|$)|\brsync\b[^\n;&|]*\s[\w.@-]+:|\bcurl\b[^\n;&|]*\s(-T|--upload-file|-F|--form|-d\s*@|--data(-binary|-raw|-urlencode)?[\s=]+@)|\bwget\b[^\n;&|]*\s--(post|body)-file\b|\|\s*(ssh|nc|ncat|socat)\b"#),
        // AppleScript/JXA drives other apps with the user's rights (mail, keychain prompts, Finder).
        ("AppleScript", #"(^|[\s;&|(/])osascript\b"#),
    ].map { ($0.0, try! NSRegularExpression(pattern: $0.1)) }

    /// FloatTerm's own settings and support folder are the owner's: the preference domain
    /// (e.g. the agent browser's shared-store opt-in), its plist, and Application Support/FloatTerm
    /// (tokens, hook scripts, state). Any mention counts, whatever the tool (`defaults` in any form,
    /// `plutil`, `PlistBuddy`, `cp`/`mv`, a script), so these run on `settingsText(_:)`, where quotes
    /// and backslashes are taken out. Everyday commands never name these places.
    static let appSettingsReason = "Floaterm 설정"
    static let appSettingsPatterns: [NSRegularExpression] = [
        // The preference domain in any spelling: do.float.term, do?float*, float.term, do.{float,x}.term.
        #"(?i)\bdo[^a-z0-9\s]{1,3}float|\bfloat[^a-z0-9\s]{1,3}term\b"#,
        // Anything under ~/Library/Preferences (also Pref*), or a glob right under home or Library.
        #"(?i)library/+pref|library/+[^\s/]*[*?\[]|(~|\$\{?home\}?|/users/+[^\s/]+)/+[^\s/]*[*?\[]"#,
        // The support folder, also through a glob or a variable (Application*Support/Float*).
        #"(?i)application\s*support/+[^\s/]*(float|[*?\[$])|application[^\s/]*[*?\[]"#,
        // A glob that could reach the plist or the domain (d*.term.plist, do.*.term, *float_term*).
        // A bare `*.plist` stays allowed: inside a project it cannot reach the preferences folder.
        // Short globbed prefixes of the domain too (do.*, do.f*, do.fl?).
        #"(?i)[*?\[][^\s]*(\.term\b|float\W?term)|float\W?term[^\s]*[*?\[]|\bdo\.[a-z]{0,5}[*?\[]"#,
        // Library-relative spellings once a command stands in ~/Library: a path starting with
        // Preferences/, or Application Support in any form.
        #"(?i)(^|[\s;&|(=])(\./)?preferences/|\bapplication\s*support\b"#,
        // Changing folder into Library: relative names then reach places no absolute-path rule sees.
        // (cd with a glob is judged by `changesFolderOutOfReach`.)
        #"(?i)(^|[\s;&|(])(cd|pushd)\s+[^\s;&|]*library\b"#,
        // FloatTerm's own lists under ~/.config/floaterm (work roots it may trust, secret folders):
        // the folder in any spelling, a glob into .config, or a list's
        // bare name (after `cd ~/.config/floaterm`).
        #"(?i)\.config/+(floaterm\b|[^\s/]*[*?\[{])|\b(work-roots|secret-folders)\b"#,
    ].map { try! NSRegularExpression(pattern: $0) }
    /// ANSI-C quoting with escapes (`$'\x64o...'`) spells names that no pattern can see.
    static let ansiEscapePattern = try! NSRegularExpression(pattern: #"\$'[^']*\\"#)

    /// `text` with quotes and backslashes removed, so `"do.float".term`, `do\.float\.term` and
    /// `Application\ Support` read as plain names.
    static func settingsText(_ text: String) -> String {
        text.filter { $0 != "'" && $0 != "\"" && $0 != "\\" }
    }

    /// True when `text` (a command, path or folder) names FloatTerm's settings or support folder.
    static func mentionsAppSettings(_ text: String) -> Bool {
        if ansiEscapePattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil { return true }
        let plain = settingsText(text)
        let range = NSRange(plain.startIndex..., in: plain)
        return appSettingsPatterns.contains { $0.firstMatch(in: plain, range: range) != nil }
    }

    /// Why the controller alone may not approve this dialog, or nil. Reads the dialog's raw text
    /// (also with screen line breaks removed, so a wrapped command still matches) and, when given,
    /// the pending tool call the pane's PreToolUse hook recorded; any of them can make it owner-only.
    /// `cwd` is the pane's folder; file paths (the dialog's and the tool call's file_path) must
    /// resolve inside it. `toolCall` (the same hook record, parsed) gives the Bash command the
    /// folder rule reads; `home` and `workRoots` are for tests.
    static func ownerOnlyReason(_ prompt: FloatPermissionPrompt, toolInput: String? = nil,
                                toolFilePath: String? = nil, toolCall: ToolCall? = nil, cwd: String? = nil,
                                home: String = NSHomeDirectory(), workRoots: [String]? = nil) -> String? {
        var paths: [String] = []
        if isFileDialog(prompt), let path = prompt.policyText.split(separator: "\n").dropFirst().first { paths.append(String(path)) }
        if let toolFilePath { paths.append(toolFilePath) }
        if toolInput == unreadableToolInput { return "도구 입력 확인 불가" }
        if paths.contains(where: { outsideProject($0, cwd: cwd, home: home, workRoots: workRoots) }) { return "프로젝트 밖 파일" }
        // Screen line breaks removed so a wrapped command still matches; the title stays its own
        // line (glued to the command it would hide `cd` and make `Bash commandfind . …` one command).
        let titleAndDetail = prompt.policyText.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let unwrapped = titleAndDetail.count == 2
            ? titleAndDetail[0] + "\n" + titleAndDetail[1].replacingOccurrences(of: "\n", with: "")
            : prompt.policyText
        let texts = [prompt.policyText, unwrapped, toolInput ?? ""]
        for text in texts where !text.isEmpty {
            if let hit = ownerOnly.first(where: { $0.pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }) {
                return hit.reason
            }
        }
        if (texts + paths + [cwd ?? ""]).contains(where: { !$0.isEmpty && mentionsAppSettings($0) }) {
            return appSettingsReason
        }
        if changesFolderOutOfReach(prompt, texts: texts, toolCall: toolCall, cwd: cwd, home: home, workRoots: workRoots) {
            return appSettingsReason
        }
        return nil
    }

    /// The folder rule for a dialog. A Bash dialog also shows its title, Claude's description and
    /// warnings, none of which the shell runs, so the rule reads only the command (`dialogCommand`);
    /// when that cannot be told apart, a folder change with a glob is the owner's call. Other
    /// dialogs are read as a whole.
    private static func changesFolderOutOfReach(_ prompt: FloatPermissionPrompt, texts: [String], toolCall: ToolCall?,
                                                cwd: String?, home: String, workRoots: [String]?) -> Bool {
        guard isBashDialog(prompt) else {
            return texts.contains { changesFolderOutOfReach($0, cwd: cwd, home: home, workRoots: workRoots) }
        }
        if let command = dialogCommand(prompt, toolCall: toolCall) {
            return changesFolderOutOfReach(command, cwd: cwd, home: home, workRoots: workRoots)
        }
        return texts.contains {
            changesFolderOutOfReach($0, cwd: cwd, home: home, workRoots: workRoots, allowCdException: false)
        }
    }

    static func isBashDialog(_ prompt: FloatPermissionPrompt) -> Bool {
        prompt.title.lowercased() == "bash command"
    }

    /// The Bash command a dialog asks about: the hook record's `command`, only when the screen shows
    /// exactly that command (whitespace and line wrapping aside) on whole lines right under the
    /// title, followed by exactly the record's description on whole lines. Lines after those are
    /// warnings. Anything else (no record, another tool, an older call, a cut or reworded screen,
    /// no description but more lines) is nil: the command cannot be told apart reliably.
    static func dialogCommand(_ prompt: FloatPermissionPrompt, toolCall: ToolCall?) -> String? {
        guard isBashDialog(prompt), let toolCall, toolCall.name == "Bash",
              let command = toolCall.command, !compact(command).isEmpty else { return nil }
        var lines = prompt.policyText.split(separator: "\n").dropFirst().map(String.init)[...]
        guard consumeLines(&lines, matching: command) else { return nil }
        if let description = toolCall.description, !compact(description).isEmpty {
            guard consumeLines(&lines, matching: description) else { return nil }
        } else if !lines.isEmpty {
            return nil
        }
        return command
    }

    private static func compact(_ text: String) -> String { text.filter { !$0.isWhitespace } }

    /// Takes whole leading lines that together (whitespace removed) are exactly `text`.
    private static func consumeLines(_ lines: inout ArraySlice<String>, matching text: String) -> Bool {
        let target = compact(text)
        var seen = ""
        while let line = lines.first {
            seen += compact(line)
            lines = lines.dropFirst()
            if seen == target { return true }
            if !target.hasPrefix(seen) { return false }
        }
        return false
    }

    /// A folder-changing builtin (`cd`, `pushd`, `popd`, zsh's `chdir`) and the text after it up to
    /// the next command separator. The keyword ends at anything that cannot continue a command
    /// name, so `cd<x` and `cd${IFS}~` are seen too.
    /// The keyword may follow anything that cannot be part of a name (`}cd`, `"cd`), so a spelling
    /// that may run `cd` is never missed; a path part like `src/cd` is not one.
    static let cdPattern = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_./-])(cd|pushd|popd|chdir)(?![A-Za-z0-9_.-])([^;&|)\n]*)"#)
    static let globPattern = try! NSRegularExpression(pattern: #"[*?\[{]"#)
    /// Anything the shell expands before running: a variable or substitution (`$x`, `${x}`,
    /// `$'..'`, `$".."`, `$(..)`) or backticks. Any of them can spell a folder change no pattern
    /// sees (`${x}cd`, `$'cd'`, `"$c" ~/Library`).
    static let shellExpansionPattern = try! NSRegularExpression(pattern: #"[$`]"#)
    /// `eval` or `source` as a word anywhere: they run text no pattern sees.
    static let evalOrSourcePattern = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_./-])(eval|source)(?![A-Za-z0-9_.-])"#)
    /// Commands that only read (or print) and may follow a plain `cd` with a glob. Anything else,
    /// including every command that could make, move or replace a folder, is the owner's call.
    static let readOnlyCommands: Set<String> = [
        "ls", "cat", "head", "tail", "grep", "rg", "wc", "file", "stat", "du", "tree", "echo", "printf", "find", "rm",
    ]
    /// Words that make a command write, run or delete (find -exec/-execdir/-ok/-okdir/-delete/-fprint*/
    /// -fls, rg --pre/--pre-glob/--hostname-bin/--search-zip, file --compile), matched as a prefix
    /// against every word of the whole command, whatever command it seems to belong to.
    static let writingOptions: [String] = [
        "-exec", "-ok", "-delete", "-fprint", "-fls", "--pre", "--hostname-bin", "--search-zip", "--compile",
    ]
    /// Flags a tool may take after a plain `cd` with a glob: `short` letters (combinable), `valued`
    /// letters that take the rest of the word or the next word as a value, and `long` names (before
    /// any `=`). Only tools with flags that run a program or write a file are listed, and for them
    /// any other flag is the owner's call: rg (--pre, --hostname-bin, -z runs decompressors),
    /// tree (-o writes, -R with -H writes a page in each folder), file (-C writes, -z decompresses).
    /// find is `findSafePrimaries`. The rest (ls, cat, head, tail, grep, wc, stat, du, echo, printf)
    /// have no flag that runs a program or writes a file, so any flag passes; rm is checked on its own.
    struct SafeFlags {
        let short: Set<Character>
        let valued: Set<Character>
        let long: Set<String>
    }
    static let safeFlags: [String: SafeFlags] = [
        "rg": SafeFlags(short: Set("nisSwxlcvFHNoUu.pqb"), valued: Set("egtTABCm"), long: [
            "--line-number", "--no-line-number", "--ignore-case", "--smart-case", "--case-sensitive",
            "--word-regexp", "--line-regexp", "--files-with-matches", "--files-without-match", "--count",
            "--count-matches", "--invert-match", "--fixed-strings", "--regexp", "--glob", "--iglob", "--type",
            "--type-not", "--hidden", "--no-ignore", "--files", "--context", "--after-context",
            "--before-context", "--max-count", "--max-depth", "--with-filename", "--no-filename",
            "--heading", "--no-heading", "--color", "--only-matching", "--multiline", "--sort", "--json",
            "--vimgrep", "--column", "--quiet", "--stats",
        ]),
        "tree": SafeFlags(short: Set("adfishDCnFprt"), valued: Set("LIP"),
                          long: ["--noreport", "--dirsfirst", "--gitignore", "--prune"]),
        "file": SafeFlags(short: Set("biILhknr"), valued: [],
                          long: ["--brief", "--mime", "--mime-type", "--mime-encoding", "--dereference",
                                 "--no-dereference", "--keep-going"]),
    ]
    /// find primaries that only select or print (no -exec, -ok, -delete, -fprint, -fls or unknown ones).
    static let findSafePrimaries: Set<String> = [
        "-name", "-iname", "-path", "-ipath", "-wholename", "-iwholename", "-regex", "-iregex", "-type",
        "-maxdepth", "-mindepth", "-newer", "-mtime", "-mmin", "-atime", "-amin", "-ctime", "-cmin", "-size",
        "-empty", "-perm", "-user", "-group", "-links", "-print", "-print0", "-prune", "-not", "-a", "-o",
        "-and", "-or", "-depth", "-true", "-false", "-E", "-H", "-P", "-x",
    ]
    /// A find number argument (`-mtime -7`, `-size +10k`), not a primary.
    static let findNumber = try! NSRegularExpression(pattern: #"^[-+]?[0-9]+[a-zA-Z]?$"#)
    /// `cd` options that do not change where it goes (-L/-P only pick logical or physical paths).
    static let harmlessCdOption = try! NSRegularExpression(pattern: #"^-[LP]+$"#)
    /// A plain relative folder name: no ~, $, backtick, glob, quote, redirect or leading -, + or =.
    static let plainRelativeFolder = try! NSRegularExpression(pattern: #"^[A-Za-z0-9_.][A-Za-z0-9_./@%+,-]*$"#)

    /// True when `text` may change folder out of reach. Fail-closed, in this order:
    /// 1. a folder-change keyword (`cdPattern`) with any `$`, backtick or `${` anywhere, glob or not;
    /// 2. with a folder-change keyword or a glob: `eval`/`source` as a word anywhere, or a standalone
    ///    `.` word anywhere except as an argument of a read-only command (`find . -name *.c`);
    /// 3. with a glob: any expansion, and any folder change except one `cd` to a plain relative
    ///    folder that exists now and, symlinks followed, stays inside the pane's project, where
    ///    every other simple command is read-only (`readOnlyCommand`) and the line has no
    ///    grouping `(`, `{ }`, redirection or here-doc (`cd src && ls *.swift`). That exception is
    ///    off with `allowCdException` false, and it also needs: no quote or backslash anywhere in
    ///    `text` (the word split here is not the shell's), no writing word anywhere
    ///    (`writingOptions`), and nothing before the `cd` on its line.
    /// Everything else with a glob is the owner's call: pushd/popd/chdir, cd with no folder, `-`,
    /// `+N`/`-N`, two or more folders, `~`, a ".." part, an absolute folder, a second folder change,
    /// CDPATH, a folder that does not exist yet, and an unknown or non-project `cwd` (see
    /// `outsideProject`). This is pattern matching, not a shell parser.
    /// From such a folder, relative globs can reach home, Library or FloatTerm's settings unseen.
    /// `text` is read with quotes and backslashes taken out (`settingsText`), so `"cd"` and `c\d`
    /// count as `cd`.
    static func changesFolderOutOfReach(_ raw: String, cwd: String?, home: String = NSHomeDirectory(),
                                        workRoots: [String]? = nil, allowCdException: Bool = true) -> Bool {
        let text = settingsText(raw)
        let range = NSRange(text.startIndex..., in: text)
        let changes = cdPattern.matches(in: text, range: range)
        let hasExpansion = shellExpansionPattern.firstMatch(in: text, range: range) != nil
        // Checked before any glob test and on the raw text: `${x}` next to a folder change.
        if !changes.isEmpty && hasExpansion { return true }
        // `${` is parameter expansion, not a brace glob: `echo ${HOME}` alone has no glob.
        let globText = text.replacingOccurrences(of: "${", with: "$")
        let hasGlob = globPattern.firstMatch(in: globText, range: NSRange(globText.startIndex..., in: globText)) != nil
        guard hasGlob || !changes.isEmpty else { return false }
        if evalOrSourcePattern.firstMatch(in: text, range: range) != nil || sourcesAFile(text) { return true }
        guard hasGlob else { return false }
        if hasExpansion { return true }
        guard !changes.isEmpty else { return false }
        // CDPATH turns any plain folder name into a jump anywhere; a second change would be judged
        // against the wrong folder.
        if text.contains("CDPATH") || changes.count > 1 { return true }
        let match = changes[0]
        let keyword = Range(match.range(at: 1), in: text).map { String(text[$0]) } ?? ""
        let args = Range(match.range(at: 2), in: text).map { String(text[$0]) } ?? ""
        guard allowCdException, keyword == "cd",
              cdStaysInProject(args: args, cwd: cwd, home: home, workRoots: workRoots) else { return true }
        if raw.contains(where: { "'\"\\".contains($0) }) { return true }
        // A carriage return (or other control character) breaks a line for the shell but not for
        // `simpleCommands` ("\r\n" is one Swift character).
        if raw.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && CharacterSet.controlCharacters.contains($0) }) {
            return true
        }
        if !nothingBefore(match.range, onItsLineIn: text) { return true }
        if simpleCommands(text).joined().contains(where: { word in writingOptions.contains { word.hasPrefix($0) } }) { return true }
        return !onlyReadOnlyBesidesCd(text)
    }

    /// True when only whitespace stands between the start of `range`'s line and `range`.
    private static func nothingBefore(_ range: NSRange, onItsLineIn text: String) -> Bool {
        guard let start = Range(range, in: text)?.lowerBound else { return false }
        return text[..<start].split(separator: "\n", omittingEmptySubsequences: false).last?
            .allSatisfy(\.isWhitespace) ?? true
    }

    /// The simple commands of `text` as words, split at `;`, `&`, `|`, newlines, parentheses and
    /// backticks (so a group or substitution never hides a command's start).
    static func simpleCommands(_ text: String) -> [[String]] {
        text.split(whereSeparator: { ";&|\n()`".contains($0) })
            .map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
            .filter { !$0.isEmpty }
    }

    /// True when a standalone `.` word (sourcing) appears anywhere, unless it is an argument of a
    /// read-only command (`find . -name x`, `ls .`).
    static func sourcesAFile(_ text: String) -> Bool {
        simpleCommands(text).contains { words in
            guard let dot = words.firstIndex(of: ".") else { return false }
            return dot == 0 || !readOnlyCommand(words)
        }
    }

    /// True when every simple command but the one `cd` is read-only and the line has no grouping,
    /// redirection, here-doc or `tee`.
    private static func onlyReadOnlyBesidesCd(_ text: String) -> Bool {
        if text.contains(where: { "()<>".contains($0) }) { return false }
        let commands = simpleCommands(text)
        if commands.contains(where: { $0.contains("{") || $0.contains("}") }) { return false }
        return commands.allSatisfy { $0.first == "cd" || readOnlyCommand($0) }
    }

    /// True when `words` start with a command on `readOnlyCommands` used only to read: no `..`
    /// part in any word, no writing option (`writingOptions`), only known-safe flags for tools that
    /// have dangerous ones (`safeFlags`, `findSafePrimaries`), and `rm` only as `rm -f` of plain
    /// file globs in this folder (no -r/-R/-d, no `/` or `~`).
    static func readOnlyCommand(_ words: [String]) -> Bool {
        guard let name = words.first, readOnlyCommands.contains(name) else { return false }
        let args = Array(words.dropFirst())
        if args.contains(where: { $0.split(separator: "/").contains("..") }) { return false }
        if args.contains(where: { word in writingOptions.contains { word.hasPrefix($0) } }) { return false }
        if args.contains(where: reachesParent) { return false }
        if name == "find" { return findArgsAreSafe(args) }
        if let flags = safeFlags[name] { return flagsAreSafe(args, flags) }
        guard name == "rm" else { return true }
        let operands = args.filter { !$0.hasPrefix("-") }
        let optionsArePlainForce = args.filter { $0.hasPrefix("-") }.allSatisfy { $0.range(of: #"^-f+$"#, options: .regularExpression) != nil }
        return optionsArePlainForce && !operands.isEmpty && operands.allSatisfy { word in
            !word.contains("/") && !word.hasPrefix("~")
                && globPattern.firstMatch(in: word, range: NSRange(word.startIndex..., in: word)) != nil
        }
    }

    /// A path part starting with a dot and a glob (`.*` matches `..` in bash 3.2).
    static let dotGlob = try! NSRegularExpression(pattern: #"(^|/)\.[^/]*[*?\[]"#)

    /// True when `word` may expand to a `..` part or into another folder: a dot glob, or a brace
    /// word with a `/`, a `..`, or a dot next to a brace or comma (`{..,x}/*`, `{.,x}.`, `x{a,.}`).
    private static func reachesParent(_ word: String) -> Bool {
        if dotGlob.firstMatch(in: word, range: NSRange(word.startIndex..., in: word)) != nil { return true }
        guard word.contains("{") || word.contains("}") else { return false }
        return word.contains("/") || word.contains("..")
            || word.range(of: #"[{,]\.|\.[,}]"#, options: .regularExpression) != nil
    }

    /// Every word starting with `-` (up to a `--`) is a known-safe flag; other words are operands
    /// or values. A value that itself starts with `-` is read as flags, so it fails closed.
    private static func flagsAreSafe(_ args: [String], _ flags: SafeFlags) -> Bool {
        for word in args {
            if word == "--" { return true }
            guard word.hasPrefix("-"), word != "-" else { continue }
            if word.hasPrefix("--") {
                let name = String(word.split(separator: "=", maxSplits: 1).first ?? "")
                guard flags.long.contains(name) else { return false }
                continue
            }
            for letter in word.dropFirst() {
                if flags.valued.contains(letter) { break }
                guard flags.short.contains(letter) else { return false }
            }
        }
        return true
    }

    /// Every word starting with `-` is a known-safe primary or a number argument (`-mtime -7`).
    private static func findArgsAreSafe(_ args: [String]) -> Bool {
        args.allSatisfy { word in
            !word.hasPrefix("-") || findSafePrimaries.contains(word)
                || findNumber.firstMatch(in: word, range: NSRange(word.startIndex..., in: word)) != nil
        }
    }

    /// True when `args` (the text after `cd`) is a space, optional -L/-P, and exactly one plain
    /// relative folder that exists now and resolves (symlinks too) inside `cwd`.
    private static func cdStaysInProject(args: String, cwd: String?, home: String, workRoots: [String]?) -> Bool {
        // Something other than a space right after the keyword (`cd<x`, `cd$x`), or no folder at all.
        guard let first = args.unicodeScalars.first, CharacterSet.whitespaces.contains(first) else { return false }
        let words = args.split(whereSeparator: \.isWhitespace).map(String.init)
        let folders = words.drop { harmlessCdOption.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
        guard folders.count == 1, let target = folders.first,
              plainRelativeFolder.firstMatch(in: target, range: NSRange(target.startIndex..., in: target)) != nil,
              !target.split(separator: "/").contains("..") else { return false }
        // The folder must exist now as a folder (symlinks followed): one that does not exist yet
        // can be made a symlink out of the project by the same command.
        guard let cwd else { return false }
        var isFolder: ObjCBool = false
        let url = URL(fileURLWithPath: target, relativeTo: URL(fileURLWithPath: cwd, isDirectory: true))
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else { return false }
        return !outsideProject(target, cwd: cwd, home: home, workRoots: workRoots)
    }

    /// True unless `path` resolves (symlinks too) inside `cwd`. No folder known, or a ".." part,
    /// counts as outside. `cwd` only counts as a project when it lies inside the home folder,
    /// below its top-level dot folders and Library, or inside a work root the person listed
    /// (`workRoots`; nil reads `~/.config/floaterm/work-roots`, see FloatWorkRoots); "/", /Users, home
    /// itself, unlisted volumes, system folders and other spellings of home (/System/Volumes/Data/...)
    /// are no boundary. Compared without case
    /// only when the home volume is case-insensitive (`homeIsCaseSensitive`).
    static func outsideProject(_ path: String, cwd: String?, home: String = NSHomeDirectory(),
                               workRoots: [String]? = nil, caseSensitive: Bool = homeIsCaseSensitive) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard let cwd, !cwd.isEmpty, !trimmed.isEmpty,
              !trimmed.split(separator: "/").contains("..") else { return true }
        func canonical(_ url: URL) -> String? {
            guard let path = resolvedPath(url.standardizedFileURL.path) else { return nil }
            return caseSensitive ? path : path.lowercased()
        }
        guard let root = canonical(URL(fileURLWithPath: cwd)) else { return true }
        // Unresolvable home: no home boundary (fail closed), listed work roots still count.
        let homeRoot = canonical(URL(fileURLWithPath: home)) ?? ""
        let listed = (workRoots ?? FloatWorkRoots.configured(home: home)).compactMap { canonical(URL(fileURLWithPath: $0)) }
        // Home itself is no boundary; a listed work root itself is (the person named that folder).
        let insideHome = !homeRoot.isEmpty && root != homeRoot && FloatWorkRoots.isInside(root, root: homeRoot)
        guard insideHome || listed.contains(where: { FloatWorkRoots.isInside(root, root: $0) }) else { return true }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard let resolved = canonical(URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: cwd, isDirectory: true))) else {
            return true
        }
        return !(resolved == root || resolved.hasPrefix(root + "/"))
    }

    /// `path` (absolute, already standardized) with every symlink resolved, also when its last parts do not
    /// exist yet: the deepest entry that exists (`lstat`, so a symlink counts, dangling or not) goes through
    /// `realpath`, and the missing parts are appended to that. A symlink whose target does not resolve
    /// (dangling, anywhere on the way) gives nil: the caller counts it as outside, since a write through it
    /// lands wherever the link points. Any lstat error other than "does not exist" also gives nil.
    /// (`resolvingSymlinksInPath` leaves the whole path unresolved when its last part is missing.)
    static func resolvedPath(_ path: String) -> String? {
        var parts = path.split(separator: "/").map(String.init)
        var missing: [String] = []
        while true {
            let prefix = "/" + parts.joined(separator: "/")
            var info = stat()
            if lstat(prefix, &info) == 0 {
                guard let real = realpath(prefix, nil) else { return nil }
                defer { free(real) }
                let base = String(cString: real)
                guard !missing.isEmpty else { return base }
                return (base == "/" ? "" : base) + "/" + missing.reversed().joined(separator: "/")
            }
            guard errno == ENOENT, let last = parts.popLast() else { return nil }
            missing.append(last)
        }
    }

    /// Whether the home folder's volume tells names apart by case. Unknown counts as case-sensitive,
    /// so a path is never folded into the project by a case it may not share.
    static let homeIsCaseSensitive: Bool = {
        let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        return values?.volumeSupportsCaseSensitiveNames ?? true
    }()

    static func isFileDialog(_ prompt: FloatPermissionPrompt) -> Bool {
        ["edit", "create", "write", "update"].contains { prompt.title.lowercased().hasPrefix($0) }
    }

    /// The pending tool call's name and, for Bash, its command and description.
    struct ToolCall: Equatable {
        let name: String
        let command: String?
        let description: String?
    }

    static func toolCall(_ data: Data) -> ToolCall? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let name = json["tool_name"] as? String else { return nil }
        let input = json["tool_input"] as? [String: Any]
        return ToolCall(name: name, command: input?["command"] as? String, description: input?["description"] as? String)
    }

    /// Marks a recent tool record that cannot be read (cut at 64 KB, or not JSON): owner-only.
    static let unreadableToolInput = "\u{0}unreadable-tool-input"

    // MARK: Per-call records (M4, audit 12/11)

    /// One tool call the pane's PreToolUse hook recorded, keyed by its tool_use_id. Every PreToolUse of the
    /// pane's Claude process (subagents too) adds its own record, so none replaces another.
    struct ToolRecord: Equatable {
        let id: String
        let call: ToolCall
        /// file_path (or notebook_path) of the input, if any.
        let filePath: String?
        /// `toolInputText`: the tool name and every string of the input, one per line.
        let inputText: String
        /// Each top-level tool_input key and its value as JSON text (`"x"`, `2`, `false`, `{"a":1}`).
        var arguments: [String: String] = [:]
        /// The top-level tool_input values that are strings, as they are.
        var strings: [String: String] = [:]
    }

    /// The pane's recent records, plus how many recent record files could not be read.
    struct ToolRecords: Equatable {
        var records: [ToolRecord]
        var unreadable: Int
    }

    /// The hook keeps at most this many records per pane (the newest).
    static let maxToolRecords = 64
    /// Records older than this are not read.
    static let toolRecordMaxAge: TimeInterval = 600

    /// Told when an approval names a dialog that is none of the recorded calls (`answerRefusal`).
    static let recordMismatchRefusal = "화면의 명령이 기록된 도구 호출과 정확히 같지 않아서 컨트롤러가 허용할 수 없어. pane_prompt_ask_owner 로 오너에게 물어"

    /// Folder of the pane's per-call records (`<usage>/<pane>.tools/<tool_use_id>.json`, FloatClaudeBridge.hookScript).
    static func toolRecordsDirectory(paneID: String) -> URL {
        FloatPaths.usageDirectory.appendingPathComponent("\(paneID).tools", isDirectory: true)
    }

    /// A hook record (the PreToolUse input JSON): nil without tool_use_id or tool_name, or when not JSON.
    static func toolRecord(_ data: Data) -> ToolRecord? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = json["tool_use_id"] as? String, !id.isEmpty,
              let call = toolCall(data), let text = toolInputText(data) else { return nil }
        let input = json["tool_input"] as? [String: Any]
        var arguments: [String: String] = [:]
        var strings: [String: String] = [:]
        for (key, value) in input ?? [:] {
            if let string = value as? String { strings[key] = string }
            if let data = try? JSONSerialization.data(withJSONObject: value,
                                                      options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]) {
                arguments[key] = String(decoding: data, as: UTF8.self)
            }
        }
        return ToolRecord(id: id, call: call, filePath: (input?["file_path"] ?? input?["notebook_path"]) as? String,
                          inputText: text, arguments: arguments, strings: strings)
    }

    /// The `.json` records in `directory` changed within `toolRecordMaxAge` of `now`, newest first,
    /// at most `maxToolRecords`. A recent file that is not a record counts as unreadable.
    static func toolRecords(in directory: URL, now: Date) -> ToolRecords {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return ToolRecords(records: [], unreadable: 0) }
        let recent: [(url: URL, at: Date)] = names.filter { $0.hasSuffix(".json") }.compactMap { name in
            let url = directory.appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  let at = attrs[.modificationDate] as? Date,
                  now.timeIntervalSince(at) < toolRecordMaxAge else { return nil }
            return (url, at)
        }
        var result = ToolRecords(records: [], unreadable: 0)
        for file in recent.sorted(by: { $0.at > $1.at }).prefix(maxToolRecords) {
            if let data = try? Data(contentsOf: file.url), let record = toolRecord(data) {
                result.records.append(record)
            } else {
                result.unreadable += 1
            }
        }
        return result
    }

    /// The pane's recent per-call records.
    static func pendingToolRecords(paneID: String, now: Date = Date()) -> ToolRecords {
        toolRecords(in: toolRecordsDirectory(paneID: paneID), now: now)
    }

    /// The records whose call is exactly what `prompt` shows (`screenShows`).
    static func matchingRecords(_ prompt: FloatPermissionPrompt, records: [ToolRecord], cwd: String?) -> [ToolRecord] {
        records.filter { screenShows(prompt, record: $0, cwd: cwd) }
    }

    /// True when `prompt` shows exactly `record`'s call. A Bash dialog: the lines under the title are the
    /// record's command, then exactly its description (lines after that are warnings); with no description,
    /// nothing more. Only screen wrapping is forgiven: runs of whitespace count as one space, and a line
    /// break may stand for one space or none (`consumeWrapped`). A file dialog: the record is an edit-type tool
    /// for the dialog's title (`fileTools`) and the path line, resolved against `cwd` when relative, is its
    /// file_path. An MCP call (`mcpShows`) and a WebFetch dialog (`webFetchShows`) as described there.
    /// Any other dialog: false (nothing to compare).
    static func screenShows(_ prompt: FloatPermissionPrompt, record: ToolRecord, cwd: String?) -> Bool {
        var lines = prompt.policyText.split(separator: "\n").dropFirst().map(String.init)[...]
        if isBashDialog(prompt) {
            guard record.call.name == "Bash", let command = record.call.command,
                  consumeWrapped(&lines, matching: command) else { return false }
            if let description = record.call.description, !squeezed(description).isEmpty {
                return consumeWrapped(&lines, matching: description)
            }
            return lines.isEmpty
        }
        if isWebFetchDialog(prompt) {
            return webFetchShows(lines, record: record)
        }
        if record.call.name.hasPrefix("mcp__") {
            return !isFileDialog(prompt) && mcpShows(lines, record: record)
        }
        if isFileDialog(prompt) {
            guard fileTools(forTitle: prompt.title).contains(record.call.name),
                  let recorded = record.filePath, !recorded.isEmpty,
                  let shown = lines.first?.trimmingCharacters(in: .whitespaces), !shown.isEmpty else { return false }
            let expanded = (shown as NSString).expandingTildeInPath
            let absolute: String
            if expanded.hasPrefix("/") {
                absolute = expanded
            } else {
                guard let cwd, !cwd.isEmpty else { return false }
                absolute = URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)).path
            }
            func standard(_ path: String) -> String { URL(fileURLWithPath: path).standardizedFileURL.path }
            return standard(absolute) == standard(recorded)
        }
        return false
    }

    /// The tools whose record may stand behind a file dialog with this title: an edit (or update) dialog is an
    /// Edit, MultiEdit or NotebookEdit call, a create (or write) dialog a Write call. Never a reading tool.
    static func fileTools(forTitle title: String) -> Set<String> {
        let lower = title.lowercased()
        if lower.hasPrefix("edit") || lower.hasPrefix("update") { return ["Edit", "MultiEdit", "NotebookEdit"] }
        if lower.hasPrefix("create") || lower.hasPrefix("write") { return ["Write"] }
        return []
    }

    static func isWebFetchDialog(_ prompt: FloatPermissionPrompt) -> Bool {
        ["fetch", "web fetch"].contains(prompt.title.lowercased())
    }

    /// A WebFetch dialog shows the record's url exactly (wrapping aside), then nothing or exactly its prompt.
    private static func webFetchShows(_ shown: ArraySlice<String>, record: ToolRecord) -> Bool {
        guard record.call.name == "WebFetch", let url = record.strings["url"], !url.isEmpty else { return false }
        var lines = shown
        guard consumeWrapped(&lines, matching: url) else { return false }
        if lines.isEmpty { return true }
        guard let prompt = record.strings["prompt"], !squeezed(prompt).isEmpty,
              consumeWrapped(&lines, matching: prompt) else { return false }
        return lines.isEmpty
    }

    /// A top-level argument on an MCP dialog: a name right after `(`'s start or a comma, then a colon.
    private static let mcpKeyPattern = try! NSRegularExpression(pattern: #"(?:^|,)([A-Za-z_][A-Za-z0-9_]*):"#)

    /// An MCP dialog shows `server - tool(key: value, …) (MCP)` (the `(MCP)` mark may also stand before the
    /// arguments). Read with whitespace removed (wrapping), it matches `record` when:
    /// - the server and tool, joined, are the record's `mcp__<server>__<tool>` joined (letters and digits
    ///   only, case aside: `_` and `-` in names cannot be told apart from the separators);
    /// - the argument names on screen are exactly the record's top-level tool_input keys, each once;
    /// - each value shows whole, as `key:<value>` between commas or the parentheses (JSON text, or a string as is).
    /// Anything cut (`…`) or not in this shape does not match.
    private static func mcpShows(_ lines: ArraySlice<String>, record: ToolRecord) -> Bool {
        var call = lines.map(compact).joined()
        guard !call.isEmpty, !call.contains("…") else { return false }
        if call.hasSuffix("(MCP)") {
            call.removeLast("(MCP)".count)
        } else if let mark = call.range(of: "(MCP)(") {
            call.replaceSubrange(mark, with: "(")
        } else {
            return false
        }
        guard call.hasSuffix(")"), let open = call.firstIndex(of: "("), open < call.index(before: call.endIndex) else { return false }
        func joined(_ name: String) -> String {
            var scalars = String.UnicodeScalarView()
            scalars.append(contentsOf: name.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
            return String(scalars).lowercased()
        }
        let header = joined(String(call[..<open]))
        guard !header.isEmpty, header == joined(String(record.call.name.dropFirst("mcp__".count))) else { return false }
        let args = String(call[call.index(after: open)..<call.index(before: call.endIndex)])
        let keys = mcpKeyPattern.matches(in: args, range: NSRange(args.startIndex..., in: args)).compactMap {
            Range($0.range(at: 1), in: args).map { String(args[$0]) }
        }
        guard keys.count == Set(keys).count, Set(keys) == Set(record.arguments.keys) else { return false }
        let bounded = "," + args + ","
        return record.arguments.allSatisfy { key, json in
            var forms = [json]
            if let string = record.strings[key] { forms.append(string) }
            return forms.contains { bounded.contains("," + compact(key + ":" + $0) + ",") }
        }
    }

    /// `text` with every run of whitespace (newlines too) as one space, trimmed.
    private static func squeezed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Takes whole leading lines that together are exactly `text` (`squeezed`), each line break standing
    /// for one space or none (the screen wraps at a space or inside a word).
    private static func consumeWrapped(_ lines: inout ArraySlice<String>, matching text: String) -> Bool {
        let target = squeezed(text)
        guard !target.isEmpty else { return false }
        var rest = Substring(target)
        while let line = lines.first {
            let piece = squeezed(line)
            guard !piece.isEmpty, rest.hasPrefix(piece) else { return false }
            rest = rest.dropFirst(piece.count)
            lines = lines.dropFirst()
            if rest.isEmpty { return true }
            if rest.first == " " { rest = rest.dropFirst() }
        }
        return false
    }

    /// nil when `choice` may be pressed on `current` for `hash` by `by`; otherwise why not. `refusal` plus
    /// the record rule: an approval by the controller or an app needs a recorded call that the screen shows
    /// exactly (`matchingRecords`); none is `recordMismatchRefusal`. The policy then reads every matching
    /// record (several can fit one screen) and any refusal wins. An unreadable record never matches and
    /// blocks nothing else. The owner, and any denial, are judged as by `refusal` alone.
    static func answerRefusal(current: FloatPermissionPrompt?, hash: String, choice: Int, by: Answerer,
                              records: ToolRecords, cwd: String?, scrub: (String) -> String = phoneScrub) -> String? {
        if let refused = refusal(current: current, hash: hash, choice: choice, by: by, cwd: cwd, scrub: scrub) {
            return refused
        }
        guard by != .owner, let current, let option = current.options.first(where: { $0.number == choice }),
              !isDenial(option) else { return nil }
        let matches = matchingRecords(current, records: records.records, cwd: cwd)
        guard !matches.isEmpty else { return recordMismatchRefusal }
        for match in matches {
            if let refused = refusal(current: current, hash: hash, choice: choice, by: by, toolInput: match.inputText,
                                     toolFilePath: match.filePath, toolCall: match.call, cwd: cwd, scrub: scrub) {
                return refused
            }
        }
        return nil
    }

    /// "tool_name" plus every string in "tool_input", one per line (pure, tested).
    static func toolInputText(_ data: Data) -> String? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var lines = [json["tool_name"] as? String ?? ""]
        func collect(_ value: Any) {
            if let s = value as? String { lines.append(s) }
            else if let d = value as? [String: Any] { d.keys.sorted().forEach { collect(d[$0]!) } }
            else if let a = value as? [Any] { a.forEach(collect) }
        }
        if let input = json["tool_input"] { collect(input) }
        return lines.joined(separator: "\n")
    }

    /// A choice that lets the command run ("Yes …"), as opposed to "No …".
    static func approves(_ option: FloatPermissionPrompt.Option) -> Bool {
        option.label.lowercased().hasPrefix("yes")
    }

    /// Labels that only deny (the phone's allowlist). Anything not on it counts as an approval for the
    /// remote and hidden-content rules, so an unknown wording fails closed.
    static let denialLabels: Set<String> = ["no", "deny", "cancel", "esc", "escape", "(esc)",
                                            "no, and tell claude what to do differently (esc)"]

    /// Pure: `option` is an explicit denial (`denialLabels`, trimmed and case-folded).
    static func isDenial(_ option: FloatPermissionPrompt.Option) -> Bool {
        denialLabels.contains(option.label.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(with: Locale(identifier: "en_US_POSIX")))
    }

    /// A choice that keeps allowing beyond this one dialog ("don't ask again", "allow all").
    static func widens(_ option: FloatPermissionPrompt.Option) -> Bool {
        let label = option.label.lowercased()
        return label.contains("don't ask again") || label.contains("dont ask again") || label.contains("allow all")
            || label.contains("always") || label.contains("during this session")
    }

    /// nil when `choice` may be pressed on `current` for `hash` by `by`; otherwise why not.
    /// The policy reads `current.policyText`, the raw full command.
    static func refusal(current: FloatPermissionPrompt?, hash: String, choice: Int, by: Answerer,
                        toolInput: String? = nil, toolFilePath: String? = nil, toolCall: ToolCall? = nil,
                        cwd: String? = nil, scrub: (String) -> String = phoneScrub) -> String? {
        guard let current else { return "지금 그 패널에 권한 확인 창이 없어" }
        guard current.hash == hash else { return "그사이 창이 바뀌었어 (지금 hash \(current.hash)). events_since 로 새 창을 보고 다시 판단해" }
        guard let option = current.options.first(where: { $0.number == choice }) else {
            return "그 창에 \(choice)번 선택지가 없어"
        }
        // Anything but an explicit denial counts as an approval here (`isDenial`): an unknown wording fails closed.
        if by != .owner, !isDenial(option), !current.complete {
            return "창 위쪽까지 다 읽지 못해서 컨트롤러가 허용할 수 없어. pane_prompt_ask_owner 로 오너에게 물어"
        }
        // As for the phone and the bot: masked, hidden or cut text is not theirs to approve. File dialogs are left to
        // the controller policy below (`ownerOnlyReason`).
        if by != .owner, !isDenial(option), hidesText(current, scrub: scrub) {
            return "가려지거나 잘린 내용이 있어서 컨트롤러가 허용할 수 없어. pane_prompt_ask_owner 로 오너에게 물어"
        }
        if by != .owner, !isDenial(option), widens(option) {
            return "「다시 묻지 않기」처럼 앞으로도 허용하는 선택지는 오너만 고를 수 있어. 1번(이번만) 또는 pane_prompt_ask_owner"
        }
        if by != .owner, !isDenial(option), let reason = ownerOnlyReason(current, toolInput: toolInput, toolFilePath: toolFilePath,
                                                                          toolCall: toolCall, cwd: cwd) {
            return "\(reason) 명령은 컨트롤러가 허용할 수 없어. pane_prompt_ask_owner 로 오너에게 물어"
        }
        return nil
    }

    /// nil when the phone may press `choice` on `current`; otherwise why not. The phone answers with the owner's
    /// authority but sees only a masked, possibly cut copy. Only plain one-time yes or explicit denial
    /// labels are allowed, and a cut dialog cannot be approved. A changed hash or a missing choice is
    /// left to `refusal` (a conflict, not a phone rule). Nor can a dialog be approved when the phone would show
    /// part of it masked or hidden (`phoneCannotShow`): a `[REDACTED]` can swallow a whole shell line.
    static func phoneRefusal(current: FloatPermissionPrompt?, hash: String, choice: Int,
                             scrub: (String) -> String = phoneScrub) -> String? {
        guard let current, current.hash == hash,
              let option = current.options.first(where: { $0.number == choice }) else { return nil }
        let label = option.label.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(with: Locale(identifier: "en_US_POSIX"))
        let yes = ["yes", "yes, proceed"].contains(label)
        let no = isDenial(option)
        guard yes || no else {
            return "「다시 묻지 않기」 등 이번만 허용하는 선택지가 아닌 답은 폰에서 고를 수 없어. Mac에서 눌러 줘"
        }
        if yes && !current.complete {
            return "창 위쪽까지 다 읽지 못해서 폰에서는 허용할 수 없어. Mac에서 창 전체를 보고 눌러 줘"
        }
        if yes && isFileDialog(current) {
            return phoneFileRefusal
        }
        if yes && phoneCannotShow(current, scrub: scrub) {
            return "명령 일부가 가려져(마스킹·보이지 않는 문자·잘림) 폰에서는 허용할 수 없어. Mac에서 창 전체를 보고 눌러 줘"
        }
        return nil
    }

    /// Told to the owner over the bot when a remote approval is refused (`remoteRefusal`).
    static let remoteMaskedRefusal = "가려진 내용이 있어서 텔레로는 승인 못 해. 맥 화면에서 직접 확인해"

    /// Told on the phone when it tries to approve an edit/write dialog: the dialog's file content is never sent.
    static let phoneFileRefusal = "파일 내용이 안 보여서 폰에서는 허용할 수 없어. Mac에서 확인해 줘"

    /// Pure: why a remote answer (the owner bot, or the external link that relays it) may not press `choice`
    /// on `current`: an approval over a dialog the remote copy shows masked, hidden or cut (`phoneCannotShow`).
    /// nil for a denial, and for the in-app sheet (the owner is at the Mac and can read the pane itself).
    static func remoteRefusal(_ answer: FloatOwnerQuestion.Answer, choice: Int, current: FloatPermissionPrompt?,
                              scrub: (String) -> String = phoneScrub) -> String? {
        switch answer {
        case .bot, .link: break
        case .button, .typed, .dismissed: return nil
        }
        // A dialog not read up to its top (`complete` false) counts as hidden too, as for the phone and controller.
        // Anything but an explicit denial (`isDenial`, the phone's list) counts as an approval: fail closed.
        guard let current, let option = current.options.first(where: { $0.number == choice }), !isDenial(option),
              !current.complete || phoneCannotShow(current, scrub: scrub) else { return nil }
        return remoteMaskedRefusal
    }

    /// How a remote reply reads against the dialog as it is now (`current`, the one named `hash`): a remote
    /// approval `remoteRefusal` refuses keeps the question open and the owner is told just the reason
    /// (`.refuse`, no unclear-answer prefix); otherwise as `replyCheck`. Once the dialog changed or closed the
    /// answer is taken and refused on press. Pure.
    static func remoteReplyCheck(_ text: String, current: FloatPermissionPrompt?, hash: String,
                                 scrub: (String) -> String = phoneScrub) -> FloatOwnerReplyCheck {
        guard let current, current.hash == hash else { return .accept }
        if let choice = choice(fromReply: text, options: current.options),
           remoteRefusal(.bot(text), choice: choice, current: current, scrub: scrub) != nil {
            return .refuse(remoteMaskedRefusal)
        }
        return replyCheck(text, options: current.options)
    }

    /// The mask the phone's copy of a dialog goes through (FloatMobileCommands.prompt, eventFields). Main thread.
    static let phoneScrub: (String) -> String = { FloatRedact.redact(FloatSecretRegistry.shared.scrub($0)) }

    /// Pure: true when the phone cannot show `prompt` as it is. The raw command (policy text) and every field
    /// must be readable by the same rule as the connected-app question (FloatAPIOwnerAsk.unreadable). The
    /// fields given may already be masked (FloatPermissionWatch.current), so one showing the mask counts too.
    /// A detail cut at `FloatPermissionPrompt.maxDetail` (ending in "…") hides the rest of the command, as
    /// the connected-app question refuses a value over its length limit.
    /// An edit/write dialog counts too: its parse keeps only the path line, so the file content is never shown.
    static func phoneCannotShow(_ prompt: FloatPermissionPrompt, scrub: (String) -> String) -> Bool {
        isFileDialog(prompt) || hidesText(prompt, scrub: scrub)
    }

    /// Pure: part of the dialog's own text is masked, hidden or cut (`phoneCannotShow` without the file-dialog rule).
    /// The controller's floor: it reads the pane, and file dialogs stay under the controller policy (`ownerOnlyReason`).
    static func hidesText(_ prompt: FloatPermissionPrompt, scrub: (String) -> String) -> Bool {
        if isCut(prompt.detail) { return true }
        let texts = [prompt.policyText, prompt.title, prompt.detail, prompt.question] + prompt.options.map(\.label)
        return texts.contains { FloatAPIOwnerAsk.unreadable($0, scrub: scrub) || $0.contains(FloatRedact.mask) }
    }

    /// Pure: a detail `FloatPermissionPrompt.parse` cut at its length cap.
    static func isCut(_ detail: String) -> Bool {
        detail.count > FloatPermissionPrompt.maxDetail && detail.hasSuffix("…")
    }

    /// Presses `choice` on the pane's dialog named `hash`. Returns the tool text.
    static func answer(paneID: String, choice: Int, hash: String, by: Answerer, appID: String? = nil) -> Result<String, FloatBrowserControl.ControlError> {
        if let reason = FloatClientAdapters.readinessRefusal(for: FloatControllerTools.surface(paneID)?.floatLaunch?.client) {
            return .failure(.init(message: reason))
        }
        let current = FloatPermissionWatch.current(paneID: paneID)
        let records = pendingToolRecords(paneID: paneID)
        if let refusal = answerRefusal(current: current, hash: hash, choice: choice, by: by, records: records,
                                       cwd: FloatUsageMonitor.shared.byPane[paneID]?.cwd) {
            if refusal == recordMismatchRefusal {
                var fields: [String: Any] = ["choice": choice, "by": by.rawValue, "records": records.records.count]
                if let appID { fields["app"] = appID }
                if let current {
                    let shown = current.eventFields()
                    fields["hash"] = current.hash
                    fields["title"] = shown["title"]
                }
                logger.notice("prompt record mismatch pane=\(paneID, privacy: .public) by=\(by.rawValue, privacy: .public)")
                FloatEvents.record("prompt_record_mismatch", paneID: paneID, fields: fields)
            }
            record(paneID: paneID, prompt: current, choice: choice, by: by, appID: appID, outcome: "refused")
            return .failure(.init(message: refusal))
        }
        guard let pane = FloatControllerTools.surface(paneID), let prompt = current else {
            return .failure(.init(message: "패널을 찾을 수 없어 (paneID 확인)"))
        }
        // A real key press picks the option; if the menu only moved to it, Enter confirms.
        FloatAccountSwitcher.pressDigit(choice, to: pane)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard FloatClientAdapters.readinessRefusal(for: pane.floatLaunch?.client) == nil else { return }
            if FloatPermissionWatch.current(paneID: paneID)?.hash == hash { FloatAccountSwitcher.pressEnter(to: pane) }
        }
        record(paneID: paneID, prompt: prompt, choice: choice, by: by, appID: appID, outcome: "pressed")
        let label = prompt.options.first { $0.number == choice }?.label ?? ""
        return .success("\(choice). \(FloatRedact.redact(label)) 을 눌렀어 (\(by.rawValue))")
    }

    private static func record(paneID: String, prompt: FloatPermissionPrompt?, choice: Int, by: Answerer, appID: String? = nil,
                               outcome: String) {
        var fields: [String: Any] = ["choice": choice, "by": by.rawValue, "outcome": outcome]
        if let appID { fields["app"] = appID }
        if let prompt {
            let shown = prompt.eventFields()
            fields["hash"] = prompt.hash
            fields["title"] = shown["title"]
            fields["detail"] = shown["detail"]
        }
        logger.notice("permission \(outcome, privacy: .public) pane=\(paneID, privacy: .public) choice=\(choice, privacy: .public) by=\(by.rawValue, privacy: .public)")
        FloatEvents.record("permission_answered", paneID: paneID, fields: fields)
    }

    // MARK: Asking the owner

    struct Pending {
        let hash: String
        let question: FloatOwnerQuestion.Handle
        let sentAt: Date
    }

    private(set) static var pending: [String: Pending] = [:]
    static let ownerWait: TimeInterval = 60 * 60
    /// At most this many options become buttons in the in-app sheet.
    static let maxSheetButtons = 4

    /// The owner's answer in a reply: exactly one option number ("1", "1번") or one yes/no word.
    /// Anything else is unclear and nothing is pressed.
    static func choice(fromReply text: String, options: [FloatPermissionPrompt.Option]) -> Int? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        if trimmed.hasSuffix("번") { trimmed.removeLast() }
        if let number = Int(trimmed), options.contains(where: { $0.number == number }) { return number }
        let yes: Set<String> = ["예", "네", "응", "ㅇㅇ", "yes", "y", "ok", "허용"]
        let no: Set<String> = ["아니", "아니요", "아뇨", "ㄴㄴ", "no", "n", "거부"]
        if no.contains(trimmed) { return options.first { !approves($0) }?.number }
        if yes.contains(trimmed) { return options.first { approves($0) && !widens($0) }?.number }
        return nil
    }

    /// How a Telegram reply reads against the dialog's options: a clear choice is taken; anything
    /// else keeps the question open and the owner is asked for just the number. Pure.
    static func replyCheck(_ text: String, options: [FloatPermissionPrompt.Option]) -> FloatOwnerReplyCheck {
        guard choice(fromReply: text, options: options) == nil else { return .accept }
        let numbers = options.map { String($0.number) }.joined(separator: ", ")
        return .retry(numbers.isEmpty ? "번호만 다시 보내 주세요." : "번호만 다시 보내 주세요: \(numbers)")
    }

    /// The option number the owner picked: a sheet button by its option, a bot reply as `choice(fromReply:)`.
    static func choice(from answer: FloatOwnerQuestion.Answer, sheetOptions: [FloatPermissionPrompt.Option],
                       currentOptions: [FloatPermissionPrompt.Option]) -> Int? {
        switch answer {
        case .button(let index): sheetOptions.indices.contains(index) ? sheetOptions[index].number : nil
        case .bot(let text), .link(let text), .typed(let text): choice(fromReply: text, options: currentOptions)
        case .dismissed: nil
        }
    }

    /// The in-app sheet's neutral default: Return presses this, which presses nothing in the pane.
    static let neutralButton = "취소 / Cancel"

    /// The in-app sheet for the pane's dialog (pure): the neutral button first and default, then
    /// up to `maxSheetButtons` options with no key.
    static func ownerSheet(name: String, prompt: FloatPermissionPrompt, note: String?)
        -> (inApp: FloatOwnerQuestion.InApp, options: [FloatPermissionPrompt.Option]) {
        let options = Array(prompt.options.prefix(maxSheetButtons))
        let inApp = FloatOwnerQuestion.InApp(
            title: "권한 확인 / Permission: \(name)",
            message: (promptLines(prompt: prompt, note: note) + ["그사이 창이 바뀌면 누르지 않아요. / Nothing is pressed if the dialog changed."])
                .joined(separator: "\n"),
            buttons: options.map { "\($0.number). \(FloatRedact.redact($0.label))" },
            neutralButton: neutralButton)
        return (inApp, options)
    }

    /// The dialog as the owner sees it: title, detail, question, options, the controller's note.
    static func promptLines(prompt: FloatPermissionPrompt, note: String?) -> [String] {
        let shown = prompt.eventFields()
        var lines = [shown["title"] as? String ?? ""]
        if let detail = shown["detail"] as? String, !detail.isEmpty { lines.append(detail) }
        lines.append(shown["question"] as? String ?? "")
        lines += (shown["options"] as? [String] ?? [])
        if let note, !note.isEmpty { lines.append("컨트롤러 메모: \(FloatRedact.redact(note))") }
        return lines
    }

    static func telegramText(prompt: FloatPermissionPrompt, pane: String, note: String?) -> String {
        (["[Floaterm 권한 확인] \(pane)"] + promptLines(prompt: prompt, note: note)
            + ["이 메시지에 번호로 답장해 줘 (예: 1). 그사이 창이 바뀌면 누르지 않아."]).joined(separator: "\n")
    }

    /// Asks the owner about the pane's dialog (in-app sheet, plus the owner bot when connected); the
    /// answer is pressed when it comes, after the hash is checked again.
    static func askOwner(paneID: String, hash: String, note: String?, completion: @escaping FloatBrowserControl.Completion) {
        if let reason = FloatClientAdapters.readinessRefusal(for: FloatControllerTools.surface(paneID)?.floatLaunch?.client) {
            return completion(.failure(.init(message: reason)))
        }
        guard let prompt = FloatPermissionWatch.current(paneID: paneID), prompt.hash == hash else {
            return completion(.failure(.init(message: "그 창이 지금 없거나 바뀌었어 (hash 확인)")))
        }
        pending[paneID]?.question.cancel()
        pending[paneID] = nil
        let name = FloatUsageMonitor.shared.byPane[paneID]?.sessionName ?? paneID
        let (inApp, sheetOptions) = ownerSheet(name: name, prompt: prompt, note: note)
        let mobile = mobileSpec(inApp: inApp, sheetOptions: sheetOptions, hash: hash) {
            FloatPermissionWatch.current(paneID: paneID)
        }
        let question = FloatOwnerQuestion.ask(
            paneID: paneID, inApp: inApp, botText: telegramText(prompt: prompt, pane: name, note: note), timeout: ownerWait,
            check: { text in
                // The dialog as it is now; once it changed or closed the answer is taken and refused on press.
                remoteReplyCheck(text, current: FloatPermissionWatch.current(paneID: paneID), hash: hash)
            },
            mobile: mobile,
            asked: { channels, error in
                let text = FloatOwnerBotText.askedPrompt(channels: channels, botError: error)
                guard channels != .none, !(channels == .botOnly && error != nil) else {
                    return completion(.failure(.init(message: text)))
                }
                FloatEvents.record("permission_owner_asked", paneID: paneID, fields: ["hash": hash, "via": channels.rawValue])
                completion(.success(.init(text: text)))
            },
            done: { answer in ownerAnswered(paneID: paneID, hash: hash, answer: answer, sheetOptions: sheetOptions) })
        pending[paneID] = Pending(hash: hash, question: question, sentAt: Date())
    }

    /// Keep phone restrictions on the ask-card channel, without changing Mac/bot owner answers.
    static func mobileSpec(inApp: FloatOwnerQuestion.InApp, sheetOptions: [FloatPermissionPrompt.Option],
                           hash: String, current: @escaping () -> FloatPermissionPrompt?) -> FloatMobileAsks.Spec {
        var spec = FloatMobileAsks.Spec(kind: .prompt, title: inApp.title, detail: inApp.message,
                                       choices: inApp.buttons, takesCode: false)
        spec.mobileRefusal = { answer in
            let check = { () -> String? in
                let prompt = current()
                guard let choice = choice(from: answer, sheetOptions: sheetOptions, currentOptions: prompt?.options ?? []) else { return nil }
                return phoneRefusal(current: prompt, hash: hash, choice: choice)
            }
            return Thread.isMainThread ? check() : DispatchQueue.main.sync(execute: check)
        }
        return spec
    }

    private static func ownerAnswered(paneID: String, hash: String, answer: FloatOwnerQuestion.Answer?,
                                      sheetOptions: [FloatPermissionPrompt.Option]) {
        guard pending[paneID]?.hash == hash else { return }
        pending[paneID] = nil
        guard let answer else {
            FloatEvents.record("permission_owner_expired", paneID: paneID, fields: ["hash": hash])
            return
        }
        if answer == .dismissed {
            FloatEvents.record("permission_owner_cancelled", paneID: paneID, fields: ["hash": hash])
            return
        }
        let current = FloatPermissionWatch.current(paneID: paneID)
        guard let choice = choice(from: answer, sheetOptions: sheetOptions, currentOptions: current?.options ?? []) else {
            FloatEvents.record("permission_owner_unclear", paneID: paneID, fields: ["hash": hash])
            return
        }
        // The reply check already told the owner; this catches a remote approval that reached here anyway.
        if remoteRefusal(answer, choice: choice, current: current) != nil {
            record(paneID: paneID, prompt: current, choice: choice, by: .owner, outcome: "refused")
            return
        }
        let label = current?.options.first { $0.number == choice }?.label ?? ""
        deliver(answer, choice: choice,
                confirmLink: { choice, done in
                    confirmLinkAnswerInApp(paneID: paneID, choice: choice, label: label) { yes in
                        FloatEvents.record("permission_owner_link_confirm", paneID: paneID,
                                           fields: ["hash": hash, "choice": choice, "granted": yes])
                        done(yes)
                    }
                },
                press: { _ = self.answer(paneID: paneID, choice: $0, hash: hash, by: .owner) })
    }

    /// Pure routing of the owner's answer: an answer from the external connection (`.link`, which any
    /// same-user program can write) presses nothing until the owner confirms it in the app; built-in
    /// bot, typed and button answers press right away. The hash is checked again when pressing.
    static func deliver(_ answer: FloatOwnerQuestion.Answer, choice: Int,
                        confirmLink: (Int, @escaping (Bool) -> Void) -> Void, press: @escaping (Int) -> Void) {
        guard case .link = answer else { return press(choice) }
        confirmLink(choice) { yes in if yes { press(choice) } }
    }

    /// The confirm sheet's buttons: Deny first, on Escape; Press has no key. Return presses nothing.
    static let linkConfirmButtons = [
        FloatSafeAlert.Button(title: "거절 / Deny", keyEquivalent: "\u{1b}"),
        FloatSafeAlert.Button(title: "누르기 / Press", keyEquivalent: ""),
    ]

    /// Only the Press button confirms; Deny, Escape and a closed sheet deny.
    static func isLinkConfirmed(_ response: NSApplication.ModalResponse) -> Bool {
        response == .alertSecondButtonReturn
    }

    static func confirmLinkAnswerInApp(paneID: String, choice: Int, label: String,
                                      modal: FloatSafeAlert.Modal? = nil, done: @escaping (Bool) -> Void) {
        guard modal != nil || !FloatTerm.isUnitTestHost else { return done(false) }
        let alert = NSAlert()
        alert.messageText = "외부 연결로 답이 왔어요. 이 옵션을 누를까요? / Press the option answered over the external connection?"
        alert.informativeText = "\(choice). \(FloatRedact.redact(label))\n\n"
            + "오너 봇 외부 연결의 답은 다른 프로그램이 쓸 수도 있어서, 권한 창은 이 앱에서 직접 확인해야 눌러요. / "
            + "External answers can be written by other programs, so Floaterm presses a prompt option only after you confirm here."
        alert.alertStyle = .warning
        FloatSafeAlert.add(linkConfirmButtons, to: alert)
        // A synthetic click can press 「누르기」: it counts only after Touch ID or the Mac password.
        let gated: (Bool) -> Void = { yes in
            FloatOwnerPresenceGate.confirm(yes, reason: "외부 연결로 온 답을 누르려면 본인 확인이 필요해", done: done)
        }
        if modal == nil, let window = FloatControllerTools.surface(paneID)?.window ?? NSApp.mainWindow ?? NSApp.keyWindow {
            alert.beginSheetModal(for: window) { gated(isLinkConfirmed($0)) }
            FloatSafeAlert.arm(alert)
        } else {
            (modal ?? .init()).runLater(alert) { gated(isLinkConfirmed($0)) }
        }
    }
}
