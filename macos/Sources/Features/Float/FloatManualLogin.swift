import Foundation
import OSLog

/// Pure pieces of the manual login (`claude auth login`, then `claude setup-token`) that run in
/// a FloatTerm terminal window. The CLI opens the system browser itself; nothing is shimmed and no
/// FloatTerm login window is opened. Each CLI step runs under `script` (output lands in a 0600
/// capture), and the shell appends a marker to the capture once its step has ended.
enum FloatManualLoginScript {
    /// Written to a capture by the shell after its CLI step ends, success or not.
    static let stepDoneMarker = "FLOAT_STEP_DONE"

    /// One CLI step. The pty is widened first so a printed URL is never hard-wrapped by the
    /// terminal width. `env -u` drops the long-lived token for setup-token. No token is ever
    /// part of the command.
    static func cliStep(_ subcommand: [String], captureFile: URL, unsetToken: Bool = false) -> String {
        let unset = unsetToken ? "-u \(FloatClaudeToken.envKey) " : ""
        let inner = "stty cols 1000 2>/dev/null; exec \"$@\""
        return "script -q \(FloatClaudeBridge.shellQuoted(captureFile.path)) /bin/sh -c '\(inner)' float-cli "
            + "env \(unset)\(subcommand.joined(separator: " "))"
    }

    /// Appends the marker to a capture once its step has ended. Guarded: a capture that was
    /// already wiped (token saved early) is never recreated, so no leftover file is written.
    static func markStepDone(captureFile: URL) -> String {
        let file = FloatClaudeBridge.shellQuoted(captureFile.path)
        return "[ -e \(file) ] && printf '%s\\n' \(stepDoneMarker) >> \(file)"
    }

    /// Printed in the terminal, and posted as a notification, before each browser approval.
    static func approvalNotice(email: String?) -> String {
        let trimmed = email?.trimmingCharacters(in: .whitespaces) ?? ""
        let who = trimmed.isEmpty ? "이 프로필에 쓸" : trimmed
        return "브라우저에서 \(who) 계정으로 승인해야 해. 다른 계정이면 로그아웃 후 승인해줘."
    }

    /// The whole manual login in one terminal window: login, then (on success) the mark and the
    /// token step, then the status line. `umask 077` keeps any file the shell creates at 0600.
    /// `float_rc` keeps the login's exit status across the marker.
    static func loginScript(markCommand: String, loginCapture: URL, tokenCapture: URL?, approvalNotice: String) -> String {
        let notice = "printf '%s\\n' \(FloatClaudeBridge.shellQuoted(approvalNotice))"
        var parts = [
            "unset \(FloatClaudeToken.envKey)",
            "umask 077",
            notice,
            cliStep(["claude", "auth", "login"], captureFile: loginCapture),
            "float_rc=$?",
            markStepDone(captureFile: loginCapture),
        ]
        if let tokenCapture {
            let tokenStep = [
                notice,
                cliStep(["claude", "setup-token"], captureFile: tokenCapture, unsetToken: true),
                markStepDone(captureFile: tokenCapture),
            ]
            parts.append("if [ $float_rc -eq 0 ]; then \(markCommand); \(tokenStep.joined(separator: "; ")); else \(markStepDone(captureFile: tokenCapture)); fi")
        } else {
            parts.append("if [ $float_rc -eq 0 ]; then \(markCommand); fi")
        }
        parts.append("claude auth status")
        return parts.joined(separator: "; ")
    }

    /// Reads one capture: true once its step has ended.
    static func isStepDone(_ raw: String) -> Bool {
        raw.contains(stepDoneMarker)
    }

    /// "<프로필> (<email>) 로그인" (or another action, e.g. 재로그인). No email: no parentheses.
    static func windowTitle(profileName: String, email: String?, action: String = "로그인") -> String {
        let trimmed = email?.trimmingCharacters(in: .whitespaces) ?? ""
        let who = trimmed.isEmpty ? profileName : "\(profileName) (\(trimmed))"
        return "\(who) \(action)"
    }
}

/// Main thread only. Watches one manual login step's capture until its marker appears, the
/// capture is wiped, or the lifetime ends. It never opens a window: the CLI opens the browser.
final class FloatManualLoginWatch {
    enum End: Equatable {
        case stepDone
        case captureGone
        case lifetime
    }

    static let pollInterval: TimeInterval = 1
    /// Watches still running, so their timers stay alive without an owner.
    private static var active: [FloatManualLoginWatch] = []

    private let file: URL
    private let onEnd: (End) -> Void
    private var timer: Timer?
    private var startedAt = Date()
    private var ended = false

    init(file: URL, onEnd: @escaping (End) -> Void) {
        self.file = file
        self.onEnd = onEnd
    }

    func start() {
        startedAt = Date()
        Self.active.append(self)
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    private func poll() {
        guard !ended else { return }
        guard FileManager.default.fileExists(atPath: file.path) else {
            return end(.captureGone)
        }
        let raw = FloatTokenCapture.readText(file)
        if FloatManualLoginScript.isStepDone(raw) {
            return end(.stepDone)
        }
        if Date().timeIntervalSince(startedAt) > FloatTokenCapture.lifetime {
            end(.lifetime)
        }
    }

    private func end(_ reason: End) {
        guard !ended else { return }
        ended = true
        timer?.invalidate()
        timer = nil
        Self.active.removeAll { $0 === self }
        onEnd(reason)
    }
}
