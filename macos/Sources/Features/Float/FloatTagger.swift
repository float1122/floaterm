import AppKit
import Foundation
import OSLog

/// The memory tagger inside Floaterm: asks once, downloads the model from Hugging Face, verifies it,
/// and runs the bundled llama-server on a random loopback port while memory is on. `mem` reaches it
/// through MEM_TAGGER_URL / MEM_TAGGER_KEY_FILE (FloatMemoryCLI.environment). Settings ▸ 기억 ▸
/// 태그 모델 can point `mem` at a local tagger or an outside server instead (FloatTaggerSource); then
/// nothing is downloaded or started here. Main thread only.
@MainActor
final class FloatTagger: ObservableObject {
    static let shared = FloatTagger()
    nonisolated static let consentKey = "FloatTaggerDownloadConsent"  // "yes" / "no"
    private static let logger = Logger(subsystem: "do.float.term", category: "tagger")
    private static let healthTimeout: TimeInterval = 90
    private static let maxRestarts = 2
    /// One more port when the trust check fails (a lost port race or an impostor).
    private static let maxPortRetries = 1

    enum State: Equatable {
        case off
        case needsConsent
        case declined
        case downloading(Double)
        case verifying
        case starting
        case ready
        /// The user's MEM_TAGGER_URL env override.
        case external(String)
        /// Settings ▸ 기억 ▸ 태그 모델 ▸ 로컬 태거.
        case local(String)
        /// Settings ▸ 기억 ▸ 태그 모델 ▸ 외부 서버.
        case remote(String)
        case unavailable
        case failed(String)

        /// The status line in Settings ▸ 기억. Never carries a key (states hold none).
        var label: String {
            switch self {
            case .off: "기억이 꺼져 있어"
            case .needsConsent: "모델을 받을지 물어보는 중"
            case .declined: "안 받았어 — 태그 없이 저장돼"
            case .downloading: "받는 중…"
            case .verifying: "받은 파일 확인 중 (sha256)…"
            case .starting: "태그 서버 켜는 중…"
            case .ready: "켜짐 — 이 맥 안에서 태깅해"
            case .external: "MEM_TAGGER_URL 서버를 써"
            case .local(let url): "로컬 태거를 써: \(url)"
            case .remote(let url): "외부 서버를 써: \(url)"
            case .unavailable: "이 빌드에는 llama-server가 없어 (float/build.sh로 빌드)"
            case .failed(let reason): reason
            }
        }
    }

    @Published private(set) var state: State = .off

    private var process: Process?
    private var downloader: FloatTaggerDownloader?
    private var verified = false
    private var restarts = 0
    private var portRetries = 0
    private var wanted = false
    /// The source picked at the last start; the embedded steps run only while it is `.embedded`.
    private var source: FloatTaggerSourceResolution = .embedded
    private var quitObserver: NSObjectProtocol?

    private var embeddedWanted: Bool { wanted && source.runsEmbeddedServer }

    nonisolated static var consent: String? {
        get { UserDefaults.standard.string(forKey: consentKey) }
        set { UserDefaults.standard.set(newValue, forKey: consentKey) }
    }

    // MARK: Lifecycle (FloatMemory.start / stop)

    func start() {
        wanted = true
        restarts = 0
        portRetries = 0
        source = Self.currentSource()
        installQuitObserver()
        syncExternalKeyFile()
        Self.logger.notice("\(FloatTaggerSource.logLine(self.source), privacy: .public)")
        switch source {
        case .userOverride(let url):
            state = .external(url)
            return
        case .local(let url):
            // `mem` will not call a tagger without a key file. A local listener gets its own random
            // one (it guards nothing), never the embedded server's tagger.key.
            do {
                try FloatMemory.ensureOwnerToken(at: FloatTaggerFiles.localKeyFile)
                state = .local(url)
            } catch {
                state = .failed("태그 키 파일을 못 만들었어: \(error.localizedDescription)")
            }
            return
        case .external(let url):
            state = FloatTaggerExternalKey().read() == nil
                ? .failed("외부 서버 API 키가 없어. 설정 ▸ 기억 ▸ 태그 모델에서 저장해 줘.") : .remote(url)
            return
        case .invalid(let kind, let reason):
            state = .failed("\(kind.label): \(reason)")
            return
        case .embedded:
            break
        }
        guard FloatTaggerFiles.serverBinary != nil else {
            state = .unavailable
            return
        }
        if FloatTaggerFiles.fileSize(FloatTaggerFiles.modelFile) == FloatTaggerModel.size {
            verifyAndLaunch(FloatTaggerFiles.modelFile)
            return
        }
        switch Self.consent {
        case "yes": download()
        case "no": state = .declined
        default:
            state = .needsConsent
            // After the current event (a settings toggle) finishes.
            DispatchQueue.main.async { [weak self] in self?.askConsent() }
        }
    }

