import Foundation
import Security
import Testing
@testable import Ghostty

/// Settings ▸ 기억 ▸ 태그 모델: 내장 / 로컬 태거 / 외부 서버, and what each hands to `mem`.
struct FloatTaggerSourceTests {
    private static let secret = "sk-test-SECRET-4f2a9c"

    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "floatterm-tagger-source-\(UUID().uuidString)")!
    }

    private func scratchDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("floatterm-tagger-source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// In-memory stand-in for the Keychain item.
    private final class FakeStore: FloatSecretStore {
        var value: Data?
        init(value: Data? = nil) { self.value = value }
        func access() -> FloatSecretAccess { .entries([["me"]]) }
        func read() -> FloatSecretRead { value.map { .found($0) } ?? .missing }
        func add(_ secret: Data) -> FloatSecretAdd {
            guard value == nil else { return .duplicate }
            value = secret
            return .added
        }
        func delete() -> OSStatus {
            value = nil
            return errSecSuccess
        }
    }

    // MARK: Choice

    @Test func embeddedIsTheDefault() {
        #expect(FloatTaggerSourceKind.parse(nil) == .embedded)
        #expect(FloatTaggerSourceKind.parse("") == .embedded)
        #expect(FloatTaggerSourceKind.parse("nonsense") == .embedded)
        #expect(FloatTaggerSourceKind.parse("local") == .local)
        #expect(FloatTaggerSourceKind.parse("external") == .external)
        #expect(FloatTaggerSourceSettings.load(defaults()) == FloatTaggerSourceSettings())
        #expect(FloatTaggerSourceSettings().kind == .embedded)
    }

    @Test func settingsRoundTripThroughDefaults() {
        let store = defaults()
        let settings = FloatTaggerSourceSettings(kind: .external, localURL: "http://127.0.0.1:8081",
                                                 externalURL: "https://tags.example.com")
        settings.save(store)
        #expect(FloatTaggerSourceSettings.load(store) == settings)
    }

    // MARK: URL checks

    @Test func localAcceptsLoopbackOnly() {
        #expect(FloatTaggerSource.checkLocal("http://127.0.0.1:8081") == .valid("http://127.0.0.1:8081"))
        #expect(FloatTaggerSource.checkLocal(" http://localhost:8081/ ") == .valid("http://localhost:8081"))
        #expect(FloatTaggerSource.checkLocal("http://[::1]:8081") == .valid("http://[::1]:8081"))
        #expect(FloatTaggerSource.checkLocal("https://127.0.0.1:8443") == .valid("https://127.0.0.1:8443"))
        for bad in ["http://10.0.0.5:8081", "http://example.com", "https://example.com:8081",
                    "http://127.0.0.1.example.com", "http://localhost.example.com:8081",
                    "ftp://127.0.0.1:8081", "127.0.0.1:8081", "", "   ",
                    "http://user:pw@127.0.0.1:8081", "http://127.0.0.1:8081?x=1", "http://127.0.0.1:8081#f",
                    "http://127.0.0.1:8081,https://example.com", "http://127.0.0.1:8081/v1"] {
            #expect(FloatTaggerSource.checkLocal(bad).url == nil, "should reject \(bad)")
        }
    }

    @Test func externalRequiresHTTPS() {
        #expect(FloatTaggerSource.checkExternal("https://tags.example.com") == .valid("https://tags.example.com"))
        #expect(FloatTaggerSource.checkExternal("https://tags.example.com/tagger/") == .valid("https://tags.example.com/tagger"))
        for bad in ["http://tags.example.com", "http://127.0.0.1:8081", "tags.example.com", "https://",
                    "https://user:pw@tags.example.com", "https://tags.example.com?key=1",
                    "https://a.example.com,https://b.example.com", "https://tags example.com", ""] {
            #expect(FloatTaggerSource.checkExternal(bad).url == nil, "should reject \(bad)")
        }
    }

    // MARK: Resolution and the env `mem` gets

    @Test func userEnvOverrideStillWins() {
        let env = ["MEM_TAGGER_URL": "https://mine.example", "MEM_TAGGER_KEY_FILE": "/k/mine.key"]
        for kind in FloatTaggerSourceKind.allCases {
            let settings = FloatTaggerSourceSettings(kind: kind, localURL: "http://127.0.0.1:8081",
                                                     externalURL: "https://tags.example.com")
            let resolution = FloatTaggerSource.resolve(processEnv: env, settings: settings)
            #expect(resolution == .userOverride("https://mine.example"))
            #expect(!resolution.runsEmbeddedServer)
            #expect(FloatTaggerSource.environment(resolution, processEnv: env, embeddedURL: "http://127.0.0.1:5",
                                                  keyFile: "/k/e.key", localKeyFile: "/k/l.key", externalKeyFile: "/k/x.key")
                == ["MEM_TAGGER_URL": "https://mine.example", "MEM_TAGGER_KEY_FILE": "/k/mine.key"])
        }
    }

    @Test func environmentForEachChoice() {
        func env(_ settings: FloatTaggerSourceSettings, embedded: String? = "http://127.0.0.1:5") -> [String: String] {
            let resolution = FloatTaggerSource.resolve(processEnv: [:], settings: settings)
            return FloatTaggerSource.environment(resolution, processEnv: [:], embeddedURL: embedded,
                                                 keyFile: "/k/e.key", localKeyFile: "/k/l.key", externalKeyFile: "/k/x.key")
        }
        // 내장: the embedded server once it is up, nothing before.
        #expect(env(FloatTaggerSourceSettings()) == ["MEM_TAGGER_URL": "http://127.0.0.1:5", "MEM_TAGGER_KEY_FILE": "/k/e.key"])
        #expect(env(FloatTaggerSourceSettings(), embedded: nil) == [:])
        // 로컬: the typed address; the embedded server is not used even if a URL is still set.
        let local = FloatTaggerSourceSettings(kind: .local, localURL: "http://127.0.0.1:8081/")
        #expect(FloatTaggerSource.resolve(processEnv: [:], settings: local) == .local("http://127.0.0.1:8081"))
        // Never the embedded server's key: a local listener gets its own throwaway key file
        // (`mem` refuses to call a tagger without a key file).
        #expect(env(local) == ["MEM_TAGGER_URL": "http://127.0.0.1:8081", "MEM_TAGGER_KEY_FILE": "/k/l.key"])
        #expect(env(local)["MEM_TAGGER_KEY_FILE"] != "/k/e.key")
        // 외부: https URL and the key file written from the Keychain.
        let external = FloatTaggerSourceSettings(kind: .external, externalURL: "https://tags.example.com")
        #expect(env(external) == ["MEM_TAGGER_URL": "https://tags.example.com", "MEM_TAGGER_KEY_FILE": "/k/x.key"])
        // A bad address hands nothing over and does not fall back to the embedded server.
        let badLocal = FloatTaggerSourceSettings(kind: .local, localURL: "http://10.0.0.5:8081")
        let badExternal = FloatTaggerSourceSettings(kind: .external, externalURL: "http://tags.example.com")
        for bad in [badLocal, badExternal] {
            let resolution = FloatTaggerSource.resolve(processEnv: [:], settings: bad)
            if case .invalid = resolution {} else { Issue.record("expected invalid, got \(resolution)") }
            #expect(!resolution.runsEmbeddedServer)
            #expect(env(bad) == [:])
        }
        #expect(FloatTaggerSource.resolve(processEnv: [:], settings: FloatTaggerSourceSettings()).runsEmbeddedServer)
        #expect(!FloatTaggerSource.resolve(processEnv: [:], settings: local).runsEmbeddedServer)
        #expect(!FloatTaggerSource.resolve(processEnv: [:], settings: external).runsEmbeddedServer)
    }

    @Test func serverEnvironmentKeepsItsOldShapeForTheEmbeddedDefault() {
        #expect(FloatTaggerServer.environment(processEnv: [:], embeddedURL: "http://127.0.0.1:5", keyFile: "/k/e.key")
            == ["MEM_TAGGER_URL": "http://127.0.0.1:5", "MEM_TAGGER_KEY_FILE": "/k/e.key"])
    }

    @Test func localKeyFileIsNotTheEmbeddedOne() {
        #expect(FloatTaggerFiles.localKeyFile != FloatTaggerFiles.keyFile)
        #expect(FloatTaggerFiles.localKeyFile != FloatTaggerFiles.externalKeyFile)
    }

    @Test func logLinesCarryOnlySchemeHostAndPort() {
        let lines = [
            FloatTaggerSource.logLine(.userOverride("https://user:pw@mine.example:8443/base/path?token=abc#frag")),
            FloatTaggerSource.logLine(.userOverride("not a url ?token=abc")),
            FloatTaggerSource.logLine(.userOverride("https://a.example/x?token=abc,https://b.example/?token=abc")),
            FloatTaggerSource.logLine(.local("http://127.0.0.1:8081")),
            FloatTaggerSource.logLine(.external("https://tags.example.com/tagger")),
            FloatTaggerSource.logLine(.embedded),
            FloatTaggerSource.logLine(.invalid(.external, "x")),
        ]
        for line in lines {
            for leak in ["user", "pw@", "token", "abc", "frag", "/base", "/path", "/tagger", "?", "#"] {
                #expect(!line.contains(leak), "\(leak) leaked into: \(line)")
            }
        }
        #expect(lines[0].contains("https://mine.example:8443"))
        #expect(lines[3].contains("http://127.0.0.1:8081"))
        #expect(lines[4].contains("https://tags.example.com"))
        #expect(FloatTaggerSource.origin("http://[::1]:8081/x") == "http://[::1]:8081")
        #expect(FloatTaggerSource.origin("garbage") == nil)
    }

    // MARK: The external key

    @Test func keyGoesToTheStoreAndTheFileOnlyWhileActive() throws {
        let dir = try scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("tagger-external.key")
        let store = FakeStore()
        let key = FloatTaggerExternalKey(store: store, file: file, selfApp: "me")
        #expect(!key.isStored)
        #expect(!key.writeFile())                       // nothing stored: no file content
        #expect(key.save("  \(Self.secret)\n"))
        #expect(key.isStored)
        #expect(key.read() == Self.secret)
        #expect(key.writeFile())
        #expect(try String(contentsOf: file, encoding: .utf8) == Self.secret)
        let mode = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o600)
        key.clearFile()
        #expect(try Data(contentsOf: file).isEmpty)
        // An untrusted item (someone else's access list) is never read.
        let foreign = FloatTaggerExternalKey(store: store, file: file, selfApp: "other")
        #expect(foreign.read() == nil)
    }

    @Test func badKeysAreRefused() {
        let key = FloatTaggerExternalKey(store: FakeStore(), file: URL(fileURLWithPath: "/nonexistent/k"), selfApp: "me")
        #expect(!key.save(""))
        #expect(!key.save("   "))
        #expect(!key.save("abc\ndef"))
        #expect(!key.save("abc\u{0}def"))
        #expect(!key.save(String(repeating: "a", count: 5000)))
        #expect(!key.isStored)
    }

    @Test func keyNeverAppearsInDescriptionsOrLogs() throws {
        let store = defaults()
        let settings = FloatTaggerSourceSettings(kind: .external, externalURL: "https://tags.example.com")
        settings.save(store)
        let fake = FakeStore()
        let key = FloatTaggerExternalKey(store: fake, file: URL(fileURLWithPath: "/nonexistent/k"), selfApp: "me")
        #expect(key.save(Self.secret))
        let resolution = FloatTaggerSource.resolve(processEnv: [:], settings: settings)
        let env = FloatTaggerSource.environment(resolution, processEnv: [:], embeddedURL: nil,
                                                keyFile: "/k/e.key", localKeyFile: "/k/l.key", externalKeyFile: "/k/x.key")
        let request = try #require(FloatTaggerSource.healthRequest(baseURL: "https://tags.example.com", key: Self.secret))
        var texts = [String(describing: settings), String(reflecting: settings), String(describing: resolution),
                     String(describing: key), String(reflecting: key), env.description,
                     request.description, request.debugDescription, String(describing: request.url),
                     FloatTaggerSource.logLine(resolution), FloatTaggerSource.healthText(status: 200),
                     FloatTaggerSource.healthText(status: 401), FloatTaggerSource.healthText(status: nil)]
        texts += [FloatTagger.State.remote("https://tags.example.com"), .local("http://127.0.0.1:8081"),
                  .external("https://mine.example"), .failed("x")].map(\.label)
        texts += store.dictionaryRepresentation().map { "\($0.key)=\($0.value)" }
        for text in texts {
            #expect(!text.contains(Self.secret), "key leaked into: \(text)")
        }
    }

    // MARK: 연결 확인

    @Test func healthRequestCarriesTheKeyOnlyForExternal() throws {
        let external = try #require(FloatTaggerSource.healthRequest(baseURL: "https://tags.example.com/t", key: Self.secret))
        #expect(external.url?.absoluteString == "https://tags.example.com/t/health")
        #expect(external.httpMethod == "GET")
        #expect(external.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.secret)")
        let local = try #require(FloatTaggerSource.healthRequest(baseURL: "http://127.0.0.1:8081", key: nil))
        #expect(local.url?.absoluteString == "http://127.0.0.1:8081/health")
        #expect(local.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(FloatTaggerSource.healthText(status: 200).hasPrefix("연결됨"))
        #expect(FloatTaggerSource.healthText(status: 401).contains("401"))
    }
}
