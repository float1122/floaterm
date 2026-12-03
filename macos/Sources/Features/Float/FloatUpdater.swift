import AppKit
import OSLog

/// An update that is staged and ready to be swapped in on restart.
struct FloatStagedUpdate: Equatable {
    let appURL: URL
    let readyMarker: URL

    /// Written by the app right before it quits; apply.sh swaps only if it exists.
    var applyFlag: URL { readyMarker.deletingLastPathComponent().appendingPathComponent("APPLY") }
}

/// What the controller gets back from an unattended apply.
enum FloatUnattendedApply: Equatable {
    case applying
    case nothingStaged
    case failed(String)
}

/// Where staged updates come from. A future `FloatWebFeedSource` would plug in
/// here: download, verify the signature, stage into a directory, then return it.
protocol FloatUpdateSource {
    func checkForUpdate() -> FloatStagedUpdate?
}

/// Current behavior: `float/build.sh --install` stages `FloatTerm.app` plus a
/// `READY` marker in one local directory.
struct FloatLocalStagingSource: FloatUpdateSource {
    let directory: URL

    func checkForUpdate() -> FloatStagedUpdate? {
        let app = directory.appendingPathComponent("FloatTerm.app", isDirectory: true)
        let marker = directory.appendingPathComponent("READY")
        let fm = FileManager.default
        guard fm.fileExists(atPath: marker.path), fm.fileExists(atPath: app.path) else { return nil }
        return FloatStagedUpdate(appURL: app, readyMarker: marker)
    }
}

/// Self-update for local builds. `float/build.sh --install` stages the new
/// app while FloatTerm runs; FloatTerm offers to restart into it. The swap
/// happens after we exit, and the layout plus every Claude session
/// (via FloatSessionTracker) comes back on relaunch.
final class FloatUpdater: ObservableObject {
    static let shared = FloatUpdater()

    private static let logger = Logger(subsystem: "do.float.term", category: "updater")
    private static let pollInterval: TimeInterval = 10
    /// If the app is still alive this long after terminate returned, quit was cancelled.
    private static let cancelCheckDelay: TimeInterval = 3
    /// Unattended applies answer the caller first; the quit follows after this grace period.
    private static let replyGrace: TimeInterval = 0.5

    static var stagingDirectory: URL { FloatPaths.supportDirectory.appendingPathComponent("update", isDirectory: true) }

    /// Written with the apply (epoch seconds). The next launch reads it once to nudge resumed panes.
    static var resumeMarker: URL { stagingDirectory.appendingPathComponent("RESUME_NUDGE") }

    @Published private(set) var isUpdateReady = false

    /// Set while restarting for an update so the quit confirmation is skipped.
    /// Reset if termination turns out to be cancelled.
    private(set) var isApplying = false
    private let source: FloatUpdateSource
    private var staged: FloatStagedUpdate?
    private var applyJob: ApplyJob?
    private var timer: Timer?
    private var notified = false

    /// When the staged app was marked ready (READY marker mtime); nil when nothing is staged.
    var stagedAt: Date? {
        guard let staged else { return nil }
        let values = try? staged.readyMarker.resourceValues(forKeys: [.contentModificationDateKey])
        return values?.contentModificationDate
    }

    private struct ApplyJob {
        let process: Process
        let applyFlag: URL
    }

    init(source: FloatUpdateSource = FloatLocalStagingSource(directory: FloatUpdater.stagingDirectory)) {
        self.source = source
    }

    func start() {
        guard timer == nil else { return }
        check()
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in self?.check() }
        timer.tolerance = 3
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func check() {
        staged = source.checkForUpdate()
        let ready = staged != nil
        guard ready != isUpdateReady else { return }
        isUpdateReady = ready
        if ready && !notified {
            notified = true
            notifyReady()
        }
    }

    private func notifyReady() {
        let pane = TerminalController.all.first?.focusedSurface
        pane?.showUserNotification(title: "🔄 Floaterm 새 버전 준비됨", body: "메뉴 ▸ 프리셋 ▸ 새 버전 적용 을 누르면 재시작하면서 적용돼. 패널과 Claude 세션은 다시 열려.", requireFocus: false)
    }