    func stop() {
        wanted = false
        downloader?.cancel()
        downloader = nil
        stopServer()
        syncExternalKeyFile()
        state = .off
    }

    /// Settings ▸ 기억 ▸ 태그 모델 changed: stop whatever runs and start again the new way.
    /// Switching away from 내장 stops the embedded server; switching back starts it as usual.
    func applySource() {
        guard wanted else {
            syncExternalKeyFile()
            return
        }
        downloader?.cancel()
        downloader = nil
        stopServer()
        start()
    }

    nonisolated static func currentSource() -> FloatTaggerSourceResolution {
        FloatTaggerSource.resolve(processEnv: ProcessInfo.processInfo.environment, settings: .load())
    }

    /// The external key file holds the key only while memory is on and 외부 서버 is the active
    /// choice (and no env override wins); otherwise it is emptied.
    private func syncExternalKeyFile() {
        let key = FloatTaggerExternalKey()
        if wanted, case .external = source {
            key.writeFile()
        } else {
            key.clearFile()
        }
    }

    /// The one consent dialog. Also reachable from Settings ▸ 기억 while the model is missing.
    func askConsent() {
        guard embeddedWanted, state == .needsConsent || state == .declined else { return }
        let alert = NSAlert()
        alert.messageText = "태그 모델을 받을까?"
        alert.informativeText = """
            기억에 태그를 다는 작은 모델(\(FloatTaggerModel.sizeLabel), \(FloatTaggerModel.license))을 Hugging Face에서 한 번 받아. 태깅은 이 맥 안에서만 돌아.

            안 받아도 기억은 저장되고 본문 검색은 돼. 나중에 설정 ▸ 기억에서 받을 수 있어.
            """
        alert.addButton(withTitle: "받기")
        alert.addButton(withTitle: "나중에")
        if alert.runModal() == .alertFirstButtonReturn {
            Self.consent = "yes"
            download()
        } else {
            Self.consent = "no"
            state = .declined
        }
    }

    /// Settings button: the click is the consent.
    func downloadNow() {
        Self.consent = "yes"
        wanted = true
        source = Self.currentSource()
        guard source.runsEmbeddedServer else { return }
        download()
    }

    // MARK: Download

