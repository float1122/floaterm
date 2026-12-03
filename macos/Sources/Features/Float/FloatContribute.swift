import Foundation

/// What the controller does after the user has it change Floaterm's own code.
///
/// Set in `~/.config/floaterm/contribute` (first non-comment word: `ask`, `auto` or `off`; default `ask`).
/// The file must be the user's own regular file that no one else can write; otherwise the default applies.
/// - `ask`: after every change, ask whether to contribute it upstream (a PR to github.com/float1122/floaterm).
/// - `auto`: commit (and push to the user's own configured remote) without asking; an upstream PR still
///   needs the user's yes.
/// - `off`: do not ask; open an upstream PR only when the user asks.
///
/// Foundation only: also compiled into the floatterm-mcp helper (float/build.sh), whose server
/// instructions append `instructions(for: configured())`.
enum FloatContribute {
    enum Mode: String, Equatable {
        case ask, auto, off
    }

    static let configFile = ".config/floaterm/contribute"
    static let upstream = "github.com/float1122/floaterm"

    /// Pure: the mode named by the first non-comment word, `.ask` when missing or unknown.
    static func mode(fromConfig text: String?) -> Mode {
        let word = text?
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") }
        return word.flatMap { Mode(rawValue: $0.lowercased()) } ?? .ask
    }

    /// The configured mode under `home`; `.ask` when the file is missing or others can change it.
    static func configured(home: String = NSHomeDirectory()) -> Mode {
        let path = (home as NSString).appendingPathComponent(configFile)
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), (info.st_mode & 0o022) == 0 else { return .ask }
        return mode(fromConfig: try? String(contentsOfFile: path, encoding: .utf8))
    }

    private static let scrub = "Before any upstream contribution, scan the diff for secrets, tokens, keys, "
        + "personal paths, emails, phone numbers and names and remove them; then fork -> branch -> commit -> PR "
        + "(do it or guide the user), following CONTRIBUTING.md."

    /// Pure: the controller guidance for `mode`.
    static func instructions(for mode: Mode) -> String {
        let lead = " If you are the controller pane and the user has you change Floaterm's own code: "
        switch mode {
        case .ask:
            return lead + "after the change, ALWAYS ask the user whether to contribute it upstream "
                + "(a PR to \(upstream)); 수정 完 → 매번 ask whether to 코드 기부 (PR). " + scrub
        case .auto:
            return lead + "commit it (and push to the user's own configured remote, not upstream) without asking; "
                + "never open an upstream PR without the user's yes, so still ask whether to contribute it to \(upstream). "
                + scrub
        case .off:
            return lead + "do not ask about contributing; open an upstream PR to \(upstream) only when the user asks. "
                + scrub
        }
    }
}