    func confirmAndApply() {
        guard let staged else { return }
        let alert = NSAlert()
        alert.messageText = "새 버전으로 재시작할까?"
        alert.informativeText = "Floaterm이 잠깐 꺼졌다가 새 버전으로 다시 켜져. 창 배치와 프리셋, Claude 세션(claude --resume)은 자동으로 다시 열려. 지금 실행 중인 작업은 중단돼."
        alert.addButton(withTitle: "재시작해서 적용")
        alert.addButton(withTitle: "나중에")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        apply(staged, unattended: false)
    }

    /// True when a restart target is staged right now. Main thread only.
    func hasStagedUpdate() -> Bool {
        check()
        return staged != nil
    }

    /// Controller path (app_apply_update): restarts into the staged build with no dialog.
    /// Main thread only. The caller gets its answer before the app quits.
    func applyStagedUnattended() -> FloatUnattendedApply {
        // Covers direct, scheduled, forced and quiet controller update paths.
        guard !FloatControllerTools.allPanes().contains(where: {
            FloatClientAdapters.readinessRefusal(for: $0.pane.floatLaunch?.client) != nil
        }) else { return .failed("readiness_unavailable") }
        // Quit confirmation is skipped while applying, so a second request just reports it.
        guard !isApplying else { return .applying }
        check()
        guard let staged else { return .nothingStaged }
        guard apply(staged, unattended: true) else {
            return .failed("업데이트 적용 준비에 실패해서 재시작 안 했어 (로그 확인)")
        }
        return .applying
    }

    /// Returns false when the apply could not start; nothing is quit then.
    @discardableResult
    private func apply(_ update: FloatStagedUpdate, unattended: Bool) -> Bool {
        let script = """
        #!/bin/sh
        # FloatTerm self-update: wait for the old app to exit, swap, relaunch.
        PID="$1"; APP="$2"; NEW="$3"; READY="$4"; APPLY="$5"
        while kill -0 "$PID" 2>/dev/null; do sleep 0.2; done
        if [ -f "$APPLY" ] && [ -d "$NEW" ]; then
          rm -rf "$APP.old"
          mv "$APP" "$APP.old" && { mv "$NEW" "$APP" || mv "$APP.old" "$APP"; }
          # NEW is gone only when it was moved into place (swap succeeded).
          [ -d "$NEW" ] || rm -f "$READY"
          [ -x "$APP/Contents/MacOS/ghostty" ] && rm -rf "$APP.old"
        fi
        rm -f "$APPLY"
        open "$APP"

        """
        let scriptURL = Self.stagingDirectory.appendingPathComponent("apply.sh")
        do {
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try Data().write(to: update.applyFlag)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
            process.arguments = [
                "/bin/sh", scriptURL.path,
                String(ProcessInfo.processInfo.processIdentifier),
                Bundle.main.bundleURL.path,
                update.appURL.path,
                update.readyMarker.path,
                update.applyFlag.path,
            ]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            applyJob = ApplyJob(process: process, applyFlag: update.applyFlag)
        } catch {
            Self.logger.error("update apply failed: \(error.localizedDescription, privacy: .public)")
            try? FileManager.default.removeItem(at: update.applyFlag)
            // Unattended callers get the failure as their reply, never a modal nobody is there to answer.
            if !unattended {
                let alert = NSAlert()
                alert.messageText = "업데이트를 적용하지 못했어"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
            return false
        }
        // The next launch nudges the resumed panes. Best effort: a missing marker only skips the nudge.
        try? Data(String(Date().timeIntervalSince1970).utf8).write(to: Self.resumeMarker, options: .atomic)
        // Save every window's state (and the Claude sessions) before quitting.
        FloatLayoutStore.shared.saveNow()
        TerminalController.all.forEach { $0.window?.invalidateRestorableState() }
        isApplying = true
        if unattended {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.replyGrace) { [weak self] in self?.quitForApply() }
        } else {
            quitForApply()
        }
        return true
    }

    private func quitForApply() {
        NSApp.terminate(nil)
        // Still running after terminate returned means quit was cancelled.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.cancelCheckDelay) { [weak self] in
            self?.abandonApplyIfQuitCancelled()
        }
    }

    private func abandonApplyIfQuitCancelled() {
        guard isApplying, let job = applyJob else { return }
        Self.logger.notice("quit was cancelled; abandoning pending update apply")
        if job.process.isRunning { job.process.terminate() }
        try? FileManager.default.removeItem(at: job.applyFlag)
        try? FileManager.default.removeItem(at: Self.resumeMarker)
        applyJob = nil
        isApplying = false
    }
}