    private func download(attempt: Int = 1) {
        guard embeddedWanted, downloader == nil else { return }
        let model = FloatTaggerFiles.modelFile
        let partial = FloatTaggerFiles.partialFile
        let plan = FloatTaggerDownloadPlan.make(modelSize: FloatTaggerFiles.fileSize(model),
                                                partialSize: FloatTaggerFiles.fileSize(partial),
                                                expected: FloatTaggerModel.size)
        if plan == .verifyExisting {
            verifyAndLaunch(model)
            return
        }
        do {
            try FileManager.default.createDirectory(at: FloatTaggerFiles.modelsDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            state = .failed("모델 폴더를 못 만들었어: \(error.localizedDescription)")
            return
        }
        let start = FloatTaggerFiles.fileSize(partial) ?? 0
        state = .downloading(Double(plan == .fresh ? 0 : start) / Double(FloatTaggerModel.size))
        Self.logger.notice("tagger: download \(FloatTaggerModel.fileName, privacy: .public) attempt \(attempt, privacy: .public) from byte \(plan == .fresh ? 0 : start, privacy: .public)")
        let loader = FloatTaggerDownloader(plan: plan, partial: partial) { [weak self] bytes in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, case .downloading = self.state else { return }
                    self.state = .downloading(min(1, Double(bytes) / Double(FloatTaggerModel.size)))
                }
            }
        } done: { [weak self] error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.downloadFinished(error: error, attempt: attempt) }
            }
        }
        downloader = loader
        loader.start()
    }

    private func downloadFinished(error: Error?, attempt: Int) {
        downloader = nil
        guard embeddedWanted else { return }
        let partial = FloatTaggerFiles.partialFile
        let size = FloatTaggerFiles.fileSize(partial) ?? 0
        if error == nil, size == FloatTaggerModel.size {
            verifyAndLaunch(partial)
            return
        }
        if size > FloatTaggerModel.size {
            try? FileManager.default.removeItem(at: partial)
        }
        let reason = error?.localizedDescription ?? "파일이 덜 받아졌어"
        Self.logger.error("tagger: download attempt \(attempt, privacy: .public) failed: \(reason, privacy: .public)")
        if let delay = FloatTaggerDownloadPlan.retryDelay(attempt: attempt) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.download(attempt: attempt + 1) }
        } else {
            state = .failed("모델을 못 받았어: \(reason). 다시 받기를 눌러 줘.")
        }
    }

    /// sha256 off the main thread; a downloaded .part becomes the model only when it matches.
    private func verifyAndLaunch(_ file: URL) {
        if verified, file == FloatTaggerFiles.modelFile {
            launchServer()
            return
        }
        state = .verifying
        DispatchQueue.global(qos: .utility).async {
            let ok = (try? FloatTaggerDownloadPlan.verify(file, sha256: FloatTaggerModel.sha256)) ?? false
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in self?.verifiedFile(file, ok: ok) }
            }
        }
    }

    private func verifiedFile(_ file: URL, ok: Bool) {
        guard embeddedWanted else { return }
        let model = FloatTaggerFiles.modelFile
        guard ok else {
            try? FileManager.default.removeItem(at: file)
            Self.logger.error("tagger: sha256 mismatch; file removed")
            state = .failed("받은 모델이 원본과 달라(sha256). 다시 받기를 눌러 줘.")
            return
        }
        if file != model {
            do {
                try? FileManager.default.removeItem(at: model)
                try FileManager.default.moveItem(at: file, to: model)
            } catch {
                state = .failed("모델을 저장하지 못했어: \(error.localizedDescription)")
                return
            }
            Self.logger.notice("tagger: downloaded \(FloatTaggerModel.fileName, privacy: .public) (\(FloatTaggerModel.size, privacy: .public) bytes), sha256 ok")
        }
        verified = true
        launchServer()
    }

    // MARK: Server process

    private func launchServer() {
        guard embeddedWanted, process == nil, let binary = FloatTaggerFiles.serverBinary else { return }
        guard let port = FloatTaggerServer.pickFreePort() else {
            state = .failed("빈 포트를 못 찾았어")
            return
        }
        do {
            try FloatMemory.ensureOwnerToken(at: FloatTaggerFiles.keyFile)  // same 0600 random-hex file shape
        } catch {
            state = .failed("태그 서버 키를 못 만들었어: \(error.localizedDescription)")
            return
        }
        Self.stopOrphan(binary: binary)
        let server = Process()
        server.executableURL = binary
        server.arguments = FloatTaggerServer.arguments(model: FloatTaggerFiles.modelFile, port: port,
                                                       keyFile: FloatTaggerFiles.keyFile)
        server.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"]
        server.standardInput = FileHandle.nullDevice
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        server.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.serverEnded(ended) }
            }
        }
        do {
            try server.run()
        } catch {
            state = .failed("태그 서버가 안 떴어: \(error.localizedDescription)")
            return
        }
        process = server
        try? String(server.processIdentifier).write(to: FloatTaggerFiles.pidFile, atomically: true, encoding: .utf8)
        installQuitObserver()
        state = .starting
        Self.logger.notice("tagger: llama-server pid \(server.processIdentifier, privacy: .public) on 127.0.0.1:\(port, privacy: .public)")
        waitForHealth(server, port: port, deadline: Date().addingTimeInterval(Self.healthTimeout))
    }

    private func waitForHealth(_ server: Process, port: Int, deadline: Date) {
        let url = FloatTaggerServer.baseURL(port: port)
        guard process === server else { return }
        var request = URLRequest(url: URL(string: url + "/health")!)
        request.timeoutInterval = 2
        URLSession.shared.dataTask(with: request) { _, response, _ in
            let ok = (response as? HTTPURLResponse)?.statusCode == 200
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, self.process === server else { return }
                    if ok {
                        self.verifyAndPublish(server, port: port)
                    } else if Date() < deadline {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                            self?.waitForHealth(server, port: port, deadline: deadline)
                        }
                    } else {
                        self.rejectServer("server not healthy in time")
                    }
                }
            }
        }.resume()
    }

    /// The URL reaches `mem` only after the port is proven to be the child's (before the key is sent)
    /// and the server answers 200 with the key and 401 without it.
    private func verifyAndPublish(_ server: Process, port: Int) {
        let pid = server.processIdentifier
        guard server.isRunning, FloatTaggerTrust.isListening(pid: pid, port: port) else {
            rejectServer("port \(port) is not held by pid \(pid)")
            return
        }
        guard let key = (try? String(contentsOf: FloatTaggerFiles.keyFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            rejectServer("key file unreadable")
            return
        }
        let url = FloatTaggerServer.baseURL(port: port)
        FloatTaggerTrust.probe(baseURL: url, key: key) { keyed, anonymous in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, self.process === server else { return }
                    let verdict = FloatTaggerTrust.verdict(childPID: pid, running: server.isRunning, port: port,
                                                           keyedStatus: keyed, anonymousStatus: anonymous,
                                                           owns: FloatTaggerTrust.isListening)
                    switch verdict {
                    case .publish:
                        FloatTaggerServer.setEmbeddedURL(url)
                        self.state = .ready
                        Self.logger.notice("tagger: ready at \(url, privacy: .public) (pid \(pid, privacy: .public) owns the port)")
                    case .reject(let reason):
                        self.rejectServer(reason)
                    }
                }
            }
        }
    }

    /// Nothing is published; the child is stopped and one fresh port is tried before tagging stays off.
    private func rejectServer(_ reason: String) {
        Self.logger.error("tagger: not publishing: \(reason, privacy: .public)")
        stopServer()
        guard embeddedWanted else { return }
        if portRetries < Self.maxPortRetries {
            portRetries += 1
            launchServer()
        } else {
            state = .failed("태그 서버를 확인하지 못해서 껐어. 기억은 태그 없이 저장돼.")
        }
    }

    private func serverEnded(_ ended: Process) {
        guard process === ended else { return }
        process = nil
        FloatTaggerServer.setEmbeddedURL(nil)
        try? FileManager.default.removeItem(at: FloatTaggerFiles.pidFile)
        guard embeddedWanted else { return }
        Self.logger.error("tagger: llama-server exited (\(ended.terminationStatus, privacy: .public))")
        if restarts < Self.maxRestarts {
            restarts += 1
            launchServer()
        } else {
            state = .failed("태그 서버가 계속 멈춰. 기억은 태그 없이 저장돼.")
        }
    }

    private func stopServer() {
        FloatTaggerServer.setEmbeddedURL(nil)
        guard let server = process else { return }
        process = nil
        if server.isRunning { server.terminate() }
        try? FileManager.default.removeItem(at: FloatTaggerFiles.pidFile)
    }

    private func installQuitObserver() {
        guard quitObserver == nil else { return }
        quitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.wanted = false
                self?.stopServer()
                FloatTaggerExternalKey().clearFile()
            }
        }
    }

    /// A server left behind by a crash: stopped by PID, and only if that PID is still our binary.
    private static func stopOrphan(binary: URL) {
        guard let text = try? String(contentsOf: FloatTaggerFiles.pidFile, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return }
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0,
              String(cString: buffer) == binary.resolvingSymlinksInPath().path else { return }
        kill(pid, SIGTERM)
        logger.notice("tagger: stopped a leftover llama-server pid \(pid, privacy: .public)")
    }
}

