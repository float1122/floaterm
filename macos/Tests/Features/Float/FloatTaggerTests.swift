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
}
