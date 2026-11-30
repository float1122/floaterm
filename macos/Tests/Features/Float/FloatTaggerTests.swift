import Foundation
import Testing
@testable import Ghostty

private func scratchDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("floatterm-tagger-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite struct FloatTaggerTests {
    // MARK: Model + URL

    @Test func downloadURLPinsTheRevisionOnHuggingFace() {
        let url = FloatTaggerModel.downloadURL.absoluteString
        #expect(url == "https://huggingface.co/FloatDo/qwen3-0.6b-float-right-tagger-GGUF/resolve/"
            + "d21a6b3a703d2689e5539390cd3a0d65712ab73b/qwen3-0.6b-float-right-tagger-Q4_K_M.gguf")
        #expect(FloatTaggerModel.size == 484_219_680)
        #expect(FloatTaggerModel.sha256.count == 64)
        #expect(FloatTaggerModel.license == "Apache-2.0")
    }

    @Test func modelLivesInTheSupportModelsFolder() {
        let support = URL(fileURLWithPath: "/x/FloatTerm", isDirectory: true)
        #expect(FloatTaggerFiles.modelFile(support: support).path
            == "/x/FloatTerm/models/qwen3-0.6b-float-right-tagger-Q4_K_M.gguf")
        #expect(FloatTaggerFiles.partialFile(support: support).path
            == "/x/FloatTerm/models/qwen3-0.6b-float-right-tagger-Q4_K_M.gguf.part")
    }

    // MARK: Download plan (resume / skip)

    @Test func completeFileIsVerifiedNotDownloaded() {
        #expect(FloatTaggerDownloadPlan.make(modelSize: 100, partialSize: nil, expected: 100) == .verifyExisting)
        #expect(FloatTaggerDownloadPlan.make(modelSize: 100, partialSize: 40, expected: 100) == .verifyExisting)
    }

    @Test func partialFileResumesFromItsSize() {
        let plan = FloatTaggerDownloadPlan.make(modelSize: nil, partialSize: 40, expected: 100)
        #expect(plan == .resume(from: 40))
        #expect(plan.rangeHeader == "bytes=40-")
    }

    @Test func nothingUsableStartsFresh() {
        #expect(FloatTaggerDownloadPlan.make(modelSize: nil, partialSize: nil, expected: 100) == .fresh)
        #expect(FloatTaggerDownloadPlan.make(modelSize: nil, partialSize: 0, expected: 100) == .fresh)
        // A partial at or past the full size is broken; a wrong-size model is ignored.
        #expect(FloatTaggerDownloadPlan.make(modelSize: nil, partialSize: 100, expected: 100) == .fresh)
        #expect(FloatTaggerDownloadPlan.make(modelSize: 7, partialSize: nil, expected: 100) == .fresh)
        #expect(FloatTaggerDownloadPlan.fresh.rangeHeader == nil)
    }

    @Test func responseStatusDecidesAppendOrRestart() {
        let resume = FloatTaggerDownloadPlan.resume(from: 40)
        #expect(resume.write(forStatus: 206) == .append)
        #expect(resume.write(forStatus: 200) == .truncate)   // server ignored Range: start over
        #expect(FloatTaggerDownloadPlan.fresh.write(forStatus: 200) == .truncate)
        #expect(FloatTaggerDownloadPlan.fresh.write(forStatus: 206) == .fail)
        #expect(resume.write(forStatus: 404) == .fail)
        #expect(resume.write(forStatus: 416) == .fail)
    }

    @Test func retriesAreBounded() {
        #expect(FloatTaggerDownloadPlan.retryDelay(attempt: 1) == 2)
        #expect(FloatTaggerDownloadPlan.retryDelay(attempt: 3) == 8)
        #expect(FloatTaggerDownloadPlan.retryDelay(attempt: FloatTaggerDownloadPlan.maxAttempts) == nil)
    }

    // MARK: sha256

    @Test func sha256MatchesAKnownDigest() throws {
        let file = try scratchDir().appendingPathComponent("abc")
        try Data("abc".utf8).write(to: file)
        #expect(try FloatTaggerDownloadPlan.sha256Hex(of: file)
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(try FloatTaggerDownloadPlan.verify(file, sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
        #expect(try !FloatTaggerDownloadPlan.verify(file, sha256: String(repeating: "0", count: 64)))
    }

    // MARK: Server launch + env

    @Test func serverArgumentsBindLoopbackWithAKey() {
        let args = FloatTaggerServer.arguments(model: URL(fileURLWithPath: "/m/t.gguf"), port: 50123,
                                               keyFile: URL(fileURLWithPath: "/k/tagger.key"))
        #expect(args.starts(with: ["-m", "/m/t.gguf", "--host", "127.0.0.1", "--port", "50123",
                                   "--api-key-file", "/k/tagger.key"]))
        #expect(args.contains("--no-webui"))
    }

    @Test func pickedPortIsAFreeUnprivilegedPort() throws {
        let port = try #require(FloatTaggerServer.pickFreePort())
        #expect((1024...65535).contains(port))
        #expect(FloatTaggerServer.baseURL(port: port) == "http://127.0.0.1:\(port)")
    }

    @Test func userTaggerURLWinsOverTheEmbeddedServer() {
        let env = ["MEM_TAGGER_URL": "https://tags.example", "MEM_TAGGER_KEY_FILE": "/k/mine.key"]
        #expect(FloatTaggerServer.userOverride(env) == "https://tags.example")
        #expect(FloatTaggerServer.environment(processEnv: env, embeddedURL: "http://127.0.0.1:5", keyFile: "/k/e.key")
            == ["MEM_TAGGER_URL": "https://tags.example", "MEM_TAGGER_KEY_FILE": "/k/mine.key"])
        #expect(FloatTaggerServer.environment(processEnv: ["MEM_TAGGER_URL": "https://t"], embeddedURL: nil, keyFile: "/k/e.key")
            == ["MEM_TAGGER_URL": "https://t"])
    }

    @Test func embeddedServerIsInjectedWhenNoOverride() {
        #expect(FloatTaggerServer.userOverride(["MEM_TAGGER_URL": "  "]) == nil)
        #expect(FloatTaggerServer.environment(processEnv: [:], embeddedURL: "http://127.0.0.1:5", keyFile: "/k/e.key")
            == ["MEM_TAGGER_URL": "http://127.0.0.1:5", "MEM_TAGGER_KEY_FILE": "/k/e.key"])
        #expect(FloatTaggerServer.environment(processEnv: [:], embeddedURL: nil, keyFile: "/k/e.key") == [:])
    }

    @Test func memCLIEnvironmentCarriesTheTagger() {
        FloatTaggerServer.setEmbeddedURL("http://127.0.0.1:5")
        defer { FloatTaggerServer.setEmbeddedURL(nil) }
        let env = FloatMemoryCLI.environment(token: nil)
        if FloatTaggerServer.userOverride(ProcessInfo.processInfo.environment) == nil {
            #expect(env["MEM_TAGGER_URL"] == "http://127.0.0.1:5")
            #expect(env["MEM_TAGGER_KEY_FILE"] == FloatTaggerFiles.keyFile.path)
        }
        #expect(env["MEM_DB"] != nil)
    }

    // MARK: Publishing the embedded URL (port ownership + key probe)

    private static let childPID: pid_t = 4242
    private static let port = 50123

    /// The port belongs to `owner`, nobody else.
    private static func ownedBy(_ owner: pid_t) -> (pid_t, Int) -> Bool {
        { pid, port in pid == owner && port == Self.port }
    }

    private func verdict(running: Bool = true, owner: pid_t = childPID,
                         keyed: Int? = 200, anonymous: Int? = 401) -> FloatTaggerTrust.Verdict {
        FloatTaggerTrust.verdict(childPID: Self.childPID, running: running, port: Self.port,
                                 keyedStatus: keyed, anonymousStatus: anonymous, owns: Self.ownedBy(owner))
    }

    @Test func publishesOnlyWhenTheChildOwnsThePortAndTheKeyMatters() {
        #expect(verdict() == .publish)
    }

    @Test func anotherProcessOnThePortIsNotPublished() {
        #expect(verdict(owner: 9999) != .publish)
    }

    @Test func anExitedChildIsNotPublished() {
        #expect(verdict(running: false) != .publish)
    }

    @Test func aServerThatIgnoresTheKeyIsNotPublished() {
        #expect(verdict(anonymous: 200) != .publish)      // answers without the key
        #expect(verdict(keyed: 401) != .publish)          // rejects our key
        #expect(verdict(keyed: nil, anonymous: nil) != .publish)  // no answer
    }

    @Test func ownershipCheckSeesARealListenerOnlyForItsOwnPID() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(bound == 0)
        try #require(listen(fd, 1) == 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        let port = Int(UInt16(bigEndian: addr.sin_port))

        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["10"]
        try other.run()
        defer { kill(other.processIdentifier, SIGTERM); other.waitUntilExit() }

        #expect(FloatTaggerTrust.isListening(pid: getpid(), port: port))
        #expect(!FloatTaggerTrust.isListening(pid: other.processIdentifier, port: port))
        #expect(FloatTaggerTrust.verdict(childPID: other.processIdentifier, running: true, port: port,
                                         keyedStatus: 200, anonymousStatus: 401,
                                         owns: FloatTaggerTrust.isListening) != .publish)
    }
}