/// Streams the model into the .part file, appending on a 206 resume.
final class FloatTaggerDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let plan: FloatTaggerDownloadPlan
    private let partial: URL
    private let progress: (Int64) -> Void
    private let done: (Error?) -> Void
    private var session: URLSession?
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var lastReport = Date.distantPast
    private var failure: Error?

    init(plan: FloatTaggerDownloadPlan, partial: URL, progress: @escaping (Int64) -> Void, done: @escaping (Error?) -> Void) {
        self.plan = plan
        self.partial = partial
        self.progress = progress
        self.done = done
    }

    func start() {
        var request = URLRequest(url: FloatTaggerModel.downloadURL)
        request.setValue("floaterm", forHTTPHeaderField: "User-Agent")
        if let range = plan.rangeHeader { request.setValue(range, forHTTPHeaderField: "Range") }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: queue)
        self.session = session
        session.dataTask(with: request).resume()
    }

    func cancel() {
        session?.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        do {
            switch plan.write(forStatus: status) {
            case .append:
                let file = try FileHandle(forWritingTo: partial)
                written = Int64(try file.seekToEnd())
                handle = file
            case .truncate:
                guard FileManager.default.createFile(atPath: partial.path, contents: nil,
                                                     attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                handle = try FileHandle(forWritingTo: partial)
                written = 0
            case .fail:
                throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "HTTP \(status)"])
            }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let handle, failure == nil else { return }
        do {
            try handle.write(contentsOf: data)
            written += Int64(data.count)
        } catch {
            failure = error
            dataTask.cancel()
            return
        }
        if Date().timeIntervalSince(lastReport) > 0.25 {
            lastReport = Date()
            progress(written)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        session.finishTasksAndInvalidate()
        progress(written)
        done(failure ?? error)
    }
}
