import Foundation

/// Check 1 of the peer messenger: `mem secret-check` (memcore/peer_check.py), the same key rules note_set
/// uses plus personal-detail rules (phones, e-mail, home/volume paths, internal hosts, private addresses).
/// Anything that keeps the check from answering blocks the message (fail closed).
enum FloatPeerCheckOne {
    /// `done(nil)` = passed; otherwise the rule id that blocked it. `done` is called on the main thread.
    typealias Run = (_ texts: [String], _ secrets: [String], _ done: @escaping (String?) -> Void) -> Void

    static let unavailable = "check1_unavailable"

    /// Runs `python3 -B <cli> secret-check` with the texts on stdin (never in arguments).
    static func python(cli: @escaping () -> URL?, runner: FloatRemoteRunning = FloatProcessRunner()) -> Run {
        { texts, secrets, done in
            DispatchQueue.global(qos: .userInitiated).async {
                let rule = run(cli: cli(), texts: texts, secrets: secrets, runner: runner)
                DispatchQueue.main.async { done(rule) }
            }
        }
    }

    /// Blocking: the rule id, nil when every text passed, `unavailable` on any failure.
    static func run(cli: URL?, texts: [String], secrets: [String], runner: FloatRemoteRunning) -> String? {
        guard let cli, let input = try? JSONSerialization.data(withJSONObject: ["texts": texts, "secrets": secrets]) else {
            return unavailable
        }
        // A clean environment like FloatMemoryCLI's: no pane id, no inherited variables.
        let arguments = ["-i", "HOME=" + NSHomeDirectory(), "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                         "LANG=en_US.UTF-8", "PYTHONDONTWRITEBYTECODE=1", "python3", "-B", cli.path, "secret-check"]
        let result = runner.run(URL(fileURLWithPath: "/usr/bin/env"), arguments, stdin: input, timeout: 20)
        return parse(status: result.status, stdout: result.stdout)
    }

    static func parse(status: Int32, stdout: Data) -> String? {
        guard status == 0,
              let line = String(decoding: stdout, as: UTF8.self).split(separator: "\n").last,
              let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              object["ok"] as? Bool == true, let blocked = object["blocked"] as? Bool else { return unavailable }
        guard blocked else { return nil }
        let rule = object["rule"] as? String ?? "check1"
        return rule.range(of: #"^[a-z0-9_]{1,40}$"#, options: .regularExpression) != nil ? rule : "check1"
    }
}
