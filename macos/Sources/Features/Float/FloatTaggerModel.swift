import CryptoKit
import Darwin
import Foundation

// Memory tags come from the FloatDo tagger (Qwen3-0.6B fine-tune, Apache-2.0), run by a bundled
// llama-server (llama.cpp, MIT). The model is not in the app: Floaterm downloads it from Hugging
// Face once the owner agrees. Pure parts here; FloatTagger.swift holds the download and the process.

/// The pinned model file on Hugging Face. Bump revision, size and sha256 together.
enum FloatTaggerModel {
    static let repo = "FloatDo/qwen3-0.6b-float-right-tagger-GGUF"
    static let revision = "d21a6b3a703d2689e5539390cd3a0d65712ab73b"
    static let fileName = "qwen3-0.6b-float-right-tagger-Q4_K_M.gguf"
    static let size: Int64 = 484_219_680
    static let sha256 = "cafe9c8d34d4fdef98ed60fdfc4e750a50502f62eecd2ff3e1387dec590594fc"
    static let license = "Apache-2.0"
    static let baseModel = "Qwen/Qwen3-0.6B"

    static var downloadURL: URL {
        URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(fileName)")!
    }

    static var pageURL: URL { URL(string: "https://huggingface.co/\(repo)")! }

    /// "462MB" (MiB, as Finder-ish people read it).
    static var sizeLabel: String { "\(size / 1_048_576)MB" }
}

enum FloatTaggerFiles {
    static func modelsDirectory(support: URL) -> URL {
        support.appendingPathComponent("models", isDirectory: true)
    }

    static func modelFile(support: URL) -> URL {
        modelsDirectory(support: support).appendingPathComponent(FloatTaggerModel.fileName)
    }

    static func partialFile(support: URL) -> URL {
        modelsDirectory(support: support).appendingPathComponent(FloatTaggerModel.fileName + ".part")
    }

    static var modelsDirectory: URL { modelsDirectory(support: FloatPaths.supportDirectory) }
    static var modelFile: URL { modelFile(support: FloatPaths.supportDirectory) }
    static var partialFile: URL { partialFile(support: FloatPaths.supportDirectory) }
    /// 0600 key shared by the embedded server (--api-key-file) and `mem` (MEM_TAGGER_KEY_FILE).
    static var keyFile: URL { FloatMemoryPaths.directory.appendingPathComponent("tagger.key") }
    /// 0600 random key for a user-run local tagger; never the embedded server's tagger.key.
    static var localKeyFile: URL { FloatMemoryPaths.directory.appendingPathComponent("tagger-local.key") }
    /// 0600 copy of the external server's Keychain key, filled only while 외부 서버 is active.
    static var externalKeyFile: URL { FloatMemoryPaths.directory.appendingPathComponent("tagger-external.key") }
    /// PID of the server this app started, so a crash-orphaned one is stopped on the next start.
    static var pidFile: URL { modelsDirectory.appendingPathComponent("llama-server.pid") }

    /// Bundled by float/build.sh into Contents/MacOS.
    static var serverBinary: URL? {
        guard let url = Bundle.main.url(forAuxiliaryExecutable: "llama-server"),
              FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }
}

/// What to do with what is already on disk.
enum FloatTaggerDownloadPlan: Equatable {
    case verifyExisting
    case resume(from: Int64)
    case fresh

    enum Write: Equatable { case append, truncate, fail }

    static let maxAttempts = 4

    static func make(modelSize: Int64?, partialSize: Int64?, expected: Int64) -> FloatTaggerDownloadPlan {
        if modelSize == expected { return .verifyExisting }
        if let partialSize, partialSize > 0, partialSize < expected { return .resume(from: partialSize) }
        return .fresh
    }

    var rangeHeader: String? {
        if case .resume(let offset) = self { return "bytes=\(offset)-" }
        return nil
    }

    /// 206 continues a resume; 200 means the whole file is coming (start the partial over).
    func write(forStatus status: Int) -> Write {
        switch (self, status) {
        case (.resume, 206): .append
        case (_, 200): .truncate
        default: .fail
        }
    }

    /// Seconds before retry `attempt` (1-based), nil once attempts are used up.
    static func retryDelay(attempt: Int) -> TimeInterval? {
        attempt < maxAttempts ? TimeInterval(1 << attempt) : nil
    }

    static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func verify(_ url: URL, sha256: String) throws -> Bool {
        try sha256Hex(of: url) == sha256.lowercased()
    }
}

/// Launch arguments, port choice and the env `mem` gets. The process itself lives in FloatTagger.
enum FloatTaggerServer {
    static let urlKey = "MEM_TAGGER_URL"
    static let keyFileKey = "MEM_TAGGER_KEY_FILE"

    /// Small context and two slots: tags come from ≤800-char inputs, and tagger.py sends at most two at once.
    static func arguments(model: URL, port: Int, keyFile: URL) -> [String] {
        ["-m", model.path, "--host", "127.0.0.1", "--port", String(port), "--api-key-file", keyFile.path,
         "--no-webui", "--offline", "-c", "4096", "-np", "2", "-ngl", "99", "--log-disable"]
    }

    static func baseURL(port: Int) -> String { "http://127.0.0.1:\(port)" }

    /// Asks the kernel for a free loopback port. The server binds it a moment later, so the port is
    /// only trusted after FloatTaggerTrust proves the child holds it.
    static func pickFreePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard named == 0 else { return nil }
        let port = Int(UInt16(bigEndian: addr.sin_port))
        return port >= 1024 ? port : nil
    }

    /// A tagger the user set up (launchctl setenv MEM_TAGGER_URL …) wins; Floaterm then starts nothing.
    static func userOverride(_ env: [String: String]) -> String? {
        guard let url = env[urlKey]?.trimmingCharacters(in: .whitespaces), !url.isEmpty else { return nil }
        return url
    }

    /// The embedded default (no settings choice): the user's override, else the embedded server.
    static func environment(processEnv: [String: String], embeddedURL: String?, keyFile: String) -> [String: String] {
        let resolution = FloatTaggerSource.resolve(processEnv: processEnv, settings: FloatTaggerSourceSettings())
        return FloatTaggerSource.environment(resolution, processEnv: processEnv, embeddedURL: embeddedURL,
                                             keyFile: keyFile, localKeyFile: FloatTaggerFiles.localKeyFile.path,
                                             externalKeyFile: FloatTaggerFiles.externalKeyFile.path)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var embedded: String?

    /// Set while the embedded server runs; read off the main thread by FloatMemoryCLI.
    static func setEmbeddedURL(_ url: String?) {
        lock.lock(); defer { lock.unlock() }
        embedded = url
    }

    static var embeddedURL: String? {
        lock.lock(); defer { lock.unlock() }
        return embedded
    }

    /// What FloatMemoryCLI adds to `mem`'s environment: user env, then Settings ▸ 기억 ▸ 태그 모델.
    static func currentEnvironment() -> [String: String] {
        let processEnv = ProcessInfo.processInfo.environment
        let resolution = FloatTaggerSource.resolve(processEnv: processEnv, settings: .load())
        return FloatTaggerSource.environment(resolution, processEnv: processEnv, embeddedURL: embeddedURL,
                                             keyFile: FloatTaggerFiles.keyFile.path,
                                             localKeyFile: FloatTaggerFiles.localKeyFile.path,
                                             externalKeyFile: FloatTaggerFiles.externalKeyFile.path)
    }
}
